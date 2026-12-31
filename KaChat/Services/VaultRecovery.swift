import CryptoKit
import Foundation
import P256K

/// The vault's Recovery Phrase (owner, 2026-12-14): a second 12-word phrase, never the account's words, whose key is the
/// only one that can cancel a vault withdrawal or sweep a vault, and only to the Safe Address, that key's own address.
/// K shows the phrase once to be written down and keeps only its public key: a leaked account phrase or a stolen phone
/// can start a withdrawal but never finish one before the Recovery Phrase cancels it.
///
/// Two keys come from it (owner, 2026-12-14: quantum resistant all through):
/// - the **recovery key**, m/44'/111111'/0'/0/0, which signs cancels and sweeps. A cancel shows it on chain; a quantum
///   computer working it out from there can only push Kaspa to the Safe Address;
/// - the **Safe Address**'s key, m/22'/111111'/0'/0/0: the Safe Address is a script address (contracts/vault_safe.sil) that
///   this key moves anywhere and the account's escape key moves only to the Trusted Address; neither key shows until it spends.
/// Every rule of a vault has its own of each, made from these two (owner, 2026-12-16: `WaitingPeriod.Place`), so a cancel always lands
/// on a new Safe Address and a key shown once is never used again.
/// K moves Kaspa from them with the Recovery Phrase (`planMoveFromSafe`).
///
/// The **Trusted Address** (owner, 2026-12-15) is picked when the vault is made, after the phrase, and is in every one of
/// its contracts: with the Recovery Phrase lost, the account's words take everything there, and nowhere else (I Lost My
/// Recovery Phrase, `WaitingPeriodManager.escapeAll`).
///
/// A phrase and its Trusted Address are a **setup**, numbered (`generation`). One is in use at a time; a reset (`planReset`) begins the
/// next and gives the one before back (owner, 2026-12-16). Everything is restored from the UTXO set with the account's words alone
/// (`VaultData`, `VaultMarker`).
@MainActor
enum VaultRecovery {
    static let wordCount = 12

    /// The two public keys (x-only) a phrase gives, and the Trusted Address's script once picked.
    struct Keys: Equatable {
        let recovery: Data
        let safe: Data
        var trusted: Data = Data()
    }

    /// A new phrase: its words and its two public keys.
    static func make() -> (words: [String], keys: Keys)? {
        guard let phrase = BIP39.shared.generateMnemonic(wordCount: wordCount), let keys = publicKeys(words: phrase.words) else { return nil }
        return (phrase.words, keys)
    }

    private enum Path { case recovery, safe }

    /// A key of the phrase (no passphrase); nil when the words aren't a valid phrase.
    private static func privateKey(words: [String], _ path: Path) -> Data? {
        let phrase = words.map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
        guard BIP39.shared.validateMnemonic(phrase), var seed = BIP39.shared.mnemonicToSeed(phrase) else { return nil }
        defer { seed.zeroOut() }
        let manager = WalletManager.shared
        var node = manager.deriveMasterKey(from: seed)
        let purpose: UInt32 = path == .recovery ? 44 : 22
        for index: UInt32 in [purpose | 0x8000_0000, 111_111 | 0x8000_0000, 0 | 0x8000_0000, 0, 0] {
            node = manager.deriveChildKey(from: node, index: index)
        }
        return node.key
    }

    static func publicKeys(words: [String]) -> Keys? {
        guard let recovery = privateKey(words: words, .recovery).flatMap(WaitingPeriod.publicKey),
              let safe = privateKey(words: words, .safe).flatMap(WaitingPeriod.publicKey) else { return nil }
        return Keys(recovery: recovery, safe: safe)
    }

    /// The words typed for this vault: its recovery key, or nil when they're another phrase's.
    static func recoveryKey(words: [String], matching keys: Keys) -> Data? {
        guard let key = privateKey(words: words, .recovery), WaitingPeriod.publicKey(key) == keys.recovery else { return nil }
        return key
    }

    /// The words typed for this vault: the Safe Address's key, or nil when they're another phrase's.
    static func safeKey(words: [String], matching keys: Keys) -> Data? {
        guard let key = privateKey(words: words, .safe), WaitingPeriod.publicKey(key) == keys.safe else { return nil }
        return key
    }

