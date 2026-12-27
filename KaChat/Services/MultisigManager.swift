import Foundation
import CryptoKit
import Combine

/// A saved JSON list read one entry at a time (audit 2026-12-10-2 M4, shared since audit 2026-12-10-3 M1).
///
/// Lists were decoded whole with `try?`: one entry this build couldn't read (a field changed, a TestFlight
/// downgrade) gave [], and the next save wrote [] over every entry. Here each entry is decoded on its own; an
/// unreadable one is kept as its raw JSON for the list's owner to write back unchanged, and a blob that isn't
/// even a JSON array is copied aside (`<key>_unreadable`, or `<file>.unreadable`) before anything can overwrite it.
/// Readable entries are written exactly as `JSONEncoder` / the given encoder writes them, so the format is unchanged.
enum SavedList {
    /// A list's entries, and the raw JSON of each one that doesn't decode. Nil when the data isn't a JSON array.
    static func decodeEach<T: Decodable>(_ type: T.Type, from data: Data, decoder: JSONDecoder = JSONDecoder()) -> (items: [T], unreadable: [Data])? {
        // every entry readable: one pass, as before
        if let whole = try? decoder.decode([T].self, from: data) { return (whole, []) }
        guard let array = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [Any] else { return nil }
        var items: [T] = []
        var unreadable: [Data] = []
        for element in array {
            guard let raw = try? JSONSerialization.data(withJSONObject: element, options: [.fragmentsAllowed]) else { continue }
            if let item = try? decoder.decode(T.self, from: raw) {
                items.append(item)
            } else {
                unreadable.append(raw)
            }
        }
        return (items, unreadable)
    }

    /// The entries first, then the unreadable ones as they were, as one JSON array. Nil if an entry won't encode.
    static func encodeEach<T: Encodable>(_ items: [T], keeping unreadable: [Data], encoder: JSONEncoder = JSONEncoder()) -> Data? {
        var parts: [Data] = []
        parts.reserveCapacity(items.count + unreadable.count)
        for item in items {
            guard let data = try? encoder.encode(item) else { return nil }
            parts.append(data)
        }
        parts += unreadable
        var out = Data("[".utf8)
        for (n, part) in parts.enumerated() {
            if n > 0 { out.append(contentsOf: Array(",".utf8)) }
            out.append(part)
        }
        out.append(contentsOf: Array("]".utf8))
        return out
    }

    /// Reads `data` saved under `key`: a blob that isn't a list is copied aside (once) and reads as empty.
    static func read<T: Decodable>(_ type: T.Type, from data: Data, key: String, decoder: JSONDecoder = JSONDecoder(),
                                   defaults: UserDefaults = .standard) -> (items: [T], unreadable: [Data]) {
        guard let decoded = decodeEach(type, from: data, decoder: decoder) else {
            setAside(data, key: key, defaults: defaults)
            return ([], [])
        }
        if !decoded.unreadable.isEmpty {
            AppLog.log("[SavedList] %d entries of %@ unreadable: kept as they were", decoded.unreadable.count, key)
        }
        return decoded
    }

    /// The list saved under `key` in UserDefaults; nil when nothing is saved there.
    static func load<T: Decodable>(_ type: T.Type, key: String, decoder: JSONDecoder = JSONDecoder(),
                                   defaults: UserDefaults = .standard) -> (items: [T], unreadable: [Data])? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return read(type, from: data, key: key, decoder: decoder, defaults: defaults)
    }

    /// Saves the entries and the unreadable ones under `key`. False when an entry wouldn't encode (nothing written).
    @discardableResult
    static func save<T: Encodable>(_ items: [T], keeping unreadable: [Data], key: String, encoder: JSONEncoder = JSONEncoder(),
                                   defaults: UserDefaults = .standard) -> Bool {
        guard let data = encodeEach(items, keeping: unreadable, encoder: encoder) else { return false }
        defaults.set(data, forKey: key)
        return true
    }

    /// Copies a blob that isn't a list to `<key>_unreadable`, once, so a later save can't lose it.
    static func setAside(_ data: Data, key: String, defaults: UserDefaults = .standard) {
        let aside = key + "_unreadable"
        if defaults.data(forKey: aside) == nil { defaults.set(data, forKey: aside) }
        AppLog.log("[SavedList] saved list %@ unreadable: kept aside", key)
    }

    /// Copies an unreadable file to `<file>.unreadable`, once, so a later write can't lose it.
    static func setAside(fileAt url: URL) {
        let aside = url.appendingPathExtension("unreadable")
        if !FileManager.default.fileExists(atPath: aside.path) {
            try? FileManager.default.copyItem(at: url, to: aside)
        }
        AppLog.log("[SavedList] saved file %@ unreadable: kept aside", url.lastPathComponent)
    }
}

/// A multisig wallet K watches (Cold Storage, owner 2026-12-03): a KasSigner group, with what this phone
/// calls it. Kept per account on this phone, like the other Cold Storage accounts; its descriptor is what
/// brings it back anywhere.
struct MultisigWallet: Codable, Identifiable, Equatable {
    var id = UUID()
    var label: String
    let group: MultisigGroup
    /// Which of its keys is this person's: their own family of addresses is the one K hands out.
    var ownPosition: Int?
    /// What each cosigner is called here, by position.
    var names: [Int: String] = [:]
    /// Receive addresses shown on the person's own branch (0 to this one).
    var lastReceive: UInt32 = 0
    /// The next change address on it: one is never used twice by this phone.
    var nextChange: UInt32 = 0
    /// The highest address ever used on each branch, `cosigner * 2 + chain`: by the chain's history, not only
    /// by what it holds now (change moves on with every send, leaving the ones before it empty).
    var highest: [UInt32: UInt32] = [:]
    /// Its history has been read once, so an empty balance is known to be empty.
    var historyWasRead: Bool?
    var addedAt = Date()
    var notifyOnReceive = true
    /// Every key is this person's (usually several seeds on one KasSigner): nobody else to copy anything to.
    var isAllMine: Bool?

