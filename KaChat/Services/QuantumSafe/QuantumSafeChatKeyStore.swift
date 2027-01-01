import Foundation

extension Notification.Name {
    /// A chat key a message had waited for: that chat is fetched again (`ChatService.refetchAfterQuantumSafeKey`).
    static let quantumSafeChatKeyLearned = Notification.Name("quantumSafeChatKeyLearned")
}

/// The account's quantum-safe chat keys (`QuantumSafeCipher.ChatKey`), by conversation id. Learned from setups as they're
/// opened, from the chain, so a restored phone learns them again. Kept in the Keychain (`KeychainService`, shared with
/// the push extension). Thread-safe: messages are opened off the main thread.
final class QuantumSafeChatKeyStore: @unchecked Sendable {
    static let shared = QuantumSafeChatKeyStore()

    struct Entry: Codable, Equatable {
        let chatKey: QuantumSafeCipher.ChatKey
        /// When this phone learned it.
        let learnedAtMs: UInt64
    }

    private let lock = NSLock()
    private var account: String?
    private var entries: [String: Entry] = [:]   // convId hex -> entry
    private var loaded = false
    /// The saved item was there but isn't a list: never written over (CLAUDE.md, saved lists); new keys stay in memory.
    private var unreadable = false
    /// The last read of the Keychain threw (the phone locked since it started, an unwrap failing): read again on the next
    /// use, and nothing is saved until one works (audit 2026-12-19: one failed read used to empty the store for the run).
    private var readFailed = false
    /// Conversation ids a message named before its setup was read here, with when that was and from when such a message could
    /// be (`Waiting`). Saved: the setup is often read in a later launch.
    private var waiting: [String: Waiting] = [:]
    private static func waitingKey(_ account: String) -> String { "kachat_pq_waiting_v2_\(account)" }
    private static func oldWaitingKey(_ account: String) -> String { "kachat_pq_waiting_v1_\(account)" }
    /// Anyone can name a conversation that doesn't exist: no more than this are remembered, the oldest going first, and none
    /// longer than `waitingLifeMs` (audit 2026-12-21 L-QS: a full list refused every new one, for good).
    private static let maxWaiting = 500
    private static let waitingLifeMs: UInt64 = 14 * 86_400_000

    struct Waiting {
        /// When this phone first saw a message name it.
        let notedMs: UInt64
        /// The earliest such a message can be: when it was noted, or the day quantum-safe chats began while the account's
        /// catch-up hadn't run (it reads history then). The chat is fetched again from there (audit 2026-12-21 B5).
        let fromMs: UInt64
    }

    private init() {}

    /// The account whose keys are read and written. Follows the signed-in account.
    func setAccount(_ address: String?) {
        lock.withLock {
            let next = address?.lowercased()
            guard next != account else { return }
            account = next
            entries = [:]
            waiting = next.map(Self.loadWaiting) ?? [:]
            loaded = false
            unreadable = false
            readFailed = false
        }
    }

    /// The Keychain couldn't be read just now: what's sealed can't know which chats are quantum-safe, so nothing to one
    /// person is sealed today's way meanwhile (`QuantumSafeSealing`).
    var cannotReadNow: Bool {
        lock.withLock {
            loadIfNeeded()
            return readFailed
        }
    }

    /// A setup this phone sent that never landed: its key goes, so the next text starts a new one
    /// (`QuantumSafeSetupWatch`).
    func remove(convId: Data) {
        lock.withLock {
            loadIfNeeded()
            guard entries.removeValue(forKey: convId.hexString) != nil, loaded, !unreadable, let account else { return }
            save(Array(entries.values), wallet: account)
        }
    }

    /// The account keys are read and written for (lowercase), from any thread.
    var currentAccount: String? { lock.withLock { account } }

    func key(convId: Data) -> QuantumSafeCipher.ChatKey? {
        lock.withLock {
            loadIfNeeded()
            return entries[convId.hexString]?.chatKey
        }
    }

