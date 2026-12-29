import Combine
import Foundation
import P256K
import UIKit

/// Invites for the signed-in account: how many are free, making one, opening one, and sending back the ones nobody
/// opened. Everything shown is what the network says; what's saved here only remembers which links were made.
@MainActor
final class InviteManager: ObservableObject {
    static let shared = InviteManager()

    typealias State = KaspaGiftManager.State

    /// A link this account made.
    struct Made: Codable, Equatable, Identifiable {
        /// The saved coin it was made from, "txid:index": with the words, all it takes to make the link again.
        let coin: String
        let address: String
        var createdAt = Date()
        var txId: String?
        var checks = 0
        var id: String { address }
    }

    /// A username of this account's and how many invites it has earned.
    struct Earner: Equatable, Identifiable {
        let record: KachatNames.NameRecord
        let count: Int
        /// When it earns the next one; nil at five, and for one that can't.
        let next: Date?
        var id: String { record.name }
    }

    /// The inviter of each link this phone tried to open: a sure mark made later carries it (L22). Kept with the account,
    /// so a launch after K was killed still knows it (audit 2026-12-08-2 L24).
    private var triedInviters: [String: String] = [:]
    /// Links whose spend reached the node in this try: a `.gone` after that may be this phone's own send that landed
    /// (audit 2026-12-08-2 M10).
    private var submitted: Set<String> = []

    enum Failure: LocalizedError {
        case signedOut, noneReady, potLow, slow, gone, own, openedOne, notNew

        var errorDescription: String? {
            switch self {
            case .signedOut: return AppLocalization.string("Sign in again to do this.")
            case .noneReady: return AppLocalization.string("No invite is ready yet.")
            case .potLow: return AppLocalization.string("The shared pot is too low right now. Your invites stay saved.")
            case .slow: return AppLocalization.string("The network is busy. Your invites are safe. Try again in a moment.")
            case .gone: return AppLocalization.string("This invite isn't there any more. It may have been opened or gone back.")
            case .own: return AppLocalization.string("This is your own invite. Send it to someone new.")
            case .notNew: return AppLocalization.string("Invites are for people who are new. You already have a username.")
            case .openedOne: return AppLocalization.string("An invite was already opened on this phone. They're for people who are new.")
            }
        }
    }

    /// In the pot; nil until the network said.
    @Published private(set) var potSompi: UInt64?
    @Published private(set) var earners: [Earner] = []
    /// Taken out of the pot and not given away yet.
    @Published private(set) var savedCount = 0
    @Published private(set) var made: [Made] = []
    @Published private(set) var states: [String: State] = [:]
    /// Everything above has been read at least once for this account.
    @Published private(set) var isLoaded = false
    @Published private(set) var isMaking = false
    /// Link addresses being opened or sent back.
    @Published private(set) var working: Set<String> = []
    /// Opened by this account on this phone.
    @Published private(set) var openedHere: Set<String> = []
    /// Opened, or tried, on this phone by this account.
    private var tried: Set<String> = []
    /// The link being opened on this phone right now, by any account: claimed before `open` first waits and given up when
    /// it fails, so two quick opens (two taps, two screens) can't both pass the one-per-phone check. Never `reset()`.
    private var openingLink: String?

    private var account: String?
    private var over: [String: String] = [:]
    /// Saved invites this build couldn't read, written back unchanged on every save (audit 2026-12-10-3 M1).
    private var unreadableMade: [Data] = []
    /// What this phone just spent or sent, until every node shows it.
    private var spent: [String: Date] = [:]
    /// Links whose Kaspa was seen gone before the history showed the spend, followed once (`refresh`).
    private var followedGone = Set<String>()
    private var justSent: [String: (state: State, at: Date)] = [:]
    private var runningFor: String?
    private var loadingFor: String?
    /// This account's usernames: they rarely change, only their coins' age does.
    private var names: (at: Date, fields: [KachatNames.NameFields])?
    private var savedLookedAt: Date?
    /// Why Keep Them didn't (`InviteKeepNote`).
    @Published var keepProblem: String?
    /// What the book holds once what was just sent is in a block: a look at the nodes before that finds less.
    private var expectedSaved: (count: Int, until: Date)?

    /// Ready to give: the ones saved, and what usernames have earned since.
    var readyCount: Int { savedCount + earners.reduce(0) { $0 + $1.count } }
    var nextDate: Date? { earners.compactMap(\.next).min() }
    var hasUsername: Bool { ownsUsername || !earners.isEmpty }
    private var ownsUsername = false
    /// The links that still exist, the newest first.
    var sent: [Made] { made.filter { $0.txId != nil }.sorted { $0.createdAt > $1.createdAt } }

    // MARK: This account's own

    static func madeKey(_ wallet: String) -> String { "kachat_invites_made_\(wallet.lowercased())" }
    static func overKey(_ wallet: String) -> String { "kachat_invites_over_\(wallet.lowercased())" }
    static func openedKey(_ wallet: String) -> String { "kachat_invites_opened_\(wallet.lowercased())" }
    static func lookedKey(_ wallet: String) -> String { "kachat_invites_looked_\(wallet.lowercased())" }
    static func triedKey(_ wallet: String) -> String { "kachat_invites_tried_\(wallet.lowercased())" }
    static func triedInvitersKey(_ wallet: String) -> String { "kachat_invites_tried_inviters_\(wallet.lowercased())" }
    /// The saved invites' coins as last read: one gone that this phone didn't spend was made into a link elsewhere.
    static func bookSeenKey(_ wallet: String) -> String { "kachat_invites_book_seen_\(wallet.lowercased())" }

    func reset() {
        account = nil
        linkCache = [:]
        potSompi = nil
        earners = []
        savedCount = 0
        made = []
        unreadableMade = []
        states = [:]
        isLoaded = false
        isMaking = false
        working = []
        openedHere = []
        tried = []
        triedInviters = [:]
        submitted = []
        over = [:]
        spent = [:]
        justSent = [:]
        names = nil
        savedLookedAt = nil
        expectedSaved = nil
        forcedLookAt = nil
        discoveringFor = nil
        namesSeen = nil
        discoveryOwed = nil
        owedLook?.cancel()
        owedLook = nil
        owedLookToken = UUID()
        ownsUsername = false
        isOwner = nil
        ownerCheck = nil
        refreshedAt = nil
        followedGone = []
    }