    /// What each address is called here, and those taken off the list, by `MultisigPlace.key`.
    var addressNames: [String: String]?
    var hiddenAddresses: Set<String>?
    /// How far the branches that aren't this person's now were handed out, `[lastReceive, nextChange]` by branch.
    var otherBranches: [UInt32: [UInt32]]?

    /// Whose key is this person's. Each branch has its own count: the old one's on a new branch listed addresses the other
    /// signers' K never looks at (audit 2026-12-04 M15).
    mutating func setOwn(_ position: Int?) {
        guard position != ownPosition else { return }
        let before = branch
        ownPosition = position
        guard branch != before else { return }
        var kept = otherBranches ?? [:]
        kept[before] = [lastReceive, nextChange]
        let now = kept.removeValue(forKey: branch) ?? [0, 0]
        otherBranches = kept
        lastReceive = min(now.first ?? 0, lastReachable)
        nextChange = now.count > 1 ? now[1] : 0
    }

    /// The branch addresses are handed out on.
    var branch: UInt32 { UInt32(ownPosition ?? 0) }

    func isHidden(_ place: MultisigPlace) -> Bool { hiddenAddresses?.contains(place.key) == true }

    mutating func setHidden(_ hidden: Bool, _ place: MultisigPlace) {
        var all = hiddenAddresses ?? []
        if hidden { all.insert(place.key) } else { all.remove(place.key) }
        hiddenAddresses = all.isEmpty ? nil : all
    }

    /// Puts a receive address of the own branch on the list, and only that one.
    mutating func reveal(_ index: UInt32) {
        if index > lastReceive {
            for between in (lastReceive + 1)..<(index + 1) where between != index {
                setHidden(true, MultisigPlace(cosigner: branch, chain: MultisigPlace.receive, index: between))
            }
            lastReceive = index
        }
        setHidden(false, MultisigPlace(cosigner: branch, chain: MultisigPlace.receive, index: index))
    }

    /// The highest receive address of the own branch every signer's K finds.
    var lastReachable: UInt32 { (highest[branch * 2 + MultisigPlace.receive].map { $0 + 1 } ?? 0) + Self.gap - 1 }

    @MainActor
    func defaultName(of place: MultisigPlace) -> String {
        let label = String(format: AppLocalization.string(place.chain == MultisigPlace.receive ? "Address #%lld" : "Change #%lld"),
                           locale: AppLocalization.locale, Int64(place.index))
        return place.cosigner == branch ? label : "\(cosignerName(Int(place.cosigner))) · \(label)"
    }

    @MainActor
    func name(of place: MultisigPlace) -> String { addressNames?[place.key] ?? defaultName(of: place) }

    /// Past the last address seen used on a branch, how many more are watched: another cosigner may have
    /// handed one out.
    static let gap: UInt32 = 20

    func watched(cosigner: UInt32, chain: UInt32) -> Range<UInt32> {
        var last = highest[cosigner * 2 + chain] ?? 0
        if cosigner == branch { last = max(last, chain == MultisigPlace.receive ? lastReceive : nextChange) }
        return 0..<(last + Self.gap + 1)
    }

    /// Every address watched, every cosigner's branch, receive and change.
    var places: [MultisigPlace] {
        (0..<UInt32(group.total)).flatMap { cosigner in
            [MultisigPlace.receive, MultisigPlace.change].flatMap { chain in
                watched(cosigner: cosigner, chain: chain).map { MultisigPlace(cosigner: cosigner, chain: chain, index: $0) }
            }
        }
    }

    /// Receives that are announced: the addresses handed out here and, on every branch, up to five past the
    /// last one used (the push service watches each, so not the whole gap).
    func notifies(_ place: MultisigPlace) -> Bool {
        var last = highest[place.cosigner * 2 + place.chain].map { $0 + 5 } ?? 4
        if place.cosigner == branch { last = max(last, lastReceive) }
        return place.index <= last
    }

    /// The next change address on a branch: past the last used, and past any in a spend made here, but never
    /// further than the other signers' K (and a restore) looks.
    var changeIndex: UInt32 {
        let first = highest[branch * 2 + MultisigPlace.change].map { $0 + 1 } ?? 0
        return nextChange <= first + Self.gap - 1 ? max(first, nextChange) : first
    }

    /// Whether every signer's K finds an address of this wallet: no further than the gap past the last used.
    func isWithinReach(_ place: MultisigPlace) -> Bool {
        place.index <= (highest[place.cosigner * 2 + place.chain].map { $0 + 1 } ?? 0) + Self.gap - 1
    }

    @MainActor
    func cosignerName(_ position: Int) -> String {
        if let name = names[position], !name.isEmpty { return name }
        if position == ownPosition { return AppLocalization.string("Your KasSigner") }
        // from 0, as a KasSigner numbers them
        return String(format: AppLocalization.string("Cosigner %lld"), locale: AppLocalization.locale, Int64(position))
    }
}

/// A spend waiting for signatures: the request with those collected so far, kept until it's sent or deleted.
struct MultisigSpend: Codable, Identifiable, Equatable {
    var id = UUID()
    let walletId: UUID
    var createdAt = Date()
    var kspt: Data
    /// The recipient's username, when it was typed.
    var recipientName: String?
}

struct MultisigCoin {
    let utxo: UTXO
    let place: MultisigPlace
}

@MainActor
final class MultisigManager: ObservableObject {
    static let shared = MultisigManager()

