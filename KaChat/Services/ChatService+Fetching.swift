import Foundation
import Combine
import UIKit
import UserNotifications
import CryptoKit

// MARK: - Handshake/message/payment fetching from APIs, processing

extension ChatService {
    func checkIndexerForHandshake(txId: String, myAddress: String) async -> HandshakeResponse? {
        guard apiClient.hasIndexer else { return nil }
        // Query recent incoming handshakes from the indexer
        // Use a 60-second lookback window to narrow the search
        let recentBlockTime = UInt64(max(0, Date().timeIntervalSince1970 * 1000 - 60_000))

        // Try up to 3 times with delays (indexer may need time to index the transaction)
        for attempt in 1...3 {
            do {
                let handshakes = try await apiClient.getHandshakesByReceiver(
                    address: myAddress, limit: 20, blockTime: recentBlockTime
                )
                if let match = handshakes.first(where: { $0.txId == txId }) {
                    return match
                }
            } catch {
                AppLog.log("[ChatService] Indexer handshake check attempt %d failed: %@", attempt, error.localizedDescription)
            }

            if attempt < 3 {
                try? await Task.sleep(nanoseconds: 2_000_000_000) // 2s between retries
            }
        }

        return nil
    }

    func fetchIncomingHandshakes(for address: String, blockTime: UInt64) async throws -> [HandshakeResponse] {
        let key = "in|\(address)|\(blockTime)|50"
        if let existing = handshakeFetchTasks[key] {
            AppLog.log("[ChatService] Handshake fetch in-flight, reusing task (%@)", String(address.suffix(10)))
            return try await existing.value
        }
        let task = Task { [apiClient] in
            try await apiClient.getHandshakesByReceiver(address: address, limit: 50, blockTime: blockTime)
        }
        handshakeFetchTasks[key] = task
        defer { handshakeFetchTasks[key] = nil }
        return try await task.value
    }

    func fetchOutgoingHandshakes(for address: String, blockTime: UInt64) async throws -> [HandshakeResponse] {
        let key = "out|\(address)|\(blockTime)|50"
        if let existing = handshakeFetchTasks[key] {
            AppLog.log("[ChatService] Handshake fetch in-flight, reusing task (%@)", String(address.suffix(10)))
            return try await existing.value
        }
        let task = Task { [apiClient] in
            try await apiClient.getHandshakesBySender(address: address, limit: 50, blockTime: blockTime)
        }
        handshakeFetchTasks[key] = task
        defer { handshakeFetchTasks[key] = nil }
        return try await task.value
    }

    func fetchIncomingPayments(for address: String, blockTime: UInt64) async throws -> [PaymentResponse] {
        let key = "in|\(address)|\(blockTime)"
        if let existing = paymentFetchTasks[key] {
            AppLog.log("[ChatService] Payment fetch in-flight, reusing task (%@)", String(address.suffix(10)))
            return try await existing.value
        }
        AppLog.log("[ChatService] === FETCH INCOMING PAYMENTS START === address=%@, blockTime=%llu", String(address.suffix(10)), blockTime)
        let task = Task { [self] in
            // Fetch from Kaspa API instead of indexer
            let result = try await fetchPaymentsFromKaspaAPI(for: address, blockTime: blockTime, incoming: true)
            AppLog.log("[ChatService] === FETCH INCOMING PAYMENTS DONE === count=%d", result.count)
            return result
        }
        paymentFetchTasks[key] = task
        defer { paymentFetchTasks[key] = nil }
        do {
            return try await task.value
        } catch {
            AppLog.log("[ChatService] === FETCH INCOMING PAYMENTS ERROR === %@", error.localizedDescription)
            throw error
        }
    }

    func fetchOutgoingPayments(for address: String, blockTime: UInt64) async throws -> [PaymentResponse] {
        let key = "out|\(address)|\(blockTime)"
        if let existing = paymentFetchTasks[key] {
            AppLog.log("[ChatService] Payment fetch in-flight, reusing task (%@)", String(address.suffix(10)))
            return try await existing.value
        }
        AppLog.log("[ChatService] === FETCH OUTGOING PAYMENTS START === address=%@, blockTime=%llu", String(address.suffix(10)), blockTime)
        let task = Task { [self] in
            // Fetch from Kaspa API instead of indexer
            let result = try await fetchPaymentsFromKaspaAPI(for: address, blockTime: blockTime, incoming: false)
            AppLog.log("[ChatService] === FETCH OUTGOING PAYMENTS DONE === count=%d", result.count)
            return result
        }
        paymentFetchTasks[key] = task
        defer { paymentFetchTasks[key] = nil }
        do {
            return try await task.value
        } catch {
            AppLog.log("[ChatService] === FETCH OUTGOING PAYMENTS ERROR === %@", error.localizedDescription)
            throw error
        }
    }

    func applyMessageRetention(to blockTime: UInt64) -> UInt64 {
        guard let cutoff = messageRetentionCutoffMs() else { return blockTime }
        return max(blockTime, cutoff)
    }

    func messageRetentionCutoffMs() -> UInt64? {
        let retention = SettingsViewModel.loadSettings().messageRetention
        guard let days = retention.days, days > 0 else { return nil }
        let seconds = Double(days) * 86_400.0
        let cutoff = Date().addingTimeInterval(-seconds).timeIntervalSince1970 * 1000
        return UInt64(max(0, cutoff))
    }

    /// Fetch payments directly from Kaspa REST API by scanning all transactions
    /// Payments are regular Kaspa transactions - payload is optional for encrypted message
    func fetchPaymentsFromKaspaAPI(for address: String, blockTime: UInt64, incoming: Bool) async throws -> [PaymentResponse] {
        let direction = incoming ? "INCOMING" : "OUTGOING"
        AppLog.log("[ChatService] fetchPaymentsFromKaspaAPI START - direction=%@, address=%@", direction, String(address.suffix(10)))

        // Fetch all transactions with pagination
        var transactions = await fetchFullTransactionsPaginated(for: address, stopAtBlockTime: blockTime)
        // Payments held because their signatures couldn't be checked yet are read again by id
        // (the page above may already be past them).
        // Every held txid is due, whether it is on this page or read by id - one still on the
        // first page used to be skipped as "older than the cursor" and never checked again
        // (IOS-091).
        var heldTxIds: Set<String> = []
        if incoming {
            let held = Set(heldPaymentTxIds(wallet: address))
            let present = Set(transactions.map { $0.transactionId.lowercased() })
            heldTxIds = held.intersection(present)
            for txId in held where !present.contains(txId) {
                if let heldTx = await fetchFullTransaction(txId: txId) {
                    transactions.append(heldTx)
                    heldTxIds.insert(txId)
                }
            }
        }
        AppLog.log("[ChatService] Fetched total %d transactions from Kaspa API", transactions.count)

        var knsHandledCount = 0
        for transaction in transactions where isKNSRevealTransaction(transaction) || isKachatContractTransaction(transaction) {
            if await handleKNSOperationTransactionIfNeeded(
                transaction,
                myAddress: address,
                source: "kns-kaspa-rest-\(incoming ? "incoming" : "outgoing")"
            ) {
                knsHandledCount += 1
            }
        }
        if knsHandledCount > 0 {
            AppLog.log("[ChatService] Processed %d KNS reveal tx(s) during %@ payment fetch", knsHandledCount, direction)
        }

        var payments: [PaymentResponse] = []
        var skippedOld = 0
        var skippedDirection = 0
        var skippedSuppressed = 0

        for tx in transactions {
            if isSuppressedPaymentTxId(tx.transactionId) {
                skippedSuppressed += 1
                continue
            }

            // Get block time directly from transaction
            let txBlockTime = tx.blockTime ?? 0

            // Skip transactions older than our filter time (a held payment is due regardless)
            if blockTime > 0 && txBlockTime > 0 && txBlockTime <= blockTime,
               !heldTxIds.contains(tx.transactionId.lowercased()) {
                skippedOld += 1
                continue
            }

            // A transaction with no inputs (a block reward) is never a chat payment, and nothing in
            // it can be signature-checked - a lying REST server could otherwise file a made-up
            // payment, memo included, "from" anyone (IOS-094). Rewards stay in the address
            // history and the balance; the reward bot's pings are messages of their own.
            if incoming, (tx.inputs ?? []).isEmpty {
                skippedDirection += 1
                continue
            }

            // Check if we are the sender by looking at inputs
            var weAreSender = false
            var senderAddress = ""
            if let inputs = tx.inputs {
                for input in inputs {
                    if let inputAddr = input.previousOutpointAddress, !inputAddr.isEmpty {
                        if inputAddr == address {
                            weAreSender = true
                        } else if senderAddress.isEmpty {
                            senderAddress = inputAddr
                        }
                    }
                }
            }

            // Analyze outputs. Whether an output pays us is read from its script - the signed
            // data the signature check rebuilds - not from the unsigned address label, which a
            // lying API could set to ours on someone else's payment (IOS-098).
            let ourScriptHex = KaspaAddress.scriptPublicKey(from: address)?.hexString.lowercased()
            func paysUs(_ output: KaspaFullTxOutput) -> Bool {
                if let script = output.scriptPublicKey?.lowercased(), !script.isEmpty, let ourScriptHex {
                    return script == ourScriptHex
                }
                return output.scriptPublicKeyAddress == address
            }
            var totalToUs: UInt64 = 0
            var totalToOthers: UInt64 = 0
            var recipientAddress = ""
            var recipientAmount: UInt64 = 0
            // The amounts are the REST API's (a user-set server): a sum past UInt64.max is a
            // made-up transaction, skipped, not a crash on every sync (audit 2026-11-27 R6).
            var amountsOverflow = false

            for output in tx.outputs {
                if paysUs(output) {
                    let (sum, overflow) = totalToUs.addingReportingOverflow(output.amount)
                    if overflow { amountsOverflow = true; break }
                    totalToUs = sum
                } else if let addr = output.scriptPublicKeyAddress, !addr.isEmpty {
                    if addr == address {
                        // labelled ours, but the script says otherwise: not ours, and not
                        // anyone's we can name either
                        continue
                    } else {
                        let (sum, overflow) = totalToOthers.addingReportingOverflow(output.amount)
                        if overflow { amountsOverflow = true; break }
                        totalToOthers = sum
                        // For outgoing: track recipient (non-change output)
                        // Usually the payment is smaller than change, but we want the non-sender address
                        if addr != senderAddress {
                            // This is likely the actual recipient, not change back to sender
                            if recipientAddress.isEmpty || output.amount < recipientAmount {
                                // Prefer smaller amounts as actual payments (larger is usually change)
                                recipientAddress = addr
                                recipientAmount = output.amount
                            }
                        } else if recipientAddress.isEmpty {
                            // Fallback: use sender's change address if no other recipient
                            recipientAddress = addr
                            recipientAmount = output.amount
                        }
                    }
                }
            }

            if amountsOverflow {
                skippedDirection += 1
                continue
            }

            // Determine transaction direction based on inputs
            // Incoming: we receive funds AND we are NOT the sender
            // Outgoing: we are the sender AND there are outputs to others
            let isIncomingTx = totalToUs > 0 && !weAreSender
            let isOutgoingTx = weAreSender && totalToOthers > 0

            // Filter based on requested direction
            if incoming && !isIncomingTx {
                skippedDirection += 1
                continue
            }
            if !incoming && !isOutgoingTx {
                skippedDirection += 1
                continue
            }

            var sender = ""
            var receiver = ""
            var amount: UInt64 = 0

            if isIncomingTx && incoming {
                // We received payment - amount is what was sent to us
                receiver = address
                amount = totalToUs
                sender = senderAddress.isEmpty ? "pending_resolution" : senderAddress

                // Skip self-stash transactions (sender == receiver) - these are handled as contextual messages
                if sender == address {
                    AppLog.log("[ChatService] Skipping self-stash payment %@ - handled as contextual message",
                          String(tx.transactionId.prefix(12)))
                    continue
                }
            } else if isOutgoingTx && !incoming {
                // We sent payment - use pre-computed recipient from output analysis above
                sender = address
                if !recipientAddress.isEmpty {
                    receiver = recipientAddress
                    amount = recipientAmount
                } else {
                    // Fallback: find any output that's NOT our change
                    for output in tx.outputs {
                        if let addr = output.scriptPublicKeyAddress, !addr.isEmpty, addr != address {
                            receiver = addr
                            amount = output.amount
                            break
                        }
                    }
                }
            }

            // Skip if we couldn't determine the other party
            if receiver.isEmpty {
                continue
            }

            // Get optional payload (may contain encrypted message)
            let messagePayload = tx.payload
            if let payload = messagePayload, !payload.isEmpty {
                let isContextual = isContextualPayload(payload)
                let isSelfStash = isSelfStashPayload(payload)
                if isContextual || isSelfStash {
                    AppLog.log("[ChatService] Skipping non-payment tx %@ (isContextual: %d, isSelfStash: %d, payload prefix: %@)",
                          String(tx.transactionId.prefix(12)),
                          isContextual ? 1 : 0,
                          isSelfStash ? 1 : 0,
                          String(payload.prefix(44)))
                    continue
                }
            }

            // Verify Schnorr signatures on incoming payments from REST API (v0 and v1). An input
            // the API didn't resolve is looked up through its previous transaction; a payment
            // that still can't be checked is held and checked again on later syncs, never
            // dropped for good or shown unverified.
            var confirmedByNodeOnly = false
            if incoming {
                let verdict = await verifyIncomingPaymentSignatures(tx, myAddress: address)
                // valid but no verified input names a sender: the REST label is all there is, so
                // it goes the unknown way (node + indexer), never filed under the label (IOS-094)
                let check: KasiaTransactionBuilder.SignatureCheck =
                    verdict.check == .valid && verdict.sender == nil ? .unknown : verdict.check
                switch check {
                case .valid:
                    releaseHeldPayment(tx.transactionId, wallet: address)
                    // the sender from the very inputs whose signatures were just checked - never
                    // from a second, unchecked read (IOS-094)
                    if let proven = verdict.sender { sender = proven }
                case .invalid:
                    releaseHeldPayment(tx.transactionId, wallet: address)
                    AppLog.log("[ChatService] WARNING: Skipping payment %@ - Schnorr signature verification FAILED",
                          String(tx.transactionId.prefix(16)))
                    continue
                case .unknown:
                    // The REST answer can't settle it (a field the signature covers is missing).
                    // Our node can prove the coins: a coin from this txid paying this address
                    // the amount means the payment is real (XP-033). It can't prove WHO paid, so
                    // the sender must come from a second source the REST server doesn't speak
                    // for - the KaChat indexer, which reads it from its own node (owner's call
                    // for IOS-096). Until both agree the payment stays held.
                    let restSender = sender == "pending_resolution" ? nil : sender
                    if await nodeConfirmsIncomingPayment(txId: tx.transactionId, address: address, amount: totalToUs),
                       let indexed = await indexerSender(txId: tx.transactionId, receiver: address, blockTime: txBlockTime),
                       restSender == nil || restSender?.lowercased() == indexed {
                        releaseHeldPayment(tx.transactionId, wallet: address)
                        confirmedByNodeOnly = true
                        Self.nodeOnlyConfirmedTxIds.insert(tx.transactionId.lowercased())
                        sender = restSender ?? indexed
                        AppLog.log("[ChatService] Payment %@ confirmed by the node, sender by the indexer",
                              String(tx.transactionId.prefix(16)))
                    } else {
                        holdPayment(tx.transactionId, wallet: address)
                        AppLog.log("[ChatService] Payment %@ held - its signatures can't be checked yet",
                              String(tx.transactionId.prefix(16)))
                        continue
                    }
                }
            }

            let payment = PaymentResponse(
                txId: tx.transactionId,
                sender: sender,
                receiver: receiver,
                amount: amount,
                message: nil,
                blockTime: txBlockTime,
                acceptingBlock: tx.acceptingBlockHash,
                acceptingDaaScore: tx.acceptingBlockBlueScore,
                // confirmed by the node only: the amount is proven, a memo from the REST answer
                // is not (the payload is part of what could not be checked)
                messagePayload: confirmedByNodeOnly ? nil : messagePayload
            )

            payments.append(payment)
            let dirStr = incoming ? "IN" : "OUT"
            AppLog.log("[ChatService] Found payment [%@]: %@... amount=%llu sompi", dirStr, String(tx.transactionId.prefix(16)), amount)
        }

        let dirStr = incoming ? "incoming" : "outgoing"
        AppLog.log(
            "[ChatService] fetchPaymentsFromKaspaAPI DONE - found %d %@ payments (skipped: %d old, %d wrong direction, %d suppressed)",
            payments.count,
            dirStr,
            skippedOld,
            skippedDirection,
            skippedSuppressed
        )
        return payments
    }

    /// Fetch full transactions with automatic pagination
    /// - Parameters:
    ///   - address: Kaspa address to fetch transactions for
    ///   - stopAtBlockTime: Stop fetching when we find transactions older than this (0 = fetch all)
    ///   - pageSize: Number of transactions per page (default: 50)
    ///   - maxTransactions: Maximum total transactions to fetch (default: 10000)
    /// - Returns: Array of all fetched transactions
    /// Whether a history fetch actually finished, alongside what it got.
    ///
    /// `complete == false` means a page failed after its retries - the list is a partial answer,
    /// not the address's real history. Callers that render a list need this: without it a
    /// rate-limited or timed-out request is indistinguishable from an address with no
    /// transactions, and "No transactions yet." is a confident lie about someone's money.
    struct HistoryFetchResult {
        let transactions: [KaspaFullTransactionResponse]
        let complete: Bool
        /// It stopped at `maxTransactions`, so older ones may exist: "nothing older" can't be read from it (Desktop's
        /// audit 2026-12-07 M13: a busy address read as a new account).
        var hitCap = false
    }

    /// Retry the SAME page on a growing pause before giving up on it. api.kaspa.org is a shared
    /// public endpoint that rate-limits, and a single 429 used to end the whole fetch.
    private static let historyPageRetryDelaysSeconds: [Double] = [0, 0.6, 2, 5]

    // MARK: - Received-payment signature check (REST path)

    /// Checks a received transaction's signatures (versions 0 and 1). Inputs the REST API left
    /// unresolved get their spent output's address and amount from the previous transaction.
    func verifyIncomingPaymentSignatures(_ tx: KaspaFullTransactionResponse, myAddress: String)
        async -> (check: KasiaTransactionBuilder.SignatureCheck, sender: String?) {
        let details = await incomingSignatureDetails(tx, myAddress: myAddress, resolveMissingInputs: true)
        return (details.check, details.sender)
    }

    /// `verifyIncomingPaymentSignatures`, plus every verified input's address that isn't this account's
    /// (lowercased; empty unless `.valid`). `resolveMissingInputs: false` reads no previous transaction:
    /// an input the REST API left unresolved leaves the answer unknown.
    struct IncomingSignatureDetails {
        let check: KasiaTransactionBuilder.SignatureCheck
        let sender: String?
        let verifiedOthers: Set<String>

        static let unknown = IncomingSignatureDetails(check: .unknown, sender: nil, verifiedOthers: [])
    }

    func incomingSignatureDetails(_ tx: KaspaFullTransactionResponse, myAddress: String, resolveMissingInputs: Bool)
        async -> IncomingSignatureDetails {
        guard var verificationInputs = Self.restVerificationInputs(of: tx) else { return .unknown }
        if resolveMissingInputs {
            for (position, input) in verificationInputs.enumerated()
            where input.previousOutpointAddress == nil || input.previousOutpointAmount == nil {
                let idx = input.previousOutpointIndex
                guard let previous = await fetchFullTransaction(txId: input.previousOutpointHash, resolvePrevious: false),
                      let spent = previous.outputs.first(where: { $0.index.flatMap { UInt32(exactly: $0) } == idx })
                        ?? (Int(idx) < previous.outputs.count ? previous.outputs[Int(idx)] : nil) else { continue }
                verificationInputs[position] = KasiaTransactionBuilder.VerificationInput(
                    previousOutpointHash: input.previousOutpointHash,
                    previousOutpointIndex: idx,
                    signatureScript: input.signatureScript,
                    previousOutpointAddress: input.previousOutpointAddress ?? spent.scriptPublicKeyAddress,
                    previousOutpointAmount: input.previousOutpointAmount ?? spent.amount,
                    sequence: input.sequence,
                    sigOpCount: input.sigOpCount
                )
            }
        }
        return Self.signatureDetails(tx, inputs: verificationInputs, myAddress: myAddress)
    }

    /// `incomingSignatureDetails` with no previous transaction read: pure, so it runs off the main
    /// actor (the background sender check, audit 2026-12-10-7 review).
    nonisolated static func restSignatureDetails(_ tx: KaspaFullTransactionResponse, myAddress: String)
        -> IncomingSignatureDetails {
        guard let inputs = restVerificationInputs(of: tx) else { return .unknown }
        return signatureDetails(tx, inputs: inputs, myAddress: myAddress)
    }

    /// Every input as the REST API described it; nil when an outpoint is missing (the outpoint itself
    /// is part of every input's signature hash).
    nonisolated static func restVerificationInputs(of tx: KaspaFullTransactionResponse)
        -> [KasiaTransactionBuilder.VerificationInput]? {
        guard let inputs = tx.inputs, !inputs.isEmpty else { return nil }
        var verificationInputs: [KasiaTransactionBuilder.VerificationInput] = []
        for input in inputs {
            guard let hash = input.previousOutpointHash,
                  let idxStr = input.previousOutpointIndex,
                  let idx = UInt32(idxStr) else { return nil }
            verificationInputs.append(KasiaTransactionBuilder.VerificationInput(
                previousOutpointHash: hash,
                previousOutpointIndex: idx,
                signatureScript: input.signatureScript ?? "",
                previousOutpointAddress: input.previousOutpointAddress,
                previousOutpointAmount: input.previousOutpointAmount,
                sequence: input.sequence?.value ?? 0,
                sigOpCount: input.sigOpCount?.value ?? 1
            ))
        }
        return verificationInputs
    }

    /// The signature check itself, over inputs already resolved as far as they'll go. Pure.
    nonisolated static func signatureDetails(
        _ tx: KaspaFullTransactionResponse,
        inputs verificationInputs: [KasiaTransactionBuilder.VerificationInput],
        myAddress: String
    ) -> IncomingSignatureDetails {
        guard !verificationInputs.isEmpty else { return .unknown }
        let verificationOutputs = tx.outputs.map { output in
            KasiaTransactionBuilder.VerificationOutput(
                amount: output.amount,
                scriptPublicKey: output.scriptPublicKey ?? "",
                covenantAuthorizingInput: output.covenantAuthorizingInput,
                covenantId: output.covenantId
            )
        }
        var verifiedInputs: [Int] = []
        let check = KasiaTransactionBuilder.verifyTransactionSignatures(
            claimedTxId: tx.transactionId,
            inputs: verificationInputs,
            outputs: verificationOutputs,
            version: tx.version ?? 0,
            lockTime: tx.lockTime?.value ?? 0,
            subnetworkId: CryptoUtils.hexToData(tx.subnetworkId ?? "") ?? Data(repeating: 0, count: 20),
            gas: tx.gas?.value ?? 0,
            payload: CryptoUtils.hexToData(tx.payload ?? "") ?? Data(),
            onVerifiedInput: { verifiedInputs.append($0) }
        )
        // The proven sender is the first input that isn't ours AMONG THOSE WHOSE SIGNATURE
        // VERIFIED - never just the first input: ECDSA and covenant-shaped inputs are skipped
        // unchecked, and a forger could list one first and sign a second input of their own
        // (IOS-094, owner's choice for the run-18 reopen). No verified non-mine input, no sender.
        let me = myAddress.lowercased()
        let sender = check == .valid
            ? verifiedInputs.lazy
                .compactMap { verificationInputs[$0].previousOutpointAddress }
                .first { $0.lowercased() != me }
            : nil
        let verifiedOthers: Set<String> = check == .valid
            ? Set(verifiedInputs.compactMap { verificationInputs[$0].previousOutpointAddress?.lowercased() }
                .filter { $0 != me })
            : []
        return IncomingSignatureDetails(check: check, sender: sender, verifiedOthers: verifiedOthers)
    }

    /// Received payments filed on a node confirmation (no signature checked): such a payment may
    /// never replace an existing message (IOS-096). In memory - a relaunch re-derives it.
    static var nodeOnlyConfirmedTxIds = Set<String>()

    /// The sender the KaChat indexer recorded for `txId` paid to `receiver`, lowercased - read
    /// by the indexer from its own node, so it is a source the REST server can't speak for.
    /// nil when the indexer has no such row (it indexes payments that carry a KaChat payload)
    /// or names no sender. Second source for a node-confirmed payment (IOS-096).
    func indexerSender(txId: String, receiver: String, blockTime: UInt64) async -> String? {
        // its rows are read forward from block_time: start a little before the payment
        let from = blockTime > 600_000 ? blockTime - 600_000 : 0
        // Indexer only: the ordinary read falls back to the REST server during an outage, and this
        // check exists to be a second source to it. An outage leaves the payment held.
        guard let rows = try? await apiClient.getPaymentsFromIndexerOnly(address: receiver, limit: 50, blockTime: from),
              let row = rows.first(where: { $0.txId.lowercased() == txId.lowercased() }) else { return nil }
        let sender = row.sender.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return sender.isEmpty ? nil : sender
    }

    /// Whether our node lists coins created by `txId` that pay `address` exactly `amount` (the
    /// payment's outputs to us, still unspent). The node is a second source the REST API can't
    /// speak for - so nodes only: with every node down, getUtxosByAddresses would otherwise fall
    /// back to that same REST API, and a lying REST server would confirm its own payment. No
    /// node answer holds the payment; a coin already spent can't be seen this way either.
    func nodeConfirmsIncomingPayment(txId: String, address: String, amount: UInt64) async -> Bool {
        guard amount > 0,
              let utxos = try? await NodePoolService.shared.getUtxosByAddresses([address], allowRestFallback: false) else { return false }
        let paid = utxos
            .filter { $0.outpoint.transactionId.lowercased() == txId.lowercased() }
            .reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        return paid == amount
    }

    /// Whether a quantum-safe (KIP-22) address has ever SPENT - the one event that puts its key
    /// on chain (receiving reveals nothing). true is marked locally and permanent; false means
    /// no spend in its history; nil when the history can't be read right now. Quantum addresses
    /// are young, so one page covers them.
    func quantumAddressSpentState(_ address: String) async -> Bool? {
        if WalletManager.shared.isQuantumAddressSpentLocally(address) { return true }
        // A "not spent" answer is reused for 10 minutes: Cold Storage asks on every reload, the
        // balances-only one after each coin movement too (K Desktop's review, 2026-11-30). K's own
        // spends are marked at broadcast and checked above, so only a spend made elsewhere waits.
        let cacheKey = address.lowercased()
        if let checked = Self.quantumNotSpentCheckedAt[cacheKey], Date().timeIntervalSince(checked) < 600 {
            return false
        }
        // the account whose address this is; the pages below can span an account switch
        let owner = WalletManager.shared.currentWallet?.publicAddress
        // The whole history, a page at a time: a spend buried under later activity still
        // revealed the key (IOS-105). A found spend is marked for good, so the walk runs once per
        // address; a page that can't be read leaves the answer unknown, never "not spent".
        let lowered = address.lowercased()
        let pageSize = 200
        var offset = 0
        while offset < 50 * pageSize {
            guard let url = kaspaRestURL(
                path: "/addresses/\(address)/full-transactions",
                queryItems: [
                    URLQueryItem(name: "limit", value: "\(pageSize)"),
                    URLQueryItem(name: "offset", value: "\(offset)"),
                    URLQueryItem(name: "resolve_previous_outpoints", value: "light")
                ]
            ), let (data, response) = try? await URLSession.shared.data(for: Self.timedRequest(url)),
               let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let transactions = try? await Self.decodeOffMain([KaspaFullTransactionResponse].self, from: data) else {
                return nil
            }
            let spent = transactions.contains { tx in
                (tx.inputs ?? []).contains { $0.previousOutpointAddress?.lowercased() == lowered }
            }
            if spent {
                WalletManager.shared.markQuantumAddressSpent(address, owner: owner)
                return true
            }
            if transactions.count < pageSize {
                Self.quantumNotSpentCheckedAt[cacheKey] = Date()
                return false
            }
            offset += pageSize
        }
        // deeper than the walk goes: say so rather than claim the key is hidden
        return nil
    }