    func load() {
        let current = WalletManager.shared.currentWallet?.publicAddress
        guard current != account else { return }
        reset()
        account = current
        guard let current else { return }
        // entry by entry: one invite this build can't read no longer empties the list for the next save (audit
        // 2026-12-10-3 M1)
        let saved = SavedList.load(Made.self, key: Self.madeKey(current))
        made = saved?.items ?? []
        unreadableMade = saved?.unreadable ?? []
        over = UserDefaults.standard.dictionary(forKey: Self.overKey(current)) as? [String: String] ?? [:]
        openedHere = Set(UserDefaults.standard.stringArray(forKey: Self.openedKey(current)) ?? [])
        tried = Set(UserDefaults.standard.stringArray(forKey: Self.triedKey(current)) ?? []).union(openedHere)
        triedInviters = UserDefaults.standard.dictionary(forKey: Self.triedInvitersKey(current)) as? [String: String] ?? [:]
        OwnCovenants.setInvites(pot: potAddress)
    }

    private func save() {
        guard let account else { return }
        SavedList.save(made, keeping: unreadableMade, key: Self.madeKey(account))
        UserDefaults.standard.set(over, forKey: Self.overKey(account))
        GiftLinkWatch.changed()
    }

    /// When each link goes back to the pot by itself (address -> ms), for the extension's words. A little early, as it's
    /// counted in blocks: canceled before then, "Nobody opened your invite" after.
    var linkEnds: [String: Double] {
        load()
        let life = Double(contracts.linkBack) * 100 * 0.98
        return Dictionary(made.map { ($0.address.lowercased(), $0.createdAt.timeIntervalSince1970 * 1000 + life) }, uniquingKeysWith: { first, _ in first })
    }

    /// Every link this account made, finished or not (`GiftLinkWatch`'s owners).
    var madeAddresses: Set<String> {
        load()
        return Set(made.map { $0.address.lowercased() })
    }

    /// Made and not yet opened or back: the push service watches these (`GiftLinkWatch`).
    var waitingAddresses: [String] {
        load()
        return made.filter { over[$0.address] == nil }.sorted { $0.createdAt > $1.createdAt }.map { $0.address.lowercased() }
    }

    private var contracts: InviteContracts { .current }
    var potAddress: String? { KachatNamesService.p2shAddress(script: contracts.potScript) }

    /// The key the saved invites are for. From the words, and used for nothing else.
    private func keeper() -> (key: Data, xonly: Data)? {
        guard let root = CovenantKeys.root() else { return nil }
        let key = CovenantKeys.derive(root, "invite:keeper", 32)
        return (try? P256K.Schnorr.PrivateKey(dataRepresentation: key)).map { (key, Data($0.xonly.bytes)) }
    }

    /// Links made again from the words, by account and coin: each was derived on every look (audit 2026-12-10-2 L10).
    private var linkCache: [String: InviteLink] = [:]

    func link(_ item: Made) -> InviteLink? {
        let cacheKey = "\(account ?? ""):\(item.coin)"
        if let cached = linkCache[cacheKey], cached.address == item.address { return cached }
        guard let root = CovenantKeys.root(), let own = KaspaGiftManager.ownKey,
              let link = InviteLink(root: root, coin: item.coin, inviter: own), link.address == item.address else { return nil }
        if linkCache.count > 500 { linkCache.removeAll() }
        linkCache[cacheKey] = link
        return link
    }

    private static func id(_ coin: UTXO) -> String { "\(coin.outpoint.transactionId.lowercased()):\(coin.outpoint.index)" }

    /// A script's coins, without those just spent: nodes list them a few seconds longer.
    private func coins(at script: Data) async throws -> [UTXO] {
        guard let address = KachatNamesService.p2shAddress(script: script) else { return [] }
        // no node answered: said so, never "gone" (audit 2026-12-08 L21, 2026-12-08-4 L13)
        let found = try await ChatService.shared.nodeAnsweredUtxos([address])
        spent = spent.filter { Date().timeIntervalSince($0.value) < 120 }
        return found.filter { $0.isPlainSpendable && $0.scriptPublicKey == script && spent[Self.id($0)] == nil }
    }

    private func savedCoins(_ keeper: Data) async throws -> [UTXO] {
        try await coins(at: contracts.bookScript(keeper: keeper)).filter { $0.amount >= InviteContracts.amount }
    }

    // MARK: How many there are

