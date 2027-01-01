import Foundation

// Quantum-safe private chats in ChatService (QUANTUM_SAFE_CHATS.md). Reading: `ChatService+Decryption` opens every new
// type through `QuantumSafeReader` before today's way.

extension ChatService {
    /// A chat key that messages had waited for came in (its setup was read after them, as on a restored phone, where a
    /// chat's two directions are fetched apart): that chat's cursors go back to its earliest message held unreadable,
    /// and it's fetched again, so the readable copies replace them (`replaceUnreadableMessage`). At most three times a
    /// session per chat (`mayRewindForRecovery`).
    func refetchAfterQuantumSafeKey(peer: String, account: String, waitingSince: UInt64? = nil) {
        guard isActiveWallet(account),
              let conversation = conversations.first(where: { $0.contact.address.lowercased() == peer.lowercased() }) else { return }
        // none held in memory (read in an earlier launch, further back than what's loaded): from a day before the first message
        // was seen waiting, else from when they could first be sent (audit 2026-12-21 B5: always December 18 before)
        let held = conversation.messages.filter {
            ($0.content == ChatMessage.unreadablePlaceholder || ChatMessage.isSentPlaceholder($0.content))
                && $0.blockTime >= Self.quantumSafeBeganMs
        }
        let dayMs: UInt64 = 86_400_000
        let fallback = max(Self.quantumSafeBeganMs, waitingSince.map { $0 > dayMs ? $0 - dayMs : 0 } ?? Self.quantumSafeBeganMs)
        let earliest = held.map(\.blockTime).min() ?? fallback
        let contactAddress = conversation.contact.address
        // rows of this chat read again are written over their stored unreadable copies, outside what's loaded too (L-QS)
        quantumSafeKeyLearnedAt[contactAddress.lowercased()] = UInt64(Date().timeIntervalSince1970 * 1000)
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

    // MARK: - What an older K read past (2026-12-21, found by K Desktop)

    /// 2026-12-18 00:00 UTC: a day before the first quantum-safe message could be sent.
    nonisolated static let quantumSafeBeganMs: UInt64 = 1_797_552_000_000
    nonisolated static func quantumSafeCaughtUpKey(_ account: String) -> String { "kachat_pq_caught_up_v1_\(account.lowercased())" }

    /// A K from before quantum-safe chats filed what it couldn't open as unreadable and moved its cursors past it, the setup with
    /// the chat's key included, so nothing here ever asked for it again. Once per account the next full sync reads every chat from
    /// here, both ways, whatever its cursor says: a cursor moved back could be moved on again by a chat poll already running, and a
    /// chat may have none. Nil once done (`saveOwedCursors`, after that sync's messages are saved), or while the account's keys can't
    /// be read: it would only read past them again.
    func quantumSafeCatchUpFloor(account: String) -> UInt64? {
        guard !userDefaults.bool(forKey: Self.quantumSafeCaughtUpKey(account)),
              QuantumSafeAccount.keys()?.account == account.lowercased(), !QuantumSafeChatKeyStore.shared.cannotReadNow,
              WalletManager.shared.getPrivateKey() != nil else { return nil }
        // the chats an earlier launch already read again (audit 2026-12-21 B5: every launch read them all from here until a
        // full sync succeeded completely)
        if quantumSafeReadAgainLoadedFor != account.lowercased() {
            quantumSafeReadAgainLoadedFor = account.lowercased()
            let saved = userDefaults.stringArray(forKey: Self.quantumSafeReadAgainKey(account)) ?? []
            quantumSafeReadAgain.formUnion(saved)
            quantumSafeReadAgainSavedCount = saved.count
        }
        return Self.quantumSafeBeganMs
    }

    nonisolated static func quantumSafeReadAgainKey(_ account: String) -> String { "kachat_pq_read_again_v1_\(account.lowercased())" }

    /// With the cursors, once the messages are written (`saveOwedCursors`): the chats read again so far, or the catch-up done. The
    /// rows written straight to the store aren't waited for, so they're read back first, waiting up to a second for any not there
    /// yet (audit 2026-12-21 L-QS: the flag could be saved a moment before them).
    func saveQuantumSafeCatchUpState() {
        guard quantumSafeCaughtUpOwed != nil || quantumSafeReadAgain.count != quantumSafeReadAgainSavedCount else {
            // no catch-up under way: nothing to wait for
            if quantumSafeReadAgain.isEmpty { quantumSafeRefiles = [:] }
            return
        }
        let refiles = quantumSafeRefiles
        guard !refiles.isEmpty else { writeQuantumSafeCatchUpState(); return }
        guard !quantumSafeRefilesChecking, let key = messageEncryptionKey() else { return }
        quantumSafeRefilesChecking = true
        let owner = WalletManager.shared.currentWallet?.publicAddress
        Task { [weak self] in
            var patience = 5
            for (txId, content) in refiles {
                while true {
                    guard let self else { return }
                    if await self.messageStore.fetchMessage(txId: txId, decryptionKey: key)?.content == content { break }
                    guard patience > 0 else { break }
                    patience -= 1
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
            guard let self else { return }
            self.quantumSafeRefilesChecking = false
            guard let owner, self.isActiveWallet(owner) else { return }
            for (txId, content) in refiles where self.quantumSafeRefiles[txId] == content { self.quantumSafeRefiles[txId] = nil }
            if self.quantumSafeRefiles.isEmpty { self.writeQuantumSafeCatchUpState() } else { self.saveQuantumSafeCatchUpState() }
        }
    }

    private func writeQuantumSafeCatchUpState() {
        if let account = quantumSafeCaughtUpOwed {
            quantumSafeCaughtUpOwed = nil
            userDefaults.set(true, forKey: Self.quantumSafeCaughtUpKey(account))
            userDefaults.removeObject(forKey: Self.quantumSafeReadAgainKey(account))
            quantumSafeReadAgain = []
            quantumSafeReadAgainSavedCount = 0
            return
        }
        guard let account = quantumSafeReadAgainLoadedFor, !userDefaults.bool(forKey: Self.quantumSafeCaughtUpKey(account)) else { return }
        // entries are "account|cursor key", the account as the sync named it
        let mine = quantumSafeReadAgain.filter { $0.lowercased().hasPrefix(account + "|") }
        userDefaults.set(Array(mine), forKey: Self.quantumSafeReadAgainKey(account))
        quantumSafeReadAgainSavedCount = quantumSafeReadAgain.count
    }

    /// Where a chat's read starts: its own place, or the catch-up's while this alias hasn't been read from there in this run.
    func quantumSafeCatchUpStart(_ start: UInt64, floor: UInt64?, objectKey: String, account: String) -> UInt64 {
        guard let floor, !quantumSafeReadAgain.contains("\(account)|\(objectKey)") else { return start }
        return min(start, quantumSafeReadAgainFrom["\(account)|\(objectKey)"] ?? floor)
    }

    /// A chat direction read for the catch-up: done once it was read to its end. One read stops at 1,000 messages, and a chat with
    /// more never got its key (audit 2027-01-01). False when there's more to read.
    func noteQuantumSafeRead(_ entry: String, reachedEnd: Bool, upTo: UInt64?) -> Bool {
        guard !reachedEnd, let upTo else {
            quantumSafeReadAgain.insert(entry)
            quantumSafeReadAgainFrom[entry] = nil
            return true
        }
        quantumSafeReadAgainFrom[entry] = upTo
        return false
    }

    /// The stored copy of `txId` when it's unreadable and its chat doesn't hold it in memory: the store keeps text it already has, so
    /// `keepReadAgain` has to write the readable one over it.
    func storedUnreadable(txId: String, contactAddress: String) async -> ChatMessage? {
        if conversations.first(where: { $0.contact.address == contactAddress })?.messages.contains(where: { $0.txId == txId }) == true { return nil }
        guard let key = messageEncryptionKey(), let stored = await messageStore.fetchMessage(txId: txId, decryptionKey: key),
              stored.content == ChatMessage.unreadablePlaceholder else { return nil }
        return stored
    }

    /// Only what the chat took as a message: an edit or a reaction was applied and has no row.
    func keepReadAgain(txId: String, contactAddress: String) {
        guard let key = messageEncryptionKey(),
              let row = conversations.first(where: { $0.contact.address == contactAddress })?.messages.last(where: { $0.txId == txId }),
              !row.isHiddenPlaceholder else { return }
        quantumSafeRefiles[txId] = row.content
        messageStore.upsertMessage(row, contactAddress: contactAddress, encryptionKey: key, refile: true)
    }

    /// A message already held readable is never opened again, but it may be the setup its chat's key comes in, held from an imported
    /// archive: without the key, everything after it stays unreadable. So a setup whose key isn't known is opened for that alone.
    func learnQuantumSafeSetup(_ payload: String?, contactAddress: String, isOutgoing: Bool, privateKey: Data?, txId: String) async {
        // a setup is over 1,230 bytes, base64, then hex: anything shorter is passed over without decoding it, and anything whose
        // first bytes aren't a setup's too: a whole photo or voice part was decoded on the main thread every poll (audit 2026-12-21 B2)
        guard let payload, let privateKey, payload.utf8.count > 3_200, Self.startsAsQuantumSafeSetup(payload),
              let text = Data(hexString: payload).flatMap({ String(data: $0, encoding: .utf8) }),
              let sealed = Data(base64Encoded: text.split(separator: ":").last.map(String.init) ?? text),
              let setup = QuantumSafeCipher.parseSetup(sealed), QuantumSafeChatKeyStore.shared.key(convId: setup.convId) == nil else { return }
        if isOutgoing { _ = await decryptSentMessage(payload, contactAddress: contactAddress, privateKey: privateKey, txId: txId) } else {
            _ = await decryptContextualMessage(payload, privateKey: privateKey, counterpart: contactAddress, txId: txId)
        }
    }

    /// Whether a payload (hex of "…:base64") claims to be a setup, from its first 512 bytes: the prefix before the last ":" is short,
    /// and the setup's magic and kind are the first bytes after it.
    nonisolated static func startsAsQuantumSafeSetup(_ payload: String) -> Bool {
        let head = payload.utf8.prefix(1_024)
        guard let bytes = Data(hexString: String(decoding: head.prefix(head.count & ~1), as: UTF8.self)) else { return false }
        let text = String(decoding: bytes, as: UTF8.self)
        let start = text.lastIndex(of: ":").map { text.index(after: $0) } ?? text.startIndex
        let base64 = text[start...].prefix(8)
        guard base64.count == 8, let blob = Data(base64Encoded: String(base64)) else { return false }
        return QuantumSafeCipher.kind(of: blob) == QuantumSafeCipher.Kind.setup.rawValue
    }

    /// Payments an older K filed without the memo it couldn't open get it. After the chats, whose setups carry the keys. False when
    /// they couldn't all be read.
    func fillQuantumSafeMemos(since: UInt64, myAddress: String, privateKey: Data?) async -> Bool {
        for isOutgoing in [false, true] {
            guard let payments = await retryUntilSuccess(
                label: "fetch payments whose memo may be quantum-safe",
                maxAttempts: Self.syncPhaseMaxRetryAttempts,
                // read in full or not at all: a partial answer would mark the catch-up done with memos never filled (audit 2026-12-21 M8)
                operation: { [self] in
                    try await fetchAllPaymentsFromKaspaAPI(for: myAddress, blockTime: since, incoming: !isOutgoing)
                }
            ) else { return false }
            for payment in payments where payment.messagePayload?.isEmpty == false {
                guard isActiveWallet(myAddress) else { return false }
                guard let filed = await findLocalMessage(txId: payment.txId), filed.messageType == .payment,
                      filed.isOutgoing == isOutgoing, !filed.content.contains(" — "),
                      isActiveWallet(myAddress), let key = messageEncryptionKey() else { continue }
                let opened: PaymentPayload?
                if isOutgoing {
                    opened = await decryptSentPayment(payment.messagePayload, contactAddress: payment.receiver, privateKey: privateKey, txId: payment.txId)
                } else if let privateKey, let raw = await decryptPaymentPayloadFromRawPayload(payment.messagePayload, privateKey: privateKey,
                                                                                               counterpart: payment.sender, txId: payment.txId) {
                    opened = raw
                } else {
                    opened = decodePaymentPayload(payment.messagePayload)
                }
                // the same payment with its memo, nothing else about it changed; a tip's card names its poster on lines of its own
                guard let memo = opened?.message, !memo.isEmpty, isActiveWallet(myAddress), !filed.content.contains("\n") else { continue }
                let content = "\(filed.content) — \(memo)"
                let fixed = ChatMessage(
                    id: filed.id, txId: filed.txId, senderAddress: filed.senderAddress, receiverAddress: filed.receiverAddress,
                    content: content, timestamp: filed.timestamp, blockTime: filed.blockTime, acceptingBlock: filed.acceptingBlock,
                    isOutgoing: filed.isOutgoing, messageType: filed.messageType, deliveryStatus: filed.deliveryStatus
                )
                var chat = isOutgoing ? filed.receiverAddress : filed.senderAddress
                if let index = conversations.firstIndex(where: { $0.messages.contains { $0.txId == filed.txId } }) {
                    chat = conversations[index].contact.address
                    updateConversation(at: index) { conversation in
                        if let row = conversation.messages.lastIndex(where: { $0.txId == filed.txId }) { conversation.messages[row] = fixed }
                    }
                }
                quantumSafeRefiles[fixed.txId] = fixed.content
                messageStore.upsertMessage(fixed, contactAddress: chat, encryptionKey: key, refile: true)
            }
        }
        return true
    }

    // MARK: - Sending

    /// Right before something to one person is sealed: still from the account it was written in, and with that account's keys at
    /// hand. Left meanwhile (Log Out, a switch), it was sealed today's way, or as the other account (audit 2027-01-01).
    func refuseIfCannotSeal(as owner: String, wasWalletOnly: Bool = false, pendingTxId: String? = nil, contactAddress: String = "") throws {
        try refuseIfAccountChanged(ownerAddress: owner, currentAddress: WalletManager.shared.currentWallet?.publicAddress ?? "",
                                   pendingTxId: pendingTxId, contactAddress: contactAddress)
        // the same words turned into a wallet-only account meanwhile (Settings), which has no chat keys at hand
        guard WalletOnly.isOn == wasWalletOnly else { throw KasiaError.walletNotFound }
        _ = QuantumSafeAccount.keys()
    }

    /// A phone just restored from its words doesn't know yet which chats are quantum-safe: until `peer`'s was read, what goes to
    /// somebody with a published key never goes today's way (audit 2027-01-01). A text carries a new setup once their key is
    /// known; anything else waits for the chat's own, and is refused when it doesn't come. So is all of it when their key couldn't be
    /// looked up: that's never "no key". Sends go one at a time, so this holds the others: 20 seconds at most.
    func waitForQuantumSafeHistory(with peer: String, carriesSetup: Bool) async throws {
        guard QuantumSafe.sends, !KaChatBot.isBot(peer), let account = WalletManager.shared.currentWallet?.publicAddress,
              peer.lowercased() != account.lowercased(), WalletManager.shared.createdThisLaunch != account,
              quantumSafeCatchUpFloor(account: account) != nil else { return }
        func needsKey() -> Bool {
            isActiveWallet(account) && QuantumSafeChatKeyStore.shared.keys(with: peer).isEmpty && !wasReadForQuantumSafeKeys(peer, account: account)
        }
        guard needsKey() else { return }
        let stillReading = KasiaError.networkError(AppLocalization.string("K is still reading this chat. Try again in a moment."))
        if QuantumSafeKeyDirectory.shared.pinned(peer) == nil {
            let id = "\(account)|\(peer.lowercased())"
            if let failed = quantumSafeLookupFailedAt[id], Date().timeIntervalSince(failed) < 30 { throw stillReading }
            var answer: QuantumSafeKeyDirectory.Lookup?
            Task { @MainActor in answer = await QuantumSafeKeyDirectory.shared.lookup(peer) }
            for _ in 0..<50 where answer == nil { try await Task.sleep(nanoseconds: 200_000_000) }
            switch answer {
            case .key: break
            // no published key: written to as before
            case QuantumSafeKeyDirectory.Lookup.none?: return
            case .unknown, nil:
                guard needsKey() else { return }
                quantumSafeLookupFailedAt[id] = Date()
                throw stillReading
            }
        }
        guard !carriesSetup else { return }
        for _ in 0..<20 {
            guard needsKey() else { return }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        guard needsKey() else { return }
        throw stillReading
    }

    /// Both directions of the chat with `peer` were read since quantum-safe chats began, or all of them were.
    private func wasReadForQuantumSafeKeys(_ peer: String, account: String) -> Bool {
        guard quantumSafeCatchUpFloor(account: account) != nil else { return true }
        let peer = peer.lowercased()
        func read(_ direction: String) -> Bool {
            quantumSafeReadAgain.contains { $0.hasPrefix("\(account)|ctx|\(direction)|") && $0.hasSuffix("|\(peer)") }
        }
        return read("in") && read("out")
    }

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

    private nonisolated static func key(_ account: String) -> String { "kachat_pq_setups_sent_\(account.lowercased())" }
    private static var checking = false

    /// Through `SavedList` (audit 2026-12-21 R): an entry this build can't read is kept as it was, never saved over with [].
    private static func load(_ account: String) -> (items: [Sent], unreadable: [Data]) {
        SavedList.load(Sent.self, key: key(account)) ?? ([], [])
    }

    private static func save(_ list: [Sent], keeping unreadable: [Data], _ account: String) {
        if list.isEmpty, unreadable.isEmpty { UserDefaults.standard.removeObject(forKey: key(account)); return }
        SavedList.save(list, keeping: unreadable, key: key(account))
    }

    /// Delete Account (audit 2026-12-21 L-Push).
    nonisolated static func removeAll(forAccount account: String) {
        UserDefaults.standard.removeObject(forKey: key(account))
    }

    /// A setup went out with `txId`: looked at again in ten minutes, and on every sync after.
    static func sent(convId: Data, txId: String, inputs: [String], account: String) {
        let saved = load(account)
        var list = saved.items.filter { $0.txId != txId.lowercased() }
        list.append(Sent(convId: convId.hexString, txId: txId.lowercased(), at: Date(), inputs: inputs.map { $0.lowercased() }))
        save(Array(list.suffix(200)), keeping: saved.unreadable, account)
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
        let list = load(account).items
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
        let now = load(account)
        save(kept + now.items.filter { !looked.contains($0.txId) }, keeping: now.unreadable, account)
    }
}
