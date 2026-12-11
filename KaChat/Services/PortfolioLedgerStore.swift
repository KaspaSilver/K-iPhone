import Foundation
import UIKit

/// Per-wallet persistence for the Portfolio investment ledger and the wallet's list of
/// up-to-5 named portfolios. Each wallet gets its own ledger (all its portfolios' transactions
/// together, self-describing their `portfolioId`) and its own portfolio list, keyed by wallet
/// address, mirroring ColdStorageManager/AddressBookManager's per-wallet UserDefaults key pattern.
enum PortfolioLedgerStore {
    private struct Snapshot: Decodable {
        let version: Int
        let transactions: [PortfolioTransaction]
    }

    private static let currentVersion = 2
    private static let legacyKey = "kachat_portfolio_transactions"
    private static let keyPrefix = "kachat_portfolio_transactions_"
    private static let portfoliosKeyPrefix = "kachat_portfolios_"
    private static let activePortfolioKeyPrefix = "kachat_active_portfolio_"
    private static let feesKeyPrefix = "kachat_portfolio_fees_"

    private static func sanitize(_ walletAddress: String) -> String {
        walletAddress.replacingOccurrences(of: ":", with: "_")
    }

    private static func key(forNormalizedWalletAddress walletAddress: String) -> String {
        "\(keyPrefix)\(sanitize(walletAddress))"
    }

    private static func portfoliosKey(forNormalizedWalletAddress walletAddress: String) -> String {
        "\(portfoliosKeyPrefix)\(sanitize(walletAddress))"
    }

    private static func activePortfolioKey(forNormalizedWalletAddress walletAddress: String) -> String {
        "\(activePortfolioKeyPrefix)\(sanitize(walletAddress))"
    }

    // MARK: - Transactions

    // The ledger and fees live in a file per account (Application Support/Portfolio), held in memory once read, and are
    // written off the main thread, coalesced. They were one UserDefaults blob per account: a busy address imported was
    // about 4 MB, iOS's limit for an app's UserDefaults, past which every write K makes there is refused, and it was
    // re-encoded on the main thread at every edit (audit 2026-12-10 M12).
    @MainActor private static var ledgers: [String: [PortfolioTransaction]] = [:]
    @MainActor private static var feeLists: [String: [PortfolioFeeRecord]] = [:]
    @MainActor private static var sourceIdsMemo: [String: Set<String>] = [:]
    @MainActor private static var dirtyLedgers: Set<String> = []
    @MainActor private static var dirtyFees: Set<String> = []
    @MainActor private static var flushScheduled = false
    @MainActor private static var backgroundObserver: NSObjectProtocol?
    /// Saved rows, fees and portfolios this build couldn't read, by account, written back unchanged with the rest: one
    /// entry that doesn't decode no longer reads as an empty ledger that the next write puts over everything (audit
    /// 2026-12-10-3 M1).
    @MainActor private static var unreadableRows: [String: [Data]] = [:]
    @MainActor private static var unreadableFees: [String: [Data]] = [:]
    @MainActor private static var unreadablePortfolios: [String: [Data]] = [:]
    /// Accounts whose ledger or fees file is there but couldn't be read (data protection before the first unlock, an I/O
    /// error): nothing is cached for them and nothing is written until a read works, so an empty view never goes over the
    /// file (audit 2026-12-10-5 L2).
    @MainActor private static var ledgerReadFailed: Set<String> = []
    @MainActor private static var feesReadFailed: Set<String> = []
    /// When the store last wrote: a lone edit is written at once, a burst after it gathered (audit 2026-12-10-5 L2).
    @MainActor private static var lastFlushAt = Date.distantPast
    private static let ioQueue = DispatchQueue(label: "kachat.portfolio-ledger", qos: .utility)

