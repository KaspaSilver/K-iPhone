import Foundation
import CryptoKit
import P256K

/// Public Chat channel name rules, matching the Android client's
/// `MessageProtocol.normalizeChannelName`/`isValidChannelName`.
enum PublicChatChannelName {
    static let maxLength = 36

    /// Normalize a channel name for comparison/storage: trimmed, lowercased.
    static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Whether an (already-normalized) channel name is valid: non-empty, within length,
    /// and free of whitespace/colons (colons are the payload field delimiter).
    static func isValid(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= maxLength else { return false }
        guard name.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
        guard !name.contains(":") else { return false }
        return true
    }
}

/// Builds Kaspa transactions for Kasia messaging protocol
struct KasiaTransactionBuilder {

    // Kaspa constants
    static let handshakeAmount: UInt64 = 20_000_000 // 0.2 KAS handshake amount
    /// A sizing reference, no longer a rule. This was the floor every output and every change
    /// had to clear, standing in for KIP-9 storage mass: an output of this size carved from a
    /// large input costs C / amount = 50,000 grams, half the standard budget, so it was a safe
    /// worst case. But storage mass is not a per-output minimum - it charges the change in the
    /// UTXO set's harmonic cost, outputs minus inputs - and the same 0.198 KAS output spent
    /// from a 0.2 KAS input costs 500 grams. Treating the worst case as the rule meant a wallet
    /// whose only coin was a received handshake could neither accept it nor reply, and change
    /// under this figure on any payment went to the miners as fee.
    ///
    /// Validity is decided by `fitsStorageMass` now, everywhere a transaction is built. What is
    /// left of this constant is `ChatService.messageCompactionTargetOutputSompi`, which sizes a
    /// consolidated coin as "this much plus a burst of message fees" - a reserve, where 0.2 KAS
    /// is still a sensible amount to keep a chat funded.
    static let dustThreshold: UInt64 = 20_000_000 // 0.2 KAS

    /// The most a payment may fold into its fee when its change cannot stand as an output.
    /// A change output is only ever too small for storage mass below about 0.1 KAS (its own
    /// harmonic term is C / change), so a larger remainder that does not fit means the
    /// RECIPIENT amount is what breaks the budget - and folding then paid the whole change to
    /// the miners: a 0.0999 KAS send from a 10.1 KAS coin built a ~10 KAS fee. Anything over
    /// this is refused (or fixed by adding an input) rather than given away.
    static let maxFoldedChangeSompi: UInt64 = 10_000_000 // 0.1 KAS

    static var smallSendMassMessage: String {
        AppLocalization.string("This amount can't be sent from these coins without giving most of the change away as a network fee. Try a slightly larger amount, or compound this address first.")
    }

    /// Kaspa caps transaction mass (~100,000 grams); each input costs ~1,118 grams (dominated by
    /// 1,000 grams of sig-op mass), so a transaction tops out near ~89 inputs before the node
    /// rejects it as over-mass. Cap selection well under that so we never build a doomed transaction
    /// whose node rejection surfaces as a confusing "network error"; a wallet with more UTXOs than
    /// this must consolidate them one transaction at a time (see ChatService.maxConsolidatableChunk).
    static let maxInputsPerTransaction = 80

    /// Coins a send spent whose outcome is unknown (the node took it and never answered:
    /// `ChatService.markUnknownOutcome`), with when that stops mattering. The builder isn't on
    /// the main actor, so ChatService copies them here under a lock, and every automatic
    /// selection leads with one of them that is still listed: a resend then conflicts with the
    /// earlier send, so at most one of the two can land (audit 2026-12-01 M1; Cold Storage's
    /// `conflictingOutpoint` rule).
    enum UnknownOutcomeCoins {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var expirations: [String: Date] = [:]

        static func mark(_ keys: [String], until expiration: Date) {
            lock.lock()
            for key in keys { expirations[key] = expiration }
            lock.unlock()
        }

        /// The signed-in account's saved marks, in place of the last account's (audit 2026-12-10-6 MO5).
        static func replaceAll(with marks: [String: Date]) {
            lock.lock()
            expirations = marks
            lock.unlock()
        }

        /// The largest of `utxos` an unknown-outcome send spent, as "txid:index"; nil when none.
        static func leading(in utxos: [UTXO]) -> String? {
            lock.lock()
            let now = Date()
            expirations = expirations.filter { $0.value > now }
            let marked = expirations
            lock.unlock()
            guard !marked.isEmpty else { return nil }
            return utxos
                .filter { marked["\($0.outpoint.transactionId):\($0.outpoint.index)"] != nil }
                .max { $0.amount < $1.amount }
                .map { "\($0.outpoint.transactionId):\($0.outpoint.index)" }
        }
    }

    /// `utxos` with the coin `leadingOutpoint` names moved to the front (order otherwise kept).
    static func leadingWith(_ leadingOutpoint: String?, _ utxos: [UTXO]) -> [UTXO] {
        guard let leadingOutpoint,
              let index = utxos.firstIndex(where: { "\($0.outpoint.transactionId):\($0.outpoint.index)" == leadingOutpoint }),
              index > 0 else { return utxos }
        var ordered = utxos
        ordered.insert(ordered.remove(at: index), at: 0)
        return ordered
    }

    /// The coins a hot-wallet quantum (KIP-22) source spends (audit 2026-12-01 M2, as Cold
    /// Storage's `quantumSourceCoins`): every one of them, up to one transaction's input cap -
    /// the spend puts the address's key on chain, and a coin left there would sit behind a
    /// public key. Largest first, a coin an unknown-outcome send spent leading. Coins past the
    /// cap stay, and the Review says so (`SendFeeEstimate.coinsLeftBehind`).
    static func quantumSourceCoins(_ spendable: [UTXO], leadingOutpoint: String? = nil) -> [UTXO] {
        let lead = leadingOutpoint ?? UnknownOutcomeCoins.leading(in: spendable)
        let sorted = leadingWith(lead, spendable.sorted { $0.amount > $1.amount })
        return Array(sorted.prefix(maxInputsPerTransaction))
    }

    static let standardSubnetworkId = Data(repeating: 0, count: 20)
    private static let selfStashScope = "saved_handshake"

    private static func addSompiChecked(_ current: UInt64, _ amount: UInt64, context: String) throws -> UInt64 {
        let (next, overflow) = current.addingReportingOverflow(amount)
        guard !overflow else {
            AppLog.log("[TxBuilder] Rejecting suspicious UTXO sum overflow (%@): current=%llu add=%llu", context, current, amount)
            throw KasiaError.networkError("Invalid UTXO data: amount overflow")
        }
        return next
    }

    /// Build a contextual message transaction
    static func buildContextualMessageTx(
        from senderAddress: String,
        to recipientAddress: String,
        alias: String,
        message: String,
        senderPrivateKey: Data,
        recipientPublicKey: Data,
        utxos: [UTXO],
        feeOverride: UInt64? = nil,
        inboxTag: String? = nil
    ) throws -> KaspaRpcTransaction {
        // 1. Encrypt the message for the recipient
        let kasiaPayload = try buildContextualMessagePayload(
            alias: alias,
            message: message,
            recipientPublicKey: recipientPublicKey,
            inboxTag: inboxTag,
            senderPrivateKey: senderPrivateKey,
            sender: senderAddress
        )

        // 3. Build sender output script (self-spend)
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: senderAddress) else {
            throw KasiaError.invalidAddress
        }

        // 4. Select minimal sufficient UTXOs (prefer fewer inputs to reduce contention)
        let selection = try selectUtxosForContextualMessage(
            utxos: utxos,
            payload: kasiaPayload,
            senderScriptPubKey: senderScriptPubKey,
            feeOverride: feeOverride
        )
        let selectedUtxos = selection.utxos
        let outputAmount = selection.totalInput - selection.fee

        let outputs = [KaspaRpcTransactionOutput(
            value: outputAmount,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
        )]

        // Build unsigned transaction - payload contains Kasia message
        let unsignedTx = KaspaRpcTransaction(
            version: 0,
            inputs: selectedUtxos.map { utxo in
                KaspaRpcTransactionInput(
                    previousOutpoint: utxo.outpoint,
                    signatureScript: Data(), // Will be filled after signing
                    sequence: 0,
                    sigOpCount: 1
                )
            },
            outputs: outputs,
            lockTime: 0,
            subnetworkId: standardSubnetworkId,
            gas: 0,
            payload: kasiaPayload
        )

        // 8. Sign transaction
        let signedTx = try signTransaction(unsignedTx, privateKey: senderPrivateKey, utxos: selectedUtxos)

