import Foundation
import CryptoKit

extension Notification.Name {
    /// A transaction was newly marked quantum-safe: an open chat works out where its protection starts again.
    static let quantumSafeLedgerChanged = Notification.Name("quantumSafeLedgerChanged")
}

/// Which of the account's private-chat transactions were sealed the quantum-safe way, by txid: what the chat shows
/// (where protection starts, a held message's Quantum-Safe row). Filled as messages are opened and as they're sent, from
/// the sealed bytes themselves, so a restored phone fills it again as it reads the chain. Nothing secret: a file per
/// account in Application Support/QuantumSafe. Thread-safe: messages are opened off the main thread.
final class QuantumSafeLedger: @unchecked Sendable {
    static let shared = QuantumSafeLedger()

    /// The newest this many are kept.
    private static let limit = 50_000

    private let lock = NSLock()
    private var account: String?
    private var order: [String] = []
    private var ids: Set<String> = []
    private var loaded = false
    /// The file was there and couldn't be read: never written over this run.
    private var unreadable = false
    private var saveScheduled = false
    private var notifyScheduled = false
    private let queue = DispatchQueue(label: "kachat.quantumsafe.ledger", qos: .utility)

    private init() {}

    func contains(_ txId: String) -> Bool {
        guard !txId.isEmpty else { return false }
        return lock.withLock {
            syncAccount()
            return ids.contains(txId)
        }
    }

    /// `txId` carried quantum-safe sealed bytes.
    func note(_ txId: String) {
        guard !txId.isEmpty, !txId.hasPrefix("pending_") else { return }
        let added: Bool = lock.withLock {
            syncAccount()
            guard account != nil, ids.insert(txId).inserted else { return false }
            order.append(txId)
            if order.count > Self.limit {
                let drop = order.count - Self.limit
                for old in order.prefix(drop) { ids.remove(old) }
                order.removeFirst(drop)
            }
            return true
        }
        guard added else { return }
        scheduleSave()
        scheduleNotify()
    }

    /// `txId` when its payload (any of the forms a private message, payment or note reaches K in) is quantum-safe.
    func note(_ txId: String?, ifSealed payloadHex: String?) {
        guard let txId, let payloadHex, Self.isSealed(payloadHex: payloadHex) else { return }
        note(txId)
    }

    /// Delete Account.
    func removeAll(forAccount address: String) {
        let address = address.lowercased()
        lock.withLock {
            if account == address { order = []; ids = []; loaded = true; unreadable = false }
        }
        try? FileManager.default.removeItem(at: Self.fileURL(for: address))
    }

    // MARK: - Telling sealed bytes apart

    /// Whether a payload, as hex, holds quantum-safe sealed bytes: the sealed bytes themselves (a payment record), the
    /// indexer's hex(base64(sealed)), or a raw transaction payload (`kchat:1:comm:<alias>:<base64>`, a first-contact `dm`,
    /// a payment's `kchat:1:pay:`).
    static func isSealed(payloadHex: String) -> Bool {
        guard let bytes = Data(hexString: payloadHex) else { return false }
        return isSealed(payload: bytes)
    }

    static func isSealed(payload bytes: Data) -> Bool {
        if QuantumSafeCipher.kind(of: bytes) != nil { return true }
        // a payment's record follows its prefix as raw bytes, so the payload isn't text
        for prefix in ["kchat:1:pay:", "ciph_msg:1:pay:", "ciph_msg:pay:"] where bytes.starts(with: Data(prefix.utf8)) {
            if QuantumSafeCipher.kind(of: Data(bytes.dropFirst(prefix.utf8.count))) != nil { return true }
        }
        guard bytes.count < 200_000, let text = String(data: bytes, encoding: .utf8) else { return false }
        if let whole = Data(base64Encoded: text), QuantumSafeCipher.kind(of: whole) != nil { return true }
        if let last = text.split(separator: ":", omittingEmptySubsequences: false).last {
            let field = String(last)
            if let blob = Data(base64Encoded: field), QuantumSafeCipher.kind(of: blob) != nil { return true }
            if let blob = Data(hexString: field), QuantumSafeCipher.kind(of: blob) != nil { return true }
        }
        // an older record written as hex after the prefix
        for prefix in ["kchat:1:pay:", "ciph_msg:1:pay:", "ciph_msg:pay:"] where text.hasPrefix(prefix) {
            if let blob = Data(hexString: String(text.dropFirst(prefix.count))), QuantumSafeCipher.kind(of: blob) != nil { return true }
        }
        return false
    }

    // MARK: - Saving

    /// Follows the chat keys' account (`QuantumSafeChatKeyStore.setAccount`). Under the lock.
    private func syncAccount() {
        let current = QuantumSafeChatKeyStore.shared.currentAccount
        if current != account {
            account = current
            order = []
            ids = []
            loaded = false
            unreadable = false
        }
        guard !loaded, let account else { return }
        loaded = true
        let url = Self.fileURL(for: account)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            unreadable = true
            return
        }
        for line in text.split(separator: "\n") where line.count == 64 {
            let id = String(line)
            if ids.insert(id).inserted { order.append(id) }
        }
    }

    private func scheduleSave() {
        let schedule: Bool = lock.withLock {
            guard !saveScheduled else { return false }
            saveScheduled = true
            return true
        }
        guard schedule else { return }
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            let (snapshot, wallet): ([String], String?) = self.lock.withLock {
                self.saveScheduled = false
                return (self.order, self.unreadable ? nil : self.account)
            }
            guard let wallet else { return }
            let url = Self.fileURL(for: wallet)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(snapshot.joined(separator: "\n").utf8).write(to: url, options: .atomic)
        }
    }

    private func scheduleNotify() {
        let schedule: Bool = lock.withLock {
            guard !notifyScheduled else { return false }
            notifyScheduled = true
            return true
        }
        guard schedule else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.lock.withLock { self?.notifyScheduled = false }
            NotificationCenter.default.post(name: .quantumSafeLedgerChanged, object: nil)
        }
    }

    private static func fileURL(for account: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let name = SHA256.hash(data: Data(account.lowercased().utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return base.appendingPathComponent("QuantumSafe", isDirectory: true).appendingPathComponent("\(name).txids")
    }
}
