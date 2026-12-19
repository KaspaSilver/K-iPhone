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