    /// When each quantum address last read as not spent (`quantumAddressSpentState`), this run.
    private static var quantumNotSpentCheckedAt: [String: Date] = [:]

    /// One transaction from the Kaspa REST API by id; nil when it can't be read.
    func fetchFullTransaction(txId: String, resolvePrevious: Bool = true) async -> KaspaFullTransactionResponse? {
        let query = resolvePrevious ? [URLQueryItem(name: "resolve_previous_outpoints", value: "light")] : []
        guard let url = kaspaRestURL(path: "/transactions/\(txId)", queryItems: query),
              let (data, response) = try? await URLSession.shared.data(for: Self.timedRequest(url)),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
        return try? JSONDecoder().decode(KaspaFullTransactionResponse.self, from: data)
    }

    // Received payments whose signatures couldn't be checked yet, per wallet: re-read and checked
    // on every payment sync for up to 7 days, then given up (logged). `txid -> first held (ms)`.
    private static let heldPaymentMaxAgeMs: UInt64 = 7 * 86_400_000

    private func heldPaymentsKey(wallet: String) -> String { "kachat_held_payments_\(wallet.lowercased())" }

    private func heldPayments(wallet: String) -> [String: UInt64] {
        (UserDefaults.standard.dictionary(forKey: heldPaymentsKey(wallet: wallet)) as? [String: UInt64]) ?? [:]
    }

    func heldPaymentTxIds(wallet: String) -> [String] {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        var held = heldPayments(wallet: wallet)
        let expired = held.filter { now > $0.value + Self.heldPaymentMaxAgeMs }.map(\.key)
        if !expired.isEmpty {
            for txId in expired {
                held[txId] = nil
                AppLog.log("[ChatService] Gave up on held payment %@ - signatures still uncheckable after 7 days",
                           String(txId.prefix(16)))
            }
            UserDefaults.standard.set(held, forKey: heldPaymentsKey(wallet: wallet))
        }
        return Array(held.keys.sorted().prefix(25))
    }

    func holdPayment(_ txId: String, wallet: String) {
        var held = heldPayments(wallet: wallet)
        guard held[txId.lowercased()] == nil else { return }
        held[txId.lowercased()] = UInt64(Date().timeIntervalSince1970 * 1000)
        UserDefaults.standard.set(held, forKey: heldPaymentsKey(wallet: wallet))
    }

    func releaseHeldPayment(_ txId: String, wallet: String) {
        var held = heldPayments(wallet: wallet)
        guard held.removeValue(forKey: txId.lowercased()) != nil else { return }
        UserDefaults.standard.set(held, forKey: heldPaymentsKey(wallet: wallet))
    }

    /// Delete Account: the wallet's held payments and saved-handshake scan marks.
    func removeFetchingData(forWallet wallet: String) {
        UserDefaults.standard.removeObject(forKey: heldPaymentsKey(wallet: wallet))
        UserDefaults.standard.removeObject(forKey: Self.selfStashHighWaterKeyPrefix + wallet)
        UserDefaults.standard.removeObject(forKey: Self.selfStashFullScanKeyPrefix + wallet)
        // the sender checks still owed, the first version's forged marks and the sixth pass's old hints
        // key (audit 2026-12-10-7 review)
        UnverifiedSenders.shared.removeAll(account: wallet)
    }

    func fetchFullTransactionsPaginated(
        for address: String,
        stopAtBlockTime: UInt64 = 0,
        pageSize: Int = 50,
        maxTransactions: Int = 10000
    ) async -> [KaspaFullTransactionResponse] {
        await fetchFullTransactionsResult(
            for: address,
            stopAtBlockTime: stopAtBlockTime,
            pageSize: pageSize,
            maxTransactions: maxTransactions
        ).transactions
    }

    func fetchFullTransactionsResult(
        for address: String,
        stopAtBlockTime: UInt64 = 0,
        pageSize: Int = 50,
        maxTransactions: Int = 10000
    ) async -> HistoryFetchResult {
        var allTransactions: [KaspaFullTransactionResponse] = []
        var offset = 0
        var pageCount = 0

        while allTransactions.count < maxTransactions {
            guard let url = kaspaRestURL(
                path: "/addresses/\(address)/full-transactions",
                queryItems: [
                    URLQueryItem(name: "limit", value: "\(pageSize)"),
                    URLQueryItem(name: "offset", value: "\(offset)"),
                    URLQueryItem(name: "resolve_previous_outpoints", value: "light")
                ]
            ) else {
                AppLog.log("[ChatService] Invalid URL for fetching transactions")
                break
            }

            if pageCount == 0 {
                // the path names the address being read: only its host, and the address's end
                AppLog.log("[ChatService] Kaspa API request to %@ (…%@)", url.host ?? "", String(url.path.suffix(8)))
            }

            // This page, retried on a backoff. Nil means every attempt failed, which is a
            // genuinely incomplete fetch rather than the end of the list.
            var pageTransactions: [KaspaFullTransactionResponse]?
            for (attempt, delay) in Self.historyPageRetryDelaysSeconds.enumerated() {
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                if Task.isCancelled { return HistoryFetchResult(transactions: allTransactions, complete: false) }
                // The first try on the shared connection, 10 s idle; a retry on a connection of its
                // own, 20 s. A pooled HTTP/2 connection that died quietly (the phone slept, the
                // network changed) held every try until its timeout, so history spun for over a
                // minute and only a force close brought it back (owner, 2026-11-30).
                let session = attempt == 0 ? URLSession.shared : URLSession(configuration: .ephemeral)
                defer { if attempt > 0 { session.finishTasksAndInvalidate() } }
                let pageRequest = Self.timedRequest(url, timeout: attempt == 0 ? 10 : 20)
                do {
                    let (data, response) = try await session.data(for: pageRequest)
                    guard let httpResponse = response as? HTTPURLResponse else { continue }
                    guard (200...299).contains(httpResponse.statusCode) else {
                        // 4xx other than 429 will not improve by asking again.
                        let worthRetrying = httpResponse.statusCode == 429 || httpResponse.statusCode >= 500
                        AppLog.log("[ChatService] History page %d: HTTP %d%@",
                                   pageCount, httpResponse.statusCode, worthRetrying ? " (retrying)" : "")
                        if !worthRetrying { break }
                        continue
                    }
                    // Up to 200 full transactions per page - decoded off the main actor.
                    pageTransactions = try await Self.decodeOffMain([KaspaFullTransactionResponse].self, from: data)
                    break
                } catch {
                    AppLog.log("[ChatService] History page %d attempt %d failed: %@",
                               pageCount, attempt + 1, error.localizedDescription)
                }
            }

            guard let transactions = pageTransactions else {
                // Out of retries. Hand back what we have, marked incomplete, so the caller can
                // say so rather than presenting a short list as the whole story.
                return HistoryFetchResult(transactions: allTransactions, complete: false)
            }

            if transactions.isEmpty {
                break
            }

            allTransactions.append(contentsOf: transactions)

            // Check if we've reached transactions older than our stop time
            if stopAtBlockTime > 0 {
                // Find the oldest transaction in this batch
                let oldestBlockTime = transactions.compactMap { $0.blockTime }.min() ?? 0
                if oldestBlockTime > 0 && oldestBlockTime <= stopAtBlockTime {
                    AppLog.log("[ChatService] Pagination: reached transactions older than stopAtBlockTime, stopping")
                    break
                }
            }

            // If we got fewer than pageSize, we've reached the end
            if transactions.count < pageSize {
                break
            }

            // Continue to next page
            offset += pageSize
            pageCount += 1

            if pageCount > 0 {
                AppLog.log("[ChatService] Pagination: fetched page %d, total transactions: %d, offset: %d",
                      pageCount + 1, allTransactions.count, offset)
            }

        }

        let hitCap = allTransactions.count >= maxTransactions
        if hitCap {
            AppLog.log("[ChatService] Pagination: reached max transactions limit (%d)", maxTransactions)
        }

        return HistoryFetchResult(transactions: allTransactions, complete: true, hitCap: hitCap)
    }

    func processHandshakes(_ handshakes: [HandshakeResponse], isOutgoing: Bool, myAddress: String, privateKey: Data?) async {
        for handshake in handshakes {
            // Stop if the user switched/imported a different wallet mid-loop - the remaining
            // handshakes belong to `myAddress`, not the now-active wallet. See isActiveWallet.
            guard isActiveWallet(myAddress) else { return }
            let resolvedSender = await resolveSenderAddress(
                sender: handshake.sender,
                txId: handshake.txId,
                receiver: handshake.receiver
            )
            let contactAddress = isOutgoing ? handshake.receiver : (resolvedSender ?? handshake.sender)
            if contactAddress.isEmpty {
                AppLog.log("%@", "[ChatService] Skipping handshake \(handshake.txId) - missing sender")
                continue
            }
            // A deleted contact's address is tombstoned - a re-serve of their OLD history must
            // not silently recreate the conversation. A handshake they sent AFTER the deletion
            // is a new request, though, and dropping those meant deleting a chat quietly made
            // you unreachable to that person forever. See `isDeletedAsOf(_:blockTime:)`.
            if !isOutgoing, contactsManager.isDeletedAsOf(contactAddress, txId: handshake.txId, blockTime: handshake.blockTime.map(Int64.init)) {
                continue
            }
            // Past the gate on a post-deletion handshake: the other side has re-initiated and we
            // are accepting it, so drop the tombstone outright. Leaving it would let the
            // handshake through and then keep dropping every message that followed - a chat that
            // exists but never receives anything.
            if !isOutgoing, contactsManager.isAddressDeleted(contactAddress) {
                AppLog.log("%@", "[ChatService] New handshake from a deleted contact - reopening \(contactAddress.suffix(10))")
                contactsManager.clearDeletionTombstone(contactAddress)
            }

            // A rejected (blocked) address stays blocked: a handshake from them is ignored, not
            // a way back in. Only the user writing to them lifts it (`acceptChat`).
            if !isOutgoing, isChatBlocked(contactAddress) {
                continue
            }
            if !isOutgoing {
                clearDeclined(contactAddress)
            }

            // Auto-add contact if not exists
            let existingContact = contactsManager.getContact(byAddress: contactAddress)
            _ = contactsManager.getOrCreateContact(address: contactAddress)
            if existingContact == nil {
                AppLog.log("%@", "[ChatService] Discovered NEW contact from handshake: \(contactAddress.suffix(10))")
            }

            // Try to decrypt handshake payload to extract alias
            var content = "[Handshake]"
            var extractedAlias: String?
            var extractedConversationId: String?

            if let privKey = privateKey, !isOutgoing {
                // For incoming handshakes, decrypt to get sender's alias (runs on background thread)
                if let decrypted = await decryptHandshakePayload(handshake.messagePayload, privateKey: privKey) {
                    // A handshake sent back in answer to ours is an ACCEPTANCE, and saying
                    // "Request to communicate" for it told the person who started the exchange
                    // that the other side was asking THEM - the exact opposite of what happened,
                    // and no sign anywhere that the handshake had completed.
                    content = decrypted.isResponse == true
                        ? "[Request accepted]"
                        : "[Request to communicate]"
                    extractedAlias = decrypted.alias  // may be nil for deterministic handshakes
                    extractedConversationId = decrypted.conversationId
                    if let alias = decrypted.alias {
                        AppLog.log("%@", "[ChatService] Extracted alias \(alias.prefix(6))… from handshake by …\(contactAddress.suffix(8))")
                    } else {
                        AppLog.log("%@", "[ChatService] Received alias-less (deterministic) handshake from …\(contactAddress.suffix(8))")
                    }
                }
            } else {
                // For outgoing handshakes, we know our own alias
                content = decodeMessagePayload(handshake.messagePayload) ?? "[Handshake sent]"
            }

            // The resolve/decrypt awaits above may have spanned a wallet switch; re-check before
            // mutating shared alias/conversation state for this handshake.
            guard isActiveWallet(myAddress) else { return }

            // Store the alias for this contact
            if let alias = extractedAlias {
                addConversationAlias(alias, for: contactAddress, blockTime: handshake.blockTime)
            } else if !isOutgoing {
                // Alias-less handshake = peer uses deterministic aliases.
                //
                // There is no random alias to register for this contact, so for a BRAND-NEW
                // stranger the optional-chained assignment below was a silent no-op:
                // `routingStates[contactAddress]` doesn't exist yet, and an incoming handshake
                // by itself never created one. That left the contact outside the
                // `routingStates ∪ conversationAliases` address set that `fetchContextualMessages`
                // sweeps (see its `allContactAddresses`), and outside
                // `fetchContextualMessagesFromContact`'s `incomingAliases` guard - so every
                // message they sent us before we accepted was never even QUERIED.
                //
                // Nothing has to be waited for: a deterministic alias derives from our own seed
                // plus their address (DeterministicAlias.deriveMyAlias/deriveTheirAlias), so the
                // routing state can be created the moment their handshake lands. Their messages
                // are then fetched and stored like any other; ChatDetailView still hides them
                // behind `awaitingMyAcceptance` until we accept.
                ensureRoutingState(for: contactAddress, privateKey: privateKey)
                routingStates[contactAddress]?.peerSupportsDeterministic = true
            }
            if let convId = extractedConversationId {
                conversationIds[contactAddress] = convId
            }

            // If a payment message with this txId already exists, remove it first
            // (handles UTXO notification initially classifying a handshake as payment)
            if let existingMsg = await findLocalMessage(txId: handshake.txId), existingMsg.messageType == .payment {
                AppLog.log("[ChatService] Replacing misclassified payment with handshake for tx %@", String(handshake.txId.prefix(12)))
                removeMessage(txId: handshake.txId)
            }

            let message = ChatMessage(
                txId: handshake.txId,
                senderAddress: resolvedSender ?? handshake.sender,
                receiverAddress: handshake.receiver,
                content: content,
                timestamp: Date(timeIntervalSince1970: TimeInterval((handshake.blockTime ?? 0) / 1000)),
                blockTime: handshake.blockTime ?? 0,
                acceptingBlock: handshake.acceptingBlock,
                isOutgoing: isOutgoing,
                messageType: .handshake
            )

            addMessageToConversation(message, contactAddress: contactAddress)

            // Update last poll time
            if let blockTime = handshake.blockTime, blockTime > lastPollTime {
                updateLastPollTime(blockTime)
            }
        }
    }

    /// Reclassify payment messages that should be handshakes.
    /// After self-stash recovery, we know which contacts have handshakes via ourAliases/conversationAliases.
    /// If a conversation has alias data but no handshake message, the earliest payment MAY be the
    /// handshake (a UTXO notification can classify a handshake tx as a payment) - but only the
    /// chain can say so. This used to rewrite that payment on the guess alone, which turned real
    /// payments into "[Handshake sent]" in any chat that simply had no handshake bubble (e.g. one
    /// opened without a handshake). Now the candidate's payload is read from the Kaspa REST API
    /// and it is reclassified only when it really is a handshake; a failed lookup changes nothing.
    /// Outgoing payments an earlier version rewrote that way are put back.
    func reclassifyMisidentifiedHandshakes() async {
        var reclassified = 0

        for (contactAddress, aliases) in ourAliases where !aliases.isEmpty {
            guard let conv = conversations.first(where: { $0.contact.address == contactAddress }) else { continue }

            // Check if outgoing handshake message exists
            let hasOutgoingHandshake = conv.messages.contains { $0.messageType == .handshake && $0.isOutgoing }
            if !hasOutgoingHandshake {
                // The earliest outgoing on-chain payment is the candidate.
                if let earliestPayment = conv.messages
                    .filter({ $0.messageType == .payment && $0.isOutgoing && $0.deliveryStatus == .sent })
                    .min(by: { $0.blockTime < $1.blockTime }),
                   await onChainPayloadKind(txId: earliestPayment.txId) == .handshake {
                    AppLog.log("[ChatService] Reclassifying outgoing payment %@ as handshake for %@",
                          String(earliestPayment.txId.prefix(12)), String(contactAddress.suffix(10)))
                    replaceMessageType(txId: earliestPayment.txId, contactAddress: contactAddress, newType: .handshake, newContent: "[Handshake sent]")
                    reclassified += 1
                }
            }
        }

        for contactAddress in conversationAliases.keys {
            guard let conv = conversations.first(where: { $0.contact.address == contactAddress }) else { continue }

            // Check if incoming handshake message exists
            let hasIncomingHandshake = conv.messages.contains { $0.messageType == .handshake && !$0.isOutgoing }
            if !hasIncomingHandshake {
                if let earliestPayment = conv.messages
                    .filter({ $0.messageType == .payment && !$0.isOutgoing })
                    .min(by: { $0.blockTime < $1.blockTime }),
                   await onChainPayloadKind(txId: earliestPayment.txId) == .handshake {
                    let content = "[Request to communicate]"
                    AppLog.log("[ChatService] Reclassifying incoming payment %@ as handshake for %@",
                          String(earliestPayment.txId.prefix(12)), String(contactAddress.suffix(10)))
                    replaceMessageType(txId: earliestPayment.txId, contactAddress: contactAddress, newType: .handshake, newContent: content)
                    reclassified += 1
                }
            }
        }

        await restorePaymentsMisreadAsHandshakes()

        if reclassified > 0 {
            AppLog.log("[ChatService] Reclassified %d payment(s) as handshake(s)", reclassified)
        }

        // Ensure aliases are set for contacts with completed handshake exchange.
        // With deterministic aliases, we can derive the correct alias from the private key.
        // Falls back to random alias only if no private key is available.
        for conversation in conversations {
            let addr = conversation.contact.address
            let hasOutgoing = conversation.messages.contains { $0.messageType == .handshake && $0.isOutgoing }
            let hasIncoming = conversation.messages.contains { $0.messageType == .handshake && !$0.isOutgoing }
            let hasRouting = routingStates[addr] != nil
            if hasOutgoing && hasIncoming && !hasRouting && (ourAliases[addr]?.isEmpty ?? true) {
                let fallbackAlias = generateAlias()
                addOurAlias(fallbackAlias, for: addr, blockTime: nil)
                AppLog.log("[ChatService] Generated fallback alias for %@ (self-stash unavailable)", String(addr.suffix(10)))
            }
        }
    }

    /// Replace a message's type and content in a conversation
    enum OnChainPayloadKind: Equatable {
        case handshake
        case payment
        case other
    }

    /// What a transaction's payload is, read from the Kaspa REST API. nil when it can't be read
    /// (offline, not indexed yet, a local pending id) - callers must treat that as "don't know".
    func onChainPayloadKind(txId: String) async -> OnChainPayloadKind? {
        if let known = onChainPayloadKinds[txId] { return known }
        guard !txId.hasPrefix("pending_"),
              let tx = await fetchKaspaFullTransaction(txId: txId, retries: 1, delayNs: 0) else { return nil }
        return payloadKind(of: tx)
    }

    /// Classifies (and caches) a fetched transaction's payload. nil when it has none readable.
    private func payloadKind(of tx: KaspaFullTransactionResponse) -> OnChainPayloadKind? {
        guard let payloadHex = tx.payload, let data = Self.hexStringToData(payloadHex) else { return nil }
        let kind: OnChainPayloadKind
        if ["kchat:1:handshake:", "ciph_msg:1:handshake:"].contains(where: { data.starts(with: Data($0.utf8)) }) {
            kind = .handshake
        } else if ["kchat:1:pay:", "ciph_msg:1:pay:", "ciph_msg:pay:", Self.tipPrefix].contains(where: { data.starts(with: Data($0.utf8)) }) {
            kind = .payment
        } else {
            kind = .other
        }
        onChainPayloadKinds[tx.transactionId] = kind
        return kind
    }

    /// Puts back outgoing payments that the old guess-based reclassification turned into
    /// "[Handshake sent]": the chain says payment, and output 0 of a KaChat payment is what the
    /// recipient got. The memo can't be recovered (it is encrypted to the recipient).
    private func restorePaymentsMisreadAsHandshakes() async {
        let candidates: [(contactAddress: String, txId: String)] = conversations.flatMap { conversation in
            conversation.messages
                .filter { $0.isOutgoing && $0.messageType == .handshake && $0.content == "[Handshake sent]" }
                .map { (conversation.contact.address, $0.txId) }
        }
        for candidate in candidates {
            // Known handshakes cost nothing; anything else is fetched once, for its outputs too.
            if let known = onChainPayloadKinds[candidate.txId], known != .payment { continue }
            guard !candidate.txId.hasPrefix("pending_"),
                  let tx = await fetchKaspaFullTransaction(txId: candidate.txId, retries: 1, delayNs: 0),
                  payloadKind(of: tx) == .payment,
                  let paid = tx.outputs.first(where: { ($0.index ?? 0) == 0 }) ?? tx.outputs.first else { continue }
            let content = String(format: KaspaUnit.label(AppLocalization.string("Sent %@ KAS")), formatKasAmount(paid.amount))
            AppLog.log("[ChatService] Restoring payment %@ that was misread as a handshake", String(candidate.txId.prefix(12)))
            replaceMessageType(txId: candidate.txId, contactAddress: candidate.contactAddress, newType: .payment, newContent: content)
        }
    }

    func replaceMessageType(txId: String, contactAddress: String, newType: ChatMessage.MessageType, newContent: String) {
        guard let convIndex = conversations.firstIndex(where: { $0.contact.address == contactAddress }) else { return }
        updateConversation(at: convIndex) { conversation in
            if let msgIndex = conversation.messages.firstIndex(where: { $0.txId == txId }) {
                let old = conversation.messages[msgIndex]
                conversation.messages[msgIndex] = ChatMessage(
                    txId: old.txId,
                    senderAddress: old.senderAddress,
                    receiverAddress: old.receiverAddress,
                    content: newContent,
                    timestamp: old.timestamp,
                    blockTime: old.blockTime,
                    acceptingBlock: old.acceptingBlock,
                    isOutgoing: old.isOutgoing,
                    messageType: newType
                )
            }
        }
    }

    func resolveSenderAddress(sender: String, txId: String, receiver: String) async -> String? {
        if isValidKaspaAddress(sender) {
            return sender
        }
        guard let derived = await fetchSenderAddressFromTransaction(txId: txId, receiver: receiver) else {
            return nil
        }
        return derived
    }

    func isValidKaspaAddress(_ address: String) -> Bool {
        return KaspaAddress.isValid(address)
    }

    /// Check if a payload hex string contains handshake data
    /// Handshake payloads start with hex("kchat:1:handshake:") (or the legacy, read-only
    /// "ciph_msg:1:handshake:") after the OP_RETURN prefix
    /// Does this payload start with any of `prefixes`?
    ///
    /// Compares HEX against hex, and never decodes the payload as text. The version this replaced
    /// read a fixed 21 bytes and ran `String(data:encoding:.utf8)` over them - but
    /// `kchat:1:handshake:` is only 18 bytes, so bytes 19-21 were raw ciphertext, and random bytes
    /// are usually not valid UTF-8. The decode returned nil, the payload was declared "not a
    /// handshake", and the transaction fell through to the payment pipeline: a request to
    /// communicate arriving as "Received 0.2 KAS", with a payment notification to match.
    ///
    /// Measured over 1,000 synthetic handshakes, the old form recognised 14% of them.
    nonisolated static func payloadHasPrefix(_ payloadHex: String, _ prefixes: [String]) -> Bool {
        var hex = payloadHex.lowercased()
        // OP_RETURN wrapper (6a + length byte), same allowance the old helper made.
        if hex.hasPrefix("6a"), hex.count >= 4 {
            hex = String(hex.dropFirst(4))
        }
        for prefix in prefixes {
            let prefixHex = prefix.utf8.map { String(format: "%02x", $0) }.joined()
            if hex.hasPrefix(prefixHex) { return true }
        }
        return false
    }

    func isHandshakePayload(_ payloadHex: String) -> Bool {
        Self.payloadHasPrefix(payloadHex, ["kchat:1:handshake:", "ciph_msg:1:handshake:"])
    }

    func isContextualPayload(_ payloadHex: String) -> Bool {
        let matches = Self.payloadHasPrefix(payloadHex, ["kchat:1:comm:", ContextualPayloadFormat.dmPrefix, "ciph_msg:1:comm:"])
        if !matches, Self.payloadHasPrefix(payloadHex, ["kchat:", "ciph_msg:"]) {
            // Log near-miss for debugging
            AppLog.log("[ChatService] Payload is a KaChat root but not comm")
        }
        return matches
    }

    func isSelfStashPayload(_ payloadHex: String) -> Bool {
        let matches = Self.payloadHasPrefix(payloadHex, ["kchat:1:self_stash:", "ciph_msg:1:self_stash:"])
        if !matches, Self.payloadHasPrefix(payloadHex, ["kchat:", "ciph_msg:"]) {
            // Log near-miss for debugging
            AppLog.log("[ChatService] Payload is a KaChat root but not self_stash")
        }
        return matches
    }

    func isKNSRevealSignatureScript(_ signatureScriptHex: String) -> Bool {
        let lowered = signatureScriptHex.lowercased()
        guard lowered.contains("036b6e73") else { return false } // push "kns"

        let hasKnownOp =
            lowered.contains("226f70223a2261646450726f66696c6522") || // "op":"addProfile"
            lowered.contains("226f70223a2263726561746522") || // "op":"create"
            lowered.contains("226f70223a227472616e7366657222") // "op":"transfer"
        guard hasKnownOp else { return false }

        let hasKnownProtocolField =
            lowered.contains("2270223a22646f6d61696e22") || // "p":"domain"
            lowered.contains("226b6579223a") || // "key":
            lowered.contains("226964223a") // "id":
        return hasKnownProtocolField
    }

    func isKNSRevealTransaction(_ transaction: KaspaFullTransactionResponse) -> Bool {
        guard let inputs = transaction.inputs, !inputs.isEmpty else { return false }
        for input in inputs {
            guard let signatureScript = input.signatureScript, !signatureScript.isEmpty else { continue }
            if isKNSRevealSignatureScript(signatureScript) {
                return true
            }
        }
        return false
    }

    func suppressedKNSPaymentTxIds(from transactions: [KaspaFullTransactionResponse]) -> Set<String> {
        guard !transactions.isEmpty else { return [] }

        var revealTxIds = Set<String>()
        var commitTxIds = Set<String>()

        for transaction in transactions {
            let txId = transaction.transactionId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !txId.isEmpty else { continue }
            // .kachat registry and offer transactions are never chat payments either.
            if isKachatContractTransaction(transaction) {
                revealTxIds.insert(txId)
                continue
            }
            guard isKNSRevealTransaction(transaction) else { continue }

            revealTxIds.insert(txId)
            if let inputs = transaction.inputs {
                for input in inputs {
                    guard let rawHash = input.previousOutpointHash else { continue }
                    let previousHash = rawHash
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    guard !previousHash.isEmpty else { continue }
                    commitTxIds.insert(previousHash)
                }
            }
        }

        return revealTxIds.union(commitTxIds)
    }

    /// A `.kachat` registry or offer transaction (register and its commit, buy, list, extend,
    /// renew, transfer, offers, release, reclaim): it carries a `kchat:1:name:` /
    /// `kchat:1:offer:` payload, or moves a covenant's P2SH coin - the commit, the name's
    /// 1 KAS bond, the gaps, an offer's locked KAS. Such a transaction is never a payment chat
    /// (it shows in the wallet history).
    ///
    /// Since quantum (KIP-22) addresses, "P2SH" alone no longer means "contract": every
    /// spending-address send carries P2SH change, and a payment can be PAID from a P2SH
    /// address. So:
    /// - a P2SH input is a covenant spend UNLESS its signature script is a KIP-22 spend of its
    ///   own address (`isKip22Spend`);
    /// - a P2SH output by itself proves nothing on a received payment (it is the payer's
    ///   change). The one contract transaction without a payload is the commit, and it pays
    ///   only the contract and the committer's own change - so only on this wallet's OWN sends
    ///   does "every outside output is P2SH" still mean the commit, never a chat (keeps
    ///   commits out of "sent 0.2" payment chats, 32fdaa4).
    func isKachatContractTransaction(_ transaction: KaspaFullTransactionResponse) -> Bool {
        if let payload = transaction.payload, !payload.isEmpty,
           Self.payloadHasPrefix(payload, ["kchat:1:name:", "kchat:1:offer:"]) {
            return true
        }
        for input in transaction.inputs ?? [] where Self.isScriptAddress(input.previousOutpointAddress) {
            guard Self.isKip22Spend(input) else { return true }
        }
        // Without a P2SH output the output rule below can never say "contract" - and the own
        // set, memoized as it is, is not worth touching for the common all-key transaction.
        guard transaction.outputs.contains(where: { Self.isScriptAddress($0.scriptPublicKeyAddress) }) else {
            return false
        }
        let own = WalletManager.shared.ownAddressSetLowercased()
        let paidByUs = (transaction.inputs ?? []).contains { input in
            guard let address = input.previousOutpointAddress?.lowercased() else { return false }
            return own.contains(address)
        }
        guard paidByUs else { return false }
        let outside = transaction.outputs.filter { output in
            guard let address = output.scriptPublicKeyAddress?.lowercased() else { return true }
            return !own.contains(address)
        }
        return !outside.isEmpty && outside.allSatisfy { Self.isScriptAddress($0.scriptPublicKeyAddress) }
    }

