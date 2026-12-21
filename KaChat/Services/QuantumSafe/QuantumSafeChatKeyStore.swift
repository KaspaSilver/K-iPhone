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
    /// Conversation ids a message named before its setup was read here. Saved: the setup is often read in a later launch.
    private var waiting: Set<String> = []
    private static func waitingKey(_ account: String) -> String { "kachat_pq_waiting_v1_\(account)" }
    /// Anyone can name a conversation that doesn't exist: no more than this are remembered.
    private static let maxWaiting = 500

    private init() {}

    /// The account whose keys are read and written. Follows the signed-in account.
    func setAccount(_ address: String?) {
        lock.withLock {
            let next = address?.lowercased()
            guard next != account else { return }
            account = next
            entries = [:]
            waiting = Set(next.flatMap { UserDefaults.standard.stringArray(forKey: Self.waitingKey($0)) } ?? [])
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
        if takeWaiting(convId: chatKey.convId), let account = lock.withLock({ account }) {
            let peer = chatKey.peer(of: account)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .quantumSafeChatKeyLearned, object: nil, userInfo: ["peer": peer, "account": account])
            }
        }
        return true
    }

    /// A message named a chat key this phone hasn't learned yet.
    func noteWaiting(convId: Data) {
        lock.withLock {
            guard waiting.count < Self.maxWaiting, waiting.insert(convId.hexString).inserted else { return }
            saveWaiting()
        }
    }

    /// Whether a message waited for `convId`; forgets it.
    func takeWaiting(convId: Data) -> Bool {
        lock.withLock {
            guard waiting.remove(convId.hexString) != nil else { return false }
            saveWaiting()
            return true
        }
    }

    private func saveWaiting() {
        guard let account else { return }
        if waiting.isEmpty { UserDefaults.standard.removeObject(forKey: Self.waitingKey(account)) } else {
            UserDefaults.standard.set(Array(waiting), forKey: Self.waitingKey(account))
        }
    }

    /// Delete Account: this account's keys go from the Keychain.
    func removeAll(forAccount address: String) {
        lock.withLock {
            if account == address.lowercased() { entries = [:]; waiting = []; loaded = true }
            UserDefaults.standard.removeObject(forKey: Self.waitingKey(address.lowercased()))
        }
        try? KeychainService.shared.deleteQuantumSafeChatKeys(wallet: address)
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
        guard let data else { return }
        // one entry at a time, so one that can't be read doesn't take the rest with it
        guard let list = try? JSONDecoder().decode([LossyEntry].self, from: data) else {
            unreadable = true
            AppLog.log("%@", "[QuantumSafe] saved chat keys aren't a list: left as they are")
            return
        }
        for entry in list.compactMap(\.entry) { entries[entry.chatKey.convId.hexString] = entry }
    }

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
