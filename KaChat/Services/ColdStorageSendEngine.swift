import Foundation

/// Builds unsigned transactions for a Cold Storage (kpub watch-only) address and broadcasts the
/// signed response scanned back from a KasSigner device — the "send" half of Cold Storage
/// (ColdStorageManager only covers the watch-only half). Deliberately has no dependency on
/// WalletManager: this engine never sees a mnemonic or private key, only public addresses and
/// whatever signature KasSigner hands back.
///
/// Selection/mass/fee logic below is a direct, byte-for-byte port of Android's
/// `KaspaUtxoSelector.selectUtxosAndCalculateFee` + `KaspaMass`, not a reuse of this app's shared
/// `KasiaTransactionBuilder` — that shared path can fall back to a cheaper "no change" pricing
/// when leftover change would be dust, which produced a real, lower-than-Android fee (a KasSigner
/// send failed because of it: iPhone priced ~0.0016 KAS where Android priced 0.002036 KAS for the
/// same send). Android's Cold Storage engine deliberately always prices as if there will be a
/// change output specifically to avoid ever underpricing this way (see the comment in
/// `selectUtxos` below) — ported verbatim rather than patched into the shared path, so this stays
/// scoped to Cold Storage.
@MainActor
final class ColdStorageSendEngine {
    static let shared = ColdStorageSendEngine()
    private init() {}

    struct UnsignedColdTx {
        let transaction: KaspaRpcTransaction
        let inputUtxos: [UTXO]
        let feeSompi: UInt64
        let changeSompi: UInt64
        /// Spends from a KasSigner quantum-resistant (KCC-3) address: the request goes as KSPT
        /// 0x06 with a KCC-3 hint on every input and no redeem script, which the unit supplies.
        var isQuantumSource: Bool = false
        /// The unit's number for that address, sent as the hint; nil lets the unit search.
        var quantumUnitIndex: UInt32? = nil
        /// The KCC-3 chain of that number (0 receive, 1 change), sent with it in the hint.
        var quantumUnitChain: UInt32 = 0
        /// Where the change went: a fresh quantum address of the account for a quantum source
        /// (never the source), else the source.
        var changeAddress: String? = nil
        /// A quantum source's spendable coins this transaction couldn't take (past
        /// `KsptCodec.maxInputs`): they stay behind the key this spend reveals.
        var coinsLeftBehind: Int = 0
        /// Pays something out of the account: false for a Compound (back to the source, or a
        /// quantum source's coins moved to another quantum address of the same account). Only a
        /// send that moves money out has its coins remembered after an unknown outcome
        /// (`NodePoolService.submitTransaction(marksUnknownOutcome:)`, audit 2026-12-01-2 L3).
        var movesMoneyOut: Bool = true
        /// The address the send was built from: a coin's own address can be empty from the node pool, so the spent
        /// mark is put on this one (audit 2026-12-10-6 MO7).
        var sourceAddress: String? = nil

        /// The addresses whose key this spend puts on chain: the source, else the inputs' own non-empty addresses (MO7).
        var spentFromAddresses: Set<String> {
            if let sourceAddress, !sourceAddress.isEmpty { return [sourceAddress.lowercased()] }
            return Set(inputUtxos.map { $0.address.lowercased() }.filter { !$0.isEmpty })
        }
    }

    enum ColdSendError: LocalizedError {
        case noSpendableUtxos
        case insufficientFunds
        case tooManyInputs(Int)
        case notSigned
        case inputCountMismatch
        case outputCountMismatch
        case outputMismatch(Int)
        case inputMismatch(Int)
        case inputNotSigned(Int)
        case badSignatureLength(Int)
        case unsupportedSighash(Int)
        /// A quantum (KCC-3) input came back without the unit's `<P> OP_CHECKSIG`, or with one
        /// that isn't the script the address is the hash of.
        case quantumScriptMismatch(Int)
        /// The reply binds covenants, which this send never asked for.
        case unexpectedCovenant
        /// A quantum source's send has change and the account has no unused quantum address to
        /// take it: change back to the source would sit behind the key the spend reveals, which
        /// the hot wallet refuses too (IOS-104).
        case quantumChangeNeedsFreshAddress
        /// Compound on a quantum address moves its coins to an unused quantum address of the
        /// account, and there is none.
        case quantumCompoundNeedsFreshAddress

        var errorDescription: String? {
            switch self {
            case .noSpendableUtxos:
                return AppLocalization.string("No spendable UTXOs at this address")
            case .insufficientFunds:
                return AppLocalization.string("Insufficient funds to cover that amount plus the network fee")
            case .tooManyInputs(let n):
                return String(format: AppLocalization.string("This send would need %lld UTXOs, but KasSigner only supports %lld inputs per transaction. Send a smaller amount or consolidate this address first."), n, KsptCodec.maxInputs)
            case .notSigned:
                return AppLocalization.string("The scanned transaction isn't signed.")
            case .inputCountMismatch:
                return AppLocalization.string("The signed transaction has a different number of inputs, so it won't be broadcast.")
            case .outputCountMismatch:
                return AppLocalization.string("The signed transaction has a different number of outputs, so it won't be broadcast.")
            case .outputMismatch(let i):
                return String(format: AppLocalization.string("The signed transaction's output %lld doesn't match what was sent for signing, so it won't be broadcast."),
                              locale: AppLocalization.locale, Int64(i))
            case .inputMismatch(let i):
                return String(format: AppLocalization.string("The signed transaction's input %lld doesn't match what was sent for signing, so it won't be broadcast."),
                              locale: AppLocalization.locale, Int64(i))
            case .inputNotSigned(let i):
                return String(format: AppLocalization.string("Input %lld wasn't signed, so the transaction won't be broadcast."),
                              locale: AppLocalization.locale, Int64(i))
            case .badSignatureLength(let n):
                return String(format: AppLocalization.string("A signature came back %lld bytes long instead of 64, so the transaction won't be broadcast."),
                              locale: AppLocalization.locale, Int64(n))
            case .unsupportedSighash(let i):
                return String(format: AppLocalization.string("Input %lld was signed with a signature type that doesn't cover the whole transaction, so it won't be broadcast."),
                              locale: AppLocalization.locale, Int64(i))
            case .quantumScriptMismatch(let i):
                return AppLocalization.string("KasSigner didn't return the key script for this quantum-resistant address, so it won't be broadcast. Check the unit runs KasSigner v1.1 or later and holds this address.") + " (#\(i))"
            case .unexpectedCovenant:
                return AppLocalization.string("The signed transaction adds covenant terms this send never asked for, so it won't be broadcast.")
            case .quantumChangeNeedsFreshAddress:
                return AppLocalization.string("This send puts this address's key on chain, so its change can't come back here. Add an unused quantum-resistant address from KasSigner first (a change address, #0 to #4, is best), or send the whole balance.")
            case .quantumCompoundNeedsFreshAddress:
                return AppLocalization.string("Compounding puts this address's key on chain, so its coins move to an unused quantum-resistant address of this account. Add one from KasSigner first (a change address, #0 to #4, is best).")
            }
        }
    }

