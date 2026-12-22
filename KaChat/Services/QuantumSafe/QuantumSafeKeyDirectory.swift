import Foundation

/// The switch for sending quantum-safe chats: publishing this account's key record and sealing messages the new way.
/// **On, mainnet and testnet** (owner, 2026-12-19: "start this on mainnet"), ahead of K Android, K Desktop and the
/// extension reading the new messages: until they do, a quantum-safe message is "[Encrypted message]" there, the same
/// person's other devices included. A chat only turns quantum-safe with someone whose updated K published a key record.
/// Reading is always on.
enum QuantumSafe {
    static var sends: Bool {
        #if DEBUG
        // to see a build that doesn't send them
        if ProcessInfo.processInfo.environment["KACHAT_PQ_SENDS"] == "0" { return false }
        #endif
        return true
    }
}

/// Others' published quantum-safe keys (QUANTUM_SAFE_CHATS.md, sections 5.2 and 5.3): read from the indexer's
/// self-stash list for the address (`pq_key`), the chain's history when it's down. Only a record both of whose signatures
/// check for that address counts. The first one found is pinned for good; a later one replaces it only as a key change
/// signed by the pinned key's ML-DSA key, which a quantum computer can't forge.
@MainActor
final class QuantumSafeKeyDirectory {
    static let shared = QuantumSafeKeyDirectory()

    enum Lookup: Equatable {
        case key(QuantumSafeKeyRecord)
        /// Read, and no record there.
        case none
        /// Couldn't be read: never taken as "no key".
        case unknown
    }

    /// Before 2026-12-21 every pin was in this one setting, shared by every account, never capped or removed (audit
    /// 2026-12-21 M10: about 13 KB a person, toward UserDefaults' 4 MB). Now a file a person, in a folder per account
    /// (`pinFolder`): read when first asked for, at most `maxPins` kept (the least recently used go), removed with the account.
    /// A pin that goes is found again on chain, the same first record.
    private let oldPinsKey = "kachat_pq_key_pins_v1"
    nonisolated private static let maxPins = 1_000
    /// The account `pins` and `pinMisses` are for (lowercase).
    private var pinsAccount: String?
    private var pins: [String: QuantumSafeKeyRecord] = [:]
    /// Addresses with no pin file, so `pinned` doesn't read the disk for them again.
    private var pinMisses: Set<String> = []
    /// Pins whose file was marked used in this run (the least recently used go first).
    private var pinsTouched: Set<String> = []
    /// Addresses read with no record, and when: asked again after an hour (a day until the live test of 2026-12-19: an admin
    /// whose K stayed open didn't upgrade a group, nor a text start a setup, for a day after the other side updated).
    private var noneAt: [String: Date] = [:]
    private var inFlight: [String: Task<Lookup, Never>] = [:]
    private static let recheckNone: TimeInterval = 3600

    /// `address`'s key, from the pin when there is one (`refresh` reads the chain again for a key change).
    func lookup(_ address: String, refresh: Bool = false) async -> Lookup {
        let address = address.lowercased()
        if !refresh, let pinned = pinnedRecord(address) { return .key(pinned) }
        if !refresh, let at = noneAt[address], Date().timeIntervalSince(at) < Self.recheckNone { return .none }
        if let running = inFlight[address] { return await running.value }
        let task = Task { await self.read(address) }
        inFlight[address] = task
        let result = await task.value
        inFlight[address] = nil
        return result
    }

    /// The pinned key, with nothing read.
    func pinned(_ address: String) -> QuantumSafeKeyRecord? {
        pinnedRecord(address.lowercased())
    }

    /// Someone's message came in: a "no key" answer is asked again then (they may have just updated).
    func forgetNone(_ address: String) { noneAt[address.lowercased()] = nil }

    private func read(_ address: String) async -> Lookup {
        let owner = currentPinsAccount
        let items: [SelfStashResponse]
        do {
            items = try await KasiaAPIClient.shared.getSelfStashReportingEnd(owner: address, scope: QuantumSafeKeyRecord.scope).items
        } catch {
            return pinnedRecord(address).map { .key($0) } ?? .unknown
        }
        // pinned in the account that asked, never the one signed in since
        guard owner == currentPinsAccount else { return .unknown }
        // earliest on chain first: the first valid record is the one pinned
        let mine = items.filter { $0.owner.lowercased() == address }.sorted { a, b in
            let ta = a.blockTime ?? .max, tb = b.blockTime ?? .max
            return ta != tb ? ta < tb : a.txId < b.txId
        }
        let found: [QuantumSafeKeyRecord] = mine.compactMap { item in
            guard let hex = item.stashedData else { return nil }
            return QuantumSafeKeyRecord(stashedHex: hex)
        }
        let chosen = Self.choose(found, pinned: pinnedRecord(address), address: address)
        guard let chosen else {
            noneAt[address] = Date()
            return .none
        }
        if pinnedRecord(address) != chosen {
            pins[address] = chosen
            pinMisses.remove(address)
            savePin(chosen, for: address)
        }
        return .key(chosen)
    }