    @Published private(set) var wallets: [MultisigWallet] = []
    @Published private(set) var spends: [MultisigSpend] = []
    /// What each wallet holds: the last known at once, then read live. None: not known.
    @Published private(set) var balances: [UUID: UInt64] = [:]
    /// Waiting spends whose coins the last read didn't find: a cosigner has sent it. Never deleted by itself: a
    /// node that's behind can miss a coin, and the signatures would go with it.
    @Published private(set) var gone: Set<UUID> = []
    /// Each wallet's coins, from the last read.
    private(set) var coins: [UUID: [MultisigCoin]] = [:]

    private var account: String?
    private var refreshes: [UUID: Task<Bool, Never>] = [:]
    /// When each wallet's history was last read, for new addresses used by other signers.
    private var historyReadAt: [UUID: Date] = [:]

    /// A KasSigner signs for mainnet alone.
    static var isAvailable: Bool { AppSettings.load().networkType == .mainnet }

    enum Failure: LocalizedError {
        case unreadable
        case noCoins
        case notEnough
        /// The amount needs more coins than one transaction can carry.
        case tooManyCoins
        case coinsGone
        /// Its change goes where the other signers' K wouldn't look.
        case changeOutOfReach

        var errorDescription: String? {
            switch self {
            case .unreadable: return AppLocalization.string("Couldn't read this wallet's coins. Check your connection and try again.")
            case .noCoins: return AppLocalization.string("This wallet has no Kaspa to send.")
            case .notEnough: return AppLocalization.string("Insufficient funds to cover that amount plus the network fee")
            case .tooManyCoins: return AppLocalization.string("That amount needs more coins than KasSigner can sign at once. Send a smaller amount.")
            case .coinsGone: return AppLocalization.string("This transaction's Kaspa isn't there any more. Another signer may have just sent it: check that it arrived before you make a new one.")
            case .changeOutOfReach: return AppLocalization.string("Don't sign this one. It sends this wallet's own Kaspa to an address so far ahead that nobody's K would find it. Ask whoever made it to make a new one.")
            }
        }
    }

    // MARK: The account they belong to