    /// A KIP-22 (quantum address) spend of a P2SH input: the signature script is exactly
    /// `0x41 <64-byte sig> <sighash byte>` then the canonical push of the 34-byte redeem
    /// `0x20 <x-only key> 0xac` (101 bytes in all), and the redeem hashes to the input's own
    /// P2SH address. Anything else spending P2SH (the registry's reveal, bond, gap and offer
    /// covenants) is a contract.
    nonisolated static func isKip22Spend(_ input: KaspaFullTxInput) -> Bool {
        guard let hex = input.signatureScript, hex.count == 202,
              let script = Data(hexString: hex) else { return false }
        let b = [UInt8](script)
        guard b.count == 101, b[0] == 0x41, b[66] == 0x22, b[67] == 0x20, b[100] == 0xac else { return false }
        let redeem = Data(b[67...100])
        guard let address = input.previousOutpointAddress?.lowercased(), !address.isEmpty,
              let expected = KachatNamesService.p2shAddress(script: KachatNames.Codec.p2shScript(redeem)) else { return false }
        return expected.lowercased() == address
    }

    /// A pay-to-script-hash address (`kaspa:p...` / `kaspatest:p...`): a contract, never a chat.
    nonisolated static func isScriptAddress(_ address: String?) -> Bool {
        guard let address, !address.isEmpty, let parsed = KaspaAddress(address: address.lowercased()) else { return false }
        return parsed.type == .scriptHash
    }

    /// Removes payment chats an older build made from contract transactions: conversations
    /// whose other side is a script address (the .kachat commit and bond showed up as "sent 0.2"
    /// and "sent 1"). Their payments are suppressed for good, and the emptied auto-added
    /// conversations go away.
    func purgeContractAddressPaymentChats() {
        let txIds = conversations
            .filter { Self.isScriptAddress($0.contact.address) }
            .flatMap { $0.messages.filter { $0.messageType == .payment }.map(\.txId) }
        guard !txIds.isEmpty else { return }
        registerSuppressedPaymentTxIds(txIds, reason: "contract-address-chat")
    }

    @discardableResult
    func handleKNSOperationTransactionIfNeeded(
        _ transaction: KaspaFullTransactionResponse,
        myAddress: String,
        source: String
    ) async -> Bool {
        let suppressed = suppressedKNSPaymentTxIds(from: [transaction])
        guard !suppressed.isEmpty else { return false }

        registerSuppressedPaymentTxIds(Array(suppressed), reason: source)

        let normalizedTxId = transaction.transactionId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return suppressed.contains(normalizedTxId)
    }