        return signedTx
    }

    /// Generic self-send transaction carrying an arbitrary payload - the shape `kchat:1:profile:`
    /// records use: spend own UTXOs, single change-back-to-self output, payload attached.
    /// Identical mechanics to buildContextualMessageTx minus the Kasia encryption.
    static func buildPayloadSelfSendTx(
        from senderAddress: String,
        senderPrivateKey: Data,
        utxos: [UTXO],
        payload: Data,
        /// A fee of its own (a post's speed, owner 2026-12-08); nil is the network's.
        feeOverride: UInt64? = nil
    ) throws -> KaspaRpcTransaction {
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: senderAddress) else {
            throw KasiaError.invalidAddress
        }
        let selection = try selectUtxosForContextualMessage(
            utxos: utxos,
            payload: payload,
            senderScriptPubKey: senderScriptPubKey,
            feeOverride: feeOverride
        )
        let outputs = [KaspaRpcTransactionOutput(
            value: selection.totalInput - selection.fee,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
        )]
        let unsignedTx = KaspaRpcTransaction(
            version: 0,
            inputs: selection.utxos.map { utxo in
                KaspaRpcTransactionInput(
                    previousOutpoint: utxo.outpoint,
                    signatureScript: Data(),
                    sequence: 0,
                    sigOpCount: 1
                )
            },
            outputs: outputs,
            lockTime: 0,
            subnetworkId: standardSubnetworkId,
            gas: 0,
            payload: payload
        )
        return try signTransaction(unsignedTx, privateKey: senderPrivateKey, utxos: selection.utxos)
    }

    /// An edited scheduled KaPost (owner, 2026-12-01): the same self-send shape, spending EVERY
    /// coin in `utxos` - the original's, still reserved for it, so no reservation filter - so the
    /// two versions conflict and at most one goes out. `extraFeeSompi` changes the transaction
    /// when nothing else did (only the time moved), since the indexer keys posts by id.
    static func buildPayloadSelfSendTxSpendingAll(
        from senderAddress: String,
        senderPrivateKey: Data,
        utxos: [UTXO],
        payload: Data,
        extraFeeSompi: UInt64 = 0
    ) throws -> KaspaRpcTransaction {
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: senderAddress) else {
            throw KasiaError.invalidAddress
        }
        guard !utxos.isEmpty else { throw KasiaError.networkError("Insufficient funds after fee") }
        let outputTemplate = KaspaRpcTransactionOutput(
            value: 0,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
        )
        // Every coin goes in, so this one can't stop early the way `selectUtxosForContextualMessage`
        // does: past the input cap or the network's mass limit the node would refuse it, after
        // the original's coins were already promised to the edit (audit 2026-12-01 M1).
        let mass = estimateFee(payload: payload, inputCount: utxos.count, outputs: [outputTemplate])
            / KaspaFeePolicy.minimumRelayFeePerGramSompi
        guard utxos.count <= maxInputsPerTransaction, mass <= maxStandardMass else {
            throw KasiaError.networkError("This post is too long for the coins it was scheduled on. Cancel it and schedule it again.")
        }
        var total: UInt64 = 0
        for utxo in utxos { total = try addSompiChecked(total, utxo.amount, context: "scheduled edit") }
        let fee = estimateFee(payload: payload, inputCount: utxos.count, outputs: [outputTemplate]) + 3 + extraFeeSompi
        guard total > fee,
              fitsStorageMass(inputAmounts: utxos.map(\.amount), outputAmounts: [total - fee]) else {
            throw KasiaError.networkError("Insufficient funds after fee")
        }
        let unsignedTx = KaspaRpcTransaction(
            version: 0,
            inputs: utxos.map { utxo in
                KaspaRpcTransactionInput(previousOutpoint: utxo.outpoint, signatureScript: Data(), sequence: 0, sigOpCount: 1)
            },
            outputs: [KaspaRpcTransactionOutput(
                value: total - fee,
                scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
            )],
            lockTime: 0,
            subnetworkId: standardSubnetworkId,
            gas: 0,
            payload: payload
        )
        return try signTransaction(unsignedTx, privateKey: senderPrivateKey, utxos: utxos)
    }

    /// Estimate fee for a contextual message based on payload and input count
    static func estimateContextualMessageFee(payload: Data, inputCount: Int, senderScriptPubKey: Data) -> UInt64 {
        let output = KaspaRpcTransactionOutput(
            value: 0,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
        )
        // Add a tiny constant to avoid under-fee rejection (observed 3 sompi gap)
        return estimateFee(payload: payload, inputCount: inputCount, outputs: [output]) + 3
    }

    /// Estimate fee for a group message (compose-bar fee preview)
    static func estimatePublicChatFee(payload: Data, inputCount: Int, senderScriptPubKey: Data) -> UInt64 {
        let output = KaspaRpcTransactionOutput(
            value: 0,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
        )
        return estimateFee(payload: payload, inputCount: inputCount, outputs: [output]) + 3
    }

    /// Build a group chat message (`gcomm`) or control (`gctl`) transaction. Same self-stash
    /// shape as a contextual message - the payload string is fully built ahead of time
    /// by GroupChatService/GroupCipher, this just wraps it in a signed tx.
    static func buildGroupPayloadTx(
        from senderAddress: String,
        payloadString: String,
        senderPrivateKey: Data,
        utxos: [UTXO],
        feeOverride: UInt64? = nil
    ) throws -> KaspaRpcTransaction {
        let payload = Data(payloadString.utf8)

        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: senderAddress) else {
            throw KasiaError.invalidAddress
        }

        let selection = try selectUtxosForContextualMessage(
            utxos: utxos,
            payload: payload,
            senderScriptPubKey: senderScriptPubKey,
            feeOverride: feeOverride
        )
        let selectedUtxos = selection.utxos
        let outputAmount = selection.totalInput - selection.fee

        let outputs = [KaspaRpcTransactionOutput(
            value: outputAmount,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
        )]

        let unsignedTx = KaspaRpcTransaction(
            version: 0,
            inputs: selectedUtxos.map { utxo in
                KaspaRpcTransactionInput(
                    previousOutpoint: utxo.outpoint,
                    signatureScript: Data(),
                    sequence: 0,
                    sigOpCount: 1
                )
            },
            outputs: outputs,
            lockTime: 0,
            subnetworkId: standardSubnetworkId,
            gas: 0,
            payload: payload
        )

        return try signTransaction(unsignedTx, privateKey: senderPrivateKey, utxos: selectedUtxos)
    }

    /// Estimate fee for a group message (compose-bar fee preview)
    static func estimateGroupPayloadFee(payload: Data, inputCount: Int, senderScriptPubKey: Data) -> UInt64 {
        let output = KaspaRpcTransactionOutput(
            value: 0,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
        )
        return estimateFee(payload: payload, inputCount: inputCount, outputs: [output]) + 3
    }

    /// Build a public chat channel message transaction (KaChat 2.0 Public Chat feature).
    /// Same self-stash shape as a contextual message, but the payload is plaintext -
    /// public chats are public one-to-many channels, so pairwise encryption doesn't apply.
    static func buildPublicChatTx(
        from senderAddress: String,
        channel: String,
        content: String,
        senderPrivateKey: Data,
        utxos: [UTXO],
        feeOverride: UInt64? = nil
    ) throws -> KaspaRpcTransaction {
        let payload = buildPublicChatPayload(channel: channel, content: content)

        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: senderAddress) else {
            throw KasiaError.invalidAddress
        }

        let selection = try selectUtxosForContextualMessage(
            utxos: utxos,
            payload: payload,
            senderScriptPubKey: senderScriptPubKey,
            feeOverride: feeOverride
        )
        let selectedUtxos = selection.utxos
        let outputAmount = selection.totalInput - selection.fee

        let outputs = [KaspaRpcTransactionOutput(
            value: outputAmount,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
        )]

        let unsignedTx = KaspaRpcTransaction(
            version: 0,
            inputs: selectedUtxos.map { utxo in
                KaspaRpcTransactionInput(
                    previousOutpoint: utxo.outpoint,
                    signatureScript: Data(),
                    sequence: 0,
                    sigOpCount: 1
                )
            },
            outputs: outputs,
            lockTime: 0,
            subnetworkId: standardSubnetworkId,
            gas: 0,
            payload: payload
        )

        return try signTransaction(unsignedTx, privateKey: senderPrivateKey, utxos: selectedUtxos)
    }

    /// Build the plaintext public chat payload: kchat:1:bcast:<channel>:<content> (the legacy
    /// `ciph_msg:1:` root is read, never written)
    static func buildPublicChatPayload(channel: String, content: String) -> Data {
        Data("kchat:1:bcast:\(channel):\(content)".utf8)
    }

    /// Parse a decoded transaction payload string back into (channel, content).
    /// Returns nil if the payload isn't a public chat message.
    static func parsePublicChatPayload(_ payloadString: String) -> (channel: String, content: String)? {
        // Dual-read: new `kchat:` root and legacy `ciph_msg:` root (tail identical).
        let prefix: String
        if payloadString.hasPrefix("kchat:1:bcast:") { prefix = "kchat:1:bcast:" }
        else if payloadString.hasPrefix("ciph_msg:1:bcast:") { prefix = "ciph_msg:1:bcast:" }
        else { return nil }
        let rest = payloadString.dropFirst(prefix.count)
        guard let colonIndex = rest.firstIndex(of: ":") else { return nil }
        let channel = String(rest[rest.startIndex..<colonIndex])
        let content = String(rest[rest.index(after: colonIndex)...])
        guard !channel.isEmpty else { return nil }
        return (channel, content)
    }

    /// Build a self-spend compaction transaction for message UTXOs.
    /// Produces a single self output with empty payload to reduce future input count.
    static func buildMessageCompactionTx(
        from senderAddress: String,
        senderPrivateKey: Data,
        utxos: [UTXO],
        minOutputAmount: UInt64,
        maxInputs: Int = 8
    ) throws -> (transaction: KaspaRpcTransaction, selectedUtxos: [UTXO], outputAmount: UInt64) {
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: senderAddress) else {
            throw KasiaError.invalidAddress
        }

        let selection = try selectUtxosForMessageCompaction(
            utxos: utxos,
            senderScriptPubKey: senderScriptPubKey,
            minOutputAmount: minOutputAmount,
            maxInputs: maxInputs
        )

        let unsignedTx = KaspaRpcTransaction(
            version: 0,
            inputs: selection.utxos.map { utxo in
                KaspaRpcTransactionInput(
                    previousOutpoint: utxo.outpoint,
                    signatureScript: Data(),
                    sequence: 0,
                    sigOpCount: 1
                )
            },
            outputs: [
                KaspaRpcTransactionOutput(
                    value: selection.outputAmount,
                    scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
                )
            ],
            lockTime: 0,
            subnetworkId: standardSubnetworkId,
            gas: 0,
            payload: Data()
        )

        let signedTx = try signTransaction(unsignedTx, privateKey: senderPrivateKey, utxos: selection.utxos)
        return (transaction: signedTx, selectedUtxos: selection.utxos, outputAmount: selection.outputAmount)
    }

    /// Build a payment transaction
    /// Uses same encoding as contextual messages (wrapPayloads=true, verboseData=true, legacyVersionByte=true)
    static func buildPaymentTx(
        from senderAddress: String,
        to recipientAddress: String,
        amount: UInt64,
        note: String,
        senderPrivateKey: Data,
        recipientPublicKey: Data,
        utxos: [UTXO],
        changeAddress: String? = nil,
        /// Extra priority fee on top of the computed base fee (Fast/Priority tiers). Covered by
        /// input selection and left unclaimed by the outputs, so it becomes miner fee.
        extraFeeSompi: UInt64 = 0,
        /// The transaction's payload instead of `kchat:1:pay:` + the sealed note (a KaPosts tip).
        payloadOverride: Data? = nil
    ) throws -> KaspaRpcTransaction {
        guard amount > 0 else {
            throw KasiaError.networkError("Amount must be greater than zero")
        }
        let (_, coverOverflow) = amount.addingReportingOverflow(extraFeeSompi)
        guard !coverOverflow else {
            throw KasiaError.networkError("Amount plus priority fee overflows")
        }

        #if DEBUG
        AppLog.log("[TxBuilder] Building payment transaction:")
        AppLog.log("[TxBuilder]   from: …%@", String(senderAddress.suffix(8)))
        AppLog.log("[TxBuilder]   to: …%@", String(recipientAddress.suffix(8)))
        AppLog.log("[TxBuilder]   amount: %llu sompi", amount)
        #endif

        // Build payment payload (encrypted hex under kchat:1:pay:), or the caller's own (a
        // KaPosts tip carries its sealed record inside a signed `kchat:1:tip:` payload)
        let paymentPayload = try payloadOverride ?? buildPaymentPayload(message: note, amount: amount, recipientPublicKey: recipientPublicKey, senderPrivateKey: senderPrivateKey)
        #if DEBUG
        AppLog.log("[TxBuilder]   payload size: %d bytes", paymentPayload.count)
        AppLog.log("[TxBuilder]   payload hex (first 100): %@", paymentPayload.prefix(100).map { String(format: "%02x", $0) }.joined())
        #endif

        guard let recipientScriptPubKey = KaspaAddress.scriptPublicKey(from: recipientAddress) else {
            throw KasiaError.invalidAddress
        }
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: senderAddress) else {
            throw KasiaError.invalidAddress
        }
        // The change output is priced at ITS OWN script: change to a fresh quantum (KIP-22)
        // slot is a 35-byte P2SH script, a byte longer than P2PK - 11 mass grams the fee must
        // cover, and the fee is the network minimum per gram (KaspaFeePolicy).
        let changeScriptPubKey: Data
        if let changeAddress {
            guard let script = KaspaAddress.scriptPublicKey(from: changeAddress) else {
                throw KasiaError.invalidAddress
            }
            changeScriptPubKey = script
        } else {
            changeScriptPubKey = senderScriptPubKey
        }

        // The amount and the priority tip go in separately, as in buildPlainTransferTx, so the
        // storage-mass check and the change-fold rule see the real outputs [amount, change] and
        // match estimatePaymentFeeEstimate. The tip stays unclaimed by outputs: miner fee.
        let selection = try selectUtxosForPayment(
            utxos: utxos,
            amount: amount,
            payload: paymentPayload,
            recipientScriptPubKey: recipientScriptPubKey,
            senderScriptPubKey: changeScriptPubKey,
            extraFeeSompi: extraFeeSompi
        )

        #if DEBUG
        var selectedTotal: UInt64 = 0
        var selectedTotalOverflow = false
        for utxo in selection.utxos {
            let (next, overflow) = selectedTotal.addingReportingOverflow(utxo.amount)
            if overflow {
                selectedTotalOverflow = true
                break
            }
            selectedTotal = next
        }
        let totalForLog = selectedTotalOverflow ? "overflow" : String(selectedTotal)
        AppLog.log("[TxBuilder]   selected %d UTXOs, total input: %@, change: %llu", selection.utxos.count, totalForLog, selection.change)
        #endif

        var outputs: [KaspaRpcTransactionOutput] = [
            KaspaRpcTransactionOutput(
                value: amount,
                scriptPublicKey: KaspaScriptPublicKey(version: 0, script: recipientScriptPubKey)
            )
        ]
        if selection.keepsChange(withRecipientAmount: amount) {
            outputs.append(KaspaRpcTransactionOutput(
                value: selection.change,
                scriptPublicKey: KaspaScriptPublicKey(version: 0, script: changeScriptPubKey)
            ))
        }

        #if DEBUG
        AppLog.log("[TxBuilder]   %d outputs: %@", outputs.count, outputs.map { String($0.value) }.joined(separator: ", "))
        #endif

        let unsignedTx = KaspaRpcTransaction(
            version: 0,
            inputs: selection.utxos.map { utxo in
                KaspaRpcTransactionInput(
                    previousOutpoint: utxo.outpoint,
                    signatureScript: Data(),
                    sequence: 0,
                    sigOpCount: 1
                )
            },
            outputs: outputs,
            lockTime: 0,
            subnetworkId: standardSubnetworkId,
            gas: 0,
            payload: paymentPayload
        )

        let signedTx = try signTransaction(unsignedTx, privateKey: senderPrivateKey, utxos: selection.utxos)
        return signedTx
    }

    /// Build a plain KAS transfer transaction — no KaChat protocol payload, just a payment
    /// to an arbitrary address (used by the Profile "Withdraw Kaspa" flow). Reuses the same
    /// UTXO-selection/fee/signing machinery as buildPaymentTx, just without requiring a
    /// recipient public key or attaching an encrypted payload.
    static func buildPlainTransferTx(
        from senderAddress: String,
        to recipientAddress: String,
        amount: UInt64,
        senderPrivateKey: Data,
        utxos: [UTXO],
        manualUtxos: [UTXO]? = nil,
        extraFeeSompi: UInt64 = 0,
        changeAddress: String? = nil,
        virtualDaaScore: UInt64? = nil,
        /// KIP-22 (quantum-safe) sender: its redeem script, pushed after each signature and
        /// priced into the fee.
        senderRedeemScript: Data? = nil
    ) throws -> KaspaRpcTransaction {
        let signatureScriptSize = senderRedeemScript.map { 66 + canonicalPushDataSize($0.count) } ?? 66
        guard amount > 0 else {
            throw KasiaError.networkError("Amount must be greater than zero")
        }

        guard let recipientScriptPubKey = KaspaAddress.scriptPublicKey(from: recipientAddress) else {
            throw KasiaError.invalidAddress
        }
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: senderAddress) else {
            throw KasiaError.invalidAddress
        }
        // The change output is priced at ITS OWN script: change to a fresh quantum (KIP-22)
        // slot is a 35-byte P2SH script, a byte longer than P2PK - 11 mass grams the fee must
        // cover, and the fee is the network minimum per gram (KaspaFeePolicy).
        let changeScriptPubKey: Data
        if let changeAddress {
            guard let script = KaspaAddress.scriptPublicKey(from: changeAddress) else {
                throw KasiaError.invalidAddress
            }
            changeScriptPubKey = script
        } else {
            changeScriptPubKey = senderScriptPubKey
        }

        let selection: PaymentSelection
        if let manualUtxos, !manualUtxos.isEmpty {
            selection = try selectManualUtxosForPayment(
                utxos: manualUtxos,
                amount: amount,
                payload: Data(),
                recipientScriptPubKey: recipientScriptPubKey,
                senderScriptPubKey: changeScriptPubKey,
                extraFeeSompi: extraFeeSompi,
                virtualDaaScore: virtualDaaScore,
                signatureScriptSize: signatureScriptSize
            )
        } else {
            selection = try selectUtxosForPayment(
                utxos: utxos,
                amount: amount,
                payload: Data(),
                recipientScriptPubKey: recipientScriptPubKey,
                senderScriptPubKey: changeScriptPubKey,
                extraFeeSompi: extraFeeSompi,
                virtualDaaScore: virtualDaaScore,
                signatureScriptSize: signatureScriptSize
            )
        }

        var outputs: [KaspaRpcTransactionOutput] = [
            KaspaRpcTransactionOutput(
                value: amount,
                scriptPublicKey: KaspaScriptPublicKey(version: 0, script: recipientScriptPubKey)
            )
        ]
        if selection.keepsChange(withRecipientAmount: amount) {
            outputs.append(KaspaRpcTransactionOutput(
                value: selection.change,
                scriptPublicKey: KaspaScriptPublicKey(version: 0, script: changeScriptPubKey)
            ))
        }

        let unsignedTx = KaspaRpcTransaction(
            version: 0,
            inputs: selection.utxos.map { utxo in
                KaspaRpcTransactionInput(
                    previousOutpoint: utxo.outpoint,
                    signatureScript: Data(),
                    sequence: 0,
                    sigOpCount: 1
                )
            },
            outputs: outputs,
            lockTime: 0,
            subnetworkId: standardSubnetworkId,
            gas: 0,
            payload: Data()
        )

        return try signTransaction(unsignedTx, privateKey: senderPrivateKey, utxos: selection.utxos,
                                   redeemScript: senderRedeemScript)
    }

    /// Estimate fee for a plain transfer (no payload). `extraFeeSompi` is the same optional
    /// priority tip accepted by buildPlainTransferTx, reflected here so the UI can show the
    /// real total the user will pay before sending.
    /// Kaspa coinbase (mining-reward) maturity, in DAA-score units. Matches Kaspa consensus and
    /// Kaspium (which uses the same 1000).
    static let coinbaseMaturity: UInt64 = 1000

    /// A mining reward the network doesn't let anyone spend yet, or one nobody can say about.
    static func isYoungReward(_ utxo: UTXO, virtualDaaScore: UInt64?) -> Bool {
        guard utxo.isCoinbase else { return false }
        guard let virtualDaaScore else { return true }
        // overflow (a nonsense DAA score from a node) counts as not yet mature
        let (matureAt, overflow) = utxo.blockDaaScore.addingReportingOverflow(coinbaseMaturity)
        return overflow || matureAt >= virtualDaaScore
    }

    /// Filters a candidate UTXO set to what a transaction may actually spend. Non-coinbase UTXOs
    /// always qualify; coinbase (mining rewards) only once matured (`blockDaaScore + coinbaseMaturity
    /// < virtualDaaScore`). When `virtualDaaScore` is nil the builder keeps its long-standing
    /// conservative behavior of excluding coinbase entirely - callers that want to spend mining
    /// rewards must supply the current virtual DAA score.
    static func spendableForBuild(_ utxos: [UTXO], virtualDaaScore: UInt64?) -> [UTXO] {
        // A coin a scheduled KaPost is waiting to spend is not available (KaPostsScheduledStore).
        // A coin read from the REST API is shown, never spent: it can't say whether a covenant binds it (audit
        // 2026-12-07-4 M3, every builder that goes through here).
        KaPostsScheduledStore.filterReserved(utxos).filter { utxo in
            guard !utxo.fromRest else { return false }
            guard utxo.isCoinbase else { return true }
            guard let vds = virtualDaaScore else { return false }
            // overflow (a nonsense DAA score from a node) counts as not yet mature
            let (matureAt, overflow) = utxo.blockDaaScore.addingReportingOverflow(coinbaseMaturity)
            return !overflow && matureAt < vds
        }
    }

    static func estimatePlainTransferFee(
        utxos: [UTXO],
        amount: UInt64,
        recipientScriptPubKey: Data,
        senderScriptPubKey: Data,
        manualUtxos: [UTXO]? = nil,
        extraFeeSompi: UInt64 = 0,
        virtualDaaScore: UInt64? = nil,
        signatureScriptSize: Int = 66
    ) throws -> SendFeeEstimate {
        let selection: PaymentSelection
        if let manualUtxos, !manualUtxos.isEmpty {
            selection = try selectManualUtxosForPayment(
                utxos: manualUtxos,
                amount: amount,
                payload: Data(),
                recipientScriptPubKey: recipientScriptPubKey,
                senderScriptPubKey: senderScriptPubKey,
                extraFeeSompi: extraFeeSompi,
                virtualDaaScore: virtualDaaScore,
                signatureScriptSize: signatureScriptSize
            )
        } else {
            selection = try selectUtxosForPayment(
                utxos: utxos,
                amount: amount,
                payload: Data(),
                recipientScriptPubKey: recipientScriptPubKey,
                senderScriptPubKey: senderScriptPubKey,
                extraFeeSompi: extraFeeSompi,
                virtualDaaScore: virtualDaaScore,
                signatureScriptSize: signatureScriptSize
            )
        }
        var outputs: [KaspaRpcTransactionOutput] = [
            KaspaRpcTransactionOutput(value: amount, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: recipientScriptPubKey))
        ]
        if selection.keepsChange(withRecipientAmount: amount) {
            outputs.append(KaspaRpcTransactionOutput(value: selection.change, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)))
        }
        // The selector spends a 3-sompi buffer on top of the minimum fee (`selectUtxosForPayment`);
        // it is part of what the send pays, so it is part of the fee shown.
        return SendFeeEstimate(
            networkFee: estimateFee(payload: Data(), inputCount: selection.utxos.count, outputs: outputs,
                                    signatureScriptSize: signatureScriptSize) + 3 + extraFeeSompi,
            foldedChange: selection.keepsChange(withRecipientAmount: amount) ? 0 : selection.change,
            spentOutpoints: Set(selection.utxos.map { "\($0.outpoint.transactionId):\($0.outpoint.index)" })
        )
    }

    /// Estimate payment fee based on payload and utxo set
    /// With `extraFeeSompi` (a Fast / Priority / custom fee), the coins are picked and the change
    /// worked out with it, as the send does; the network fee returned includes it.
    static func estimatePaymentFee(utxos: [UTXO], payload: Data, amount: UInt64, recipientScriptPubKey: Data, senderScriptPubKey: Data, extraFeeSompi: UInt64 = 0, signatureScriptSize: Int = 66) throws -> SendFeeEstimate {
        let selection = try selectUtxosForPayment(
            utxos: utxos,
            amount: amount,
            payload: payload,
            recipientScriptPubKey: recipientScriptPubKey,
            senderScriptPubKey: senderScriptPubKey,
            extraFeeSompi: extraFeeSompi,
            signatureScriptSize: signatureScriptSize
        )

        var outputs: [KaspaRpcTransactionOutput] = [
            KaspaRpcTransactionOutput(
                value: amount,
                scriptPublicKey: KaspaScriptPublicKey(version: 0, script: recipientScriptPubKey)
            )
        ]
        if selection.keepsChange(withRecipientAmount: amount) {
            outputs.append(KaspaRpcTransactionOutput(
                value: selection.change,
                scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
            ))
        }

        // with the selector's 3-sompi buffer, which the send pays too (see `estimatePlainTransferFee`)
        return SendFeeEstimate(
            networkFee: estimateFee(payload: payload, inputCount: selection.utxos.count, outputs: outputs,
                                    signatureScriptSize: signatureScriptSize) + 3 + extraFeeSompi,
            foldedChange: selection.keepsChange(withRecipientAmount: amount) ? 0 : selection.change
        )
    }

    /// Estimate fee for send-all transaction (all UTXOs, single output, no change).
    /// With no payload (a Max withdrawal, a Compound) it is priced as the one-output transaction
    /// the send builds: `selectUtxosForPayment` / `selectManualUtxosForPayment` then find no room
    /// for change and charge exactly this no-change fee (+3, + the extra), so the amount it leaves
    /// is spendable to the sompi. Priced with a change output it over-paid that output's mass,
    /// folded into the fee. With a payload (a chat payment) the payload priced here can differ from
    /// the one sent (its sealed amount, a tip's fields), so those keep the change output's slack.
    static func estimateSendAllFee(
        utxos: [UTXO],
        payload: Data,
        recipientScriptPubKey: Data,
        senderScriptPubKey: Data,
        manualUtxos: [UTXO]? = nil,
        extraFeeSompi: UInt64 = 0,
        virtualDaaScore: UInt64? = nil,
        signatureScriptSize: Int = 66
    ) -> UInt64 {
        // With coin control active, "max" means "max spendable from the selected UTXOs", not
        // from the whole address - use exactly the manual set instead of every spendable UTXO.
        let spendable = spendableForBuild(manualUtxos?.isEmpty == false ? manualUtxos! : utxos, virtualDaaScore: virtualDaaScore)
        var outputs = [
            KaspaRpcTransactionOutput(value: 0, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: recipientScriptPubKey))
        ]
        if !payload.isEmpty {
            outputs.append(KaspaRpcTransactionOutput(value: 0, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)))
        }
        return estimateFee(payload: payload, inputCount: spendable.count, outputs: outputs,
                           signatureScriptSize: signatureScriptSize) + 3 + extraFeeSompi
    }

    /// Build the contextual message payload used by Kasia transactions
    /// `inboxTag` makes it a first-contact message, `kchat:1:dm:<tag>:<alias>:<sealed>` - the
    /// same message, also filed by the recipient's inbox tag so they can find it without knowing
    /// the sender (NO_HANDSHAKE_MESSAGING.md). Nil writes the plain `comm` form.
    static func buildContextualMessagePayload(
        alias: String,
        message: String,
        recipientPublicKey: Data,
        inboxTag: String? = nil,
        /// The message's sender, so the seed can read it back (`KasiaCipher.decryptSent`). Only a
        /// real send needs it: the size is the same, so pricing one leaves it out.
        senderPrivateKey: Data? = nil,
        sender: String? = nil
    ) throws -> Data {
        let encryptedPayload = try encryptContextualMessage(
            alias: alias,
            content: message,
            recipientPublicKey: recipientPublicKey,
            senderPrivateKey: senderPrivateKey,
            sender: sender
        )
        return buildKasiaPayload(
            type: .contextualMessage,
            alias: alias,
            payload: encryptedPayload,
            inboxTag: inboxTag
        )
    }

    /// Build a handshake transaction
    static func buildHandshakeTx(
        from senderAddress: String,
        to recipientAddress: String,
        alias: String,
        conversationId: String?,
        isResponse: Bool,
        senderPrivateKey: Data,
        recipientPublicKey: Data,
        utxos: [UTXO]
    ) throws -> KaspaRpcTransaction {
        let encryptedHandshake = try encryptHandshakePayload(
            alias: alias,
            recipientAddress: recipientAddress,
            conversationId: conversationId,
            isResponse: isResponse ? true : nil,
            recipientPublicKey: recipientPublicKey
        )

        // Payload format: hex("kchat:1:handshake:") + <encrypted_hex> (legacy root ciph_msg:1: is read too)
        let prefixHex = hexString(from: "kchat:1:handshake:")
        let payloadHex = prefixHex + encryptedHandshake.toBytes().hexString
        let kasiaPayload = Data(hexString: payloadHex) ?? Data()

        let (selectedUtxos, totalInput) = try selectUtxos(utxos, requiredAmount: 1)

        guard let recipientScriptPubKey = KaspaAddress.scriptPublicKey(from: recipientAddress) else {
            throw KasiaError.invalidAddress
        }
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: senderAddress) else {
            throw KasiaError.invalidAddress
        }

        let recipientTemplate = KaspaRpcTransactionOutput(
            value: handshakeAmount,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: recipientScriptPubKey)
        )
        let changeTemplate = KaspaRpcTransactionOutput(
            value: 0,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
        )
        // Output values do not change the estimate, so the templates serve both shapes.
        let feeWithChange = estimateFee(
            payload: kasiaPayload,
            inputCount: selectedUtxos.count,
            outputs: [recipientTemplate, changeTemplate]
        ) + 3 // small buffer to avoid under-fee rejection
        let feeNoChange = estimateFee(
            payload: kasiaPayload,
            inputCount: selectedUtxos.count,
            outputs: [recipientTemplate]
        ) + 3 // small buffer to avoid under-fee rejection
        let inputAmounts = selectedUtxos.map(\.amount)

        // Decide the shape by what actually fits under KIP-9 (see `storageMass`), in order of
        // preference: the full handshake with change, the full handshake with the remainder
        // as fee, and - new - a handshake reduced to what is left after the fee.
        //
        // The last shape exists for the account whose only coin IS a handshake: someone sent
        // them 0.2 KAS to open a conversation, and 0.2 KAS is exactly the handshake amount, so
        // there was never room for a fee. That account could not accept the request that funded
        // it. A handshake is recognised by its payload, not its amount, so one carrying a little
        // under 0.2 KAS opens the conversation just as well.
        var handshakeValue = handshakeAmount
        var changeValue: UInt64 = 0

        if totalInput > handshakeAmount + feeWithChange,
           fitsStorageMass(inputAmounts: inputAmounts, outputAmounts: [handshakeAmount, totalInput - handshakeAmount - feeWithChange]) {
            changeValue = totalInput - handshakeAmount - feeWithChange
        } else if totalInput > handshakeAmount + feeNoChange {
            // The remainder can't stand as its own output. Only a dust-sized one may go to the
            // fee, as on payments; a bigger one would be real money given to the miners.
            guard totalInput - handshakeAmount - feeNoChange <= maxFoldedChangeSompi else {
                throw KasiaError.networkError(smallSendMassMessage)
            }
        } else if totalInput > feeNoChange,
                  fitsStorageMass(inputAmounts: inputAmounts, outputAmounts: [totalInput - feeNoChange]) {
            handshakeValue = totalInput - feeNoChange
        } else {
            throw KasiaError.networkError("Insufficient funds for handshake")
        }

        var outputs: [KaspaRpcTransactionOutput] = [
            KaspaRpcTransactionOutput(
                value: handshakeValue,
                scriptPublicKey: KaspaScriptPublicKey(version: 0, script: recipientScriptPubKey)
            )
        ]
        if changeValue > 0 {
            outputs.append(KaspaRpcTransactionOutput(
                value: changeValue,
                scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
            ))
        }

        let unsignedTx = KaspaRpcTransaction(
            version: 0,
            inputs: selectedUtxos.map { utxo in
                KaspaRpcTransactionInput(
                    previousOutpoint: utxo.outpoint,
                    signatureScript: Data(),
                    sequence: 0,
                    sigOpCount: 1
                )
            },
            outputs: outputs,
            lockTime: 0,
            subnetworkId: standardSubnetworkId,
            gas: 0,
            payload: kasiaPayload
        )

        return try signTransaction(unsignedTx, privateKey: senderPrivateKey, utxos: selectedUtxos)
    }

    /// Build a self-stash transaction to persist handshake metadata on-chain (saved_handshake)
    static func buildHandshakeSelfStashTx(
        from senderAddress: String,
        partnerAddress: String,
        ourAlias: String,
        theirAlias: String?,
        isResponse: Bool,
        senderPrivateKey: Data,
        utxos: [UTXO]
    ) throws -> KaspaRpcTransaction {
        // Encrypted to ourselves in `buildSavedHandshakeStashTx`.
        let payloadDict: [String: Any?] = [
            "type": "handshake",
            "alias": ourAlias,
            "timestamp": UInt64(Date().timeIntervalSince1970 * 1000),
            "version": 1,
            "theirAlias": theirAlias,
            "partnerAddress": partnerAddress,
            "recipientAddress": partnerAddress,
            "isResponse": isResponse ? true : nil
        ]

        return try buildSavedHandshakeStashTx(
            payloadDict: payloadDict.compactMapValues { $0 },
            from: senderAddress,
            senderPrivateKey: senderPrivateKey,
            utxos: utxos
        )
    }

    /// A contact-only self-stash note for a chat that never had a handshake (deterministic
    /// aliases): just the partner's address, encrypted to ourselves, so a fresh import of this
    /// seed learns the chat exists. No alias fields - `fetchSavedHandshakes` derives the
    /// deterministic pair from the address (`ensureRoutingState`), and without an alias this is
    /// never mistaken for a legacy handshake's routing. Same `saved_handshake` scope as handshake
    /// notes so every version's recovery scan reads it; same shape on chain - a transaction to
    /// ourselves, fee only, the partner nowhere in it.
    static func buildContactSelfStashTx(
        from senderAddress: String,
        partnerAddress: String,
        senderPrivateKey: Data,
        utxos: [UTXO]
    ) throws -> KaspaRpcTransaction {
        let payloadDict: [String: Any] = [
            "type": "contact",
            "timestamp": UInt64(Date().timeIntervalSince1970 * 1000),
            "version": 1,
            "partnerAddress": partnerAddress,
            "recipientAddress": partnerAddress
        ]
        return try buildSavedHandshakeStashTx(
            payloadDict: payloadDict,
            from: senderAddress,
            senderPrivateKey: senderPrivateKey,
            utxos: utxos
        )
    }

    /// Encrypts `payloadDict` to the sender and wraps it as a `saved_handshake` self-stash
    /// transaction back to the sender's own address.
    private static func buildSavedHandshakeStashTx(
        payloadDict sanitized: [String: Any],
        from senderAddress: String,
        senderPrivateKey: Data,
        utxos: [UTXO]
    ) throws -> KaspaRpcTransaction {
        guard let senderPubKey = KaspaAddress.publicKey(from: senderAddress) else {
            throw KasiaError.invalidAddress
        }
        let payloadData = try JSONSerialization.data(withJSONObject: sanitized, options: [])
        guard let payloadString = String(data: payloadData, encoding: .utf8) else {
            throw KasiaError.encryptionError("Failed to encode self-stash payload")
        }

        // sealed with the account's own key from its words when quantum-safe sending is on (type 3): only this account's
        // devices read it, and a quantum computer can't
        let encryptedHex: String
        if QuantumSafe.sends, let selfKey = QuantumSafeAccount.selfKey(for: senderAddress),
           let sealed = try? QuantumSafeCipher.sealSelf(payloadData, selfKey: selfKey) {
            encryptedHex = sealed.hexString
        } else {
            encryptedHex = try KasiaCipher.encrypt(payloadString, recipientPublicKey: senderPubKey).toBytes().hexString
        }

        // Payload format: hex("kchat:1:self_stash:") + hex("saved_handshake:") + <hex encrypted bytes>
        // (`ciph_msg:1:` is the legacy root: read, never written)
        let prefixHex = hexString(from: "kchat:1:self_stash:")
        let scopeHex = hexString(from: "\(selfStashScope):")
        let payloadHex = prefixHex + scopeHex + encryptedHex
        let payload = Data(hexString: payloadHex) ?? Data()
        return try buildSelfStashPayloadTx(payload: payload, from: senderAddress, senderPrivateKey: senderPrivateKey, utxos: utxos)
    }

    /// A self-send carrying `payload` (a self-stash note: a saved handshake, or a quantum-safe key record), fee only,
    /// everything back to `senderAddress`.
    static func buildSelfStashPayloadTx(
        payload: Data,
        from senderAddress: String,
        senderPrivateKey: Data,
        utxos: [UTXO]
    ) throws -> KaspaRpcTransaction {
        // UTXO selection (no amount spend, just fee)
        let (selectedUtxos, totalInput) = try selectUtxos(utxos, requiredAmount: 1)
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: senderAddress) else {
            throw KasiaError.invalidAddress
        }

        // Single output back to self
        let outputTemplate = KaspaRpcTransactionOutput(
            value: 0,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
        )

        let baseFee = estimateFee(
            payload: payload,
            inputCount: selectedUtxos.count,
            outputs: [outputTemplate]
        )
        let fee = baseFee + 3 // small buffer to avoid under-fee rejection

        guard totalInput > fee else {
            throw KasiaError.networkError("Insufficient funds for self-stash fee")
        }

        let changeAmount = totalInput - fee
        let output = KaspaRpcTransactionOutput(
            value: changeAmount,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
        )

        let unsignedTx = KaspaRpcTransaction(
            version: 0,
            inputs: selectedUtxos.map { utxo in
                KaspaRpcTransactionInput(
                    previousOutpoint: utxo.outpoint,
                    signatureScript: Data(),
                    sequence: 0,
                    sigOpCount: 1
                )
            },
            outputs: [output],
            lockTime: 0,
            subnetworkId: standardSubnetworkId,
            gas: 0,
            payload: payload
        )

        return try signTransaction(unsignedTx, privateKey: senderPrivateKey, utxos: selectedUtxos)
    }

    // MARK: - KNS reveal recovery

    // KNS is gone from K (2026-11-23), but a KNS commit whose reveal failed still holds coins that
    // only its saved redeem script can spend: `KNSRevealRecovery` finishes those reveals, which
    // returns the coins (audit 2026-11-24 #4). Nothing here starts a new KNS commit.

    struct KNSCommitContext {
        let redeemScript: Data
        let commitAddress: String
        let commitScriptPubKey: Data
        let commitAmountSompi: UInt64
        let revealAmountSompi: UInt64
        let commitOutputIndex: UInt32
    }

    /// Build reveal transaction that spends the commit output and reveals KNS data. The
    /// commit output's redeem script requires a signature from `ownerAddress`'s key (the
    /// identity address — see buildKNSAddProfileCommitTx), so `ownerPrivateKey` must always
    /// be that key regardless of which address funded the commit. `changeAddress` is where
    /// any leftover value (commit amount minus reveal amount minus fee) lands — pass the
    /// funding/spending address here so leftover value returns to spending, not identity.
    static func buildKNSAddProfileRevealTx(
        ownerAddress: String,
        ownerPrivateKey: Data,
        changeAddress: String,
        commitTxId: String,
        commitContext: KNSCommitContext,
        revealTargetAddress: String? = nil,
        revealPriorityFeeSompi: UInt64 = 2_000_000
    ) throws -> KaspaRpcTransaction {
        let targetAddress = revealTargetAddress ?? ownerAddress

        guard let targetScriptPubKey = KaspaAddress.scriptPublicKey(from: targetAddress) else {
            throw KasiaError.invalidAddress
        }
        guard let changeScriptPubKey = KaspaAddress.scriptPublicKey(from: changeAddress) else {
            throw KasiaError.invalidAddress
        }

        let recipientOutput: KaspaRpcTransactionOutput? = commitContext.revealAmountSompi > 0
            ? KaspaRpcTransactionOutput(
                value: commitContext.revealAmountSompi,
                scriptPublicKey: KaspaScriptPublicKey(version: 0, script: targetScriptPubKey)
            )
            : nil

        // Signature script is push(sig+hashtype) + push(redeemScript)
        let signatureScriptSize = 66 + canonicalPushDataSize(commitContext.redeemScript.count)
        let baseOutputs = recipientOutput.map { [$0] } ?? []
        let feeWithChange = estimateFee(
            payload: Data(),
            inputCount: 1,
            outputs: baseOutputs + [
                KaspaRpcTransactionOutput(
                    value: 0,
                    scriptPublicKey: KaspaScriptPublicKey(version: 0, script: changeScriptPubKey)
                )
            ],
            signatureScriptSize: signatureScriptSize
        ) + revealPriorityFeeSompi

        guard commitContext.commitAmountSompi >= commitContext.revealAmountSompi,
              commitContext.commitAmountSompi - commitContext.revealAmountSompi >= feeWithChange else {
            throw KasiaError.networkError("KNS reveal amount cannot be covered by commit output")
        }

        var outputs: [KaspaRpcTransactionOutput] = baseOutputs
        var change = commitContext.commitAmountSompi - commitContext.revealAmountSompi - feeWithChange

        // The reveal spends exactly one input, the commit output, so the shape is fully known
        // here: that input against the reveal output (if any) plus this change.
        let revealInputs = [commitContext.commitAmountSompi]
        if fitsStorageMass(inputAmounts: revealInputs, outputAmounts: baseOutputs.map(\.value) + [change]) {
            outputs.append(
                KaspaRpcTransactionOutput(
                    value: change,
                    scriptPublicKey: KaspaScriptPublicKey(version: 0, script: changeScriptPubKey)
                )
            )
        } else {
            let feeNoChange = estimateFee(
                payload: Data(),
                inputCount: 1,
                outputs: baseOutputs,
                signatureScriptSize: signatureScriptSize
            ) + revealPriorityFeeSompi
            guard commitContext.commitAmountSompi >= commitContext.revealAmountSompi,
                  commitContext.commitAmountSompi - commitContext.revealAmountSompi >= feeNoChange else {
                throw KasiaError.networkError("Insufficient commit amount for KNS reveal fee")
            }
            change = commitContext.commitAmountSompi - commitContext.revealAmountSompi - feeNoChange
            if fitsStorageMass(inputAmounts: revealInputs, outputAmounts: baseOutputs.map(\.value) + [change]) {
                outputs.append(
                    KaspaRpcTransactionOutput(
                        value: change,
                        scriptPublicKey: KaspaScriptPublicKey(version: 0, script: changeScriptPubKey)
                    )
                )
            }
        }

        guard !outputs.isEmpty else {
            throw KasiaError.networkError("KNS reveal transaction has no spendable outputs after fees")
        }

        let unsignedTx = KaspaRpcTransaction(
            version: 0,
            inputs: [
                KaspaRpcTransactionInput(
                    previousOutpoint: UTXO.Outpoint(
                        transactionId: commitTxId,
                        index: commitContext.commitOutputIndex
                    ),
                    signatureScript: Data(),
                    sequence: 0,
                    sigOpCount: 1
                )
            ],
            outputs: outputs,
            lockTime: 0,
            subnetworkId: standardSubnetworkId,
            gas: 0,
            payload: Data()
        )

        return try signKNSRevealTransaction(
            unsignedTx,
            privateKey: ownerPrivateKey,
            utxoScriptPubKey: commitContext.commitScriptPubKey,
            redeemScript: commitContext.redeemScript,
            commitAmountSompi: commitContext.commitAmountSompi
        )
    }

    /// Spends everything on one of K's own contract addresses to one output, the fee out of it: each input is
    /// signed, then the contract's dispatch tag, then its script. `sigOps` is what the script holds, not what runs.
    static func buildContractSpend(coins: [UTXO], redeem: Data, lockingScript: Data, tag: Data, sigOps: UInt8,
                                   lockTime: UInt64, to address: String, privateKey: Data) throws -> KaspaRpcTransaction {
        guard let target = KaspaAddress.scriptPublicKey(from: address) else { throw KasiaError.invalidAddress }
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        return try buildContractSpend(coins: coins, redeem: redeem, lockingScript: lockingScript, arguments: Data(), tag: tag, sigOps: sigOps,
                                      lockTime: lockTime, sequence: 0, payload: Data(), privateKey: privateKey) { fee in
            total > fee ? [(total - fee, target)] : nil
        }
    }

    /// Spends coins of one contract. Each signature script is `arguments` (already pushed), the signature unless
    /// `privateKey` is nil, `tag`, then the script itself. `outputs` is asked with the network fee, and answers nil
    /// when there isn't enough for it.
    static func buildContractSpend(coins: [UTXO], redeem: Data, lockingScript: Data, arguments: Data, tag: Data, sigOps: UInt8,
                                   lockTime: UInt64, sequence: UInt64, payload: Data, privateKey: Data?,
                                   outputs: (UInt64) -> [(value: UInt64, script: Data)]?) throws -> KaspaRpcTransaction {
        try buildContractSpend(coins: coins.map { ($0, redeem, lockingScript) }, arguments: arguments, tag: tag, sigOps: sigOps, lockTime: lockTime,
                               sequence: sequence, payload: payload, privateKey: privateKey, outputs: outputs)
    }

    /// The same for coins of several contracts that take the same arguments, each with its own script: an inheritance vault's,
    /// whose script changes with the day it ends (`Inheritance`).
    static func buildContractSpend(coins pieces: [(coin: UTXO, redeem: Data, lockingScript: Data)], arguments: Data, tag: Data, sigOps: UInt8,
                                   lockTime: UInt64, sequence: UInt64, payload: Data, privateKey: Data?,
                                   outputs: (UInt64) -> [(value: UInt64, script: Data)]?) throws -> KaspaRpcTransaction {
        guard !pieces.isEmpty else { throw KasiaError.networkError("No coins to spend") }
        let coins = pieces.map(\.coin)
        // any length: the network took the 520-byte limit on one piece of a script away with covenants
        // no tag: a key behind its hash (KIP-22), not a contract
        let entry = tag.isEmpty ? Data() : Data([UInt8(tag.count)]) + tag
        let tails = pieces.map { entry + KachatNames.Codec.pushData($0.redeem) }
        func transaction(_ outputs: [(value: UInt64, script: Data)], scripts: [Data]) -> KaspaRpcTransaction {
            KaspaRpcTransaction(
                version: 0,
                inputs: zip(coins, scripts).map { coin, script in
                    KaspaRpcTransactionInput(previousOutpoint: coin.outpoint, signatureScript: script, sequence: sequence, sigOpCount: sigOps)
                },
                outputs: outputs.map { KaspaRpcTransactionOutput(value: $0.value, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: $0.script)) },
                lockTime: lockTime, subnetworkId: standardSubnetworkId, gas: 0, payload: payload
            )
        }
        let tooSmall = KasiaError.networkError("Amount is too small to cover the network fee")
        guard let free = outputs(0) else { throw tooSmall }
        let sized = transaction(free, scripts: tails.map { arguments + (privateKey == nil ? Data() : Data(repeating: 0, count: 66)) + $0 })
        let fee = KaspaFeePolicy.minimumStandardFee(
            computeMass: computeComputeMass(version: 0, inputs: sized.inputs, outputs: sized.outputs, payload: payload),
            estimatedTransactionBytes: estimateTransactionByteCount(version: 0, inputs: sized.inputs, outputs: sized.outputs, payload: payload)
        )
        guard let paid = outputs(fee), fitsStorageMass(inputAmounts: coins.map(\.amount), outputAmounts: paid.map(\.value)) else { throw tooSmall }
        guard let privateKey else { return transaction(paid, scripts: tails.map { arguments + $0 }) }
        let unsigned = transaction(paid, scripts: coins.map { _ in Data() })
        let key = try P256K.Schnorr.PrivateKey(dataRepresentation: privateKey)
        let scripts = try pieces.enumerated().map { index, piece -> Data in
            var sighash = [UInt8](try computeSighash(transaction: unsigned, inputIndex: index, utxoScriptPubKey: piece.lockingScript, utxoAmount: piece.coin.amount))
            let signature = try key.signature(message: &sighash, auxiliaryRand: nil)
            for at in sighash.indices { sighash[at] = 0 }
            return arguments + Data([0x41]) + Data(signature.bytes) + Data([0x01]) + tails[index]
        }
        return transaction(paid, scripts: scripts)
    }

    private static func signKNSRevealTransaction(
        _ transaction: KaspaRpcTransaction,
        privateKey: Data,
        utxoScriptPubKey: Data,
        redeemScript: Data,
        commitAmountSompi: UInt64
    ) throws -> KaspaRpcTransaction {
        let schnorrPrivKey = try P256K.Schnorr.PrivateKey(dataRepresentation: privateKey)

        let sighash = try computeSighash(
            transaction: transaction,
            inputIndex: 0,
            utxoScriptPubKey: utxoScriptPubKey,
            utxoAmount: commitAmountSompi
        )
        var sighashBytes = [UInt8](sighash)
        let signature = try schnorrPrivKey.signature(message: &sighashBytes, auxiliaryRand: nil)
        for index in sighashBytes.indices {
            sighashBytes[index] = 0
        }

        var sigScript = Data()
        sigScript.append(0x41) // push 65 bytes (64-byte sig + sighash type)
        sigScript.append(Data(signature.bytes))
        sigScript.append(0x01) // SIGHASH_ALL
        sigScript.append(try buildCanonicalPushData(redeemScript))

        let signedInput = KaspaRpcTransactionInput(
            previousOutpoint: transaction.inputs[0].previousOutpoint,
            signatureScript: sigScript,
            sequence: transaction.inputs[0].sequence,
            sigOpCount: transaction.inputs[0].sigOpCount
        )

        return KaspaRpcTransaction(
            version: transaction.version,
            inputs: [signedInput],
            outputs: transaction.outputs,
            lockTime: transaction.lockTime,
            subnetworkId: transaction.subnetworkId,
            gas: transaction.gas,
            payload: transaction.payload
        )
    }

    // MARK: - Private Methods

    private enum KasiaMessageType {
        case handshake
        case contextualMessage
        case payment
        case selfStash
    }

    /// Build Kasia protocol payload for transaction payload field
    /// Format: kchat:1:<type>:<alias>:<base64_encrypted_payload> (legacy `ciph_msg:1:` is read,
    /// never written)
    /// This goes in the transaction's native payload field, NOT as an OP_RETURN script
    private static func buildKasiaPayload(
        type: KasiaMessageType,
        alias: String?,
        payload: Data,
        inboxTag: String? = nil
    ) -> Data {
        switch type {
        case .handshake:
            // Handshake payload is binary: kchat:1:handshake:<encrypted_bytes>
            var data = Data("kchat:1:handshake:".utf8)
            data.append(payload)
            return data
        case .contextualMessage:
            var protocolString = "kchat:1:comm:"
            if let inboxTag {
                protocolString = ContextualPayloadFormat.dmPrefix + inboxTag + ":"
            }
            if let alias = alias {
                protocolString += alias + ":"
            }
            if let payloadString = String(data: payload, encoding: .utf8) {
                protocolString += payloadString
            }
            return Data(protocolString.utf8)
        case .payment:
            var protocolString = "kchat:1:pay:"
            if let payloadString = String(data: payload, encoding: .utf8) {
                protocolString += payloadString
            }
            return Data(protocolString.utf8)
        case .selfStash:
            var protocolString = "kchat:1:self_stash:"
            if let payloadString = String(data: payload, encoding: .utf8) {
                protocolString += payloadString
            }
            return Data(protocolString.utf8)
        }
    }

    /// Encrypt contextual message for recipient
    private static func encryptContextualMessage(
        alias: String,
        content: String,
        recipientPublicKey: Data,
        senderPrivateKey: Data?,
        sender: String?
    ) throws -> Data {
        // A photo or voice note (media-file JSON with a base64 data URL) travels as the binary
        // media frame - raw bytes, one base64 layer instead of two; everything else as UTF-8
        // text (external client behavior).
        // quantum-safe when the chat has a key, or this text carries its setup (QuantumSafeSealing); the same base64
        // field either way
        let plain = ContextualMediaFrame.frame(forEnvelope: content) ?? Data(content.utf8)
        if let blob = try QuantumSafeSealing.seal(plain, recipientPublicKey: recipientPublicKey, senderPrivateKey: senderPrivateKey, sender: sender) {
            return Data(blob.base64EncodedString().utf8)
        }
        let encrypted: KasiaCipher.EncryptedMessage
        if let frame = ContextualMediaFrame.frame(forEnvelope: content) {
            encrypted = try KasiaCipher.encrypt(data: frame, recipientPublicKey: recipientPublicKey, senderPrivateKey: senderPrivateKey)
        } else {
            encrypted = try KasiaCipher.encrypt(content, recipientPublicKey: recipientPublicKey, senderPrivateKey: senderPrivateKey)
        }

        // Return as base64-encoded string (matching external Kasia format)
        let base64 = encrypted.toBytes().base64EncodedString()
        return Data(base64.utf8)
    }

    /// Encrypt handshake payload for recipient
    private static func encryptHandshakePayload(
        alias: String,
        recipientAddress: String,
        conversationId: String?,
        isResponse: Bool?,
        recipientPublicKey: Data
    ) throws -> KasiaCipher.EncryptedMessage {
        let payload = HandshakePayload(
            type: "handshake",
            alias: alias,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            conversationId: conversationId,
            version: 1,
            recipientAddress: recipientAddress,
            sendToRecipient: true,
            isResponse: isResponse
        )
        guard let payloadData = try? JSONEncoder().encode(payload),
              let payloadString = String(data: payloadData, encoding: .utf8) else {
            throw KasiaError.encryptionError("Failed to encode handshake payload")
        }
        return try KasiaCipher.encrypt(payloadString, recipientPublicKey: recipientPublicKey)
    }

    private struct PaymentSelection {
        let utxos: [UTXO]
        let change: UInt64
        /// The selector's own decision: `change` is a change output, priced with the
        /// with-change fee. False means the remainder was folded into the (no-change) fee.
        let emitChange: Bool

        /// Whether the builder emits `change` as an output. Carried from the selector rather than
        /// re-derived: re-testing the folded remainder (larger than the with-change change by
        /// the fee difference) could pass the storage-mass test in a narrow band and emit a
        /// change output under a fee priced for no change - a node rejection (IOS-018).
        func keepsChange(withRecipientAmount recipientAmount: UInt64) -> Bool {
            emitChange
        }
    }

    private struct ContextualSelection {
        let utxos: [UTXO]
        let totalInput: UInt64
        let fee: UInt64
    }

    private struct MessageCompactionSelection {
        let utxos: [UTXO]
        let outputAmount: UInt64
    }

    /// Select a minimal UTXO set for contextual messages.
    /// Prefers fewer inputs to avoid quickly consuming all confirmed UTXOs.
    private static func selectUtxosForContextualMessage(
        utxos: [UTXO],
        payload: Data,
        senderScriptPubKey: Data,
        feeOverride: UInt64? = nil
    ) throws -> ContextualSelection {
        // A coin a scheduled KaPost is waiting to spend is not available (KaPostsScheduledStore).
        let spendable = KaPostsScheduledStore.filterReserved(utxos).filter { !$0.isCoinbase && $0.isPlainSpendable }
        let pending = spendable
            .filter { $0.blockDaaScore == 0 }
            .sorted { $0.amount > $1.amount }

        guard !spendable.isEmpty else {
            throw KasiaError.networkError("Insufficient funds after fee")
        }

        let outputTemplate = KaspaRpcTransactionOutput(
            value: 0,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
        )

        // A user-set fee (see ChatDetailView/GroupChatDetailView's tappable fee pill) wins over
        // the computed estimate, but never goes below what the network needs (it would be
        // rejected) or above MessageFeeLimit.maxSompi (a typo must not burn a balance).
        let feeFor: (Int) -> UInt64 = { inputCount in
            let minimum = estimateFee(payload: payload, inputCount: inputCount, outputs: [outputTemplate]) + 3
            guard let feeOverride else { return minimum }
            return max(min(feeOverride, MessageFeeLimit.maxSompi), minimum)
        }

        // Prefer chaining on a single pending self-change UTXO when it can cover the fee and the
        // self-spend it leaves behind fits the storage-mass budget.
        let singleInputFee = feeFor(1)
        if let pendingSingle = pending.first(where: {
            $0.amount > singleInputFee
                && fitsStorageMass(inputAmounts: [$0.amount], outputAmounts: [$0.amount - singleInputFee])
        }) {
            return ContextualSelection(utxos: [pendingSingle], totalInput: pendingSingle.amount, fee: singleInputFee)
        }

        // Otherwise, use global largest-first order. This avoids combining many tiny pending UTXOs
        // before trying a larger confirmed one.
        let prioritized = spendable.sorted { lhs, rhs in
            if lhs.amount != rhs.amount {
                return lhs.amount > rhs.amount
            }
            let lhsPending = lhs.blockDaaScore == 0
            let rhsPending = rhs.blockDaaScore == 0
            if lhsPending != rhsPending {
                return lhsPending
            }
            return lhs.outpoint.transactionId > rhs.outpoint.transactionId
        }

        var selected: [UTXO] = []
        var total: UInt64 = 0

        for utxo in prioritized {
            // Many small coins plus a large payload (a voice part) can pass the input count but
            // not the network's mass limit, and the node rejects it after the balance check said
            // yes. Stop at either limit and ask for a compound instead.
            let nextCount = selected.count + 1
            let nextMass = estimateFee(payload: payload, inputCount: nextCount, outputs: [outputTemplate])
                / KaspaFeePolicy.minimumRelayFeePerGramSompi
            if nextCount > maxInputsPerTransaction || nextMass > maxStandardMass {
                throw KasiaError.networkError("This message needs too many coins for one transaction. Use Compound UTXOs on your chatting address, then try again.")
            }
            selected.append(utxo)
            total = try addSompiChecked(total, utxo.amount, context: "contextual selection")

            let fee = feeFor(selected.count)
            guard total > fee else { continue }

            // A message is a self-spend into one output, the cheapest shape KIP-9 has: what
            // matters is the storage mass of this exact transaction, not a flat floor on the
            // output. A wallet holding one 0.2 KAS coin can message (see `storageMass`); the
            // old `> dustThreshold` rule said it could not.
            let outputAmount = total - fee
            if fitsStorageMass(inputAmounts: selected.map(\.amount), outputAmounts: [outputAmount]) {
                return ContextualSelection(utxos: selected, totalInput: total, fee: fee)
            }
        }

        throw KasiaError.networkError("Insufficient funds after fee")
    }

    /// Select minimal UTXOs to cover payment and fee. `extraFeeSompi` is an optional
    /// priority tip added on top of the computed minimum-standard fee, for callers that let
    /// the user pay more during network congestion (e.g. the Withdraw Kaspa fee selector).
    private static func selectUtxosForPayment(
        utxos: [UTXO],
        amount: UInt64,
        payload: Data,
        recipientScriptPubKey: Data,
        senderScriptPubKey: Data,
        extraFeeSompi: UInt64 = 0,
        virtualDaaScore: UInt64? = nil,
        signatureScriptSize: Int = 66
    ) throws -> PaymentSelection {
        // Sort largest first to reduce input count (lower mass). Immature coinbase is excluded up
        // front (mature coinbase is kept only when a virtual DAA score is supplied).
        let usable = spendableForBuild(utxos, virtualDaaScore: virtualDaaScore)
        // A coin of an earlier send whose outcome is unknown goes in first, so this send and
        // that one conflict and at most one lands (M1).
        let sorted = leadingWith(UnknownOutcomeCoins.leading(in: usable), usable.sorted { $0.amount > $1.amount })
        var selected: [UTXO] = []
        var total: UInt64 = 0
        // Funds were enough but no shape fit without giving away real change - see below.
        var blockedByStorageMass = false
        // The first set that pays by folding its change into the fee, and that total fee. Held
        // back while the remaining coins are tried: another coin can keep the change instead.
        var folded: (selection: PaymentSelection, totalFee: UInt64)?

        for utxo in sorted {
            // Refuse to build an over-mass transaction: if we've hit the input cap and still
            // haven't covered the amount, more inputs would exceed Kaspa's mass limit and the node
            // would reject the tx. Fail with a clear, actionable message instead.
            if selected.count >= maxInputsPerTransaction {
                if let folded { return folded.selection }
                throw KasiaError.networkError("This send needs more than \(maxInputsPerTransaction) inputs. Compound (consolidate) this address's UTXOs first, then try again.")
            }
            selected.append(utxo)
            total = try addSompiChecked(total, utxo.amount, context: "payment selection")

            let recipientOutput = KaspaRpcTransactionOutput(
                value: amount,
                scriptPublicKey: KaspaScriptPublicKey(version: 0, script: recipientScriptPubKey)
            )

            // Estimate with change output (+ buffer to avoid under-fee rejection, + priority tip)
            let feeWithChange = estimateFee(
                payload: payload,
                inputCount: selected.count,
                outputs: [
                    recipientOutput,
                    KaspaRpcTransactionOutput(value: 0, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey))
                ],
                signatureScriptSize: signatureScriptSize
            ) + 3 + extraFeeSompi

            if total <= amount {
                continue
            }

            // Keep the change whenever this transaction's own storage mass allows it (see
            // `storageMass`). The flat `> dustThreshold` rule here handed up to 0.2 KAS of a
            // user's change to the miners as fee whenever it fell under the floor - money gone,
            // not a rounding error - for change the network would have accepted. Too little left
            // to pay for a change output at all (a Max send) still goes on to the no-change try.
            if total - amount >= feeWithChange {
                let change = total - amount - feeWithChange
                if fitsStorageMass(inputAmounts: selected.map(\.amount), outputAmounts: [amount, change]) {
                    // a coin added just to keep a few sompi of change must not cost more than them
                    if let folded, folded.totalFee <= feeWithChange { return folded.selection }
                    return PaymentSelection(utxos: selected, change: change, emitChange: true)
                }
            }

            // Try without change (treat dust as fee, + buffer, + priority tip) - only when the
            // leftover really is dust. A bigger leftover that will not fit means the send itself
            // is too small for this coin set: keep adding inputs (a smaller coin lowers the mass),
            // and refuse if none does, rather than paying the change away as fee.
            let feeNoChange = estimateFee(payload: payload, inputCount: selected.count, outputs: [recipientOutput],
                                          signatureScriptSize: signatureScriptSize) + 3 + extraFeeSompi
            if total > amount && total - amount >= feeNoChange {
                let change = total - amount - feeNoChange
                // The recipient's output alone must fit too: a small send carved from a bigger
                // coin breaks the budget without any change (0.03 KAS from one 0.1 KAS coin), and
                // the node would refuse it after the Review had shown the folded change as fee.
                // Another coin lowers that mass, so keep adding before giving up.
                if change <= maxFoldedChangeSompi,
                   fitsStorageMass(inputAmounts: selected.map(\.amount), outputAmounts: [amount]) {
                    // Not yet: coins of 10.05 and 5 KAS sending 10 would hand 0.05 KAS to the
                    // miners here, where adding the 5 KAS coin keeps it as change.
                    if folded == nil {
                        folded = (PaymentSelection(utxos: selected, change: change, emitChange: false), total - amount)
                    }
                } else {
                    blockedByStorageMass = true
                }
            }
        }

        if let folded { return folded.selection }
        if blockedByStorageMass {
            throw KasiaError.networkError(smallSendMassMessage)
        }
        throw KasiaError.networkError("Insufficient funds for payment")
    }

    /// Coin-control counterpart to `selectUtxosForPayment` - uses exactly the given `utxos` as
    /// the transaction's input set (no incremental growth/sorting) rather than greedily picking
    /// a subset, since the whole point of coin control is letting the caller fix which specific
    /// inputs a send spends. Same "with change, else without change, else fail" fee logic as the
    /// greedy selector, just evaluated once against the fixed set instead of per candidate added.
    private static func selectManualUtxosForPayment(
        utxos: [UTXO],
        amount: UInt64,
        payload: Data,
        recipientScriptPubKey: Data,
        senderScriptPubKey: Data,
        extraFeeSompi: UInt64 = 0,
        virtualDaaScore: UInt64? = nil,
        signatureScriptSize: Int = 66
    ) throws -> PaymentSelection {
        let picked = spendableForBuild(utxos, virtualDaaScore: virtualDaaScore)
        // the set is fixed; a coin of an unknown-outcome send among it goes first (M1)
        let usable = leadingWith(UnknownOutcomeCoins.leading(in: picked), picked)
        guard !usable.isEmpty else {
            throw KasiaError.networkError("Insufficient funds for payment")
        }
        // A fixed input set over the mass cap would be rejected by the node - refuse it up front.
        // Consolidation feeds this in chunks of maxInputsPerTransaction, so those always pass.
        guard usable.count <= maxInputsPerTransaction else {
            throw KasiaError.networkError("Too many inputs selected (\(usable.count)). Kaspa transactions are limited to about \(maxInputsPerTransaction) inputs - select fewer, or compound this address first.")
        }
        let total = try usable.reduce(UInt64(0)) { try addSompiChecked($0, $1.amount, context: "manual payment selection") }

        let recipientOutput = KaspaRpcTransactionOutput(
            value: amount,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: recipientScriptPubKey)
        )

        let feeWithChange = estimateFee(
            payload: payload,
            inputCount: usable.count,
            outputs: [
                recipientOutput,
                KaspaRpcTransactionOutput(value: 0, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey))
            ],
            signatureScriptSize: signatureScriptSize
        ) + 3 + extraFeeSompi

        if total > amount, total - amount >= feeWithChange {
            let change = total - amount - feeWithChange
            // Same rule as the greedy selector: change stays when the shape fits under KIP-9.
            if fitsStorageMass(inputAmounts: usable.map(\.amount), outputAmounts: [amount, change]) {
                return PaymentSelection(utxos: usable, change: change, emitChange: true)
            }
        }

        // Try without change (treat dust as fee, + buffer, + priority tip) - dust only, the same
        // rule as the greedy selector: never pay real change away to make a shape fit.
        let feeNoChange = estimateFee(payload: payload, inputCount: usable.count, outputs: [recipientOutput],
                                      signatureScriptSize: signatureScriptSize) + 3 + extraFeeSompi
        if total > amount, total - amount >= feeNoChange {
            let leftover = total - amount - feeNoChange
            // the recipient's output alone must fit the storage-mass budget too (see the greedy selector)
            guard leftover <= maxFoldedChangeSompi,
                  fitsStorageMass(inputAmounts: usable.map(\.amount), outputAmounts: [amount]) else {
                throw KasiaError.networkError(smallSendMassMessage)
            }
            return PaymentSelection(utxos: usable, change: leftover, emitChange: false)
        }

        throw KasiaError.networkError("Insufficient funds for payment")
    }

    /// Select confirmed UTXOs for a bounded-input self-compaction transaction.
    private static func selectUtxosForMessageCompaction(
        utxos: [UTXO],
        senderScriptPubKey: Data,
        minOutputAmount: UInt64,
        maxInputs: Int
    ) throws -> MessageCompactionSelection {
        let boundedMaxInputs = max(2, maxInputs)
        let spendable = KaPostsScheduledStore.filterReserved(utxos).filter { !$0.isCoinbase }
        let confirmed = spendable
            .filter { $0.blockDaaScore > 0 }
            .sorted { $0.amount > $1.amount }
        let pending = spendable
            .filter { $0.blockDaaScore == 0 }
            .sorted { $0.amount > $1.amount }
        let candidates = confirmed + pending

        guard candidates.count >= 2 else {
            throw KasiaError.networkError("Not enough spendable UTXOs for compaction")
        }

        let outputTemplate = KaspaRpcTransactionOutput(
            value: 0,
            scriptPublicKey: KaspaScriptPublicKey(version: 0, script: senderScriptPubKey)
        )

        var selected: [UTXO] = []
        var total: UInt64 = 0
        var bestSelection: MessageCompactionSelection?

        for utxo in candidates.prefix(boundedMaxInputs) {
            selected.append(utxo)
            total = try addSompiChecked(total, utxo.amount, context: "message compaction selection")

            guard selected.count >= 2 else { continue }

            let fee = estimateFee(payload: Data(), inputCount: selected.count, outputs: [outputTemplate]) + 3
            // Many inputs into one output is the shape KIP-9 prices at almost nothing - the
            // UTXO set only shrinks - so this is the storage-mass check, not a flat floor.
            guard total > fee,
                  fitsStorageMass(inputAmounts: selected.map(\.amount), outputAmounts: [total - fee]) else { continue }

            let outputAmount = total - fee
            let candidateSelection = MessageCompactionSelection(
                utxos: selected,
                outputAmount: outputAmount
            )
            if let currentBest = bestSelection {
                if candidateSelection.utxos.count > currentBest.utxos.count ||
                    (candidateSelection.utxos.count == currentBest.utxos.count &&
                        candidateSelection.outputAmount > currentBest.outputAmount) {
                    bestSelection = candidateSelection
                }
            } else {
                bestSelection = candidateSelection
            }
        }

        if let bestSelection {
            if bestSelection.outputAmount < minOutputAmount {
                AppLog.log("[TxBuilder] Compaction target not met (target=%llu, got=%llu) - using best input reduction set (%d inputs)",
                      minOutputAmount,
                      bestSelection.outputAmount,
                      bestSelection.utxos.count)
            }
            return bestSelection
        }

        throw KasiaError.networkError("Insufficient spendable funds for compaction")
    }

    /// The encrypted payment record (`{"type":"payment","message","amount","timestamp","version"}`
    /// sealed to the recipient's chat key), as lowercase hex - what follows `kchat:1:pay:`, and the
    /// last field of a KaPosts tip.
    static func sealedPaymentHex(message: String, amount: UInt64, recipientPublicKey: Data, senderPrivateKey: Data? = nil) throws -> String {
        let payload = PaymentPayload(
            type: "payment",
            message: message,
            amount: amount,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            version: 1
        )
        let json = try JSONEncoder().encode(payload)
        guard let jsonString = String(data: json, encoding: .utf8) else {
            throw KasiaError.encryptionError("Failed to encode payment payload")
        }
        // a chat with a quantum-safe key seals its payments' records with it too (never a setup)
        if let blob = try QuantumSafeSealing.seal(Data(jsonString.utf8), recipientPublicKey: recipientPublicKey, senderPrivateKey: senderPrivateKey) {
            return blob.hexString
        }
        let encrypted = try KasiaCipher.encrypt(jsonString, recipientPublicKey: recipientPublicKey, senderPrivateKey: senderPrivateKey)
        return encrypted.toBytes().hexString
    }

    /// Build payment payload (encrypted payment JSON, hex inside kchat:1:pay:)
    static func buildPaymentPayload(message: String, amount: UInt64, recipientPublicKey: Data, senderPrivateKey: Data? = nil) throws -> Data {
        let hex = try sealedPaymentHex(message: message, amount: amount, recipientPublicKey: recipientPublicKey, senderPrivateKey: senderPrivateKey)
        let prefixHex = hexString(from: "kchat:1:pay:")
        let payloadHex = prefixHex + hex
        return Data(hexString: payloadHex) ?? Data()
    }

    /// Select UTXOs to cover required amount
    private static func selectUtxos(_ utxos: [UTXO], requiredAmount: UInt64) throws -> ([UTXO], UInt64) {
        // Every available UTXO as its own input (the external Kasia app's behaviour), largest
        // first and at most `maxInputsPerTransaction`: past ~89 inputs the node rejects the
        // transaction as over-mass with an opaque error (IOS-009).
        let utxos = Array(KaPostsScheduledStore.filterReserved(utxos)
            .filter { !$0.isCoinbase }
            .sorted { $0.amount > $1.amount }
            .prefix(maxInputsPerTransaction))
        var selected: [UTXO] = []
        var totalAmount: UInt64 = 0

        for utxo in utxos {
            // Skip coinbase UTXOs that might not be mature
            if utxo.isCoinbase {
                continue
            }

            selected.append(utxo)
            totalAmount = try addSompiChecked(totalAmount, utxo.amount, context: "utxo selection")

            #if DEBUG
            AppLog.log("%@", "[TxBuilder] Selected UTXO: \(utxo.amount) sompi, total: \(totalAmount)")
            #endif
        }

        guard totalAmount >= requiredAmount else {
            throw KasiaError.networkError("Insufficient funds. Have \(totalAmount), need \(requiredAmount)")
        }

        #if DEBUG
        AppLog.log("%@", "[TxBuilder] Total selected: \(selected.count) UTXOs, total amount: \(totalAmount)")
        #endif

        return (selected, totalAmount)
    }

    /// A KIP-22 (quantum-safe) input's signature script: the usual 66 bytes plus the pushed
    /// 34-byte redeem script (`0x20 <key> OP_CHECKSIG`).
    static let kip22SignatureScriptSize = 66 + 35

    /// Calculate the Toccata minimum standard fee.
    /// Fee mass is max(compute mass, normalized transient mass), where post-Toccata
    /// transient mass normalizes to 2 grams per estimated transaction byte.
    private static func estimateFee(payload: Data, inputCount: Int, outputs: [KaspaRpcTransactionOutput]) -> UInt64 {
        estimateFee(payload: payload, inputCount: inputCount, outputs: outputs, signatureScriptSize: 66)
    }

    private static func estimateFee(
        payload: Data,
        inputCount: Int,
        outputs: [KaspaRpcTransactionOutput],
        signatureScriptSize: Int
    ) -> UInt64 {
        estimateFee(payload: payload, outputs: outputs, signatureScriptSizes: Array(repeating: signatureScriptSize, count: inputCount))
    }

    private static func estimateFee(
        payload: Data,
        outputs: [KaspaRpcTransactionOutput],
        signatureScriptSizes: [Int]
    ) -> UInt64 {
        let inputs = signatureScriptSizes.map { size in
            KaspaRpcTransactionInput(
                previousOutpoint: UTXO.Outpoint(transactionId: String(repeating: "0", count: 64), index: 0),
                signatureScript: Data(repeating: 0, count: max(0, size)),
                sequence: 0,
                sigOpCount: 1
            )
        }
        let computeMass = computeComputeMass(
            version: 0,
            inputs: inputs,
            outputs: outputs,
            payload: payload
        )
        let estimatedBytes = estimateTransactionByteCount(
            version: 0,
            inputs: inputs,
            outputs: outputs,
            payload: payload
        )
        return KaspaFeePolicy.minimumStandardFee(computeMass: computeMass, estimatedTransactionBytes: estimatedBytes)
    }

    private static func canonicalPushDataSize(_ dataLength: Int) -> Int {
        if dataLength <= 0 {
            return 1
        }
        if dataLength <= 75 {
            return 1 + dataLength
        }
        if dataLength <= 0xff {
            return 2 + dataLength
        }
        if dataLength <= 0xffff {
            return 3 + dataLength
        }
        return 5 + dataLength
    }

    private static func buildCanonicalPushData(_ data: Data) throws -> Data {
        guard data.count <= 520 else {
            throw KasiaError.networkError("Script element exceeds 520-byte limit")
        }

        var encoded = Data()
        let length = data.count

        if length == 0 {
            encoded.append(0x00) // OP_0
            return encoded
        }

        if length <= 75 {
            encoded.append(UInt8(length))
            encoded.append(data)
            return encoded
        }

        if length <= 0xff {
            encoded.append(0x4c) // OP_PUSHDATA1
            encoded.append(UInt8(length))
            encoded.append(data)
            return encoded
        }

        if length <= 0xffff {
            encoded.append(0x4d) // OP_PUSHDATA2
            var le = UInt16(length).littleEndian
            encoded.append(Data(bytes: &le, count: 2))
            encoded.append(data)
            return encoded
        }

        encoded.append(0x4e) // OP_PUSHDATA4
        var le = UInt32(length).littleEndian
        encoded.append(Data(bytes: &le, count: 4))
        encoded.append(data)
        return encoded
    }

    /// Sign transaction inputs using Schnorr
    /// `redeemScript`: a KIP-22 (quantum-safe P2SH) sender's redeem script, pushed after each
    /// signature exactly as the KNS reveal and the .kachat covenants spend P2SH.
    internal static func signTransaction(
        _ transaction: KaspaRpcTransaction,
        privateKey: Data,
        utxos: [UTXO],
        redeemScript: Data? = nil
    ) throws -> KaspaRpcTransaction {
        let key = try P256K.Schnorr.PrivateKey(dataRepresentation: privateKey)
        return try signTransaction(transaction, utxos: utxos,
                                   signers: Array(repeating: (key, redeemScript), count: transaction.inputs.count))
    }

    /// Each input with its own address's key (Multi Send spends from several at once).
    private static func signTransaction(
        _ transaction: KaspaRpcTransaction,
        utxos: [UTXO],
        signers: [(key: P256K.Schnorr.PrivateKey, redeemScript: Data?)]
    ) throws -> KaspaRpcTransaction {
        var signedInputs: [KaspaRpcTransactionInput] = []

        for (index, input) in transaction.inputs.enumerated() {
            let utxo = utxos[index]
            let sighash = try computeSighash(
                transaction: transaction,
                inputIndex: index,
                utxoScriptPubKey: utxo.scriptPublicKey,
                utxoAmount: utxo.amount
            )

            var sighashBytes = [UInt8](sighash)
            let signature = try signers[index].key.signature(message: &sighashBytes, auxiliaryRand: nil)
            // Zero sighash bytes after signing
            for i in sighashBytes.indices { sighashBytes[i] = 0 }
            let sigBytes = Data(signature.bytes)

            // Kaspa signature script: push 65 bytes, 64-byte Schnorr signature, SIGHASH_ALL
            var sigScript = Data()
            sigScript.append(0x41) // push 65 bytes
            sigScript.append(sigBytes)
            sigScript.append(0x01) // SIGHASH_ALL
            if let redeemScript = signers[index].redeemScript {
                sigScript.append(try buildCanonicalPushData(redeemScript))
            }

            signedInputs.append(KaspaRpcTransactionInput(
                previousOutpoint: input.previousOutpoint,
                signatureScript: sigScript,
                sequence: input.sequence,
                sigOpCount: input.sigOpCount
            ))
        }

        return KaspaRpcTransaction(
            version: transaction.version,
            inputs: signedInputs,
            outputs: transaction.outputs,
            lockTime: transaction.lockTime,
            subnetworkId: transaction.subnetworkId,
            gas: transaction.gas,
            payload: transaction.payload
        )
    }

    /// An output's covenant binding (transaction version 1): which input authorizes it and the
    /// covenant it continues. Part of the v1 sighash; the app's own payments carry none.
    struct OutputCovenant {
        let authorizingInput: UInt16
        let covenantId: Data
    }

    /// Compute sighash for transaction input (Kaspa-specific)
    /// Uses Blake2b with "TransactionSigningHash" domain separation (as KEY, not personalization)
    ///
    /// Version 0 and version 1 (rusty-kaspa consensus/core/src/hashing/sighash.rs,
    /// `calc_schnorr_signature_hash`): from version 1 the sig-op counts are left out (both the
    /// hash of all of them and the input's own byte), and each output adds whether it carries a
    /// covenant, then its authorizing input (u16) and covenant id (32 bytes) when it does.
    /// `covenants` is per output (missing entries = none); only verification of received v1
    /// transactions passes it.
    internal static func computeSighash(
        transaction: KaspaRpcTransaction,
        inputIndex: Int,
        utxoScriptPubKey: Data,
        utxoAmount: UInt64,
        covenants: [OutputCovenant?] = []
    ) throws -> Data {
        let isV1 = transaction.version >= 1
        // Kaspa uses Blake2b-256 with KEY for domain separation (not personalization)
        var hasher = Blake2b(digestLength: 32, key: "TransactionSigningHash".data(using: .utf8))

        // Hash version (u16)
        var version = transaction.version.littleEndian
        hasher.update(Data(bytes: &version, count: 2))

        // Hash of all previous outputs (Blake2b of all outpoints)
        var prevOutputsData = Data()
        for input in transaction.inputs {
            let txId = hexToData(input.previousOutpoint.transactionId) ?? Data(repeating: 0, count: 32)
            prevOutputsData.append(txId)
            var idx = input.previousOutpoint.index.littleEndian
            prevOutputsData.append(Data(bytes: &idx, count: 4))
        }
        let prevOutputsHash = Blake2b.hash(prevOutputsData, key: "TransactionSigningHash")
        hasher.update(prevOutputsHash)

        // Hash of all sequences
        var seqData = Data()
        for input in transaction.inputs {
            var seq = input.sequence.littleEndian
            seqData.append(Data(bytes: &seq, count: 8))
        }
        let seqHash = Blake2b.hash(seqData, key: "TransactionSigningHash")
        hasher.update(seqHash)

        // Hash of all sig op counts (version 0 only)
        if !isV1 {
            var sigOpData = Data()
            for input in transaction.inputs {
                sigOpData.append(input.sigOpCount)
            }
            let sigOpHash = Blake2b.hash(sigOpData, key: "TransactionSigningHash")
            hasher.update(sigOpHash)
        }

        // Current input's outpoint
        let input = transaction.inputs[inputIndex]
        let txId = hexToData(input.previousOutpoint.transactionId) ?? Data(repeating: 0, count: 32)
        hasher.update(txId)
        var idx = input.previousOutpoint.index.littleEndian
        hasher.update(Data(bytes: &idx, count: 4))

        // UTXO script public key (with version prefix)
        // Use version 0 for sighash
        var scriptVer = UInt16(0).littleEndian
        hasher.update(Data(bytes: &scriptVer, count: 2))

        // Use full UTXO scriptPublicKey for sighash (Kaspa requires the complete script)
        let scriptBytes = utxoScriptPubKey
        // Script length (Kaspa sighash uses u64 length prefix)
        var scriptLen = UInt64(scriptBytes.count).littleEndian
        hasher.update(Data(bytes: &scriptLen, count: 8))
        hasher.update(scriptBytes)

        // UTXO amount
        var amount = utxoAmount.littleEndian
        hasher.update(Data(bytes: &amount, count: 8))

        // Input sequence
        var seq = input.sequence.littleEndian
        hasher.update(Data(bytes: &seq, count: 8))

        // Sig op count (version 0 only)
        if !isV1 {
            hasher.update(Data([input.sigOpCount]))
        }

        // Hash of all outputs
        var outputsData = Data()
        for (outputIndex, output) in transaction.outputs.enumerated() {
            var value = output.value.littleEndian
            outputsData.append(Data(bytes: &value, count: 8))
            var scriptVer = output.scriptPublicKey.version.littleEndian
            outputsData.append(Data(bytes: &scriptVer, count: 2))
            var scriptLen = UInt64(output.scriptPublicKey.script.count).littleEndian
            outputsData.append(Data(bytes: &scriptLen, count: 8))
            outputsData.append(output.scriptPublicKey.script)
            if isV1 {
                let covenant = outputIndex < covenants.count ? covenants[outputIndex] : nil
                if let covenant {
                    outputsData.append(1)
                    var authorizing = covenant.authorizingInput.littleEndian
                    outputsData.append(Data(bytes: &authorizing, count: 2))
                    outputsData.append(covenant.covenantId)
                } else {
                    outputsData.append(0)
                }
            }
        }
        let outputsHash = Blake2b.hash(outputsData, key: "TransactionSigningHash")
        hasher.update(outputsHash)

        // Lock time
        var lockTime = transaction.lockTime.littleEndian
        hasher.update(Data(bytes: &lockTime, count: 8))

        // Subnetwork ID
        hasher.update(transaction.subnetworkId)

        // Gas (always included per rusty-kaspa/consensus/core/src/hashing/sighash.rs:261)
        var gas = transaction.gas.littleEndian
        hasher.update(Data(bytes: &gas, count: 8))

        // Payload hash (rusty-kaspa/consensus/core/src/hashing/sighash.rs:184-195)
        // If native subnetwork AND payload is empty, use ZERO_HASH
        // Otherwise, hash the payload with write_var_bytes format (u64 length + bytes)
        let isNativeSubnetwork = transaction.subnetworkId.allSatisfy { $0 == 0 }
        let payloadHash: Data
        if isNativeSubnetwork && transaction.payload.isEmpty {
            payloadHash = Data(repeating: 0, count: 32)  // ZERO_HASH
        } else {
            // Hash payload with length prefix (write_var_bytes format uses u64 length)
            var payloadToHash = Data()
            var payloadLen = UInt64(transaction.payload.count).littleEndian
            payloadToHash.append(Data(bytes: &payloadLen, count: 8))
            payloadToHash.append(transaction.payload)
            payloadHash = Blake2b.hash(payloadToHash, key: "TransactionSigningHash")
        }
        hasher.update(payloadHash)

        // Sighash type (SIGHASH_ALL = 1)
        hasher.update(Data([0x01]))

        return hasher.finalize()
    }

    private static func hexToData(_ hex: String) -> Data? {
        var data = Data()
        var temp = ""
        for char in hex {
            temp += String(char)
            if temp.count == 2 {
                if let byte = UInt8(temp, radix: 16) {
                    data.append(byte)
                } else {
                    return nil
                }
                temp = ""
            }
        }
        return data
    }

    // MARK: - Schnorr Signature Verification (REST API path)

    /// Input data parsed from REST API response for signature verification
    struct VerificationInput {
        let previousOutpointHash: String   // tx ID of the UTXO being spent
        let previousOutpointIndex: UInt32  // output index of the UTXO
        let signatureScript: String        // hex-encoded signature script
        /// The spent UTXO's address and amount: nil when the REST API didn't resolve them (and
        /// the previous transaction couldn't be read either). Only this input's own signature
        /// needs them; every other input contributes just its outpoint and sequence.
        let previousOutpointAddress: String?
        let previousOutpointAmount: UInt64?
        let sequence: UInt64
        let sigOpCount: UInt8
    }

    /// Output data parsed from REST API response for signature verification
    struct VerificationOutput {
        let amount: UInt64
        let scriptPublicKey: String  // hex-encoded script public key
        /// Version 1: the output's covenant (`covenant_authorizing_input`, `covenant_id`), if any.
        var covenantAuthorizingInput: UInt16? = nil
        var covenantId: String? = nil
    }

    enum SignatureCheck: Equatable {
        /// every standard P2PK signature checks out
        case valid
        /// a signature is definitively wrong
        case invalid
        /// it can't be checked yet (an input's UTXO not resolved, data missing): ask again later
        case unknown
    }

    /// Verify Schnorr signatures on a transaction fetched via REST API (versions 0 and 1).
    /// `.invalid` only when a signature is definitively wrong; `.unknown` when a standard input
    /// can't be checked yet because its spent UTXO isn't resolved, or the data is incomplete.
    /// Checked inputs are standard P2PK and KIP-22 quantum-address P2SH spends (the sig and key
    /// from the signature script, the key bound to the address by the redeem's hash, the sighash
    /// over the P2SH script - the same the signer uses). Other P2SH spends (covenants) are not
    /// signature-checked here; since 0b4e27e they are contracts and never file as payments.
    ///
    /// The verdict rule, the same on every client (audits AND-042, XP-033): a standard
    /// key-address (P2PK Schnorr) input must carry a well-formed signature - a blank, short or
    /// wrongly pushed one cannot be on chain. A signature that fails (or is malformed) makes the
    /// payment `.invalid` only when the REST fields rebuild the claimed transaction id, i.e. the
    /// API described the transaction completely; otherwise a field the signature covers is
    /// missing (lock time, sequences) and the answer is `.unknown`. A sighash type other than
    /// SIGHASH_ALL is `.unknown` too, never a silent pass.
    static func verifyTransactionSignatures(
        claimedTxId: String,
        inputs: [VerificationInput],
        outputs: [VerificationOutput],
        version: UInt16,
        lockTime: UInt64,
        subnetworkId: Data,
        gas: UInt64,
        payload: Data,
        /// Called with the index of every input whose signature VERIFIED. A payment's sender may
        /// only come from these: ECDSA and covenant-shaped inputs are skipped unchecked, so the
        /// first non-mine input can be one nobody signed (IOS-094, run 18).
        onVerifiedInput: (Int) -> Void = { _ in }
    ) -> SignatureCheck {
        // no inputs (a coinbase): nothing was checked, so nothing is vouched for (IOS-094) -
        // the received-payment path drops such a transaction before it gets here
        guard !inputs.isEmpty else { return .unknown }

        // Reconstruct KaspaRpcTransaction from REST fields: EVERY input (the sighash commits
        // to all outpoints and sequences), with an empty signatureScript.
        let rpcInputs = inputs.map { input in
            KaspaRpcTransactionInput(
                previousOutpoint: UTXO.Outpoint(
                    transactionId: input.previousOutpointHash,
                    index: input.previousOutpointIndex
                ),
                signatureScript: Data(),
                sequence: input.sequence,
                sigOpCount: input.sigOpCount
            )
        }

        var rpcOutputs: [KaspaRpcTransactionOutput] = []
        var covenants: [OutputCovenant?] = []
        for output in outputs {
            guard let scriptData = hexToData(output.scriptPublicKey), !scriptData.isEmpty else {
                return .unknown // Cannot verify without script data
            }
            rpcOutputs.append(KaspaRpcTransactionOutput(
                value: output.amount,
                scriptPublicKey: KaspaScriptPublicKey(version: 0, script: scriptData)
            ))
            if let authorizing = output.covenantAuthorizingInput, let idHex = output.covenantId {
                guard let id = hexToData(idHex), id.count == 32 else { return .unknown }
                covenants.append(OutputCovenant(authorizingInput: authorizing, covenantId: id))
            } else {
                covenants.append(nil)
            }
        }

        let rpcTransaction = KaspaRpcTransaction(
            version: version,
            inputs: rpcInputs,
            outputs: rpcOutputs,
            lockTime: lockTime,
            subnetworkId: subnetworkId,
            gas: gas,
            payload: payload
        )

        // Whether the REST fields describe the transaction completely: they rebuild its id.
        func restFieldsRebuildId() -> Bool {
            restTransactionId(
                version: version,
                inputs: inputs.map { (hash: $0.previousOutpointHash, index: $0.previousOutpointIndex, sequence: $0.sequence) },
                outputs: zip(rpcOutputs, covenants).map { (amount: $0.0.value, script: $0.0.scriptPublicKey.script, covenant: $0.1) },
                lockTime: lockTime, subnetworkId: subnetworkId, gas: gas, payload: payload
            )?.lowercased() == claimedTxId.lowercased()
        }
        // A signature that fails to verify is forged only when the REST fields rebuild the
        // claimed id (XP-033: else a field it covers is missing). A signature script of a shape
        // no accepted transaction can carry needs no such excuse - it is invalid outright
        // (IOS-097). Every input is looked at before any "can't decide" answer, so a malformed
        // input later in the list is never hidden behind an earlier unknown.
        var failedInput: Int?
        var malformedInput: Int?
        var undecided = false
        // inputs whose signature was actually checked; a payment with none is not .valid
        // (IOS-106: an all-ECDSA or otherwise unmodelled payment had zero checks and passed)
        var checkedInputs = 0

        for (index, input) in inputs.enumerated() {
            // 1. The spent UTXO's script and amount: without them this input can't be checked yet
            guard let address = input.previousOutpointAddress, let amount = input.previousOutpointAmount,
                  let utxoScriptPubKey = KaspaAddress.scriptPublicKey(from: address) else {
                undecided = true
                continue
            }

            // 2. The input's kind, from the spent UTXO's script. Standard P2PK Schnorr
            // (<0x20> <32-byte key> OP_CHECKSIG) and KIP-22 quantum-address P2SH spends are
            // both checked; any other P2SH spend is a covenant, not checked here - and since
            // 0b4e27e such a transaction is a contract and never files as a payment, while a
            // KIP-22 spend passes the contract filter, so skipping it here would leave a
            // forged all-quantum "payment" with no signature checked at all.
            let spkBytes = [UInt8](utxoScriptPubKey)
            let xOnlyPubKeyData: Data
            let schnorrSigData: Data
            if spkBytes.count == 34, spkBytes[0] == 32, spkBytes[33] == 0xAC {
                // 3. A P2PK input's signature script is 0x41 (push 65) + 64-byte Schnorr sig +
                // a sighash type byte - anything else (blank, short, another push) can't be on
                // chain
                guard let sigScriptData = hexToData(input.signatureScript),
                      sigScriptData.count == 66,
                      sigScriptData[0] == 0x41 else {
                    AppLog.log("[TxBuilder] Malformed signature script on P2PK input %d", index)
                    malformedInput = malformedInput ?? index
                    continue
                }
                // a sighash type this check doesn't hash: can't be decided here
                guard sigScriptData[65] == 0x01 else { undecided = true; continue }
                xOnlyPubKeyData = Data(utxoScriptPubKey[1..<33])
                schnorrSigData = Data(sigScriptData[1..<65])
            } else if spkBytes.count == 35, spkBytes[0] == 0xAA, spkBytes[1] == 0x20, spkBytes[34] == 0x87 {
                // 3b. P2SH. A KIP-22 spend's signature script is 0x41 <64-byte sig>
                // <sighash byte> then the canonical push 0x22 of the 34-byte redeem
                // 0x20 <x-only key> 0xac (101 bytes); any other shape is a covenant spend,
                // skipped like before. A script that is not even hex can't be on chain.
                guard let sigScriptData = hexToData(input.signatureScript) else {
                    malformedInput = malformedInput ?? index
                    continue
                }
                let sb = [UInt8](sigScriptData)
                guard sb.count == 101, sb[0] == 0x41, sb[66] == 0x22, sb[67] == 0x20, sb[100] == 0xAC else {
                    continue
                }
                // The key is bound to the address by the redeem's hash: a KIP-22-shaped script
                // whose redeem doesn't hash to this very address can't be on chain for it.
                let redeem = Data(sb[67...100])
                guard [UInt8](KachatNames.blake2b256(redeem)) == Array(spkBytes[2..<34]) else {
                    AppLog.log("[TxBuilder] KIP-22 redeem doesn't hash to input %d's address", index)
                    malformedInput = malformedInput ?? index
                    continue
                }
                guard sb[65] == 0x01 else { undecided = true; continue }
                xOnlyPubKeyData = Data(sb[68...99])
                schnorrSigData = Data(sb[1...64])
            } else {
                continue // ECDSA and the like: not checked here
            }

            // 4. Compute sighash (v0 or v1)
            guard let sighash = try? computeSighash(
                transaction: rpcTransaction,
                inputIndex: index,
                utxoScriptPubKey: utxoScriptPubKey,
                utxoAmount: amount,
                covenants: covenants
            ) else {
                undecided = true
                continue
            }

            // 5. Verify Schnorr signature using P256K
            do {
                let xonlyKey = P256K.Schnorr.XonlyKey(dataRepresentation: xOnlyPubKeyData)
                let schnorrSig = try P256K.Schnorr.SchnorrSignature(dataRepresentation: schnorrSigData)
                var sighashBytes = [UInt8](sighash)
                let isValid = xonlyKey.isValid(schnorrSig, for: &sighashBytes)
                // Zero sighash bytes after verification
                for i in sighashBytes.indices { sighashBytes[i] = 0 }
                checkedInputs += 1
                if !isValid {
                    AppLog.log("[TxBuilder] Schnorr signature INVALID for input %d of a v%d tx", index, Int(version))
                    failedInput = failedInput ?? index
                } else {
                    onVerifiedInput(index)
                }
            } catch {
                AppLog.log("[TxBuilder] Schnorr verification error for input %d: %@", index, error.localizedDescription)
                undecided = true
            }
        }

        if malformedInput != nil { return .invalid }
        if failedInput != nil {
            // forged only when the API described the whole transaction; else something it left
            // out (that the signature covers) is the likelier reason
            return restFieldsRebuildId() ? .invalid : .unknown
        }
        if undecided || checkedInputs == 0 { return .unknown }
        return .valid
    }

    /// The transaction id as the chain computes it, from REST fields (rusty-kaspa
    /// consensus/core/src/hashing/tx.rs): version 0 = blake2b keyed "TransactionID" over the
    /// encoding with signature scripts and mass commitments excluded, payload included;
    /// version 1 = TransactionV1Id(PayloadDigest(payload) || TransactionRest(the same encoding
    /// with the payload excluded too)), keyed BLAKE3. Output script version 0. Checked against
    /// real mainnet txs (v0 5edbcad2..., fdcbe3d7...; v1 3ac700b8..., cd2f93b3..., 82453d24...).
    static func restTransactionId(
        version: UInt16,
        inputs: [(hash: String, index: UInt32, sequence: UInt64)],
        outputs: [(amount: UInt64, script: Data, covenant: OutputCovenant?)],
        lockTime: UInt64,
        subnetworkId: Data,
        gas: UInt64,
        payload: Data
    ) -> String? {
        func le<T: FixedWidthInteger>(_ value: T) -> Data {
            var v = value.littleEndian
            return Data(bytes: &v, count: MemoryLayout<T>.size)
        }
        func varBytes(_ bytes: Data) -> Data { le(UInt64(bytes.count)) + bytes }
        var body = Data()
        body += le(version)
        body += le(UInt64(inputs.count))
        for input in inputs {
            guard let hash = hexToData(input.hash), hash.count == 32 else { return nil }
            body += hash + le(input.index) + varBytes(Data()) + le(input.sequence)
        }
        body += le(UInt64(outputs.count))
        for output in outputs {
            body += le(output.amount) + le(UInt16(0)) + varBytes(output.script)
            if version >= 1 {
                if let covenant = output.covenant {
                    body += Data([1]) + le(covenant.authorizingInput) + covenant.covenantId
                } else {
                    body += Data([0])
                }
            }
        }
        var subnetwork = subnetworkId
        if subnetwork.count < 20 { subnetwork += Data(repeating: 0, count: 20 - subnetwork.count) }
        body += le(lockTime) + subnetwork.prefix(20) + le(gas)
        let digest: Data
        if version == 0 {
            var hasher = Blake2b(digestLength: 32, key: "TransactionID".data(using: .utf8))
            hasher.update(body + varBytes(payload))
            digest = hasher.finalize()
        } else {
            var payloadDigest = Blake3(domain: "PayloadDigest")
            payloadDigest.update(payload)
            var rest = Blake3(domain: "TransactionRest")
            rest.update(body + varBytes(Data()))
            var id = Blake3(domain: "TransactionV1Id")
            id.update(payloadDigest.finalize() + rest.finalize())
            digest = id.finalize()
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Storage mass parameter: C = SOMPI_PER_KAS * 10_000 = 1 trillion (KIP-0009)
    private static let storageMassParameter: UInt64 = 100_000_000 * 10_000

    /// The standard transaction mass budget. Consensus rejects a standard transaction whose
    /// storage mass exceeds this, independently of its compute mass.
    static let maxStandardMass: UInt64 = 100_000

    /// KIP-9 storage mass for a transaction shape, in the integer math of rusty-kaspa's
    /// `calc_storage_mass` (mirrored from KasSigner's `storage_mass_estimate`, which is checked
    /// against consensus). Every UTXO here is a standard P2PK entry, so plurality is 1 throughout.
    ///
    ///   harmonic term per element:  C / amount
    ///   relaxed path (one output, or one input, or exactly two of each):
    ///       max(0, harmonic_outs - harmonic_ins)
    ///   otherwise:
    ///       max(0, harmonic_outs - |I| * (C / mean_in))
    ///
    /// This is what decides whether a small output is acceptable - not a flat floor. Storage
    /// mass charges the INCREASE in the UTXO set's harmonic cost, so one 0.2 KAS input spent
    /// into one 0.198 KAS output costs about 500 grams of a 100,000 budget, while the same
    /// 0.198 output carved out of a large input costs 50,000. The old rule, a flat 0.2 KAS
    /// minimum per output, was right for the second case and wrong for the first - and the
    /// first is exactly the shape of a new account whose only coin is the 0.2 KAS handshake it
    /// just received. That account could neither accept the handshake nor send a message.
    static func storageMass(inputAmounts: [UInt64], outputAmounts: [UInt64]) -> UInt64 {
        let c = storageMassParameter
        func harmonic(_ amounts: [UInt64]) -> UInt64 {
            amounts.reduce(UInt64(0)) { partial, amount in
                partial.addingReportingOverflow(c / max(amount, 1)).partialValue
            }
        }
        let harmonicOuts = harmonic(outputAmounts)
        let relaxed = outputAmounts.count == 1 || inputAmounts.count == 1
            || (outputAmounts.count == 2 && inputAmounts.count == 2)
        if relaxed {
            let harmonicIns = harmonic(inputAmounts)
            return harmonicOuts > harmonicIns ? harmonicOuts - harmonicIns : 0
        }
        let sumIns = inputAmounts.reduce(UInt64(0)) { $0.addingReportingOverflow($1).partialValue }
        let meanIns = max(sumIns / UInt64(max(inputAmounts.count, 1)), 1)
        let arithmeticIns = UInt64(inputAmounts.count).multipliedReportingOverflow(by: c / meanIns).partialValue
        return harmonicOuts > arithmeticIns ? harmonicOuts - arithmeticIns : 0
    }

    /// Whether a transaction spending `inputAmounts` into `outputAmounts` stays within the
    /// standard storage-mass budget. Every output must also be non-zero; a zero-value output is
    /// never worth creating whatever the mass arithmetic says.
    static func fitsStorageMass(inputAmounts: [UInt64], outputAmounts: [UInt64]) -> Bool {
        guard outputAmounts.allSatisfy({ $0 > 0 }) else { return false }
        return storageMass(inputAmounts: inputAmounts, outputAmounts: outputAmounts) <= maxStandardMass
    }

    /// Compute non-contextual compute mass per consensus MassCalculator::calc_non_contextual_masses.
    private static func computeComputeMass(
        version: UInt16,
        inputs: [KaspaRpcTransactionInput],
        outputs: [KaspaRpcTransactionOutput],
        payload: Data
    ) -> UInt64 {
        // Consensus parameters (shared across nets)
        let massPerTxByte: UInt64 = 1
        let massPerScriptPubKeyByte: UInt64 = 10
        let massPerSigOp: UInt64 = 1000

        let estimatedBytes = estimateTransactionByteCount(
            version: version,
            inputs: inputs,
            outputs: outputs,
            payload: payload
        )

        let txSizeMass = estimatedBytes * massPerTxByte
        let spkMass = outputs.reduce(0) { $0 + (2 + UInt64($1.scriptPublicKey.script.count)) * massPerScriptPubKeyByte }
        let sigOpMass = inputs.reduce(0) { $0 + UInt64($1.sigOpCount) * massPerSigOp }

        return txSizeMass + spkMass + sigOpMass
    }

    private static func estimateTransactionByteCount(
        version: UInt16,
        inputs: [KaspaRpcTransactionInput],
        outputs: [KaspaRpcTransactionOutput],
        payload: Data
    ) -> UInt64 {
        let inputBytes = inputs.reduce(UInt64(0)) { total, input in
            var size: UInt64 = 32 + 4 // previous outpoint
            size += 8 + UInt64(input.signatureScript.count)
            size += 8 // sequence
            if version >= 1 {
                size += 2 // compute_budget
            }
            return total + size
        }

        let outputBytes = outputs.reduce(UInt64(0)) { total, output in
            total + 8 + 2 + 8 + UInt64(output.scriptPublicKey.script.count)
        }

        return 2 // version
            + 8 + inputBytes
            + 8 + outputBytes
            + 8 // lock time
            + 20 // subnetwork id
            + 8 // gas
            + 32 // payload hash
            + 8 + UInt64(payload.count)
    }

    /// The transaction's id as the chain computes it (rusty-kaspa `consensus/core/src/hashing/tx.rs`,
    /// `id_v0`): blake2b-256 keyed with `"TransactionID"` over the consensus encoding with the
    /// signature scripts excluded (an empty var-bytes in each one's place, no sig-op byte) and
    /// no mass commitment, payload included; all integers little-endian, `var_bytes` = u64
    /// length + bytes. The id is the digest's bytes in order - not reversed. Verified against
    /// a real KaChat self-send on chain (`f28587d7…`) and checked on every submit (see
    /// `NodePoolService.submitRpcTransaction`). Every transaction the app builds is version 0.
    static func computeTransactionId(_ tx: KaspaRpcTransaction) -> String {
        var hasher = Blake2b(digestLength: 32, key: "TransactionID".data(using: .utf8))
        hasher.update(transactionIdPreimage(tx))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// What a transaction's id is the hash of, its payload last: a vault's hold reads who it's for out of it
    /// (`WaitingPeriod.proof`).
    static func transactionIdPreimage(_ tx: KaspaRpcTransaction) -> Data {
        var bytes = Data()
        func le<T: FixedWidthInteger>(_ value: T) -> Data {
            var v = value.littleEndian
            return Data(bytes: &v, count: MemoryLayout<T>.size)
        }
        func varBytes(_ bytes: Data) -> Data { le(UInt64(bytes.count)) + bytes }

        bytes.append(le(tx.version))
        bytes.append(le(UInt64(tx.inputs.count)))
        for input in tx.inputs {
            var txIdBytes = Data(hexString: input.previousOutpoint.transactionId) ?? Data(repeating: 0, count: 32)
            if txIdBytes.count < 32 { txIdBytes = Data(repeating: 0, count: 32 - txIdBytes.count) + txIdBytes }
            bytes.append(Data(txIdBytes.prefix(32)))
            bytes.append(le(input.previousOutpoint.index))
            bytes.append(varBytes(Data()))       // signature script excluded from the id
            bytes.append(le(input.sequence))
        }
        bytes.append(le(UInt64(tx.outputs.count)))
        for output in tx.outputs {
            bytes.append(le(output.value))
            bytes.append(le(output.scriptPublicKey.version))
            bytes.append(varBytes(output.scriptPublicKey.script))
            if tx.version >= 1 {
                bytes.append(Data([0]))          // no covenant
            }
        }
        bytes.append(le(tx.lockTime))
        var subnetwork = tx.subnetworkId
        if subnetwork.count < 20 { subnetwork.append(Data(repeating: 0, count: 20 - subnetwork.count)) }
        bytes.append(Data(subnetwork.prefix(20)))
        bytes.append(le(tx.gas))
        bytes.append(varBytes(tx.payload))
        return bytes
    }

    private static func hexString(from string: String) -> String {
        return Data(string.utf8).hexString
    }
}

// MARK: - Multi Send (owner, 2026-12-15): several of your own addresses to one place, in one transaction

/// One of the addresses a Multi Send may spend from, with the coins it can spend now.
struct MultiSendSource {
    let address: String
    let isQuantum: Bool
    let isChatting: Bool
    let coins: [UTXO]
    /// Coins on it this send can't take (unripe mining rewards): they'd stay behind a quantum key it reveals.
    var unspendable: Int = 0
}

/// What a Multi Send spends and where the rest goes, decided once: the Review prices it and the swipe builds it.
struct MultiSendPlan {
    let amount: UInt64
    /// The coins, with the address each leaves from.
    let coins: [(utxo: UTXO, address: String)]
    let change: UInt64
    /// Whose Kaspa comes back: that address. `changeGoesToFresh`: not onto it but to a new quantum-protected one, since
    /// this send puts its key on chain.
    let changeOwner: String?
    let changeGoesToFresh: Bool
    let estimate: SendFeeEstimate
    /// Max left out coins one transaction can't carry.
    let isCapped: Bool

    /// What leaves each address, fee included, in the order they're spent: adds up to the amount plus the fee.
    var leaving: [(address: String, sompi: UInt64)] {
        var order: [String] = []
        var sums: [String: UInt64] = [:]
        for coin in coins {
            if sums[coin.address] == nil { order.append(coin.address) }
            sums[coin.address] = (sums[coin.address] ?? 0).addingSaturated(coin.utxo.amount)
        }
        return order.map { address in
            let sum = sums[address] ?? 0
            return (address, address == changeOwner ? sum - min(sum, change) : sum)
        }
    }
}

extension KasiaTransactionBuilder {
    /// A fresh quantum slot's script length, for pricing before one is claimed.
    private static let freshSlotScript = Data(repeating: 0, count: 35)

    /// Picks what to spend. `amount` nil is Max.
    ///
    /// Only as many of the addresses as the amount needs: quantum-protected ones first, each whole (its first spend puts
    /// its key on chain), then regular ones coin by coin, the Chatting Address last so it stays funded. So the change is
    /// what's left of the last address, and goes back to it; a quantum one's goes to a fresh slot. A coin of an earlier
    /// send whose outcome is unknown goes in first, so at most one of the two lands (M1).
    static func planMultiSend(sources: [MultiSendSource], amount: UInt64?, recipientScriptPubKey: Data,
                              extraFeeSompi: UInt64 = 0) throws -> MultiSendPlan {
        struct Unit { let source: MultiSendSource; let coins: [UTXO] }
        func sum(_ coins: [UTXO]) -> UInt64 { coins.reduce(0) { $0.addingSaturated($1.amount) } }
        func key(_ utxo: UTXO) -> String { "\(utxo.outpoint.transactionId):\(utxo.outpoint.index)" }

        let funded = sources.filter { !$0.coins.isEmpty }
        guard !funded.isEmpty else { throw KasiaError.networkError(AppLocalization.string("No spendable UTXOs available")) }
        let quantum = funded.filter(\.isQuantum).sorted { sum($0.coins) > sum($1.coins) }
        let regular = funded.filter { !$0.isQuantum }
            .sorted { ($0.isChatting ? 1 : 0, sum($1.coins)) < ($1.isChatting ? 1 : 0, sum($0.coins)) }
        var units = quantum.map { Unit(source: $0, coins: quantumSourceCoins($0.coins)) }
        for source in regular {
            units += source.coins.sorted { $0.amount > $1.amount }.map { Unit(source: source, coins: [$0]) }
        }
        if let lead = UnknownOutcomeCoins.leading(in: funded.flatMap(\.coins)),
           let at = units.firstIndex(where: { $0.coins.contains { key($0) == lead } }), at > 0 {
            units.insert(units.remove(at: at), at: 0)
        }

        var used: [Unit] = []
        var coinCount = 0
        var total: UInt64 = 0
        var leftOut = false

        func feeFor(amount: UInt64, changeScript: Data?) -> UInt64 {
            var outputs = [KaspaRpcTransactionOutput(value: amount, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: recipientScriptPubKey))]
            if let changeScript {
                outputs.append(KaspaRpcTransactionOutput(value: 0, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: changeScript)))
            }
            let sizes = used.flatMap { unit in unit.coins.map { _ in unit.source.isQuantum ? kip22SignatureScriptSize : 66 } }
            return estimateFee(payload: Data(), outputs: outputs, signatureScriptSizes: sizes) + 3 + extraFeeSompi
        }

        /// Whose the change is: the last address spent from, or, when the change is more than that one put in, one that
        /// put in enough.
        func owner(of change: UInt64) -> MultiSendSource? {
            var spent: [String: UInt64] = [:]
            for unit in used { spent[unit.source.address] = (spent[unit.source.address] ?? 0).addingSaturated(sum(unit.coins)) }
            let covers = { (source: MultiSendSource) in (spent[source.address] ?? 0) >= change }
            return used.last.map(\.source).flatMap { covers($0) ? $0 : nil }
                ?? used.map(\.source).last { !$0.isQuantum && covers($0) }
                ?? used.map(\.source).last(where: covers)
        }

        func plan(amount: UInt64, change: UInt64, owner: MultiSendSource?, networkFee: UInt64, folded: UInt64) -> MultiSendPlan {
            let quantumSources = Dictionary(used.filter(\.source.isQuantum).map { ($0.source.address, $0.source) }, uniquingKeysWith: { first, _ in first })
            let quantumSpent = used.filter(\.source.isQuantum).reduce(0) { $0 + $1.coins.count }
            let behind = quantumSources.values.reduce(0) { $0 + $1.coins.count + $1.unspendable } - quantumSpent
            var estimate = SendFeeEstimate(networkFee: networkFee, foldedChange: folded)
            estimate.coinsLeftBehind = max(0, behind)
            estimate.spentOutpoints = Set(used.flatMap { $0.coins.map(key) })
            return MultiSendPlan(amount: amount, coins: used.flatMap { unit in unit.coins.map { ($0, unit.source.address) } },
                                 change: change, changeOwner: change > 0 ? owner?.address : nil,
                                 changeGoesToFresh: change > 0 && owner?.isQuantum != false, estimate: estimate, isCapped: leftOut)
        }

        func changeScript(for source: MultiSendSource?) -> Data {
            guard let source, !source.isQuantum, let script = KaspaAddress.scriptPublicKey(from: source.address) else { return freshSlotScript }
            return script
        }

        var folded: MultiSendPlan?
        var blockedByStorageMass = false
        for unit in units {
            // enough already but for a little dust: never another quantum key on chain just to keep that
            if folded != nil, unit.source.isQuantum { continue }
            guard coinCount + unit.coins.count <= maxInputsPerTransaction else {
                leftOut = true
                continue
            }
            used.append(unit)
            coinCount += unit.coins.count
            for coin in unit.coins { total = try addSompiChecked(total, coin.amount, context: "multi send") }
            guard let amount, total > amount else { continue }
            let inputs = used.flatMap { $0.coins.map(\.amount) }

            // the change kept, whenever the network allows it (as `selectUtxosForPayment`)
            let payer = owner(of: total - amount) ?? used.last?.source
            let feeWithChange = feeFor(amount: amount, changeScript: changeScript(for: payer))
            if total - amount >= feeWithChange {
                let change = total - amount - feeWithChange
                if fitsStorageMass(inputAmounts: inputs, outputAmounts: [amount, change]) {
                    if let folded, folded.estimate.networkFee + folded.estimate.foldedChange <= feeWithChange { return folded }
                    return plan(amount: amount, change: change, owner: payer, networkFee: feeWithChange, folded: 0)
                }
            }
            // else only dust goes to the fee: another coin is tried first
            let feeNoChange = feeFor(amount: amount, changeScript: nil)
            if total - amount >= feeNoChange {
                let rest = total - amount - feeNoChange
                if rest <= maxFoldedChangeSompi, fitsStorageMass(inputAmounts: inputs, outputAmounts: [amount]) {
                    if folded == nil { folded = plan(amount: amount, change: 0, owner: nil, networkFee: feeNoChange, folded: rest) }
                } else {
                    blockedByStorageMass = true
                }
            }
        }

        guard let amount else {
            let fee = feeFor(amount: 0, changeScript: nil)
            guard total > fee else { throw KasiaError.networkError("Balance too low to cover fee") }
            return plan(amount: total - fee, change: 0, owner: nil, networkFee: fee, folded: 0)
        }
        if let folded { return folded }
        if blockedByStorageMass { throw KasiaError.networkError(smallSendMassMessage) }
        if leftOut {
            throw KasiaError.networkError(String(format: AppLocalization.string("One transaction can carry %d coins, and this needs more. Send a smaller amount, then send again for the rest."),
                                                 locale: AppLocalization.locale, maxInputsPerTransaction))
        }
        if total > amount {
            throw KasiaError.networkError(AppLocalization.string("The addresses you picked don't hold enough for this and its network fee."))
        }
        throw KasiaError.networkError(AppLocalization.string("This is more than the addresses you picked hold."))
    }

    /// The transaction of a plan. `signers`: each address's key, and a quantum one's redeem script.
    static func buildMultiSendTx(_ plan: MultiSendPlan, to recipientAddress: String, changeAddress: String?,
                                 signers: [String: (privateKey: Data, redeemScript: Data?)]) throws -> KaspaRpcTransaction {
        guard let recipientScript = KaspaAddress.scriptPublicKey(from: recipientAddress) else { throw KasiaError.invalidAddress }
        var outputs = [KaspaRpcTransactionOutput(value: plan.amount, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: recipientScript))]
        if plan.change > 0 {
            guard let changeAddress, let script = KaspaAddress.scriptPublicKey(from: changeAddress) else { throw KasiaError.invalidAddress }
            outputs.append(KaspaRpcTransactionOutput(value: plan.change, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: script)))
        }
        var keys: [String: (key: P256K.Schnorr.PrivateKey, redeemScript: Data?)] = [:]
        for (address, signer) in signers {
            keys[address] = (try P256K.Schnorr.PrivateKey(dataRepresentation: signer.privateKey), signer.redeemScript)
        }
        let inputSigners = try plan.coins.map { coin -> (key: P256K.Schnorr.PrivateKey, redeemScript: Data?) in
            // a coin is only ever signed as the address it sits on
            guard let signer = keys[coin.address], coin.utxo.scriptPublicKey == KaspaAddress.scriptPublicKey(from: coin.address) else {
                throw KasiaError.keychainError("Could not derive this spending address")
            }
            return signer
        }
        let unsigned = KaspaRpcTransaction(
            version: 0,
            inputs: plan.coins.map {
                KaspaRpcTransactionInput(previousOutpoint: $0.utxo.outpoint, signatureScript: Data(), sequence: 0, sigOpCount: 1)
            },
            outputs: outputs,
            lockTime: 0,
            subnetworkId: standardSubnetworkId,
            gas: 0,
            payload: Data()
        )
        return try signTransaction(unsigned, utxos: plan.coins.map(\.utxo), signers: inputSigners)
    }

    /// A payment made again with the same coins and other amounts (`SlowSends`: its fee raised), each coin signed as its own address.
    static func rebuild(coins: [SlowSends.Coin], outputs: [(value: UInt64, script: Data)], payload: Data,
                        signers: [String: (privateKey: Data, redeemScript: Data?)]) throws -> KaspaRpcTransaction {
        let utxos = try coins.map { coin -> UTXO in
            guard let script = KaspaAddress.scriptPublicKey(from: coin.address) else { throw KasiaError.invalidAddress }
            return UTXO(address: coin.address, outpoint: .init(transactionId: coin.txId, index: coin.index), amount: coin.sompi,
                        scriptPublicKey: script, blockDaaScore: 0, isCoinbase: false)
        }
        let keys = try coins.map { coin -> (key: P256K.Schnorr.PrivateKey, redeemScript: Data?) in
            guard let signer = signers[coin.address] else { throw KasiaError.keychainError("Could not derive this spending address") }
            return (try P256K.Schnorr.PrivateKey(dataRepresentation: signer.privateKey), signer.redeemScript)
        }
        let unsigned = KaspaRpcTransaction(
            version: 0,
            inputs: utxos.map { KaspaRpcTransactionInput(previousOutpoint: $0.outpoint, signatureScript: Data(), sequence: 0, sigOpCount: 1) },
            outputs: outputs.map { KaspaRpcTransactionOutput(value: $0.value, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: $0.script)) },
            lockTime: 0, subnetworkId: standardSubnetworkId, gas: 0, payload: payload
        )
        return try signTransaction(unsigned, utxos: utxos, signers: keys)
    }

    /// The least a node relays a signed transaction for.
    static func leastFee(of tx: KaspaRpcTransaction) -> UInt64 {
        KaspaFeePolicy.minimumStandardFee(
            computeMass: computeComputeMass(version: tx.version, inputs: tx.inputs, outputs: tx.outputs, payload: tx.payload),
            estimatedTransactionBytes: estimateTransactionByteCount(version: tx.version, inputs: tx.inputs, outputs: tx.outputs, payload: tx.payload))
    }
}

