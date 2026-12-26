import Foundation
import CryptoKit

// MARK: - Message reactions (1:1) - see MessageReactionContent/MessageReactionCodec

/// Edits, reactions and payment notices already handled for one account. None of them is a message row, so the open
/// chat's 2 s poll, which reads the last 90 s again, decrypted, saved and applied the newest ones on every pass (audit
/// 2026-12-10 H2). The newest 5,000, each for 15 minutes: the live tail never reaches further back, and a catch-up
/// reading an older one again is harmless.
struct HandledSideTxIds {
    private var owner: String?
    private var handledAt: [String: Date] = [:]
    private var order: [String] = []
    private static let limit = 5_000
    private static let lifetime: TimeInterval = 15 * 60

    func contains(_ txId: String, owner: String?) -> Bool {
        guard let owner, owner == self.owner, let at = handledAt[txId] else { return false }
        return Date().timeIntervalSince(at) < Self.lifetime
    }

    mutating func insert(_ txId: String, owner: String?) {
        guard let owner, !txId.isEmpty else { return }
        if owner != self.owner { self = HandledSideTxIds(); self.owner = owner }
        if handledAt.updateValue(Date(), forKey: txId) == nil { order.append(txId) }
        guard order.count > Self.limit else { return }
        let drop = order.count - Self.limit
        for id in order.prefix(drop) { handledAt.removeValue(forKey: id) }
        order.removeFirst(drop)
    }

    /// Read again in `seconds`, not on the next 2 s pass: a notice whose chain read said nothing is
    /// decrypted and checked at most once a minute (audit 2026-12-10-5 L7).
    mutating func expire(_ txId: String, after seconds: TimeInterval) {
        guard owner != nil, !txId.isEmpty else { return }
        if handledAt.updateValue(Date().addingTimeInterval(seconds - Self.lifetime), forKey: txId) == nil { order.append(txId) }
        guard order.count > Self.limit else { return }
        let drop = order.count - Self.limit
        for id in order.prefix(drop) { handledAt.removeValue(forKey: id) }
        order.removeFirst(drop)
    }

    mutating func removeAll() { self = HandledSideTxIds() }
}

extension ChatService {
    static var handledSideTxIds = HandledSideTxIds()

    /// Whether `txId` is an edit, reaction or notice this account already handled (audit 2026-12-10 H2).
    func isHandledSideTx(_ txId: String) -> Bool {
        Self.handledSideTxIds.contains(txId, owner: WalletManager.shared.currentWallet?.publicAddress)
    }

    func noteHandledSideTx(_ txId: String, owner: String? = nil) {
        Self.handledSideTxIds.insert(txId, owner: owner ?? WalletManager.shared.currentWallet?.publicAddress)
    }

    /// A notice whose chain read came back unknown: read again in a minute, not on every 2 s poll
    /// (audit 2026-12-10-5 L7).
    func retryHandledSideTxLater(_ txId: String) {
        Self.handledSideTxIds.expire(txId, after: 60)
    }

    /// Loads this conversation's reactions from disk into the live in-memory index - called once
    /// per conversation open (`enterConversation`); kept live afterward by `sendReaction`/the
    /// incoming-reaction interception in `addMessageToConversation` updating this same dictionary
    /// directly, rather than a Core Data change-notification round trip for every update.
    func loadReactions(for contactAddress: String) {
        guard let key = messageEncryptionKey() else { return }
        Task { @MainActor in
            // Merged into a copy and assigned once: a key-by-key loop on the @Published
            // dictionary published once per message with reactions, each a full re-render of
            // the thread and the chat list, right as the chat was opening.
            let loaded = await messageStore.fetchReactions(contactAddress: contactAddress, decryptionKey: key)
            var reactions = reactionsByTxId
            // K's own rows (gift requests, gift and invite notes) take no reaction or edit (audit 2026-12-07-4 M1)
            for (targetTxId, snapshots) in loaded where !GiftRequestChat.contains(targetTxId) {
                reactions[targetTxId] = snapshots
            }
            if reactions != reactionsByTxId { reactionsByTxId = reactions }
            // Edits ride the same open: one fetch per conversation, then the live index.
            let edits = await messageStore.fetchEdits(contactAddress: contactAddress, decryptionKey: key)
            var mergedEdits = editsByTxId
            for (targetTxId, edit) in edits where !GiftRequestChat.contains(targetTxId) {
                mergedEdits[targetTxId] = edit
            }
            if mergedEdits != editsByTxId { editsByTxId = mergedEdits }
        }
    }

