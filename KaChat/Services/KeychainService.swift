import Foundation
import Security
import CryptoKit

final class KeychainService {
    static let shared = KeychainService()

    private let serviceName = "com.kachat.app"
    private let keychainAccessGroup: String? = {
        if let prefix = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String,
           !prefix.isEmpty {
            return prefix + "com.kachat.app"
        }
        return nil
    }()
    private let secureEnclaveTag = "com.kachat.app.secure-enclave-key"
    private let secureEnclaveHeader = Data([0x4B, 0x53, 0x45, 0x31]) // "KSE1"

    /// Device identifier derived from SE public key hash (cached)
    private var cachedDeviceId: String?

    private enum KeychainKey: String {
        case seedPhrase = "kachat_seed_phrase"
        case wallet = "kachat_wallet"
        case privateKey = "kachat_private_key"
        case groupBag = "kachat_group_bag"
        /// Group invites waiting for an answer: they hold the group's keys until then.
        case groupInvites = "kachat_group_invites"
        case nextcloudCredentials = "kachat_nextcloud_credentials"
        /// RETIRED with Simple Mode (2026-10-24): only ever deleted.
        case childModePassword = "kachat_child_mode_password"
        /// A random stand-in for the Secure Enclave key hash on hardware that has no Secure
        /// Enclave at all (see `deviceIdentifier()`).
        case deviceIdFallback = "kachat_device_id_fallback"
    }

    private enum SecureEnclaveAlgorithm: UInt8 {
        case eciesCofactorSha256AesGcm = 1
        case eciesStandardSha256AesGcm = 2

        var secKeyAlgorithm: SecKeyAlgorithm {
            switch self {
            case .eciesCofactorSha256AesGcm:
                return .eciesEncryptionCofactorX963SHA256AESGCM
            case .eciesStandardSha256AesGcm:
                return .eciesEncryptionStandardX963SHA256AESGCM
            }
        }
    }

    private init() {}

    // MARK: - Device Identifier

    /// Returns a stable device identifier derived from the Secure Enclave public key hash.
    /// This identifier is unique per device and survives app reinstalls (as long as SE key persists).
    private func deviceIdentifier() throws -> String {
        if let cached = cachedDeviceId {
            return cached
        }

        let seKey: SecKey
        do {
            seKey = try secureEnclavePrivateKey()
        } catch {
            // Only when the hardware has no Secure Enclave at all. A transient failure on a
            // phone that has one must still throw: a stand-in id here would make the real
            // keys look missing and send the user to the recovery screen for nothing.
            guard !SecureEnclave.isAvailable else { throw error }
            AppLog.log("%@", "[Keychain] No Secure Enclave on this device; keys are stored without hardware wrapping")
            if let stored = try load(forKey: .deviceIdFallback), let id = String(data: stored, encoding: .utf8), !id.isEmpty {
                cachedDeviceId = id
                return id
            }
            var bytes = [UInt8](repeating: 0, count: 8)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw error }
            let id = bytes.map { String(format: "%02x", $0) }.joined()
            _ = try save(data: Data(id.utf8), forKey: .deviceIdFallback)
            cachedDeviceId = id
            return id
        }
        guard let publicKey = SecKeyCopyPublicKey(seKey) else {
            throw KasiaError.keychainError("Failed to get SE public key for device ID")
        }