    func setCurrentWallet(_ address: String?) {
        let next = address?.lowercased()
        guard next != account else { return }
        account = next
        refreshes.values.forEach { $0.cancel() }
        refreshes = [:]
        coins = [:]
        historyReadAt = [:]
        fates = [:]
        fateTasks = [:]
        gone = []
        unreadableEntries = [:]
        decodedSpends = [:]
        watchingIndex = nil
        wallets = loadList(MultisigWallet.self, key: Self.walletsKey)
        spends = loadList(MultisigSpend.self, key: Self.spendsKey)
        let known = load([String: UInt64].self, key: Self.balancesKey) ?? [:]
        balances = Dictionary(known.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } }, uniquingKeysWith: { first, _ in first })
        AddressActivityNotifier.shared.coldStorageAccountsChanged()
    }

    /// Delete Account: everything of one account's.
    func removeAllData(forWalletAddress address: String) {
        let address = address.lowercased()
        let removed = UserDefaults.standard.data(forKey: Self.walletsKey + address).flatMap { SavedList.decodeEach(MultisigWallet.self, from: $0)?.items } ?? []
        defer { removed.forEach(forgetLabels) }
        for key in [Self.walletsKey, Self.spendsKey, Self.balancesKey, Self.ownKeysKey, Self.draftKey] {
            UserDefaults.standard.removeObject(forKey: key + address)
        }
        // what `loadList` set aside (audit 2026-12-10-2 M4)
        for key in [Self.walletsKey, Self.spendsKey] {
            UserDefaults.standard.removeObject(forKey: key + address + "_unreadable")
        }
        if account == address {
            account = nil
            setCurrentWallet(address)
        }
    }

    private static let walletsKey = "kachat_multisig_wallets_"
    private static let spendsKey = "kachat_multisig_spends_"
    private static let balancesKey = "kachat_multisig_balances_"
    private static let ownKeysKey = "kachat_multisig_own_keys_"
    private static let draftKey = "kachat_multisig_draft_"

    private func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let account, let data = UserDefaults.standard.data(forKey: key + account) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        guard let account, let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: key + account)
    }

    // MARK: Saved lists, one entry at a time (audit 2026-12-10-2 M4)
    //
    // The wallets and spends were decoded whole with `try?`: one entry this build couldn't read gave
    // [], and the next save wrote [] over every wallet. Now each entry is decoded on its own, and an
    // unreadable one is kept as its raw JSON and written back unchanged.

    /// Entries of this account's lists this build couldn't read, by list key, kept for the next save.
    private var unreadableEntries: [String: [Data]] = [:]

    private func loadList<T: Decodable>(_ type: T.Type, key: String) -> [T] {
        guard let account, let decoded = SavedList.load(type, key: key + account) else { return [] }
        if !decoded.unreadable.isEmpty { unreadableEntries[key] = decoded.unreadable }
        return decoded.items
    }

    private func saveList<T: Encodable>(_ items: [T], key: String) {
        guard let account else { return }
        SavedList.save(items, keeping: unreadableEntries[key] ?? [], key: key + account)
    }

    private func saveWallets(watchChanged: Bool = true) {
        saveList(wallets, key: Self.walletsKey)
        if watchChanged { AddressActivityNotifier.shared.coldStorageAccountsChanged() }
    }

    // MARK: Wallets

    func wallet(_ id: UUID) -> MultisigWallet? { wallets.first { $0.id == id } }

    /// Every watched address (lowercased) to its wallet, made again only when the wallets change: each call derived
    /// every place of every wallet on the main actor (audit 2026-12-10-2 L11).
    private var watchingIndex: (wallets: [MultisigWallet], map: [String: UUID])?

    func wallet(watching address: String) -> MultisigWallet? {
        if watchingIndex?.wallets != wallets {
            var map: [String: UUID] = [:]
            for wallet in wallets {
                for place in wallet.places {
                    if let derived = try? wallet.group.address(at: place) { map[derived.lowercased()] = map[derived.lowercased()] ?? wallet.id }
                }
            }
            watchingIndex = (wallets, map)
        }
        guard let id = watchingIndex?.map[address.lowercased()] else { return nil }
        return wallet(id)
    }

    /// Spends read back, by their request's bytes and group: reading one verifies every signature, and screens and
    /// checks did it on every build (audit 2026-12-10-2 L11). Bounded; only what read cleanly is kept.
    private var decodedSpends: [String: MultisigTransaction] = [:]

    func transaction(of kspt: Data, group: MultisigGroup) throws -> MultisigTransaction {
        let key = SHA256.hash(data: kspt + Data(group.descriptor.utf8)).map { String(format: "%02x", $0) }.joined()
        if let held = decodedSpends[key] { return held }
        let read = try MultisigTransaction(kspt: kspt, group: group)
        if decodedSpends.count > 200 { decodedSpends.removeAll() }
        decodedSpends[key] = read
        return read
    }

    /// A key seen as a multisig one: in a wallet, in the one being put together, or copied for someone making one.
    func knows(_ kpub: String) -> Bool {
        isOwnKey(kpub) || wallets.contains { $0.group.kpubs.contains(kpub) } || draft.map { $0.mine == kpub || $0.others.contains(kpub) } ?? false
    }

    /// Coin labels are filed by address, for every account on this phone: gone with the last one watching it.
    private func forgetLabels(of wallet: MultisigWallet) {
        let others = UserDefaults.standard.dictionaryRepresentation().filter { $0.key.hasPrefix(Self.walletsKey) }
            .compactMap { ($0.value as? Data).flatMap { SavedList.decodeEach(MultisigWallet.self, from: $0)?.items } }
        guard !others.contains(where: { $0.contains { $0.group == wallet.group } }) else { return }
        let places = wallet.places
        let group = wallet.group
        Task {
            let addresses = await Self.addresses(of: places, in: group)
            ColdStorageManager.shared.forgetUtxoLabels(ofAddresses: Array(addresses.keys))
        }
    }

    var nextLabel: String {
        String(format: AppLocalization.string("Multisig %lld"), locale: AppLocalization.locale, Int64(wallets.count + 1))
    }

    /// The same keys and signatures needed are the same wallet: adding it again only names it.
    @discardableResult
    func add(_ group: MultisigGroup, label: String, ownPosition: Int?, isAllMine: Bool = false) -> MultisigWallet {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let at = wallets.firstIndex(where: { $0.group == group }) {
            if !name.isEmpty { wallets[at].label = name }
            if let ownPosition {
                wallets[at].setOwn(ownPosition)
                wallets[at].isAllMine = nil
            }
            if isAllMine { wallets[at].isAllMine = true }
            saveWallets()
            return wallets[at]
        }
        var wallet = MultisigWallet(label: name.isEmpty ? nextLabel : name, group: group, ownPosition: ownPosition)
        if isAllMine { wallet.isAllMine = true }
        wallets.append(wallet)
        saveWallets()
        return wallet
    }

    func update(_ id: UUID, watchChanged: Bool = true, _ change: (inout MultisigWallet) -> Void) {
        guard let at = wallets.firstIndex(where: { $0.id == id }) else { return }
        var wallet = wallets[at]
        change(&wallet)
        guard wallet != wallets[at] else { return }
        wallets[at] = wallet
        saveWallets(watchChanged: watchChanged)
    }

    /// Stops watching it and drops its waiting spends. The Kaspa stays where it is, with its cosigners.
    func remove(_ id: UUID) {
        refreshes.removeValue(forKey: id)?.cancel()
        let removed = wallet(id)
        defer { if let removed { forgetLabels(of: removed) } }
        wallets.removeAll { $0.id == id }
        spends.removeAll { $0.walletId == id }
        balances[id] = nil
        coins[id] = nil
        saveWallets()
        saveList(spends, key: Self.spendsKey)
        saveBalances()
    }

    private func saveBalances() {
        save(Dictionary(uniqueKeysWithValues: balances.map { ($0.key.uuidString, $0.value) }), key: Self.balancesKey)
    }

    /// Keys of this person's, copied for whoever is making a wallet: when that wallet comes back, K knows which
    /// of its keys is theirs. The last one is the newest.
    func rememberOwnKey(_ kpub: String) {
        let keys = (load([String].self, key: Self.ownKeysKey) ?? []).filter { $0 != kpub }
        save(keys + [kpub], key: Self.ownKeysKey)
    }

    var newestOwnKey: String? { load([String].self, key: Self.ownKeysKey)?.last }

    // MARK: One still being put together

    /// A wallet waiting for other people's keys, which can take days: kept until it's made or started over.
    struct Draft: Codable, Equatable {
        var required: Int
        var total: Int
        var mine: String?
        var others: [String]
        var count: Int { (mine == nil ? 0 : 1) + others.count }
    }

    var draft: Draft? {
        get { load(Draft.self, key: Self.draftKey) }
        set {
            if let newValue { save(newValue, key: Self.draftKey) } else if let account { UserDefaults.standard.removeObject(forKey: Self.draftKey + account) }
        }
    }

    func ownKey(in group: MultisigGroup) -> String? { group.kpubs.first(where: isOwnKey) }

    func isOwnKey(_ kpub: String) -> Bool { (load([String].self, key: Self.ownKeysKey) ?? []).contains(kpub) }

    // MARK: What became of one

    enum Fate { case open, sent, spent }
    private var fates: [String: (fate: Fate, at: Date)] = [:]
    private var fateTasks: [String: Task<Fate, Never>] = [:]

    /// Whether a transaction still can be sent, has been (by any cosigner), or lost its coins to another one.
    /// `open` when nothing could be asked: it's checked again before anything is sent. One check at a time for
    /// each, however many cards ask.
    func fate(of transaction: MultisigTransaction) async -> Fate {
        let txId = transaction.txId
        if let known = fates[txId] {
            let age = Date().timeIntervalSince(known.at)
            switch known.fate {
            case .sent: return .sent
            // the REST API can be behind for a little while; after that it's settled enough to ask rarely
            case .spent where age < 600: return .spent
            case .open where age < 20: return .open
            default: break
            }
        }
        if let running = fateTasks[txId] { return await running.value }
        let owner = account
        let task = Task { () -> Fate in
            do {
                try await coinsAreThere(transaction)
                return .open
            } catch Failure.coinsGone {
                // its coins go a few seconds before the REST API has it
                for attempt in 0..<6 {
                    if attempt > 0 { try? await Task.sleep(nanoseconds: 2_000_000_000) }
                    if await KachatNamesRegistry.isAccepted(txId: txId) { return .sent }
                }
                return .spent
            } catch {
                return .open
            }
        }
        fateTasks[txId] = task
        let fate = await task.value
        guard owner == account else { return fate }
        fateTasks[txId] = nil
        fates[txId] = (fate, Date())
        return fate
    }

    /// One a cosigner has sent: nothing more to wait for.
    func drop(_ transaction: MultisigTransaction, of id: UUID) {
        spends.removeAll { spend in
            spend.walletId == id && (try? self.transaction(of: spend.kspt, group: transaction.group))?.isSameTransaction(as: transaction) == true
        }
        saveList(spends, key: Self.spendsKey)
    }

    // MARK: What it holds

    /// Reads every watched address's coins. Every ten minutes, and whenever `deep`, each branch's history is
    /// read first until 20 in a row were never used, so what other signers used (and all a wallet brought back
    /// from its descriptor holds) is found. False when that couldn't be read.
    @discardableResult
    func refresh(_ id: UUID, deep: Bool = false) async -> Bool {
        if let running = refreshes[id] {
            let answered = await running.value
            // a deep one may have been asked for while a quick one ran
            guard deep, historyReadAt[id].map({ Date().timeIntervalSince($0) > 5 }) ?? true else { return answered }
        }
        if deep { historyReadAt[id] = nil }
        if let running = refreshes[id] { return await running.value }
        let task = Task { await self.readCoins(id) }
        refreshes[id] = task
        let answered = await task.value
        if refreshes[id] == task { refreshes[id] = nil }
        return answered
    }

    private func readCoins(_ id: UUID) async -> Bool {
        let owner = account
        if historyReadAt[id].map({ Date().timeIntervalSince($0) > 600 }) ?? true { await readHistory(id) }
        guard !Task.isCancelled, owner == account else { return false }
        // Coins further ahead than the history knows of send it to be read again: what one node says never moves
        // where change goes by itself (it could push it past where other signers and a restore look).
        for pass in 0..<2 {
            guard let wallet = wallet(id) else { return false }
            let places = wallet.places
            let byAddress = await Self.addresses(of: places, in: wallet.group)
            guard !Task.isCancelled, owner == account,
                  let read = try? await NodePoolService.shared.getUtxosByAddressesSourced(Array(byAddress.keys)),
                  !Task.isCancelled, owner == account, self.wallet(id) != nil,
                  // the REST API alone: no node said what's there, so nothing is stored, nor any spend called sent (L23),
                  // told by the read itself (2026-12-08-5 L29)
                  !read.fromRest else { return false }
            let utxos = UTXOsByAddress.filled(read.utxos, asked: Array(byAddress.keys))
            let found = utxos.compactMap { utxo in byAddress[utxo.address].map { MultisigCoin(utxo: utxo, place: $0) } }
            // nothing found and its history never read: not known to be empty
            if found.isEmpty, wallet.historyWasRead != true { return false }
            coins[id] = found
            balances[id] = found.reduce(UInt64(0)) { $0.addingSaturated($1.utxo.amount) }
            for coin in found { ChatService.shared.markSpendingAddressUsed(coin.utxo.address) }
            saveBalances()
            let ahead = found.contains { coin in
                wallet.highest[coin.place.cosigner * 2 + coin.place.chain].map { coin.place.index > $0 } ?? true
            }
            if ahead, pass == 0 {
                let before = wallet.highest
                await readHistory(id)
                guard !Task.isCancelled, owner == account else { return false }
                if self.wallet(id)?.highest != before { continue }
            }
            noteGone(id, watched: Set(places), held: Set(found.map { "\($0.utxo.outpoint.transactionId):\($0.utxo.outpoint.index)" }))
            return true
        }
        return true
    }

    private nonisolated static func addresses(of places: [MultisigPlace], in group: MultisigGroup) async -> [String: MultisigPlace] {
        await Task.detached(priority: .userInitiated) {
            places.reduce(into: [String: MultisigPlace]()) { result, place in
                if let address = try? group.address(at: place) { result[address] = place }
            }
        }.value
    }

    /// Widens every branch to 20 past the last address the chain has ever seen used.
    private func readHistory(_ id: UUID) async {
        let owner = account
        var asked = Set<MultisigPlace>()
        for _ in 0..<50 {
            guard let wallet = wallet(id) else { return }
            // those at or below the last used say nothing new
            let places = wallet.places.filter { place in
                !asked.contains(place) && (wallet.highest[place.cosigner * 2 + place.chain].map { place.index > $0 } ?? true)
            }
            guard !places.isEmpty else { break }
            let byAddress = await Self.addresses(of: places, in: wallet.group)
            guard let used = await AddressActivityService.lastActivity(for: Array(byAddress.keys)),
                  !Task.isCancelled, owner == account, self.wallet(id) != nil else { return }
            asked.formUnion(places)
            // an address can receive and be sent from again between two looks (audit 2026-12-04 M17)
            for address in used.keys { ChatService.shared.markSpendingAddressUsed(address) }
            update(id) { wallet in
                for address in used.keys {
                    guard let place = byAddress[address] else { continue }
                    let key = place.cosigner * 2 + place.chain
                    wallet.highest[key] = max(wallet.highest[key] ?? 0, place.index)
                }
            }
        }
        historyReadAt[id] = Date()
        update(id, watchChanged: false) { $0.historyWasRead = true }
    }

    /// A request made somewhere else: refused when it sends this wallet's own Kaspa further ahead than every
    /// signer's K looks, once this phone has read how far the wallet really is.
    func checkReach(_ transaction: MultisigTransaction, for id: UUID) async throws {
        let own = transaction.outputs.compactMap(\.place)
        func isFine() -> Bool { wallet(id).map { wallet in own.allSatisfy(wallet.isWithinReach) } ?? true }
        guard !isFine() else { return }
        // only a history that was read says it's out of reach: a busy or unreachable API is no verdict
        guard await refresh(id, deep: true), historyReadAt[id] != nil else { throw Failure.unreadable }
        guard isFine() else { throw Failure.changeOutOfReach }
    }

    private func noteGone(_ id: UUID, watched: Set<MultisigPlace>, held: Set<String>) {
        guard let group = wallet(id)?.group else { return }
        var now = gone
        for spend in spends(of: id) {
            let inputs = (try? self.transaction(of: spend.kspt, group: group))?.inputs ?? []
            if inputs.contains(where: { watched.contains($0.place) && !held.contains($0.outpoint) }) {
                now.insert(spend.id)
            } else {
                now.remove(spend.id)
            }
        }
        if now != gone { gone = now }
    }

    func balance(at place: MultisigPlace, in id: UUID) -> UInt64 {
        (coins[id] ?? []).filter { $0.place == place }.reduce(UInt64(0)) { $0.addingSaturated($1.utxo.amount) }
    }

    /// Its history has been read since K opened: an address handed out before that could have been used already.
    func isReadyToAdd(_ id: UUID) async -> Bool {
        if historyReadAt[id] != nil { return true }
        _ = await refresh(id, deep: true)
        return historyReadAt[id] != nil
    }

    /// Puts the next receive address on the list: one taken off it and never used first. None once there are
    /// as many unused ones in a row as the other signers' K (and a restore) looks at.
    func addAddress(to id: UUID) -> MultisigPlace? {
        guard let wallet = wallet(id) else { return nil }
        let first = wallet.highest[wallet.branch * 2 + MultisigPlace.receive].map { $0 + 1 } ?? 0
        func place(_ index: UInt32) -> MultisigPlace { MultisigPlace(cosigner: wallet.branch, chain: MultisigPlace.receive, index: index) }
        let hidden = first <= wallet.lastReceive ? (first...wallet.lastReceive).first { wallet.isHidden(place($0)) } : nil
        let index = hidden ?? max(wallet.lastReceive + 1, first)
        guard index <= wallet.lastReachable else { return nil }
        update(id) { $0.reveal(index) }
        return place(index)
    }

    /// Every address watched, lowercased: what stays inside the wallet in an address's history.
    func ownAddresses(of id: UUID) async -> Set<String> {
        guard let wallet = wallet(id) else { return [] }
        return Set(await Self.addresses(of: wallet.places, in: wallet.group).keys.map { $0.lowercased() })
    }

    /// "Multisig 1 · Address #2" when one address pays it all, else just the wallet.
    func sourceName(of transaction: MultisigTransaction, in id: UUID) -> String {
        guard let wallet = wallet(id) else { return "" }
        let places = Set(transaction.inputs.map(\.place))
        guard places.count == 1, let place = places.first else { return wallet.label }
        return "\(wallet.label) · \(wallet.name(of: place))"
    }

    // MARK: Sending

    /// Coins a spend may use: none a send has just spent, no mining reward too young, none carrying a token.
    private func spendable(_ id: UUID, from place: MultisigPlace?) async throws -> [MultisigCoin] {
        guard await refresh(id, deep: historyReadAt[id] == nil), let all = coins[id] else { throw Failure.unreadable }
        let utxos = all.map(\.utxo)
        let score = await ChatService.shared.resolveVirtualDaaScore(nil, utxos: utxos)
        // no DAA score: no mining reward, as Cold Storage's sends (audit 2026-12-10 L10)
        let matured = score == nil ? utxos.filter { !$0.isCoinbase } : utxos
        let usable = Set(ChatService.shared.unreservedUtxos(ChatService.spendableUtxos(matured, virtualDaaScore: score))
            .filter { $0.covenantId == nil }.map(\.id))
        return all.filter { usable.contains($0.utxo.id) && (place == nil || $0.place == place) }
    }

    /// The most coins one spend takes: KasSigner's own limit, and a request that fits 64 of K's codes (the most
    /// a unit reads) with every cosigner's signature in it.
    private static func maxCoins(_ group: MultisigGroup) -> Int {
        let signedInput = 94 + group.redeemLength + 66 * group.total + 14
        return min(KsptCodec.maxInputsV6, 7_500 / signedInput)
    }

    /// `storageMass`: the spend's storage mass when known; the fee is for the larger of the two masses, as a node judges it
    /// (audit 2026-12-21 L-Cold: on compute mass alone a small send from a big coin waited hours).
    private static func fee(_ group: MultisigGroup, coins: Int, outputs: [Int], rate: UInt64, storageMass: UInt64 = 0) -> UInt64 {
        // a gram over the worked-out mass: the node's minimum is strict, and a spend every KasSigner signed refused for
        // one gram means signing it all again (Android's audit 2026-12-07 L13)
        let compute = ColdStorageSendEngine.calculateMass(numInputs: coins, outputScriptLens: outputs, payloadSize: 0,
                                                          sigOpCountPerInput: group.total, sigScriptLenPerInput: UInt64(group.signatureScriptLength))
        return ColdStorageSendEngine.calculateFee(mass: max(compute, storageMass) + 1, rateSompiPerGram: rate)
    }

    /// The coins of this wallet's spends still waiting for signatures.
    private func coinsWaiting(in id: UUID) -> Set<String> {
        guard let group = wallet(id)?.group else { return [] }
        return Set(spends(of: id).filter { !gone.contains($0.id) }
            .flatMap { (try? self.transaction(of: $0.kspt, group: group))?.inputs.map(\.outpoint) ?? [] })
    }

    /// It uses a coin of a spend still waiting: once one of the two is sent, the other can't be.
    func replacesWaiting(_ transaction: MultisigTransaction, in id: UUID) -> Bool {
        let waiting = coinsWaiting(in: id)
        return transaction.inputs.contains { waiting.contains($0.outpoint) }
    }

    /// Largest first, those of waiting spends last; before all, a coin of a send that may still land (so at
    /// most one of the two can).
    private func ordered(_ coins: [MultisigCoin], in id: UUID) -> [MultisigCoin] {
        let waiting = coinsWaiting(in: id)
        let largest = coins.sorted { $0.utxo.amount > $1.utxo.amount }
        func isWaiting(_ coin: MultisigCoin) -> Bool { waiting.contains("\(coin.utxo.outpoint.transactionId):\(coin.utxo.outpoint.index)") }
        var sorted = largest.filter { !isWaiting($0) } + largest.filter(isWaiting)
        if let lead = ChatService.shared.conflictingOutpoint(in: coins.map(\.utxo)),
           let at = sorted.firstIndex(where: { "\($0.utxo.outpoint.transactionId):\($0.utxo.outpoint.index)" == lead }) {
            sorted.insert(sorted.remove(at: at), at: 0)
        }
        return sorted
    }

    /// The most one spend can send to `address`, from one of its addresses or from them all.
    func maxAmount(_ id: UUID, from place: MultisigPlace? = nil, to address: String, rate: UInt64) async throws -> UInt64 {
        guard let wallet = wallet(id) else { return 0 }
        let taken = Array(ordered(try await spendable(id, from: place), in: id).prefix(Self.maxCoins(wallet.group)))
        guard !taken.isEmpty else { throw Failure.noCoins }
        let total = taken.reduce(UInt64(0)) { $0.addingSaturated($1.utxo.amount) }
        let script = KaspaAddress.scriptPublicKey(from: address)?.count ?? 35
        let computeFee = Self.fee(wallet.group, coins: taken.count, outputs: [script], rate: rate)
        guard total > computeFee else { return 0 }
        let fee = Self.fee(wallet.group, coins: taken.count, outputs: [script], rate: rate,
                           storageMass: KasiaTransactionBuilder.storageMass(inputAmounts: taken.map(\.utxo.amount), outputAmounts: [total - computeFee]))
        return total > fee ? total - fee : 0
    }

    /// Builds a spend to `address`, its change to a fresh address of the wallet. Nothing is signed or sent.
    func build(_ id: UUID, from place: MultisigPlace? = nil, to address: String, amount: UInt64, rate: UInt64) async throws -> MultisigTransaction {
        guard self.wallet(id) != nil, amount > 0 else { throw Failure.unreadable }
        guard KaspaAddress.isValidOnActiveNetwork(address), let script = KaspaAddress.scriptPublicKey(from: address) else { throw KasiaError.invalidAddress }
        let available = ordered(try await spendable(id, from: place), in: id)
        guard !available.isEmpty else { throw Failure.noCoins }
        // after the read: it may have moved the addresses on
        guard let wallet = wallet(id) else { throw Failure.unreadable }
        let group = wallet.group
        let limit = Self.maxCoins(group)

        func fits(_ coins: [MultisigCoin], _ outputs: [UInt64]) -> Bool {
            KasiaTransactionBuilder.fitsStorageMass(inputAmounts: coins.map(\.utxo.amount), outputAmounts: outputs)
        }
        var taken: [MultisigCoin] = []
        var total: UInt64 = 0
        var change: UInt64 = 0
        var chosen = false
        for coin in available.prefix(limit) {
            taken.append(coin)
            total = total.addingSaturated(coin.utxo.amount)
            guard total >= amount else { continue }
            let inputs = taken.map(\.utxo.amount)
            let bare = Self.fee(group, coins: taken.count, outputs: [script.count], rate: rate,
                                storageMass: KasiaTransactionBuilder.storageMass(inputAmounts: inputs, outputAmounts: [amount]))
            var withChange = Self.fee(group, coins: taken.count, outputs: [script.count, 35], rate: rate)
            guard total - amount >= bare else { continue }
            let left = total - amount
            // priced on storage mass too, the change being what's left after the fee (audit 2026-12-21 L-Cold)
            for _ in 0..<4 where left > withChange {
                let priced = Self.fee(group, coins: taken.count, outputs: [script.count, 35], rate: rate,
                                      storageMass: KasiaTransactionBuilder.storageMass(inputAmounts: inputs, outputAmounts: [amount, left - withChange]))
                guard priced > withChange else { break }
                withChange = priced
            }
            // Change that can stand as an output of its own stays in the wallet; a remainder too small for
            // one goes to the fee, up to the amount other sends allow. In between, another coin is added.
            // and the fee covers the change it ends with, or the loop stopped short: then another coin (review)
            let covers = left > withChange && Self.fee(group, coins: taken.count, outputs: [script.count, 35], rate: rate,
                storageMass: KasiaTransactionBuilder.storageMass(inputAmounts: inputs, outputAmounts: [amount, left - withChange])) <= withChange
            if covers, fits(taken, [amount, left - withChange]) {
                change = left - withChange
                chosen = true
                break
            }
            if left - bare <= KasiaTransactionBuilder.maxFoldedChangeSompi, fits(taken, [amount]) {
                change = 0
                chosen = true
                break
            }
        }
        guard chosen else {
            let everything = available.reduce(UInt64(0)) { $0.addingSaturated($1.utxo.amount) }
            if total >= amount.addingSaturated(Self.fee(group, coins: taken.count, outputs: [script.count], rate: rate)) {
                throw KasiaError.networkError(KasiaTransactionBuilder.smallSendMassMessage)
            }
            throw available.count > limit && everything > amount ? Failure.tooManyCoins : Failure.notEnough
        }

        var outputs: [(address: String, amount: UInt64, place: MultisigPlace?)] = [(address, amount, ownPlace(of: address, in: wallet))]
        if change > 0 {
            // taken when the spend is kept (`keep`): a Review opened and closed uses up nothing
            let place = MultisigPlace(cosigner: wallet.branch, chain: MultisigPlace.change, index: wallet.changeIndex)
            outputs.append((try group.address(at: place), change, place))
        }
        return try MultisigTransaction(group: group, coins: taken.map { ($0.utxo, $0.place) }, outputs: outputs)
    }

    /// A recipient that is this wallet's own address (moving coins inside it): marked for KasSigner as change is.
    private func ownPlace(of address: String, in wallet: MultisigWallet) -> MultisigPlace? {
        wallet.places.first { (try? wallet.group.address(at: $0)) == address }
    }

    /// Whether every coin of a transaction is still there, at the amount it says: one made on another phone, or
    /// signed days later.
    func coinsAreThere(_ transaction: MultisigTransaction) async throws {
        let inputs = Array(Set(transaction.inputs.map(\.address)))
        // only the REST API: it can't say the coins are gone (L23, L29)
        guard let read = try? await NodePoolService.shared.getUtxosByAddressesSourced(inputs), !read.fromRest else {
            throw Failure.unreadable
        }
        let utxos = read.utxos
        let amounts = Dictionary(utxos.map { ("\($0.outpoint.transactionId):\($0.outpoint.index)", $0.amount) }, uniquingKeysWith: { a, _ in a })
        guard transaction.inputs.allSatisfy({ amounts[$0.outpoint] == $0.amount }) else { throw Failure.coinsGone }
    }

    // MARK: Waiting for signatures

    func spends(of id: UUID) -> [MultisigSpend] { spends.filter { $0.walletId == id }.sorted { $0.createdAt > $1.createdAt } }

    /// Keeps a spend, or adds to the one already here for the same transaction.
    func keep(_ transaction: MultisigTransaction, for id: UUID, recipientName: String? = nil) throws -> MultisigSpend {
        if let at = spends.firstIndex(where: { $0.walletId == id && (try? self.transaction(of: $0.kspt, group: transaction.group))?.isSameTransaction(as: transaction) == true }) {
            let held = try self.transaction(of: spends[at].kspt, group: transaction.group)
            spends[at].kspt = try ((try? held.adding(transaction)) ?? held).kspt()
            saveList(spends, key: Self.spendsKey)
            return spends[at]
        }
        let spend = MultisigSpend(walletId: id, kspt: try transaction.kspt(), recipientName: recipientName)
        spends.append(spend)
        saveList(spends, key: Self.spendsKey)
        update(id) { wallet in
            for place in transaction.outputs.compactMap(\.place)
            where place.cosigner == wallet.branch && place.chain == MultisigPlace.change && wallet.isWithinReach(place) {
                wallet.nextChange = max(wallet.nextChange, place.index + 1)
            }
        }
        return spend
    }

    func replace(_ spend: MultisigSpend, with transaction: MultisigTransaction) throws {
        guard let at = spends.firstIndex(where: { $0.id == spend.id }) else { return }
        spends[at].kspt = try transaction.kspt()
        saveList(spends, key: Self.spendsKey)
    }

    func delete(_ spend: MultisigSpend) {
        spends.removeAll { $0.id == spend.id }
        saveList(spends, key: Self.spendsKey)
    }

    /// Sends a spend with all its signatures. It stays in the list unless the network took it.
    func send(_ spend: MultisigSpend) async throws -> String {
        guard let wallet = wallet(spend.walletId), let owner = account else { throw Failure.unreadable }
        let transaction = try self.transaction(of: spend.kspt, group: wallet.group)
        let finished = try transaction.finished()
        do {
            try await coinsAreThere(transaction)
        } catch Failure.coinsGone {
            // another signer, or an earlier try that said it didn't know, may have sent this very transaction
            fates[transaction.txId] = nil
            guard await fate(of: transaction) == .sent else { throw Failure.coinsGone }
            return finishSent(spend, transaction, txId: transaction.txId, owner: owner)
        }
        let (txId, _) = try await NodePoolService.shared.submitTransaction(finished, allowOrphan: false, escalateOrphan: false,
                                                                          marksUnknownOutcome: !transaction.payments.isEmpty)
        return finishSent(spend, transaction, txId: txId, owner: owner)
    }

    private func finishSent(_ spend: MultisigSpend, _ transaction: MultisigTransaction, txId: String, owner: String) -> String {
        AddressActivityNotifier.shared.markOwnTransaction(txId)
        if account == owner {
            delete(spend)
            fates[txId] = (.sent, Date())
        } else {
            // switched meanwhile: it leaves the account it was sent from, not "waiting" there until its fate is read
            // (Android's audit 2026-12-07)
            let key = Self.spendsKey + owner
            // entry by entry, unreadable ones kept as they were (audit 2026-12-10-2 M4)
            if let data = UserDefaults.standard.data(forKey: key),
               var saved = SavedList.decodeEach(MultisigSpend.self, from: data) {
                saved.items.removeAll { $0.id == spend.id }
                if let encoded = SavedList.encodeEach(saved.items, keeping: saved.unreadable) { UserDefaults.standard.set(encoded, forKey: key) }
            }
        }
        return txId
    }
}
