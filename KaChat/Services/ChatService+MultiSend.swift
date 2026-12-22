import Foundation

/// Multi Send (owner, 2026-12-15): Kaspa from several of your own addresses to one place, in one transaction.
/// `KasiaTransactionBuilder.planMultiSend` decides what's spent; the Review shows that plan and the swipe builds it again
/// from the coins of that moment, refused when it would pay more (`checkFeeAgainstReview`).
@MainActor
extension ChatService {
    /// The picked addresses' coins, as a node says, in one read.
    private func multiSendSources(_ picks: [SendSource]) async throws -> (sources: [MultiSendSource], listed: [UTXO]) {
        let addresses = picks.compactMap(\.address)
        guard !addresses.isEmpty, addresses.count == picks.count else { throw KasiaError.walletNotFound }
        let listed = try await nodeAnsweredUtxos(addresses)
        let vds = await resolveVirtualDaaScore(nil, utxos: listed)
        // by script: the one thing that says which key spends a coin
        let byScript = Dictionary(grouping: listed, by: \.scriptPublicKey)
        let sources = try picks.map { pick -> MultiSendSource in
            guard let address = pick.address, let script = KaspaAddress.scriptPublicKey(from: address) else { throw KasiaError.invalidAddress }
            let coins = byScript[script] ?? []
            if pick == .chatting {
                updateWalletBalanceIfNeeded(address: address, utxos: coins)
                return MultiSendSource(address: address, isQuantum: false, isChatting: true,
                                       coins: KasiaTransactionBuilder.spendableForBuild(withdrawalSpendable(Self.ripened(coins, virtualDaaScore: vds)), virtualDaaScore: nil))
            }
            let free = unreservedUtxos(coins)
            let usable = KasiaTransactionBuilder.spendableForBuild(free, virtualDaaScore: vds)
            return MultiSendSource(address: address, isQuantum: WalletManager.isQuantumIndex(pick.spendingIndex ?? -1), isChatting: false,
                                   coins: usable, unspendable: free.count - usable.count)
        }
        return (sources, listed)
    }

    /// What a Multi Send can spend now, all the picked addresses together.
    func multiSendBalance(_ picks: [SendSource]) async throws -> UInt64 {
        try await multiSendSources(picks).sources.flatMap(\.coins).reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
    }

    /// The plan for the Review. `amountSompi` nil is Max.
    func planMultiSend(from picks: [SendSource], to recipient: String, amountSompi: UInt64?, extraFeeSompi: UInt64 = 0) async throws -> MultiSendPlan {
        guard let script = KaspaAddress.scriptPublicKey(from: recipient) else { throw KasiaError.invalidAddress }
        let read = try await multiSendSources(picks)
        return try KasiaTransactionBuilder.planMultiSend(sources: read.sources, amount: amountSompi,
                                                         recipientScriptPubKey: script, extraFeeSompi: extraFeeSompi)
    }

