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
/// - the **Safe Address**'s key, m/22'/111111'/0'/0/0: a quantum-resistant script address (KIP-22, `<key> OP_CHECKSIG`
///   behind its hash, as K's own quantum addresses and KasSigner v1.1's), whose key nothing shows until it spends.
/// K moves Kaspa from the Safe Address with the Recovery Phrase (`moveFromSafe`); a KasSigner can stand in for both keys
/// later with no new contract.
///
/// Both public keys are also kept on chain, sealed to the account's words, so the vault comes back from the words alone
/// (`record`, `restore`): a `kvr:1:` self-send from the Chatting Address. No indexer has a part in it.
@MainActor
enum VaultRecovery {
    static let wordCount = 12
    nonisolated static let recordPrefix = "kvr:1:"

    /// The two public keys (x-only) a phrase gives.
    struct Keys: Equatable {
        let recovery: Data
        let safe: Data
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

    /// The Safe Address of a safe public key, on the network K runs on: a quantum-resistant script address.
    nonisolated static func safeAddress(safeKey: Data) -> String? {
        KachatNamesService.p2shAddress(script: WaitingPeriod.safeScript(safeKey: safeKey))
    }

    // MARK: This account's

    private static func key(_ account: String) -> String { "kachat_vault_recovery_v2_\(account.lowercased())" }

    /// The account's two public keys, once a vault is made (or found again from the words).
    static func keys(account: String?) -> Keys? {
        guard let account, let hex = UserDefaults.standard.string(forKey: key(account)), let data = Data(hexString: hex), data.count == 64 else { return nil }
        return Keys(recovery: data.prefix(32), safe: data.suffix(32))
    }

    static func setKeys(_ keys: Keys, account: String) {
        // a vault made again with a new phrase: its keys aren't on chain yet, whatever the old one's record said
        if self.keys(account: account) != keys {
            UserDefaults.standard.removeObject(forKey: recordedKey(account))
            UserDefaults.standard.removeObject(forKey: recordedWaitsKey(account))
        }
        UserDefaults.standard.set((keys.recovery + keys.safe).hexString, forKey: key(account))
    }

    static func removeAllData(forWalletAddress address: String) {
        UserDefaults.standard.removeObject(forKey: key(address))
        UserDefaults.standard.removeObject(forKey: recordedKey(address))
        UserDefaults.standard.removeObject(forKey: recordedWaitsKey(address))
    }

    // MARK: On chain, sealed to the words

    private static func recordedKey(_ account: String) -> String { "kachat_vault_recovery_recorded_\(account.lowercased())" }

    static func isRecorded(account: String) -> Bool { UserDefaults.standard.bool(forKey: recordedKey(account)) }

    /// The waits picked on the wheel that the newest record on chain lists (owner, 2026-12-14). The button waits
    /// (`WaitingPeriod.choices`) need no listing: the words try every one of them.
    private static func recordedWaitsKey(_ account: String) -> String { "kachat_vault_recorded_waits_\(account.lowercased())" }

    static func recordedWaits(account: String) -> [Int] {
        (UserDefaults.standard.array(forKey: recordedWaitsKey(account)) as? [Int])?.filter(WaitingPeriod.isValid) ?? []
    }

    /// What a record lists: the vault's waits not among the buttons, at most `maxListedWaits`.
    nonisolated static func listed(_ waits: [Int]) -> [Int] {
        Array(Set(waits.filter { !WaitingPeriod.choices.contains($0) && WaitingPeriod.isValid($0) }).sorted().prefix(maxListedWaits))
    }
    nonisolated static let maxListedWaits = 32

    /// No record yet, or a wait picked on the wheel isn't in the newest one.
    static func needsRecord(account: String, waits: [Int]) -> Bool {
        guard isRecorded(account: account) else { return true }
        return !Set(listed(waits)).isSubset(of: Set(recordedWaits(account: account)))
    }

    /// The symmetric key a record is sealed with, from the words (`CovenantKeys`), never the chatting key.
    private nonisolated static func sealingKey(root: Data) -> SymmetricKey { SymmetricKey(data: CovenantKeys.derive(root, "vault-recovery-record", 32)) }

