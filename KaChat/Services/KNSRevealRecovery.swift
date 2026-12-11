import Foundation

// KNS left K on 2026-11-23 (.kachat only), but a KNS commit whose reveal failed before then still
// holds the user's coins at a script address that only the saved redeem script can spend. This is
// the part of the old KNSService that finishes those reveals, which returns the coins to the
// address that funded them (audit 2026-11-24 #4). It starts nothing new and runs only for accounts
// that still have a saved record (`kachat_spending_kns_reveals_<account>`); once every record is
// settled it does nothing. Remove it a few releases after no record is left in the field.

/// A KNS reveal saved before its commit was submitted (the only copy of the redeem script).
struct PendingKNSReveal: Codable {
    var commitTxId: String
    let ownerAddress: String
    /// The spending address whose key signs; nil = the chatting key.
    let spendingIndex: Int?
    let changeAddress: String
    /// The fresh slot `changeAddress` is, when it is one: listed again before a resume.
    let changeIndex: Int?
    let revealTargetAddress: String
    let revealPriorityFeeSompi: UInt64
    let redeemScript: Data
    let commitAddress: String
    let commitScriptPubKey: Data
    let commitAmountSompi: UInt64
    let revealAmountSompi: UInt64
    let commitOutputIndex: UInt32
    let createdAt: Date
    /// The commit's coin has been seen unspent at least once. Once seen, its disappearing means
    /// it was spent (the reveal, normally), and only then is this record safe to drop: it holds
    /// the only copy of the redeem script that unlocks the commit.
    var commitSeen: Bool? = nil
    /// Resumes that looked and found no commit coin, while it had never been seen.
    var emptyChecks: Int? = nil
    /// The reveal last submitted for this commit. The record stays until that reveal is accepted
    /// (or the commit is seen gone twice): one that sits as an orphan or is evicted never lands,
    /// and this record is the only redeem script (audit 2026-12-10-2 M2). Optional, so records
    /// saved before it decode.
    var revealTxId: String? = nil
    /// A domain transfer's details, for its chat notice; nil for a profile update. (Its `assetId` was never read: dropped,
    /// and records that carry it still decode, audit 2026-12-10-3 L17.)
    let domain: String?
    let recipientAddress: String?

    var context: KasiaTransactionBuilder.KNSCommitContext {
        KasiaTransactionBuilder.KNSCommitContext(
            redeemScript: redeemScript,
            commitAddress: commitAddress,
            commitScriptPubKey: commitScriptPubKey,
            commitAmountSompi: commitAmountSompi,
            revealAmountSompi: revealAmountSompi,
            commitOutputIndex: commitOutputIndex
        )
    }
}


@MainActor
enum KNSRevealRecovery {
    /// A commit that was never seen is dropped only after this long and `missingCommitChecks`
    /// empty looks: the record is the only copy of its redeem script, so a slow commit or a node
    /// that missed it must not lose it. A commit seen once and then gone was spent: dropped then.
    private static let missingCommitLifetime: TimeInterval = 30 * 24 * 60 * 60
    private static let missingCommitChecks = 2
    private static let revealAttempts = 5

    /// Accounts already looked at this run, so returning to the app doesn't ask again.
    private static var checkedAccounts: Set<String> = []

    /// `kachat_spending_`, so removing the account removes it too (`removeSpendingData`).
    private static func defaultsKey(_ account: String) -> String {
        "kachat_spending_kns_reveals_\(account)"
    }

    /// Where `SavedList` sets aside a list it couldn't read; removed with the account (audit 2026-12-10-4 L3).
    static func setAsideKey(_ account: String) -> String {
        defaultsKey(account) + "_unreadable"
    }

    /// Entry by entry: a record this build can't read no longer empties the list, which the next store removed with
    /// the only copy of its redeem script (audit 2026-12-10-3 M1).
    private static func load(account: String) -> [PendingKNSReveal] {
        SavedList.load(PendingKNSReveal.self, key: defaultsKey(account))?.items ?? []
    }

