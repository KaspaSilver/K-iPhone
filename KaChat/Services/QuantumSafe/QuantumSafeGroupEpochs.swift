import Foundation

/// Which of a group's epochs had their keys sent the quantum-safe way (QUANTUM_SAFE_CHATS.md section 9), per account: the
/// admin's phone notes each one it makes, and every phone notes an epoch whose root it opened from a box (type 4) or, the
/// admin's own copy, a self-sealed one (type 3). So a restored phone knows again from the chain alone. A group is
/// quantum-safe while its current epoch is in here.
@MainActor
enum QuantumSafeGroupEpochs {
    /// Epochs kept per group, newest: only the current one matters, the rest are history.
    private static let keptPerGroup = 64

    private static func key(_ account: String) -> String { "kachat_pq_group_epochs_v1_\(account.lowercased())" }

    private static var cache: (account: String, epochs: [String: [UInt64]])?

    private static func load(_ account: String) -> [String: [UInt64]] {
        let account = account.lowercased()
        if let cache, cache.account == account { return cache.epochs }
        var epochs: [String: [UInt64]] = [:]
        if let saved = UserDefaults.standard.dictionary(forKey: key(account)) {
            for (group, value) in saved {
                if let list = value as? [NSNumber] { epochs[group] = list.map(\.uint64Value) }
            }
        }
        cache = (account, epochs)
        return epochs
    }

    static func contains(_ groupId: String, epoch: UInt64, account: String) -> Bool {
        load(account)[groupId.lowercased()]?.contains(epoch) == true
    }

    static func note(_ groupId: String, epoch: UInt64, account: String) {
        var epochs = load(account)
        let group = groupId.lowercased()
        var list = epochs[group] ?? []
        guard !list.contains(epoch) else { return }
        list.append(epoch)
        list.sort()
        if list.count > keptPerGroup { list.removeFirst(list.count - keptPerGroup) }
        epochs[group] = list
        cache = (account.lowercased(), epochs)
        // a saved value that isn't this shape is never written over (CLAUDE.md, saved lists)
        if let existing = UserDefaults.standard.object(forKey: key(account)), !(existing is [String: Any]) { return }
        UserDefaults.standard.set(epochs.mapValues { $0.map { NSNumber(value: $0) } }, forKey: key(account))
    }

    /// Delete Account.
    static func removeAll(forAccount account: String) {
        UserDefaults.standard.removeObject(forKey: key(account))
        if cache?.account == account.lowercased() { cache = nil }
    }
}