    /// A Trusted Address typed or scanned: its script, or why it won't do. Never one of this account's own addresses, nor
    /// a vault's: the account's words can always reach those, which is what the Trusted Address is kept apart from.
    static func trustedScript(for address: String, account: String) -> (script: Data?, problem: String?) {
        let typed = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard KaspaAddress.isValidOnActiveNetwork(typed), let script = KaspaAddress.scriptPublicKey(from: typed) else {
            return (nil, AppLocalization.string("That isn't a Kaspa address."))
        }
        let manager = WalletManager.shared
        // the chatting addresses used before this one, and the vaults' own, are the words' too (audit 2026-12-16 S9)
        let variants = WalletManager.accountAddressVariants(account)
        let earlier = variants.flatMap { UserDefaults.standard.stringArray(forKey: "kachat_previous_chatting_addresses_\($0)") ?? [] }
            .flatMap { WalletManager.accountAddressVariants($0) }
        if (variants + earlier).contains(where: { $0.lowercased() == typed }) || manager.isOwnHotAddress(typed)
            || WaitingPeriodManager.shared.isOwnPlace(typed, script: script) || InheritanceManager.shared.isVaultAddress(typed) {
            return (nil, AppLocalization.string("That's one of this account's addresses. Pick one this account's words can't reach, like your KasSigner's."))
        }
        return (script, nil)
    }

    // MARK: This account's

    /// Setups of contracts before 2026-12-31 (testnet only), never read: theirs aren't in K any more.
    private static func oldKeys(_ account: String) -> [String] { ["kachat_vault_recovery_v3_", "kachat_vault_setups_v1_", "kachat_vault_setups_v2_", "kachat_vault_generation_",
                                                                       "kachat_vault_setups_v4_", "kachat_vault_generation_v4_",
                                                                       "kachat_vault_setups_v5_", "kachat_vault_generation_v5_"].map { $0 + account.lowercased() } }
    private static func setupsKey(_ account: String) -> String { "kachat_vault_setups_v6_\(account.lowercased())" }
    private static func generationKey(_ account: String) -> String { "kachat_vault_generation_v6_\(account.lowercased())" }

    /// The setup in use: 0 for the first.
    static func generation(account: String) -> Int { UserDefaults.standard.integer(forKey: generationKey(account)) }
    /// One past the last when every setup was used: never the last again, whose coins are still coming back (audit 2026-12-16 VA-11).
    static func setGeneration(_ value: Int, account: String) {
        UserDefaults.standard.set(min(max(0, value), VaultData.generations), forKey: generationKey(account))
    }
    /// Whether this phone knows how far the account's setups had got.
    static func hasGeneration(account: String) -> Bool { UserDefaults.standard.object(forKey: generationKey(account)) != nil }

    private static func parse(_ saved: String) -> Keys? {
        guard let data = Data(hexString: saved), data.count > 64 else { return nil }
        return Keys(recovery: Data(data.prefix(32)), safe: Data(data[data.startIndex + 32..<data.startIndex + 64]), trusted: Data(data.dropFirst(64)))
    }

    /// Every setup kept on this phone: each one's two public keys and Trusted Address.
    static func setups(account: String) -> [Int: Keys] {
        let saved = UserDefaults.standard.dictionary(forKey: setupsKey(account)) as? [String: String] ?? [:]
        var found: [Int: Keys] = [:]
        for (number, hex) in saved { if let number = Int(number), let keys = parse(hex) { found[number] = keys } }
        return found
    }

    /// The setup in use's, once a vault is made (or found again from the words).
    static func keys(account: String?) -> Keys? { account.flatMap { setups(account: $0)[generation(account: $0)] } }

    static func setKeys(_ keys: Keys, account: String, generation: Int) {
        guard !keys.trusted.isEmpty else { return }
        var saved = UserDefaults.standard.dictionary(forKey: setupsKey(account)) as? [String: String] ?? [:]
        saved["\(generation)"] = (keys.recovery + keys.safe + keys.trusted).hexString
        UserDefaults.standard.set(saved, forKey: setupsKey(account))
    }

    /// A setup let go of (a reset).
    static func forget(account: String, generation: Int) {
        var saved = UserDefaults.standard.dictionary(forKey: setupsKey(account)) as? [String: String] ?? [:]
        saved["\(generation)"] = nil
        UserDefaults.standard.set(saved, forKey: setupsKey(account))
    }

    static func removeAllData(forWalletAddress address: String) {
        for key in oldKeys(address) + [setupsKey(address), generationKey(address)] { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// At most this many vaults in one setup (one marker coin slot each, `VaultMarker`).
    nonisolated static let maxVaults = 32
}