    /// Standard Schnorr signature script size (0x41 push + 64-byte sig + 0x01 sighash) — used to
    /// price the eventual *signed* transaction even though the unsigned one built here carries no
    /// real signature bytes yet. Matches Android's SCHNORR_SIG_SCRIPT_LEN.
    private nonisolated static let schnorrSigScriptLen: UInt64 = 66
    /// A KCC-3 (quantum-resistant) input's signature script: the signature as above, then the
    /// 34-byte redeem `<P> OP_CHECKSIG` pushed (1 + 34).
    private nonisolated static let kcc3SigScriptLen: UInt64 = 66 + 1 + 34

    /// The signature script one input from `address` will carry, for pricing.
    nonisolated static func signatureScriptLength(spending address: String?) -> UInt64 {
        guard let address, ColdStorageManager.isScriptHashAddress(address) else { return schnorrSigScriptLen }
        return kcc3SigScriptLen
    }

    // MARK: - Mass / fee (KaspaMass.kt port)

    /// Verified against Android's own cited real-world result: 1 input, two 34-byte outputs, no
    /// payload -> mass 2036 (a real mainnet rejection Android hit and reproduced exactly).
    nonisolated static func calculateMass(numInputs: Int, outputScriptLens: [Int], payloadSize: Int, sigOpCountPerInput: Int = 1, sigScriptLenPerInput: UInt64 = 66) -> UInt64 {
        let totalSigScriptBytes = UInt64(numInputs) * sigScriptLenPerInput

        var byteSize: UInt64 = 2 // version (u16)
        byteSize += 8 // input count
        byteSize += UInt64(numInputs) * (36 + 8 + 8) + totalSigScriptBytes // outpoint + sigscript-len field + sequence, + actual sigscript bytes
        byteSize += 8 // output count

        var scriptPubKeyMass: UInt64 = 0
        for scriptLen in outputScriptLens {
            byteSize += 8 + 2 + 8 + UInt64(scriptLen) // value + scriptVersion + scriptLen + script
            scriptPubKeyMass += (2 + UInt64(scriptLen)) * 10
        }

        byteSize += 8  // lockTime
        byteSize += 20 // subnetworkId
        byteSize += 8  // gas
        byteSize += 32 // payload hash (fixed 32 bytes regardless of payload length)
        byteSize += 8  // payload length
        byteSize += UInt64(payloadSize)

        let sigOpMass = UInt64(numInputs) * UInt64(sigOpCountPerInput) * 1000
        let computeMass = byteSize * 1 + scriptPubKeyMass + sigOpMass

        // Post-"Toccata" RPC minimum-standard-fee policy: the real fee floor is
        // 100 sompi * max(computeMass, 2 * transactionByteSize), not compute mass alone.
        return max(computeMass, byteSize * 2)
    }

    /// fee = mass * max(networkMinimum, rate)
    nonisolated static func calculateFee(mass: UInt64, rateSompiPerGram: UInt64) -> UInt64 {
        mass.saturatingMultiplied(by: max(rateSompiPerGram, KaspaFeePolicy.minimumRelayFeePerGramSompi))
    }

    /// Reference mass (1 input, two standard 34-byte P2PK outputs) — used only to convert a
    /// user-entered total fee (KAS) into a sompi-per-gram rate in the send screen's fee editor.
    /// The real per-send mass can differ slightly by input count; Android uses this identical
    /// shortcut for the same conversion.
    nonisolated static let referenceMassForFeeEditor: UInt64 = calculateMass(numInputs: 1, outputScriptLens: [34, 34], payloadSize: 0)

    // MARK: - UTXO selection

    private struct Selection {
        let utxos: [UTXO]
        let feeSompi: UInt64
        let finalAmount: UInt64
        let changeSompi: UInt64
    }

    /// Port of Android's `KaspaUtxoSelector.selectUtxosAndCalculateFee`. Always prices as if
    /// there will be a change output — if change ends up being dust and gets dropped from the
    /// final transaction, the real required fee is only lower, so this direction never
    /// underpays the network (the bug this replaced could: it priced as "no change" whenever
    /// change alone would be dust, silently shipping a too-low fee for a device to reject).
    private static func selectUtxos(
        from utxos: [UTXO],
        amountSompi: UInt64,
        feeRateSompiPerGram: UInt64,
        recipientScriptLen: Int,
        changeScriptLen: Int,
        leadingOutpoint: String? = nil,
        sigScriptLen: UInt64 = 66
    ) -> Selection? {
        var sorted = utxos.sorted { $0.amount > $1.amount }
        // A coin a "Not confirmed" send spent goes first, so this send and that one can't both
        // land (`ChatService.conflictingOutpoint`, as the hot wallet's sends do).
        if let leadingOutpoint,
           let index = sorted.firstIndex(where: { "\($0.outpoint.transactionId):\($0.outpoint.index)" == leadingOutpoint }) {
            sorted.insert(sorted.remove(at: index), at: 0)
        }
        var selected: [UTXO] = []
        var totalSelected: UInt64 = 0
        var estimatedFee: UInt64 = 0
        let outputScriptLens = [recipientScriptLen, changeScriptLen]

        for utxo in sorted {
            selected.append(utxo)
            let (nextTotal, overflow) = totalSelected.addingReportingOverflow(utxo.amount)
            if overflow { return nil }
            totalSelected = nextTotal

            let mass = calculateMass(numInputs: selected.count, outputScriptLens: outputScriptLens, payloadSize: 0, sigScriptLenPerInput: sigScriptLen)
            estimatedFee = calculateFee(mass: mass, rateSompiPerGram: feeRateSompiPerGram)

            if totalSelected >= amountSompi.addingSaturated(estimatedFee) { break }
        }

        var finalAmount = amountSompi
        var requiredAmount = amountSompi.addingSaturated(estimatedFee)

        if totalSelected < requiredAmount {
            // "Max Send" leeway: if we're within 2000 sompi, trim the amount down to what's
            // actually available rather than failing outright.
            if totalSelected > estimatedFee && (requiredAmount - totalSelected) < 2000 {
                finalAmount = totalSelected - estimatedFee
                requiredAmount = totalSelected
            } else {
                return nil
            }
        }

        let changeAmount = totalSelected - finalAmount - estimatedFee
        return repricedForStorage(Selection(utxos: selected, feeSompi: estimatedFee, finalAmount: finalAmount, changeSompi: changeAmount),
                                  rate: feeRateSompiPerGram)
    }