    private static func fileURL(_ walletAddress: String, _ kind: String) -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Portfolio", isDirectory: true)
            .appendingPathComponent("\(sanitize(walletAddress)).\(kind).json")
    }

    private static func write(_ data: Data, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// Reads a file. Only for an account not held in memory, and one held is never dropped (`clearAllLocalData` holds it
    /// empty), so no write or removal is queued for it: no `ioQueue.sync` on the main thread (audit 2026-12-10-2 L15).
    private static func readFile(_ url: URL?) -> Data? {
        guard let url else { return nil }
        return try? Data(contentsOf: url)
    }

    private enum FileRead { case data(Data), missing, unreadable }

    /// A file that isn't there (nothing saved yet) told apart from one there that can't be read right now (audit
    /// 2026-12-10-5 L2): only the first may be treated as empty.
    private static func readFileResult(_ url: URL?) -> FileRead {
        guard let url else { return .missing }
        do {
            return .data(try Data(contentsOf: url))
        } catch {
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoSuchFileError { return .missing }
            if !FileManager.default.fileExists(atPath: url.path) { return .missing }
            AppLog.log("[Portfolio] saved file %@ couldn't be read: %@", url.lastPathComponent, ns.localizedDescription)
            return .unreadable
        }
    }

    /// The rows of `extra` whose ids `base` doesn't have, after it: an older build's copy merged in, never dropped
    /// (audit 2026-12-10-5 M6).
    private static func merged<T: Identifiable>(_ base: [T], adding extra: [T]) -> (items: [T], added: Bool) where T.ID: Hashable {
        let have = Set(base.map(\.id))
        var seen = have
        var out = base
        for item in extra where !seen.contains(item.id) {
            seen.insert(item.id)
            out.append(item)
        }
        return (out, out.count > base.count)
    }

    /// A ledger snapshot read row by row (audit 2026-12-10-3 M1): the rows, and the raw JSON of each this build can't
    /// read. Nil when it isn't a snapshot at all.
    private static func decodeSnapshot(_ data: Data) -> (version: Int, rows: [PortfolioTransaction], unreadable: [Data])? {
        // every row readable: one pass, as before
        if let whole = try? JSONDecoder().decode(Snapshot.self, from: data) { return (whole.version, whole.transactions, []) }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = object["version"] as? Int,
              let array = object["transactions"] as? [Any],
              let arrayData = try? JSONSerialization.data(withJSONObject: array),
              let decoded = SavedList.decodeEach(PortfolioTransaction.self, from: arrayData) else { return nil }
        return (version, decoded.items, decoded.unreadable)
    }

    /// A snapshot as it was always written (`{"version":…,"transactions":[…]}`), with the unreadable rows after the rest
    /// as they were.
    private static func encodeSnapshot(version: Int, rows: [PortfolioTransaction], keeping unreadable: [Data]) -> Data? {
        guard let rowsData = SavedList.encodeEach(rows, keeping: unreadable) else { return nil }
        var out = Data("{\"version\":\(version),\"transactions\":".utf8)
        out.append(rowsData)
        out.append(contentsOf: Array("}".utf8))
        return out
    }

    /// `defaultPortfolioId` is used only to back-fill rows persisted before multi-portfolio
    /// support existed (both the legacy global key and version-1 per-wallet snapshots) — callers
    /// should resolve/create the wallet's default portfolio (see `PortfolioManager`) before
    /// calling this, so every pre-existing transaction lands somewhere real rather than under a
    /// throwaway id.
    @MainActor
    static func load(walletAddress: String?, defaultPortfolioId: UUID, userDefaults: UserDefaults = .standard) -> [PortfolioTransaction] {
        guard let walletAddress else { return [] }
        if let held = ledgers[walletAddress] { return held }
        let rows = readLedger(walletAddress: walletAddress, defaultPortfolioId: defaultPortfolioId, userDefaults: userDefaults)
        // a file there but unreadable isn't cached as empty: read again next time (audit 2026-12-10-5 L2)
        if ledgerReadFailed.contains(walletAddress) { return rows }
        if ledgers[walletAddress] == nil { ledgers[walletAddress] = rows }
        return ledgers[walletAddress] ?? rows
    }

    /// The file, else (once) the UserDefaults copy moved into the file, else the key from before per-wallet scoping.
    @MainActor
    private static func readLedger(walletAddress: String, defaultPortfolioId: UUID, userDefaults: UserDefaults) -> [PortfolioTransaction] {
        let key = key(forNormalizedWalletAddress: walletAddress)
        let url = fileURL(walletAddress, "ledger")
        let fileRead = readFileResult(url)
        if case .unreadable = fileRead {
            // there, but not readable now: nothing read means nothing written over it (audit 2026-12-10-5 L2)
            ledgerReadFailed.insert(walletAddress)
            return []
        }
        if ledgerReadFailed.remove(walletAddress) != nil { sourceIdsMemo[walletAddress] = nil }
        // row by row: rows this build can't read are kept and written back, and a file that isn't a ledger at all is
        // copied aside before anything can write over it (audit 2026-12-10-3 M1)
        if let url, case .data(let data) = fileRead {
            if let snapshot = decodeSnapshot(data) {
                var rows = snapshot.version == currentVersion
                    ? snapshot.rows
                    : backfill(snapshot.rows, defaultPortfolioId: defaultPortfolioId)
                var unreadable = snapshot.unreadable
                var changed = snapshot.version != currentVersion
                // A copy an older build wrote after the move (a downgrade, then this build again): its rows the file
                // doesn't have are merged in before it goes, never deleted (audit 2026-12-10-5 M6).
                if let older = userDefaults.data(forKey: key) {
                    if let copy = decodeSnapshot(older) {
                        let copyRows = copy.version == currentVersion
                            ? copy.rows
                            : backfill(copy.rows, defaultPortfolioId: defaultPortfolioId)
                        let both = merged(rows, adding: copyRows)
                        if both.added { rows = both.items; changed = true }
                        let extra = copy.unreadable.filter { !unreadable.contains($0) }
                        if !extra.isEmpty { unreadable += extra; changed = true }
                    } else {
                        SavedList.setAside(older, key: key, defaults: userDefaults)
                    }
                }
                unreadableRows[walletAddress] = unreadable
                if !changed {
                    userDefaults.removeObject(forKey: key)
                    return rows
                }
                // into the file at once, before the UserDefaults copy goes
                if moveIntoFile(rows, keeping: unreadable, walletAddress: walletAddress) {
                    userDefaults.removeObject(forKey: key)
                }
                return rows
            }
            SavedList.setAside(fileAt: url)
        }
        if let data = userDefaults.data(forKey: key) {
            if let snapshot = decodeSnapshot(data) {
                // v1 -> v2: back-fill every pre-portfolio-scoping row into the caller's default
                // portfolio, then persist at the new version so this only runs once.
                let rows = snapshot.version == currentVersion
                    ? snapshot.rows
                    : backfill(snapshot.rows, defaultPortfolioId: defaultPortfolioId)
                unreadableRows[walletAddress] = snapshot.unreadable
                // into the file before the UserDefaults copy goes (audit 2026-12-10 M12)
                if moveIntoFile(rows, keeping: snapshot.unreadable, walletAddress: walletAddress) {
                    userDefaults.removeObject(forKey: key)
                }
                return rows
            }
            SavedList.setAside(data, key: key, defaults: userDefaults)
        }
        // One-time migration: this key predates per-wallet scoping. Claim it for the
        // first wallet that loads after the update, then remove it so no other wallet
        // can also claim it.
        if let legacyData = userDefaults.data(forKey: legacyKey),
           let legacySnapshot = decodeSnapshot(legacyData) {
            let migrated = backfill(legacySnapshot.rows, defaultPortfolioId: defaultPortfolioId)
            unreadableRows[walletAddress] = legacySnapshot.unreadable
            if moveIntoFile(migrated, keeping: legacySnapshot.unreadable, walletAddress: walletAddress) {
                userDefaults.removeObject(forKey: legacyKey)
            }
            return migrated
        }
        return []
    }

    /// Written at once, on the queue its other writes go through: true once it's on disk.
    @MainActor
    private static func moveIntoFile(_ rows: [PortfolioTransaction], keeping unreadable: [Data], walletAddress: String) -> Bool {
        guard let url = fileURL(walletAddress, "ledger"),
              let data = encodeSnapshot(version: currentVersion, rows: rows, keeping: unreadable) else { return false }
        return ioQueue.sync {
            write(data, to: url)
            return FileManager.default.fileExists(atPath: url.path)
        }
    }

    private static func backfill(_ transactions: [PortfolioTransaction], defaultPortfolioId: UUID) -> [PortfolioTransaction] {
        transactions.map { tx in
            var tx = tx
            tx.portfolioId = defaultPortfolioId
            return tx
        }
    }

    /// False when the save was refused because the ledger file couldn't be read (audit 2026-12-10-6 R2: the caller
    /// reads again and says so, never drops the change silently).
    @MainActor
    @discardableResult
    static func save(_ transactions: [PortfolioTransaction], walletAddress: String?, userDefaults: UserDefaults = .standard) -> Bool {
        guard let walletAddress else { return false }
        // the file couldn't be read: what's on screen isn't all of it, so it never goes over it (audit 2026-12-10-5 L2)
        guard !ledgerReadFailed.contains(walletAddress) else {
            AppLog.log("[Portfolio] ledger not saved: its file couldn't be read")
            return false
        }
        ledgers[walletAddress] = transactions
        sourceIdsMemo[walletAddress] = nil
        dirtyLedgers.insert(walletAddress)
        scheduleFlush()
        return true
    }

    /// The account's ledger file is there but couldn't be read on the last try (audit 2026-12-10-6 R2).
    @MainActor
    static func ledgerUnreadable(walletAddress: String?) -> Bool {
        guard let walletAddress else { return false }
        return ledgerReadFailed.contains(walletAddress)
    }

    /// The account's fees file is there but couldn't be read on the last try (audit 2026-12-10-6 R2).
    @MainActor
    static func feesUnreadable(walletAddress: String?) -> Bool {
        guard let walletAddress else { return false }
        return feesReadFailed.contains(walletAddress)
    }

    /// The `sourceTxId`s this account's ledger holds, worked out once per change (audit 2026-12-10 M12).
    @MainActor
    static func sourceTxIds(walletAddress: String, defaultPortfolioId: UUID) -> Set<String> {
        if let memo = sourceIdsMemo[walletAddress] { return memo }
        let ids = Set(load(walletAddress: walletAddress, defaultPortfolioId: defaultPortfolioId).compactMap(\.sourceTxId))
        sourceIdsMemo[walletAddress] = ids
        return ids
    }

    /// Removes every transaction belonging to `portfolioId`, used when that portfolio is deleted.
    @MainActor
    static func deleteTransactions(portfolioId: UUID, walletAddress: String?, userDefaults: UserDefaults = .standard) {
        guard let walletAddress else { return }
        let rows: [PortfolioTransaction]
        if let held = ledgers[walletAddress] {
            rows = held
        } else {
            // a file there but unreadable is never replaced by the older UserDefaults copy (audit 2026-12-10-5 L2)
            let data: Data?
            switch readFileResult(fileURL(walletAddress, "ledger")) {
            case .unreadable:
                ledgerReadFailed.insert(walletAddress)
                return
            case .data(let file): data = file
            case .missing: data = userDefaults.data(forKey: key(forNormalizedWalletAddress: walletAddress))
            }
            guard let data, let snapshot = decodeSnapshot(data) else { return }
            rows = snapshot.rows
            // kept for the write below (audit 2026-12-10-3 M1)
            unreadableRows[walletAddress] = snapshot.unreadable
        }
        save(rows.filter { $0.portfolioId != portfolioId }, walletAddress: walletAddress, userDefaults: userDefaults)
    }

    /// A short wait gathers a burst of edits (an import, a price back-fill) into one write; K going to the background
    /// writes at once.
    @MainActor
    private static func scheduleFlush() {
        if backgroundObserver == nil {
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { _ in
                Task { @MainActor in PortfolioLedgerStore.flush() }
            }
        }
        // a lone edit (an add, an edit, a delete) goes to disk at once; saves right after it are gathered into one write
        // (audit 2026-12-10-5 L2)
        if !flushScheduled, Date().timeIntervalSince(lastFlushAt) > 2 {
            flush()
            return
        }
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            flush()
        }
    }

    /// Hands copies to the queue, which encodes and writes them there.
    @MainActor
    private static func flush() {
        flushScheduled = false
        let ledgerKeys = dirtyLedgers
        let feeKeys = dirtyFees
        dirtyLedgers = []
        dirtyFees = []
        guard !ledgerKeys.isEmpty || !feeKeys.isEmpty else { return }
        lastFlushAt = Date()
        // finished if K goes to the background mid-write, ended exactly once after the last queued write
        // (audit 2026-12-10-2 L15)
        let task = MediaPartsBackgroundTask(name: "PortfolioLedgerStore.flush")
        defer { ioQueue.async { Task { @MainActor in task.end() } } }
        for wallet in ledgerKeys {
            guard let rows = ledgers[wallet], let url = fileURL(wallet, "ledger") else { continue }
            let unreadable = unreadableRows[wallet] ?? []
            ioQueue.async {
                guard let data = encodeSnapshot(version: currentVersion, rows: rows, keeping: unreadable) else { return }
                write(data, to: url)
            }
        }
        for wallet in feeKeys {
            guard let list = feeLists[wallet], let url = fileURL(wallet, "fees") else { continue }
            let unreadable = unreadableFees[wallet] ?? []
            ioQueue.async {
                guard let data = SavedList.encodeEach(list, keeping: unreadable) else { return }
                write(data, to: url)
            }
        }
    }

    // MARK: - Transaction IDs in notes

    private static let txIdNotesKeyPrefix = "kachat_portfolio_txid_notes_"

    static func hasFilledTransactionIdNotes(walletAddress: String, userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.bool(forKey: "\(txIdNotesKeyPrefix)\(sanitize(walletAddress))")
    }

    static func markTransactionIdNotesFilled(walletAddress: String, userDefaults: UserDefaults = .standard) {
        userDefaults.set(true, forKey: "\(txIdNotesKeyPrefix)\(sanitize(walletAddress))")
    }

    // MARK: - Fees

    private static func feesKey(forNormalizedWalletAddress walletAddress: String) -> String {
        "\(feesKeyPrefix)\(sanitize(walletAddress))"
    }

    @MainActor
    static func loadFees(walletAddress: String?, userDefaults: UserDefaults = .standard) -> [PortfolioFeeRecord] {
        guard let walletAddress else { return [] }
        if let held = feeLists[walletAddress] { return held }
        let key = feesKey(forNormalizedWalletAddress: walletAddress)
        var fees: [PortfolioFeeRecord] = []
        let url = fileURL(walletAddress, "fees")
        let fileRead = readFileResult(url)
        if case .unreadable = fileRead {
            // there, but not readable now: not cached as empty, and nothing written over it (audit 2026-12-10-5 L2)
            feesReadFailed.insert(walletAddress)
            return []
        }
        feesReadFailed.remove(walletAddress)
        // entry by entry, the unreadable ones kept; a file that isn't a list is copied aside (audit 2026-12-10-3 M1)
        var fileDecoded: (items: [PortfolioFeeRecord], unreadable: [Data])?
        if let url, case .data(let data) = fileRead {
            fileDecoded = SavedList.decodeEach(PortfolioFeeRecord.self, from: data)
            if fileDecoded == nil { SavedList.setAside(fileAt: url) }
        }
        if let decoded = fileDecoded {
            fees = decoded.items
            var unreadable = decoded.unreadable
            var changed = false
            // an older build's copy written after the move: its fees the file lacks are merged in before it goes
            // (audit 2026-12-10-5 M6)
            if let older = userDefaults.data(forKey: key) {
                if let copy = SavedList.decodeEach(PortfolioFeeRecord.self, from: older) {
                    let both = merged(fees, adding: copy.items)
                    if both.added { fees = both.items; changed = true }
                    let extra = copy.unreadable.filter { !unreadable.contains($0) }
                    if !extra.isEmpty { unreadable += extra; changed = true }
                } else {
                    SavedList.setAside(older, key: key, defaults: userDefaults)
                }
            }
            unreadableFees[walletAddress] = unreadable
            if !changed {
                userDefaults.removeObject(forKey: key)
            } else if let url, let data = SavedList.encodeEach(fees, keeping: unreadable),
                      ioQueue.sync(execute: { write(data, to: url); return FileManager.default.fileExists(atPath: url.path) }) {
                userDefaults.removeObject(forKey: key)
            }
        } else if let data = userDefaults.data(forKey: key),
                  let decoded = SavedList.decodeEach(PortfolioFeeRecord.self, from: data) {
            fees = decoded.items
            unreadableFees[walletAddress] = decoded.unreadable
            // into the file before the UserDefaults copy goes (audit 2026-12-10 M12)
            if let url = fileURL(walletAddress, "fees"),
               ioQueue.sync(execute: { write(data, to: url); return FileManager.default.fileExists(atPath: url.path) }) {
                userDefaults.removeObject(forKey: key)
            }
        }
        if feeLists[walletAddress] == nil { feeLists[walletAddress] = fees }
        return feeLists[walletAddress] ?? fees
    }

    @MainActor
    @discardableResult
    static func saveFees(_ fees: [PortfolioFeeRecord], walletAddress: String?, userDefaults: UserDefaults = .standard) -> Bool {
        guard let walletAddress else { return false }
        // the file couldn't be read: never written over (audit 2026-12-10-5 L2)
        guard !feesReadFailed.contains(walletAddress) else {
            AppLog.log("[Portfolio] fees not saved: their file couldn't be read")
            return false
        }
        feeLists[walletAddress] = fees
        dirtyFees.insert(walletAddress)
        scheduleFlush()
        return true
    }

    // MARK: - Portfolio list

    /// Entry by entry: one portfolio this build can't read no longer empties the list for the next save (audit
    /// 2026-12-10-3 M1).
    @MainActor
    static func loadPortfolios(walletAddress: String?, userDefaults: UserDefaults = .standard) -> [Portfolio] {
        guard let walletAddress else { return [] }
        let key = portfoliosKey(forNormalizedWalletAddress: walletAddress)
        guard let saved = SavedList.load(Portfolio.self, key: key, defaults: userDefaults) else {
            unreadablePortfolios[walletAddress] = nil
            return []
        }
        unreadablePortfolios[walletAddress] = saved.unreadable
        return saved.items
    }

    /// Whether this wallet has ever saved a portfolio list. An empty saved list means the person
    /// deleted every portfolio (owner, 2026-12-01), so nothing is seeded again; no list at all is a
    /// wallet that never had one, which gets its "Portfolio 1".
    static func hasSavedPortfolioList(walletAddress: String?, userDefaults: UserDefaults = .standard) -> Bool {
        guard let walletAddress else { return false }
        return userDefaults.data(forKey: portfoliosKey(forNormalizedWalletAddress: walletAddress)) != nil
    }

    @MainActor
    static func savePortfolios(_ portfolios: [Portfolio], walletAddress: String?, userDefaults: UserDefaults = .standard) {
        guard let walletAddress else { return }
        let key = portfoliosKey(forNormalizedWalletAddress: walletAddress)
        SavedList.save(portfolios, keeping: unreadablePortfolios[walletAddress] ?? [], key: key, defaults: userDefaults)
    }

    static func loadActivePortfolioId(walletAddress: String?, userDefaults: UserDefaults = .standard) -> UUID? {
        guard let walletAddress else { return nil }
        let key = activePortfolioKey(forNormalizedWalletAddress: walletAddress)
        guard let raw = userDefaults.string(forKey: key) else { return nil }
        return UUID(uuidString: raw)
    }

    static func saveActivePortfolioId(_ id: UUID?, walletAddress: String?, userDefaults: UserDefaults = .standard) {
        guard let walletAddress else { return }
        let key = activePortfolioKey(forNormalizedWalletAddress: walletAddress)
        if let id {
            userDefaults.set(id.uuidString, forKey: key)
        } else {
            userDefaults.removeObject(forKey: key)
        }
    }

    /// Wipes this wallet's entire portfolio ledger and portfolio list — used when a saved
    /// account is removed from the device entirely (with its files, audit 2026-12-10 M12).
    @MainActor
    static func clearAllLocalData(walletAddress: String?, userDefaults: UserDefaults = .standard) {
        guard let walletAddress else { return }
        // the files, after any write still queued for them (audit 2026-12-10 M12); held empty, never dropped, so a later
        // load needn't wait on the queue (audit 2026-12-10-2 L15)
        ledgers[walletAddress] = []
        feeLists[walletAddress] = []
        unreadableRows[walletAddress] = nil
        unreadableFees[walletAddress] = nil
        unreadablePortfolios[walletAddress] = nil
        sourceIdsMemo[walletAddress] = nil
        ledgerReadFailed.remove(walletAddress)
        feesReadFailed.remove(walletAddress)
        dirtyLedgers.remove(walletAddress)
        dirtyFees.remove(walletAddress)
        for kind in ["ledger", "fees"] {
            guard let url = fileURL(walletAddress, kind) else { continue }
            ioQueue.async {
                try? FileManager.default.removeItem(at: url)
                // and what was set aside unreadable (audit 2026-12-10-3 M1)
                try? FileManager.default.removeItem(at: url.appendingPathExtension("unreadable"))
            }
        }
        userDefaults.removeObject(forKey: key(forNormalizedWalletAddress: walletAddress))
        userDefaults.removeObject(forKey: portfoliosKey(forNormalizedWalletAddress: walletAddress))
        for setAside in [key(forNormalizedWalletAddress: walletAddress), portfoliosKey(forNormalizedWalletAddress: walletAddress),
                         feesKey(forNormalizedWalletAddress: walletAddress)] {
            userDefaults.removeObject(forKey: setAside + "_unreadable")
        }
        userDefaults.removeObject(forKey: activePortfolioKey(forNormalizedWalletAddress: walletAddress))
        userDefaults.removeObject(forKey: feesKey(forNormalizedWalletAddress: walletAddress))
        userDefaults.removeObject(forKey: "\(txIdNotesKeyPrefix)\(sanitize(walletAddress))")
        userDefaults.removeObject(forKey: "\(legacyTombstonesKeyPrefix)\(sanitize(walletAddress))")
    }

    /// Deletions recorded for a Nextcloud portfolio sync this app no longer has; only cleared
    /// now (`clearAllLocalData`).
    private static let legacyTombstonesKeyPrefix = "kachat_portfolio_tombstones_"

    /// `current` as it will be saved: every item new since `previous`, or changed in anything
    /// but its stamp, stamped `now`.
    static func stamped<T: Identifiable & Equatable>(
        previous: [T], current: [T], now: Date,
        stamp: (inout T, Date?) -> Void
    ) -> [T] where T.ID: Hashable {
        func unstamped(_ item: T) -> T { var copy = item; stamp(&copy, nil); return copy }
        let before = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return current.map { item -> T in
            if let old = before[item.id], unstamped(old) == unstamped(item) { return item }
            var changed = item
            stamp(&changed, now)
            return changed
        }
    }

    /// A wallet's untouched seed - "Portfolio 1", never edited, holding nothing. A CSV import
    /// renames it rather than adding a second portfolio beside an empty one.
    static func isPristineSeed(_ p: Portfolio, transactions: [PortfolioTransaction], fees: [PortfolioFeeRecord]) -> Bool {
        p.updatedAt == nil && PortfolioManager.isSeedName(p.name)
            && !transactions.contains { $0.portfolioId == p.id } && !fees.contains { $0.portfolioId == p.id }
    }
}