    func fetchSenderAddressFromTransaction(txId: String, receiver: String) async -> String? {
        // Try full-transaction endpoint first for better data
        guard let url = kaspaRestURL(
            path: "/transactions/\(txId)",
            queryItems: [URLQueryItem(name: "resolve_previous_outpoints", value: "light")]
        ) else { return nil }
        do {
            let (data, response) = try await URLSession.shared.data(for: Self.timedRequest(url))
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                return nil
            }

            // Try to decode as full transaction first
            if let fullTx = try? JSONDecoder().decode(KaspaFullTransactionResponse.self, from: data) {
                // First try to get sender from resolved input addresses
                if let inputs = fullTx.inputs {
                    for input in inputs {
                        if let inputAddr = input.previousOutpointAddress, !inputAddr.isEmpty, inputAddr != receiver {
                            return inputAddr
                        }
                    }
                }
                // Fallback: get from outputs, excluding the receiver
                let addresses = fullTx.outputs.compactMap { $0.scriptPublicKeyAddress }
                    .filter { !$0.isEmpty && $0 != receiver }
                if let sender = addresses.first {
                    return sender
                }
            }

            // Fallback to simple response
            let decoded = try JSONDecoder().decode(KaspaTransactionResponse.self, from: data)
            let addresses = decoded.outputs.compactMap { $0.scriptPublicKeyAddress }
                .filter { !$0.isEmpty }
            if !receiver.isEmpty {
                if let other = addresses.first(where: { $0 != receiver }) {
                    return other
                }
            }
            return addresses.first
        } catch {
            AppLog.log("%@", "[ChatService] Failed to fetch tx \(txId): \(error.localizedDescription)")
            return nil
        }
    }

    /// Resolve transaction info for incoming payments/handshakes
    /// Requires REST API because we need sender address from resolved inputs
    /// (Mempool entries don't include sender address - see MESSAGING.md)
    func resolveTransactionInfo(txId: String, ourAddress: String) async -> TransactionResolveInfo? {
        if let indexerInfo = await resolveTransactionInfoFromIndexer(txId: txId, ourAddress: ourAddress) {
            return indexerInfo
        }
        if let restInfo = await resolveTransactionInfoFromKaspaRest(txId: txId, ourAddress: ourAddress) {
            return restInfo
        }
        return nil
    }

    func resolveTransactionInfoFromIndexer(txId: String, ourAddress: String) async -> TransactionResolveInfo? {
        guard apiClient.hasIndexer else { return nil }
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let baseStart = lastPollTime > 300_000 ? lastPollTime - 300_000 : lastPollTime
        let startCandidates: [UInt64] = baseStart > 0 ? [baseStart, 0] : [0]
        var attempt = 0

        for startBlockTime in startCandidates {
            for _ in 0..<2 {
                attempt += 1
                do {
                    let payments = try await apiClient.getPaymentsByReceiverOnce(
                        address: ourAddress,
                        limit: 100,
                        blockTime: startBlockTime
                    )
                    if let payment = payments.first(where: { $0.txId == txId }) {
                        let blockTimeMs = payment.blockTime ?? nowMs
                        if payment.sender == ourAddress {
                            if let fullTx = await fetchKaspaFullTransaction(txId: txId, retries: 1, delayNs: 500_000_000),
                               let derivedSender = deriveSenderFromFullTx(fullTx, excluding: ourAddress) {
                                AppLog.log("[ChatService] Indexer sender mismatch for %@ - using full tx sender %@",
                                      String(txId.prefix(12)), String(derivedSender.suffix(10)))
                                return TransactionResolveInfo(
                                    sender: derivedSender,
                                    blockTimeMs: fullTx.acceptingBlockTime ?? fullTx.blockTime ?? blockTimeMs,
                                    payload: fullTx.payload ?? payment.messagePayload
                                )
                            }
                        }
                        AppLog.log("[ChatService] Resolved tx %@ from indexer (attempt %d, start=%llu)",
                              String(txId.prefix(12)), attempt, startBlockTime)
                        return TransactionResolveInfo(
                            sender: payment.sender,
                            blockTimeMs: blockTimeMs,
                            payload: payment.messagePayload
                        )
                    }
                } catch {
                    AppLog.log("[ChatService] Indexer resolve failed for %@ (attempt %d): %@",
                          String(txId.prefix(12)), attempt, error.localizedDescription)
                }
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
        }

        return nil
    }

    func resolveTransactionInfoFromKaspaRest(txId: String, ourAddress: String) async -> TransactionResolveInfo? {
        // Use actor to safely share cancellation state
        actor ResolutionState {
            var isResolved = false
            var result: TransactionResolveInfo?

            func trySetResult(_ info: TransactionResolveInfo) -> Bool {
                guard !isResolved else { return false }
                isResolved = true
                result = info
                return true
            }

            func checkResolved() -> Bool { isResolved }
            func getResult() -> TransactionResolveInfo? { result }
        }

        let state = ResolutionState()

        // REST API polling - required because we need sender address from resolved inputs
        // Mempool entries don't include previousOutpointAddress, so we must use REST API
        let restTask = Task {
            guard let url = kaspaRestURL(
                path: "/transactions/\(txId)",
                queryItems: [URLQueryItem(name: "resolve_previous_outpoints", value: "light")]
            ) else { return }
            AppLog.log("[ChatService] Kaspa REST resolve request: %@", url.absoluteString)

            // Initial delay to give indexer time to process
            try? await Task.sleep(nanoseconds: 1_500_000_000)  // 1500ms

            let maxAttempts = 8
            let pollIntervalNs: UInt64 = 700_000_000  // 700ms
            let request = Self.timedRequest(url)

            for attempt in 1...maxAttempts {
                if Task.isCancelled { return }
                if await state.checkResolved() { return }

                do {
                    let (data, response) = try await URLSession.shared.data(for: request)

                    guard let httpResponse = response as? HTTPURLResponse else {
                        try? await Task.sleep(nanoseconds: pollIntervalNs)
                        continue
                    }

                    if httpResponse.statusCode == 404 || httpResponse.statusCode >= 500 {
                        try? await Task.sleep(nanoseconds: pollIntervalNs)
                        continue
                    }

                    guard (200...299).contains(httpResponse.statusCode) else {
                        // Any other 4xx - a 429 above all - used to `continue` straight into the
                        // next attempt, so a rate-limited explorer was hit eight times back to
                        // back with no pause at all. Same pause as the 5xx path, stretched to
                        // the server's Retry-After when it names one.
                        try? await Task.sleep(nanoseconds: Self.retryDelayNs(for: httpResponse, fallback: pollIntervalNs))
                        continue
                    }

                    let fullTx = try JSONDecoder().decode(KaspaFullTransactionResponse.self, from: data)

                    var sender: String?
                    if let inputs = fullTx.inputs {
                        for input in inputs {
                            if let inputAddr = input.previousOutpointAddress, !inputAddr.isEmpty, inputAddr != ourAddress {
                                sender = inputAddr
                                break
                            }
                        }
                    }

                    guard let senderAddress = sender else {
                        try? await Task.sleep(nanoseconds: pollIntervalNs)
                        continue
                    }

                    let blockTimeMs = fullTx.acceptingBlockTime ?? fullTx.blockTime ?? UInt64(Date().timeIntervalSince1970 * 1000)

                    let info = TransactionResolveInfo(
                        sender: senderAddress,
                        blockTimeMs: blockTimeMs,
                        payload: fullTx.payload
                    )

                    if await state.trySetResult(info) {
                        AppLog.log("[ChatService] Resolved tx %@ from REST API on attempt %d", String(txId.prefix(12)), attempt)
                        return
                    }
                } catch {
                    try? await Task.sleep(nanoseconds: pollIntervalNs)
                }
            }
        }

        // The REST polling's own end (a result, or every attempt spent) raced against a 12 s cap.
        // This used to be a loop waking the main actor every 50 ms for the full 12 s - and with
        // no pause at all once the caller was cancelled (a cancelled sleep returns at once) -
        // and it kept waiting after the polling had already given up.
        let timeout: UInt64 = 12_000_000_000
        let result: TransactionResolveInfo? = await withTaskGroup(of: TransactionResolveInfo?.self) { group in
            group.addTask {
                await restTask.value
                return await state.getResult()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            // the group waits for both children: the polling has to stop for it to return
            restTask.cancel()
            group.cancelAll()
            return first
        }
        if result == nil {
            AppLog.log("[ChatService] Transaction resolution timeout for %@", String(txId.prefix(12)))
        }
        return result
    }

    /// One transaction from the REST API, shared: a read already in flight for it is joined, and
    /// a complete answer from the last half minute is reused (`FullTransactionCache`). One receive
    /// is resolved by the payment path and the Received KAS notifier at once (audit 2026-11-27 B6).
    func fetchKaspaFullTransaction(
        txId: String,
        retries: Int,
        delayNs: UInt64
    ) async -> KaspaFullTransactionResponse? {
        let cache = FullTransactionCache.shared
        let key = txId.lowercased()
        if let hit = cache.cached(key) { return hit }
        if let running = cache.inFlight[key] {
            if let tx = await running.value { return tx }
            // that read gave up; this caller's own retries still get their turn
        }
        let task = Task { @MainActor [weak self] () -> KaspaFullTransactionResponse? in
            await self?.readKaspaFullTransaction(txId: txId, retries: retries, delayNs: delayNs)
        }
        cache.inFlight[key] = task
        let tx = await task.value
        cache.finish(key, task: task, tx: tx)
        return tx
    }

    private func readKaspaFullTransaction(
        txId: String,
        retries: Int,
        delayNs: UInt64
    ) async -> KaspaFullTransactionResponse? {
        guard let url = kaspaRestURL(
            path: "/transactions/\(txId)",
            queryItems: [URLQueryItem(name: "resolve_previous_outpoints", value: "light")]
        ) else { return nil }
        AppLog.log("[ChatService] Kaspa REST full tx request: %@", url.absoluteString)

        let request = Self.timedRequest(url)
        for attempt in 1...max(1, retries) {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse,
                      (200...299).contains(httpResponse.statusCode) else {
                    try? await Task.sleep(nanoseconds: delayNs)
                    continue
                }
                let fullTx = try JSONDecoder().decode(KaspaFullTransactionResponse.self, from: data)
                AppLog.log("[ChatService] Kaspa REST full tx resolved for %@ on attempt %d",
                      String(txId.prefix(12)), attempt)
                return fullTx
            } catch {
                try? await Task.sleep(nanoseconds: delayNs)
            }
        }

        return nil
    }

    func deriveSenderFromFullTx(_ fullTx: KaspaFullTransactionResponse, excluding address: String) -> String? {
        if let inputs = fullTx.inputs {
            for input in inputs {
                if let inputAddr = input.previousOutpointAddress, !inputAddr.isEmpty, inputAddr != address {
                    return inputAddr
                }
            }
        }
        return nil
    }

    /// Fetch any input address from a transaction (fallback when normal resolution fails)
    /// This tries the REST API without retries, just to get ANY input address
    func fetchAnyInputAddress(txId: String, excludeAddress: String) async -> String? {
        guard let url = kaspaRestURL(
            path: "/transactions/\(txId)",
            queryItems: [URLQueryItem(name: "resolve_previous_outpoints", value: "light")]
        ) else { return nil }

        do {
            AppLog.log("[ChatService] Kaspa REST fetchAnyInputAddress: %@", url.absoluteString)
            let (data, response) = try await URLSession.shared.data(for: Self.timedRequest(url))
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                return nil
            }

            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let inputs = json["inputs"] as? [[String: Any]] else {
                return nil
            }

            // Get any input address that's not our own
            for input in inputs {
                if let addr = input["previous_outpoint_address"] as? String,
                   !addr.isEmpty,
                   addr != excludeAddress {
                    return addr
                }
            }
            return nil
        } catch {
            AppLog.log("[ChatService] fetchAnyInputAddress failed for %@: %@", String(txId.prefix(16)), error.localizedDescription)
            return nil
        }
    }

    /// Self-stash cursor bookkeeping for `fetchSavedHandshakes`, keyed per wallet address.
    ///
    /// The saved-handshake scan used to re-read the whole stash from block_time 0 on EVERY
    /// sync cycle - one page for a new wallet, a 20-page re-download of the same old rows for
    /// one with hundreds of contacts. It is still the self-healing recovery scan the sync
    /// comment in `fetchNewMessages` describes, with nothing to corrupt: any failure DROPS the
    /// mark so the next attempt is a from-zero scan again, and a from-zero scan runs once a day
    /// regardless, so a mark that somehow ran ahead of the indexer can never hide a handshake
    /// for good. Between those, the scan starts 10 minutes behind the newest row it has seen -
    /// the same reorg rewind the per-object message cursors use.
    private static let selfStashHighWaterKeyPrefix = "kachat_selfstash_saved_handshake_high_water_ms."
    private static let selfStashFullScanKeyPrefix = "kachat_selfstash_saved_handshake_full_scan_at."
    private static let selfStashFullScanInterval: TimeInterval = 24 * 60 * 60
    private static let selfStashReorgRewindMs: UInt64 = 10 * 60 * 1000

    func fetchSavedHandshakes(myAddress: String, privateKey: Data?) async throws {
        guard let privKey = privateKey else {
            AppLog.log("[ChatService] Cannot fetch saved handshakes - no private key")
            return
        }

        let defaults = UserDefaults.standard
        let highWaterKey = Self.selfStashHighWaterKeyPrefix + myAddress
        let fullScanKey = Self.selfStashFullScanKeyPrefix + myAddress
        let highWater = UInt64(max(0, defaults.integer(forKey: highWaterKey)))
        let lastFullScanAt = defaults.double(forKey: fullScanKey)
        // Until one complete read-back has recorded which contacts have notes, a contact note
        // cannot safely be written (see `ensureContactStash`) - so the first sync after this
        // arrives scans in full rather than waiting out the full-scan interval.
        loadContactStashStateIfNeeded(wallet: myAddress)
        let fullScanDue = !contactStashIndexComplete
            || highWater == 0
            || lastFullScanAt <= 0
            || Date().timeIntervalSince1970 - lastFullScanAt >= Self.selfStashFullScanInterval
        let startBlockTime: UInt64 = fullScanDue ? 0 : highWater - min(highWater, Self.selfStashReorgRewindMs)

        let savedHandshakes: [SelfStashResponse]
        let readReachedEnd: Bool
        do {
            let read = try await apiClient.getSelfStashReportingEnd(
                owner: myAddress, scope: "saved_handshake", startBlockTime: startBlockTime
            )
            savedHandshakes = read.items
            readReachedEnd = read.reachedEnd
        } catch {
            // Any failure drops the mark: the next attempt is a from-zero scan, so a partial read
            // can never leave a gap behind a cursor.
            defaults.removeObject(forKey: highWaterKey)
            throw error
        }
        AppLog.log("[ChatService] Fetched %d saved handshakes from self-stash (from block_time %llu%@)",
                   savedHandshakes.count, startBlockTime, fullScanDue ? ", full scan" : "")

        if let newest = savedHandshakes.compactMap(\.blockTime).max(), newest > highWater {
            defaults.set(Int(clamping: newest), forKey: highWaterKey)
        }
        if fullScanDue {
            defaults.set(Date().timeIntervalSince1970, forKey: fullScanKey)
        }

        var notedContacts = Set<String>()
        for stash in savedHandshakes {
            guard let stashedData = stash.stashedData else { continue }
            // Decrypt the stashed data on background thread to get our alias and contact info
            if let savedData = await decryptSelfStash(stashedData, privateKey: privKey) {
                // the decrypt may have spanned an account switch: this account's aliases must
                // never be written into the next one's (the shared alias store)
                guard isActiveWallet(myAddress) else { return }
                let contact = savedData.contactAddress
                if !contact.isEmpty { notedContacts.insert(contact) }
                let alias = savedData.ourAlias
                if !contact.isEmpty && !alias.isEmpty {
                    AppLog.log("[ChatService] Saved handshake: contact=%@, ourAlias=%@…, theirAlias=%@",
                          String(contact.suffix(10)), String(alias.prefix(4)),
                          savedData.theirAlias.map { String($0.prefix(4)) + "…" } ?? "nil")
                    addOurAlias(alias, for: contact, blockTime: stash.blockTime)
                    if let theirAlias = savedData.theirAlias, !theirAlias.isEmpty {
                        addConversationAlias(theirAlias, for: contact, blockTime: stash.blockTime)
                    }
                    // Also derive and store deterministic routing state from partner address
                    ensureRoutingState(for: contact, privateKey: privKey)
                } else if !contact.isEmpty {
                    // Even if legacy alias is empty, derive deterministic from address
                    ensureRoutingState(for: contact, privateKey: privKey)
                } else {
                    AppLog.log("[ChatService] Saved handshake missing contact or alias")
                }
            }
        }
        // Which contacts already have a note; after a full read-back, write the missing ones
        // for chats that never had a handshake (see `ensureContactStash`). "Full" means from
        // block time 0 AND to the end - a read stopped at the page cap is not complete, and
        // treating it so would write a second note for every contact past the cut-off. Only
        // for the wallet this read was for: a switch during the awaits above must not credit
        // this wallet's notes to the next one.
        guard isActiveWallet(myAddress) else { return }
        let completeScan = fullScanDue && readReachedEnd
        recordContactStashes(notedContacts, completeScan: completeScan, wallet: myAddress)
        if completeScan { backfillContactStashes() }
    }

    /// Per-phase retry budget for fetches running INSIDE a sync cycle. `fetchNewMessages`
    /// holds `isSyncInProgress` (which gates the foreground contact sweep) and, via
    /// `maybeRunCatchUpSync`, `catchUpSyncInFlight` for the whole cycle INCLUDING every retry
    /// backoff sleep - so a phase burning the default 8-attempt budget (~60s of sleeps) on a
    /// persistently failing endpoint starves the sweep for a minute per cycle, every cycle.
    /// 3 attempts = initial try + 1s + 2s backoff: enough to absorb a transient blip, cheap
    /// enough (~3s) that a broken endpoint barely delays the cycle. The cycle cadence itself
    /// (catch-up syncs, fallback poll, sweep) is the real retry loop for persistent failures;
    /// un-advanced per-object cursors mean nothing is lost by giving up early. Chosen over
    /// releasing `isSyncInProgress` across backoff sleeps (the flag also drives Core Data
    /// write batching and resubscription deferral, so toggling it mid-cycle would change save
    /// semantics) and over exempting the sweep from the gate (which would let the sweep and
    /// the full contextual fetch hit the indexer concurrently in the healthy case too).
    /// Bootstrap handshake fetches keep the default 8: nothing else can deliver until they
    /// succeed, and the sweep is gated off until the initial sync finishes anyway.
    static let syncPhaseMaxRetryAttempts = 3

    /// Retry with exponential backoff, bounded by `maxAttempts` (~75s of trying at the
    /// defaults). This must NOT retry forever: `fetchNewMessages` holds `isSyncInProgress`
    /// (and, via `maybeRunCatchUpSync`, `catchUpSyncInFlight`) across these calls, and both
    /// flags gate every other delivery backstop - the foreground contact sweep skips while a
    /// sync is "in progress" and future catch-up syncs skip while one is "in flight". An
    /// unbounded retry on a persistently failing endpoint (indexer 5xx on one query, DPI,
    /// decode error) therefore used to wedge those flags permanently, starving all live
    /// message delivery except the open-chat poll - exactly the "messages only appear when I
    /// open the chat" failure. Giving up returns nil; callers treat nil as "skip this phase
    /// for this cycle" (see `fetchNewMessages`) - the phase's cursor doesn't advance and the
    /// remaining phases still run, so the fallback poll / sweep / next catch-up simply retry
    /// the missed window later. Sync-cycle phases pass `syncPhaseMaxRetryAttempts`.
    func retryUntilSuccess<T>(
        label: String,
        initialDelayNs: UInt64 = 1_000_000_000,
        maxDelayNs: UInt64 = 15_000_000_000,
        maxAttempts: Int = 8,
        operation: @escaping () async throws -> T
    ) async -> T? {
        var attempt = 0
        var delay = initialDelayNs

        while !Task.isCancelled {
            do {
                return try await operation()
            } catch KasiaAPIClientError.noIndexer {
                // No indexer on this network: retrying can't help, and it isn't a failure.
                return nil
            } catch KasiaAPIClientError.dpiPaginationExhausted(let endpoint) {
                // The read already stepped its page size down to 1 and still failed, which takes a
                // while, so going again now would hold up the sync for minutes. Nil skips the phase:
                // its cursor stays put, the cycle counts as failed and a later sync re-reads the
                // window. This used to return an empty page, which counted as success and moved the
                // lastPollTime fallback past messages nobody had fetched.
                AppLog.log("[ChatService] %@ gave up on %@ until the next sync", label, endpoint)
                MessageStore.shared.markSyncTrouble()
                return nil
            } catch {
                attempt += 1
                if attempt >= maxAttempts {
                    AppLog.log("[ChatService] %@ failed (attempt %d): %@. Giving up until the next sync",
                          label, attempt, error.localizedDescription)
                    return nil
                }
                let delaySeconds = Double(delay) / 1_000_000_000.0
                AppLog.log("[ChatService] %@ failed (attempt %d): %@. Retrying in %.1fs",
                      label, attempt, error.localizedDescription, delaySeconds)
                try? await Task.sleep(nanoseconds: delay)
                delay = min(delay * 2, maxDelayNs)
            }
        }

        AppLog.log("[ChatService] %@ cancelled", label)
        return nil
    }

    /// The pause before re-asking after a 4xx: the caller's normal poll interval, or the
    /// server's `Retry-After` when it sends one (delta-seconds form; the HTTP-date form is
    /// rare enough to fall back). Capped, since these polls sit inside a 12s overall resolve
    /// budget and a header must not be able to park the whole attempt.
    nonisolated static func retryDelayNs(for response: HTTPURLResponse, fallback: UInt64, capSeconds: Double = 5) -> UInt64 {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              let seconds = Double(raw), seconds > 0 else {
            return fallback
        }
        let capped = min(seconds, capSeconds)
        return max(fallback, UInt64(capped * 1_000_000_000))
    }

    func beginChatFetch(_ address: String) {
        let count = (chatFetchCounts[address] ?? 0) + 1
        chatFetchCounts[address] = count
        if count == 1 {
            chatFetchFailed.remove(address)
        }
    }

    func markChatFetchLoading(_ address: String) {
        // Show spinner only when there is actual payload work to parse/add.
        if chatFetchCounts[address] != nil {
            setChatFetchState(.loading, for: address)
        }
    }

    func endChatFetch(_ address: String, success: Bool) {
        if !success {
            chatFetchFailed.insert(address)
        }
        let nextCount = (chatFetchCounts[address] ?? 1) - 1
        if nextCount <= 0 {
            chatFetchCounts.removeValue(forKey: address)
            setChatFetchState(chatFetchFailed.contains(address) ? .failed : nil, for: address)
        } else {
            chatFetchCounts[address] = nextCount
        }
    }

    /// Caps how many contacts' incoming/outgoing contextual fetches run at once. Bounded rather
    /// than unlimited so a large contact list doesn't fire dozens of simultaneous indexer
    /// requests at once - just enough overlap to hide per-request network latency.
    private static let contextualFetchConcurrencyLimit = 6

    func fetchContextualMessages(
        myAddress: String,
        privateKey: Data?,
        fallbackSince: UInt64,
        nowMs: UInt64
    ) async -> Bool {
        // Don't fetch/store this wallet's conversation history if it's no longer the active wallet.
        guard isActiveWallet(myAddress) else { return false }
        // Self-chat ("Note to Self"): seed routing state + a contact for your own address (unless
        // you deleted it) so your self→self notes get swept and there's an entry point in the list.
        if !contactsManager.isAddressDeleted(myAddress) {
            ensureRoutingState(for: myAddress, privateKey: privateKey)
            _ = contactsManager.getOrCreateContact(address: myAddress)
        }
        seedRoutingStatesForStoredConversations(privateKey: privateKey)
        // Build contact set from routing states (preferred) + legacy aliases (fallback)
        let allContactAddresses = Array(Set(routingStates.keys).union(conversationAliases.keys))
        AppLog.log("%@", "[ChatService] Fetching contextual messages for \(allContactAddresses.count) contacts")

        // Fetch INCOMING messages (from contacts to us). Previously this was one contact at a
        // time - with N contacts that's N sequential network round-trips, which is why
        // pull-to-refresh could sit spinning for a long time on accounts with many chats.
        // Fetching several contacts concurrently overlaps that network latency instead.
        let incomingSucceeded = await fetchContactsConcurrently(
            allContactAddresses,
            limit: Self.contextualFetchConcurrencyLimit
        ) { [self] contactAddress in
            await fetchIncomingContextualMessages(
                contactAddress: contactAddress,
                myAddress: myAddress,
                privateKey: privateKey,
                fallbackSince: fallbackSince,
                nowMs: nowMs
            )
        }
        // Phase isolation: a failed incoming pass (some contact exhausted its retry budget)
        // must not starve the outgoing pass - each alias advances only its own cursor, so
        // running the rest is always safe. Only bail if the wallet changed mid-fetch.
        guard isActiveWallet(myAddress) else { return false }

        // Fetch OUTGOING messages (from us to contacts)
        let allOutgoingAddresses = Array(Set(routingStates.keys).union(ourAliases.keys))
        let outgoingSucceeded = await fetchContactsConcurrently(
            allOutgoingAddresses,
            limit: Self.contextualFetchConcurrencyLimit
        ) { [self] contactAddress in
            await fetchOutgoingContextualMessages(
                contactAddress: contactAddress,
                myAddress: myAddress,
                privateKey: privateKey,
                fallbackSince: fallbackSince,
                nowMs: nowMs
            )
        }
        return incomingSucceeded && outgoingSucceeded
    }

    /// Runs `operation` over `addresses` with at most `limit` running concurrently, starting the
    /// next one as soon as a slot frees up. Every address is still attempted even after one
    /// fails; the return value is `false` if ANY operation returned `false` (retry budget
    /// exhausted, cancellation, or wallet switch), so the caller can withhold cycle-level
    /// success without any contact starving another.
    private func fetchContactsConcurrently(
        _ addresses: [String],
        limit: Int,
        operation: @escaping (String) async -> Bool
    ) async -> Bool {
        guard !addresses.isEmpty else { return true }
        var allSucceeded = true
        await withTaskGroup(of: Bool.self) { group in
            var iterator = addresses.makeIterator()

            func startNext() {
                guard let address = iterator.next() else { return }
                group.addTask { await operation(address) }
            }

            for _ in 0..<min(limit, addresses.count) {
                startNext()
            }

            while let result = await group.next() {
                if !result { allSucceeded = false }
                startNext()
            }
        }
        return allSucceeded
    }

    /// Fetches incoming contextual messages for a single contact across all its known incoming
    /// aliases. Returns `false` when any alias's fetch exhausted its retry budget or was
    /// cancelled, or the wallet changed mid-fetch; a failed alias is skipped (its cursor stays
    /// put) and the remaining aliases are still fetched.
    private func fetchIncomingContextualMessages(
        contactAddress: String,
        myAddress: String,
        privateKey: Data?,
        fallbackSince: UInt64,
        nowMs: UInt64
    ) async -> Bool {
        guard !contactsManager.isAddressDeleted(contactAddress) else { return true }
        let aliases = incomingAliases(for: contactAddress)
        guard !aliases.isEmpty else { return true }
        beginChatFetch(contactAddress)
        var contactSuccess = true
        // A real fetch failure, which the chat row shows. A skip because the same fetch is already
        // running is not one: that fetch reports for itself, and counting the skip put the warning
        // on every chat at launch, when two syncs overlap.
        var fetchFailed = false
        defer { endChatFetch(contactAddress, success: !fetchFailed) }
        for alias in aliases {
            let syncObjectKey = contextualSyncObjectKey(
                direction: "in",
                queryAddress: contactAddress,
                alias: alias,
                contactAddress: contactAddress
            )
            // Old-style (pre-deterministic) aliases ride the slow lane - see `shouldPollAlias`.
            guard shouldPollAlias(alias, direction: "in", contactAddress: contactAddress, syncObjectKey: syncObjectKey, nowMs: nowMs) else { continue }
            let startBlockTime = syncStartBlockTime(
                for: syncObjectKey,
                fallbackBlockTime: fallbackSince,
                nowMs: nowMs
            )
            let effectiveSince = applyMessageRetention(to: startBlockTime)
            let fetchKey = contextualFetchKey(address: contactAddress, alias: alias, limit: 50, since: effectiveSince)
            guard beginContextualFetch(fetchKey) else {
                AppLog.log("[ChatService] Contextual fetch in-flight, skipping incoming %@",
                      String(contactAddress.suffix(10)))
                // Not read here: the other fetch may still fail, and a pass that counted this
                // alias as read would move the sync position past messages nobody fetched.
                contactSuccess = false
                continue
            }
            defer { endContextualFetch(fetchKey) }
            guard let messages = await retryUntilSuccess(
                label: "fetch incoming contextual messages from \(contactAddress.suffix(10))",
                maxAttempts: Self.syncPhaseMaxRetryAttempts,
                operation: { [apiClient] in
                    try await apiClient.getContextualMessagesBySender(
                        address: contactAddress,
                        alias: alias,
                        limit: 50,
                        blockTime: effectiveSince
                    )
                }
            ) else {
                contactSuccess = false
                fetchFailed = true
                continue  // Skip this alias for this cycle; still try the contact's other aliases.
            }
            advanceSyncCursor(for: syncObjectKey, maxBlockTime: messages.compactMap { $0.blockTime }.max())
            noteAliasPolled(syncObjectKey: syncObjectKey, nowMs: nowMs)

            if !messages.isEmpty {
                markChatFetchLoading(contactAddress)
            }
            AppLog.log("%@", "[ChatService] Got \(messages.count) incoming contextual messages from …\(contactAddress.suffix(8))")

            for contextMsg in messages {
                var content = "[Encrypted message]"
                if let privKey = privateKey {
                    // Decrypt on background thread to avoid blocking UI
                    if let decrypted = await decryptContextualMessage(contextMsg.messagePayload, privateKey: privKey) {
                        content = decrypted
                    }
                }
                let msgType = messageType(for: content)

                let message = ChatMessage(
                    txId: contextMsg.txId,
                    senderAddress: contextMsg.sender,
                    receiverAddress: myAddress,
                    content: content,
                    timestamp: Date(timeIntervalSince1970: TimeInterval((contextMsg.blockTime ?? 0) / 1000)),
                    blockTime: contextMsg.blockTime ?? 0,
                    acceptingBlock: contextMsg.acceptingBlock,
                    // Self-chat: a note you sent to yourself is outgoing on every device.
                    isOutgoing: contactAddress == myAddress,
                    messageType: msgType
                )

                // A wallet switch may have happened during the fetch await above; don't append
                // this wallet's history to the now-active wallet's conversation list.
                guard isActiveWallet(myAddress) else { return false }
                // Shown now; who sent it is checked against the transaction's inputs afterwards
                // (audit 2026-12-10-7: never held, never lost).
                if addMessageToConversation(message, contactAddress: contactAddress) {
                    noteUnverifiedSender(message, contact: contactAddress, myAddress: myAddress)
                }

                // A message on an old-style alias keeps that contact's legacy aliases in the
                // every-sync lane for a while (see `shouldPollAlias`).
                if let state = routingStates[contactAddress], alias != state.deterministicMyAlias,
                   let blockTime = contextMsg.blockTime, blockTime > (state.lastLegacyIncomingAtMs ?? 0) {
                    routingStates[contactAddress]?.lastLegacyIncomingAtMs = blockTime
                }
                // Capability detection: if message arrived on deterministic alias, mark peer
                if let state = routingStates[contactAddress], alias == state.deterministicMyAlias {
                    if !state.peerSupportsDeterministic {
                        routingStates[contactAddress]?.peerSupportsDeterministic = true
                    }
                    routingStates[contactAddress]?.lastDeterministicIncomingAtMs = contextMsg.blockTime
                }

                if let blockTime = contextMsg.blockTime, blockTime > lastPollTime {
                    updateLastPollTime(blockTime)
                }
            }
        }
        return contactSuccess
    }

    /// Fetches outgoing contextual messages for a single contact across all its known outgoing
    /// aliases. Returns `false` when any alias's fetch exhausted its retry budget or was
    /// cancelled; a failed alias is skipped (its cursor stays put) and the remaining aliases
    /// are still fetched.
    private func fetchOutgoingContextualMessages(
        contactAddress: String,
        myAddress: String,
        privateKey: Data?,
        fallbackSince: UInt64,
        nowMs: UInt64
    ) async -> Bool {
        guard !contactsManager.isAddressDeleted(contactAddress) else { return true }
        // Self-chat: skip the outgoing scan. Self→self messages are already returned with real
        // decrypted content by the INCOMING scan (marked outgoing there); the outgoing scan would
        // only race in a "📤 Sent via another device" placeholder that hides the real note.
        guard contactAddress != myAddress else { return true }
        let aliasSet = outgoingFetchAliases(for: contactAddress)
        guard !aliasSet.isEmpty else { return true }
        beginChatFetch(contactAddress)
        var contactSuccess = true
        // A real fetch failure, which the chat row shows. A skip because the same fetch is already
        // running is not one: that fetch reports for itself, and counting the skip put the warning
        // on every chat at launch, when two syncs overlap.
        var fetchFailed = false
        defer { endChatFetch(contactAddress, success: !fetchFailed) }
        for ourAlias in aliasSet {
            let syncObjectKey = contextualSyncObjectKey(
                direction: "out",
                queryAddress: myAddress,
                alias: ourAlias,
                contactAddress: contactAddress
            )
            // Old-style (pre-deterministic) aliases ride the slow lane - see `shouldPollAlias`.
            guard shouldPollAlias(ourAlias, direction: "out", contactAddress: contactAddress, syncObjectKey: syncObjectKey, nowMs: nowMs) else { continue }
            let startBlockTime = syncStartBlockTime(
                for: syncObjectKey,
                fallbackBlockTime: fallbackSince,
                nowMs: nowMs
            )
            let effectiveSince = applyMessageRetention(to: startBlockTime)
            let fetchKey = contextualFetchKey(address: myAddress, alias: ourAlias, limit: 50, since: effectiveSince)
            guard beginContextualFetch(fetchKey) else {
                AppLog.log("[ChatService] Contextual fetch in-flight, skipping outgoing %@",
                      String(contactAddress.suffix(10)))
                // not read here, as for incoming above
                contactSuccess = false
                continue
            }
            defer { endContextualFetch(fetchKey) }
            guard let messages = await retryUntilSuccess(
                label: "fetch outgoing contextual messages to \(contactAddress.suffix(10))",
                maxAttempts: Self.syncPhaseMaxRetryAttempts,
                operation: { [apiClient] in
                    try await apiClient.getContextualMessagesBySender(
                        address: myAddress,
                        alias: ourAlias,
                        limit: 50,
                        blockTime: effectiveSince
                    )
                }
            ) else {
                contactSuccess = false
                fetchFailed = true
                continue  // Skip this alias for this cycle; still try the contact's other aliases.
            }
            advanceSyncCursor(for: syncObjectKey, maxBlockTime: messages.compactMap { $0.blockTime }.max())
            noteAliasPolled(syncObjectKey: syncObjectKey, nowMs: nowMs)

            if !messages.isEmpty {
                markChatFetchLoading(contactAddress)
            }
            let sortedMessages = messages.sorted {
                let lhsTime = $0.blockTime ?? 0
                let rhsTime = $1.blockTime ?? 0
                if lhsTime == rhsTime {
                    return $0.txId < $1.txId
                }
                return lhsTime < rhsTime
            }

            AppLog.log("%@", "[ChatService] Got \(sortedMessages.count) outgoing contextual messages to …\(contactAddress.suffix(8))")

            for contextMsg in sortedMessages {
                // A reaction's own transaction never gets a CDMessage row - the device that
                // actually decrypted it converted it straight into a CDReaction and returned
                // before ever creating a message (see addMessageToConversation). Re-discovering
                // that same outgoing tx here (this wallet's own catch-up sync) would otherwise
                // create a "📤 Sent via another device" placeholder that can never resolve, since
                // no real message content will ever arrive for it - skip it outright instead.
                if isHandledSideTx(contextMsg.txId) { continue }
                if await isKnownReaction(txId: contextMsg.txId) {
                    continue
                }
                // Outgoing messages are encrypted for the recipient, we can't decrypt them
                // Check if we have this message stored locally with content
                let existingMessage = await findLocalMessage(txId: contextMsg.txId)
                // This whole loop attributes BY ALIAS: everything the indexer returns for
                // (sender = us, alias = X) is filed under whichever contact has X in its outgoing
                // set. That is only sound while an alias names exactly one conversation, and
                // nothing enforces that - which is why the UTXO fast path already refuses an
                // alias that belongs to someone else (`shouldAttemptSelfStashDecryption`).
                //
                // When we hold the message locally we know its real conversation and no guess is
                // involved. When we do not, all this can produce is a "Sent via another device"
                // placeholder - so if the alias is ambiguous, skip it rather than write a message
                // we sent to one person into the thread of another.
                if existingMessage == nil,
                   outgoingAliasBelongsToAnotherContact(ourAlias, excluding: contactAddress) {
                    AppLog.log("[ChatService] Outgoing %@: alias %@… is registered to more than one contact - not attributing to %@",
                          String(contextMsg.txId.prefix(12)), String(ourAlias.prefix(4)), String(contactAddress.suffix(10)))
                    continue
                }
                // Held here with its text, or read back with the seed (`decryptSentMessage`). What
                // can't be either way, a send from before that existed, stays a hidden placeholder.
                let held = existingMessage.flatMap { $0.isHiddenPlaceholder ? nil : $0 }
                let recovered = held == nil
                    ? await decryptSentMessage(contextMsg.messagePayload, contactAddress: contactAddress, privateKey: privateKey)
                    : nil
                let content = held?.content ?? recovered ?? ChatMessage.sentViaOtherDevicePlaceholder
                let msgType = held?.messageType ?? messageType(for: content)

                let message = ChatMessage(
                    txId: contextMsg.txId,
                    senderAddress: myAddress,
                    receiverAddress: contactAddress,
                    content: content,
                    timestamp: Date(timeIntervalSince1970: TimeInterval((contextMsg.blockTime ?? 0) / 1000)),
                    blockTime: contextMsg.blockTime ?? 0,
                    acceptingBlock: contextMsg.acceptingBlock,
                    isOutgoing: true,
                    messageType: msgType
                )

                // A wallet switch may have happened during the fetch await above; don't append
                // this wallet's history to the now-active wallet's conversation list.
                guard isActiveWallet(myAddress) else { return false }
                addMessageToConversation(message, contactAddress: contactAddress)
                if let blockTime = contextMsg.blockTime, blockTime > lastPollTime {
                    updateLastPollTime(blockTime)
                }
            }
        }
        return contactSuccess
    }

    func fetchContextualMessagesForActive(
        contactAddress: String,
        myAddress: String,
        privateKey: Data?,
        fallbackSince: UInt64,
        nowMs: UInt64,
        forceExactBlockTime: Bool = false
    ) async -> Bool {
        // Don't fetch/store this wallet's conversation history if it's no longer the active wallet.
        guard isActiveWallet(myAddress) else { return false }
        if contactsManager.isAddressDeleted(contactAddress) {
            return true
        }
        beginChatFetch(contactAddress)
        var contactSuccess = true
        defer { endChatFetch(contactAddress, success: contactSuccess) }
        // Incoming from contact (use routing state aliases + legacy fallback)
        let inAliases = incomingAliases(for: contactAddress)
        if !inAliases.isEmpty {
            for alias in inAliases {
                let syncObjectKey = contextualSyncObjectKey(
                    direction: "in",
                    queryAddress: contactAddress,
                    alias: alias,
                    contactAddress: contactAddress
                )
                // Old-style (pre-deterministic) aliases ride the slow lane - see `shouldPollAlias`.
                guard forceExactBlockTime || shouldPollAlias(alias, direction: "in", contactAddress: contactAddress, syncObjectKey: syncObjectKey, nowMs: nowMs) else { continue }
                let startBlockTime: UInt64
                if forceExactBlockTime {
                    startBlockTime = fallbackSince
                } else {
                    startBlockTime = syncStartBlockTime(
                        for: syncObjectKey,
                        fallbackBlockTime: fallbackSince,
                        nowMs: nowMs
                    )
                }
                let effectiveSince = forceExactBlockTime ? startBlockTime : applyMessageRetention(to: startBlockTime)
                let fetchKey = contextualFetchKey(address: contactAddress, alias: alias, limit: 50, since: effectiveSince)
                guard beginContextualFetch(fetchKey) else {
                    AppLog.log("[ChatService] Contextual fetch in-flight, skipping active incoming %@",
                          String(contactAddress.suffix(10)))
                    continue
                }
                defer { endContextualFetch(fetchKey) }
                guard let messages = await retryUntilSuccess(
                    label: "fetch incoming contextual messages (active) from \(contactAddress.suffix(10))",
                    maxAttempts: Self.syncPhaseMaxRetryAttempts,
                    operation: { [apiClient] in
                        try await apiClient.getContextualMessagesBySender(
                            address: contactAddress,
                            alias: alias,
                            limit: 50,
                            blockTime: effectiveSince
                        )
                    }
            ) else {
                contactSuccess = false
                continue  // Skip this alias for this cycle; still try the remaining aliases.
                }
                if !forceExactBlockTime {
                    advanceSyncCursor(for: syncObjectKey, maxBlockTime: messages.compactMap { $0.blockTime }.max())
                    noteAliasPolled(syncObjectKey: syncObjectKey, nowMs: nowMs)
                }

                if !messages.isEmpty {
                    markChatFetchLoading(contactAddress)
                }
                for contextMsg in messages {
                    var content = "[Encrypted message]"
                    if let privKey = privateKey {
                        // Decrypt on background thread to avoid blocking UI
                        if let decrypted = await decryptContextualMessage(contextMsg.messagePayload, privateKey: privKey) {
                            content = decrypted
                        }
                    }

                    let message = ChatMessage(
                        txId: contextMsg.txId,
                        senderAddress: contextMsg.sender,
                        receiverAddress: myAddress,
                        content: content,
                        timestamp: Date(timeIntervalSince1970: TimeInterval((contextMsg.blockTime ?? 0) / 1000)),
                        blockTime: contextMsg.blockTime ?? 0,
                        acceptingBlock: contextMsg.acceptingBlock,
                        // Self-chat: a note you sent to yourself is outgoing on every device.
                        isOutgoing: contactAddress == myAddress,
                        messageType: .contextual
                    )

                    // A wallet switch may have happened during the fetch and decrypt awaits above;
                    // don't append this wallet's history to the now-active wallet's list.
                    guard isActiveWallet(myAddress) else { return false }
                    // shown now, its sender checked afterwards (audit 2026-12-10-7)
                    if addMessageToConversation(message, contactAddress: contactAddress) {
                        noteUnverifiedSender(message, contact: contactAddress, myAddress: myAddress)
                    }

                    // Capability detection: if message arrived on deterministic alias, mark peer
                    if let state = routingStates[contactAddress], alias == state.deterministicMyAlias {
                        if !state.peerSupportsDeterministic {
                            routingStates[contactAddress]?.peerSupportsDeterministic = true
                        }
                        routingStates[contactAddress]?.lastDeterministicIncomingAtMs = contextMsg.blockTime
                    }

                    if let blockTime = contextMsg.blockTime, blockTime > lastPollTime {
                        updateLastPollTime(blockTime)
                    }
                }
            }
        }

        // Outgoing from us (use routing state aliases + legacy fallback). Skipped for self-chat —
        // the incoming scan above already returns self→self notes with real content marked
        // outgoing, so the outgoing scan would only race in a hiding placeholder.
        let outAliases = contactAddress == myAddress ? [] : outgoingFetchAliases(for: contactAddress)
        if !outAliases.isEmpty {
            for ourAlias in outAliases {
                let syncObjectKey = contextualSyncObjectKey(
                    direction: "out",
                    queryAddress: myAddress,
                    alias: ourAlias,
                    contactAddress: contactAddress
                )
                // Old-style (pre-deterministic) aliases ride the slow lane - see `shouldPollAlias`.
                guard forceExactBlockTime || shouldPollAlias(ourAlias, direction: "out", contactAddress: contactAddress, syncObjectKey: syncObjectKey, nowMs: nowMs) else { continue }
                let startBlockTime: UInt64
                if forceExactBlockTime {
                    startBlockTime = fallbackSince
                } else {
                    startBlockTime = syncStartBlockTime(
                        for: syncObjectKey,
                        fallbackBlockTime: fallbackSince,
                        nowMs: nowMs
                    )
                }
                let effectiveSince = forceExactBlockTime ? startBlockTime : applyMessageRetention(to: startBlockTime)
                let fetchKey = contextualFetchKey(address: myAddress, alias: ourAlias, limit: 50, since: effectiveSince)
                guard beginContextualFetch(fetchKey) else {
                    AppLog.log("[ChatService] Contextual fetch in-flight, skipping active outgoing %@",
                          String(contactAddress.suffix(10)))
                    continue
                }
                defer { endContextualFetch(fetchKey) }
                guard let messages = await retryUntilSuccess(
                    label: "fetch outgoing contextual messages (active) to \(contactAddress.suffix(10))",
                    maxAttempts: Self.syncPhaseMaxRetryAttempts,
                    operation: { [apiClient] in
                        try await apiClient.getContextualMessagesBySender(
                            address: myAddress,
                            alias: ourAlias,
                            limit: 50,
                            blockTime: effectiveSince
                        )
                    }
            ) else {
                contactSuccess = false
                continue  // Skip this alias for this cycle; still try the remaining aliases.
                }
                if !forceExactBlockTime {
                    advanceSyncCursor(for: syncObjectKey, maxBlockTime: messages.compactMap { $0.blockTime }.max())
                    noteAliasPolled(syncObjectKey: syncObjectKey, nowMs: nowMs)
                }

                if !messages.isEmpty {
                    markChatFetchLoading(contactAddress)
                }
                let sortedMessages = messages.sorted {
                    let lhsTime = $0.blockTime ?? 0
                    let rhsTime = $1.blockTime ?? 0
                    if lhsTime == rhsTime {
                        return $0.txId < $1.txId
                    }
                    return lhsTime < rhsTime
                }

                for contextMsg in sortedMessages {
                    // handled already, before any decrypt (audit 2026-12-10 H2)
                    if isHandledSideTx(contextMsg.txId) { continue }
                    let existingMessage = await findLocalMessage(txId: contextMsg.txId)
                    // Same by-alias attribution, same guard - see the sibling loop in
                    // `fetchOutgoingContextualMessages` for why an ambiguous alias must not
                    // produce a placeholder in a conversation it may not belong to.
                    if existingMessage == nil,
                       outgoingAliasBelongsToAnotherContact(ourAlias, excluding: contactAddress) {
                        AppLog.log("[ChatService] Outgoing %@: alias %@… is registered to more than one contact - not attributing to %@",
                              String(contextMsg.txId.prefix(12)), String(ourAlias.prefix(4)), String(contactAddress.suffix(10)))
                        continue
                    }
                    // Same as the sibling loop in `fetchOutgoingContextualMessages`.
                    let held = existingMessage.flatMap { $0.isHiddenPlaceholder ? nil : $0 }
                    let recovered = held == nil
                        ? await decryptSentMessage(contextMsg.messagePayload, contactAddress: contactAddress, privateKey: privateKey)
                        : nil
                    let content = held?.content ?? recovered ?? ChatMessage.sentViaOtherDevicePlaceholder

                    let message = ChatMessage(
                        txId: contextMsg.txId,
                        senderAddress: myAddress,
                        receiverAddress: contactAddress,
                        content: content,
                        timestamp: Date(timeIntervalSince1970: TimeInterval((contextMsg.blockTime ?? 0) / 1000)),
                        blockTime: contextMsg.blockTime ?? 0,
                        acceptingBlock: contextMsg.acceptingBlock,
                        isOutgoing: true,
                        messageType: held?.messageType ?? messageType(for: content)
                    )

                    // A wallet switch may have happened during the fetch and decrypt awaits above;
                    // don't append this wallet's history to the now-active wallet's list.
                    guard isActiveWallet(myAddress) else { return false }
                    addMessageToConversation(message, contactAddress: contactAddress)
                    if let blockTime = contextMsg.blockTime, blockTime > lastPollTime {
                        updateLastPollTime(blockTime)
                    }
                }
            }
        }

        return contactSuccess
    }

    /// Fetch contextual messages from a specific contact (triggered by UTXO notification)
    /// Returns true if any new messages were added.
    /// `reorgRewindMs`: high-frequency live-tail callers (open-chat poll, foreground sweep)
    /// pass `liveTailReorgBufferMs` to avoid re-downloading a 10-minute window every few
    /// seconds; catch-up/notification callers omit it for the full reorg buffer.
    @discardableResult
    func fetchContextualMessagesFromContact(contactAddress: String, myAddress: String, privateKey: Data, reorgRewindMs: UInt64? = nil) async -> ContactFetchResult {
        // Get incoming aliases for this contact (deterministic + legacy)
        let aliases = incomingAliases(for: contactAddress)
        guard !aliases.isEmpty else {
            AppLog.log("[ChatService] No alias for contact %@, cannot fetch contextual messages", String(contactAddress.suffix(10)))
            return .success(added: false)
        }
        let nowMs = currentTimeMs()
        let fallbackSince = lastPollTime > syncReorgBufferMs ? lastPollTime - syncReorgBufferMs : lastPollTime

        var newMessagesAdded = false

        do {
            for alias in aliases {
                let syncObjectKey = contextualSyncObjectKey(
                    direction: "in",
                    queryAddress: contactAddress,
                    alias: alias,
                    contactAddress: contactAddress
                )
                // Old-style (pre-deterministic) aliases ride the slow lane - see `shouldPollAlias`.
                guard shouldPollAlias(alias, direction: "in", contactAddress: contactAddress, syncObjectKey: syncObjectKey, nowMs: nowMs) else { continue }
                let startBlockTime = syncStartBlockTime(
                    for: syncObjectKey,
                    fallbackBlockTime: fallbackSince,
                    nowMs: nowMs,
                    rewindMs: reorgRewindMs
                )
                let effectiveSince = applyMessageRetention(to: startBlockTime)
                let fetchKey = contextualFetchKey(address: contactAddress, alias: alias, limit: 10, since: effectiveSince)
                guard beginContextualFetch(fetchKey) else {
                    AppLog.log("[ChatService] Contextual fetch in-flight, skipping contact %@",
                          String(contactAddress.suffix(10)))
                    continue
                }
                defer { endContextualFetch(fetchKey) }

                // Fetch recent messages from this contact
                let messages = try await apiClient.getContextualMessagesBySender(
                    address: contactAddress,
                    alias: alias,
                    limit: 10,  // Only fetch recent messages
                    blockTime: effectiveSince
                )
                advanceSyncCursor(for: syncObjectKey, maxBlockTime: messages.compactMap { $0.blockTime }.max())
                noteAliasPolled(syncObjectKey: syncObjectKey, nowMs: nowMs)

                if !messages.isEmpty {
                    markChatFetchLoading(contactAddress)
                }
                for contextMsg in messages {
                    // An edit, reaction or notice handled already, before any decrypt (audit 2026-12-10 H2)
                    if isHandledSideTx(contextMsg.txId) { continue }
                    // Skip if already have this message
                    if await findLocalMessage(txId: contextMsg.txId, inConversationWith: contactAddress) != nil {
                        continue
                    }

                    var content = "[Encrypted message]"
                    if let decrypted = await decryptContextualMessage(contextMsg.messagePayload, privateKey: privateKey) {
                        content = decrypted
                    }

                    let message = ChatMessage(
                        txId: contextMsg.txId,
                        senderAddress: contextMsg.sender,
                        receiverAddress: myAddress,
                        content: content,
                        timestamp: Date(timeIntervalSince1970: TimeInterval((contextMsg.blockTime ?? 0) / 1000)),
                        blockTime: contextMsg.blockTime ?? 0,
                        acceptingBlock: contextMsg.acceptingBlock,
                        // Self-chat: a message you sent to yourself is outgoing on every device.
                        isOutgoing: contactAddress == myAddress,
                        messageType: .contextual
                    )

                    // A wallet switch may have happened during the fetch and decrypt awaits above.
                    guard isActiveWallet(myAddress) else { return .success(added: false) }
                    // only a row that went in counts (audit 2026-12-10 H2); shown now, its sender
                    // checked afterwards (audit 2026-12-10-7)
                    if addMessageToConversation(message, contactAddress: contactAddress) {
                        newMessagesAdded = true
                        noteUnverifiedSender(message, contact: contactAddress, myAddress: myAddress)
                    }

                    // Capability detection
                    if let state = routingStates[contactAddress], alias == state.deterministicMyAlias {
                        if !state.peerSupportsDeterministic {
                            routingStates[contactAddress]?.peerSupportsDeterministic = true
                        }
                        routingStates[contactAddress]?.lastDeterministicIncomingAtMs = contextMsg.blockTime
                    }

                    if let blockTime = contextMsg.blockTime, blockTime > lastPollTime {
                        updateLastPollTime(blockTime)
                    }
                }
            }

            if newMessagesAdded {
                saveMessages()
                AppLog.log("[ChatService] New contextual messages added from contact %@", String(contactAddress.suffix(10)))
            }

            return .success(added: newMessagesAdded)

        } catch {
            AppLog.log("[ChatService] Failed to fetch contextual messages from contact %@: %@",
                  String(contactAddress.suffix(10)), error.localizedDescription)
            return .failure
        }
    }

    func contextualFetchKey(address: String, alias: String, limit: Int, since: UInt64) -> String {
        "\(address)|\(alias)|\(limit)|\(since)"
    }

    func beginContextualFetch(_ key: String) -> Bool {
        if contextualFetchInFlight.contains(key) {
            return false
        }
        contextualFetchInFlight.insert(key)
        return true
    }

    func endContextualFetch(_ key: String) {
        contextualFetchInFlight.remove(key)
    }

    func processPayments(
        _ payments: [PaymentResponse],
        isOutgoing: Bool,
        myAddress: String,
        privateKey: Data? = nil,
        deliveryStatus: ChatMessage.DeliveryStatus = .sent
    ) async {
        let direction = isOutgoing ? "outgoing" : "incoming"
        AppLog.log("[ChatService] === PROCESSING %d %@ PAYMENTS ===", payments.count, direction)

        var needsFullSync = false

        for payment in payments {
            // Stop if the user switched/imported a different wallet mid-loop - the remaining
            // payments belong to `myAddress`, not the now-active wallet. See isActiveWallet.
            guard isActiveWallet(myAddress) else { return }
            if isSuppressedPaymentTxId(payment.txId) {
                let normalizedTxId = payment.txId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                _ = removeSuppressedPaymentMessages(txIds: [normalizedTxId])
                continue
            }

            if !isOutgoing, let amount = payment.amount, amount > 0 {
                incomingResolutionAmountHints[payment.txId] = amount
            }

            // Determine contact address
            var contactAddress: String
            if isOutgoing {
                contactAddress = payment.receiver
            } else {
                // For incoming payments, sender might need resolution
                if payment.sender == "pending_resolution" || payment.sender.isEmpty || !isValidKaspaAddress(payment.sender) {
                    // Try one more resolution attempt (in case API is now available)
                    if let resolved = await resolveSenderAddress(
                        sender: "",
                        txId: payment.txId,
                        receiver: myAddress
                    ) {
                        contactAddress = resolved
                        AppLog.log("%@", "[ChatService] Resolved sender for \(payment.txId.prefix(16))...: \(contactAddress.suffix(10))")
                    } else {
                        // Still couldn't resolve - try to get any input address from the transaction
                        // as a temporary solution, then schedule full sync for proper resolution
                        if let tempSender = await fetchAnyInputAddress(txId: payment.txId, excludeAddress: myAddress) {
                            contactAddress = tempSender
                            AppLog.log("[ChatService] Using temporary sender for %@: %@", String(payment.txId.prefix(16)), String(tempSender.suffix(20)))
                            needsFullSync = true
                        } else {
                            AppLog.log("[ChatService] Sender completely unresolved for %@, scheduling full sync", String(payment.txId.prefix(16)))
                            needsFullSync = true
                            continue
                        }
                    }
                } else {
                    contactAddress = payment.sender
                }
            }

            // Skip if we couldn't determine the contact address
            AppLog.log("[ChatService] Payment %@ - contactAddress: %@, myAddress: %@, match: %d",
                  String(payment.txId.prefix(16)),
                  String(contactAddress.suffix(20)),
                  String(myAddress.suffix(20)),
                  contactAddress == myAddress ? 1 : 0)

            if !isOutgoing, let existing = await findLocalMessage(txId: payment.txId) {
                if existing.isOutgoing, Self.nodeOnlyConfirmedTxIds.contains(payment.txId.lowercased()) {
                    // no signature was checked for this one: it may never replace a message we
                    // sent (IOS-096)
                    AppLog.log("[ChatService] Keeping our message %@ - a node-only confirmation can't replace it",
                          String(payment.txId.prefix(16)))
                    continue
                }
                if existing.isOutgoing {
                    // Don't replace a promoted outgoing payment with an incoming classification
                    // from an async resolve - the outgoing classification is authoritative
                    if existing.messageType == .payment && existing.deliveryStatus != .pending {
                        AppLog.log("[ChatService] Skipping incoming reclassification for %@ - already promoted as outgoing payment",
                              String(payment.txId.prefix(16)))
                        continue
                    }
                    AppLog.log("[ChatService] Replacing outgoing message for %@ with incoming payment",
                          String(payment.txId.prefix(16)))
                    removeMessage(txId: payment.txId)
                } else if isNoticeBubble(payment.txId) {
                    // filed by a payment_notice in its sender's chat: only that notice's own chain
                    // check may confirm it, never this generic path (IOS-083)
                    continue
                } else {
                    let shouldPromoteStatus = deliveryStatus.priority > existing.deliveryStatus.priority
                    let shouldKeepPending = incomingResolutionPendingTxIds.contains(payment.txId) && deliveryStatus == .sent
                    // the chain's time over the phone's (audit 2026-12-10-3 L2)
                    adoptChainBlockTime(txId: payment.txId, blockTime: payment.blockTime ?? 0, acceptingBlock: payment.acceptingBlock)
                    if shouldPromoteStatus && !shouldKeepPending {
                        if updateIncomingPaymentStatus(txId: payment.txId, deliveryStatus: deliveryStatus, content: paymentContent(payment, isOutgoing: isOutgoing)) {
                            saveMessages()
                        }
                        if deliveryStatus == .sent {
                            clearIncomingResolutionTracking(txId: payment.txId)
                        } else if deliveryStatus == .warning {
                            incomingResolutionWarningTxIds.insert(payment.txId)
                        }
                        continue
                    }
                    // Incoming already present.
                    continue
                }
            }

            if contactAddress.isEmpty || contactAddress == myAddress {
                AppLog.log("[ChatService] Skipping payment %@ - self-address detected", String(payment.txId.prefix(16)))
                continue
            }

            // Skip if this transaction already exists as a handshake message
            if let existingMsg = await findLocalMessage(txId: payment.txId), existingMsg.messageType == .handshake {
                AppLog.log("[ChatService] Skipping payment %@ - already exists as handshake", String(payment.txId.prefix(16)))
                continue
            }

            // Check if this payment is actually a handshake (REST API payload detection)
            if let payload = payment.messagePayload, !payload.isEmpty, isHandshakePayload(payload) {
                AppLog.log("[ChatService] Payment %@ has handshake payload - processing as handshake", String(payment.txId.prefix(16)))
                var handshakeContent = "[Handshake]"
                if !isOutgoing, let privKey = privateKey {
                    // For incoming handshakes, decrypt to extract alias
                    if let decrypted = await decryptHandshakePayload(payload, privateKey: privKey) {
                        // same rule across an account switch as the handshake path above
                        guard isActiveWallet(myAddress) else { return }
                        handshakeContent = decrypted.isResponse == true
                            ? "[Request accepted]"
                            : "[Request to communicate]"
                        if let alias = decrypted.alias {
                            addConversationAlias(alias, for: contactAddress, blockTime: payment.blockTime)
                            AppLog.log("[ChatService] Extracted alias %@… from payment-handshake by %@", String(alias.prefix(4)), String(contactAddress.suffix(10)))
                        } else {
                            AppLog.log("[ChatService] Received deterministic (alias-less) payment-handshake from %@", String(contactAddress.suffix(10)))
                        }
                        if let convId = decrypted.conversationId {
                            conversationIds[contactAddress] = convId
                        }
                    }
                } else {
                    handshakeContent = "[Handshake sent]"
                }
                let handshakeMsg = ChatMessage(
                    txId: payment.txId,
                    senderAddress: isOutgoing ? payment.sender : contactAddress,
                    receiverAddress: payment.receiver,
                    content: handshakeContent,
                    timestamp: Date(timeIntervalSince1970: TimeInterval((payment.blockTime ?? 0) / 1000)),
                    blockTime: payment.blockTime ?? 0,
                    acceptingBlock: payment.acceptingBlock,
                    isOutgoing: isOutgoing,
                    messageType: .handshake
                )
                addMessageToConversation(handshakeMsg, contactAddress: contactAddress)
                if let blockTime = payment.blockTime, blockTime > lastPollTime {
                    updateLastPollTime(blockTime)
                }
                continue
            }

            if let payload = payment.messagePayload, !payload.isEmpty {
                if isContextualPayload(payload) {
                    AppLog.log("[ChatService] Payment %@ has contextual payload - skipping as payment", String(payment.txId.prefix(16)))
                    if let privateKey,
                       shouldAttemptSelfStashDecryption(payloadHex: payload, contactAddress: contactAddress),
                       let decrypted = await decryptContextualMessageFromRawPayload(payload, privateKey: privateKey) {
                        let message = ChatMessage(
                            txId: payment.txId,
                            senderAddress: isOutgoing ? payment.sender : contactAddress,
                            receiverAddress: payment.receiver,
                            content: decrypted,
                            timestamp: Date(timeIntervalSince1970: TimeInterval((payment.blockTime ?? 0) / 1000)),
                            blockTime: payment.blockTime ?? 0,
                            acceptingBlock: payment.acceptingBlock,
                            isOutgoing: isOutgoing,
                            messageType: messageType(for: decrypted)
                        )
                        addMessageToConversation(message, contactAddress: contactAddress)
                        if let blockTime = payment.blockTime, blockTime > lastPollTime {
                            updateLastPollTime(blockTime)
                        }
                    }
                    continue
                }

                if isSelfStashPayload(payload) {
                    AppLog.log("[ChatService] Payment %@ has self-stash payload - skipping", String(payment.txId.prefix(16)))
                    continue
                }
            }

            // Decode payment message
            var content = paymentContent(payment, isOutgoing: isOutgoing)
            // A payment sent from another device: its memo is sealed to the recipient, and the
            // seed reads it back.
            if isOutgoing, Self.isPaymentRawPayload(payment.messagePayload ?? ""),
               let sent = await decryptSentPayment(
                   payment.messagePayload,
                   contactAddress: payment.receiver,
                   privateKey: privateKey ?? WalletManager.shared.getPrivateKey()
               ),
               let json = try? JSONEncoder().encode(sent) {
                content = paymentContent(
                    PaymentResponse(
                        txId: payment.txId,
                        sender: payment.sender,
                        receiver: payment.receiver,
                        amount: payment.amount,
                        message: payment.message,
                        blockTime: payment.blockTime,
                        acceptingBlock: payment.acceptingBlock,
                        acceptingDaaScore: payment.acceptingDaaScore,
                        messagePayload: json.hexString
                    ),
                    isOutgoing: true
                )
            }

            // Moving your own money between your own addresses is not a conversation, in
            // either direction. Sending from the chatting address to one of your own spending
            // addresses used to open a 1:1 chat with that address - a chat with yourself, named
            // after a string you never chose to talk to. Wallet history and Manage Addresses
            // still show the move; only the chat list is spared it.
            //
            // Checked before the contact lookup, because an own address CAN also be a saved
            // contact (someone adds their own second address to try the app) and it is still
            // not a conversation.
            // (The memoized set also holds the chatting address; the self-chat - counterparty
            // IS the chatting address - keeps its own handling below, exactly as before.)
            let moveTarget = contactAddress.lowercased()
            if moveTarget != myAddress.lowercased(), WalletManager.shared.ownAddressSetLowercased().contains(moveTarget) {
                AppLog.log("[ChatService] Skipping payment %@ - internal move within own wallet", String(payment.txId.prefix(16)))
                continue
            }

            // A plain KAS payment from an address we have NO contact for must not open a
            // chat with the stranger. Genuinely unknown senders collect in the SELF-chat (the
            // conversation with our own chatting address) with the sender noted in the
            // bubble. Wallet history and notifications are unaffected. Outgoing payments to a
            // stranger's address keep creating destination chats - you chose that address.
            //
            // A CHAT payment (one carrying a KaChat payment payload) is different: the sender
            // paid us from a chat with us, so it opens their own chat - a Message Request until
            // accepted - and from then on their messages are fetched like anyone else's.
            var conversationAddress = contactAddress
            // the payload arrives hex-encoded, or (some indexer rows) with its text root intact
            let rawPayload = payment.messagePayload ?? ""
            // a tip either way (one sent from another device too): filed, so it goes to Your Address
            noteTipReceived(txId: payment.txId, payload: rawPayload)
            let isChatPayment = Self.isPaymentRawPayload(rawPayload)
                || ["kchat:1:pay:", "ciph_msg:1:pay:", "ciph_msg:pay:", Self.tipPrefix].contains { rawPayload.hasPrefix($0) }
            if !isOutgoing, !isChatPayment, contactsManager.getContact(byAddress: contactAddress) == nil {
                conversationAddress = myAddress
                content = "\(content)\n\(AppLocalization.string("From:")) \(contactAddress)"
            }

            // Use resolved sender for incoming payments
            let resolvedSender = isOutgoing ? payment.sender : contactAddress

            if isOutgoing,
               updateOutgoingPendingMessageIfMatch(
                contactAddress: contactAddress,
                newTxId: payment.txId,
                content: content,
                messageType: .payment,
                copyTimeMs: payment.blockTime
               ) {
                saveMessages()
                if let blockTime = payment.blockTime, blockTime > lastPollTime {
                    updateLastPollTime(blockTime)
                }
                continue
            }

            let message = ChatMessage(
                txId: payment.txId,
                senderAddress: resolvedSender,
                receiverAddress: payment.receiver,
                content: content,
                timestamp: Date(timeIntervalSince1970: TimeInterval((payment.blockTime ?? 0) / 1000)),
                blockTime: payment.blockTime ?? 0,
                acceptingBlock: payment.acceptingBlock,
                isOutgoing: isOutgoing,
                messageType: .payment,
                deliveryStatus: deliveryStatus
            )

            addMessageToConversation(message, contactAddress: conversationAddress)

            if !isOutgoing {
                if deliveryStatus == .sent {
                    clearIncomingResolutionTracking(txId: payment.txId)
                } else if deliveryStatus == .warning {
                    incomingResolutionWarningTxIds.insert(payment.txId)
                } else if deliveryStatus == .pending {
                    incomingResolutionPendingTxIds.insert(payment.txId)
                }
            }

            // Update last poll time
            if let blockTime = payment.blockTime, blockTime > lastPollTime {
                updateLastPollTime(blockTime)
            }
        }

        // Trigger full sync if we have unresolved senders
        if needsFullSync {
            AppLog.log("[ChatService] Triggering full sync to resolve pending senders...")
            requestPaymentCatchUp(lookBackMs: 10 * 60 * 1000)
            Task { @MainActor in
                // Small delay before full sync to let API propagate
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await self.fetchNewMessages(forActiveOnly: nil)  // nil triggers full fetch
            }
        }
    }

    /// Find a locally stored message by transaction ID. `async` because the store fallback must
    /// NOT block the main thread - `ChatService` is `@MainActor` and this fires once per UTXO in a
    /// notification burst; a synchronous Core Data fetch here froze the app during initial sync
    /// (see `MessageStore.fetchMessage`). The in-memory scan below is the fast path and stays
    /// synchronous; only a miss awaits the background-context fetch.
    /// `inConversationWith`: the chat the message most likely belongs to, looked in first. The
    /// open chat's 2 s poll gets its recent messages back on every pass (the 90 s rewind), and
    /// each of them scanned every chat's history from the oldest message (audit 2026-11-27 C9).
    /// Searched newest first: what comes back is recent. A txid is in one chat at most
    /// (`addMessageToConversation` dedupes on it), so the order doesn't change the answer.
    func findLocalMessage(txId: String, inConversationWith contactAddress: String? = nil) async -> ChatMessage? {
        if let contactAddress,
           let conversation = conversations.first(where: { $0.contact.address == contactAddress }),
           let message = conversation.messages.last(where: { $0.txId == txId }) {
            return message
        }
        for conversation in conversations where conversation.contact.address != contactAddress {
            if let message = conversation.messages.last(where: { $0.txId == txId }) {
                return message
            }
        }
        guard let key = messageEncryptionKey() else { return nil }
        return await messageStore.fetchMessage(txId: txId, decryptionKey: key)
    }

    /// The message a reply in `contactAddress`'s chat points at, from memory only (cheap enough
    /// for a view's body): that chat's loaded messages, then what `loadStoredOriginal` already read.
    /// Nil means "original not loaded": the quote then shows no name, never the envelope's claim
    /// (audit 2026-12-10-3 M2).
    /// A hidden placeholder (sent from another device, unreadable) counts as not loaded; callers
    /// show a payment with `readableContent` (audit 2026-12-10-4 M6).
    func storedOriginal(replyToId: String, contactAddress: String) -> ChatMessage? {
        guard !replyToId.isEmpty else { return nil }
        if let conversation = conversations.first(where: { $0.contact.address == contactAddress }),
           let message = conversation.messages.last(where: { $0.txId == replyToId }) {
            return message.isHiddenPlaceholder ? nil : message
        }
        return storedOriginalMemo[storedOriginalKey(replyToId: replyToId, contactAddress: contactAddress)]
    }

    /// `storedOriginal`, then the store; a row from another chat doesn't count. Remembered for the
    /// next sync read (audit 2026-12-10-3 M2).
    @discardableResult
    func loadStoredOriginal(replyToId: String, contactAddress: String) async -> ChatMessage? {
        if let found = storedOriginal(replyToId: replyToId, contactAddress: contactAddress) { return found }
        guard !replyToId.hasPrefix("pending_"), let key = messageEncryptionKey() else { return nil }
        let memoKey = storedOriginalKey(replyToId: replyToId, contactAddress: contactAddress)
        guard let message = await messageStore.fetchMessage(txId: replyToId, decryptionKey: key),
              message.senderAddress.lowercased() == contactAddress.lowercased()
                || message.receiverAddress.lowercased() == contactAddress.lowercased(),
              !message.isHiddenPlaceholder else { return nil }
        // the account may have changed while the store was read (audit 2026-12-10-4 L1)
        guard storedOriginalKey(replyToId: replyToId, contactAddress: contactAddress) == memoKey else { return nil }
        if storedOriginalMemo.count >= 500 { storedOriginalMemo.removeAll(keepingCapacity: true) }
        storedOriginalMemo[memoKey] = message
        return message
    }

    private func storedOriginalKey(replyToId: String, contactAddress: String) -> String {
        "\(WalletManager.shared.currentWallet?.publicAddress ?? "")|\(contactAddress)|\(replyToId)"
    }

    /// Stores or removes a reaction once its chat is known (audit 2026-12-10-3 L3).
    func applyIncomingReaction(_ reaction: MessageReactionContent, message: ChatMessage, reactorAddress: String, contactAddress: String) {
        if reaction.action == "add" {
            // its own time, so applying it again changes nothing (audit 2026-12-10 H2)
            let reactedAt = message.blockTime > 0 ? Int64(clamping: message.blockTime) : Int64(Date().timeIntervalSince1970 * 1000)
            applyLocalReaction(targetTxId: reaction.targetTxId, reactorAddress: reactorAddress, emoji: reaction.emoji,
                               blockTime: reactedAt)
            if let key = messageEncryptionKey() {
                messageStore.upsertReaction(
                    targetTxId: reaction.targetTxId, reactorAddress: reactorAddress, contactAddress: contactAddress,
                    emoji: reaction.emoji, reactionTxId: message.txId, blockTime: Int64(clamping: message.blockTime), encryptionKey: key
                )
                noteHandledSideTx(message.txId)
            }
        } else {
            removeLocalReaction(targetTxId: reaction.targetTxId, reactorAddress: reactorAddress)
            messageStore.removeReaction(targetTxId: reaction.targetTxId, reactorAddress: reactorAddress)
            noteHandledSideTx(message.txId)
        }
    }

    func hasLocalMessage(txId: String) async -> Bool {
        return await findLocalMessage(txId: txId) != nil
    }

    /// True if `txId` is a reaction's own transaction, not a real message - see
    /// `MessageStore.isReactionTransaction`'s doc comment for why this must be checked before
    /// ever falling back to the "📤 Sent via another device" placeholder for an outgoing tx this
    /// device has no local content for for: a reaction will never get real message content to
    /// replace that placeholder with, since it was never meant to be a message at all.
    func isKnownReaction(txId: String) async -> Bool {
        await messageStore.isReactionTransaction(txId: txId)
    }

    func addOutgoingMessageFromPush(
        txId: String,
        sender: String,
        payload: String?,
        timestamp: Int64
    ) async -> Bool {
        guard let privateKey = WalletManager.shared.getPrivateKey() else {
            AppLog.log("[ChatService] Outgoing push: missing private key")
            return false
        }
        let owner = WalletManager.shared.currentWallet?.publicAddress

        // A reaction's own transaction never gets a CDMessage row (see isKnownReaction's doc
        // comment) - nothing below this point could ever resolve real "message" content for it,
        // so treat it as already handled rather than falling through to the placeholder.
        if await isKnownReaction(txId: txId) {
            AppLog.log("[ChatService] Outgoing push is a reaction, not a message: %@", txId)
            return true
        }

        // Check if message already exists with content (not placeholder)
        if let existingMsg = await findLocalMessage(txId: txId),
           !existingMsg.isSentPlaceholder {
            AppLog.log("[ChatService] Outgoing push already exists with content: %@", txId)
            return true
        }

        // An outgoing message from another device: the on-chain payload is encrypted for the
        // recipient, so this device can only decrypt it when it happens to hold that ability
        // (some message types). Otherwise a placeholder keeps the message's place until the
        // chat archive import delivers the text.
        AppLog.log("[ChatService] Outgoing push from other device: %@ - trying payload decrypt", txId)

        let rawPayload = await resolveRawPayloadForTx(txId: txId, payloadHint: payload)
        guard let rawPayload else {
            AppLog.log("[ChatService] Outgoing push: failed to resolve raw payload for %@", txId)
            return false
        }

        guard let payloadString = Self.hexStringToData(rawPayload)
            .flatMap({ String(data: $0, encoding: .utf8) }) else {
            AppLog.log("[ChatService] Outgoing push: invalid raw payload for %@", txId)
            return false
        }

        guard let alias = Self.extractContextualAlias(fromRawPayloadString: payloadString) else {
            AppLog.log("[ChatService] Outgoing push: alias not found for %@", txId)
            return false
        }

        guard let contactAddress = contactAddressForOutgoingAlias(alias) else {
            AppLog.log("[ChatService] Outgoing push: no contact for alias %@… (tx=%@)", String(alias.prefix(4)), txId)
            return false
        }

        // Sealed to the contact, so the seed reads it back; a note to yourself opens the usual way.
        var sentContent = await decryptSentMessage(rawPayload, contactAddress: contactAddress, privateKey: privateKey)
        if sentContent == nil {
            sentContent = await decryptContextualMessageFromRawPayload(rawPayload, privateKey: privateKey)
        }
        // A wallet switch during the awaits above: this push was for the account signed out of.
        guard let owner, isActiveWallet(owner) else { return true }
        guard let decrypted = sentContent else {
            AppLog.log("[ChatService] Outgoing push: decrypt failed for %@ - content arrives with the next archive restore", txId)
            // Create placeholder message - the archive restore delivers the actual content
            let placeholderMessage = ChatMessage(
                txId: txId,
                senderAddress: sender,
                receiverAddress: contactAddress,
                content: ChatMessage.sentViaOtherDevicePlaceholder,
                timestamp: Date(timeIntervalSince1970: TimeInterval(timestamp) / 1000),
                blockTime: UInt64(clamping: timestamp),
                acceptingBlock: nil,
                isOutgoing: true,
                messageType: .contextual
            )
            addMessageToConversation(placeholderMessage, contactAddress: contactAddress)
            saveMessages()
            return true  // Return true since we created a placeholder
        }

        let msgType = messageType(for: decrypted)
        if updateOutgoingPendingMessageIfMatch(
            contactAddress: contactAddress,
            newTxId: txId,
            content: decrypted,
            messageType: msgType,
            copyTimeMs: timestamp > 0 ? UInt64(clamping: timestamp) : nil
        ) {
            saveMessages()
            AppLog.log("[ChatService] Outgoing push updated pending message: %@ to %@", txId, String(contactAddress.suffix(10)))
            return true
        }

        let message = ChatMessage(
            txId: txId,
            senderAddress: sender,
            receiverAddress: contactAddress,
            content: decrypted,
            timestamp: Date(timeIntervalSince1970: TimeInterval(timestamp) / 1000),
            blockTime: UInt64(clamping: timestamp),
            acceptingBlock: nil,
            isOutgoing: true,
            messageType: msgType
        )

        addMessageToConversation(message, contactAddress: contactAddress)
        saveMessages()
        AppLog.log("[ChatService] Outgoing push imported: %@ to %@", txId, String(contactAddress.suffix(10)))
        return true
    }

    func contactAddressForOutgoingAlias(_ alias: String) -> String? {
        for (address, aliases) in ourAliases where aliases.contains(alias) {
            return address
        }
        return nil
    }

    func resolveRawPayloadForTx(txId: String, payloadHint: String?) async -> String? {
        if let payloadHint,
           let data = Data(base64Encoded: payloadHint),
           let raw = String(data: data, encoding: .utf8),
           (raw.hasPrefix("kchat:") || raw.hasPrefix("ciph_msg:")) {
            return raw.data(using: .utf8)?.hexString
        }

        if let payloadHint,
           let data = Data(hexString: payloadHint),
           let raw = String(data: data, encoding: .utf8),
           (raw.hasPrefix("kchat:") || raw.hasPrefix("ciph_msg:")) {
            return payloadHint
        }

        if let entry = await NodePoolService.shared.getMempoolEntry(txId: txId, attempt: 1),
           !entry.payload.isEmpty {
            return entry.payload
        }

        if let url = kaspaRestURL(
            path: "/transactions/\(txId)",
            queryItems: [URLQueryItem(name: "resolve_previous_outpoints", value: "light")]
        ),
           let (data, response) = try? await URLSession.shared.data(for: Self.timedRequest(url)),
           let httpResponse = response as? HTTPURLResponse,
           (200...299).contains(httpResponse.statusCode),
           let fullTx = try? JSONDecoder().decode(KaspaFullTransactionResponse.self, from: data),
           let payload = fullTx.payload,
           !payload.isEmpty {
            return payload
        }

        return nil
    }

    /// `local`: a row K made itself (a gift request or note, `GiftRequestChat`): its text is never read as an edit,
    /// reaction, payment notice or gift note, whatever the asker typed (audit 2026-12-07-2 L11). `quiet`: it lands read,
    /// with no banner (the opener's own "Sent you a gift", audit 2026-12-07-2 L2).
    /// Returns whether a chat's rows changed (a row added, or a pending or unreadable one replaced): an edit, reaction or
    /// notice is never a row (audit 2026-12-10 H2).
    /// A tip's row as Your Address files it: its text ends in "From: <address>" (received) or "To: <address>" (sent), which
    /// the payment card shows as "From @name" / "To @name" (`MessageBubbleView.paymentCardParts`).
    nonisolated static func tipRowForOwnChat(_ message: ChatMessage, otherAddress: String) -> ChatMessage {
        let marker = message.isOutgoing ? "To:" : "From:"
        let line = "\(marker) \(otherAddress)"
        let content = message.content.hasSuffix("\n\(line)") ? message.content : "\(message.content)\n\(line)"
        return ChatMessage(id: message.id, txId: message.txId, senderAddress: message.senderAddress,
                           receiverAddress: message.receiverAddress, content: content, timestamp: message.timestamp,
                           blockTime: message.blockTime, acceptingBlock: message.acceptingBlock, isOutgoing: message.isOutgoing,
                           messageType: message.messageType, deliveryStatus: message.deliveryStatus)
    }

    /// A tip just sent: its row leaves the chat with the poster for Your Address (owner, 2026-12-14), and that chat goes too
    /// when the tip was all it held and nobody saved them as a contact.
    /// `pendingTxId`: the row as it was first saved. Left on disk, it came back as "Sending", then Failed, in the poster's
    /// chat (audit 2026-12-16 T1).
    func moveSentTipToOwnChat(txId: String, pendingTxId: String, contactAddress: String) {
        guard let me = WalletManager.shared.currentWallet?.publicAddress,
              contactAddress.lowercased() != me.lowercased(),
              KaPostTipLedger.shared.postId(for: txId) != nil,
              let index = conversations.firstIndex(where: { $0.contact.address == contactAddress }),
              let row = conversations[index].messages.first(where: { $0.txId == txId }) else { return }
        conversations[index].messages.removeAll { $0.txId == txId }
        markConversationDirty(contactAddress)
        messageStore.deleteMessage(txId: txId)
        if pendingTxId != txId { messageStore.deleteMessage(txId: pendingTxId) }
        addMessageToConversation(Self.tipRowForOwnChat(row, otherAddress: contactAddress), contactAddress: me, quiet: true)
        // only once the stored chats are in: before, a chat with history looks empty (audit 2026-12-16 T10)
        if conversations[index].messages.isEmpty, conversationsHydratedFor.map(isActiveWallet) == true,
           (contactsManager.getContact(byAddress: contactAddress) ?? conversations[index].contact).isAutoAdded {
            conversations.remove(at: index)
            Task { await messageStore.deleteConversation(contactAddress: contactAddress) }
        }
        saveMessages()
    }

    @discardableResult
    func addMessageToConversation(_ message: ChatMessage, contactAddress: String, local: Bool = false, quiet: Bool = false) -> Bool {
        // a wallet-only account has no chats: nothing is filed, and nothing rings
        guard !WalletOnly.isOn else { return false }
        // A Posts tip, received or sent, is never a row in a chat with the other person (owner, 2026-12-14): it's filed in
        // Your Address (your own chat), its card naming who it's from or to, so a tip never starts a chat. Known by its
        // payload (`noteTipReceived`), the push extension's filing, or the send (`moveSentTipToOwnChat`). Quiet: the bell
        // and the Posts notice announce it.
        if !local, message.messageType == .payment,
           let me = WalletManager.shared.currentWallet?.publicAddress,
           contactAddress.lowercased() != me.lowercased(),
           KaPostTipLedger.shared.postId(for: message.txId) != nil {
            return addMessageToConversation(Self.tipRowForOwnChat(message, otherAddress: contactAddress),
                                            contactAddress: me, quiet: true)
        }
        // Another network's message (a push from the service this device registered with on
        // the other network) never enters this network's chats.
        guard NetworkType.isOnActiveNetwork(contactAddress) else {
            AppLog.log("[ChatService] Dropped a message from the other network: %@", String(contactAddress.prefix(14)))
            return false
        }
        // A deleted contact's address is tombstoned - this check must run before
        // `getOrCreateContact`, which would otherwise silently resurrect it. Time-aware for the
        // same reason the handshake gate is: a message mined AFTER the deletion is new traffic,
        // not the indexer re-serving history.
        if contactsManager.isDeletedAsOf(contactAddress, txId: message.txId, blockTime: Int64(clamping: message.blockTime)) {
            return false
        }
        // A message deleted on this device: the chain still serves it, so syncs keep offering it.
        if DeletedMessageLog.contains(message.txId, kind: .chat) {
            return false
        }
        // Rejected in Message Requests: nothing they send is kept, until the user writes to them.
        if !message.isOutgoing, isChatBlocked(contactAddress) {
            return false
        }
        // Someone first seen through a push or the live subscription gets routing state like any
        // other contact, so every sync and sweep looks for their messages from now on (both cover
        // only contacts with routing state or an alias). The same goes for someone we PAID: the
        // payment opened a chat with them, and their reply must be found even when their app
        // didn't tag it for our inbox (an older client, or Kasia).
        let isPaymentWeSent = message.isOutgoing && message.messageType == .payment
            && contactAddress.lowercased() != WalletManager.shared.currentWallet?.publicAddress.lowercased()
        if !message.isOutgoing || isPaymentWeSent, routingStates[contactAddress] == nil {
            ensureRoutingState(for: contactAddress, privateKey: WalletManager.shared.getPrivateKey())
        }

        // Reactions are never shown as their own chat bubble - just attached to the message they
        // target - so intercept and route to the reactions store before this ever becomes a
        // conversation update. Covers both incoming reactions (contactAddress is the sender) and
        // our own outgoing reaction messages if they're ever independently re-fetched -
        // `sendReaction` already applies the optimistic local update at send time, so this is a
        // safety net for that direction, not its primary path.
        // An edit is never a bubble either: it changes the message it names (if the editor
        // sent that message) and is otherwise dropped - see `applyIncomingEdit`.
        // Handled already: the live tail reads it again on every poll (audit 2026-12-10 H2).
        if !local, isHandledSideTx(message.txId) { return false }
        if !local, let edit = MessageEditCodec.parse(message.content) {
            let editorAddress = message.isOutgoing
                ? (WalletManager.shared.currentWallet?.publicAddress ?? message.senderAddress)
                : message.senderAddress
            applyIncomingEdit(edit, editorAddress: editorAddress, contactAddress: contactAddress, editTxId: message.txId, blockTime: Int64(clamping: message.blockTime))
            return false
        }

        if !local, let reaction = MessageReactionCodec.parse(message.content) {
            // A reaction belongs to this chat's messages: one naming a message from another chat
            // would show this contact's emoji under someone else's message. A target not loaded
            // anywhere yet is kept (it may arrive later in the same sync).
            let target = reaction.targetTxId
            // noted handled only once it's dealt with: a reaction not stored for want of the store key
            // is read again (audit 2026-12-10-2 L3)
            // never under one of K's own rows (audit 2026-12-07-4 M1)
            if GiftRequestChat.contains(target) {
                noteHandledSideTx(message.txId)
                return false
            }
            // This chat through its ingest index; the other chats are scanned only when it isn't here, once per
            // reaction now that a handled one isn't read again (audit 2026-12-10 H2, L9).
            let inThisChat = conversationIndexForIngest(contactAddress: contactAddress)
                .map { ingestTxIds(forConversationAt: $0).contains(target) } ?? false
            if !inThisChat, conversations.contains(where: { conversation in
                conversation.contact.address != contactAddress && conversation.messages.contains(where: { $0.txId == target })
            }) {
                noteHandledSideTx(message.txId)
                return false
            }
            let reactorAddress = message.isOutgoing
                ? (WalletManager.shared.currentWallet?.publicAddress ?? message.senderAddress)
                : message.senderAddress
            // Not in memory here: the store says which chat the target is in, and one from another
            // chat is dropped, as `applyIncomingEdit` checks (audit 2026-12-10-3 L3).
            if !inThisChat {
                let owner = WalletManager.shared.currentWallet?.publicAddress
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let targetChat = await self.messageStore.contactAddress(ofTxId: target)
                    guard WalletManager.shared.currentWallet?.publicAddress == owner else { return }
                    if let targetChat, targetChat.lowercased() != contactAddress.lowercased() {
                        self.noteHandledSideTx(message.txId)
                        return
                    }
                    self.applyIncomingReaction(reaction, message: message, reactorAddress: reactorAddress, contactAddress: contactAddress)
                }
                return false
            }
            applyIncomingReaction(reaction, message: message, reactorAddress: reactorAddress, contactAddress: contactAddress)
            return false
        }

        // Payment-pool envelopes are never bubbles. A payment_notice may file the payment it
        // names in this chat (a chat payment sent From a spending address); addr_pool and
        // addr_pool_request are retired and dropped.
        if !local, let envelope = PaymentPoolCodec.parse(message.content) {
            // one still unverified is forgotten again by its handler, to be checked on the next read
            noteHandledSideTx(message.txId)
            if case .notice(let notice) = envelope {
                handlePaymentNotice(notice, message: message, contactAddress: contactAddress)
            } else if case .tokenNotice(let notice) = envelope {
                handleTokenPaymentNotice(notice, message: message, contactAddress: contactAddress)
            }
            return false
        }

        // A gift's note to oneself is never a bubble. One of ours, given from another phone or before the words
        // were typed in here, can then come back from here.
        if !local, let note = KaspaGiftNote.parse(message.content) {
            noteHandledSideTx(message.txId)
            if contactAddress == WalletManager.shared.currentWallet?.publicAddress {
                KaspaGiftManager.shared.noteOwn(note, at: message.timestamp)
            }
            return false
        }

        // KaChat has no calls: another client's call messages (call_invite, call_request,
        // call_response, call_end) are dropped here, before they can become a bubble, an unread
        // or a notification.
        if !local, CallSignal.isCallSignal(message.content) {
            noteHandledSideTx(message.txId)
            return false
        }

        let contact = contactsManager.getOrCreateContact(address: contactAddress)
        if message.isOutgoing {
            contactsManager.markHasSentOutgoingMessage(address: contactAddress)
            // Your message went out in a chat with no handshake: make sure a fresh import of
            // this seed can find the chat again. Cheap no-op for every chat already noted.
            if message.deliveryStatus == .sent {
                ensureContactStash(for: contactAddress)
            }
        }
        var isNewMessage = false
        var isNewConversation = false
        // A later-arriving part of a long voice note (MESSAGING.md, "Long voice notes"): the
        // note is one message, so only its first part to arrive counts as unread and notifies.
        var isLaterVoicePart = false

        if message.isOutgoing && message.deliveryStatus == .sent {
            if settleUnconfirmedSend(txId: message.txId, contactAddress: contactAddress) {
                return true
            }
            if updateOutgoingPendingMessageIfMatch(
                contactAddress: contactAddress,
                newTxId: message.txId,
                content: message.content,
                messageType: message.messageType,
                copyTimeMs: message.blockTime
            ) {
                return true
            }
            // Taken over by queue order only with the same text sent near the copy's time; queue
            // order alone only when the copy can't be read (audit 2026-12-10-3 M4).
            // A payment's bubble text is written here in the phone's language, so it's matched by time alone.
            let readableContent: String? = (message.content.isEmpty || message.isSentPlaceholder || message.messageType == .payment)
                ? nil : message.content
            if updatePendingFromQueue(
                contactAddress: contactAddress,
                newTxId: message.txId,
                messageType: message.messageType,
                content: readableContent,
                copyTimeMs: message.blockTime
            ) {
                return true
            }
            if updateOldestPendingOutgoingMessage(
                contactAddress: contactAddress,
                newTxId: message.txId,
                messageType: message.messageType,
                content: readableContent,
                copyTimeMs: message.blockTime
            ) {
                return true
            }
            // the clock was off: the only pending payment of this amount (audit 2026-12-10-4 L1)
            if message.messageType == .payment,
               takeOverOnlyPendingPayment(contactAddress: contactAddress, newTxId: message.txId, copyContent: message.content) {
                return true
            }
        }

        let isUserViewing = activeConversationAddress == contactAddress &&
            UIApplication.shared.applicationState == .active

        // Floor the per-contact read cursor at the wallet-import moment: anything mined before
        // the wallet first landed on this device is backfilled history (seed re-import initial
        // sync, forced from-genesis contact sync, catch-up after an archive restore), not new
        // mail - it must land read and must not notify. 0 for pre-existing wallets (no gating).
        // The same floor holds for what this phone had fetched when the account was last left.
        let historyFloorMs = self.historyFloorMs(for: WalletManager.shared.currentWallet?.publicAddress)

        if let index = conversationIndexForIngest(contactAddress: contactAddress) {
            // Membership via the ingest txId index instead of a linear scan of the thread: a
            // catch-up sync calls this once per fetched message, so scanning the whole thread
            // each time made a sync quadratic in the conversation's length.
            let alreadyPresent = ingestTxIds(forConversationAt: index).contains(message.txId)
            if !alreadyPresent && !message.isOutgoing {
                isLaterVoicePart = VoicePartGrouping.isLaterPart(message, among: conversations[index].messages)
            }
            // A copy that once failed to decrypt was kept as the hidden placeholder, and a txId
            // already present was never touched again, so a part dropped out of its photo for good.
            // A readable copy now replaces it, in memory and on disk (audit 2026-12-06 H2).
            if alreadyPresent, !message.isHiddenPlaceholder,
               Self.ingestUnreadableTxIds.contains(message.txId) {
                replaceUnreadableMessage(with: message, at: index, contactAddress: contactAddress)
                return true
            }
            // A live copy filed with the phone's clock takes the chain's time once a copy with
            // an accepting block comes (audit 2026-12-10-3 L2).
            if alreadyPresent {
                adoptChainBlockTime(txId: message.txId, blockTime: message.blockTime, acceptingBlock: message.acceptingBlock,
                                    conversationIndex: index)
            }
            updateConversation(at: index) { conversation in
                if !alreadyPresent {
                    conversation.messages.append(message)
                    isNewMessage = true
                    if !message.isOutgoing {
                        if isUserViewing {
                            conversation.unreadCount = 0
                        } else if message.isHiddenPlaceholder || quiet {
                            // never shown, so never unread: a badge nobody could clear (or a note of one's own doing)
                        } else if isLaterVoicePart {
                            // the note's first part already counted it
                        } else if countsAsUnread(blockTime: Int64(clamping: message.blockTime), contactAddress: contactAddress,
                                                 historyFloorMs: historyFloorMs) {
                            // Only bump for messages newer than the persisted read cursor (floored
                            // at the wallet-import baseline) - a re-fetched already-read message
                            // (initial full re-sync) or pre-import history must not resurrect
                            // unread. See `readCursorByAddress` / `walletImportBaselineMs`. A late
                            // arrival under the cursor counts too (audit 2026-12-01-3 C5).
                            conversation.unreadCount += 1
                        }
                    }
                }
            }
            if isNewMessage {
                // Carry the index forward onto the array `updateConversation` just wrote back,
                // so the next message in the batch hits it instead of rebuilding. In-place
                // insert, not `union`: that would copy the whole set per message.
                // Changed in place (no binding), so the set isn't copied per message.
                if Self.ingestTxIdIndex?.address == contactAddress,
                   conversations.indices.contains(index), conversations[index].contact.address == contactAddress {
                    Self.ingestTxIdIndex?.txIds.insert(message.txId)
                    Self.ingestTxIdIndex?.count = conversations[index].messages.count
                    Self.ingestTxIdIndex?.generation = conversationsGeneration
                    if message.content == ChatMessage.unreadablePlaceholder {
                        Self.ingestUnreadableTxIds.insert(message.txId)
                    }
                } else {
                    Self.resetIngestIndex()
                }
            }
            // Mark for batched save if sync in progress
            if isSyncInProgress && isNewMessage {
                needsMessageStoreSyncAfterBatch = true
            }
        } else {
            var conversation = Conversation(contact: contact, messages: [message])
            isNewMessage = true
            isNewConversation = true
            if !message.isOutgoing {
                let isAlreadyRead = !countsAsUnread(blockTime: Int64(clamping: message.blockTime), contactAddress: contactAddress,
                                                    historyFloorMs: historyFloorMs)
                conversation.unreadCount = (isUserViewing || isAlreadyRead || quiet) ? 0 : 1
            }
            conversations.append(conversation)
            markConversationDirty(contactAddress)
            AppLog.log("%@", "[ChatService] Created NEW conversation for contact \(contactAddress.suffix(10)), total conversations: \(conversations.count)")
            if isSyncInProgress {
                needsMessageStoreSyncAfterBatch = true
            } else {
                saveMessages()
            }
        }

        // Update contact's last message time (debounced to avoid per-message saves)
        queueLastMessageUpdate(contactId: contact.id, date: message.timestamp)

        if isNewMessage {
            AppLog.log("%@", "[ChatService] Added message \(message.txId.prefix(16))... to \(contactAddress.suffix(10)), type: \(message.messageType), isNew: \(isNewConversation)")
            // A reply to a message this device never received is the one signal that a message
            // was missed; act on it rather than leave a quote that opens onto nothing.
            recoverMissingReplyOriginalIfNeeded(for: message, contactAddress: contactAddress)
            if !message.isOutgoing {
                scheduleIncompletePartGroupRecheck(for: message, contactAddress: contactAddress)
            }
        }

        // While the app is open, a new incoming message gets its banner from here at once
        // (`InAppBanner`), unless that very chat is on screen.
        let isBackfilledHistory = message.blockTime > 0 && Int64(clamping: message.blockTime) <= historyFloorMs
        // our payment to someone with a gift request waiting (made on another device, read back): Gifted at once
        // (K Desktop 14055b4)
        if isNewMessage, message.isOutgoing, message.messageType == .payment, message.deliveryStatus == .sent,
           message.txId.count == 64, message.txId.allSatisfy(\.isHexDigit), GiftRequestChat.hasAny {
            // never a Posts tip, which pays them too (audit 2026-12-07-3 L5): read to know, only when they have a request
            // waiting (the cheap test first), for this account, and asked again when it couldn't be read (audit
            // 2026-12-07-4 L6)
            let txId = message.txId
            let at = message.timestamp
            if GiftRequestManager.shared.hasWaitingRequest(from: contactAddress),
               let owner = WalletManager.shared.currentWallet?.publicAddress {
                Task { @MainActor in
                    for attempt in 0..<4 {
                        if attempt > 0 { try? await Task.sleep(nanoseconds: 20_000_000_000) }
                        guard isActiveWallet(owner) else { return }
                        let answer = await KaPostTipLedger.shared.tipAnswer(txId: txId)
                        guard isActiveWallet(owner) else { return }
                        switch answer {
                        case .tip: return
                        case .notTip:
                            GiftRequestManager.shared.noteGift(to: contactAddress, txId: txId, at: at)
                            return
                        case .unknown: continue
                        }
                    }
                }
            }
        }
        if isNewMessage && !message.isOutgoing && !isUserViewing && !isBackfilledHistory && !isLaterVoicePart && !quiet {
            postInAppBanner(for: message, from: contact)
        }

        // A quiet row (one's own doing) is read for good: `GiftRequestChat.quietSet` keeps it out of the unread count a
        // load works out, so no cursor moves past real messages still syncing (audit 2026-12-07-3 M5, 2026-12-07-4 L10)

        // If user is currently viewing this chat, advance read marker immediately
        // to prevent unread counter resurrection after store reload/merge.
        if isNewMessage && !message.isOutgoing && isUserViewing && message.blockTime > 0 {
            ReadStatusSyncManager.shared.markAsRead(
                contactAddress: contactAddress,
                lastReadTxId: message.txId,
                lastReadBlockTime: message.blockTime
            )
        }
        return isNewMessage
    }

    // MARK: - Incomplete multi-part recovery

    /// Multi-part photos and voice notes this session has already scheduled a re-check for.
    private static var partGroupRecheckScheduled: Set<String> = []
    /// Recovery rewinds (missing parts, missing reply originals) this session, by contact.
    private static var recoveryRewinds: [String: Int] = [:]

    /// Whether a recovery may rewind this contact's cursors: never for a Message Request, at most 3 times per contact
    /// a session, so made-up part tags or reply targets can't make K re-read a chat again and again (Android's audit
    /// 2026-12-07, 12). Counts the rewind when it says yes.
    func mayRewindForRecovery(_ contactAddress: String) -> Bool {
        let key = contactAddress.lowercased()
        if let conversation = conversations.first(where: { $0.contact.address.lowercased() == key }), isMessageRequest(conversation) {
            return false
        }
        guard Self.recoveryRewinds[key, default: 0] < 3 else { return false }
        Self.recoveryRewinds[key, default: 0] += 1
        return true
    }

    /// A multi-part photo or voice note still missing parts a minute after one arrived is
    /// re-fetched once per session: the contact's cursors go back to a few minutes before its
    /// earliest part, so a part a read skipped comes again (txId dedupe makes the overlap free).
    /// Only for parts mined within a week, so an old note that's truly incomplete never rewinds
    /// far (audit 2026-12-06 L20).
    private func scheduleIncompletePartGroupRecheck(for message: ChatMessage, contactAddress: String) {
        guard message.canBeVoicePart, message.content.first == "{",
              let tag = VoicePartTag.sniff(message.content) else { return }
        let nowMs = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        let weekMs: UInt64 = 7 * 24 * 60 * 60 * 1000
        guard message.blockTime > 0, nowMs < message.blockTime + weekMs else { return }
        let key = VoicePartGroup.key(owner: message.voicePartOwner, tag: tag)
        if Self.partGroupRecheckScheduled.count > 2_000 { Self.partGroupRecheckScheduled.removeAll() }
        guard Self.partGroupRecheckScheduled.insert("\(contactAddress.lowercased())|\(key)").inserted else { return }
        guard let owner = WalletManager.shared.currentWallet?.publicAddress else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard let self, self.isActiveWallet(owner),
                  let conversation = self.conversations.first(where: { $0.contact.address == contactAddress }) else { return }
            var indices = Set<Int>()
            var earliest = message.blockTime
            for row in conversation.messages where row.canBeVoicePart && row.content.first == "{" {
                guard let rowTag = VoicePartTag.sniff(row.content),
                      VoicePartGroup.key(owner: row.voicePartOwner, tag: rowTag) == key else { continue }
                indices.insert(rowTag.index)
                if row.blockTime > 0 { earliest = min(earliest, row.blockTime) }
            }
            guard indices.count < tag.count else { return }
            // Not while a sync is running: its fetches read the cursors this is about to move.
            var waited = 0
            while self.isSyncInProgress, waited < 60 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                waited += 1
            }
            guard self.isActiveWallet(owner), let privateKey = WalletManager.shared.getPrivateKey(),
                  self.mayRewindForRecovery(contactAddress) else { return }
            let marginMs: UInt64 = 5 * 60 * 1000
            let floor = earliest > marginMs ? earliest - marginMs : 0
            AppLog.log("[ChatService] A multi-part message from %@ is still missing %d part(s) - rewinding to fetch them",
                       String(contactAddress.suffix(10)), tag.count - indices.count)
            self.rewindSyncCursors(forContact: contactAddress, to: floor)
            _ = await self.fetchContextualMessagesFromContact(
                contactAddress: contactAddress, myAddress: owner, privateKey: privateKey
            )
        }
    }

    // MARK: - Reply-original recovery

    /// How far behind a reply to look for the message it replied to. A day is far past any
    /// indexer lag and still a bounded window for the paged fetch (`getPaginated` stops at 20
    /// pages); a from-genesis rewind on a long thread would stop hundreds of messages short of
    /// the gap and never reach it.
    private static let replyRecoveryRewindMs: UInt64 = 24 * 60 * 60 * 1000
    /// Originals this session has already tried to recover, so one that is genuinely gone does
    /// not rewind the contact's cursors on every re-fetch of its reply.
    private static var replyRecoveryAttempted: Set<String> = []

    /// How far under the read cursor a newly arrived message still counts as a late arrival
    /// rather than history (audit 2026-12-01-3 C5, as rooms' `lateUnreadWindowMs`).
    private static let lateUnreadWindowMs: Int64 = 10 * 60 * 1000

    /// Whether a message new to its thread is unread: newer than the read cursor (floored at
    /// `historyFloorMs`), or a late arrival (audit 2026-12-01-3 C5). The cursor is the
    /// newest block time read, so a message the indexer served after the chat was read, with an
    /// earlier block time, was never counted. Late means: under the cursor by at most
    /// `lateUnreadWindowMs`, after that floor, and mined within that window of now, so a
    /// re-fetch of old, read history (a re-sync) never counts. Not kept across a relaunch, whose
    /// count is rebuilt from the cursor.
    func countsAsUnread(blockTime: Int64, contactAddress: String, historyFloorMs: Int64) -> Bool {
        let cursor = readCursorByAddress[contactAddress] ?? 0
        if blockTime > max(cursor, historyFloorMs) { return true }
        guard cursor > 0, blockTime > historyFloorMs else { return false }
        // Before the saved messages are in memory, a re-read one looks new.
        guard let hydrated = conversationsHydratedFor, isActiveWallet(hydrated) else { return false }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return blockTime > cursor - Self.lateUnreadWindowMs && nowMs - blockTime < Self.lateUnreadWindowMs
    }

    /// A reply names the txId of the message it answers. When that message is on neither this
    /// device's thread nor its store, the device KNOWS it missed one - the only positive signal
    /// of a delivery gap the protocol offers - so it rewinds the contact's cursors to a day before
    /// the reply and refetches; txId dedupe makes the overlap free. Run on ingest for every new
    /// message, and on demand when a quote is tapped (`force`, which retries a known miss).
    func recoverMissingReplyOriginalIfNeeded(for message: ChatMessage, contactAddress: String) {
        guard let reply = MessageReplyCodec.parse(message.content), !reply.replyToId.isEmpty else { return }
        recoverMissingReplyOriginal(
            replyToId: reply.replyToId,
            replyBlockTime: message.blockTime,
            contactAddress: contactAddress,
            force: false
        )
    }

    func recoverMissingReplyOriginal(replyToId: String, replyBlockTime: UInt64, contactAddress: String, force: Bool) {
        // deleted on this device, or a gift request row only this phone has: not missing, and a rewind can't bring it
        // (Desktop's audit 2026-12-07 M10)
        if DeletedMessageLog.contains(replyToId, kind: .chat) || GiftRequestChat.contains(replyToId) { return }
        if !force, Self.replyRecoveryAttempted.contains(replyToId) { return }
        if Self.replyRecoveryAttempted.count > 2_000 { Self.replyRecoveryAttempted.removeAll() }
        Self.replyRecoveryAttempted.insert(replyToId)
        Task { [weak self] in
            guard let self else { return }
            // In the thread, or in the store but trimmed from the memory window, is not missing.
            if let index = self.conversations.firstIndex(where: { $0.contact.address == contactAddress }),
               self.conversations[index].messages.contains(where: { $0.txId == replyToId }) {
                return
            }
            if let key = self.messageEncryptionKey(),
               await self.messageStore.fetchMessage(txId: replyToId, decryptionKey: key) != nil {
                return
            }
            // Not while a sync is running: its fetches read the cursors this is about to move.
            var waited = 0
            while self.isSyncInProgress, waited < 60 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                waited += 1
            }
            guard let myAddress = WalletManager.shared.currentWallet?.publicAddress,
                  let privateKey = WalletManager.shared.getPrivateKey(),
                  force || self.mayRewindForRecovery(contactAddress) else { return }
            let floor = replyBlockTime > Self.replyRecoveryRewindMs ? replyBlockTime - Self.replyRecoveryRewindMs : 0
            AppLog.log("[ChatService] A reply quotes %@, which this device never received - rewinding %@ to recover it",
                       String(replyToId.prefix(16)), String(contactAddress.suffix(10)))
            self.rewindSyncCursors(forContact: contactAddress, to: floor)
            _ = await self.fetchContextualMessagesFromContact(
                contactAddress: contactAddress, myAddress: myAddress, privateKey: privateKey
            )
        }
    }

    // MARK: - Ingest lookup indexes

    /// The txIds of the conversation most recently ingested into, so a batch for one contact
    /// doesn't scan the thread per message. It holds no messages (audit 2026-12-10-4 M12: it used
    /// to keep that chat's whole array alive, across trims, switches and Log Out): it's valid only
    /// for the same chat, message count and `conversationsGeneration`, which every change to
    /// `conversations` bumps, so any mutation anywhere just rebuilds it.
    private static var ingestTxIdIndex: (address: String, count: Int, generation: UInt64, txIds: Set<String>)?
    /// The txIds in that chat stored as the unreadable placeholder, rebuilt and
    /// kept with it, so a readable copy can replace one without scanning the thread (audit 2026-12-06 H2).
    private static var ingestUnreadableTxIds: Set<String> = []

    /// Address -> position in `conversations`, filled lazily. Every hit is spot-checked against
    /// the live array before use, so a stale entry (conversation removed, list reordered) is
    /// simply recomputed - the result is always an index whose conversation has this address.
    private static var ingestConversationIndex: [String: Int] = [:]

    /// Forgets the ingest indexes: a trim, a chat left, another account, Log Out (audit 2026-12-10-4 M12).
    static func resetIngestIndex() {
        ingestTxIdIndex = nil
        ingestUnreadableTxIds = []
        ingestConversationIndex = [:]
    }

    private func ingestTxIds(forConversationAt index: Int) -> Set<String> {
        guard conversations.indices.contains(index) else { return [] }
        let conversation = conversations[index]
        if let held = Self.ingestTxIdIndex, held.address == conversation.contact.address,
           held.count == conversation.messages.count, held.generation == conversationsGeneration {
            return held.txIds
        }
        let messages = conversation.messages
        let txIds = Set(messages.map(\.txId))
        Self.ingestTxIdIndex = (conversation.contact.address, messages.count, conversationsGeneration, txIds)
        // a chat-list snapshot's preview row is replaced by a readable copy the same way (audit 2026-12-10-4 M12)
        Self.ingestUnreadableTxIds = Set(messages.lazy
            .filter { $0.content == ChatMessage.unreadablePlaceholder || ChatListSnapshotStore.isStub($0.content) }
            .map(\.txId))
        return txIds
    }

    /// A readable copy of a message stored as the unreadable placeholder takes its content and
    /// type, keeping its id and place; written with `refile`, since the store keeps content it
    /// already has (audit 2026-12-06 H2). Never unread or a banner: it may be old history.
    private func replaceUnreadableMessage(with message: ChatMessage, at index: Int, contactAddress: String) {
        Self.ingestUnreadableTxIds.remove(message.txId)
        var replaced: ChatMessage?
        updateConversation(at: index) { conversation in
            guard let row = conversation.messages.lastIndex(where: { $0.txId == message.txId }) else { return }
            let old = conversation.messages[row]
            guard old.content == ChatMessage.unreadablePlaceholder || ChatListSnapshotStore.isStub(old.content) else { return }
            let fixed = ChatMessage(
                id: old.id, txId: old.txId, senderAddress: old.senderAddress, receiverAddress: old.receiverAddress,
                content: message.content, timestamp: old.timestamp, blockTime: old.blockTime,
                acceptingBlock: old.acceptingBlock ?? message.acceptingBlock, isOutgoing: old.isOutgoing,
                messageType: message.messageType, deliveryStatus: old.deliveryStatus
            )
            conversation.messages[row] = fixed
            replaced = fixed
        }
        guard let replaced, let key = messageEncryptionKey() else { return }
        AppLog.log("%@", "[ChatService] Replaced an unreadable copy of \(message.txId.prefix(16))... with a readable one")
        messageStore.upsertMessage(replaced, contactAddress: contactAddress, encryptionKey: key, refile: true)
    }

    private func conversationIndexForIngest(contactAddress: String) -> Int? {
        if let cached = Self.ingestConversationIndex[contactAddress],
           conversations.indices.contains(cached),
           conversations[cached].contact.address == contactAddress {
            return cached
        }
        guard let index = conversations.firstIndex(where: { $0.contact.address == contactAddress }) else {
            Self.ingestConversationIndex[contactAddress] = nil
            return nil
        }
        // Bounded: a wallet with thousands of contacts still only ever holds one entry each,
        // but a runaway would otherwise grow forever, so start over past a generous cap.
        if Self.ingestConversationIndex.count > 4096 {
            Self.ingestConversationIndex.removeAll(keepingCapacity: true)
        }
        Self.ingestConversationIndex[contactAddress] = index
        return index
    }

    /// A row delivered live (the UTXO stream, the fast resolve) is filed with the phone's clock
    /// and no accepting block. When a copy read from the indexer or the REST API brings the chain's
    /// block time, the row takes it, in memory and (through the dirty sync) the store, so the read
    /// cursor and a deletion tombstone use the chain's clock (audit 2026-12-10-3 L2). Replacing
    /// is safer than skipping those rows: the cursor and tombstone keep every row, and a row only
    /// ever moves to the chain's own time.
    /// `conversationIndex`: the chat it's in, when known, so a catch-up's re-reads look in one chat only.
    @discardableResult
    func adoptChainBlockTime(txId: String, blockTime: UInt64, acceptingBlock: String?, conversationIndex: Int? = nil) -> Bool {
        guard blockTime > 0, let acceptingBlock, !acceptingBlock.isEmpty, acceptingBlock != "mempool" else { return false }
        let indices: [Int] = conversationIndex.map { conversations.indices.contains($0) ? [$0] : [] } ?? Array(conversations.indices)
        for index in indices {
            guard let row = conversations[index].messages.lastIndex(where: { $0.txId == txId }) else { continue }
            let existing = conversations[index].messages[row]
            guard existing.acceptingBlock == nil || existing.acceptingBlock == "mempool",
                  existing.blockTime != blockTime else { return false }
            let address = conversations[index].contact.address
            updateConversation(at: index) { conversation in
                guard let i = conversation.messages.lastIndex(where: { $0.txId == txId }) else { return }
                let old = conversation.messages[i]
                conversation.messages[i] = ChatMessage(
                    id: old.id, txId: old.txId, senderAddress: old.senderAddress, receiverAddress: old.receiverAddress,
                    content: old.content, timestamp: old.timestamp, blockTime: blockTime,
                    acceptingBlock: acceptingBlock, isOutgoing: old.isOutgoing,
                    messageType: old.messageType, deliveryStatus: old.deliveryStatus
                )
            }
            // A message already read stays read: when its old time was at or under the chat's read
            // cursor, the cursor moves up to its new time too, in memory and the store (audit 2026-12-10-4 L1).
            let cursor = readCursorByAddress[address] ?? 0
            let newTime = Int64(clamping: blockTime)
            // Not when another incoming message sits between the two: that one wasn't read.
            let unreadBetween = conversations.first(where: { $0.contact.address == address })?.messages.contains {
                !$0.isOutgoing && $0.txId != txId && Int64(clamping: $0.blockTime) > cursor && Int64(clamping: $0.blockTime) <= newTime
            } ?? false
            if !existing.isOutgoing, cursor > 0, Int64(clamping: existing.blockTime) <= cursor, newTime > cursor, !unreadBetween {
                readCursorByAddress[address] = newTime
                ReadStatusSyncManager.shared.markAsRead(contactAddress: address, lastReadTxId: txId, lastReadBlockTime: blockTime)
            }
            return true
        }
        return false
    }

    func updateIncomingPaymentStatus(
        txId: String,
        deliveryStatus: ChatMessage.DeliveryStatus,
        content: String
    ) -> Bool {
        for index in conversations.indices {
            if let msgIndex = conversations[index].messages.firstIndex(where: { $0.txId == txId && !$0.isOutgoing }) {
                let existing = conversations[index].messages[msgIndex]
                if existing.deliveryStatus == deliveryStatus && existing.content == content {
                    return false
                }
                let updated = ChatMessage(
                    id: existing.id,
                    txId: existing.txId,
                    senderAddress: existing.senderAddress,
                    receiverAddress: existing.receiverAddress,
                    content: content,
                    timestamp: existing.timestamp,
                    blockTime: existing.blockTime,
                    acceptingBlock: existing.acceptingBlock,
                    isOutgoing: existing.isOutgoing,
                    messageType: existing.messageType,
                    deliveryStatus: deliveryStatus
                )
                conversations[index].messages[msgIndex] = updated
                return true
            }
        }
        return false
    }

    /// Removes DELIVERED notifications for one thread from the lock screen / Notification
    /// Center - reading a chat must take its banners with it, or they linger (and can appear
    /// to "come back" when the lock screen re-sorts). Matches every notification the app or
    /// its extension posts, local and push alike, by threadIdentifier.
    /// Throttle bookkeeping for `clearDeliveredNotifications` - the sweep is an XPC
    /// round-trip to the notification daemon, and mark-read paths can fire in bursts
    /// during catch-up sync. One sweep per thread per 2s is plenty.
    /// NSLock, not DispatchQueue.sync: callers run inside Swift Concurrency tasks, and a
    /// forced dispatch sync from the cooperative pool trips the runtime's
    /// "unsafeForcedSync called from Swift Concurrent context" diagnostic. A lock around
    /// a dictionary lookup is the sanctioned pattern for a critical section this small.
    private nonisolated static let clearThrottleLock = NSLock()
    nonisolated(unsafe) private static var lastClearByThread: [String: Date] = [:]

    nonisolated static func clearDeliveredNotifications(threadIdentifier: String) {
        clearThrottleLock.lock()
        let now = Date()
        let allowed: Bool
        if let last = lastClearByThread[threadIdentifier], now.timeIntervalSince(last) < 2.0 {
            allowed = false
        } else {
            lastClearByThread[threadIdentifier] = now
            allowed = true
        }
        clearThrottleLock.unlock()
        guard allowed else { return }
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let ids = delivered
                .filter { $0.request.content.threadIdentifier == threadIdentifier }
                .map { $0.request.identifier }
            if !ids.isEmpty {
                // Re-fetched rather than captured - UNUserNotificationCenter isn't Sendable.
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
    }

    /// A new 1:1 message's banner while the app is open (`InAppBanner`), with the same rules as its
    /// push: notifications on, this contact not muted, no request or blocked sender, nothing
    /// pending or hidden, nothing during the first sync after an import.
    private func postInAppBanner(for message: ChatMessage, from contact: Contact) {
        let settings = currentSettings
        guard settings.notificationsEnabled,
              !suppressNotificationsUntilSynced,
              settings.shouldDeliverIncomingNotification(for: contact),
              message.deliveryStatus != .pending,
              !message.isHiddenPlaceholder,
              InAppBanner.isRecent(blockTimeMs: Int64(clamping: message.blockTime)),
              !isChatBlocked(contact.address),
              !conversations.contains(where: { $0.contact.address == contact.address && isMessageRequest($0) })
        else { return }
        let raw = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: String
        if message.messageType == .handshake {
            body = raw == "[Request accepted]"
                ? AppLocalization.string("Accepted your request to communicate")
                : AppLocalization.string("Started a conversation")
        } else if raw == "[Encrypted message]" {
            body = AppLocalization.string("Sent you a message")
        } else {
            body = formatNotificationBody(message.readableContent)
        }
        let sound = settings.shouldPlayIncomingNotificationSound(for: contact)
        // A KaPost tip is one notice, "Received a tip", opening this chat (its KaPost push says
        // the same and is held back as the same txid).
        if message.messageType == .payment, !message.isOutgoing,
           let amount = MessageBubbleView.paymentCardParts(for: message), amount.token == nil {
            Task { @MainActor in
                let isTip = await KaPostTipLedger.shared.tipPostId(txId: message.txId) != nil
                InAppBanner.post(
                    txId: message.txId,
                    title: self.contactsManager.displayName(for: contact),
                    body: isTip ? String(format: KaspaUnit.label(AppLocalization.string("Received a tip: %@ KAS")), amount.amountText) : body,
                    threadIdentifier: contact.address,
                    categoryIdentifier: AppDelegate.messageCategoryId,
                    sender: contact.address,
                    sound: sound
                )
            }
            return
        }
        InAppBanner.post(
            txId: message.txId,
            title: contactsManager.displayName(for: contact),
            body: body,
            threadIdentifier: contact.address,
            categoryIdentifier: AppDelegate.messageCategoryId,
            sender: contact.address,
            sound: sound
        )
    }

    func formatNotificationBody(_ content: String) -> String {
        // Unwrap a reply envelope first, so a reply's own text (or its attachment, below) is
        // what's notified rather than the raw `{"type":"reply",...}` JSON.
        let unwrapped = MessageReplyCodec.unwrappedText(content)

        // Wording matches the NSE's chessPreviewText, as the rest.
        if let gift = KaspaGiftLink.preview(of: unwrapped, sentYou: true) { return gift }

        // A payment request link is a card in the chat, never a link to read out. Wording matches
        // the NSE's paymentRequestPreviewText.
        if PaymentRequest.found(in: unwrapped) != nil {
            return NSLocalizedString("Requested for payment", comment: "Push body for a message holding a payment request link")
        }

        // Chess envelopes are JSON in the message content; without this they banner as raw
        // JSON on the local (foreground) path while the push extension shows friendly text.
        // Wording matches the NSE's chessPreviewText exactly.
        if let chessEnvelope = ChessCodec.parseAny(unwrapped) {
            switch chessEnvelope {
            case .invite:
                return "♟️ " + AppLocalization.string("Invited you to a game of chess")
            case .response(let response):
                return "♟️ " + AppLocalization.string(response.accepted ? "Accepted your chess game" : "Declined your chess game")
            case .move(let move):
                return "♟️ " + String(format: AppLocalization.string("Played %@ → %@"), move.from, move.to)
            case .resign(let resign):
                return "♟️ " + AppLocalization.string(resign.reason == "timeout" ? "Lost on time" : "Resigned the chess game")
            }
        }
        // Same guard for reaction envelopes, mirroring the NSE's reactionPreviewText.
        if let reaction = MessageReactionCodec.parse(unwrapped) {
            return String(format: AppLocalization.string("Reacted %@"), reaction.emoji)
        }
        if MessageEditCodec.parse(unwrapped) != nil {
            return AppLocalization.string("Edited a message")
        }
        // Check if content is a file JSON payload
        let trimmed = unwrapped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}") else {
            return unwrapped
        }

        guard let data = unwrapped.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["type"] as? String == "file",
              let mimeType = json["mimeType"] as? String else {
            return unwrapped
        }

        let mime = mimeType.lowercased()
        if mime.hasPrefix("image/") {
            return AppLocalization.string("Sent a photo")
        } else if mime.hasPrefix("audio/") {
            return AppLocalization.string("Sent a voice message")
        } else if mime.hasPrefix("video/") {
            return AppLocalization.string("Sent a video")
        } else {
            return AppLocalization.string("Sent a file")
        }
    }

    func updateConversation(
        at index: Int,
        persist: Bool = true,
        normalizeMessages: Bool = false,
        update: (inout Conversation) -> Void
    ) {
        guard conversations.indices.contains(index) else { return }
        // Mutate a single element and write it back once. The previous shape copied the WHOLE
        // conversations array twice per call (plus an extra copy of the element's message array via
        // COW) - and this runs once per ingested message on the main actor, so during a catch-up
        // sync it was a dominant source of intermittent main-thread stalls.
        var conversation = conversations[index]
        let previousMessageCount = conversation.messages.count
        update(&conversation)
        if normalizeMessages {
            conversation.messages = Self.dedupeMessages(conversation.messages)
        }
        // The "did anything actually change" guard exists to avoid republishing (and re-rendering
        // the chat list) for a no-op. But `!=` on a Conversation walks every field of every
        // message, and this runs once per ingested message on the main actor - so a catch-up sync
        // was comparing the whole thread against itself for each message it added. A different
        // message count is already proof of a change, which is the ingest path's normal case;
        // only when the count is unchanged is the full comparison worth paying for.
        if conversation.messages.count == previousMessageCount {
            // The messages too: `Conversation`'s own == only reads what the chat list shows, so a
            // change to any message but the newest looked like no change and was thrown away.
            // That's what left rapid sends on "Sending": each one was marked sent after the next
            // had already become the newest.
            guard conversation != conversations[index]
                    || conversation.messages != conversations[index].messages else { return }
        }
        conversations[index] = conversation
        guard persist else { return }
        markConversationDirty(conversation.contact.address)
        if isSyncInProgress {
            needsMessageStoreSyncAfterBatch = true
        } else {
            saveMessages()
        }
    }

    func decodeMessagePayload(_ hexPayload: String?) -> String? {
        guard let hexPayload = hexPayload else { return nil }
        // Remove "ciph_msg:" prefix if present
        var payload = hexPayload
        if payload.hasPrefix("kchat:") {
            payload = String(payload.dropFirst(6))
        } else if payload.hasPrefix("ciph_msg:") {
            payload = String(payload.dropFirst(9))
        }

        // Try to decode as hex
        guard let data = Self.hexStringToData(payload) else { return nil }

        // Try to parse as JSON
        if let json = try? JSONDecoder().decode(HandshakePayload.self, from: data) {
            if let convId = json.conversationId, let recipient = json.recipientAddress {
                conversationIds[recipient] = convId
            }
            return "[Request to communicate]"
        }

        if let json = try? JSONDecoder().decode(MessagePayload.self, from: data) {
            return json.content
        }

        // Return as string if possible
        return String(data: data, encoding: .utf8)
    }

    func decodePaymentPayload(_ hexPayload: String?) -> PaymentPayload? {
        guard let hexPayload = hexPayload else { return nil }
        var payload = hexPayload
        if payload.hasPrefix("kchat:") {
            payload = String(payload.dropFirst(6))
        } else if payload.hasPrefix("ciph_msg:") {
            payload = String(payload.dropFirst(9))
        }

        guard let data = Self.hexStringToData(payload) else { return nil }

        if let json = try? JSONDecoder().decode(PaymentPayload.self, from: data) {
            return json
        }

        return nil
    }

    func messageType(for content: String) -> ChatMessage.MessageType {
        guard let data = content.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              let type = json["type"] as? String,
              type == "file",
              let mime = json["mimeType"] as? String else {
            return .contextual
        }

        if mime.lowercased().hasPrefix("audio/") {
            return .audio
        }

        return .contextual
    }

    func paymentContent(_ payment: PaymentResponse, isOutgoing: Bool) -> String {
        if let amount = payment.amount {
            let formatted = formatKasAmount(amount)
            if let payload = decodePaymentPayload(payment.messagePayload),
               !payload.message.isEmpty {
                let template = KaspaUnit.label(isOutgoing
                    ? AppLocalization.string("Sent %@ KAS — %@")
                    : AppLocalization.string("Received %@ KAS — %@"))
                return String(format: template, formatted, payload.message)
            }
            let template = KaspaUnit.label(isOutgoing
                ? AppLocalization.string("Sent %@ KAS")
                : AppLocalization.string("Received %@ KAS"))
            return String(format: template, formatted)
        }

        if let payload = decodePaymentPayload(payment.messagePayload) {
            let formatted = formatKasAmount(payload.amount)
            let template = KaspaUnit.label(AppLocalization.string("Payment: %@ KAS — %@"))
            return String(format: template, formatted, payload.message)
        }

        return AppLocalization.string("[Payment]")
    }

    func formatKasAmount(_ sompi: UInt64) -> String {
        let kas = Double(sompi) / 100_000_000.0
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 8
        return formatter.string(from: NSNumber(value: kas)) ?? String(format: "%.8f", kas)
    }

}