    /// The pinned record, or the earliest valid first record, then each key change signed by the key before it, in kid
    /// order. A later record with a kid already seen is ignored (section 5.3).
    nonisolated static func choose(_ records: [QuantumSafeKeyRecord], pinned: QuantumSafeKeyRecord?, address: String) -> QuantumSafeKeyRecord? {
        var current = pinned ?? records.first { $0.kid == 0 && $0.isValid(for: address) }
        guard var key = current else { return nil }
        while let next = records.first(where: { $0.kid == key.kid + 1 && $0.isValid(for: address, previousSigningKey: key.signingPublicKey) }) {
            key = next
            current = next
        }
        return current
    }

    // MARK: - Pins on disk (audit 2026-12-21 M10)

    private var currentPinsAccount: String? { WalletManager.shared.currentWallet?.publicAddress.lowercased() }

    nonisolated private static func hashName(_ text: String) -> String {
        CryptoUtils.sha256(Data(text.lowercased().utf8)).prefix(8).hexString
    }

    /// Application Support/QuantumSafe/KeyPins/<account's hash>.
    nonisolated private static func pinFolder(account: String) -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("QuantumSafe/KeyPins/\(hashName(account))", isDirectory: true)
    }

    /// The cache follows the signed-in account; the first account to read pins takes the old shared setting's, which goes.
    private func pinsFollowAccount() -> String? {
        let account = currentPinsAccount
        guard account != pinsAccount else { return account }
        pinsAccount = account
        pins = [:]
        pinMisses = []
        pinsTouched = []
        guard let account, let folder = Self.pinFolder(account: account) else { return account }
        // a value that isn't this shape is left as it is (CLAUDE.md, saved lists)
        if let old = UserDefaults.standard.dictionary(forKey: oldPinsKey) as? [String: String] {
            let records = old.compactMapValues { QuantumSafeKeyRecord(stashedHex: $0)?.encoded }
            for (address, data) in records {
                if let record = QuantumSafeKeyRecord(encoded: data) { pins[address.lowercased()] = record }
            }
            UserDefaults.standard.removeObject(forKey: oldPinsKey)
            // every saved account's, as the setting was shared: none of them loses its pins (audit 2026-12-21 review of M10)
            let folders = Set([folder] + WalletManager.shared.savedAccounts.compactMap { Self.pinFolder(account: $0.publicAddress) })
            Task.detached(priority: .utility) {
                for folder in folders {
                    for (address, data) in records { Self.writePin(data, address: address, folder: folder) }
                    Self.prunePins(in: folder)
                }
            }
        }
        return account
    }

    /// From memory, else the account's file for `address` (lowercase).
    private func pinnedRecord(_ address: String) -> QuantumSafeKeyRecord? {
        let account = pinsFollowAccount()
        if let pinned = pins[address] {
            touchPin(address)
            return pinned
        }
        guard let account, !pinMisses.contains(address), let folder = Self.pinFolder(account: account) else { return nil }
        let url = folder.appendingPathComponent(Self.hashName(address) + ".pin")
        guard let data = try? Data(contentsOf: url) else {
            pinMisses.insert(address)
            return nil
        }
        guard let record = QuantumSafeKeyRecord(encoded: data) else {
            // never written over: kept aside, and the key is read from the chain again
            SavedList.setAside(fileAt: url)
            pinMisses.insert(address)
            return nil
        }
        pins[address] = record
        touchPin(address)
        return record
    }

    /// Marks a pin used, once a run, so the least recently used go first.
    private func touchPin(_ address: String) {
        guard let account = pinsAccount, pinsTouched.insert(address).inserted, let folder = Self.pinFolder(account: account) else { return }
        let url = folder.appendingPathComponent(Self.hashName(address) + ".pin")
        Task.detached(priority: .utility) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
    }

    private func savePin(_ record: QuantumSafeKeyRecord, for address: String) {
        // never for an account deleted meanwhile: its folder would come back (audit 2026-12-21 review of M10)
        guard let account = pinsAccount, account == currentPinsAccount, let folder = Self.pinFolder(account: account) else { return }
        pinsTouched.insert(address)
        let data = record.encoded
        Task.detached(priority: .utility) {
            Self.writePin(data, address: address, folder: folder)
            Self.prunePins(in: folder)
        }
    }

    nonisolated private static func writePin(_ data: Data, address: String, folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: folder.appendingPathComponent(hashName(address) + ".pin"), options: .atomic)
    }

    /// Past `maxPins`, the least recently used go.
    nonisolated private static func prunePins(in folder: URL) {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)
            .filter({ $0.pathExtension == "pin" }), files.count > maxPins else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast) }
        for (url, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(files.count - maxPins) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// The last account deleted: the old shared setting, if no account read it in.
    nonisolated static func removeSharedPins() {
        UserDefaults.standard.removeObject(forKey: "kachat_pq_key_pins_v1")
    }

    /// Delete Account: the account's pins, everyone it looked up.
    func removeAll(forAccount address: String) {
        let account = address.lowercased()
        if pinsAccount == account {
            pins = [:]
            pinMisses = []
            pinsTouched = []
            pinsAccount = nil
        }
        if let folder = Self.pinFolder(account: account) { try? FileManager.default.removeItem(at: folder) }
    }
}