    // MARK: - Message edits (1:1) - see MessageEditContent/MessageEditCodec

    /// Puts an edit into the live index - newest by block time wins, except that the local
    /// user's own in-flight edit is replaced by its own outcome.
    func applyLocalEdit(_ edit: MessageEditSnapshot) {
        if GiftRequestChat.contains(edit.targetTxId) { return }
        if Self.isSupersededEdit(edit, by: editsByTxId[edit.targetTxId]) { return }
        if editsByTxId[edit.targetTxId] != edit { editsByTxId[edit.targetTxId] = edit }
        // The chat list's preview line too, whichever chat it's in, by the same rule: the thread's
        // index holds only opened chats, so an older edit arriving for a closed chat replaced a
        // newer preview (audit 2026-11-25 C10).
        guard !Self.isSupersededEdit(edit, by: previewEditsByTxId[edit.targetTxId]) else { return }
        if previewEditsByTxId[edit.targetTxId] != edit { previewEditsByTxId[edit.targetTxId] = edit }
    }

    /// Whether `current` (a sent edit of the same message, from a later block, and not this
    /// edit's own outcome) wins over `edit`.
    private static func isSupersededEdit(_ edit: MessageEditSnapshot, by current: MessageEditSnapshot?) -> Bool {
        guard let current else { return false }
        return current.deliveryStatus == .sent && current.blockTime > edit.blockTime
            && current.editTxId != edit.editTxId
    }

    /// Reads the newest edit of every chat's last message into `previewEditsByTxId`, once the
    /// chat list is loaded: an edit made before this launch is otherwise only read when its chat
    /// is opened. Later edits arrive through `applyLocalEdit`.
    func loadPreviewEdits() {
        guard let key = messageEncryptionKey() else { return }
        let targets = conversations.compactMap { $0.lastMessage?.txId }.filter { !$0.isEmpty }
        guard !targets.isEmpty else { return }
        let owner = WalletManager.shared.currentWallet?.publicAddress
        Task { @MainActor in
            let loaded = await messageStore.fetchEdits(targetTxIds: targets, decryptionKey: key)
            guard WalletManager.shared.currentWallet?.publicAddress == owner, !loaded.isEmpty else { return }
            var merged = previewEditsByTxId
            for (targetTxId, edit) in loaded where merged[targetTxId] == nil && !GiftRequestChat.contains(targetTxId) { merged[targetTxId] = edit }
            if merged != previewEditsByTxId { previewEditsByTxId = merged }
        }
    }

    /// `message` as the chat list shows it: with its newest edit applied.
    func messageForPreview(_ message: ChatMessage) -> ChatMessage {
        guard let edit = previewEditsByTxId[message.txId] ?? editsByTxId[message.txId] else { return message }
        return message.replacingContent(MessageEditCodec.apply(edit.text, to: message.content))
    }