// MARK: - Wipe & re-sync incoming messages

extension ChatService {
    /// Progress events reported by `wipeAndResyncIncomingMessages`, in order. The coordinator
    /// driving the blocking modal maps these onto the same stage-weight pattern the Nextcloud
    /// restore modal uses.
    enum IncomingResyncEvent {
        case wiping
        case fetchingHandshakes
        case fetchingPayments
        /// Per-contact contextual re-fetch: `done` of `total` chats finished.
        case syncingChats(done: Int, total: Int)
        case finalizing
    }

    struct IncomingResyncSummary {
        let chats: Int
        let messages: Int
    }

    enum IncomingResyncError: LocalizedError {
        case noWallet
        case notConfigured
        case walletChanged
        case handshakeFetchFailed
        case paymentFetchFailed
        case chatsFailed(failed: Int, total: Int)

        var errorDescription: String? {
            // shown on the re-sync sheet, so in the app's language (audit 2026-12-01-2 M9)
            switch self {
            case .noWallet:
                return AppLocalization.string("No active account. Log in and try again.")
            case .notConfigured:
                return AppLocalization.string("The indexer connection is not available. Check Connection Settings and try again.")
            case .walletChanged:
                return AppLocalization.string("The active account changed while re-syncing. Messages already recovered were kept.")
            case .handshakeFetchFailed:
                return AppLocalization.string("Could not re-fetch handshakes from the indexer. Messages already recovered were kept; try again on a better connection.")
            case .paymentFetchFailed:
                return AppLocalization.string("Could not re-fetch payments from the indexer. Messages already recovered were kept; try again on a better connection.")
            case .chatsFailed(let failed, let total):
                return String(format: AppLocalization.string("%lld of %lld chats could not be re-synced. Messages already recovered were kept; try again on a better connection."),
                              locale: AppLocalization.locale, Int64(failed), Int64(total))
            }
        }
    }