    /// Sends it. Same rules as `sendFromSpendingAddress`: queued, refused after an account switch, never change back onto a
    /// quantum-protected address this send reveals, and that address is replaced by the one its change went to.
    func sendMulti(from picks: [SendSource], to recipient: String, amountSompi: UInt64, extraFeeSompi: UInt64 = 0,
                   expectedFeeSompi: UInt64? = nil, expectedFrom: Set<String>? = nil) async throws -> String {
        let owner = WalletManager.shared.currentWallet?.publicAddress
        guard amountSompi > 0 else { throw KasiaError.networkError("Amount must be greater than zero") }
        if let reason = KaspaAddress.otherNetworkReason(recipient) { throw KasiaError.networkError(reason) }
        guard let recipientScript = KaspaAddress.scriptPublicKey(from: recipient),
              KaspaAddress.isValidOnActiveNetwork(recipient) else { throw KasiaError.invalidAddress }
        let otherAccount = KasiaError.networkError(AppLocalization.string("This address isn't part of the account you're signed in to."))

        return try await enqueueOutgoingTxOperation {
            let wallet = WalletManager.shared
            let switched = KasiaError.networkError(AppLocalization.string("Not sent: you switched accounts before this went out."))
            guard let owner, wallet.currentWallet?.publicAddress == owner else { throw switched }
            // each address's key, taken together for this account; an index that's another address now is refused
            var signers: [String: (privateKey: Data, redeemScript: Data?)] = [:]
            for pick in picks {
                guard let address = pick.address else { throw KasiaError.walletNotFound }
                guard let index = pick.spendingIndex else {
                    guard let key = wallet.getPrivateKey() else { throw KasiaError.keychainError("Could not get private key") }
                    signers[address] = (key, nil)
                    continue
                }
                guard wallet.spendingAddress(at: index)?.lowercased() == address.lowercased() else { throw otherAccount }
                guard let key = wallet.spendingPrivateKey(at: index) else {
                    throw KasiaError.keychainError("Could not derive this spending address")
                }
                var redeem: Data?
                if WalletManager.isQuantumIndex(index) {
                    redeem = wallet.quantumRedeemScript(at: index)
                    guard redeem != nil else { throw KasiaError.keychainError("Could not derive the quantum address's key") }
                }
                signers[address] = (key, redeem)
            }

            let pool = NodePoolService.shared
            if !pool.isConnected { try await pool.connect(network: self.currentSettings.networkType) }
            let read = try await self.multiSendSources(picks)
            let plan = try KasiaTransactionBuilder.planMultiSend(sources: read.sources, amount: amountSompi,
                                                                 recipientScriptPubKey: recipientScript, extraFeeSompi: extraFeeSompi)
            let used = Set(plan.coins.map(\.address))
            // the Review lists who pays: other addresses than those, and it's shown again first (audit 2026-12-17 M3)
            if let expectedFrom, expectedFrom != used { throw SendFeeChangedError(feeSompi: plan.estimate.total(extra: extraFeeSompi)) }
            let revealed = picks.filter { WalletManager.isQuantumIndex($0.spendingIndex ?? -1) && used.contains($0.address ?? "") }
            // a quantum-protected address can't pay itself: the send puts its key on chain
            guard !revealed.contains(where: { $0.address?.lowercased() == recipient.lowercased() }) else {
                throw KasiaError.networkError(AppLocalization.string("A quantum-protected address can't pay itself: this send puts its key on chain. Pick another one to send from."))
            }

            var fresh: (index: Int, address: String)?
            if plan.changeGoesToFresh {
                guard let slot = try await wallet.claimFreshChangeSlot(owner: owner) else {
                    throw KasiaError.keychainError(AppLocalization.string("Couldn't prepare the next address. Try again."))
                }
                fresh = slot
            }
            defer { wallet.releaseFreshChange(fresh?.address) }

            let tx = try KasiaTransactionBuilder.buildMultiSendTx(plan, to: recipient, changeAddress: fresh?.address ?? plan.changeOwner,
                                                                  signers: signers)
            let candidates = plan.coins.map(\.utxo)
            try self.checkFeeAgainstReview(tx, spending: candidates, expectedFeeSompi: expectedFeeSompi)
            // checked again after the reads above
            guard wallet.currentWallet?.publicAddress == owner else { throw switched }
            AppLog.log("[ChatService] Submitting a multi send: \(plan.coins.count) coins from \(used.count) addresses")
            let txId: String
            do {
                (txId, _) = try await pool.submitTransaction(tx, allowOrphan: false, escalateOrphan: false,
                                                             marksUnknownOutcome: !used.contains { $0.lowercased() == recipient.lowercased() })
            } catch let unknown as SendOutcomeUnknownError {
                // it may have landed: the keys on chain, the change on the fresh address
                for pick in revealed { if let address = pick.address { wallet.markQuantumAddressSpent(address, owner: owner) } }
                if let fresh { await wallet.revealSpendingAddress(at: fresh.index, owner: owner, shown: false) }
                throw unknown
            }
            AppLog.log("[ChatService] Multi send submitted: \(txId.prefix(12))…")
            // change back on the Chatting Address is offered to the next message, as a plain send's is
            let toChatting = plan.change > 0 && plan.changeOwner == owner
            self.recordPlainSend(tx, spent: candidates, txId: toChatting ? txId : nil,
                                 changeScriptPubKey: toChatting ? KaspaAddress.scriptPublicKey(from: owner) : nil)
            SlowSends.shared.watch(tx, txId: txId, spent: candidates,
                                   sources: Dictionary(picks.compactMap { pick in pick.address.flatMap { address in pick.spendingIndex.map { (address, $0) } } }, uniquingKeysWith: { first, _ in first }),
                                   owner: owner, recipient: recipient)
            for pick in revealed { if let address = pick.address { wallet.markQuantumAddressSpent(address, owner: owner) } }
            let primaryBefore = wallet.currentSpendingAddressIndex
            if let fresh, let from = picks.first(where: { $0.address == plan.changeOwner }), let index = from.spendingIndex {
                let onIt = read.listed.filter { $0.scriptPublicKey == KaspaAddress.scriptPublicKey(from: from.address ?? "") }
                await self.settleSpendingChange(from: index, to: fresh.index, sourceEmptied: self.sendEmptiesSource(listed: onIt, transaction: tx),
                                                owner: owner, primaryFollows: index == wallet.currentSpendingAddressIndex,
                                                sourceAddress: from.address, spentOutpoints: plan.estimate.spentOutpoints)
            }
            // the other quantum picks it emptied: the primary and Tips From go to the change's new address too, never stay on
            // an empty address whose key is now on chain (audit 2026-12-20)
            if let fresh {
                for pick in revealed where pick.address != plan.changeOwner {
                    guard let index = pick.spendingIndex else { continue }
                    if index == primaryBefore { await wallet.setActiveSpendingAddress(fresh.index, owner: owner) }
                    KaPostsTipSourceStore.shared.followChange(from: index, to: fresh.index, owner: owner)
                }
            } else {
                // no fresh slot: the change went back to a regular address (or there was none), so they go there, Tips From
                // to the Chatting Address when that's where, or nothing came back (audit 2026-12-21 L-Sends)
                let target = picks.first(where: { $0.address != nil && $0.address == plan.changeOwner })?.spendingIndex
                for pick in revealed {
                    guard let index = pick.spendingIndex else { continue }
                    if index == primaryBefore, let target { await wallet.setActiveSpendingAddress(target, owner: owner) }
                    if wallet.currentWallet?.publicAddress == owner, KaPostsTipSourceStore.shared.index == index {
                        KaPostsTipSourceStore.shared.index = target
                    }
                }
            }
            return txId
        }
    }
}
