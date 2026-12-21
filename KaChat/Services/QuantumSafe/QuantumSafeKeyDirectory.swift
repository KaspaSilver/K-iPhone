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

    private let pinsKey = "kachat_pq_key_pins_v1"
    private var pins: [String: QuantumSafeKeyRecord] = [:]
    private var pinsLoaded = false
    /// Addresses read with no record, and when: asked again after an hour (a day until the live test of 2026-12-19: an admin
    /// whose K stayed open didn't upgrade a group, nor a text start a setup, for a day after the other side updated).
    private var noneAt: [String: Date] = [:]
    private var inFlight: [String: Task<Lookup, Never>] = [:]
    private static let recheckNone: TimeInterval = 3600

    /// `address`'s key, from the pin when there is one (`refresh` reads the chain again for a key change).
    func lookup(_ address: String, refresh: Bool = false) async -> Lookup {
        let address = address.lowercased()
        loadPins()
        if !refresh, let pinned = pins[address] { return .key(pinned) }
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
        loadPins()
        return pins[address.lowercased()]
    }

    /// Someone's message came in: a "no key" answer is asked again then (they may have just updated).
    func forgetNone(_ address: String) { noneAt[address.lowercased()] = nil }

    private func read(_ address: String) async -> Lookup {
        let items: [SelfStashResponse]
        do {
            items = try await KasiaAPIClient.shared.getSelfStashReportingEnd(owner: address, scope: QuantumSafeKeyRecord.scope).items
        } catch {
            return pins[address].map { .key($0) } ?? .unknown
        }
        // earliest on chain first: the first valid record is the one pinned
        let mine = items.filter { $0.owner.lowercased() == address }.sorted { a, b in
            let ta = a.blockTime ?? .max, tb = b.blockTime ?? .max
            return ta != tb ? ta < tb : a.txId < b.txId
        }
        let found: [QuantumSafeKeyRecord] = mine.compactMap { item in
            guard let hex = item.stashedData else { return nil }
            return QuantumSafeKeyRecord(stashedHex: hex)
        }
        let chosen = Self.choose(found, pinned: pins[address], address: address)
        guard let chosen else {
            noneAt[address] = Date()
            return .none
        }
        if pins[address] != chosen {
            pins[address] = chosen
            savePins()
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

    private func loadPins() {
        guard !pinsLoaded else { return }
        pinsLoaded = true
        guard let saved = UserDefaults.standard.dictionary(forKey: pinsKey) as? [String: String] else { return }
        for (address, hex) in saved {
            if let record = QuantumSafeKeyRecord(stashedHex: hex) { pins[address] = record }
        }
    }

    private func savePins() {
        // a saved value that isn't this shape is never written over (CLAUDE.md, saved lists)
        if let existing = UserDefaults.standard.object(forKey: pinsKey), !(existing is [String: String]) { return }
        UserDefaults.standard.set(pins.mapValues { $0.encoded.hexString }, forKey: pinsKey)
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