    /// Wipes incoming messages and re-fetches them from the indexer, scoped to `contacts`
    /// (nil = every known 1:1 chat). Owned by `IncomingResyncCoordinator`, never by a view.
    ///
    /// Scope mechanics: the wipe deletes only the selected conversations' incoming rows (in
    /// memory and in the Core Data store, matched by `contactAddress`) and drops only those
    /// contacts' incoming contextual cursors, so the per-contact re-fetch below starts from
    /// block time 0 (retention-clamped) for exactly those chats and nothing else. Handshake and
    /// payment rows are incoming messages too, so both phases re-run from 0 - they are
    /// wallet-global endpoints and idempotent (`addMessageToConversation` dedupes by txId), so
    /// untouched chats simply no-op. The global `lastPollTime` fallback cursor is never
    /// advanced by this flow (`endSyncBlockTime(success: false)`): only the re-fetched objects'
    /// own cursors move, so unrelated sync windows cannot be skipped.
    func wipeAndResyncIncomingMessages(
        contacts selectedAddresses: [String]?,
        progress: @escaping (IncomingResyncEvent) -> Void
    ) async throws -> IncomingResyncSummary {
        guard let wallet = WalletManager.shared.currentWallet else {
            throw IncomingResyncError.noWallet
        }
        await configureAPIIfNeeded()
        guard isConfigured else {
            throw IncomingResyncError.notConfigured
        }
        let myAddress = wallet.publicAddress
        let privateKey = WalletManager.shared.getPrivateKey()
        let scopeIsAll = selectedAddresses == nil
        // everything is read again, edits and reactions too (audit 2026-12-10 H2)
        Self.handledSideTxIds.removeAll()

        // Target set: the picked chats, or (for All Chats) the same contact universe the full
        // sync sweeps - routing states + legacy aliases + every live conversation. Ordered by
        // conversation recency so the progress bar works through visible chats first.
        var targetPool: Set<String>
        if let selectedAddresses {
            targetPool = Set(selectedAddresses)
        } else {
            targetPool = Set(routingStates.keys)
                .union(conversationAliases.keys)
                .union(conversations.map { $0.contact.address })
        }
        let recency: [String: Date] = Dictionary(
            conversations.compactMap { convo -> (String, Date)? in
                guard let last = convo.lastMessage else { return nil }
                return (convo.contact.address.lowercased(), last.timestamp)
            },
            uniquingKeysWith: { max($0, $1) }
        )
        let targets = targetPool.sorted { a, b in
            let la = recency[a.lowercased()]
            let lb = recency[b.lowercased()]
            switch (la, lb) {
            case let (da?, db?) where da != db: return da > db
            case (.some, .none): return true
            case (.none, .some): return false
            default: return a < b
            }
        }
        let targetSet = Set(targets.map { $0.lowercased() })

        // PHASE 1 - wipe. In-memory first (synchronous, so the UI empties immediately), then
        // the store (awaited, so the re-fetch cannot race the batch delete), then the cursors.
        progress(.wiping)
        var updated = conversations
        // rows K made itself (gift requests, gift and invite notes) aren't on chain to come back, and are never posted
        // twice: they stay (audit 2026-12-07-2 M3)
        var keptLocal: [(row: ChatMessage, contact: String)] = []
        for index in updated.indices where targetSet.contains(updated[index].contact.address.lowercased()) {
            for row in updated[index].messages where !row.isOutgoing && GiftRequestChat.contains(row.txId) {
                keptLocal.append((row, updated[index].contact.address))
            }
            updated[index].messages.removeAll(where: { !$0.isOutgoing && !GiftRequestChat.contains($0.txId) })
            updated[index].unreadCount = 0
        }
        conversations = updated
        // and the ones only in the store, trimmed out of memory (audit 2026-12-07-3 L10)
        // one fetch, scoped to the chats wiped (audit 2026-12-07-4 L13)
        if let key = messageEncryptionKey() {
            let held = Set(keptLocal.map { $0.row.txId.lowercased() })
            let stored = await messageStore.fetchIncomingMessages(txIds: GiftRequestChat.allIds.subtracting(held),
                                                                  contactAddresses: scopeIsAll ? nil : Set(targets),
                                                                  decryptionKey: key)
            for (row, contact) in stored where targetSet.contains(contact.lowercased()) { keptLocal.append((row, contact)) }
        }
        // a switch meanwhile: nothing of the next account's is cleared or written (audit 2026-12-07-4 L13)
        guard isActiveWallet(myAddress) else { throw IncomingResyncError.walletChanged }
        await MessageStore.shared.clearIncomingMessagesAndWait(forContacts: scopeIsAll ? nil : targets)
        guard isActiveWallet(myAddress) else { throw IncomingResyncError.walletChanged }
        if !keptLocal.isEmpty, let key = messageEncryptionKey() {
            for kept in keptLocal { messageStore.upsertMessage(kept.row, contactAddress: kept.contact, encryptionKey: key) }
        }
        removeIncomingSyncCursors(for: targets, includeIncomingHandshakes: true)
        saveMessages()

        // Re-fetch under sync batching, with notifications suppressed: everything below is
        // historical data the user has already seen.
        let previousSuppress = suppressNotificationsUntilSynced
        suppressNotificationsUntilSynced = true
        beginSyncBlockTime()
        defer {
            // Never advance the global lastPollTime fallback off this scoped run - per-object
            // cursors advanced above are the only state this flow is allowed to move forward.
            endSyncBlockTime(success: false)
            suppressNotificationsUntilSynced = previousSuppress
        }

        let nowMs = currentTimeMs()
        let historyStart = applyMessageRetention(to: 0)

        // PHASE 2 - incoming handshakes (restores wiped handshake rows and re-derives aliases).
        progress(.fetchingHandshakes)
        var handshakeTxIds = Set<String>()
        if let fetched = await retryUntilSuccess(
            label: "re-sync incoming handshakes",
            maxAttempts: Self.syncPhaseMaxRetryAttempts,
            operation: { [self] in try await fetchIncomingHandshakes(for: myAddress, blockTime: historyStart) }
        ) {
            handshakeTxIds = Set(fetched.map { $0.txId })
            await processHandshakes(fetched, isOutgoing: false, myAddress: myAddress, privateKey: privateKey)
            advanceSyncCursor(
                for: handshakeSyncObjectKey(direction: "in", address: myAddress),
                maxBlockTime: fetched.compactMap { $0.blockTime }.max()
            )
        } else {
            throw IncomingResyncError.handshakeFetchFailed
        }
        guard isActiveWallet(myAddress) else { throw IncomingResyncError.walletChanged }

        // PHASE 3 - incoming payments (payment rows are incoming messages and were wiped too).
        // Handshake txIds are filtered out so a handshake is never re-added as a payment (the
        // same Bug 4 guard the full sync applies).
        progress(.fetchingPayments)
        if let fetched = await retryUntilSuccess(
            label: "re-sync incoming payments",
            maxAttempts: Self.syncPhaseMaxRetryAttempts,
            operation: { [self] in try await fetchIncomingPayments(for: myAddress, blockTime: historyStart) }
        ) {
            let payments = fetched.filter { !handshakeTxIds.contains($0.txId) }
            await processPayments(payments, isOutgoing: false, myAddress: myAddress, privateKey: privateKey)
        } else {
            throw IncomingResyncError.paymentFetchFailed
        }
        guard isActiveWallet(myAddress) else { throw IncomingResyncError.walletChanged }

        // PHASE 4 - per-contact contextual history. Serial on purpose: the modal's bar advances
        // one chat at a time, and a re-sync is a repair operation, not a latency-critical sync.
        // Each contact's incoming cursor was dropped above, so `fallbackSince: 0` makes
        // `fetchIncomingContextualMessages` page through that chat's full (retention-clamped)
        // history; contacts with no incoming alias yet return immediately.
        var failedChats = 0
        var done = 0
        progress(.syncingChats(done: 0, total: targets.count))
        for address in targets {
            guard isActiveWallet(myAddress) else { throw IncomingResyncError.walletChanged }
            let ok = await fetchIncomingContextualMessages(
                contactAddress: address,
                myAddress: myAddress,
                privateKey: privateKey,
                fallbackSince: 0,
                nowMs: nowMs
            )
            if !ok { failedChats += 1 }
            done += 1
            progress(.syncingChats(done: done, total: targets.count))
        }

        // PHASE 5 - persist everything the phases touched.
        progress(.finalizing)
        saveConversationAliases()
        saveOurAliases()
        saveConversationIds()
        saveRoutingStates()
        saveMessages()

        if failedChats > 0 {
            throw IncomingResyncError.chatsFailed(failed: failedChats, total: targets.count)
        }

        let restoredMessages = conversations.reduce(0) { count, convo in
            guard targetSet.contains(convo.contact.address.lowercased()) else { return count }
            return count + convo.messages.filter { !$0.isOutgoing }.count
        }
        return IncomingResyncSummary(chats: targets.count, messages: restoredMessages)
    }
}