    /// Reads it all: the pot, the saved ones, and every username's age.
    func refresh() async {
        load()
        #if DEBUG
        if Self.isFake { return fake() }
        #endif
        guard let owner = account, loadingFor != owner else { return }
        loadingFor = owner
        defer { if loadingFor == owner { loadingFor = nil } }
        guard let keeper = keeper()?.xonly else { return }
        async let pot = try? coins(at: contracts.potScript)
        async let book = try? savedCoins(keeper)
        async let names = try? readEarners()
        let (potCoins, bookCoins, found) = await (pot, book, names)
        guard owner == account else { return }
        if let potCoins { potSompi = potCoins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) } }
        if let bookCoins {
            noteBook(bookCoins, owner: owner)
            let count = Self.count(bookCoins)
            if let expected = expectedSaved, count < expected.count, expected.until > Date() {
                savedCount = expected.count
            } else {
                expectedSaved = nil
                savedCount = count
            }
        }
        if let found {
            earners = found
            noteNames(found, owner: owner)
        }
        if potCoins != nil, bookCoins != nil, found != nil {
            isLoaded = true
            refreshedAt = Date()
        }
    }

    /// When everything was last read in full, for this account (`reset()` clears it).
    private var refreshedAt: Date?

    /// Pull to refresh on Invites: everything read again, and the links made on any device looked for now, whatever the
    /// book or the usernames show (owner, 2026-12-10: one made on Desktop didn't show on the iPhone).
    func rescan() async {
        await refresh()
        guard account != nil else { return }
        await discover(force: true, userAsked: true)
    }

    /// Read ahead, from the Invite button on Chats: the usernames and their ages take a while, so Invites opens ready
    /// instead of on "…" (owner, 2026-12-06). At most every two minutes; the screen itself still reads on opening.
    func refreshIfStale() async {
        load()
        if let refreshedAt, Date().timeIntervalSince(refreshedAt) < 120 { return }
        await refresh()
    }

    private static func count(_ coins: [UTXO]) -> Int { coins.reduce(0) { $0 + Int(min($1.amount / InviteContracts.amount, 100)) } }

    /// This account's usernames, and how old each one's coin is, from the node. Looked up by the username's own script: it
    /// stays the same when invites are made, whatever the registry's copy says about where it is.
    private func readEarners(isFresh: Bool = false) async throws -> [Earner] {
        let manifest = try await KachatNamesRegistry.shared.prepare()
        guard manifest.registryCovenantId.hexString == contracts.registryCovenantId else { return [] }
        let owner = account
        let fields: [KachatNames.NameFields]
        if !isFresh, let names, Date().timeIntervalSince(names.at) < 300 {
            fields = names.fields
        } else {
            fields = try await KachatNamesActions.shared.ownNamesAndOffers(heldOnly: true).names.compactMap(\.fields)
            guard owner == account else { throw Failure.signedOut }
            names = (Date(), fields)
            ownsUsername = !fields.isEmpty
        }
        guard !fields.isEmpty else { return [] }
        guard let now = await NodePoolService.shared.currentVirtualDaaScore() else { throw Failure.slow }
        let scripts = fields.map { manifest.name.script($0.encoded) }
        // nodes only: the REST API leaves out whose covenant a coin is
        let found = try await NodePoolService.shared.getUtxosByAddresses(scripts.compactMap { KachatNamesService.p2shAddress(script: $0) }, allowRestFallback: false)
        guard owner == account else { throw Failure.signedOut }
        // one that was renewed or listed since has another script: asked for again next time
        if !scripts.allSatisfy({ script in found.contains { $0.scriptPublicKey == script } }) { names = nil }
        return zip(fields, scripts).compactMap { fields, script -> Earner? in
            guard let coin = found.first(where: { $0.scriptPublicKey == script && $0.covenantId?.lowercased() == contracts.registryCovenantId }),
                  let utxo = try? KachatNamesService.convert(coin) else { return nil }
            // nodes list the coin it was a few seconds longer
            let count = spent[Self.id(coin)] != nil ? 0
                : contracts.earned(coinDaa: coin.blockDaaScore, nowDaa: now, price: fields.price, expiresAt: fields.expiresAt)
            var next: Date?
            if count < InviteContracts.most, fields.price == 0, contracts.isPaid(coinDaa: coin.blockDaaScore, expiresAt: fields.expiresAt) {
                let at = coin.blockDaaScore + UInt64(count + 1) * contracts.week
                next = Date().addingTimeInterval(at > now ? Double(at - now) / 10 : 0)
            }
            return Earner(record: .init(fields: fields, value: coin.amount, utxo: utxo), count: count, next: next)
        }
    }

    // MARK: Making one

    /// A link to give away: one of the saved ones, or taken out of the pot first.
    func make() async throws -> Made {
        load()
        #if DEBUG
        if Self.isFake, savedCount > 0 { return try await fakeLink() }
        #endif
        guard let owner = account, let keeper = keeper(), let root = CovenantKeys.root(), let own = KaspaGiftManager.ownKey else { throw Failure.signedOut }
        guard !isMaking else { throw Failure.slow }
        isMaking = true
        defer { if owner == account { isMaking = false } }

        // any of them: two phones of one account taking the same one would give out one link twice (audit 2026-12-05 L1)
        var coin = try await savedCoins(keeper.xonly).randomElement()
        guard owner == account else { throw Failure.signedOut }
        if coin == nil, savedCount > 0 {
            // the rest of the last one is still on its way into a block
            coin = try await waitForSaved(keeper.xonly, owner: owner)
        }
        if coin == nil {
            try await take(for: keeper.xonly, owner: owner)
            coin = try await waitForSaved(keeper.xonly, owner: owner)
        }
        guard owner == account else { throw Failure.signedOut }
        guard let coin else { throw Failure.slow }
        let name = Self.id(coin)
        guard let link = InviteLink(root: root, coin: name, inviter: own), let address = link.address else { throw Failure.signedOut }
        let transaction: KaspaRpcTransaction
        do {
            transaction = try contracts.make(coin: coin, link: link.key, keeperKey: keeper.key)
        } catch {
            // the network asks more than the book lets go of: busy (audit 2026-12-05 L5)
            throw Failure.slow
        }
        // known before it leaves: whatever happens next, K can find it
        made.removeAll { $0.address == address }
        made.append(Made(coin: name, address: address))
        save()
        do {
            _ = try await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false, escalateOrphan: false)
        } catch {
            guard ChatService.shared.acceptedTransactionId(from: error) != nil else {
                if error is SendOutcomeUnknownError {
                    // it may have gone all the same: it shows once its Kaspa is there
                    lookAgain(address)
                } else if owner == account {
                    made.removeAll { $0.address == address }
                    save()
                }
                throw error
            }
        }
        guard owner == account else { throw Failure.signedOut }
        spent[name] = Date()
        savedCount = max(0, savedCount - 1)
        expectedSaved = (savedCount, Date().addingTimeInterval(60))
        let id = KasiaTransactionBuilder.computeTransactionId(transaction)
        if let at = made.firstIndex(where: { $0.address == address }) { made[at].txId = id }
        states[address] = .waiting(InviteContracts.linkAmount)
        justSent[address] = (.waiting(InviteContracts.linkAmount), Date())
        save()
        return made.first { $0.address == address } ?? Made(coin: name, address: address, txId: id)
    }

    /// A send with no answer: its address says, once nodes agree.
    private func lookAgain(_ address: String) {
        Task {
            for wait in [5, 15, 40] as [UInt64] {
                try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
                // never in the background (audit 2026-12-10-2 L10), and waited for rather than skipped: from .inactive no
                // activation comes to look (audit 2026-12-10-5 M12)
                await AppActiveGate.untilActive()
                guard let item = made.first(where: { $0.address == address }), item.txId == nil, let link = link(item) else { return }
                await refresh(link)
            }
        }
    }

    private func waitForSaved(_ keeper: Data, owner: String) async throws -> UTXO? {
        for _ in 0..<40 {
            if let coin = try? await savedCoins(keeper).min(by: { $0.amount < $1.amount }) { return coin }
            try await Task.sleep(nanoseconds: 1_000_000_000)
            guard owner == account else { throw Failure.signedOut }
        }
        return nil
    }

    /// Everything the username that has saved the most has earned, out of the pot and into the book. Taking starts its
    /// count over, so never less than that.
    private func take(for keeper: Data, owner: String, from name: String? = nil) async throws {
        earners = try await readEarners(isFresh: true)
        guard owner == account else { throw Failure.signedOut }
        guard let earner = earners.filter({ name == nil || $0.id == name }).max(by: { $0.count < $1.count }), earner.count > 0 else { throw Failure.noneReady }
        let need = Self.need(earner.count)
        let actions = KachatNamesActions.shared
        let signer = try actions.ownerSigner(earner.record.fields.owner)
        let service = KachatNamesService.shared
        var tried: Set<String> = []
        var last: Error = Failure.slow
        // what was saved before: only one that wasn't there says this worked
        let before = Set(try await savedCoins(keeper).map(Self.id))
        guard owner == account else { throw Failure.signedOut }
        for attempt in 0..<5 {
            let pot = try await coins(at: contracts.potScript).sorted { $0.amount > $1.amount }
            guard owner == account else { throw Failure.signedOut }
            potSompi = pot.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            let enough = pot.filter { $0.amount >= need }
            guard !enough.isEmpty else {
                try await mergePot(pot, need: need)
                try await Task.sleep(nanoseconds: 3_000_000_000)
                guard owner == account else { throw Failure.signedOut }
                continue
            }
            // not the one everybody would pick: two people inviting at once should miss each other
            guard let coin = enough.prefix(12).filter({ !tried.contains(Self.id($0)) }).randomElement() ?? enough.randomElement() else { throw Failure.potLow }
            tried.insert(Self.id(coin))
            let env = try await service.environment(privateKey: signer.privateKey, feerate: await actions.feerate())
            let plan = try await service.builder().invite(env: env, name: earner.record, pot: try KachatNamesService.convert(coin), count: earner.count,
                                                          keeper: keeper, contracts: contracts)
            guard owner == account else { throw Failure.signedOut }
            do {
                let txId = try await service.signAndSubmit(plan, privateKey: signer.privateKey, env: env)
                guard owner == account else { throw Failure.signedOut }
                spent[Self.id(coin)] = Date()
                spent["\(KachatNames.hex(earner.record.utxo.outpoint.txid)):\(earner.record.utxo.outpoint.index)"] = Date()
                savedCount += earner.count
                expectedSaved = (savedCount, Date().addingTimeInterval(60))
                earners = earners.map { $0.id == earner.id ? Earner(record: $0.record, count: 0, next: Date().addingTimeInterval(Double(contracts.week) / 10)) : $0 }
                actions.follow(txId: txId, plan: plan)
                return
            } catch {
                if case Failure.signedOut = error { throw error }
                last = error
                AppLog.log("[Invites] taking %d, try %d: %@", earner.count, attempt + 1, error.localizedDescription)
                // someone else was faster to that coin, or this one did go: the book says
                try await Task.sleep(nanoseconds: 1_500_000_000)
                guard owner == account else { throw Failure.signedOut }
                if let saved = try? await savedCoins(keeper), saved.contains(where: { !before.contains(Self.id($0)) }) {
                    savedCount = Self.count(saved)
                    expectedSaved = (savedCount, Date().addingTimeInterval(60))
                    names = nil
                    return
                }
            }
        }
        throw last is Failure ? last : Failure.slow
    }

    /// The smallest pot coin that many can come out of.
    private static func need(_ count: Int) -> UInt64 { UInt64(count) * InviteContracts.amount + InviteContracts.leastPotCoin + InviteContracts.maxInviteFee }

    /// The pot couldn't cover what the next invite would take out of it.
    var potIsLow: Bool {
        guard savedCount == 0, let potSompi else { return false }
        return potSompi < Self.need(max(1, earners.map(\.count).max() ?? 1))
    }

    /// What a username has earned, into the book before something starts its count over (renewing, listing, moving it).
    func keep(from name: String) async throws {
        load()
        guard let owner = account, let keeper = keeper() else { throw Failure.signedOut }
        guard !isMaking else { throw Failure.slow }
        isMaking = true
        defer { if owner == account { isMaking = false } }
        try await take(for: keeper.xonly, owner: owner, from: name)
    }

    /// None of the pot's coins is big enough alone: the biggest of them into one. Very small ones take more than one go.
    private func mergePot(_ pot: [UTXO], need: UInt64) async throws {
        let small = pot.filter { InviteContracts.mergeable.contains($0.amount) }
        let some = Array(small.prefix(InviteContracts.maxPotCoins))
        let total = small.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        guard some.count >= 2, total >= need + UInt64(small.count) * InviteContracts.mergeFeePerCoin else { throw Failure.potLow }
        do {
            _ = try await NodePoolService.shared.submitTransaction(try contracts.merge(coins: some), allowOrphan: false, escalateOrphan: false)
            for coin in some { spent[Self.id(coin)] = Date() }
        } catch {
            // someone else is at it: the next look finds what they made
            AppLog.log("[Invites] putting pot coins together: %@", error.localizedDescription)
        }
    }

    // MARK: What became of one

    func state(of address: String) -> State {
        if let known = over[address] {
            let parts = known.split(separator: ":")
            let sompi = parts.count > 1 ? UInt64(parts[1]).flatMap { $0 > 0 ? $0 : nil } : nil
            return parts.first == "opened" ? .opened(sompi) : .returned(sompi)
        }
        return states[address] ?? .unknown
    }

    private func settle(_ address: String, _ state: State) {
        states[address] = state
        switch state {
        case .opened(let sompi): over[address] = "opened:\(sompi ?? 0)"
        case .returned(let sompi): over[address] = "returned:\(sompi ?? 0)"
        case .unknown, .empty, .waiting: return
        }
        // other people's invites (cards in chats) are kept too, but no more than a few hundred of them (audit 2026-12-20:
        // never trimmed); one's own always stay
        let mine = Set(made.map(\.address))
        let others = over.keys.filter { !mine.contains($0) && $0 != address }
        if others.count > Self.othersKept {
            for key in others.dropFirst(Self.othersKept) { over.removeValue(forKey: key) }
        }
        save()
    }

    /// How many other people's invites' outcomes are kept.
    private static let othersKept = 300

    @discardableResult
    /// `prefetched`: the link address's coins from `run`'s one read for all of them (audit 2026-12-10-2 L10).
    func refresh(_ link: InviteLink, prefetched: [UTXO]? = nil) async -> State {
        load()
        #if DEBUG
        if Self.isFake, let address = link.address {
            if states[address] == nil { states[address] = .waiting(InviteContracts.linkAmount) }
            return state(of: address)
        }
        #endif
        guard let address = link.address, let owner = account else {
            AppLog.log("[Invites] check: no account signed in")
            return .unknown
        }
        let known = state(of: address)
        guard over[address] == nil else { return known }
        let coins: [UTXO]
        do {
            let script = contracts.linkScript(key: link.key)
            if let prefetched {
                spent = spent.filter { Date().timeIntervalSince($0.value) < 120 }
                coins = prefetched.filter { $0.isPlainSpendable && $0.scriptPublicKey == script && spent[Self.id($0)] == nil }
            } else {
                coins = try await self.coins(at: script)
            }
        } catch {
            AppLog.log("[Invites] check: couldn't read the link's coins: %@", error.localizedDescription)
            return known
        }
        guard owner == account else { return known }
        if let recent = justSent[address], Date().timeIntervalSince(recent.at) < 90 {
            if !coins.isEmpty || recent.state.isOver { return recent.state }
        }
        // less than an invite isn't one waiting: a speck sent to one that was opened (audit 2026-12-05 L2)
        let held = coins.filter { $0.amount >= 1_000_000 }
        // Kaspa sent to one this phone opened, after it was opened, isn't the invite back: only a link with no spend
        // reads as waiting then (audit 2026-12-05, K's sister apps)
        var earlier: LinkSpend?
        if openedHere.contains(address) || tried.contains(address) {
            earlier = await linkSpend(of: address)
            // unreadable says nothing: what was opened here stays opened until the chain can say
            guard owner == account, earlier != nil else {
                if earlier == nil { AppLog.log("[Invites] check: couldn't read the link's history (opened or tried here)") }
                return known
            }
        }
        var spentEarlier = false
        if case .found? = earlier { spentEarlier = true }
        if !spentEarlier, held.reduce(UInt64(0), { $0.addingSaturated($1.amount) }) >= InviteContracts.givenSompi {
            let state = State.waiting(held.reduce(UInt64(0)) { $0.addingSaturated($1.amount) })
            states[address] = state
            // opened here, and the network dropped it
            if openedHere.contains(address) { setOpened(address, false) }
            if let at = made.firstIndex(where: { $0.address == address }), made[at].txId == nil {
                made[at].txId = held[0].outpoint.transactionId.lowercased()
                save()
            }
            return state
        }
        let read: LinkSpend?
        if let earlier { read = earlier } else { read = await linkSpend(of: address) }
        guard owner == account, let found = read else {
            if read == nil { AppLog.log("[Invites] check: couldn't read the link's history") }
            return known
        }
        // the one that took the most: specks can be sent to its address after it
        guard case .found(let spend) = found else {
            // its Kaspa left, and the history doesn't say how yet: read again over the next minutes, once per link
            // (a funded one: `known` is nothing yet right after K opens)
            if held.isEmpty, made.contains(where: { $0.address == address && $0.txId != nil && $0.createdAt.timeIntervalSinceNow < -180 }),
               followedGone.insert(address).inserted {
                GiftLinkWatch.followOpened(restart: false)
            }
            if justSent[address] == nil, known == .unknown { states[address] = .empty }
            return state(of: address)
        }
        let wentBack = spend.outputs.contains { $0.scriptPublicKeyAddress?.lowercased() == potAddress }
        // two people can open one at the same moment: whose it is, the chain says
        let isOurs = !wentBack && spend.outputs.contains { $0.scriptPublicKeyAddress?.lowercased() == owner.lowercased() }
        let triedHere = tried.contains(address)
        if isOurs != openedHere.contains(address) { setOpened(address, isOurs) }
        // one whose answer was lost counts too, when this phone opened it: not one opened elsewhere and looked at here
        // (audit 2026-12-05 L3)
        if isOurs, triedHere, InviteOpenedHere.mark == nil {
            // whose invite it was, when this phone still knows it, so its note can be filed (audit 2026-12-08 L22)
            InviteOpenedHere.mark = .init(link: address, opener: owner.lowercased(), inviter: triedInviters[address], isSure: true)
        }
        let landed = spend.outputs.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        if !wentBack, !isOurs, let item = made.first(where: { $0.address == address }) {
            // who opened it, in the bell and as a banner, unless its push (`gift_opened`) already said so (owner, 2026-12-05)
            // no time yet is now, but not for an old one found already opened (a reinstall), which rang as news (audit 2026-12-29)
            let dated = spend.blockTime.map(Double.init) ?? 0
            let isOld = known == .unknown && item.createdAt.timeIntervalSinceNow < -3 * 86_400
            let at = dated > 0 ? dated : (isOld ? item.createdAt : Date()).timeIntervalSince1970 * 1000
            let opener = spend.outputs.filter { $0.scriptPublicKeyAddress?.lowercased() != address }.max { $0.amount < $1.amount }?.scriptPublicKeyAddress
            Task { await GiftLinkWatch.announceOpened(kind: "invite", txId: spend.transactionId, opener: opener, sompi: nil, atMs: at, owner: owner) }
        }
        settle(address, wentBack ? .returned(landed) : .opened(landed))
        return state(of: address)
    }

    private func setOpened(_ address: String, _ isOpened: Bool) {
        guard let account else { return }
        if isOpened { openedHere.insert(address) } else { openedHere.remove(address) }
        UserDefaults.standard.set(Array(openedHere.suffix(200)), forKey: Self.openedKey(account))
    }

    // MARK: Opening one

    /// This account holds a username, on any of its addresses, so it isn't new (owner, 2026-12-04). Nil while that isn't known.
    @Published private var isOwner: Bool?
    private var ownerCheck: Task<Void, Never>?
    var isNotNew: Bool { isOwner ?? KachatExpiredNamesModel.shared.ownsAny }

    /// Asked as an invite's screen opens, so Open needn't wait for it.
    func checkIsNew() {
        load()
        guard let owner = account, ownerCheck == nil else { return }
        isOwner = nil
        ownerCheck = Task {
            var answer: Bool? = false
            let keys = await KachatNamesActions.shared.ownNameKeys()
            if keys.isEmpty { answer = nil }
            for key in keys {
                guard let names = try? await KachatNamesRegistry.shared.heldNames(owner: key) else { answer = nil; continue }
                if !names.isEmpty { answer = true; break }
            }
            guard owner == account else { return }
            isOwner = answer
            ownerCheck = nil
        }
    }

    func isOwn(_ link: InviteLink) -> Bool { link.inviterAddress == WalletManager.shared.currentWallet?.publicAddress.lowercased() }

    /// Its Kaspa to the Chatting Address. The network's fee comes out of it, so an empty wallet can.
    func open(_ link: InviteLink) async throws {
        load()
        guard let owner = account else { throw Failure.signedOut }
        guard !isOwn(link), !made.contains(where: { $0.address == link.address }) else { throw Failure.own }
        await settleMark()
        guard owner == account, let address = link.address else { throw Failure.signedOut }
        // the same one again: the network dropped it the first time
        if let mark = InviteOpenedHere.mark, mark.link != address { throw Failure.openedOne }
        // another link being opened right now counts as opened, until it fails (audit 2026-12-05, K's sister apps)
        if let opening = openingLink, opening != address { throw Failure.openedOne }
        let claimed = openingLink == nil
        if claimed { openingLink = address }
        defer { if claimed { openingLink = nil } }
        // usernames that can't be looked up never keep someone new waiting, or out
        if isOwner == nil { checkIsNew() }
        let limit = Date().addingTimeInterval(8)
        while owner == account, ownerCheck != nil, Date() < limit { try await Task.sleep(nanoseconds: 100_000_000) }
        guard owner == account else { throw Failure.signedOut }
        if isNotNew { throw Failure.notNew }
        tried.insert(address)
        // the newest 50, in the order tried: a Set's `suffix` kept any 50, maybe not this one (audit 2026-12-08-3 L24)
        var order = (UserDefaults.standard.stringArray(forKey: Self.triedKey(owner)) ?? []).filter { $0 != address }
        order.append(address)
        order = Array(order.suffix(50))
        UserDefaults.standard.set(order, forKey: Self.triedKey(owner))
        triedInviters[address] = link.inviterAddress
        if triedInviters.count > 50 {
            let kept = Set(order)
            triedInviters = triedInviters.filter { kept.contains($0.key) }
        }
        UserDefaults.standard.set(triedInviters, forKey: Self.triedInvitersKey(owner))
        // marked, not sure, before it goes, with whose invite it was: K killed between the submit and the mark, or a
        // submit that threw but landed, still files "Invited you to K." once the chain shows it (audit 2026-12-07-4 L3)
        let markedNow = InviteOpenedHere.mark == nil
        if markedNow { InviteOpenedHere.mark = .init(link: address, opener: owner.lowercased(), inviter: link.inviterAddress) }
        let unmark = {
            if markedNow, let mark = InviteOpenedHere.mark, mark.link == address, !mark.isSure { InviteOpenedHere.mark = nil }
        }
        let went: Bool
        submitted.remove(address)
        defer { submitted.remove(address) }
        do {
            went = try await spend(link, to: owner, state: .opened(nil))
        } catch let error as SendOutcomeUnknownError {
            // it may have gone: the mark stays, so `settleMark` asks the chain once it can say
            throw error
        } catch let failure as Failure where failure == .gone {
            // gone after its send reached the node: maybe this phone's own send that threw but landed. The mark, with whose
            // invite it was, stays until the chain says whose spend it was (`settleMark` clears it when it wasn't ours;
            // audit 2026-12-08 L22). Gone before anything was sent: someone else's, and another invite may be opened
            // (audit 2026-12-08-2 M10).
            if submitted.remove(address) == nil { unmark() }
            throw failure
        } catch {
            // refused: it didn't go
            unmark()
            throw error
        }
        guard went else {
            unmark()
            return
        }
        let noted = owner == account
        InviteOpenedHere.mark = .init(link: address, opener: owner.lowercased(), inviter: link.inviterAddress, noted: noted)
        if noted {
            setOpened(address, true)
            Self.postInvitedNote(link: address, inviter: link.inviterAddress)
        }
        NotificationCenter.default.post(name: .ownAddressActivity, object: nil)
    }

    /// Whoever invited them joins Chats, with the invite in it (owner, 2026-12-07): read, with no banner, since the
    /// opener did it (audit 2026-12-07-2 L2). One per link. Known Low: the inviter is only what the link says, so a forged
    /// link can name anyone; proving it needs a signed-funding design (K Desktop and K Android have the same gap). The
    /// sixth pass's Message Requests placement was undone (audit 2026-12-10-7 G1).
    private static func postInvitedNote(link: String, inviter: String, at: Date = Date()) {
        GiftRequestChat.postNote(id: GiftRequestChat.noteId("invite:\(link)"), with: inviter,
                                 text: AppLocalization.string("Invited you to K."), icon: "person.badge.plus",
                                 at: at, accepted: true, quiet: true)
    }

    /// Whether the invite this phone opened really came to it, once the chain can say. Not only for the account that did.
    /// What took the link's Kaspa decides first: Kaspa sent to its address after it was opened (even an invite's worth)
    /// never makes it read dropped.
    private func settleMark() async {
        // a sure one still owing its note waits for the opener's account to be signed in (audit 2026-12-07-3 L4)
        guard var mark = InviteOpenedHere.mark, Date().timeIntervalSince(mark.at) > 90 else { return }
        let owesNote = mark.inviter != nil && mark.noted != true
        if mark.isSure, !owesNote || mark.opener != account?.lowercased() { return }
        guard let found = await linkSpend(of: mark.link) else { return }
        if case .found(let spend) = found {
            mark.isSure = spend.outputs.contains { $0.scriptPublicKeyAddress?.lowercased() == mark.opener }
            // a send whose answer was lost files its note once the chain shows it came (audit 2026-12-07-2 L2), dated
            // by the spend, for the account that opened it
            if mark.isSure, let inviter = mark.inviter, mark.noted != true, mark.opener == account?.lowercased() {
                let at = GiftRequestManager.when(spend)
                Self.postInvitedNote(link: mark.link, inviter: inviter, at: at)
                mark.noted = true
            }
            // someone else was faster
            InviteOpenedHere.mark = mark.isSure ? mark : nil
            return
        }
        // nothing took it: the network dropped it, if its Kaspa is still there (specks aside)
        guard let coins = try? await NodePoolService.shared.getUtxosByAddresses([mark.link]) else { return }
        let held = coins.filter { $0.covenantId == nil && $0.amount >= 1_000_000 }
        if held.reduce(UInt64(0), { $0.addingSaturated($1.amount) }) >= InviteContracts.givenSompi {
            InviteOpenedHere.mark = nil
        }
    }

    enum LinkSpend {
        case found(KaspaFullTransactionResponse)
        /// read to its start: nothing took its Kaspa
        case nothing
    }

    /// How deep a link's history is read: specks sent to its address come after the spend that matters, newest first.
    private static let linkHistoryDepth = 1_000

    /// What took the Kaspa off a link's address: the one that took the most, since specks can be sent there after it.
    /// Nil when the history couldn't be read to its start (a failed page, or more than `linkHistoryDepth`
    /// transactions): never read as "nothing took it".
    private func linkSpend(of address: String) async -> LinkSpend? {
        let history = await ChatService.shared.fetchFullTransactionsResult(for: address, pageSize: 50, maxTransactions: Self.linkHistoryDepth)
        guard history.complete, history.transactions.count < Self.linkHistoryDepth else { return nil }
        func taken(_ tx: KaspaFullTransactionResponse) -> UInt64 {
            (tx.inputs ?? []).filter { $0.previousOutpointAddress?.lowercased() == address }.reduce(UInt64(0)) { $0.addingSaturated($1.previousOutpointAmount ?? 0) }
        }
        guard let spend = history.transactions.filter({ $0.isAccepted != false && taken($0) > 0 }).max(by: { taken($0) < taken($1) }) else { return .nothing }
        return .found(spend)
    }

    /// One's own link, not to be opened any more: back to the pot, for everyone.
    func cancel(_ link: InviteLink) async throws {
        load()
        guard isOwn(link), let pot = potAddress else { throw Failure.signedOut }
        try await spend(link, to: pot, state: .returned(nil))
    }

    /// False when it's already on its way.
    @discardableResult
    private func spend(_ link: InviteLink, to target: String, state: State) async throws -> Bool {
        guard let address = link.address, let owner = account else { throw Failure.signedOut }
        guard working.insert(address).inserted else { return false }
        defer { working.remove(address) }
        let held = try await coins(at: contracts.linkScript(key: link.key)).filter { $0.amount >= 1_000_000 }.sorted { $0.amount > $1.amount }
        guard owner == account else { throw Failure.signedOut }
        guard !held.isEmpty else {
            await refresh(link)
            throw Failure.gone
        }
        let transaction = try contracts.open(coins: Array(held.prefix(10)), linkKey: link.claimKey, to: target)
        let txId = KasiaTransactionBuilder.computeTransactionId(transaction)
        // known before the network says so: never "Received Kaspa" of its own
        AddressActivityNotifier.shared.markOwnTransaction(txId)
        // cancelled back to the shared pot by this phone: its push (`gift_opened`) is no news, never "opened"
        // (owner, 2026-12-07)
        if target == potAddress { GiftLinkWatch.noteTakenBack(txId) }
        submitted.insert(address)
        do {
            _ = try await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false, escalateOrphan: false)
        } catch {
            guard ChatService.shared.acceptedTransactionId(from: error) != nil else {
                if error is SendOutcomeUnknownError { throw error }
                // someone was faster to it, or the network won't have it: what's there says which
                if let left = try? await coins(at: contracts.linkScript(key: link.key)), left.isEmpty {
                    await refresh(link)
                    throw Failure.gone
                }
                throw error
            }
        }
        guard owner == account else { return true }
        let landed = transaction.outputs.reduce(UInt64(0)) { $0.addingSaturated($1.value) }
        let now: State
        if case .returned = state { now = .returned(landed) } else { now = .opened(landed) }
        justSent[address] = (now, Date())
        states[address] = now
        // what the chain says of it, once it's there
        Task {
            try? await Task.sleep(nanoseconds: 95_000_000_000)
            await self.settleMark()
            guard owner == self.account else { return }
            await self.refresh(link)
        }
        return true
    }

    // MARK: On opening K, and coming back to it

    /// What became of the links out there; the ones nobody opened in time go back to the pot, and so do saved ones left
    /// for half a year.
    func run() async {
        load()
        #if DEBUG
        if Self.isFake { return }
        #endif
        guard let owner = account, runningFor != owner else { return }
        runningFor = owner
        defer { if runningFor == owner { runningFor = nil } }
        await settleMark()
        await discover()
        let isDue = savedLookedAt.map { Date().timeIntervalSince($0) > 43_200 } ?? true
        guard owner == account, isDue || made.contains(where: { over[$0.address] == nil }),
              let now = await NodePoolService.shared.currentVirtualDaaScore(), owner == account else { return }
        // One node read for every link still out, not one an address (audit 2026-12-10-2 L10); a failed one leaves each to
        // read its own.
        let out = made.filter { over[$0.address] == nil }.compactMap { link($0)?.address }
        var batch: [String: [UTXO]]?
        if !out.isEmpty, let read = try? await ChatService.shared.nodeAnsweredUtxos(out) {
            guard owner == account else { return }
            // by the asked address, also when the pool left a coin's address empty (audit 2026-12-10-3 R4)
            batch = UTXOsByAddress.group(read, asked: out)
        }
        for item in made where over[item.address] == nil {
            guard owner == account else { return }
            guard let link = link(item) else { continue }
            let state = await refresh(link, prefetched: batch.map { $0[item.address.lowercased()] ?? [] })
            guard owner == account else { return }
            if case .waiting = state {
                await sendBack(link, now: now)
            } else if state == .empty, item.txId == nil, Date().timeIntervalSince(item.createdAt) > 3_600, let at = made.firstIndex(where: { $0.address == item.address }) {
                // it never left. Two looks: one lagging node isn't the last word
                made[at].checks += 1
                if made[at].checks > 2 {
                    made.remove(at: at)
                    states[item.address] = nil
                }
                save()
            }
        }
        guard isDue, owner == account else { return }
        savedLookedAt = Date()
        await sendSavedBack(now: now)
    }

    private func sendBack(_ link: InviteLink, now: UInt64) async {
        guard let old = try? await coins(at: contracts.linkScript(key: link.key)).first(where: { $0.amount >= InviteContracts.givenSompi && $0.blockDaaScore + contracts.linkBack < now }),
              let address = link.address else { return }
        do {
            let back = try contracts.linkGoesBack(coin: old, key: link.key)
            // gone back to the pot on its own: no "opened" for it (owner, 2026-12-07)
            GiftLinkWatch.noteTakenBack(KasiaTransactionBuilder.computeTransactionId(back))
            _ = try await NodePoolService.shared.submitTransaction(back, allowOrphan: false, escalateOrphan: false)
            spent[Self.id(old)] = Date()
            justSent[address] = (.returned(old.amount), Date())
            states[address] = .returned(old.amount)
        } catch {
            AppLog.log("[Invites] sending one back: %@", error.localizedDescription)
        }
    }

    private func sendSavedBack(now: UInt64) async {
        guard let keeper = keeper(), let saved = try? await savedCoins(keeper.xonly) else { return }
        for coin in saved where coin.blockDaaScore + contracts.bookBack < now {
            guard let transaction = try? contracts.bookGoesBack(coin: coin, keeper: keeper.xonly) else { continue }
            if (try? await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false, escalateOrphan: false)) != nil { spent[Self.id(coin)] = Date() }
        }
    }

    /// Once a day: the links made on another phone, or before the words were typed in, from what was spent out of the book.
    /// A saved invite this phone didn't spend was made into a link on another device (K Desktop, another phone): look
    /// through the book's history now, not only once a day, so the link shows here too (owner, 2026-12-08: one made on
    /// Desktop didn't show on the iPhone). Also the first time this phone reads the book.
    private func noteBook(_ coins: [UTXO], owner: String) {
        let key = Self.bookSeenKey(owner)
        let now = Set(coins.map(Self.id))
        let before = UserDefaults.standard.stringArray(forKey: key).map(Set.init)
        let mine = Set(made.map(\.coin))
        let vanished = before.map { $0.subtracting(now).subtracting(mine) } ?? []
        if before != nil, vanished.isEmpty {
            if before != now { UserDefaults.standard.set(Array(now), forKey: key) }
            return
        }
        // saved as seen only once the history shows every vanished coin spent: a history that hasn't caught up yet is
        // asked again on the next read, not taken as "nothing there" (audit 2026-12-08-6 M6)
        Task {
            guard await discover(force: true, expecting: vanished), owner == account else { return }
            UserDefaults.standard.set(Array(now), forKey: key)
        }
    }

    /// The usernames' coins as last read this session. Making invites elsewhere starts with taking them out of the pot,
    /// which spends a username's coin; when the book had none saved, the link is made from the coin that came in, so the
    /// book shows nothing before and nothing after, and only this says another device made one (owner, 2026-12-10: an
    /// invite made on Desktop didn't show on the iPhone until the daily look). The first read of a session looks too.
    private var namesSeen: Set<String>?

    private func noteNames(_ found: [Earner], owner: String) {
        let now = Set(found.map { "\(KachatNames.hex($0.record.utxo.outpoint.txid).lowercased()):\($0.record.utxo.outpoint.index)" })
        let before = namesSeen
        namesSeen = now
        let movedElsewhere = before.map { !$0.subtracting(now).filter { spent[$0] == nil }.isEmpty } ?? true
        guard movedElsewhere, !now.isEmpty || before != nil else { return }
        Task { guard owner == account else { return }; await discover(force: true) }
    }

    /// When a forced look last started, so a book that keeps changing doesn't read its history over and over. Both are
    /// this account's: `reset()` clears them (audit 2026-12-08-6 L25).
    private var forcedLookAt: Date?
    private var discoveringFor: String?
    /// A forced look asked for while one ran, or within the minute after the last: owed to this account, and run once the
    /// minute is up, so a change `noteNames` marked seen is never left unlooked at (audit 2026-12-10-5 L1).
    private var discoveryOwed: String?
    private var owedLook: Task<Void, Never>?
    private var owedLookToken = UUID()

    private func oweDiscovery(_ owner: String) {
        discoveryOwed = owner
        guard owedLook == nil else { return }
        let token = UUID()
        owedLookToken = token
        owedLook = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let manager = self else { break }
                let since = manager.forcedLookAt.map { last in Date().timeIntervalSince(last) } ?? 60
                try? await Task.sleep(nanoseconds: UInt64((max(0, 60 - since) + 1) * 1_000_000_000))
                guard !Task.isCancelled else { break }
                await AppActiveGate.untilActive()
                guard let self, !Task.isCancelled, self.discoveryOwed == owner, self.account == owner else { break }
                // a look still running: wait for it to end, then look again
                if self.discoveringFor == owner { continue }
                // a look that starts clears the debt; one refused again owes it again and this waits on
                await self.discover(force: true)
                if self.discoveryOwed != owner { break }
            }
            if let self, self.owedLookToken == token { self.owedLook = nil }
        }
    }

    /// Finds the links made from this account's saved invites on any device, from the book's history and the words.
    /// Once a day by itself; `force` when the book shows a spend this phone doesn't know of. Whether the history was read in
    /// full and shows every coin `expecting` names spent.
    @discardableResult
    private func discover(force: Bool = false, userAsked: Bool = false, expecting: Set<String> = []) async -> Bool {
        guard let owner = account else { return false }
        guard discoveringFor != owner else {
            // the look running may have read the history before the change that asked for this one (audit 2026-12-10-5 L1)
            if force { oweDiscovery(owner) }
            return false
        }
        if force {
            // a pull to refresh waits 10 s between looks, anything else a minute; a look refused for it is owed, not
            // dropped (audit 2026-12-10-5 L1)
            if let forcedLookAt, Date().timeIntervalSince(forcedLookAt) < (userAsked ? 10 : 60) {
                oweDiscovery(owner)
                return false
            }
            forcedLookAt = Date()
            if discoveryOwed == owner { discoveryOwed = nil }
        } else if Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: Self.lookedKey(owner)) <= 86_400 {
            return false
        }
        guard let keeper = keeper(), let root = CovenantKeys.root(), let own = KaspaGiftManager.ownKey,
              let book = KachatNamesService.p2shAddress(script: contracts.bookScript(keeper: keeper.xonly)) else { return false }
        discoveringFor = owner
        defer { if discoveringFor == owner { discoveringFor = nil } }
        let history = await ChatService.shared.fetchFullTransactionsResult(for: book, pageSize: 50, maxTransactions: 1_000)
        guard owner == account, history.complete else { return false }
        var found: [Made] = []
        var spentSeen = Set<String>()
        for spend in history.transactions where spend.isAccepted != false {
            for input in spend.inputs ?? [] where input.previousOutpointAddress?.lowercased() == book {
                if let coin = input.previousOutpointId { spentSeen.insert(coin) }
                guard let coin = input.previousOutpointId, let link = InviteLink(root: root, coin: coin, inviter: own), let address = link.address,
                      spend.outputs.contains(where: { $0.scriptPublicKeyAddress?.lowercased() == address }),
                      !made.contains(where: { $0.address == address }) else { continue }
                // a 0 block time is now, never 1970 (audit 2026-12-08-6 L23)
                let item = Made(coin: coin, address: address, createdAt: GiftRequestManager.when(spend), txId: spend.transactionId)
                made.append(item)
                found.append(item)
            }
        }
        save()
        // the daily look's clock moves only for the daily look (M6)
        if !force { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lookedKey(owner)) }
        // what became of each one found, so its row says so at once
        for item in found {
            guard owner == account else { break }
            if over[item.address] == nil, let link = link(item) { _ = await refresh(link) }
        }
        return expecting.isSubset(of: spentSeen)
    }
}