    /// Coin control: prices and validates a user-picked, fixed set of UTXOs instead of greedily
    /// growing one. Otherwise identical to `selectUtxos` (same "close enough, trim the amount"
    /// leeway, same always-price-a-change-output policy).
    private static func buildManualSelection(
        utxos: [UTXO],
        amountSompi: UInt64,
        feeRateSompiPerGram: UInt64,
        recipientScriptLen: Int,
        changeScriptLen: Int,
        sigScriptLen: UInt64 = 66
    ) -> Selection? {
        guard !utxos.isEmpty else { return nil }
        guard let totalSelected = utxos.checkedTotalAmount else { return nil }
        let mass = calculateMass(numInputs: utxos.count, outputScriptLens: [recipientScriptLen, changeScriptLen], payloadSize: 0, sigScriptLenPerInput: sigScriptLen)
        let estimatedFee = calculateFee(mass: mass, rateSompiPerGram: feeRateSompiPerGram)

        var finalAmount = amountSompi
        let requiredAmount = amountSompi.addingSaturated(estimatedFee)
        if totalSelected < requiredAmount {
            if totalSelected > estimatedFee && (requiredAmount - totalSelected) < 2000 {
                finalAmount = totalSelected - estimatedFee
            } else {
                return nil
            }
        }

        let changeAmount = totalSelected - finalAmount - estimatedFee
        return repricedForStorage(Selection(utxos: utxos, feeSompi: estimatedFee, finalAmount: finalAmount, changeSompi: changeAmount),
                                  rate: feeRateSompiPerGram)
    }

    /// A selection priced on the larger of its compute and storage masses, as a node judges its fee (rusty-kaspa
    /// `calculated_feerate`; audit 2026-12-20: on compute mass alone, a small send carved out of a big coin paid a fraction
    /// of its rate and waited hours). The extra comes out of the change, or out of the amount on a Max send; one the change
    /// can't cover is left as it was, as before.
    private static func repricedForStorage(_ selection: Selection, rate: UInt64) -> Selection {
        let inputs = selection.utxos.map(\.amount)
        let total = inputs.reduce(UInt64(0)) { $0.addingSaturated($1) }
        let computeFee = selection.feeSompi
        // everything to the recipient but the fee: a Max send, whose amount pays the extra
        let isMax = selection.changeSompi == 0 && selection.finalAmount.addingSaturated(computeFee) == total
        var amount = selection.finalAmount
        var change = selection.changeSompi
        var fee = computeFee
        for _ in 0..<4 {
            let storage = KasiaTransactionBuilder.storageMass(inputAmounts: inputs, outputAmounts: change > 0 ? [amount, change] : [amount])
            let needed = max(computeFee, calculateFee(mass: storage, rateSompiPerGram: rate))
            guard needed > fee else { break }
            let extra = needed - fee
            if change > extra {
                change -= extra
            } else if change > 0 {
                // all of it to the fee: one output then, whose storage mass is less. Never more than the build would fold itself:
                // past that the selection goes back as it was and the build refuses as before (audit 2026-12-20 review)
                guard change <= KasiaTransactionBuilder.maxFoldedChangeSompi else { return selection }
                fee += change
                change = 0
                continue
            } else if isMax, amount > extra {
                amount -= extra
            } else {
                return selection
            }
            fee = needed
        }
        return Selection(utxos: selection.utxos, feeSompi: fee, finalAmount: amount, changeSompi: change)
    }

    // MARK: - Build