/// Full transactions read from the REST API in the last half minute, by txid, and the reads in
/// flight (audit 2026-11-27 B6): one receive is resolved by ChatService's payment path and by
/// `AddressActivityNotifier` at once, and each read it, with retries, on its own. Only an
/// answer whose inputs are all resolved is kept, so a caller retrying for the sender still asks
/// again. Cleared on an account switch.
@MainActor
final class FullTransactionCache {
    static let shared = FullTransactionCache()
    private init() {}

    private static let lifetime: TimeInterval = 30
    private static let cap = 64
    private var entries: [String: (tx: KaspaFullTransactionResponse, at: Date)] = [:]
    var inFlight: [String: Task<KaspaFullTransactionResponse?, Never>] = [:]

    func cached(_ key: String) -> KaspaFullTransactionResponse? {
        guard let entry = entries[key] else { return nil }
        guard Date().timeIntervalSince(entry.at) < Self.lifetime else {
            entries.removeValue(forKey: key)
            return nil
        }
        return entry.tx
    }

    func finish(_ key: String, task: Task<KaspaFullTransactionResponse?, Never>, tx: KaspaFullTransactionResponse?) {
        // a later read for the same txid may have replaced this one
        if inFlight[key] == task { inFlight.removeValue(forKey: key) }
        guard let tx, Self.isComplete(tx) else { return }
        if entries.count >= Self.cap {
            let now = Date()
            entries = entries.filter { now.timeIntervalSince($0.value.at) < Self.lifetime }
            if entries.count >= Self.cap { entries.removeAll() }
        }
        entries[key] = (tx, Date())
    }

