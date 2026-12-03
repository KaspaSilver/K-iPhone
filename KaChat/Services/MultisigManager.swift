import Foundation
import Combine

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
    /// The K address behind each key, by position: picked on Keys, or from the signers' chat (who posted the
    /// key, or what another signer's wallet or transaction says). Never this person's own (`ownPosition`).
    private(set) var signerAddresses: [Int: String]?
    /// Those picked by hand, or who posted the key themselves: no later message changes them.
    private(set) var pickedSigners: Set<Int>?
    var people: [Int: String] { signerAddresses ?? [:] }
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
    /// Where its signers talk: a transaction to sign goes there in one tap, and signatures posted there are
    /// added by themselves.
    var chat: MultisigChat?

    /// The branch addresses are handed out on.
    var branch: UInt32 { UInt32(ownPosition ?? 0) }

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

    /// `firm`: picked by hand, or the person posted that key: only another pick by hand changes it.
    mutating func setPerson(_ address: String?, at position: Int, byHand: Bool, firm: Bool = false) {
        let held = pickedSigners ?? []
        guard (0..<group.total).contains(position), byHand || !held.contains(position) else { return }
        var all = people
        if let address {
            let others = all.filter { $0.key != position && $0.value == address }.map(\.key)
            // one person, one key: a message can't take someone from the key they're firmly on
            if !byHand, others.contains(where: held.contains) { return }
            for other in others { all[other] = nil }
        }
        all[position] = address
        signerAddresses = all
        if byHand || firm { pickedSigners = held.union([position]) }
    }

    @MainActor
    func cosignerName(_ position: Int) -> String {
        if let name = names[position], !name.isEmpty { return name }
        if position != ownPosition, let address = people[position] { return ContactsManager.shared.displayName(for: address) }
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
        wallets = load([MultisigWallet].self, key: Self.walletsKey) ?? []
        spends = load([MultisigSpend].self, key: Self.spendsKey) ?? []
        let known = load([String: UInt64].self, key: Self.balancesKey) ?? [:]
        balances = Dictionary(known.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } }, uniquingKeysWith: { first, _ in first })
        AddressActivityNotifier.shared.coldStorageAccountsChanged()
    }

    /// Delete Account: everything of one account's.
    func removeAllData(forWalletAddress address: String) {
        let address = address.lowercased()
        for key in [Self.walletsKey, Self.spendsKey, Self.balancesKey, Self.ownKeysKey] {
            UserDefaults.standard.removeObject(forKey: key + address)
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

    private func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let account, let data = UserDefaults.standard.data(forKey: key + account) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        guard let account, let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: key + account)
    }

    private func saveWallets(watchChanged: Bool = true) {
        save(wallets, key: Self.walletsKey)
        if watchChanged { AddressActivityNotifier.shared.coldStorageAccountsChanged() }
    }

    // MARK: Wallets

    func wallet(_ id: UUID) -> MultisigWallet? { wallets.first { $0.id == id } }
    func wallet(of group: MultisigGroup) -> MultisigWallet? { wallets.first { $0.group == group } }

    var nextLabel: String {
        String(format: AppLocalization.string("Multisig %lld"), locale: AppLocalization.locale, Int64(wallets.count + 1))
    }

    /// The same keys and signatures needed are the same wallet: adding it again only names it.
    @discardableResult
    func add(_ group: MultisigGroup, label: String, ownPosition: Int?, names: [Int: String] = [:]) -> MultisigWallet {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let at = wallets.firstIndex(where: { $0.group == group }) {
            if !name.isEmpty { wallets[at].label = name }
            if let ownPosition { wallets[at].ownPosition = ownPosition }
            saveWallets()
            return wallets[at]
        }
        let wallet = MultisigWallet(label: name.isEmpty ? nextLabel : name, group: group, ownPosition: ownPosition, names: names)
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
        wallets.removeAll { $0.id == id }
        spends.removeAll { $0.walletId == id }
        balances[id] = nil
        coins[id] = nil
        saveWallets()
        save(spends, key: Self.spendsKey)
        saveBalances()
    }

    private func saveBalances() {
        save(Dictionary(uniqueKeysWithValues: balances.map { ($0.key.uuidString, $0.value) }), key: Self.balancesKey)
    }

    /// Keys of this person's sent to whoever is making a wallet: when that wallet comes back, K knows which of
    /// its keys is theirs.
    func rememberOwnKey(_ kpub: String) {
        let keys = load([String].self, key: Self.ownKeysKey) ?? []
        if !keys.contains(kpub) { save(keys + [kpub], key: Self.ownKeysKey) }
    }

    func ownKey(in group: MultisigGroup) -> String? { group.kpubs.first(where: isOwnKey) }

    func isOwnKey(_ kpub: String) -> Bool { (load([String].self, key: Self.ownKeysKey) ?? []).contains(kpub) }

    /// Ties a wallet to the chat its signers use, and names its cosigners after who posted each key there. Once
    /// it has one, only picking another by hand changes it: a card forwarded somewhere else doesn't.
    func link(_ id: UUID, to chat: MultisigChat, chosen: Bool = false) {
        update(id, watchChanged: false) { wallet in
            if chosen || wallet.chat?.name == nil { wallet.chat = chat }
        }
        learnPeople(id, from: chat)
    }

    /// Who holds which key, as the chat says: who posted each key, for good; for keys nobody posted, the newest
    /// wallet or transaction of another signer that names them. Nobody picked by hand changes, only the wallet's
    /// own chat counts, and it never says which key is this person's.
    func learnPeople(_ id: UUID, from chat: MultisigChat) {
        guard let wallet = wallet(id), wallet.chat == chat else { return }
        let own = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        var posters: [Int: String] = [:]
        for (kpub, posted) in chat.keys {
            if let position = wallet.group.position(of: kpub), let sender = posted.isOutgoing ? own : posted.sender?.lowercased() { posters[position] = sender }
        }
        let signers = Set(posters.values).union(wallet.people.values)
        var named: [Int: String] = [:]
        // a chat can be about several wallets: only messages about this one
        for posted in chat.posted([.request, .wallet]) where !posted.isOutgoing {
            guard let sender = posted.sender?.lowercased(), signers.isEmpty || signers.contains(sender) else { continue }
            let people = MultisigMessage.people(in: posted.text)
            guard !people.isEmpty, MultisigRequestReader.isAbout(posted.text, wallet: wallet) else { continue }
            named.merge(people) { _, newer in newer }
        }
        guard !posters.isEmpty || !named.isEmpty else { return }
        update(id, watchChanged: false) { wallet in
            for position in 0..<wallet.group.total where position != wallet.ownPosition {
                if let poster = posters[position] {
                    if poster != own { wallet.setPerson(poster, at: position, byHand: false, firm: true) }
                } else if let address = named[position], address != own {
                    wallet.setPerson(address, at: position, byHand: false)
                }
            }
        }
    }

    func setPerson(_ address: String?, at position: Int, in id: UUID) {
        update(id, watchChanged: false) { wallet in
            wallet.setPerson(address?.lowercased(), at: position, byHand: true)
            // the name picked replaces one typed before
            wallet.names[position] = nil
            if address != nil, wallet.ownPosition == position { wallet.ownPosition = nil }
        }
    }

    /// What goes with a wallet or a transaction sent in a chat, this person's own key included.
    func peopleToShare(_ id: UUID) -> [Int: String] {
        guard let wallet = wallet(id) else { return [:] }
        var people = wallet.people
        if let position = wallet.ownPosition { people[position] = WalletManager.shared.currentWallet?.publicAddress.lowercased() }
        return people
    }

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
            spend.walletId == id && (try? MultisigTransaction(kspt: spend.kspt, group: transaction.group))?.isSameTransaction(as: transaction) == true
        }
        save(spends, key: Self.spendsKey)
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
        // each pass can only widen a branch
        for _ in 0..<10 {
            guard let wallet = wallet(id) else { return false }
            let places = wallet.places
            let byAddress = await Self.addresses(of: places, in: wallet.group)
            guard !Task.isCancelled, owner == account,
                  let utxos = try? await NodePoolService.shared.getUtxosByAddresses(Array(byAddress.keys)),
                  !Task.isCancelled, owner == account, self.wallet(id) != nil else { return false }
            let found = utxos.compactMap { utxo in byAddress[utxo.address].map { MultisigCoin(utxo: utxo, place: $0) } }
            // nothing found and its history never read: not known to be empty
            if found.isEmpty, wallet.historyWasRead != true { return false }
            coins[id] = found
            balances[id] = found.reduce(UInt64(0)) { $0.addingSaturated($1.utxo.amount) }
            saveBalances()
            let before = wallet.highest
            update(id) { wallet in
                for coin in found {
                    let key = coin.place.cosigner * 2 + coin.place.chain
                    wallet.highest[key] = max(wallet.highest[key] ?? 0, coin.place.index)
                }
            }
            if self.wallet(id)?.highest == before {
                noteGone(id, watched: Set(places), held: Set(found.map { "\($0.utxo.outpoint.transactionId):\($0.utxo.outpoint.index)" }))
                return true
            }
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
        guard await refresh(id, deep: true) else { throw Failure.unreadable }
        guard isFine() else { throw Failure.changeOutOfReach }
    }

    private func noteGone(_ id: UUID, watched: Set<MultisigPlace>, held: Set<String>) {
        guard let group = wallet(id)?.group else { return }
        var now = gone
        for spend in spends(of: id) {
            let inputs = (try? MultisigTransaction(kspt: spend.kspt, group: group))?.inputs ?? []
            if inputs.contains(where: { watched.contains($0.place) && !held.contains($0.outpoint) }) {
                now.insert(spend.id)
            } else {
                now.remove(spend.id)
            }
        }
        if now != gone { gone = now }
    }

    func balance(at place: MultisigPlace, in id: UUID) -> UInt64 {
        (coins[id] ?? []).filter { $0.place == place }.reduce(0) { $0.addingSaturated($1.utxo.amount) }
    }

    /// The next receive address never used, on the person's own branch; the shown ones first.
    func freshReceivePlace(for id: UUID) async -> MultisigPlace? {
        let owner = account
        await refresh(id)
        guard owner == account, let wallet = wallet(id) else { return nil }
        let first = wallet.highest[wallet.branch * 2].map { $0 + 1 } ?? 0
        var index = first
        while index <= wallet.lastReceive {
            let place = MultisigPlace(cosigner: wallet.branch, chain: MultisigPlace.receive, index: index)
            if let address = try? wallet.group.address(at: place), balance(at: place, in: id) == 0,
               await ChatService.shared.spendingAddressUsedState(address) == false { return place }
            guard owner == account else { return nil }
            index += 1
        }
        return addReceiveAddress(to: id)
    }

    /// Shows one more receive address, never further ahead than the other signers' K looks.
    @discardableResult
    func addReceiveAddress(to id: UUID) -> MultisigPlace? {
        guard let wallet = wallet(id) else { return nil }
        let first = wallet.highest[wallet.branch * 2].map { $0 + 1 } ?? 0
        // the first one shown is #0
        var next = max(wallet.lastReceive + 1, first)
        if next > first + MultisigWallet.gap - 1 { next = first }
        update(id) { $0.lastReceive = max($0.lastReceive, next) }
        return MultisigPlace(cosigner: wallet.branch, chain: MultisigPlace.receive, index: next)
    }

    // MARK: Sending

    /// Coins a spend may use: none a send has just spent, no mining reward too young, none carrying a token.
    private func spendable(_ id: UUID) async throws -> [MultisigCoin] {
        guard await refresh(id, deep: historyReadAt[id] == nil), let all = coins[id] else { throw Failure.unreadable }
        let utxos = all.map(\.utxo)
        let score = await ChatService.shared.resolveVirtualDaaScore(nil, utxos: utxos)
        let usable = Set(ChatService.shared.unreservedUtxos(ChatService.spendableUtxos(utxos, virtualDaaScore: score))
            .filter { $0.covenantId == nil }.map(\.id))
        return all.filter { usable.contains($0.utxo.id) }
    }

    /// The most coins one spend takes: KasSigner's own limit, and a request that fits 64 of K's codes (the most
    /// a unit reads) with every cosigner's signature in it.
    private static func maxCoins(_ group: MultisigGroup) -> Int {
        let signedInput = 94 + group.redeemLength + 66 * group.total + 14
        return min(KsptCodec.maxInputsV6, 7_500 / signedInput)
    }

    private static func fee(_ group: MultisigGroup, coins: Int, outputs: [Int], rate: UInt64) -> UInt64 {
        ColdStorageSendEngine.calculateFee(
            mass: ColdStorageSendEngine.calculateMass(numInputs: coins, outputScriptLens: outputs, payloadSize: 0,
                                                      sigOpCountPerInput: group.total, sigScriptLenPerInput: UInt64(group.signatureScriptLength)),
            rateSompiPerGram: rate
        )
    }

    /// The coins of this wallet's spends still waiting for signatures.
    private func coinsWaiting(in id: UUID) -> Set<String> {
        guard let group = wallet(id)?.group else { return [] }
        return Set(spends(of: id).filter { !gone.contains($0.id) }
            .flatMap { (try? MultisigTransaction(kspt: $0.kspt, group: group))?.inputs.map(\.outpoint) ?? [] })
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

    /// The most one spend can send to `address`.
    func maxAmount(_ id: UUID, to address: String, rate: UInt64) async throws -> UInt64 {
        guard let wallet = wallet(id) else { return 0 }
        let taken = Array(ordered(try await spendable(id), in: id).prefix(Self.maxCoins(wallet.group)))
        guard !taken.isEmpty else { throw Failure.noCoins }
        let total = taken.reduce(UInt64(0)) { $0.addingSaturated($1.utxo.amount) }
        let script = KaspaAddress.scriptPublicKey(from: address)?.count ?? 35
        let fee = Self.fee(wallet.group, coins: taken.count, outputs: [script], rate: rate)
        return total > fee ? total - fee : 0
    }

    /// Builds a spend to `address`, its change to a fresh address of the wallet. Nothing is signed or sent.
    func build(_ id: UUID, to address: String, amount: UInt64, rate: UInt64) async throws -> MultisigTransaction {
        guard self.wallet(id) != nil, amount > 0 else { throw Failure.unreadable }
        guard KaspaAddress.isValidOnActiveNetwork(address), let script = KaspaAddress.scriptPublicKey(from: address) else { throw KasiaError.invalidAddress }
        let available = ordered(try await spendable(id), in: id)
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
            let bare = Self.fee(group, coins: taken.count, outputs: [script.count], rate: rate)
            let withChange = Self.fee(group, coins: taken.count, outputs: [script.count, 35], rate: rate)
            guard total >= amount, total - amount >= bare else { continue }
            let left = total - amount
            // Change that can stand as an output of its own stays in the wallet; a remainder too small for
            // one goes to the fee, up to the amount other sends allow. In between, another coin is added.
            if left > withChange, fits(taken, [amount, left - withChange]) {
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
        guard let utxos = try? await NodePoolService.shared.getUtxosByAddresses(Array(Set(transaction.inputs.map(\.address)))) else {
            throw Failure.unreadable
        }
        let amounts = Dictionary(utxos.map { ("\($0.outpoint.transactionId):\($0.outpoint.index)", $0.amount) }, uniquingKeysWith: { a, _ in a })
        guard transaction.inputs.allSatisfy({ amounts[$0.outpoint] == $0.amount }) else { throw Failure.coinsGone }
    }

    // MARK: Waiting for signatures

    func spends(of id: UUID) -> [MultisigSpend] { spends.filter { $0.walletId == id }.sorted { $0.createdAt > $1.createdAt } }

    /// Keeps a spend, or adds to the one already here for the same transaction.
    func keep(_ transaction: MultisigTransaction, for id: UUID, recipientName: String? = nil) throws -> MultisigSpend {
        if let at = spends.firstIndex(where: { $0.walletId == id && (try? MultisigTransaction(kspt: $0.kspt, group: transaction.group))?.isSameTransaction(as: transaction) == true }) {
            let held = try MultisigTransaction(kspt: spends[at].kspt, group: transaction.group)
            spends[at].kspt = try ((try? held.adding(transaction)) ?? held).kspt()
            save(spends, key: Self.spendsKey)
            return spends[at]
        }
        let spend = MultisigSpend(walletId: id, kspt: try transaction.kspt(), recipientName: recipientName)
        spends.append(spend)
        save(spends, key: Self.spendsKey)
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
        save(spends, key: Self.spendsKey)
    }

    func delete(_ spend: MultisigSpend) {
        spends.removeAll { $0.id == spend.id }
        save(spends, key: Self.spendsKey)
    }

    /// Sends a spend with all its signatures. It stays in the list unless the network took it.
    func send(_ spend: MultisigSpend) async throws -> String {
        guard let wallet = wallet(spend.walletId) else { throw Failure.unreadable }
        let transaction = try MultisigTransaction(kspt: spend.kspt, group: wallet.group)
        let finished = try transaction.finished()
        do {
            try await coinsAreThere(transaction)
        } catch Failure.coinsGone {
            // another signer, or an earlier try that said it didn't know, may have sent this very transaction
            fates[transaction.txId] = nil
            guard await fate(of: transaction) == .sent else { throw Failure.coinsGone }
            return finishSent(spend, transaction, txId: transaction.txId)
        }
        let (txId, _) = try await NodePoolService.shared.submitTransaction(finished, allowOrphan: false, escalateOrphan: false,
                                                                          marksUnknownOutcome: !transaction.payments.isEmpty)
        return finishSent(spend, transaction, txId: txId)
    }

    private func finishSent(_ spend: MultisigSpend, _ transaction: MultisigTransaction, txId: String) -> String {
        // an account switched to meanwhile has its own list
        if wallet(spend.walletId) != nil {
            delete(spend)
            fates[txId] = (.sent, Date())
            AddressActivityNotifier.shared.markOwnTransaction(txId)
        }
        MultisigChatRouter.shared.changed.send(transaction.txId)
        return txId
    }

    // MARK: A request as text

    /// What Copy Request puts on the clipboard, to send a cosigner somewhere else: the KSPT in hex.
    nonisolated static func text(of kspt: Data) -> String { kspt.hexString }

    nonisolated static func kspt(fromText text: String) -> Data? {
        // a message copied out of a chat may start with a line of names
        let body = text.hasPrefix("#") ? text.drop { !$0.isNewline } : text[...]
        let packed = String(body.filter { !$0.isWhitespace })
        // hex is also valid base64, so it's tried first; a chat's own form is base64 (`MultisigMessage`)
        guard let data = Data(hexString: packed) ?? Data(base64Encoded: packed), KsptCodec.looksLikeKspt(data) else { return nil }
        return data
    }
}