    /// Fetches UTXOs at `fromAddress` and builds (but does not sign) a transfer to `toAddress`.
    /// `feeRateOverride`, if given, is a sompi-per-mass-gram rate the user chose explicitly (via
    /// the send screen's "Adjust Network Fee" editor); otherwise this fetches the network's live
    /// quoted rate, same as Android. `manualUtxos`, if given (coin control), fixes the exact
    /// input set instead of letting `selectUtxos` greedily grow one — re-resolved against this
    /// call's own fresh `getUtxosByAddresses` fetch by outpoint, not used as-is, so a UTXO spent
    /// since the coin-control picker was shown can't silently get included. `previewed`: those
    /// coins are `previewAutomaticSelection`'s, not the user's pick, so a coin may still be added.
    func buildUnsignedTransaction(
        fromAddress: String,
        toAddress: String,
        amountSompi: UInt64,
        feeRateOverride: UInt64? = nil,
        manualUtxos: [UTXO]? = nil,
        previewed: Bool = false,
        changeAddress: String? = nil,
        quantumUnitIndex: UInt32? = nil,
        quantumUnitChain: ColdQuantumAddress.Chain = .receive
    ) async throws -> UnsignedColdTx {
        guard amountSompi > 0 else {
            throw KasiaError.networkError("Amount must be greater than zero")
        }
        if let reason = KaspaAddress.otherNetworkReason(toAddress) { throw KasiaError.networkError(reason) }
        // whatever handed it over (a name service, a scan), only a valid address of this network
        guard KaspaAddress.isValidOnActiveNetwork(toAddress),
              let recipientScript = KaspaAddress.scriptPublicKey(from: toAddress),
              let changeScript = KaspaAddress.scriptPublicKey(from: changeAddress ?? fromAddress) else {
            throw KasiaError.invalidAddress
        }

        let spendable = try await spendableCoins(at: fromAddress)
        guard !spendable.isEmpty else { throw ColdSendError.noSpendableUtxos }
        let sigScriptLen = Self.signatureScriptLength(spending: fromAddress)

        let feeRate: UInt64
        if let feeRateOverride {
            feeRate = feeRateOverride
        } else {
            feeRate = await Self.fetchQuotedFeeRateSompiPerGram()
        }

        // After a "Not confirmed" send from this address, an automatic selection leads with one
        // of its coins, so at most one of the two can land (CLAUDE.md, Coins). A coin-control
        // pick is the person's own and is left as it is.
        let leadingOutpoint = ChatService.shared.conflictingOutpoint(in: spendable)
        let selectionResult: Selection?
        let isQuantumSource = ColdStorageManager.isScriptHashAddress(fromAddress)
        let resolvedManual: [UTXO]? = manualUtxos.flatMap { manual -> [UTXO]? in
            guard !manual.isEmpty else { return nil }
            let freshByOutpoint = Dictionary(
                spendable.map { ("\($0.outpoint.transactionId):\($0.outpoint.index)", $0) },
                uniquingKeysWith: { first, _ in first }
            )
            return manual.compactMap { freshByOutpoint["\($0.outpoint.transactionId):\($0.outpoint.index)"] }
        }
        // The review's preview without the coin to lead with (the earlier send ended after it
        // was shown) is chosen again here, leading with it.
        let previewMissesLead = previewed && leadingOutpoint.map { lead in
            !(resolvedManual ?? []).contains { "\($0.outpoint.transactionId):\($0.outpoint.index)" == lead }
        } == true
        var coinsLeftBehind = 0
        if isQuantumSource {
            // A quantum source spends every coin it can: this spend puts its key on chain, and
            // any coin left at the address would sit behind that key. Coin control has no say;
            // only past one transaction's input cap do coins stay, and the review says so.
            let all = Self.quantumSourceCoins(spendable, leadingOutpoint: leadingOutpoint)
            coinsLeftBehind = spendable.count - all.count
            selectionResult = Self.buildManualSelection(
                utxos: all,
                amountSompi: amountSompi,
                feeRateSompiPerGram: feeRate,
                recipientScriptLen: recipientScript.count,
                changeScriptLen: changeScript.count,
                sigScriptLen: sigScriptLen
            )
        } else if let resolvedManual, !previewMissesLead {
            selectionResult = Self.buildManualSelection(
                utxos: resolvedManual,
                amountSompi: amountSompi,
                feeRateSompiPerGram: feeRate,
                recipientScriptLen: recipientScript.count,
                changeScriptLen: changeScript.count,
                sigScriptLen: sigScriptLen
            )
        } else {
            selectionResult = Self.selectUtxos(
                from: spendable,
                amountSompi: amountSompi,
                feeRateSompiPerGram: feeRate,
                recipientScriptLen: recipientScript.count,
                changeScriptLen: changeScript.count,
                leadingOutpoint: leadingOutpoint,
                sigScriptLen: sigScriptLen
            )
        }
        guard var selection = selectionResult else {
            throw ColdSendError.insufficientFunds
        }
        // Change the storage mass won't take: one more coin first (the largest left), as the hot
        // wallet's selector does, so it can stay rather than go to the fee or be refused.
        let isAutomatic = !isQuantumSource && (previewed || (manualUtxos?.isEmpty ?? true))
        if isAutomatic, selection.changeSompi > 0, selection.utxos.count < KsptCodec.maxInputs,
           !KasiaTransactionBuilder.fitsStorageMass(
               inputAmounts: selection.utxos.map(\.amount),
               outputAmounts: [selection.finalAmount, selection.changeSompi]
           ) {
            let chosen = Set(selection.utxos.map(\.id))
            if let extra = spendable.filter({ !chosen.contains($0.id) }).max(by: { $0.amount < $1.amount }),
               let wider = Self.buildManualSelection(
                   utxos: selection.utxos + [extra],
                   amountSompi: amountSompi,
                   feeRateSompiPerGram: feeRate,
                   recipientScriptLen: recipientScript.count,
                   changeScriptLen: changeScript.count,
                   sigScriptLen: sigScriptLen
               ),
               KasiaTransactionBuilder.fitsStorageMass(
                   inputAmounts: wider.utxos.map(\.amount),
                   outputAmounts: [wider.finalAmount, wider.changeSompi]
               ) {
                selection = wider
            }
        }
        guard selection.utxos.count <= KsptCodec.maxInputs else {
            throw ColdSendError.tooManyInputs(selection.utxos.count)
        }

        var outputs: [KaspaRpcTransactionOutput] = [
            KaspaRpcTransactionOutput(value: selection.finalAmount, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: recipientScript))
        ]
        // Keep the change whenever this transaction's storage mass allows it - the flat 0.2 KAS
        // floor here handed up to 0.2 KAS of change to the miners for change the network (and
        // KasSigner, whose own dust rule is the same storage-mass test) would accept. Only a
        // remainder of at most 0.1 KAS may be folded into the fee; a bigger one that can't stand
        // as an output means this amount can't be sent from these coins, so it is refused.
        var changeSompi: UInt64 = 0
        if selection.changeSompi > 0 {
            if KasiaTransactionBuilder.fitsStorageMass(
                inputAmounts: selection.utxos.map(\.amount),
                outputAmounts: [selection.finalAmount, selection.changeSompi]
            ) {
                // Never change back onto the key this spend reveals (IOS-104, as the hot wallet).
                if isQuantumSource, (changeAddress ?? fromAddress).lowercased() == fromAddress.lowercased() {
                    throw ColdSendError.quantumChangeNeedsFreshAddress
                }
                changeSompi = selection.changeSompi
                outputs.append(KaspaRpcTransactionOutput(value: selection.changeSompi, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: changeScript)))
            } else if selection.changeSompi > KasiaTransactionBuilder.maxFoldedChangeSompi {
                throw KasiaError.networkError(KasiaTransactionBuilder.smallSendMassMessage)
            }
        }
        // The recipient's output must fit too (a small amount from a big coin doesn't), or the
        // node refuses what KasSigner signed.
        guard KasiaTransactionBuilder.fitsStorageMass(
            inputAmounts: selection.utxos.map(\.amount),
            outputAmounts: outputs.map(\.value)
        ) else {
            throw KasiaError.networkError(KasiaTransactionBuilder.smallSendMassMessage)
        }

        let transaction = KaspaRpcTransaction(
            version: 0,
            inputs: selection.utxos.map { utxo in
                KaspaRpcTransactionInput(previousOutpoint: utxo.outpoint, signatureScript: Data(), sequence: 0, sigOpCount: 1)
            },
            outputs: outputs,
            lockTime: 0,
            subnetworkId: KasiaTransactionBuilder.standardSubnetworkId,
            gas: 0,
            payload: Data()
        )

        // the fee actually paid: everything the inputs hold that no output carries (a folded
        // remainder included), so the confirmation screen shows the real amount
        let inputTotal = try selection.utxos.totalAmount()
        let outputTotal = outputs.reduce(UInt64(0)) { $0.addingSaturated($1.value) }
        let paidFee = inputTotal >= outputTotal ? inputTotal - outputTotal : selection.feeSompi
        var unsigned = UnsignedColdTx(transaction: transaction, inputUtxos: selection.utxos, feeSompi: paidFee, changeSompi: changeSompi)
        unsigned.isQuantumSource = isQuantumSource
        unsigned.quantumUnitIndex = quantumUnitIndex
        unsigned.quantumUnitChain = quantumUnitChain.rawValue
        unsigned.changeAddress = changeSompi > 0 ? (changeAddress ?? fromAddress) : nil
        unsigned.coinsLeftBehind = coinsLeftBehind
        unsigned.sourceAddress = fromAddress
        let target = toAddress.lowercased()
        let sameQuantumAccount: Bool = {
            guard isQuantumSource,
                  let to = ColdStorageManager.shared.quantumAddressRecord(toAddress)?.account.id,
                  let from = ColdStorageManager.shared.quantumAddressRecord(fromAddress)?.account.id else { return false }
            return to == from
        }()
        unsigned.movesMoneyOut = target != fromAddress.lowercased() && !sameQuantumAccount
        return unsigned
    }

    struct AutomaticSelectionPreview {
        let utxos: [UTXO]
        let feeSompi: UInt64
    }

    /// Live preview of what automatic selection *would* pick for `amountSompi` at
    /// `feeRateSompiPerGram` — same selector `buildUnsignedTransaction` itself uses, just without
    /// actually building. Lets the send form show a fee that's already exact (not the 1-input
    /// reference-mass guess) whenever a fresh preview is available, and — critically — lets the
    /// form pass this exact same UTXO set into the real build as `manualUtxos`, so the two numbers
    /// can't diverge the way they could when each independently guessed at the input count.
    /// Priced at the recipient's real script (35 bytes for a quantum address), 34 bytes until
    /// there is one, so its fee is what the build charges for the same coins.
    func previewAutomaticSelection(fromAddress: String, toAddress: String? = nil, amountSompi: UInt64, feeRateSompiPerGram: UInt64) async -> AutomaticSelectionPreview? {
        guard amountSompi > 0, let spendable = try? await spendableCoins(at: fromAddress), !spendable.isEmpty else {
            return nil
        }
        // A quantum source spends all its coins (see the build), so that is what's priced.
        if ColdStorageManager.isScriptHashAddress(fromAddress) {
            let all = Self.quantumSourceCoins(spendable, leadingOutpoint: ChatService.shared.conflictingOutpoint(in: spendable))
            guard let selection = Self.buildManualSelection(
                utxos: all,
                amountSompi: amountSompi,
                feeRateSompiPerGram: feeRateSompiPerGram,
                recipientScriptLen: Self.scriptLength(of: toAddress),
                changeScriptLen: Self.scriptLength(of: fromAddress),
                sigScriptLen: Self.signatureScriptLength(spending: fromAddress)
            ) else { return nil }
            return AutomaticSelectionPreview(utxos: selection.utxos, feeSompi: selection.feeSompi)
        }
        guard let selection = Self.selectUtxos(
            from: spendable,
            amountSompi: amountSompi,
            feeRateSompiPerGram: feeRateSompiPerGram,
            recipientScriptLen: Self.scriptLength(of: toAddress),
            changeScriptLen: Self.scriptLength(of: fromAddress),
            // the same lead the build takes, so the review shows the coins it will spend
            leadingOutpoint: ChatService.shared.conflictingOutpoint(in: spendable),
            sigScriptLen: Self.signatureScriptLength(spending: fromAddress)
        ) else {
            return nil
        }
        return AutomaticSelectionPreview(utxos: selection.utxos, feeSompi: selection.feeSompi)
    }

    /// Max sendable amount (full balance minus estimated fee, no change output) for the Max
    /// button in the send form — same shape as Android's own Max button: prices using every
    /// spendable UTXO as the input count (a full-balance send will need close to all of them
    /// anyway) rather than running the incremental selection loop. If coin control has fixed a
    /// UTXO set, Max reflects only that subset (re-resolved against this call's own fresh fetch,
    /// same as `buildUnsignedTransaction`) rather than the whole address's balance.
    /// Priced at the recipient's real script, as the build is: a quantum (35-byte) recipient
    /// priced as 34 bytes left Max a few sompi short of its fee.
    func estimateMaxAmount(fromAddress: String, toAddress: String? = nil, feeRateOverride: UInt64? = nil, manualUtxos: [UTXO]? = nil) async throws -> UInt64 {
        let spendable = try await spendableCoins(at: fromAddress)
        guard !spendable.isEmpty else { throw ColdSendError.noSpendableUtxos }

        let utxosToUse: [UTXO]
        if let manualUtxos, !manualUtxos.isEmpty {
            let freshByOutpoint = Dictionary(
                spendable.map { ("\($0.outpoint.transactionId):\($0.outpoint.index)", $0) },
                uniquingKeysWith: { first, _ in first }
            )
            utxosToUse = manualUtxos.compactMap { freshByOutpoint["\($0.outpoint.transactionId):\($0.outpoint.index)"] }
            guard !utxosToUse.isEmpty else { return 0 }
        } else if ColdStorageManager.isScriptHashAddress(fromAddress) {
            // A quantum source's build spends `quantumSourceCoins`, which after a "Not confirmed"
            // send leads with that send's coin in place of the 32nd largest: Max is priced on the
            // same coins, or past 32 coins it offered more than the build can reach (release
            // audit 2026-11-27, Low).
            utxosToUse = Self.quantumSourceCoins(spendable, leadingOutpoint: ChatService.shared.conflictingOutpoint(in: spendable))
        } else {
            // Only as much as ONE transaction can actually spend. `selectUtxos` takes UTXOs
            // largest-first and stops when the amount is covered, so the most a single send can
            // move is the largest `KsptCodec.maxInputs` of them. Summing all of them, which is
            // what this used to do, offered a Max that could not be built: the build needs every
            // UTXO to reach it, trips `tooManyInputs`, and refuses - and the reader only finds
            // that out after pressing Build. Compound is the way to spend the rest, and it is a
            // tap away in the same menu.
            // After a "Not confirmed" send the selector leads with one of its coins, wherever it
            // ranks (`selectUtxos`), so Max does too: else past the cap it offered the largest
            // coins' sum, which the lead plus the others can't reach (audit 2026-12-01-2 L1).
            utxosToUse = Self.quantumSourceCoins(spendable, leadingOutpoint: ChatService.shared.conflictingOutpoint(in: spendable))
        }

        let totalBalance = try utxosToUse.totalAmount()
        let feeRate: UInt64
        if let feeRateOverride {
            feeRate = feeRateOverride
        } else {
            feeRate = await Self.fetchQuotedFeeRateSompiPerGram()
        }

        let mass = Self.calculateMass(
            numInputs: max(utxosToUse.count, 1),
            outputScriptLens: [Self.scriptLength(of: toAddress), Self.scriptLength(of: fromAddress)],
            payloadSize: 0,
            sigScriptLenPerInput: Self.signatureScriptLength(spending: fromAddress)
        )
        let fee = Self.calculateFee(mass: mass, rateSompiPerGram: feeRate)

        guard totalBalance > fee else { return 0 }
        return totalBalance - fee
    }

    /// Cold-storage "Compound UTXOs" is a single self-send that merges as many of this address's
    /// UTXOs as one KasSigner-signable transaction can hold. A KSPT transaction is capped at
    /// `KsptCodec.maxInputs` inputs, so this returns the largest up-to-cap spendable UTXOs at
    /// `fromAddress` (largest-first, so each round sheds the most value and converges fastest),
    /// plus whether more than that many remain. Merging cap -> 1 per round means an address with
    /// N UTXOs takes ceil((N-1)/(cap-1)) rounds; the caller repeats Compound until a single UTXO
    /// is left. The same coins as `buildUnsignedTransaction` (`spendableCoins`).
    func compoundInputs(fromAddress: String) async throws -> (utxos: [UTXO], hasMore: Bool) {
        let spendable = try await spendableCoins(at: fromAddress)
        guard !spendable.isEmpty else { throw ColdSendError.noSpendableUtxos }
        let sorted = spendable.sorted { $0.amount > $1.amount }
        let capped = Array(sorted.prefix(KsptCodec.maxInputs))
        return (capped, sorted.count > KsptCodec.maxInputs)
    }

    /// The coins a quantum source's transaction takes: all of them up to the input cap, the
    /// largest first, a coin a "Not confirmed" send spent leading (as the automatic selector).
    private static func quantumSourceCoins(_ spendable: [UTXO], leadingOutpoint: String?) -> [UTXO] {
        var sorted = spendable.sorted { $0.amount > $1.amount }
        if let leadingOutpoint,
           let index = sorted.firstIndex(where: { "\($0.outpoint.transactionId):\($0.outpoint.index)" == leadingOutpoint }) {
            sorted.insert(sorted.remove(at: index), at: 0)
        }
        return Array(sorted.prefix(KsptCodec.maxInputs))
    }

    /// Change addresses handed to a request built this session and not released: a second send
    /// built before the first one's change shows on chain must not pick the same address.
    private var reservedQuantumChange: Set<String> = []

    /// Where a send from a quantum address puts its change (and where Compound moves a quantum
    /// address's coins): another quantum address of the same account that holds nothing, has
    /// never been used and has never spent, as the hot wallet sends a quantum source's change to
    /// a fresh slot - the spend makes the source's key public. Change-chain #0-4 first, the ones
    /// KasSigner itself marks as CHANGE when it shows the outputs; then other change-chain
    /// addresses; receive addresses last. Used-ness is probed fresh (the session's "unused"
    /// cache can be stale), and the pick is reserved until `releaseQuantumChange`, or for good
    /// once the send goes out (`noteQuantumChangeSent`). Nil when there is none or `fromAddress`
    /// isn't a quantum address.
    func freshQuantumChangeAddress(for fromAddress: String) async -> String? {
        let manager = ColdStorageManager.shared
        guard let account = manager.quantumAddressRecord(fromAddress)?.account else { return nil }
        let source = fromAddress.lowercased()
        // Never an address the person hid: it was put out of sight, and change landing there
        // would be too. Never one a multisig wallet watches: the unit can't spend it alone
        // (audit 2026-12-05, from K Desktop's port). Hidden flags are filed by position.
        let hidden = manager.hiddenIndexSet(accountId: account.id)
        let ranked = manager.currentQuantumAddresses(of: account).enumerated()
            .filter { $0.element.address != source && !reservedQuantumChange.contains($0.element.address) }
            .filter { !hidden.contains(ColdStorageManager.quantumIndexBase + $0.offset) }
            .filter { MultisigManager.shared.wallet(watching: $0.element.address) == nil }
            .sorted { lhs, rhs in
                let l = Self.changeRank(lhs.element), r = Self.changeRank(rhs.element)
                return l != r ? l < r : lhs.offset < rhs.offset
            }
            .map(\.element.address)
        guard !ranked.isEmpty,
              let utxos = try? await NodePoolService.shared.getUtxosByAddresses(ranked) else { return nil }
        // by the address read for, not the coin's own (empty from some nodes) (audit 2026-12-10-6 MO7)
        let funded = Set(UTXOsByAddress.group(utxos, asked: ranked).keys)
        for candidate in ranked where !funded.contains(candidate.lowercased()) {
            // never used: no transaction in its history, read now; a read that failed counts as
            // used. A spend would have shown as use, but a revealed key is never change.
            guard await ChatService.shared.spendingAddressUsedState(candidate, skipSessionCache: true) == false,
                  await ChatService.shared.quantumAddressSpentState(candidate) != true else { continue }
            // another build may have taken it while this one was reading
            guard !reservedQuantumChange.contains(candidate) else { continue }
            reservedQuantumChange.insert(candidate)
            return candidate
        }
        return nil
    }

    /// The change addresses reserved this session (lowercased), for `OwnChangeLedger`.
    var reservedChangeAddresses: Set<String> { Set(reservedQuantumChange.map { $0.lowercased() }) }

    /// Hands back a change address `freshQuantumChangeAddress` reserved, for a request that was
    /// rebuilt, failed or abandoned before it went out.
    func releaseQuantumChange(_ address: String?) {
        guard let address else { return }
        reservedQuantumChange.remove(address.lowercased())
    }

    /// The send went out: its change address is used from now on, whatever the history API
    /// says until it indexes the transaction.
    func noteQuantumChangeSent(_ address: String?) {
        guard let address else { return }
        ChatService.shared.markSpendingAddressUsed(address.lowercased())
    }

    /// 0: change chain #0-4 (the unit marks them CHANGE), 1: other change-chain, 2: the rest with
    /// the unit's number known, 3: no number (nothing says it was read off the unit).
    private static func changeRank(_ entry: ColdQuantumAddress) -> Int {
        if entry.unitMarksAsChange { return 0 }
        if entry.chain == .change { return entry.unitIndex == nil ? 3 : 1 }
        return entry.unitIndex == nil ? 3 : 2
    }

    /// What a send from this address may spend, as for a hot-wallet spending address: a mining
    /// reward only once mature, and not a coin a send has just spent (held two minutes,
    /// `ChatService.unreservedUtxos`).
    private func spendableCoins(at address: String) async throws -> [UTXO] {
        let utxos = try await NodePoolService.shared.getUtxosByAddresses([address])
        // only the backup server answered: say so, not that the address is empty (audit 2026-12-08 L14)
        try ChatService.shared.requireNodeAnswer(utxos, for: [address])
        let virtualDaaScore = await ChatService.shared.resolveVirtualDaaScore(nil, utxos: utxos)
        // With no DAA score, a mining reward counts as not mature here: a KSPT signed on the unit with one the node then
        // refuses costs a signing round (audit 2026-12-10 L10). Hot sends keep `spendableUtxos`' own rule.
        let matured = virtualDaaScore == nil ? utxos.filter { !$0.isCoinbase } : utxos
        return ChatService.shared.unreservedUtxos(ChatService.spendableUtxos(matured, virtualDaaScore: virtualDaaScore))
    }

    /// An address's script length for pricing; 34 (P2PK) when there's no valid address yet.
    private static func scriptLength(of address: String?) -> Int {
        address.flatMap { KaspaAddress.scriptPublicKey(from: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }?.count ?? 34
    }

    /// The most the REST API's fee quote is taken at: 10x the relay floor. Only a node is trusted
    /// for more (audit 2026-12-10-2 M1).
    static let restFeeRateCapSompiPerGram: UInt64 = KaspaFeePolicy.minimumRelayFeePerGramSompi * 10

    /// Live quoted fee rate (sompi per mass-gram): the node's own "normal" estimate, as hot sends
    /// price theirs, never under the protocol minimum. Only when no node answers, the REST API's
    /// quote, clamped to 10x the minimum: a broken or hostile REST server could otherwise make
    /// every KasSigner sign a spend paying hundreds of KAS (audit 2026-12-10-2 M1). Falls back to
    /// the minimum when neither answers.
    static func fetchQuotedFeeRateSompiPerGram() async -> UInt64 {
        let minimum = KaspaFeePolicy.minimumRelayFeePerGramSompi
        // One server answering NaN, infinity or 1e30 is ignored rather than paid (IOS-061).
        if let estimate = try? await NodePoolService.shared.feeEstimate() {
            let quoted = estimate.normal.feerate
            if quoted.isFinite, quoted >= 0, quoted <= KachatNames.maxFeerate {
                return max(UInt64(quoted.rounded(.up)), minimum)
            }
        }
        guard let decoded = await fetchFeeEstimateResponse() else { return minimum }
        guard let quoted = decoded.normalBuckets.first?.feerate,
              quoted.isFinite, quoted >= 0, quoted <= KachatNames.maxFeerate else { return minimum }
        return min(max(UInt64(quoted.rounded(.up)), minimum), restFeeRateCapSompiPerGram)
    }

    private struct FeeEstimateResponseBucket: Decodable {
        let feerate: Double
        let estimatedSeconds: Double?
    }

    private struct FeeEstimateResponse: Decodable {
        let priorityBucket: FeeEstimateResponseBucket?
        let normalBuckets: [FeeEstimateResponseBucket]
        let lowBuckets: [FeeEstimateResponseBucket]
    }

    private static func fetchFeeEstimateResponse() async -> FeeEstimateResponse? {
        guard var components = URLComponents(string: AppSettings.load().kaspaRestAPIURL) else { return nil }
        components.path += "/info/fee-estimate"
        guard let url = components.url else { return nil }

        // Explicit timeout: the session default is 60s, and a stalled explorer would otherwise
        // hold the fee estimate (and the send flow waiting on it) for a full minute.
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                return nil
            }
            return try JSONDecoder().decode(FeeEstimateResponse.self, from: data)
        } catch {
            return nil
        }
    }

    /// KSPT-encodes `tx` for display as an (animated) QR sequence — see `QrFrameChunker`.
    func toKspt(_ tx: UnsignedColdTx) throws -> Data {
        let inputs = tx.transaction.inputs.enumerated().map { index, input -> KsptCodec.UnsignedInput in
            let utxo = tx.inputUtxos[index]
            return KsptCodec.UnsignedInput(
                prevTxId: input.previousOutpoint.transactionId,
                prevIndex: input.previousOutpoint.index,
                amountSompi: utxo.amount,
                sequence: input.sequence,
                sigOpCount: input.sigOpCount,
                spkVersion: 0,
                spkScriptHex: utxo.scriptPublicKey.hexString
            )
        }
        let outputs = tx.transaction.outputs.map { output in
            KsptCodec.UnsignedOutput(
                valueSompi: output.value,
                spkVersion: output.scriptPublicKey.version,
                spkScriptHex: output.scriptPublicKey.script.hexString
            )
        }
        // A quantum (KCC-3) source goes as KSPT 0x06 - only KasSigner v1.1 and later read it - with
        // a KCC-3 hint per input when the address's number is known and no redeem script: the
        // unit supplies `<P> OP_CHECKSIG` when it signs. Everything else stays 0x01, which every
        // KasSigner reads.
        if tx.isQuantumSource {
            let hint: KsptCodec.InputHint? = tx.quantumUnitIndex.map { .kcc3(chain: tx.quantumUnitChain, addrIndex: $0) }
            return try KsptCodec.encodeUnsignedV6(
                txVersion: tx.transaction.version,
                lockTime: tx.transaction.lockTime,
                subnetworkIdHex: tx.transaction.subnetworkId.hexString,
                gas: tx.transaction.gas,
                payloadHex: tx.transaction.payload.isEmpty ? nil : tx.transaction.payload.hexString,
                inputs: inputs,
                inputHints: Array(repeating: hint, count: inputs.count),
                outputs: outputs
            )
        }
        return try KsptCodec.encodeUnsigned(
            txVersion: tx.transaction.version,
            lockTime: tx.transaction.lockTime,
            subnetworkIdHex: tx.transaction.subnetworkId.hexString,
            gas: tx.transaction.gas,
            payloadHex: tx.transaction.payload.isEmpty ? nil : tx.transaction.payload.hexString,
            inputs: inputs,
            outputs: outputs
        )
    }

    /// Merges a scanned signed-KSPT response's per-input Schnorr signatures back into
    /// `unsignedTx`'s inputs and broadcasts. Verifies every input's outpoint AND every output's
    /// amount/script against what was actually sent for signing before broadcasting anything — a
    /// compromised/malfunctioning device altering the destination or amount must fail loudly
    /// here, not get silently broadcast.
    func broadcastSigned(unsignedTx: UnsignedColdTx, decoded: KsptCodec.Decoded) async throws -> String {
        guard decoded.signed else { throw ColdSendError.notSigned }
        // Nothing this app builds binds a covenant: a reply that does is not what was signed for.
        guard !decoded.records.contains(where: {
            if case .covenant = $0 { return true }
            if case .coinCovenant = $0 { return true }
            return false
        }) else { throw ColdSendError.unexpectedCovenant }
        guard decoded.inputs.count == unsignedTx.transaction.inputs.count else { throw ColdSendError.inputCountMismatch }
        guard decoded.outputs.count == unsignedTx.transaction.outputs.count else { throw ColdSendError.outputCountMismatch }

        for (index, decodedOutput) in decoded.outputs.enumerated() {
            let original = unsignedTx.transaction.outputs[index]
            guard decodedOutput.valueSompi == original.value,
                  decodedOutput.spkScriptHex == original.scriptPublicKey.script.hexString else {
                throw ColdSendError.outputMismatch(index)
            }
        }

        var signedInputs: [KaspaRpcTransactionInput] = []
        for (index, input) in unsignedTx.transaction.inputs.enumerated() {
            let decodedInput = decoded.inputs[index]
            guard decodedInput.prevTxId == input.previousOutpoint.transactionId,
                  decodedInput.prevIndex == input.previousOutpoint.index else {
                throw ColdSendError.inputMismatch(index)
            }
            guard let sigHex = decodedInput.signatureHex, let sigBytes = Data(hexString: sigHex) else {
                throw ColdSendError.inputNotSigned(index)
            }
            guard sigBytes.count == 64 else { throw ColdSendError.badSignatureLength(sigBytes.count) }
            // Only SIGHASH_ALL: a NONE / ANYONECANPAY signature doesn't commit to the outputs, so
            // anyone seeing it in the mempool could redirect the funds (IOS-019).
            let sighashType = decodedInput.sighashType ?? 0x01
            guard sighashType == 0x01 else { throw ColdSendError.unsupportedSighash(index) }

            // Standard P2PK signature script: push-64 opcode + 64-byte Schnorr signature +
            // 1-byte sighash type.
            var sigScript = Data()
            sigScript.append(0x41)
            sigScript.append(sigBytes)
            sigScript.append(sighashType)

            // A quantum (KCC-3) input: then the redeem the unit supplied, `<P> OP_CHECKSIG`, pushed.
            // It must be exactly the script this input's address is the hash of - checked here,
            // since a wrong one would only fail at the node, and the codec doesn't hash.
            if unsignedTx.isQuantumSource {
                guard let redeemHex = decodedInput.redeemScriptHex,
                      let redeem = Data(hexString: redeemHex),
                      KsptCodec.isKcc3Redeem(redeem),
                      KachatNames.Codec.p2shScript(redeem) == unsignedTx.inputUtxos[index].scriptPublicKey else {
                    throw ColdSendError.quantumScriptMismatch(index)
                }
                sigScript.append(UInt8(redeem.count))
                sigScript.append(redeem)
            } else if decodedInput.redeemScriptHex != nil {
                // a plain single-key input never carries one
                throw ColdSendError.inputMismatch(index)
            }

            signedInputs.append(KaspaRpcTransactionInput(
                previousOutpoint: input.previousOutpoint,
                signatureScript: sigScript,
                sequence: input.sequence,
                sigOpCount: input.sigOpCount
            ))
        }

        let signedTx = KaspaRpcTransaction(
            version: unsignedTx.transaction.version,
            inputs: signedInputs,
            outputs: unsignedTx.transaction.outputs,
            lockTime: unsignedTx.transaction.lockTime,
            subnetworkId: unsignedTx.transaction.subnetworkId,
            gas: unsignedTx.transaction.gas,
            payload: unsignedTx.transaction.payload
        )

        // the account this send started on: the shield comes off there even if the person
        // switched accounts while the submit was out (audit 2026-12-01 L3)
        let owner = WalletManager.shared.currentWallet?.publicAddress
        let txId: String
        do {
            (txId, _) = try await NodePoolService.shared.submitTransaction(signedTx, allowOrphan: false, escalateOrphan: false,
                                                                          marksUnknownOutcome: unsignedTx.movesMoneyOut)
        } catch let unknown as SendOutcomeUnknownError {
            // It may have landed: its key may be on chain and its change on the fresh quantum
            // address, as the hot path treats an unknown outcome (audit 2026-12-10-2 L7).
            if unsignedTx.isQuantumSource {
                for address in unsignedTx.spentFromAddresses {
                    WalletManager.shared.markQuantumAddressSpent(address, owner: owner)
                }
                noteQuantumChangeSent(unsignedTx.changeAddress)
            }
            throw unknown
        }
        // A quantum address that sent out has its key on chain now: Not Quantum Protected at
        // once, not only when the REST history catches up (owner, 2026-11-30). Only a send
        // reveals it; receiving never does.
        if unsignedTx.isQuantumSource {
            for address in unsignedTx.spentFromAddresses {
                WalletManager.shared.markQuantumAddressSpent(address, owner: owner)
            }
        }
        return txId
    }
}