/// What a send costs. Change too small to keep goes to the fee (`selectUtxosForPayment`), which the
/// wallet loses like any other fee, so it counts in what the Review shows. It isn't part of the
/// base the speed tiers multiply, and a tier's extra comes out of it before anything more is spent.
struct SendFeeEstimate: Equatable {
    let networkFee: UInt64
    let foldedChange: UInt64
    /// A quantum source's coins past one transaction's input cap: they stay on the address,
    /// whose key this send makes public (M2). The Review says so.
    var coinsLeftBehind: Int = 0
    /// The coins the priced send spends ("txid:index"), so a caller can tell whether it empties
    /// its source (`ChatService.sendEmptiesSource`).
    var spentOutpoints: Set<String> = []

    func total(extra: UInt64) -> UInt64 {
        networkFee + max(extra, foldedChange)
    }
}

/// Limits on the fee a user can type for a message (the fee pill in 1:1 and group chats).
/// Messages don't ask for Face ID, so the custom fee is capped, and a fee far above what a
/// message needs asks for a confirm first.
/// A message's speed (owner, 2026-12-08: Normal, Fast, Priority, Edit): every transaction pays its own fee times the scale.
/// Capped at Priority's 5x: a transaction's fee is at most 0.1 KAS at the network's rate (its mass limit), so 5x stays under
/// `MessageFeeLimit.maxSompi` and what's shown is what's paid (audit 2026-12-08 M4).
enum FeeSpeed {
    static let maxScale: Double = 5

    static func clamp(_ scale: Double) -> Double { min(max(1, scale), maxScale) }

    /// Worth asking "Use a High Fee?": a faster speed whose whole fee passes 1 KAS.
    static func needsConfirm(baseSompi: UInt64, scale: Double) -> Bool {
        scale > 1.0001 && Double(baseSompi) * scale > Double(MessageFeeLimit.maxSompi)
    }

    static func scaled(_ baseSompi: UInt64, _ scale: Double) -> UInt64 {
        UInt64((Double(baseSompi) * clamp(scale)).rounded(.up))
    }
}

enum MessageFeeLimit {
    /// 1 KAS. Above this the fee editor refuses, and the builder clamps as a backstop.
    static let maxSompi: UInt64 = 100_000_000
    /// 0.01 KAS - roughly 100x a typical message fee. Above this the editor asks to confirm.
    static let warnSompi: UInt64 = 1_000_000
}