/// One publish at a time.
@MainActor
private enum QuantumSafeKeyPublishing {
    static var running = false
    /// A try that didn't publish (nothing to pay with, a read that failed) waits before the next: every sync re-read the
    /// directory and the coins for an unfunded account (audit 2026-12-20). In memory, per account.
    static var notBefore: [String: Date] = [:]
    static let rest: TimeInterval = 10 * 60
}

extension ChatService {
    /// Set once this account's key record is on chain (published here, or found there).
    nonisolated static func quantumSafeKeyPublishedKey(_ account: String) -> String {
        "kachat_pq_key_published_\(account.lowercased())"
    }

    /// Whether this account's key record is known to be on chain.
    static func isQuantumSafeKeyPublished(_ account: String) -> Bool {
        UserDefaults.standard.bool(forKey: quantumSafeKeyPublishedKey(account))
    }

    /// Puts this account's key record on chain, once, silently (owner, 2026-12-18), when `QuantumSafe.sends` is on:
    /// never when one is already there (a second phone, a restore), never on a read that failed. Paid from the chatting
    /// address, about 0.013 KAS. Retried on the next sync until it goes.
    /// What the record's coins should hold: its fee (about 0.014 KAS at the least) with room for change worth keeping.
    nonisolated static let quantumSafeKeyRecordBudget: UInt64 = 10_000_000

    func publishQuantumSafeKeyIfNeeded() async {
        guard QuantumSafe.sends, !WalletOnly.isOn, let wallet = WalletManager.shared.currentWallet,
              let keys = QuantumSafeAccount.keys(), let privateKey = WalletManager.shared.getPrivateKey(),
              !QuantumSafeKeyPublishing.running else { return }
        let account = wallet.publicAddress
        let doneKey = Self.quantumSafeKeyPublishedKey(account)
        guard !UserDefaults.standard.bool(forKey: doneKey) else { return }
        if let notBefore = QuantumSafeKeyPublishing.notBefore[account], Date() < notBefore { return }
        QuantumSafeKeyPublishing.running = true
        defer {
            QuantumSafeKeyPublishing.running = false
            // not done: rest a while before reading again
            QuantumSafeKeyPublishing.notBefore[account] = UserDefaults.standard.bool(forKey: doneKey)
                ? nil : Date().addingTimeInterval(QuantumSafeKeyPublishing.rest)
        }
        switch await QuantumSafeKeyDirectory.shared.lookup(account, refresh: true) {
        case .key(let record):
            // ours, from another phone or before a restore: only if it's the key these words make
            if (try? QuantumSafeKEM.publicKey(seed: keys.kemSeed(kid: record.kid))) == record.kemPublicKey {
                UserDefaults.standard.set(true, forKey: doneKey)
            } else {
                AppLog.log("%@", "[QuantumSafe] the key record on chain isn't this account's words: not publishing")
            }
            return
        case .unknown:
            return
        case .none:
            break
        }
        do {
            let record = try QuantumSafeKeyRecord.make(keys: keys, kid: 0, createdMs: UInt64(Date().timeIntervalSince1970 * 1000),
                                                       chattingPrivateKey: privateKey)
            let rpc = NodePoolService.shared
            let utxos = await ripened(try await rpc.getUtxosByAddresses([account]))
            let confirmed = unreservedUtxos(utxos.filter { $0.blockDaaScore > 0 && !$0.isCoinbase })
            // only the coins it needs, the largest first (audit 2026-12-19: it took every coin on the Chatting Address, so a
            // record waiting at the least fee on a busy network held every message back, and merged coins nobody asked to)
            var usable: [UTXO] = []
            var held: UInt64 = 0
            for coin in confirmed.sorted(by: { $0.amount > $1.amount }) where held < Self.quantumSafeKeyRecordBudget {
                usable.append(coin)
                held = held.addingSaturated(coin.amount)
            }
            guard !usable.isEmpty, isActiveWallet(account) else { return }
            let tx = try KasiaTransactionBuilder.buildSelfStashPayloadTx(payload: record.payload, from: account,
                                                                          senderPrivateKey: privateKey, utxos: usable)
            let (txId, _) = try await rpc.submitTransaction(tx, allowOrphan: false)
            // its change goes on to the next message, as a message's own does
            recordPlainSend(tx, spent: usable, txId: txId, changeScriptPubKey: KaspaAddress.scriptPublicKey(from: account))
            // the "no key" this publish's own read left behind goes: a gift link turns quantum-safe without waiting a day
            QuantumSafeKeyDirectory.shared.forgetNone(account)
            AddressActivityNotifier.shared.markOwnTransaction(txId)
            UserDefaults.standard.set(true, forKey: doneKey)
            AppLog.log("%@", "[QuantumSafe] key record published: \(txId.prefix(12))…")
        } catch {
            AppLog.log("%@", "[QuantumSafe] key record not published yet: \(error.localizedDescription)")
        }
    }
}
