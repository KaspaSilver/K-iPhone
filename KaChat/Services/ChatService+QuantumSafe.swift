import Foundation

// Quantum-safe private chats in ChatService (QUANTUM_SAFE_CHATS.md). Reading: `ChatService+Decryption` opens every new
// type through `QuantumSafeReader` before today's way.

extension ChatService {
    /// A chat key that messages had waited for came in (its setup was read after them, as on a restored phone, where a
    /// chat's two directions are fetched apart): that chat's cursors go back to its earliest message held unreadable,
    /// and it's fetched again, so the readable copies replace them (`replaceUnreadableMessage`). At most three times a
    /// session per chat (`mayRewindForRecovery`).
    func refetchAfterQuantumSafeKey(peer: String, account: String) {
        guard isActiveWallet(account),
              let conversation = conversations.first(where: { $0.contact.address.lowercased() == peer.lowercased() }) else { return }
        let held = conversation.messages.filter {
            ($0.content == ChatMessage.unreadablePlaceholder || ChatMessage.isSentPlaceholder($0.content)) && $0.blockTime > 0
        }
        guard let earliest = held.map(\.blockTime).min() else { return }
        let contactAddress = conversation.contact.address
        Task { [weak self] in
            // not while a sync is running: its fetches read the cursors this moves
            var waited = 0
            while let self, self.isSyncInProgress, waited < 60 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                waited += 1
            }
            guard let self, self.isActiveWallet(account), self.mayRewindForRecovery(contactAddress) else { return }
            let marginMs: UInt64 = 60 * 1000
            AppLog.log("[ChatService] A quantum-safe chat key came in for %@ - fetching it again", String(contactAddress.suffix(10)))
            self.rewindSyncCursors(forContact: contactAddress, to: earliest > marginMs ? earliest - marginMs : 0)
            await self.fetchNewMessages()
        }
    }

    // MARK: - Sending

    /// The setup a text to `peer` carries, when sending is on, the chat has no quantum-safe key yet and `peer`'s key is
    /// pinned here. Never waits on a read: an unpinned key is looked up for the next text (`prefetchQuantumSafeKey`).
    func quantumSafeSetupOffer(for peer: String, content: String, messageType: ChatMessage.MessageType) -> QuantumSafeSetupOffer? {
        guard QuantumSafe.sends, messageType == .contextual, ContextualMediaFrame.frame(forEnvelope: content) == nil,
              let keys = QuantumSafeAccount.keys(), peer.lowercased() != keys.account,
              QuantumSafeChatKeyStore.shared.keys(with: peer).isEmpty else { return nil }
        guard let record = QuantumSafeKeyDirectory.shared.pinned(peer) else {
            prefetchQuantumSafeKey(for: peer)
            return nil
        }
        return QuantumSafeSetupOffer(account: keys.account, peer: peer, record: record, selfKey: keys.selfKey)
    }

    /// Looks `peer`'s published key up in the background, so the next text can carry the setup.
    func prefetchQuantumSafeKey(for peer: String) {
        guard QuantumSafe.sends, QuantumSafeChatKeyStore.shared.keys(with: peer).isEmpty,
              QuantumSafeKeyDirectory.shared.pinned(peer) == nil,
              let me = WalletManager.shared.currentWallet?.publicAddress, peer.lowercased() != me.lowercased() else { return }
        Task { _ = await QuantumSafeKeyDirectory.shared.lookup(peer) }
    }
}

/// Setups this phone sent, followed until their transaction is on chain (audit 2026-12-19): a node took one, but it never
/// landed (two phones with the same words spent the coin, or it was evicted). Its chat key would then seal everything after
/// it with a key nobody else can ever have, so it goes, and the next text starts a new setup. Saved per account, so a
/// restart keeps following.
@MainActor
enum QuantumSafeSetupWatch {
    struct Sent: Codable, Equatable {
        let convId: String
        let txId: String
        let at: Date
        var misses: Int = 0
        /// The coins it spent ("txid:index"): still unspent on a node, it can't have landed. Nil from before this was kept.
        var inputs: [String]? = nil
    }