    /// The two keys, then each listed wait as 4 bytes, big-endian (a record from before the wheel has none).
    nonisolated static func recordPayload(keys: Keys, waits: [Int] = [], root: Data) throws -> Data {
        var plain = keys.recovery + keys.safe
        for wait in listed(waits) { withUnsafeBytes(of: UInt32(wait).bigEndian) { plain.append(contentsOf: $0) } }
        let sealed = try AES.GCM.seal(plain, using: sealingKey(root: root))
        guard let combined = sealed.combined else { throw KasiaError.networkError("Couldn't seal the vault record") }
        return Data((recordPrefix + combined.hexString).utf8)
    }

    nonisolated static func openRecord(payloadHex: String, root: Data) -> Keys? { openFullRecord(payloadHex: payloadHex, root: root)?.keys }

    nonisolated static func openFullRecord(payloadHex: String, root: Data) -> (keys: Keys, waits: [Int])? {
        guard let data = Data(hexString: payloadHex), let text = String(data: data, encoding: .utf8), text.hasPrefix(recordPrefix),
              let combined = Data(hexString: String(text.dropFirst(recordPrefix.count))),
              let box = try? AES.GCM.SealedBox(combined: combined),
              let opened = try? AES.GCM.open(box, using: sealingKey(root: root)),
              opened.count >= 64, (opened.count - 64) % 4 == 0, opened.count <= 64 + 4 * maxListedWaits else { return nil }
        let bytes = [UInt8](opened)
        let waits = stride(from: 64, to: bytes.count, by: 4).map { at in
            bytes[at..<at + 4].reduce(0) { ($0 << 8) | Int($1) }
        }.filter(WaitingPeriod.isValid)
        return (Keys(recovery: Data(bytes[0..<32]), safe: Data(bytes[32..<64])), waits)
    }

    /// Saves the public keys on chain, with the waits picked on the wheel: a self-send from the Chatting Address. Once per
    /// account, and again whenever a new wheel wait isn't in the last one.
    static func record(keys: Keys, waits: [Int] = []) async throws {
        let manager = WalletManager.shared
        guard let wallet = manager.currentWallet, let privateKey = manager.getPrivateKey(), let root = CovenantKeys.root() else {
            throw WaitingPeriodManager.Failure.signedOut
        }
        let account = wallet.publicAddress
        guard needsRecord(account: account, waits: waits) else { return }
        let list = Array(Set(listed(waits) + recordedWaits(account: account))).sorted()
        let payload = try recordPayload(keys: keys, waits: list, root: root)
        let utxos = ChatService.shared.unreservedUtxos(try await NodePoolService.shared.getUtxosByAddresses([account]))
        let tx = try KasiaTransactionBuilder.buildPayloadSelfSendTx(from: account, senderPrivateKey: privateKey, utxos: utxos, payload: payload)
        _ = try await NodePoolService.shared.submitTransaction(tx)
        guard manager.currentWallet?.publicAddress == account else { return }
        UserDefaults.standard.set(true, forKey: recordedKey(account))
        UserDefaults.standard.set(listed(list), forKey: recordedWaitsKey(account))
    }

    /// Finds the public key again from the Chatting Address's history (after the words were typed in on a new phone).
    /// True when found, false when the history was read whole and holds none, nil when it couldn't be read.
    static func restore() async -> Bool? {
        guard let account = WalletManager.shared.currentWallet?.publicAddress, let root = CovenantKeys.root() else { return nil }
        if keys(account: account) != nil { return true }
        let history = await ChatService.shared.fetchFullTransactionsResult(for: account, pageSize: 100, maxTransactions: 5_000)
        guard WalletManager.shared.currentWallet?.publicAddress == account else { return nil }
        // the newest record: a vault made again later wins; its wheel waits are every record's for those same keys
        let records = history.transactions
            .sorted { ($0.blockTime ?? 0) > ($1.blockTime ?? 0) }
            .compactMap { tx in tx.payload.flatMap { openFullRecord(payloadHex: $0, root: root) } }
        if let found = records.first?.keys {
            let waits = records.filter { $0.keys == found }.flatMap(\.waits)
            setKeys(found, account: account)
            UserDefaults.standard.set(true, forKey: recordedKey(account))
            UserDefaults.standard.set(listed(waits), forKey: recordedWaitsKey(account))
            return true
        }
        return history.complete && !history.hitCap ? false : nil
    }
}