        var error: Unmanaged<CFError>?
        guard let publicKeyData = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw KasiaError.keychainError("Failed to export SE public key")
        }

        // Hash the public key to create a stable, short identifier
        let hash = SHA256.hash(data: publicKeyData)
        let deviceId = hash.prefix(8).map { String(format: "%02x", $0) }.joined()
        cachedDeviceId = deviceId
        return deviceId
    }

    // MARK: - Seed Phrase (Device-specific, SE-wrapped)

    func saveSeedPhrase(_ seedPhrase: SeedPhrase) throws {
        let data = try JSONEncoder().encode(seedPhrase)
        try saveSensitiveData(data, baseKey: .seedPhrase)
    }

    func loadSeedPhrase() throws -> SeedPhrase? {
        guard let data = try loadSensitiveData(baseKey: .seedPhrase) else {
            return nil
        }
        return try JSONDecoder().decode(SeedPhrase.self, from: data)
    }

    func deleteSeedPhrase() throws {
        try deleteSensitiveData(baseKey: .seedPhrase)
    }

    // MARK: - Nextcloud (server + app-password credentials, see NextcloudService)
    //
    // Scoped per wallet account: the key name carries the same SHA256(walletAddress).prefix(8)
    // hex suffix MessageStore uses for its store files, so every account
    // keeps its own Nextcloud login. Entries are device-local (never iCloud-keychain synced),
    // matching the rest of the app's per-account storage.

    func saveGroupInvites(_ data: Data, walletAddress: String) throws {
        try saveSensitiveDataForAccount(data, baseKey: .groupInvites, publicAddress: walletAddress)
    }

    func loadGroupInvites(walletAddress: String) throws -> Data? {
        try loadSensitiveDataForAccount(baseKey: .groupInvites, publicAddress: walletAddress)
    }

    func deleteGroupInvites(walletAddress: String) throws {
        try deleteSensitiveDataForAccount(baseKey: .groupInvites, publicAddress: walletAddress)
    }

    func saveNextcloudCredentials(_ data: Data, walletAddress: String) throws {
        try saveSensitiveDataRaw(data, keyName: Self.nextcloudKeyName(walletAddress: walletAddress))
    }

    func loadNextcloudCredentials(walletAddress: String) throws -> Data? {
        try loadSensitiveDataRaw(keyName: Self.nextcloudKeyName(walletAddress: walletAddress))
    }

    func deleteNextcloudCredentials(walletAddress: String) throws {
        try deleteSensitiveDataRaw(keyName: Self.nextcloudKeyName(walletAddress: walletAddress))
    }

    /// The pre-4.0 single global entry every account shared. Kept only so NextcloudService can
    /// migrate it into the active wallet's scoped entry once, then delete it.
    func loadLegacyNextcloudCredentials() throws -> Data? {
        let data = try load(forKey: .nextcloudCredentials)
        scrubSyncedNextcloudCredentialsIfNeeded()
        return data
    }

    func deleteLegacyNextcloudCredentials() throws {
        try delete(forKey: .nextcloudCredentials)
    }

    private static let syncedNextcloudScrubDoneKey = "kachat_nextcloud_icloud_keychain_scrub_done"

    /// Before this fix, `save(data:forKey:)` passed the `kSecAttrSynchronizable` constant itself
    /// as that attribute's VALUE, which Security reads as "true" - so the global Nextcloud login
    /// (server + app password) went into the iCloud-synced keychain and replicated to every
    /// device on the account. The save paths are device-only now, but a copy already pushed to
    /// iCloud stays there until something deletes it explicitly, so this removes any
    /// synchronizable item for that key once (deletions propagate through iCloud Keychain). It
    /// runs from the legacy load path AFTER the read, so a login that only survives in the
    /// synced copy still gets migrated into the device-only scoped entry first.
    private func scrubSyncedNextcloudCredentialsIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.syncedNextcloudScrubDoneKey) else { return }
        for includeAccessGroup in [true, false] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: KeychainKey.nextcloudCredentials.rawValue,
            ]
            query[kSecAttrSynchronizable as String] = kCFBooleanTrue
            if includeAccessGroup, let accessGroup = keychainAccessGroup {
                query[kSecAttrAccessGroup as String] = accessGroup
            }
            SecItemDelete(query as CFDictionary)
        }
        defaults.set(true, forKey: Self.syncedNextcloudScrubDoneKey)
    }

    /// "kachat_nextcloud_credentials_<hash>" - see `walletHashSuffix`.
    private static func nextcloudKeyName(walletAddress: String) -> String {
        "\(KeychainKey.nextcloudCredentials.rawValue)_\(walletHashSuffix(walletAddress))"
    }

    /// First 8 bytes of SHA256(walletAddress) as hex - the identical derivation MessageStore
    /// uses for its per-wallet store file, so all per-wallet storage shares one suffix scheme.
    static func walletHashSuffix(_ walletAddress: String) -> String {
        let hash = SHA256.hash(data: Data(walletAddress.utf8))
        return hash.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - .kachat commit salts (KachatNamesActions)
    //
    // The 32-byte salt of a pending `.kachat` registration: without it the commit can neither be
    // registered nor cancelled, and anyone who learns it with the name can link the commit to the
    // name before the registration reveals it. Device-only, per wallet, one entry per pending
    // registration (`id` is the registration's UUID).

    func saveKachatCommitSalt(_ salt: Data, id: String, walletAddress: String) throws {
        try saveSensitiveDataRaw(salt, keyName: Self.kachatSaltKeyName(id: id, walletAddress: walletAddress))
    }

    func loadKachatCommitSalt(id: String, walletAddress: String) throws -> Data? {
        try loadSensitiveDataRaw(keyName: Self.kachatSaltKeyName(id: id, walletAddress: walletAddress))
    }

    func deleteKachatCommitSalt(id: String, walletAddress: String) throws {
        try deleteSensitiveDataRaw(keyName: Self.kachatSaltKeyName(id: id, walletAddress: walletAddress))
    }

    /// Every pending .kachat commit salt of a wallet: its account is being removed.
    func deleteAllKachatCommitSalts(walletAddress: String) {
        let prefix = "kachat_names_commit_salt_\(Self.walletHashSuffix(walletAddress.lowercased()))_"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return }
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String, account.hasPrefix(prefix) else { continue }
            try? deleteSensitiveDataRaw(keyName: account)
        }
    }

    private static func kachatSaltKeyName(id: String, walletAddress: String) -> String {
        "kachat_names_commit_salt_\(walletHashSuffix(walletAddress.lowercased()))_\(id)"
    }

    // MARK: - Retired Simple Mode password record
    //
    // Simple Mode left the app on 2026-10-24. Its salted-hash password record is only ever
    // deleted now (`RetiredFeatureCleanup.runOnceV3`).

    func deleteChildModePasswordRecord() throws {
        try deleteSensitiveData(baseKey: .childModePassword)
    }

    // MARK: - Wallet

    func saveWallet(_ wallet: Wallet) throws {
        let data = try JSONEncoder().encode(wallet)
        try save(data: data, forKey: .wallet)
    }

    func loadWallet() throws -> Wallet? {
        guard let data = try load(forKey: .wallet) else {
            return nil
        }
        return try JSONDecoder().decode(Wallet.self, from: data)
    }

    func deleteWallet() throws {
        try delete(forKey: .wallet)
    }

    // MARK: - Private Key (Device-specific, SE-wrapped)

    func savePrivateKey(_ privateKey: Data) throws {
        try saveSensitiveData(privateKey, baseKey: .privateKey)
    }

    func loadPrivateKey() throws -> Data? {
        // Try device-specific storage first
        if let data = try loadSensitiveData(baseKey: .privateKey) {
            return data
        }

        // Migration: try loading from legacy storage
        return try migrateLegacyPrivateKey()
    }

    func deletePrivateKey() throws {
        try deleteSensitiveData(baseKey: .privateKey)
    }

    /// Whether this device holds signing material for the stored wallet. `missing` means both
    /// the private key and the seed phrase were looked up and are not there - the state after
    /// an iPhone restore, when the Secure Enclave key they were wrapped with did not come
    /// along. `unavailable` means the lookup itself failed (keychain not accessible yet, for
    /// instance) and says nothing about whether the keys exist.
    enum KeyMaterialStatus {
        case present
        case missing
        case unavailable(String)
    }

    func keyMaterialStatus() -> KeyMaterialStatus {
        do {
            if try loadPrivateKey() != nil { return .present }
            if try loadSeedPhrase() != nil { return .present }
            return .missing
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    /// Migrate legacy private key from old storage format
    private func migrateLegacyPrivateKey() throws -> Data? {
        // Try shared group first
        if let data = try loadLegacyPrivateKeyData(includeAccessGroup: true) {
            let rawKey: Data
            if data.starts(with: secureEnclaveHeader) {
                rawKey = try unwrapPrivateKey(data)
            } else {
                rawKey = data
            }

            // Save to new device-specific format
            try saveSensitiveData(rawKey, baseKey: .privateKey)
            // Clean up legacy storage
            try? deleteLegacyPrivateKey(includeAccessGroup: true)
            return rawKey
        }

        // Try non-shared group (older legacy)
        guard let legacyData = try loadLegacyPrivateKeyData(includeAccessGroup: false) else {
            return nil
        }

        let rawKey: Data
        if legacyData.starts(with: secureEnclaveHeader) {
            let legacyKey = try secureEnclavePrivateKey(includeAccessGroup: false, createIfMissing: false)
            rawKey = try unwrapPrivateKey(legacyData, using: legacyKey)
            try? deleteSecureEnclaveKey(includeAccessGroup: false)
        } else {
            rawKey = legacyData
        }

        // Save to new device-specific format
        try saveSensitiveData(rawKey, baseKey: .privateKey)
        // Clean up legacy storage
        try? deleteLegacyPrivateKey(includeAccessGroup: false)
        return rawKey
    }

    // MARK: - Clear All

    /// Clears only the active account's default wallet keys, preserving account snapshots.
    func clearCurrentAccountData() throws {
        try deleteSeedPhrase()
        try deleteWallet()
        try deletePrivateKey()
        try? deleteLegacyPrivateKey(includeAccessGroup: true)
        try? deleteLegacyPrivateKey(includeAccessGroup: false)
    }

    func privateKeyStorageStatus() -> String {
        do {
            let deviceId = try deviceIdentifier()
            let deviceKey = "\(KeychainKey.privateKey.rawValue).\(deviceId)"

            guard let data = try loadSensitiveDataRaw(keyName: deviceKey) else {
                // Check legacy storage
                if let legacyData = try loadLegacyPrivateKeyData(includeAccessGroup: true) {
                    if legacyData.starts(with: secureEnclaveHeader) {
                        return "legacy wrapped (needs migration)"
                    }
                    return "legacy raw (needs migration)"
                }
                return "missing"
            }

            if data.starts(with: secureEnclaveHeader) {
                let hasKey = secureEnclaveKeyExists(includeAccessGroup: true)
                return "device-specific wrapped (SE: \(hasKey ? "ok" : "missing"), device: \(deviceId))"
            }

            return "device-specific raw (device: \(deviceId))"
        } catch {
            return "error (\(error.localizedDescription))"
        }
    }

    // MARK: - Per-Account Snapshots (Device-specific, SE-wrapped)

    func saveAccountSnapshot(wallet: Wallet, seedPhrase: SeedPhrase, privateKey: Data) throws {
        let seedData = try JSONEncoder().encode(seedPhrase)
        try saveSensitiveDataForAccount(seedData, baseKey: .seedPhrase, publicAddress: wallet.publicAddress)
        try saveSensitiveDataForAccount(privateKey, baseKey: .privateKey, publicAddress: wallet.publicAddress)
    }

    func loadAccountSnapshot(publicAddress: String) throws -> (seedPhrase: SeedPhrase, privateKey: Data)? {
        guard let seedData = try loadSensitiveDataForAccount(baseKey: .seedPhrase, publicAddress: publicAddress),
              let privateKey = try loadSensitiveDataForAccount(baseKey: .privateKey, publicAddress: publicAddress) else {
            return nil
        }

        let seedPhrase = try JSONDecoder().decode(SeedPhrase.self, from: seedData)
        return (seedPhrase, privateKey)
    }

    /// Whether both of this account's snapshot items are stored, asked without reading or decrypting them: a launch
    /// that already knows what they hold only checks they're still there (audit 2026-12-10-4 H1). Throws when the
    /// Keychain can't answer, which says nothing either way.
    func hasAccountSnapshot(publicAddress: String) throws -> Bool {
        for baseKey in [KeychainKey.seedPhrase, .privateKey] {
            let keyName = try accountScopedKeyName(baseKey: baseKey, publicAddress: publicAddress)
            guard try sensitiveItemExists(keyName: keyName) else { return false }
        }
        return true
    }

    /// `loadSensitiveDataRaw`'s lookup (with the access group, then without), returning no data.
    private func sensitiveItemExists(keyName: String) throws -> Bool {
        for includeAccessGroup in [true, false] {
            var query = genericPasswordQueryForKey(keyName, includeAccessGroup: includeAccessGroup)
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            let status = SecItemCopyMatching(query as CFDictionary, nil)
            switch status {
            case errSecSuccess:
                return true
            case errSecItemNotFound:
                continue
            case errSecMissingEntitlement where includeAccessGroup:
                continue
            default:
                throw KasiaError.keychainError("Failed to look up sensitive data: \(status)")
            }
        }
        return false
    }

    func deleteAccountSnapshot(publicAddress: String) throws {
        try deleteSensitiveDataForAccount(baseKey: .seedPhrase, publicAddress: publicAddress)
        try deleteSensitiveDataForAccount(baseKey: .privateKey, publicAddress: publicAddress)
    }

    /// Every account whose keys are on this phone, read from their items' names: the list of them is a setting, gone when K is deleted,
    /// and the keys aren't (audit 2026-12-17). Nil when the Keychain can't say.
    func accountsWithKeys() -> [String]? {
        var found: Set<String> = []
        for includeAccessGroup in [true, false] {
            var query = genericPasswordQueryForKey("", includeAccessGroup: includeAccessGroup)
            query[kSecAttrAccount as String] = nil
            query[kSecMatchLimit as String] = kSecMatchLimitAll
            query[kSecReturnAttributes as String] = true
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound || (status == errSecMissingEntitlement && includeAccessGroup) { continue }
            guard status == errSecSuccess, let items = result as? [[String: Any]] else { return nil }
            for item in items {
                // seed phrase . device . address
                let parts = (item[kSecAttrAccount as String] as? String ?? "").split(separator: ".")
                guard parts.count == 3, parts[0] == KeychainKey.seedPhrase.rawValue, let mark = parts[2].firstIndex(of: "_") else { continue }
                found.insert(parts[2][..<mark] + ":" + parts[2][parts[2].index(after: mark)...])
            }
        }
        // both of its items, and this device's
        return found.filter { KaspaAddress.isValid($0) && (try? hasAccountSnapshot(publicAddress: $0)) == true }.sorted()
    }

    /// The accounts' names by address, for the same.
    private static let accountNamesKey = "kachat_account_names"
    func saveAccountNames(_ names: [String: String]) {
        guard let data = try? JSONEncoder().encode(names) else { return }
        if names.isEmpty { try? deleteSensitiveDataRaw(keyName: Self.accountNamesKey) } else { try? saveSensitiveDataRaw(data, keyName: Self.accountNamesKey) }
    }
    func loadAccountNames() -> [String: String] {
        (try? loadSensitiveDataRaw(keyName: Self.accountNamesKey)).flatMap { $0 }.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    // MARK: - Group Chat Secrets (Device-specific, SE-wrapped, keyed by groupId)
    //
    // GroupBag holds a group's symmetric key material (groupSeed/groupRootEpoch/blindingKey) -
    // deliberately Keychain-only, never synced anywhere, matching the seed-phrase precedent.
    // A new device won't auto-restore group membership - the admin has to re-add it directly.
    //
    // Per account: two accounts on one device can be in the same group, and each store lists it
    // separately. Bags used to be per device, so deleting one account or leaving the group on it
    // took the key from the other, whose thread then read as empty. A bag from then is still read
    // and copied across, and stays until the group is deleted, since another account here may need it.

    /// The account `loadGroupBag`, `saveGroupBag` and `deleteGroupBag` work on. Follows
    /// `GroupChatService.setCurrentWallet`, the only thing that reads or writes bags.
    private var groupBagWallet: String?

    func setGroupBagWallet(_ address: String?) {
        groupBagCacheLock.withLock {
            groupBagWallet = address?.lowercased()
            groupBagCache.removeAll()
        }
    }

    /// Decoded bags, by group id. `loadGroupBag` is on the group poll's path - every group,
    /// every tick (5s while a group is open), and again per incoming message - and each uncached
    /// call is a Keychain read, a Secure Enclave unwrap and a JSON decode, on the main actor
    /// for its `GroupChatService` callers. The bag only changes through `saveGroupBag` /
    /// `deleteGroupBag` here, which keep this in step; `clearAll` drops it.
    private var groupBagCache: [String: GroupBag] = [:]
    private let groupBagCacheLock = NSLock()

    func saveGroupBag(_ bag: GroupBag) throws {
        guard let wallet = groupBagCacheLock.withLock({ groupBagWallet }) else {
            throw KasiaError.keychainError("No account to save group keys for")
        }
        let data = try JSONEncoder().encode(bag)
        try saveSensitiveDataRaw(tryWrapPrivateKey(data) ?? data, keyName: accountGroupBagKeyName(wallet: wallet, groupId: bag.groupId))
        groupBagCacheLock.withLock {
            if groupBagWallet == wallet { groupBagCache[bag.groupId] = bag }
        }
    }

    /// Nil only when this account has no bag for the group; a Keychain that can't be read throws.
    func loadGroupBag(groupId: String) throws -> GroupBag? {
        let (wallet, cached) = groupBagCacheLock.withLock { (groupBagWallet, groupBagCache[groupId]) }
        if let cached { return cached }
        guard let wallet else { return nil }
        var stored = try loadSensitiveDataForGroup(keyName: accountGroupBagKeyName(wallet: wallet, groupId: groupId))
        if stored == nil, let shared = try loadSensitiveDataForGroup(baseKey: .groupBag, groupId: groupId) {
            stored = shared
            try? saveSensitiveDataRaw(tryWrapPrivateKey(shared) ?? shared, keyName: accountGroupBagKeyName(wallet: wallet, groupId: groupId))
        }
        guard let stored else { return nil }
        let bag = try JSONDecoder().decode(GroupBag.self, from: stored)
        groupBagCacheLock.withLock {
            if groupBagWallet == wallet { groupBagCache[groupId] = bag }
        }
        return bag
    }

    /// Takes the old per-device copy too, or the group's keys would stay behind on this device. An
    /// account here that hasn't copied it yet gets its key back from chain (`GroupChatService`).
    func deleteGroupBag(groupId: String) throws {
        let wallet = groupBagCacheLock.withLock {
            _ = groupBagCache.removeValue(forKey: groupId)
            return groupBagWallet
        }
        if let wallet {
            try deleteSensitiveDataRaw(keyName: accountGroupBagKeyName(wallet: wallet, groupId: groupId))
        }
        try deleteSensitiveDataForGroup(baseKey: .groupBag, groupId: groupId)
    }

    // MARK: - Quantum-safe chat keys (QuantumSafeChatKeyStore)

    /// Each account's quantum-safe chat keys, one item, wrapped by the Secure Enclave as group bags are and in the shared
    /// access group, so the push extension opens protected messages for its banner. They come back from the chain with
    /// the words, so losing them loses nothing.
    func saveQuantumSafeChatKeys(_ data: Data, wallet: String) throws {
        try saveSensitiveDataRaw(tryWrapPrivateKey(data) ?? data, keyName: quantumSafeChatKeysName(wallet: wallet))
    }

    func loadQuantumSafeChatKeys(wallet: String) throws -> Data? {
        try loadSensitiveDataForGroup(keyName: quantumSafeChatKeysName(wallet: wallet))
    }

    func deleteQuantumSafeChatKeys(wallet: String) throws {
        try deleteSensitiveDataRaw(keyName: quantumSafeChatKeysName(wallet: wallet))
    }

    /// `kachat_pq_chats.<device id>.<chatting address, lowercase>`: the push extension reads the same name.
    private func quantumSafeChatKeysName(wallet: String) throws -> String {
        "kachat_pq_chats.\(try deviceIdentifier()).\(wallet.lowercased())"
    }

    private func accountGroupBagKeyName(wallet: String, groupId: String) throws -> String {
        let deviceId = try deviceIdentifier()
        return "\(KeychainKey.groupBag.rawValue).\(deviceId).\(wallet).\(groupId)"
    }

    private func loadSensitiveDataForGroup(baseKey: KeychainKey, groupId: String) throws -> Data? {
        try loadSensitiveDataForGroup(keyName: groupScopedKeyName(baseKey: baseKey, groupId: groupId))
    }

    private func loadSensitiveDataForGroup(keyName: String) throws -> Data? {
        guard let data = try loadSensitiveDataRaw(keyName: keyName) else {
            return nil
        }
        if data.starts(with: secureEnclaveHeader) {
            return try unwrapPrivateKey(data)
        }
        return data
    }

    private func deleteSensitiveDataForGroup(baseKey: KeychainKey, groupId: String) throws {
        let keyName = try groupScopedKeyName(baseKey: baseKey, groupId: groupId)
        try deleteSensitiveDataRaw(keyName: keyName)
    }

    private func groupScopedKeyName(baseKey: KeychainKey, groupId: String) throws -> String {
        let deviceId = try deviceIdentifier()
        return "\(baseKey.rawValue).\(deviceId).\(groupId)"
    }

    // MARK: - Device-Specific Sensitive Data Storage

    /// Saves sensitive data with device-specific key name and SE wrapping
    private func saveSensitiveData(_ data: Data, baseKey: KeychainKey) throws {
        let deviceId = try deviceIdentifier()
        let keyName = "\(baseKey.rawValue).\(deviceId)"

        // Wrap with Secure Enclave
        let wrapped: Data
        if let wrappedData = tryWrapPrivateKey(data) {
            wrapped = wrappedData
        } else {
            // Fallback to raw storage if SE unavailable (the Simulator, an SE error): still a
            // device-only Keychain item, but said in the log rather than silently.
            AppLog.log("%@", "[Keychain] Secure Enclave wrap unavailable; storing \(baseKey.rawValue) as a device-only item without it")
            wrapped = data
        }

        try saveSensitiveDataRaw(wrapped, keyName: keyName)
    }

    /// Loads sensitive data from device-specific storage, unwrapping if needed
    private func loadSensitiveData(baseKey: KeychainKey) throws -> Data? {
        let deviceId = try deviceIdentifier()
        let keyName = "\(baseKey.rawValue).\(deviceId)"

        guard let data = try loadSensitiveDataRaw(keyName: keyName) else {
            return nil
        }

        if data.starts(with: secureEnclaveHeader) {
            return try unwrapPrivateKey(data)
        }

        return data
    }

    /// Deletes sensitive data from device-specific storage
    private func deleteSensitiveData(baseKey: KeychainKey) throws {
        let deviceId = try deviceIdentifier()
        let keyName = "\(baseKey.rawValue).\(deviceId)"
        try deleteSensitiveDataRaw(keyName: keyName)
    }

    private func saveSensitiveDataForAccount(_ data: Data, baseKey: KeychainKey, publicAddress: String) throws {
        let keyName = try accountScopedKeyName(baseKey: baseKey, publicAddress: publicAddress)

        let wrapped: Data
        if let wrappedData = tryWrapPrivateKey(data) {
            wrapped = wrappedData
        } else {
            AppLog.log("%@", "[Keychain] Secure Enclave wrap unavailable; storing an account snapshot's \(baseKey.rawValue) without it")
            wrapped = data
        }

        try saveSensitiveDataRaw(wrapped, keyName: keyName)
    }

    private func loadSensitiveDataForAccount(baseKey: KeychainKey, publicAddress: String) throws -> Data? {
        let keyName = try accountScopedKeyName(baseKey: baseKey, publicAddress: publicAddress)
        guard let data = try loadSensitiveDataRaw(keyName: keyName) else {
            return nil
        }
        if data.starts(with: secureEnclaveHeader) {
            return try unwrapPrivateKey(data)
        }
        return data
    }

    private func deleteSensitiveDataForAccount(baseKey: KeychainKey, publicAddress: String) throws {
        let keyName = try accountScopedKeyName(baseKey: baseKey, publicAddress: publicAddress)
        try deleteSensitiveDataRaw(keyName: keyName)
    }

    private func accountScopedKeyName(baseKey: KeychainKey, publicAddress: String) throws -> String {
        let deviceId = try deviceIdentifier()
        let normalizedAddress = publicAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "_")
        return "\(baseKey.rawValue).\(deviceId).\(normalizedAddress)"
    }

    /// Low-level save for device-specific data (no sync, device-only access)
    private func saveSensitiveDataRaw(_ data: Data, keyName: String) throws {
        let status = Self.upsertDeviceOnly(genericPasswordQueryForKey(keyName, includeAccessGroup: true), data: data)
        if status == errSecMissingEntitlement {
            // Fallback without access group
            let fallbackStatus = Self.upsertDeviceOnly(genericPasswordQueryForKey(keyName, includeAccessGroup: false), data: data)
            guard fallbackStatus == errSecSuccess else {
                throw KasiaError.keychainError("Failed to save sensitive data: \(fallbackStatus)")
            }
            return
        }
        guard status == errSecSuccess else {
            throw KasiaError.keychainError("Failed to save sensitive data: \(status)")
        }
    }

    /// Writes `data` as a device-only, never-synced item without ever deleting the old copy first:
    /// update in place, add only when there is none. A delete-then-add lost the old copy (a seed,
    /// a key) whenever the add failed, e.g. with the phone locked. A legacy synced copy is removed
    /// only once the device-only one is written.
    private static func upsertDeviceOnly(_ baseQuery: [String: Any], data: Data) -> OSStatus {
        var match = baseQuery
        match[kSecAttrSynchronizable as String] = kCFBooleanFalse
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(match as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = match
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status == errSecSuccess {
            var synced = baseQuery
            synced[kSecAttrSynchronizable as String] = kCFBooleanTrue
            SecItemDelete(synced as CFDictionary)
        }
        return status
    }

    /// Low-level load for device-specific data
    private func loadSensitiveDataRaw(keyName: String) throws -> Data? {
        // Try with access group first
        if let data = try loadSensitiveDataRawInternal(keyName: keyName, includeAccessGroup: true) {
            return data
        }
        // Fallback without access group
        return try loadSensitiveDataRawInternal(keyName: keyName, includeAccessGroup: false)
    }

    private func loadSensitiveDataRawInternal(keyName: String, includeAccessGroup: Bool) throws -> Data? {
        var query = genericPasswordQueryForKey(keyName, includeAccessGroup: includeAccessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            return result as? Data
        case errSecItemNotFound:
            return nil
        case errSecMissingEntitlement where includeAccessGroup:
            // The access-group entitlement is the thing that's broken, not the item: let the
            // group-less fallback look for it.
            return nil
        default:
            // -34018 on a group-less query included: the keychain is in a bad state, which says
            // nothing about whether the keys exist. Reading it as "no item" sent people to the
            // recovery screen (keyMaterialStatus .missing) for keys that were still there -
            // the same rule deviceIdentifier() already follows for the Secure Enclave key.
            throw KasiaError.keychainError("Failed to load sensitive data: \(status)")
        }
    }

    /// Low-level delete for device-specific data
    private func deleteSensitiveDataRaw(keyName: String) throws {
        // Delete from both access group and non-access group storage
        let queryWithGroup = genericPasswordQueryForKey(keyName, includeAccessGroup: true)
        let status1 = SecItemDelete(queryWithGroup as CFDictionary)

        let queryWithoutGroup = genericPasswordQueryForKey(keyName, includeAccessGroup: false)
        let status2 = SecItemDelete(queryWithoutGroup as CFDictionary)

        // Success if either succeeds or item not found
        let success1 = status1 == errSecSuccess || status1 == errSecItemNotFound || status1 == errSecMissingEntitlement
        let success2 = status2 == errSecSuccess || status2 == errSecItemNotFound || status2 == errSecMissingEntitlement

        guard success1 && success2 else {
            throw KasiaError.keychainError("Failed to delete sensitive data: \(status1), \(status2)")
        }
    }

    /// Generic password query for arbitrary key name
    private func genericPasswordQueryForKey(_ keyName: String, includeAccessGroup: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: keyName,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        if includeAccessGroup, let accessGroup = keychainAccessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    // MARK: - Legacy Storage Helpers (for migration)

    private func loadLegacyPrivateKeyData(includeAccessGroup: Bool) throws -> Data? {
        var query = genericPasswordQuery(for: .privateKey, includeAccessGroup: includeAccessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            return result as? Data
        case errSecItemNotFound:
            return nil
        case errSecMissingEntitlement where includeAccessGroup:
            return nil // see loadSensitiveDataRawInternal
        default:
            throw KasiaError.keychainError("Failed to load legacy private key: \(status)")
        }
    }

    private func deleteLegacyPrivateKey(includeAccessGroup: Bool) throws {
        let query = genericPasswordQuery(for: .privateKey, includeAccessGroup: includeAccessGroup)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound || status == errSecMissingEntitlement else {
            throw KasiaError.keychainError("Failed to delete legacy private key: \(status)")
        }
    }

    // MARK: - Private Helpers

    @discardableResult
    private func save(data: Data, forKey key: KeychainKey) throws -> Bool {
        // Update in place, add only when missing: never delete the old copy first.
        let status = Self.upsertDeviceOnly(genericPasswordQuery(for: key, includeAccessGroup: true), data: data)
        if status == errSecMissingEntitlement {
            try saveLegacy(data: data, forKey: key)
            return false
        }
        guard status == errSecSuccess else {
            throw KasiaError.keychainError("Failed to save to keychain: \(status)")
        }
        return true
    }

    private func secureEnclaveKeyExists(includeAccessGroup: Bool) -> Bool {
        let tagData = secureEnclaveTag.data(using: .utf8) ?? Data()
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tagData,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
        ]
        if includeAccessGroup, let accessGroup = keychainAccessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        let status = SecItemCopyMatching(query as CFDictionary, nil)
        if status == errSecMissingEntitlement {
            return false
        }
        return status == errSecSuccess
    }

    private func load(forKey key: KeychainKey) throws -> Data? {
        if let data = try load(forKey: key, includeAccessGroup: true) {
            return data
        }
        if let legacy = try load(forKey: key, includeAccessGroup: false) {
            do {
                let savedToShared = try save(data: legacy, forKey: key)
                if savedToShared {
                    try? delete(forKey: key, includeAccessGroup: false)
                }
            } catch {
                // Ignore migration failures; return legacy data.
            }
            return legacy
        }
        return nil
    }

    private func load(forKey key: KeychainKey, includeAccessGroup: Bool) throws -> Data? {
        var query = genericPasswordQuery(for: key, includeAccessGroup: includeAccessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            return result as? Data
        case errSecItemNotFound, errSecMissingEntitlement:
            return nil
        default:
            throw KasiaError.keychainError("Failed to load from keychain: \(status)")
        }
    }

    private func delete(forKey key: KeychainKey) throws {
        try delete(forKey: key, includeAccessGroup: true)
        try? delete(forKey: key, includeAccessGroup: false)
    }

    private func tryWrapPrivateKey(_ privateKey: Data) -> Data? {
        do {
            return try wrapPrivateKey(privateKey)
        } catch {
            return nil
        }
    }

    private func wrapPrivateKey(_ privateKey: Data, using key: SecKey? = nil) throws -> Data {
        let securePrivateKey = try key ?? secureEnclavePrivateKey()
        guard let publicKey = SecKeyCopyPublicKey(securePrivateKey) else {
            throw KasiaError.keychainError("Failed to access Secure Enclave public key")
        }

        let (algorithmId, algorithm) = try preferredAlgorithm(for: publicKey, operation: .encrypt)

        var error: Unmanaged<CFError>?
        guard let encrypted = SecKeyCreateEncryptedData(
            publicKey,
            algorithm,
            privateKey as CFData,
            &error
        ) as Data? else {
            throw KasiaError.keychainError("Secure Enclave encryption failed")
        }

        var wrapped = secureEnclaveHeader
        wrapped.append(algorithmId)
        wrapped.append(encrypted)
        return wrapped
    }

    private func unwrapPrivateKey(_ wrapped: Data, using key: SecKey? = nil) throws -> Data {
        guard wrapped.count > secureEnclaveHeader.count + 1 else {
            throw KasiaError.keychainError("Invalid wrapped private key data")
        }

        let algorithmId = wrapped[secureEnclaveHeader.count]
        let encrypted = wrapped.dropFirst(secureEnclaveHeader.count + 1)

        guard let algorithm = SecureEnclaveAlgorithm(rawValue: algorithmId)?.secKeyAlgorithm else {
            throw KasiaError.keychainError("Unknown Secure Enclave algorithm")
        }

        let securePrivateKey = try key ?? secureEnclavePrivateKey()
        guard SecKeyIsAlgorithmSupported(securePrivateKey, .decrypt, algorithm) else {
            throw KasiaError.keychainError("Secure Enclave algorithm not supported for decryption")
        }

        var error: Unmanaged<CFError>?
        guard let decrypted = SecKeyCreateDecryptedData(
            securePrivateKey,
            algorithm,
            encrypted as CFData,
            &error
        ) as Data? else {
            throw KasiaError.keychainError("Secure Enclave decryption failed")
        }

        return decrypted
    }

    private func preferredAlgorithm(for key: SecKey, operation: SecKeyOperationType) throws -> (UInt8, SecKeyAlgorithm) {
        let preferred: [SecureEnclaveAlgorithm] = [
            .eciesCofactorSha256AesGcm,
            .eciesStandardSha256AesGcm,
        ]

        for algorithm in preferred {
            let secAlgorithm = algorithm.secKeyAlgorithm
            if SecKeyIsAlgorithmSupported(key, operation, secAlgorithm) {
                return (algorithm.rawValue, secAlgorithm)
            }
        }

        throw KasiaError.keychainError("No supported Secure Enclave encryption algorithm")
    }

    private func secureEnclavePrivateKey(includeAccessGroup: Bool = true, createIfMissing: Bool = true) throws -> SecKey {
        let tagData = secureEnclaveTag.data(using: .utf8) ?? Data()
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tagData,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecReturnRef as String: true,
        ]
        if includeAccessGroup, let accessGroup = keychainAccessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            guard let keyRef = result else {
                throw KasiaError.keychainError("Secure Enclave key retrieval failed")
            }
            guard CFGetTypeID(keyRef) == SecKeyGetTypeID() else {
                throw KasiaError.keychainError("Secure Enclave key retrieval failed")
            }
            return unsafeBitCast(keyRef, to: SecKey.self)
        case errSecItemNotFound:
            guard createIfMissing else {
                throw KasiaError.keychainError("Secure Enclave key not found")
            }
            return try createSecureEnclavePrivateKey(tagData: tagData, includeAccessGroup: includeAccessGroup)
        case errSecMissingEntitlement:
            if includeAccessGroup {
                return try secureEnclavePrivateKey(includeAccessGroup: false, createIfMissing: createIfMissing)
            }
            throw KasiaError.keychainError("Secure Enclave key lookup failed: \(status)")
        default:
            throw KasiaError.keychainError("Secure Enclave key lookup failed: \(status)")
        }
    }

    private func createSecureEnclavePrivateKey(tagData: Data, includeAccessGroup: Bool) throws -> SecKey {
        var error: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            [.privateKeyUsage],
            &error
        ) else {
            throw KasiaError.keychainError("Secure Enclave access control creation failed")
        }

        var privateKeyAttrs: [String: Any] = [
            kSecAttrIsPermanent as String: true,
            kSecAttrApplicationTag as String: tagData,
            kSecAttrAccessControl as String: accessControl,
        ]
        if includeAccessGroup, let accessGroup = keychainAccessGroup {
            privateKeyAttrs[kSecAttrAccessGroup as String] = accessGroup
        }

        var attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecPrivateKeyAttrs as String: privateKeyAttrs,
        ]
        if includeAccessGroup, let accessGroup = keychainAccessGroup {
            attributes[kSecAttrAccessGroup as String] = accessGroup
        }

        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw KasiaError.keychainError("This iPhone couldn't create the secure key that protects your wallet. Restart it and try again.")
        }

        return privateKey
    }

    private func deleteSecureEnclaveKey(includeAccessGroup: Bool) throws {
        let tagData = secureEnclaveTag.data(using: .utf8) ?? Data()
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tagData,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
        ]
        if includeAccessGroup, let accessGroup = keychainAccessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        let status = SecItemDelete(query as CFDictionary)
        if status == errSecMissingEntitlement {
            return
        }
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KasiaError.keychainError("Failed to delete Secure Enclave key: \(status)")
        }
    }

    private func delete(forKey key: KeychainKey, includeAccessGroup: Bool) throws {
        let query = genericPasswordQuery(for: key, includeAccessGroup: includeAccessGroup)

        let status = SecItemDelete(query as CFDictionary)
        if status == errSecMissingEntitlement {
            return
        }
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KasiaError.keychainError("Failed to delete from keychain: \(status)")
        }
    }

    private func saveLegacy(data: Data, forKey key: KeychainKey) throws {
        let status = Self.upsertDeviceOnly(genericPasswordQuery(for: key, includeAccessGroup: false), data: data)
        guard status == errSecSuccess else {
            throw KasiaError.keychainError("Failed to save to keychain: \(status)")
        }
    }

    private func genericPasswordQuery(for key: KeychainKey, includeAccessGroup: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: key.rawValue,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        if includeAccessGroup, let accessGroup = keychainAccessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }
}