    private static func key(_ account: String) -> String { "kachat_pq_setups_sent_\(account.lowercased())" }
    private static var checking = false

    private static func load(_ account: String) -> [Sent] {
        UserDefaults.standard.data(forKey: key(account)).flatMap { try? JSONDecoder().decode([Sent].self, from: $0) } ?? []
    }

    private static func save(_ list: [Sent], _ account: String) {
        if list.isEmpty { UserDefaults.standard.removeObject(forKey: key(account)); return }
        if let data = try? JSONEncoder().encode(list) { UserDefaults.standard.set(data, forKey: key(account)) }
    }

    /// A setup went out with `txId`: looked at again in ten minutes, and on every sync after.
    static func sent(convId: Data, txId: String, inputs: [String], account: String) {
        var list = load(account).filter { $0.txId != txId.lowercased() }
        list.append(Sent(convId: convId.hexString, txId: txId.lowercased(), at: Date(), inputs: inputs.map { $0.lowercased() }))
        save(Array(list.suffix(200)), account)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000_000)
            await check(account: account)
        }
    }

    /// Each setup still followed: on chain, done; held by a node, still waiting. Only proof that it didn't land is a miss: the
    /// REST API answering that it isn't there AND a node (never the REST API) still listing a coin it spent as unspent, which a
    /// landed transaction can't leave (audit 2026-12-19: absence alone, a REST API behind, would have cost a good key). Three
    /// misses, at least half an hour after it went, and its key goes. Anything that can't be read says nothing.
    static func check(account: String) async {
        guard !checking, ChatService.shared.isActiveWallet(account) else { return }
        let list = load(account)
        guard !list.isEmpty else { return }
        checking = true
        defer { checking = false }
        var kept: [Sent] = []
        for var item in list {
            guard Date().timeIntervalSince(item.at) >= 600 else { kept.append(item); continue }
            // on chain: done. Unaskable (the REST API down): nothing learned, and never a miss
            guard let onChain = await ChatService.shared.restHasAcceptedTransaction(txId: item.txId) else { kept.append(item); continue }
            if onChain { continue }
            guard let inputs = item.inputs, !inputs.isEmpty else {
                // nothing to prove a miss with: followed a week, then let go, its key kept (audit 2026-12-20)
                if Date().timeIntervalSince(item.at) < 7 * 86_400 { kept.append(item) }
                continue
            }
            guard NodePoolService.shared.isConnected else { kept.append(item); continue }
            if await NodePoolService.shared.getMempoolEntry(txId: item.txId) != nil { kept.append(item); continue }
            guard let read = try? await NodePoolService.shared.getUtxosByAddressesSourced([account]), !read.fromRest else {
                kept.append(item); continue
            }
            let unspent = Set(read.utxos.map { "\($0.outpoint.transactionId.lowercased()):\($0.outpoint.index)" })
            guard inputs.contains(where: unspent.contains) else { kept.append(item); continue }
            item.misses += 1
            if item.misses >= 3, Date().timeIntervalSince(item.at) >= 1_800, let convId = Data(hexString: item.convId) {
                guard ChatService.shared.isActiveWallet(account) else { return }
                QuantumSafeChatKeyStore.shared.remove(convId: convId)
                AppLog.log("%@", "[QuantumSafe] a setup never landed (\(item.txId.prefix(12))…): its chat key goes, the next text starts again")
                continue
            }
            kept.append(item)
        }
        guard ChatService.shared.isActiveWallet(account) else { return }
        // read again: a setup sent while this looked stays followed (audit 2026-12-20)
        let looked = Set(list.map(\.txId))
        save(kept + load(account).filter { !looked.contains($0.txId) }, account)
    }
}