    /// An edit envelope that arrived as a message (the contact's, or our own echoed back). It
    /// counts only if the editor sent the message it names: the contact may edit the contact's
    /// messages, this wallet its own - never the other way round, and never someone else's. A
    /// transaction id is public, so naming a message proves nothing about who sent it.
    func applyIncomingEdit(_ edit: MessageEditContent, editorAddress: String, contactAddress: String, editTxId: String, blockTime: Int64) {
        guard let key = messageEncryptionKey(),
              let owner = WalletManager.shared.currentWallet?.publicAddress else { return }
        let editorIsMe = editorAddress == owner
        // K's own rows are this phone's words, never the sender's: an edit naming one would rewrite a gift note's
        // amount or put a link in it (audit 2026-12-07-4 M1).
        if GiftRequestChat.contains(edit.targetTxId) {
            noteHandledSideTx(editTxId, owner: owner)
            return
        }
        Task { @MainActor in
            // A target from this same batch is only in memory until the batch has saved, which
            // `findLocalMessage` covers; one later in the batch hasn't been read yet at all.
            var found = await findLocalMessage(txId: edit.targetTxId)
            if found == nil {
                var waited = 0
                while isSyncInProgress, waited < 60 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    waited += 1
                }
                found = await findLocalMessage(txId: edit.targetTxId)
            }
            guard isActiveWallet(owner), let target = found else { return }
            // Its target is here, so it's settled either way; one whose target hasn't come yet is read again
            // (audit 2026-12-10 H2).
            noteHandledSideTx(editTxId, owner: owner)
            guard target.isOutgoing == editorIsMe,
                  editorIsMe || target.senderAddress.lowercased() == editorAddress.lowercased(),
                  MessageEditCodec.isEditable(target.content),
                  !GiftRequestChat.contains(target.txId) else { return }
            let snapshot = MessageEditSnapshot(targetTxId: edit.targetTxId, text: edit.text, editTxId: editTxId, blockTime: blockTime, deliveryStatus: .sent)
            applyLocalEdit(snapshot)
            messageStore.upsertEdit(targetTxId: edit.targetTxId, contactAddress: contactAddress, text: edit.text, editTxId: editTxId, blockTime: blockTime, encryptionKey: key, deliveryStatus: nil)
        }
    }

    /// Edits one of this wallet's own text messages: applied locally at once (pending), then
    /// sent as an edit envelope through the same contextual-message pipeline as a reaction -
    /// never a visible bubble of its own. Sent (green check) or failed (red) follow.
    func sendEdit(to contact: Contact, target: ChatMessage, text: String) async throws {
        guard let key = messageEncryptionKey(),
              let owner = WalletManager.shared.currentWallet?.publicAddress else { return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, target.isOutgoing, MessageEditCodec.isEditable(target.content) else { return }
        // only a message of this very chat
        guard target.receiverAddress.isEmpty || target.receiverAddress == contact.address else { return }
        if editing(in: contact.address)?.id == target.id { editingMessage = nil }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        applyLocalEdit(MessageEditSnapshot(targetTxId: target.txId, text: clean, editTxId: nil, blockTime: now, deliveryStatus: .pending))
        messageStore.upsertEdit(targetTxId: target.txId, contactAddress: contact.address, text: clean, editTxId: nil, blockTime: now, encryptionKey: key, deliveryStatus: "pending")

        let payload = MessageEditCodec.encode(targetTxId: target.txId, text: clean)
        guard !payload.isEmpty else { return }
        do {
            let txId = try await enqueueOutgoingTxOperation {
                try await self.sendEnvelopeInternal(to: contact, payload: payload, owner: owner)
            }
            // The queue and the send can outlast the account; its results don't go in the next one.
            guard isActiveWallet(owner) else { return }
            applyLocalEdit(MessageEditSnapshot(targetTxId: target.txId, text: clean, editTxId: txId, blockTime: now, deliveryStatus: .sent))
            messageStore.upsertEdit(targetTxId: target.txId, contactAddress: contact.address, text: clean, editTxId: txId, blockTime: now, encryptionKey: key, deliveryStatus: nil)
        } catch {
            AppLog.log("[ChatService] Edit of %@ failed: %@", String(target.txId.prefix(12)), error.localizedDescription)
            guard isActiveWallet(owner) else { throw error }
            applyLocalEdit(MessageEditSnapshot(targetTxId: target.txId, text: clean, editTxId: nil, blockTime: now, deliveryStatus: .failed))
            messageStore.upsertEdit(targetTxId: target.txId, contactAddress: contact.address, text: clean, editTxId: nil, blockTime: now, encryptionKey: key, deliveryStatus: "failed")
            throw error
        }
    }

    /// One encrypted contextual message carrying an envelope (an edit, a payment notice), with no message
    /// row of its own - the same build/submit sequence as `sendReactionInternal`. Returns the txId.
    /// `owner`: the account that asked. This runs from the send queue, possibly after a switch,
    /// and must then be refused rather than signed by whichever account is active by now.
    func sendEnvelopeInternal(to contact: Contact, payload: String, owner: String? = nil) async throws -> String {
        guard let wallet = WalletManager.shared.currentWallet else { throw KasiaError.walletNotFound }
        if let owner, wallet.publicAddress != owner { throw KasiaError.walletNotFound }
        guard let privateKey = WalletManager.shared.getPrivateKey() else { throw KasiaError.keychainError("Could not get private key") }
        guard let recipientPublicKey = KaspaAddress.publicKey(from: contact.address) else { throw KasiaError.invalidAddress }
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: wallet.publicAddress) else { throw KasiaError.invalidAddress }

        ensureRoutingState(for: contact.address, privateKey: privateKey)
        let alias = outgoingAlias(for: contact.address)
        let rpcManager = NodePoolService.shared
        if !rpcManager.isConnected {
            try await rpcManager.connect(network: currentSettings.networkType)
        }
        let utxos = await ripened(try await rpcManager.getUtxosByAddresses([wallet.publicAddress]))
        let candidateUtxos = prepareMessageUtxos(confirmed: utxos)
        guard !candidateUtxos.isEmpty else { throw noSpendableError(utxos) }

        let transaction = try KasiaTransactionBuilder.buildContextualMessageTx(
            from: wallet.publicAddress, to: contact.address, alias: alias, message: payload,
            senderPrivateKey: privateKey, recipientPublicKey: recipientPublicKey, utxos: candidateUtxos, feeOverride: nil
        )
        let spentUtxos = spentMessageUtxos(from: transaction, candidates: candidateUtxos)
        let usesUnconfirmedInputs = spentUtxos.contains { $0.blockDaaScore == 0 }
        let submitted = try await rpcManager.submitTransaction(transaction, allowOrphan: usesUnconfirmedInputs)
        reserveMessageOutpoints(spentUtxos)
        consumePendingUtxos(spentUtxos)
        addPendingOutputs(from: transaction, txId: submitted.txId, senderScriptPubKey: senderScriptPubKey)
        return submitted.txId
    }

    /// Refreshes `latestReactionByContact` for the whole chat list - called from `ChatListView`
    /// on appear/pull-to-refresh, mirroring how `fetchKNSDomainsForAllContacts` keeps the list's
    /// avatars/names warm the same way. Cheap: one Core Data scan across every reaction row, not
    /// per-conversation, since the underlying key is wallet-wide rather than per-contact.
    func refreshLatestReactionPreviews() async {
        let owner = WalletManager.shared.currentWallet?.publicAddress
        // only when a reaction was written since the last read for this account: every return to Chats read every row (audit 2026-12-20)
        let revision = messageStore.reactionRevision
        if let last = lastReactionPreviewRead, last.owner == owner, last.revision == revision { return }
        guard let key = messageEncryptionKey() else { return }
        // none under K's own rows (audit 2026-12-08 L24)
        let latest = await messageStore.fetchLatestReactionPerContact(decryptionKey: key)
            .filter { !GiftRequestChat.contains($0.value.targetTxId) }
        // read for the account signed in when it started: never another's previews (audit 2026-12-08-3 L10)
        guard WalletManager.shared.currentWallet?.publicAddress == owner else { return }
        if messageStore.isStoreLoaded { lastReactionPreviewRead = (owner, revision) }
        await MainActor.run {
            // Runs on every return to the chat list; unchanged, it must not re-render the list.
            if latestReactionByContact != latest { latestReactionByContact = latest }
        }
    }

    /// Applies a reaction to the in-memory index immediately (optimistic UI on send, live update
    /// on receipt) - replaces `reactorAddress`'s previous entry for `targetTxId` if any, since
    /// there's only ever one reaction per (message, reactor).
    func applyLocalReaction(targetTxId: String, reactorAddress: String, emoji: String, deliveryStatus: ChatMessage.DeliveryStatus = .sent, failedAction: String? = nil, blockTime: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        var existing = reactionsByTxId[targetTxId] ?? []
        let snapshot = MessageStore.ReactionSnapshot(targetTxId: targetTxId, reactorAddress: reactorAddress, emoji: emoji, deliveryStatus: deliveryStatus, failedAction: failedAction, blockTime: blockTime)
        // The same reaction again redraws nothing (audit 2026-12-10 H2).
        let mine = existing.filter { $0.reactorAddress == reactorAddress }
        if mine.count == 1, mine[0] == snapshot { return }
        existing.removeAll { $0.reactorAddress == reactorAddress }
        existing.append(snapshot)
        reactionsByTxId[targetTxId] = existing
    }

    func removeLocalReaction(targetTxId: String, reactorAddress: String) {
        guard var existing = reactionsByTxId[targetTxId] else { return }
        existing.removeAll { $0.reactorAddress == reactorAddress }
        if existing.isEmpty {
            reactionsByTxId.removeValue(forKey: targetTxId)
        } else {
            reactionsByTxId[targetTxId] = existing
        }
    }

    /// Reacts to `targetTxId` with `emoji` ("add"), or removes this wallet's existing reaction on
    /// it ("remove"). Unlike `sendMessage`, this never creates a visible pending bubble - the
    /// reaction is applied to the local reactions store immediately (optimistic UI) and the
    /// actual send happens in the background via the same contextual-message pipeline any other
    /// message uses.
    func sendReaction(to contact: Contact, targetTxId: String, emoji: String, action: String) async throws {
        guard let key = messageEncryptionKey(),
              let myAddress = WalletManager.shared.currentWallet?.publicAddress else { return }
        let blockTime = Int64(Date().timeIntervalSince1970 * 1000)

        if action == "add" {
            // Optimistically show the reaction as pending (no icon) - it flips to sent (green
            // checkmark) once the tx submits, or failed (red error + Retry) if it doesn't.
            applyLocalReaction(targetTxId: targetTxId, reactorAddress: myAddress, emoji: emoji, deliveryStatus: .pending)
            messageStore.upsertReaction(
                targetTxId: targetTxId, reactorAddress: myAddress, contactAddress: contact.address,
                emoji: emoji, reactionTxId: nil, blockTime: blockTime, encryptionKey: key, deliveryStatus: "pending"
            )
        } else {
            removeLocalReaction(targetTxId: targetTxId, reactorAddress: myAddress)
            messageStore.removeReaction(targetTxId: targetTxId, reactorAddress: myAddress)
        }

        let payload = MessageReactionCodec.encode(targetTxId: targetTxId, emoji: emoji, action: action)
        guard !payload.isEmpty else { return }

        do {
            try await enqueueOutgoingTxOperation {
                try await self.sendReactionInternal(
                    to: contact, payload: payload, targetTxId: targetTxId,
                    reactorAddress: myAddress, emoji: emoji, action: action, encryptionKey: key
                )
            }
        } catch {
            // The reaction tx failed to send. Flag it failed so the pill shows the red error icon
            // and a "Retry" appears under the message. For a failed "remove" this restores the
            // optimistically-deleted reaction (marked failed) so it isn't silently lost - Retry then
            // re-attempts the removal; for a failed "add" the optimistic reaction is kept, flagged.
            AppLog.log("[ChatService] Reaction %@ %@ on %@ failed: %@",
                       action, emoji, String(targetTxId.prefix(12)), error.localizedDescription)
            guard isActiveWallet(myAddress) else { throw error }
            applyLocalReaction(targetTxId: targetTxId, reactorAddress: myAddress, emoji: emoji, deliveryStatus: .failed, failedAction: action)
            messageStore.upsertReaction(
                targetTxId: targetTxId, reactorAddress: myAddress, contactAddress: contact.address,
                emoji: emoji, reactionTxId: nil, blockTime: blockTime, encryptionKey: key,
                deliveryStatus: "failed", failedAction: action
            )
            throw error
        }
    }

    /// Re-attempts a reaction whose send previously failed. `action` is the failed reaction's
    /// stored `failedAction` ("add"/"remove"), so a failed un-react retries the removal and a failed
    /// react retries the add. Delegates to `sendReaction`, which clears the failed flag optimistically
    /// and re-flags it only if this attempt fails too.
    func retryReaction(to contact: Contact, targetTxId: String, emoji: String, action: String) async throws {
        try await sendReaction(to: contact, targetTxId: targetTxId, emoji: emoji, action: action)
    }

    private func sendReactionInternal(
        to contact: Contact,
        payload: String,
        targetTxId: String,
        reactorAddress: String,
        emoji: String,
        action: String,
        encryptionKey: SymmetricKey
    ) async throws {
        guard let wallet = WalletManager.shared.currentWallet else {
            throw KasiaError.walletNotFound
        }
        // `reactorAddress` is the account that asked; the queue may run this after a switch.
        guard wallet.publicAddress == reactorAddress else {
            throw KasiaError.walletNotFound
        }
        guard let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KasiaError.keychainError("Could not get private key")
        }
        guard let recipientPublicKey = KaspaAddress.publicKey(from: contact.address) else {
            throw KasiaError.invalidAddress
        }
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: wallet.publicAddress) else {
            throw KasiaError.invalidAddress
        }

        ensureRoutingState(for: contact.address, privateKey: privateKey)
        let alias = outgoingAlias(for: contact.address)

        let rpcManager = NodePoolService.shared
        if !rpcManager.isConnected {
            try await rpcManager.connect(network: currentSettings.networkType)
        }

        let utxos = await ripened(try await rpcManager.getUtxosByAddresses([wallet.publicAddress]))
        let candidateUtxos = prepareMessageUtxos(confirmed: utxos)
        guard !candidateUtxos.isEmpty else {
            throw noSpendableError(utxos)
        }

        let transaction = try KasiaTransactionBuilder.buildContextualMessageTx(
            from: wallet.publicAddress,
            to: contact.address,
            alias: alias,
            message: payload,
            senderPrivateKey: privateKey,
            recipientPublicKey: recipientPublicKey,
            utxos: candidateUtxos,
            feeOverride: nil
        )
        let spentUtxos = spentMessageUtxos(from: transaction, candidates: candidateUtxos)
        let usesUnconfirmedInputs = spentUtxos.contains { $0.blockDaaScore == 0 }
        let submitted = try await rpcManager.submitTransaction(transaction, allowOrphan: usesUnconfirmedInputs)

        reserveMessageOutpoints(spentUtxos)
        consumePendingUtxos(spentUtxos)
        addPendingOutputs(from: transaction, txId: submitted.txId, senderScriptPubKey: senderScriptPubKey)

        guard isActiveWallet(reactorAddress) else { return }
        if action == "add" {
            // Success clears any prior failed flag (e.g. this was a Retry) both in memory and on disk.
            applyLocalReaction(targetTxId: targetTxId, reactorAddress: reactorAddress, emoji: emoji, deliveryStatus: .sent, failedAction: nil)
            messageStore.upsertReaction(
                targetTxId: targetTxId, reactorAddress: reactorAddress, contactAddress: contact.address,
                emoji: emoji, reactionTxId: submitted.txId,
                blockTime: Int64(Date().timeIntervalSince1970 * 1000), encryptionKey: encryptionKey,
                deliveryStatus: nil, failedAction: nil
            )
        }
    }

    // MARK: - Search

    /// The words of every message in the chats the list shows, and the bots' (`MessageSearch`). Requests, and blocked and
    /// deleted chats, aren't looked through.
    func searchableMessages() async -> [SearchableMessage] {
        guard let key = messageEncryptionKey() else { return [] }
        var contacts = Set<String>()
        var bots = Set<String>()
        for conversation in conversations {
            let address = conversation.contact.address
            if KaChatBot.isBot(address) {
                bots.insert(address)
                contacts.insert(address)
            } else if isConversationVisibleInChatList(conversation) {
                contacts.insert(address)
            }
        }
        return await messageStore.searchableMessages(contacts: contacts, bots: bots, decryptionKey: key)
    }
}