    func removeAll() {
        entries.removeAll()
        inFlight.removeAll()
    }

    private static func isComplete(_ tx: KaspaFullTransactionResponse) -> Bool {
        (tx.inputs ?? []).allSatisfy { !($0.previousOutpointAddress ?? "").isEmpty }
    }
}


// MARK: - Show now, check later (audit 2026-12-10-7, made conservative by the audit 2026-12-10-7 review)

/// Incoming 1:1 rows from the last day whose sender only the message indexer, a push or the
/// subscription's indexer fallback named. 1:1 messages carry no sender signature, so only the
/// transaction's own inputs prove who sent one. Such a row is filed and shown at once, like any
/// other, and checked here afterwards against the REST API. The check only ever tags the bubble:
/// it never removes, hides, holds or rewrites a row, and it never says someone else sent it: a REST
/// server could fake that (audit 2026-12-10-7 review).
/// - proven (the contact signed an input): the tag goes, and the txId is remembered this run;
/// - not proven: "Sender not verified", only once settled: a definite answer naming only others'
///   inputs, a transaction too big to check, or 6 unknown answers;
/// - until then: "Checking sender…", tried again on a backoff.
/// Per account, saved (`kachat_unverified_senders_<account>`: txId -> [contact, filedAt, blockTime,
/// attempts, state]), at most `cap` rows.
@MainActor
final class UnverifiedSenders: ObservableObject {
    static let shared = UnverifiedSenders()

    enum RowState: Int {
        case open = 0
        /// Settled as not proven: "Sender not verified" for the rest of its day.
        case settled = 1
    }

    struct Entry {
        let txId: String
        let contact: String
        let filedAt: Date
        /// The message's own time (ms since 1970), 0 when unknown.
        let blockTimeMs: UInt64
        var attempts: Int = 0
        var nextTryAt: Date
        var state: RowState = .open

        var filedMs: UInt64 {
            UInt64(clamping: Int64(filedAt.timeIntervalSince1970 * 1000))
        }

        /// The message's time, never later than when it was filed, so a future-dated row still
        /// expires a day after filing (audit 2026-12-10-7 review).
        var timeMs: UInt64 {
            blockTimeMs > 0 ? min(blockTimeMs, filedMs) : filedMs
        }
    }

    /// What a 1:1 bubble shows under itself. Ordered: `notVerified` is the worse of the two.
    enum Tag: Int, Equatable, Comparable {
        case checking = 1
        case notVerified = 2

        static func < (a: Tag, b: Tag) -> Bool { a.rawValue < b.rawValue }
    }

    /// What the open chat's bubbles need about one row.
    struct Info: Equatable {
        let timeMs: UInt64
        let state: RowState
    }

    /// txId (lowercased) -> its row, for the chat on screen only (`ChatService.activeConversationAddress`):
    /// what the chat screen reads (`tag(txId:)`) and hands its bubbles as a value. Published at most
    /// once a second, and only when it changed (audit 2026-12-10-7 review).
    @Published private(set) var openChatInfo: [String: Info] = [:]

    private var entries: [String: Entry] = [:]
    private var owner: String?
    /// txIds (lowercased) proven this run for `owner`: never noted again, so a re-filed or replaced row
    /// doesn't go back to "Checking sender…" (audit 2026-12-10-7 review). Memory only.
    private var provenKeys: Set<String> = []
    /// Accounts whose old keys were already removed this run.
    private var legacyCleared: Set<String> = []
    private var saveTask: Task<Void, Never>?
    private var publishTask: Task<Void, Never>?
    private var lastPublishAt = Date.distantPast
    /// The running loop (`ChatService.senderVerificationLoop`).
    var runTask: Task<Void, Never>?
    /// A pass is reading the REST API right now: nothing starts another meanwhile.
    var isInPass = false
    /// When the last pass ended: passes are at least half a beat apart.
    var lastPassAt: Date?
    /// A pass 3 s after a new row is on its way (at most one per beat).
    var earlyPending = false
    private var activeObserver: NSObjectProtocol?

    /// At most this many rows saved per account (audit 2026-12-10-7 review).
    static let cap = 500
    static let provenCap = 5_000
    /// At most this many transactions read per pass, this many at a time.
    static let perPass = 10
    static let concurrency = 3
    /// A transaction with more inputs than this isn't verified: settled as not proven.
    static let maxInputs = 40
    /// Seconds before a row is checked again after an unknown answer; the last repeats.
    static let backoff: [TimeInterval] = [30, 60, 120, 300, 600]
    /// Unknown answers before a row is settled as "Sender not verified".
    static let maxUnknown = 6
    /// Only messages this recent are noted, tagged and checked.
    static let recentWindowMs: UInt64 = 24 * 60 * 60 * 1000
    /// Coming back to K checks again at once only rows this young.
    static let freshWindowMs: UInt64 = 10 * 60 * 1000

    nonisolated static func defaultsKey(account: String) -> String {
        "kachat_unverified_senders_\(account.lowercased())"
    }
    /// The first version's forged marks: no longer written or read, only removed (audit 2026-12-10-7 review).
    nonisolated static func forgedKey(account: String) -> String {
        "kachat_forged_sender_rows_\(account.lowercased())"
    }
    /// The sixth pass's re-read hints: no longer written or read, only removed.
    nonisolated static func legacyHintsKey(account: String) -> String {
        "kachat_unproven_rows_\(account.lowercased())"
    }

    private init() {
        // Coming back checks the youngest rows again on the next pass; older ones keep their
        // backoff. Nothing runs in the background (push wakes included).
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                UnverifiedSenders.shared.retryFreshRowsSoon()
                ChatService.shared.scheduleSenderVerification()
            }
        }
    }

    private static func nowMs(_ now: Date = Date()) -> UInt64 {
        UInt64(clamping: Int64(now.timeIntervalSince1970 * 1000))
    }

    /// Whether a message of `timeMs` is younger than `window` (a time ahead of the clock counts as young).
    private static func isWithin(_ timeMs: UInt64, _ window: UInt64, nowMs: UInt64) -> Bool {
        nowMs <= timeMs || nowMs - timeMs < window
    }

    /// Whether the row is still worth keeping: a day from its (clamped) time.
    private static func isKept(_ entry: Entry, nowMs: UInt64) -> Bool {
        isWithin(entry.timeMs, recentWindowMs, nowMs: nowMs)
    }

    // MARK: Account

    /// Loads `account`'s saved rows when another account's (or none) are in memory.
    func ensureLoaded(account: String) {
        let lowered = account.lowercased()
        guard owner != lowered else { return }
        // another account's rows still waiting to be written go to its own key first (the running
        // loop isn't stopped here: it checks its account after every await)
        flushSave()
        owner = lowered
        entries = [:]
        provenKeys = []
        let now = Date()
        let nowMs = Self.nowMs(now)
        if let saved = UserDefaults.standard.dictionary(forKey: Self.defaultsKey(account: lowered)) {
            for (key, value) in saved {
                guard let fields = value as? [Any], fields.count >= 2,
                      let contact = fields[0] as? String, !contact.isEmpty,
                      let filed = (fields[1] as? NSNumber)?.doubleValue else { continue }
                let blockTime = fields.count >= 3 ? ((fields[2] as? NSNumber)?.uint64Value ?? 0) : 0
                var attempts = fields.count >= 4 ? max(0, (fields[3] as? NSNumber)?.intValue ?? 0) : 0
                // an older build's "mismatch" (2) isn't a state any more: checked again from the start
                // (audit 2026-12-10-7 review)
                let rawState = fields.count >= 5 ? ((fields[4] as? NSNumber)?.intValue ?? 0) : 0
                let state = RowState(rawValue: rawState) ?? .open
                if RowState(rawValue: rawState) == nil { attempts = 0 }
                let entry = Entry(
                    txId: key, contact: contact, filedAt: Date(timeIntervalSince1970: filed),
                    blockTimeMs: blockTime, attempts: attempts, nextTryAt: now, state: state
                )
                guard Self.isKept(entry, nowMs: nowMs) else { continue }
                entries[key.lowercased()] = entry
            }
            trimToCap()
        }
        // the first version's forged marks and the sixth pass's hints: gone for good, once per run
        if legacyCleared.insert(lowered).inserted {
            UserDefaults.standard.removeObject(forKey: Self.forgedKey(account: lowered))
            UserDefaults.standard.removeObject(forKey: Self.legacyHintsKey(account: lowered))
        }
        publishNow()
    }

    /// An account switch or sign-out: nothing of the last account's stays in memory (it's saved).
    func resetInMemory() {
        flushSave()
        cancelTasks()
        owner = nil
        entries = [:]
        provenKeys = []
        lastPassAt = nil
        if !openChatInfo.isEmpty { openChatInfo = [:] }
    }

    /// Delete Account: the account's rows, the first version's forged marks and the sixth pass's old hints.
    func removeAll(account: String) {
        if owner == account.lowercased() {
            saveTask?.cancel()
            saveTask = nil
            resetInMemory()
        }
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey(account: account))
        UserDefaults.standard.removeObject(forKey: Self.forgedKey(account: account))
        UserDefaults.standard.removeObject(forKey: Self.legacyHintsKey(account: account))
    }

    private func cancelTasks() {
        runTask?.cancel()
        runTask = nil
        publishTask?.cancel()
        publishTask = nil
        isInPass = false
        earlyPending = false
    }

    // MARK: Rows

    /// Notes `txId` as shown but not yet checked. False when it's already noted (a re-filed or
    /// replaced row keeps its entry), proven this run, or over a day old.
    @discardableResult
    func note(txId: String, contact: String, blockTimeMs: UInt64, account: String) -> Bool {
        ensureLoaded(account: account)
        let key = txId.lowercased()
        guard entries[key] == nil, !provenKeys.contains(key) else { return false }
        let now = Date()
        let entry = Entry(txId: txId, contact: contact, filedAt: now, blockTimeMs: blockTimeMs, attempts: 0, nextTryAt: now)
        // only the last day's rows: older ones are never tagged (audit 2026-12-10-7 review)
        guard Self.isWithin(entry.timeMs, Self.recentWindowMs, nowMs: Self.nowMs(now)) else { return false }
        entries[key] = entry
        if entries.count > Self.cap + 50 { trimToCap() }
        schedulePublish()
        scheduleSave()
        return true
    }

    /// The oldest messages go first.
    private func trimToCap() {
        guard entries.count > Self.cap else { return }
        let excess = entries.count - Self.cap
        let oldest = entries.sorted { $0.value.timeMs < $1.value.timeMs }.prefix(excess).map { $0.key }
        for old in oldest {
            entries.removeValue(forKey: old)
        }
    }

    /// Forgets the row's tag (the row itself is never touched here).
    func remove(_ txId: String) {
        guard entries.removeValue(forKey: txId.lowercased()) != nil else { return }
        schedulePublish()
        scheduleSave()
    }

    /// The contact signed it: the tag goes, and it's never noted again this run (audit 2026-12-10-7 review).
    func markProven(_ txId: String) {
        let key = txId.lowercased()
        if provenKeys.count >= Self.provenCap { provenKeys.removeAll() }
        provenKeys.insert(key)
        remove(txId)
    }

    /// A definite answer that doesn't prove the contact: "Sender not verified", no more checks.
    func settleNotProven(_ key: String) {
        guard var entry = entries[key], entry.state == .open else { return }
        entry.state = .settled
        entries[key] = entry
        schedulePublish()
        scheduleSave()
    }

    // MARK: Scheduling

    /// K came back: rows under ten minutes old may be checked again on the next pass; older ones
    /// keep their backoff (audit 2026-12-10-7 review).
    func retryFreshRowsSoon() {
        let now = Date()
        let nowMs = Self.nowMs(now)
        for (key, entry) in entries where entry.state == .open
            && Self.isWithin(entry.timeMs, Self.freshWindowMs, nowMs: nowMs) {
            entries[key]?.nextTryAt = now
        }
    }

    /// One more unknown answer: later on the backoff, or settled after `maxUnknown`.
    func recordUnknown(_ key: String) {
        guard var entry = entries[key], entry.state == .open else { return }
        entry.attempts += 1
        if entry.attempts >= Self.maxUnknown {
            entry.state = .settled
            schedulePublish()
        } else {
            let delays = Self.backoff
            entry.nextTryAt = Date().addingTimeInterval(delays[min(entry.attempts - 1, delays.count - 1)])
        }
        entries[key] = entry
        scheduleSave()
    }

    /// A row still to be checked: open (not settled), under a day old.
    private func isCheckable(_ entry: Entry, nowMs: UInt64) -> Bool {
        entry.state == .open && Self.isWithin(entry.timeMs, Self.recentWindowMs, nowMs: nowMs)
    }

    /// Whether any row is still to be checked (else the loop ends; a new row starts it again).
    func hasRowsToCheck() -> Bool {
        let nowMs = Self.nowMs()
        return entries.values.contains { isCheckable($0, nowMs: nowMs) }
    }

    /// The next rows to check now: the open chat's, newest first, then the rest, newest first.
    func dueBatch(activeContact: String?, limit: Int) -> [Entry] {
        let now = Date()
        let nowMs = Self.nowMs(now)
        let open = activeContact?.lowercased()
        let due = entries.values.filter { isCheckable($0, nowMs: nowMs) && $0.nextTryAt <= now }
        let ordered = due.sorted { a, b in
            let aOpen = open != nil && a.contact.lowercased() == open
            let bOpen = open != nil && b.contact.lowercased() == open
            if aOpen != bOpen { return aOpen }
            return a.timeMs > b.timeMs
        }
        return Array(ordered.prefix(limit))
    }

    /// Whether a pass would read anything now.
    func hasDueRows() -> Bool {
        let now = Date()
        let nowMs = Self.nowMs(now)
        return entries.values.contains { isCheckable($0, nowMs: nowMs) && $0.nextTryAt <= now }
    }

    /// An early pass 3 s after a new row: only when no pass ran within the last beat, one per beat.
    func earlyPassAllowed() -> Bool {
        guard !earlyPending else { return false }
        guard let lastPassAt else { return true }
        return Date().timeIntervalSince(lastPassAt) >= ForegroundBeat.interval
    }

    // MARK: The tag

    /// The bubble's tag for an incoming message of the open chat, for a day: "Sender not verified" once settled as not
    /// proven; nothing while it's checked or once proven (owner, 2026-12-14: the check runs out of sight, and only
    /// something wrong shows). Never from time passing alone (audit 2026-12-10-7 review).
    func tag(txId: String, now: Date = Date()) -> Tag? {
        guard !openChatInfo.isEmpty, let info = openChatInfo[txId.lowercased()] else { return nil }
        guard Self.isWithin(info.timeMs, Self.recentWindowMs, nowMs: Self.nowMs(now)) else { return nil }
        return info.state == .settled ? .notVerified : nil
    }

    /// The chat on screen changed: the current account's rows are loaded (after a switch), then the
    /// chat's are published at once (audit 2026-12-10-7 review).
    func openChatChanged() {
        publishTask?.cancel()
        publishTask = nil
        if let wallet = WalletManager.shared.currentWallet?.publicAddress {
            ensureLoaded(account: wallet)
        }
        publishNow()
    }

    /// At most one publish a second, after any send in flight has landed (audit 2026-12-10-7 review).
    private func schedulePublish() {
        guard publishTask == nil else { return }
        let wait = max(0, 1 - Date().timeIntervalSince(lastPublishAt))
        publishTask = Task { @MainActor [weak self] in
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            await SendFlight.shared.rest()
            guard !Task.isCancelled, let self else { return }
            self.publishTask = nil
            self.publishNow()
        }
    }

    private func publishNow() {
        lastPublishAt = Date()
        let open = ChatService.shared.activeConversationAddress?.lowercased()
        var map: [String: Info] = [:]
        if let open {
            for (key, entry) in entries where entry.contact.lowercased() == open {
                map[key] = Info(timeMs: entry.timeMs, state: entry.state)
            }
        }
        if map != openChatInfo { openChatInfo = map }
    }

    // MARK: Saving

    /// At most one write every 5 s (audit 2026-12-10-7 review).
    private func scheduleSave() {
        guard saveTask == nil, let owner else { return }
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.saveTask = nil
            // only while that account's rows are still the ones in memory
            guard self.owner == owner else { return }
            self.write(owner: owner)
        }
    }

    private func flushSave() {
        guard let pending = saveTask else { return }
        pending.cancel()
        saveTask = nil
        if let owner { write(owner: owner) }
    }

    /// Writes the rows still worth keeping (a day, at most `cap`) and drops the rest from memory too.
    private func write(owner: String) {
        let nowMs = Self.nowMs()
        for (key, entry) in entries where !Self.isKept(entry, nowMs: nowMs) {
            entries.removeValue(forKey: key)
        }
        trimToCap()
        let key = Self.defaultsKey(account: owner)
        guard !entries.isEmpty else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        var saved: [String: [Any]] = [:]
        for entry in entries.values {
            saved[entry.txId.lowercased()] = [
                entry.contact,
                entry.filedAt.timeIntervalSince1970,
                NSNumber(value: entry.blockTimeMs),
                NSNumber(value: entry.attempts),
                NSNumber(value: entry.state.rawValue)
            ]
        }
        UserDefaults.standard.set(saved, forKey: key)
    }
}

extension ChatService {
    /// What the background check says about a row's sender (audit 2026-12-10-7 review). Never "someone
    /// else sent it": only proven, or not proven.
    enum BackgroundSenderVerdict: Sendable {
        case proven
        /// A definite answer without the contact (or a transaction too big to check): settled.
        case notProven
        case unknown
    }

    /// An incoming 1:1 row from the last day just filed on someone else's word (the indexer, a push):
    /// its sender is checked afterwards (`UnverifiedSenders`). Your own notes and sends aren't.
    func noteUnverifiedSender(_ message: ChatMessage, contact: String, myAddress: String) {
        guard !message.isOutgoing, !message.txId.isEmpty, !message.txId.hasPrefix("pending_"),
              contact.lowercased() != myAddress.lowercased(),
              isActiveWallet(myAddress) else { return }
        guard UnverifiedSenders.shared.note(
            txId: message.txId, contact: contact, blockTimeMs: message.blockTime, account: myAddress
        ) else { return }
        scheduleSenderVerification(early: true)
    }

    /// A payment row just filed on the word of `expectedSender` (the indexer, a push, an unchecked input):
    /// noted only when the chat actually holding it is that sender's and it's an incoming row there
    /// (a payment a notice filed in another chat is never checked against the wrong contact).
    func noteUnverifiedFiledRow(txId: String, expectedSender: String, myAddress: String) async {
        let expected = expectedSender.lowercased()
        guard !txId.isEmpty, expected != myAddress.lowercased(), isActiveWallet(myAddress) else { return }
        var holder: (address: String, message: ChatMessage)?
        for conversation in conversations {
            if let message = conversation.messages.last(where: { $0.txId == txId }) {
                holder = (address: conversation.contact.address, message: message)
                break
            }
        }
        if holder == nil {
            guard let stored = await messageStore.contactAddress(ofTxId: txId),
                  let message = await findLocalMessage(txId: txId, inConversationWith: stored) else { return }
            holder = (address: stored, message: message)
        }
        guard isActiveWallet(myAddress), let holder,
              holder.address.lowercased() == expected, !holder.message.isOutgoing,
              conversations.contains(where: { $0.contact.address.lowercased() == expected }) else { return }
        noteUnverifiedSender(holder.message, contact: holder.address, myAddress: myAddress)
    }

    /// Makes sure the checking loop runs while K is active. `early`: a new row, checked 3 s from now when
    /// no pass ran within the last beat (one such pass per beat); else on the next beat.
    func scheduleSenderVerification(early: Bool = false) {
        let gate = UnverifiedSenders.shared
        guard AppActiveGate.isActive, WalletManager.shared.currentWallet != nil else { return }
        // a pass reading now: the running loop takes the new rows on its next beat
        if gate.isInPass { return }
        if early, gate.earlyPassAllowed() {
            gate.earlyPending = true
            // the loop is only ever sleeping here (a pass sets `isInPass` before any await)
            gate.runTask?.cancel()
            gate.runTask = Task { @MainActor [weak self] in
                await self?.senderVerificationLoop(firstWait: 3)
            }
            return
        }
        guard gate.runTask == nil else { return }
        gate.runTask = Task { @MainActor [weak self] in
            await self?.senderVerificationLoop(firstWait: nil)
        }
    }

    /// One pass per foreground beat while K is active and a row is due, never two back to back (at least
    /// half a beat apart). Ends when K isn't active (coming back starts it again) or when no row is left
    /// to check (a new one starts it again) (audit 2026-12-10-7 review).
    private func senderVerificationLoop(firstWait: TimeInterval?) async {
        let gate = UnverifiedSenders.shared
        defer {
            if !Task.isCancelled { gate.runTask = nil }
        }
        var wait = firstWait
        while !Task.isCancelled {
            if let seconds = wait {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            } else {
                await ForegroundBeat.sleepUntilNextBeat(offset: 2.5)
            }
            wait = nil
            guard !Task.isCancelled else { return }
            gate.earlyPending = false
            guard AppActiveGate.isActive,
                  let wallet = WalletManager.shared.currentWallet?.publicAddress else { return }
            gate.ensureLoaded(account: wallet)
            guard gate.hasRowsToCheck() else { return }
            if let last = gate.lastPassAt, Date().timeIntervalSince(last) < ForegroundBeat.interval / 2 { continue }
            guard gate.hasDueRows() else { continue }
            gate.isInPass = true
            // nothing while a message is flying in (audit 2026-12-10-7 review)
            await SendFlight.shared.rest()
            if !Task.isCancelled, AppActiveGate.isActive, isActiveWallet(wallet) {
                await verifySenderPass(wallet: wallet)
            }
            // a cancelled loop leaves the flag to whoever cancelled it
            guard !Task.isCancelled else { return }
            gate.isInPass = false
            gate.lastPassAt = Date()
        }
    }

    /// One pass: at most `UnverifiedSenders.perPass` transactions read from the REST API, three at a
    /// time, one request each. Returns how many were read.
    @discardableResult
    private func verifySenderPass(wallet: String) async -> Int {
        let gate = UnverifiedSenders.shared
        let batch = gate.dueBatch(activeContact: activeConversationAddress, limit: UnverifiedSenders.perPass)
        guard !batch.isEmpty else { return 0 }

        // A row no longer in its chat (deleted, its chat gone) isn't read for; its tag is forgotten.
        var toCheck: [UnverifiedSenders.Entry] = []
        for entry in batch {
            let lowered = entry.contact.lowercased()
            let inMemory = conversations.first(where: { $0.contact.address.lowercased() == lowered })?
                .messages.contains(where: { $0.txId == entry.txId }) ?? false
            if inMemory {
                toCheck.append(entry)
                continue
            }
            let holder = await messageStore.contactAddress(ofTxId: entry.txId)
            guard !Task.isCancelled, isActiveWallet(wallet) else { return 0 }
            if holder?.lowercased() == lowered {
                toCheck.append(entry)
            } else {
                gate.remove(entry.txId)
            }
        }
        guard !toCheck.isEmpty else { return 0 }

        // what each read needs, taken here on the main actor
        let jobs: [(key: String, txId: String, contact: String)] = toCheck.map {
            (key: $0.txId.lowercased(), txId: $0.txId, contact: $0.contact)
        }
        var verdicts: [String: BackgroundSenderVerdict] = [:]
        await withTaskGroup(of: (String, BackgroundSenderVerdict).self) { group in
            var iterator = jobs.makeIterator()

            func startNext() {
                guard let job = iterator.next() else { return }
                let key = job.key
                let txId = job.txId
                let contact = job.contact
                group.addTask { [weak self] in
                    guard let self else { return (key, .unknown) }
                    let verdict = await self.backgroundSenderVerdict(txId: txId, contact: contact, myAddress: wallet)
                    return (key, verdict)
                }
            }

            for _ in 0..<min(UnverifiedSenders.concurrency, jobs.count) {
                startNext()
            }
            while let result = await group.next() {
                verdicts[result.0] = result.1
                startNext()
            }
        }
        guard !Task.isCancelled, isActiveWallet(wallet) else { return toCheck.count }

        for entry in toCheck {
            let key = entry.txId.lowercased()
            switch verdicts[key] ?? .unknown {
            case .unknown:
                gate.recordUnknown(key)
            case .proven:
                gate.markProven(entry.txId)
            case .notProven:
                gate.settleNotProven(key)
            }
        }
        return toCheck.count
    }

    /// The background check of one row, from one REST read (no previous transactions looked up)
    /// (audit 2026-12-10-7 review):
    /// - proven: the answer's id is the one asked for, every input carries a signature script, every
    ///   signature checked verified, and one verified input is the contact's;
    /// - not proven: the same, with verified inputs only of others; or more than
    ///   `UnverifiedSenders.maxInputs` inputs, which aren't verified on the phone;
    /// - anything else is unknown.
    /// The signatures are verified off the main actor.
    func backgroundSenderVerdict(txId: String, contact: String, myAddress: String) async -> BackgroundSenderVerdict {
        guard let tx = await fetchKaspaFullTransaction(txId: txId, retries: 1, delayNs: 200_000_000) else { return .unknown }
        guard tx.transactionId.lowercased() == txId.lowercased() else { return .unknown }
        guard let inputs = tx.inputs, !inputs.isEmpty,
              inputs.allSatisfy({ !($0.signatureScript ?? "").isEmpty }) else { return .unknown }
        // too many to verify on a phone: settled as not proven, nothing verified
        guard inputs.count <= UnverifiedSenders.maxInputs else { return .notProven }
        let me = myAddress
        let details = await Task.detached(priority: .utility) {
            Self.restSignatureDetails(tx, myAddress: me)
        }.value
        // `.invalid` (a failed or malformed signature) proves nobody: unknown here
        guard details.check == .valid, !details.verifiedOthers.isEmpty else { return .unknown }
        return details.verifiedOthers.contains(contact.lowercased()) ? .proven : .notProven
    }
}