    /// Every key the account has with `peer`, the first learned first.
    func keys(with peer: String) -> [QuantumSafeCipher.ChatKey] {
        let peer = peer.lowercased()
        return lock.withLock {
            loadIfNeeded()
            return entries.values.filter { $0.chatKey.initiator == peer || $0.chatKey.responder == peer }
                .sorted { $0.learnedAtMs < $1.learnedAtMs }.map(\.chatKey)
        }
    }

    /// Everyone the account has a quantum-safe chat with.
    func peers() -> Set<String> {
        lock.withLock {
            loadIfNeeded()
            guard let account else { return [] }
            return Set(entries.values.map { $0.chatKey.peer(of: account) })
        }
    }

    /// Files a key opened from a setup. True when it's new here (and so a message that waited for it can be read now).
    @discardableResult
    func add(_ chatKey: QuantumSafeCipher.ChatKey) -> Bool {
        let isNew: Bool = lock.withLock {
            loadIfNeeded()
            let id = chatKey.convId.hexString
            guard entries[id] == nil, let account,
                  chatKey.initiator == account || chatKey.responder == account else { return false }
            entries[id] = Entry(chatKey: chatKey, learnedAtMs: UInt64(Date().timeIntervalSince1970 * 1000))
            // saved under the lock, so two adds at once can't leave the older list in the Keychain (audit 2026-12-19);
            // never before the saved list was read, which it would write over
            if loaded, !unreadable { save(Array(entries.values), wallet: account) }
            return true
        }
        guard isNew else { return false }
        if let waited = takeWaiting(convId: chatKey.convId), let account = lock.withLock({ account }) {
            let peer = chatKey.peer(of: account)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .quantumSafeChatKeyLearned, object: nil,
                                                userInfo: ["peer": peer, "account": account, "since": waited.fromMs])
            }
        }
        return true
    }

    /// A message named a chat key this phone hasn't learned yet. The first time counts.
    func noteWaiting(convId: Data) {
        let id = convId.hexString
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        lock.withLock {
            guard waiting[id] == nil, let account else { return }
            Self.prune(&waiting, nowMs: nowMs)
            if waiting.count >= Self.maxWaiting, let oldest = waiting.min(by: { $0.value.notedMs < $1.value.notedMs })?.key {
                waiting[oldest] = nil
            }
            // still reading history (the catch-up not done): the message may be from any day since quantum-safe chats began
            let caughtUp = UserDefaults.standard.bool(forKey: ChatService.quantumSafeCaughtUpKey(account))
            // noted now, but the message may be weeks old (a phone back online after a while): read from a month back at most
            // (audit 2026-12-21 review of B5)
            let monthBack = nowMs > 30 * 86_400_000 ? nowMs - 30 * 86_400_000 : 0
            waiting[id] = Waiting(notedMs: nowMs, fromMs: caughtUp ? max(monthBack, ChatService.quantumSafeBeganMs) : ChatService.quantumSafeBeganMs)
            saveWaiting()
        }
    }

    /// What waited for `convId`, if anything; forgets it.
    func takeWaiting(convId: Data) -> Waiting? {
        lock.withLock {
            guard let waited = waiting.removeValue(forKey: convId.hexString) else { return nil }
            saveWaiting()
            return waited
        }
    }

    private static func prune(_ list: inout [String: Waiting], nowMs: UInt64) {
        list = list.filter { nowMs < $0.value.notedMs || nowMs - $0.value.notedMs < waitingLifeMs }
    }

    /// The saved list, as "convId": [noted, from]; a build before 2026-12-21's list of ids is read once as noted now, from the
    /// day quantum-safe chats began.
    private static func loadWaiting(_ account: String) -> [String: Waiting] {
        let defaults = UserDefaults.standard
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        var list: [String: Waiting] = [:]
        for (id, value) in (defaults.dictionary(forKey: waitingKey(account)) as? [String: [NSNumber]]) ?? [:] where value.count == 2 {
            list[id] = Waiting(notedMs: UInt64(clamping: value[0].int64Value), fromMs: UInt64(clamping: value[1].int64Value))
        }
        if let old = defaults.stringArray(forKey: oldWaitingKey(account)) {
            for id in old where list[id] == nil { list[id] = Waiting(notedMs: nowMs, fromMs: ChatService.quantumSafeBeganMs) }
            defaults.removeObject(forKey: oldWaitingKey(account))
            save(list, account: account)
        }
        prune(&list, nowMs: nowMs)
        return list
    }

    private func saveWaiting() {
        guard let account else { return }
        Self.save(waiting, account: account)
    }

    private static func save(_ list: [String: Waiting], account: String) {
        if list.isEmpty { UserDefaults.standard.removeObject(forKey: waitingKey(account)); return }
        UserDefaults.standard.set(list.mapValues { [Int64(clamping: $0.notedMs), Int64(clamping: $0.fromMs)] }, forKey: waitingKey(account))
    }

    /// Delete Account: this account's keys go from the Keychain.
    func removeAll(forAccount address: String) {
        lock.withLock {
            if account == address.lowercased() { entries = [:]; waiting = [:]; loaded = true }
            UserDefaults.standard.removeObject(forKey: Self.waitingKey(address.lowercased()))
            UserDefaults.standard.removeObject(forKey: Self.oldWaitingKey(address.lowercased()))
        }
        try? KeychainService.shared.deleteQuantumSafeChatKeys(wallet: address)
        try? KeychainService.shared.deleteQuantumSafeChatKeys(wallet: address.lowercased() + Self.asideSuffix)
    }

    private func loadIfNeeded() {
        guard !loaded, let account else { return }
        let data: Data?
        do { data = try KeychainService.shared.loadQuantumSafeChatKeys(wallet: account) } catch {
            // locked or unreadable right now: tried again on the next use, and nothing is written over it meanwhile
            readFailed = true
            return
        }
        loaded = true
        readFailed = false
        // keys learned while it couldn't be read are kept and saved with the rest
        let learnedMeanwhile = entries
        defer {
            if !unreadable, entries.count > 0, learnedMeanwhile.keys.contains(where: { _ in true }) {
                save(Array(entries.values), wallet: account)
            }
        }
        guard let data else {
            // None saved here, yet this account's chats count as read for their keys: a phone restored from a backup, which carries
            // that mark and never the Keychain. Read again, once: the empty list saved says so (audit 2027-01-01).
            if UserDefaults.standard.bool(forKey: ChatService.quantumSafeCaughtUpKey(account)),
               let empty = try? JSONEncoder().encode([Entry]()),
               (try? KeychainService.shared.saveQuantumSafeChatKeys(empty, wallet: account)) != nil {
                UserDefaults.standard.removeObject(forKey: ChatService.quantumSafeCaughtUpKey(account))
                UserDefaults.standard.removeObject(forKey: ChatService.quantumSafeReadAgainKey(account))
            }
            return
        }
        // one entry at a time, so one that can't be read doesn't take the rest with it
        guard let list = try? JSONDecoder().decode([LossyEntry].self, from: data) else {
            // a damaged list: kept aside, and every chat read again for its key, as after an import. Left as it was, those chats
            // read as having none for good, and went today's way (audit 2026-12-28)
            AppLog.log("%@", "[QuantumSafe] saved chat keys aren't a list: set aside, reading the chats again for theirs")
            do {
                try KeychainService.shared.saveQuantumSafeChatKeys(data, wallet: account + Self.asideSuffix)
            } catch {
                unreadable = true
                return
            }
            UserDefaults.standard.removeObject(forKey: ChatService.quantumSafeCaughtUpKey(account))
            UserDefaults.standard.removeObject(forKey: ChatService.quantumSafeReadAgainKey(account))
            save(Array(entries.values), wallet: account)
            return
        }
        for entry in list.compactMap(\.entry) { entries[entry.chatKey.convId.hexString] = entry }
    }

    /// A list that couldn't be read is kept under this beside the account's own.
    private static let asideSuffix = "_unreadable"

    private struct LossyEntry: Decodable {
        let entry: Entry?
        init(from decoder: Decoder) throws { entry = try? Entry(from: decoder) }
    }

    private func save(_ list: [Entry], wallet: String) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        do {
            try KeychainService.shared.saveQuantumSafeChatKeys(data, wallet: wallet)
        } catch {
            AppLog.log("%@", "[QuantumSafe] couldn't save chat keys: \(error.localizedDescription)")
        }
    }
}