#if DEBUG
extension InviteManager {
    /// Debug builds launched with KACHAT_FAKE_INVITES=1: three invites that aren't there, and nothing is sent.
    static let isFake = ProcessInfo.processInfo.environment["KACHAT_FAKE_INVITES"] == "1"

    private func fake() {
        guard !isLoaded else { return }
        potSompi = 4_120_000_000
        savedCount = 3
        isLoaded = true
        for (index, state) in [State.waiting(InviteContracts.linkAmount), .opened(nil), .returned(nil)].enumerated() { addFake(coin: "fake:\(index)", state, daysAgo: Double(index * 12)) }
    }

    @discardableResult
    private func addFake(coin: String, _ state: State, daysAgo: Double = 0) -> Made? {
        guard let root = CovenantKeys.root(), let own = KaspaGiftManager.ownKey, let address = InviteLink(root: root, coin: coin, inviter: own)?.address else { return nil }
        let item = Made(coin: coin, address: address, createdAt: Date().addingTimeInterval(-daysAgo * 86_400), txId: String(repeating: "a", count: 64))
        made.append(item)
        states[address] = state
        return item
    }

    private func fakeLink() async throws -> Made {
        isMaking = true
        defer { isMaking = false }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        savedCount -= 1
        guard let item = addFake(coin: "fake:new\(savedCount)", .waiting(InviteContracts.linkAmount)) else { throw Failure.signedOut }
        return item
    }
}
#endif

private extension KaspaFullTxInput {
    /// "txid:index" of the coin it spends.
    var previousOutpointId: String? {
        guard let hash = previousOutpointHash, let index = previousOutpointIndex else { return nil }
        return "\(hash.lowercased()):\(index)"
    }
}