    /// Records saved before that this build can't read are written back as they were, read again from what's saved
    /// (audit 2026-12-10-3 M1).
    private static func store(_ reveals: [PendingKNSReveal], account: String) {
        let key = defaultsKey(account)
        let unreadable = SavedList.load(PendingKNSReveal.self, key: key)?.unreadable ?? []
        if reveals.isEmpty && unreadable.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            SavedList.save(reveals, keeping: unreadable, key: key)
        }
    }

    /// Rewrites a stored record in place (a resume's bookkeeping), without marking it as this run's.
    private static func update(_ reveal: PendingKNSReveal, account: String) {
        store(load(account: account).map { $0.commitTxId == reveal.commitTxId ? reveal : $0 }, account: account)
    }

    private static func clear(commitTxId: String, account: String) {
        store(load(account: account).filter { $0.commitTxId != commitTxId }, account: account)
    }

    private static func submitRetrying(_ revealTx: KaspaRpcTransaction) async throws -> String {
        var lastError: Error = KasiaError.networkError("KNS reveal was not submitted")
        for attempt in 0..<revealAttempts {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: UInt64(min(attempt * 2, 8)) * 1_000_000_000)
            }
            do {
                return try await submitNoOrphan(revealTx)
            } catch let unknown as SendOutcomeUnknownError {
                throw unknown
            } catch {
                if let acceptedTxId = ChatService.shared.acceptedTransactionId(from: error) { return acceptedTxId }
                AppLog.log("[KNS_REVEAL] attempt %d failed: %@", attempt + 1, error.localizedDescription)
                lastError = error
            }
        }
        throw lastError
    }

    /// Never into a node's orphan pool: the commit coin was just seen unspent, so a reveal of it is
    /// never an orphan by right, and one parked there may never land (audit 2026-12-10-2 M2).
    private static func submitNoOrphan(_ revealTx: KaspaRpcTransaction) async throws -> String {
        try await NodePoolService.shared.submitTransaction(revealTx, allowOrphan: false, escalateOrphan: false).txId
    }

    /// Finishes this account's reveals left by an earlier run. Called when the app comes up and
    /// when an account is loaded; once per account while it all goes through, again on the next
    /// return to the app when something could not be settled.
    static func resumeIfNeeded() async {
        let wallets = WalletManager.shared
        guard let account = wallets.currentWallet?.publicAddress,
              checkedAccounts.insert(account).inserted else { return }
        let waiting = load(account: account)
        guard !waiting.isEmpty else { return }
        var unsettled = false
        defer { if unsettled { checkedAccounts.remove(account) } }
        do {
            try await ChatService.shared.connectRpcIfNeeded()
        } catch {
            unsettled = true
            return
        }
        for reveal in waiting {
            guard wallets.currentWallet?.publicAddress == account else {
                unsettled = true
                return
            }
            if await !resume(reveal, account: account) { unsettled = true }
        }
    }

    /// True when this reveal needs no further look: finished, or dropped as gone.
    private static func resume(_ reveal: PendingKNSReveal, account: String) async -> Bool {
        let wallets = WalletManager.shared
        let label = String(reveal.commitTxId.prefix(12))
        let ownerKey: Data?
        if let index = reveal.spendingIndex {
            ownerKey = wallets.spendingPrivateKey(at: index)
        } else {
            ownerKey = wallets.getPrivateKey()
        }
        guard let ownerKey else { return false }
        // The node is read first: the record holds the only copy of the redeem script, so it goes only once a node no
        // longer lists the commit unspent, two looks in a row, never on a REST "accepted" alone (a custom REST server's
        // word) (audit 2026-12-10-6 MO2).
        do {
            let utxos = try await NodePoolService.shared.getUtxosByAddresses([reveal.commitAddress], allowRestFallback: false)
            guard utxos.contains(where: {
                $0.outpoint.transactionId == reveal.commitTxId && $0.outpoint.index == reveal.commitOutputIndex
            }) else {
                var counted = reveal
                counted.emptyChecks = (reveal.emptyChecks ?? 0) + 1
                // a reveal REST calls accepted counts as having seen the commit, but still needs the node's two empty looks
                var revealAccepted = false
                if reveal.commitSeen != true, let sent = reveal.revealTxId {
                    revealAccepted = await KachatNamesRegistry.isAccepted(txId: sent)
                }
                if reveal.commitSeen == true || revealAccepted {
                    // Seen unspent before, gone now: spent, the reveal went through. The record
                    // is the only copy of the redeem script, so one lagging node's empty answer
                    // isn't enough: it takes two in a row.
                    guard (counted.emptyChecks ?? 0) >= 2 else {
                        update(counted, account: account)
                        return false
                    }
                    AppLog.log("[KNS_REVEAL] commit %@ was spent: nothing to finish", label)
                    clear(commitTxId: reveal.commitTxId, account: account)
                    return true
                }
                guard Date().timeIntervalSince(reveal.createdAt) > missingCommitLifetime,
                      (counted.emptyChecks ?? 0) >= missingCommitChecks else {
                    update(counted, account: account)
                    return false
                }
                AppLog.log("[KNS_REVEAL] commit %@ never appeared: dropped", label)
                clear(commitTxId: reveal.commitTxId, account: account)
                return true
            }
            if reveal.commitSeen != true || (reveal.emptyChecks ?? 0) > 0 {
                // seen unspent: any earlier empty answers were a lagging node
                var seen = reveal
                seen.commitSeen = true
                seen.emptyChecks = 0
                update(seen, account: account)
            }
            // the reveal sent last time is still waiting in a mempool: nothing to send again (M2)
            if let sent = reveal.revealTxId, await NodePoolService.shared.getMempoolEntry(txId: sent) != nil { return false }
            // the reveal's change lands here, so it has to be on the list first
            if let changeIndex = reveal.changeIndex {
                await wallets.revealSpendingAddress(at: changeIndex, owner: account)
            }
            let revealTx = try KasiaTransactionBuilder.buildKNSAddProfileRevealTx(
                ownerAddress: reveal.ownerAddress,
                ownerPrivateKey: ownerKey,
                changeAddress: reveal.changeAddress,
                commitTxId: reveal.commitTxId,
                commitContext: reveal.context,
                revealTargetAddress: reveal.revealTargetAddress,
                revealPriorityFeeSompi: reveal.revealPriorityFeeSompi
            )
            let revealTxId = try await submitRetrying(revealTx)
            AppLog.log("[KNS_REVEAL] submitted reveal %@ for commit %@", String(revealTxId.prefix(12)), label)
            ChatService.shared.registerSuppressedPaymentTxIds([reveal.commitTxId, revealTxId], reason: "kns-reveal-resumed")
            // Kept with its reveal's id, never cleared on a submit: it goes once that reveal is
            // accepted or the commit is seen spent twice, on a later look (audit 2026-12-10-2 M2).
            var submitted = load(account: account).first { $0.commitTxId == reveal.commitTxId } ?? reveal
            submitted.revealTxId = revealTxId
            update(submitted, account: account)
            return false
        } catch {
            AppLog.log("[KNS_REVEAL] could not finish commit %@: %@", label, error.localizedDescription)
            return false
        }
    }
}
