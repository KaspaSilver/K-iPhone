import Foundation

/// The signed-in account's quantum-safe keys, from its words (`QuantumSafeKeys`). Worked out once per account and kept in
/// memory only, as `CovenantKeys` is: the words are in the Keychain already, and the push extension never gets these
/// (it gets chat keys only, `QuantumSafeChatKeyStore`). Nil for a wallet-only account, signed out, or with no words on
/// this phone.
enum QuantumSafeAccount {
    private static var cached: QuantumSafeKeys?

    @MainActor
    static func keys() -> QuantumSafeKeys? {
        let manager = WalletManager.shared
        guard !WalletOnly.isOn, !manager.isLoggedOut, let account = manager.currentWallet?.publicAddress else { return nil }
        QuantumSafeChatKeyStore.shared.setAccount(account)
        if let cached, cached.account == account.lowercased() { return cached }
        guard let phrase = try? manager.getSeedPhrase(),
              var seed = BIP39.shared.mnemonicToSeed(phrase.phrase, passphrase: phrase.passphrase ?? "") else { return nil }
        defer { seed.zeroOut() }
        let keys = QuantumSafeKeys(seed: seed, chattingAddress: account)
        cached = keys
        selfKeyLock.withLock { sealingSelfKey = (keys.account, keys.selfKey) }
        return keys
    }

    /// Log Out, a switch, Delete Account.
    static func reset() {
        cached = nil
        selfKeyLock.withLock { sealingSelfKey = nil }
        QuantumSafeChatKeyStore.shared.setAccount(nil)
    }

    private static let selfKeyLock = NSLock()
    private static var sealingSelfKey: (account: String, key: Data)?

    /// The self key of `account`, once `keys()` worked it out this run, from any thread: what seals a note to itself
    /// (type 3) inside the transaction builder.
    static func selfKey(for account: String) -> Data? {
        selfKeyLock.withLock {
            guard let held = sealingSelfKey, held.account == account.lowercased() else { return nil }
            return held.key
        }
    }
}
