import Foundation

/// Which accounts on this device still owe the backup steps (`AccountBackupView`). An account
/// created here starts with it owed, since nobody has seen its seed phrase yet; an imported one
/// never does, since whoever imported it has its seed. Kept for an account's addresses on both
/// networks, so a switch to testnet doesn't lose or bring back the reminder.
///
/// Finishing the backup steps or importing the account also starts a timer: six months later the
/// Backup Hygiene check asks for a few of the words again (`BackupHygieneView`), and passing that or
/// redoing the backup starts it over. An account that has done neither has no timer.
@MainActor
final class AccountBackupStatus: ObservableObject {
    static let shared = AccountBackupStatus()

    private static let storageKey = "kachat_backup_pending_addresses"
    private static let confirmedKey = "kachat_backup_confirmed_at"
    private static let hygieneMonths = 6

    @Published private(set) var pendingAddresses: Set<String>
    /// Address -> when its backup was last finished or checked, in seconds since 1970.
    @Published private(set) var confirmedAt: [String: Double]

    private init() {
        let defaults = UserDefaults.standard
        pendingAddresses = Set(defaults.stringArray(forKey: Self.storageKey) ?? [])
        confirmedAt = (defaults.dictionary(forKey: Self.confirmedKey) as? [String: Double]) ?? [:]
        // K deleted and put back: the accounts' keys are still in the Keychain, and what they owe has to be too, or whoever
        // picked Do Later was never asked again (audit 2026-12-28 M3).
        let kept = Self.readKept()
        if defaults.object(forKey: Self.storageKey) == nil, defaults.object(forKey: Self.confirmedKey) == nil {
            guard let kept else { return }
            pendingAddresses = kept.pending
            confirmedAt = kept.confirmedAt
            defaults.set(Array(pendingAddresses), forKey: Self.storageKey)
            defaults.set(confirmedAt, forKey: Self.confirmedKey)
        } else if kept != Kept(pending: pendingAddresses, confirmedAt: confirmedAt) {
            keep()
        }
    }

    // MARK: The Keychain copy

    private struct Kept: Codable, Equatable {
        var pending: Set<String> = []
        var confirmedAt: [String: Double] = [:]
    }

    private static let keptQuery: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.kachat.app.backupstatus",
                                                   kSecAttrAccount as String: "accounts"]

    /// Nil when there's none, or the Keychain can't say.
    private static func readKept() -> Kept? {
        var item = keptQuery
        item[kSecReturnData as String] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return try? JSONDecoder().decode(Kept.self, from: data)
    }

    private func keep() {
        guard let data = try? JSONEncoder().encode(Kept(pending: pendingAddresses, confirmedAt: confirmedAt)) else { return }
        if SecItemUpdate(Self.keptQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess { return }
        var item = Self.keptQuery
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }

    /// Six months since this account was imported, or its backup last finished or checked.
    func isHygieneDue(_ address: String?, now: Date = Date()) -> Bool {
        guard let address, !isPending(address), let stamp = confirmedAt[address],
              let due = Calendar.current.date(byAdding: .month, value: Self.hygieneMonths,
                                              to: Date(timeIntervalSince1970: stamp)) else { return false }
        return now >= due
    }

    /// The account was imported, the backup steps finished or the words checked: nothing is owed,
    /// and the six months start over.
    func markConfirmed(_ address: String) {
        markDone(address)
        let now = Date().timeIntervalSince1970
        for variant in WalletManager.accountAddressVariants(address) { confirmedAt[variant] = now }
        UserDefaults.standard.set(confirmedAt, forKey: Self.confirmedKey)
        keep()
    }

    /// The account is gone from this device.
    func forget(_ address: String) {
        markDone(address)
        for variant in WalletManager.accountAddressVariants(address) { confirmedAt[variant] = nil }
        UserDefaults.standard.set(confirmedAt, forKey: Self.confirmedKey)
        keep()
    }

    func isPending(_ address: String?) -> Bool {
        guard let address else { return false }
        return pendingAddresses.contains(address)
    }

    func markPending(_ address: String) {
        pendingAddresses.formUnion(WalletManager.accountAddressVariants(address))
        save()
    }

    func markDone(_ address: String) {
        pendingAddresses.subtract(WalletManager.accountAddressVariants(address))
        save()
    }

    private func save() {
        UserDefaults.standard.set(Array(pendingAddresses), forKey: Self.storageKey)
        keep()
    }
}
