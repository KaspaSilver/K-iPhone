import CryptoKit
import SwiftUI
import Foundation
@preconcurrency import UserNotifications
import UIKit

/// Inheritance vaults (owner, 2026-12-16; Wallet > Covenants, testnet first): Kaspa kept until a date, which Check In moves on,
/// and which goes to the Trusted Address if nobody does. End Early sends it to the Reset Address, the only other place.
///
/// No server and no history has any part, and nothing is handed over (owner, 2026-12-16): the owner's K finds everything from the
/// account's words, and the one it's left to finds it from the Trusted Address (`InheritanceBeacon`), both in any full node's
/// UTXO set. A vault's address changes with the day it ends, always a whole day, so each is looked for.
@MainActor
final class InheritanceManager: ObservableObject {
    static let shared = InheritanceManager()

    /// A vault left to an address of someone here, followed until it can be claimed.
    struct Left: Codable, Equatable, Identifiable {
        /// The Trusted Address's script and the seal, hex.
        let trusted: String
        let seal: String
        /// Its limit, day and number; its place among its owner's, only they know.
        let raw: Int
        /// The days it was last seen to end.
        var days: [Int] = []
        var id: String { "\(trusted):\(seal):\(raw)" }
        var vault: InheritanceID { InheritanceID(raw: raw) }
        var contract: Inheritance? {
            guard let trusted = Data(hexString: trusted), let seal = Data(hexString: seal), seal.count == 24 else { return nil }
            return Inheritance(seal: seal, mark: vault.mark, limitDays: vault.limitDays, trusted: trusted, clock: vault.clock)
        }
    }

    /// One transaction of a vault's, as its history shows it.
    struct Move: Codable, Equatable, Identifiable {
        enum Kind: String, Codable { case received, checkedIn, claimed, ended }
        let txId: String
        /// `InheritanceID.raw`: its limit names it, deleted or not.
        let vault: Int
        let kind: Kind
        let sompi: UInt64
        /// Milliseconds; nil until the network has taken it.
        var at: Int64?
        /// A check-in's new end.
        var day: Int?
        var id: String { "\(vault):\(txId)" }
        var name: String { InheritanceText.title(InheritanceID(raw: vault)) }
    }

    private struct Saved: Codable {
        /// Each setup's Reset Address: one for all of its vaults. Scripts, hex, here and below.
        var setups: [String: String] = [:]
        var generation = 0
        var vaults: [Int] = []
        /// Each vault's own Trusted Address, until none of its backup is left on chain: it takes it to get that back.
        var trusted: [String: String] = [:]
        /// Vaults being made, and since when: a backup that stopped halfway.
        var unfinished: [String: Double] = [:]
        /// Every place given to a vault: an unused one is taken first.
        var used: [Int] = []
        /// The days each vault's Kaspa may end: its addresses handed out, checked in to, or found.
        var days: [String: [Int]] = [:]
        /// Deleted, or given up while being made: their backup is still on its way back. Temporary addresses (by
        /// `InheritanceData.fund`'s number) too.
        var owedVaults: [Int] = []
        var owedFunds: [Int] = []
        var owedSetups: [Int] = []
        /// The Reset Address of a setup begun or let go of.
        var tried: [String: String] = [:]
        var left: [Left] = []
        /// Trusted Addresses that aren't in K, looked up by hand.
        var watched: [String] = []
        /// What's known of every vault's history, deleted ones' too: only ever shown, nothing depends on it.
        var moves: [Move]?
        /// Deleted here, and when: not put back on the list by a node that's behind (audit 2026-12-16 I2), for a day, or for as
        /// long as its backup is on its way back.
        var goneAt: [String: Double]?
        /// Since when each vault has been seen holding Kaspa, and since when it's been seen empty after that: a delete waits for
        /// where it went (audit 2026-12-16 I3).
        var holding: [String: Double]?
        var emptySince: [String: Double]?
        /// Seen empty, and the owner not told yet where it went (`tellClaimed`).
        var untold: [Int]?
        /// The addresses deleted vaults were at, or handed out: nothing finds Kaspa sent there again (audit 2026-12-17 V3).
        var gone: [String]?
        /// The ones left to someone here that they were told can be claimed.
        var told: [String]?
        /// Every temporary address there could be was looked at once on this phone: after that, only the ones in use.
        var fundsLooked: Bool?
        /// Vaults whose own marker coin this phone has seen on chain at least once: only those can be taken for one deleted on
        /// another phone (`forgetDeleted`), never one whose backup is still on its way (audit 2026-12-17-2 #9).
        var markerSeen: [Int]?
        /// When parts of the backup were just sent, by name (a vault's number, "reset<setup>"): kept through a relaunch, so
        /// coins still on their way aren't paid for again (audit 2026-12-17-2).
        var sentAt: [String: Double]?
    }

    @Published private var saved = Saved()
    /// What each vault holds, by the day it ends; nil until read.
    @Published private(set) var held: [InheritanceID: [Int: UInt64]] = [:]
    @Published private(set) var leftHeld: [String: [Int: UInt64]] = [:]
    /// Part of the backup isn't on chain: said, never paid for by itself.
    @Published private(set) var needsBackup = false
    /// What sending it again takes, fees too.
    @Published private(set) var missingSompi: UInt64 = 0

    private var account: String?
    private var runningFor: String?
    private var loop: Task<Void, Never>?
    private var restoreLook = VaultLook()
    /// Whether this account's vaults have been looked for on chain: until then an empty list may only be unfound.
    @Published private(set) var hasLooked = false
    private var scannedAt: [String: Date] = [:]
    private var backupCheckedAt: Date?
    /// Vaults whose whole backup has been seen on chain: the only ones that take Kaspa in (2026-12-17).
    /// Vaults, by their number, and setups ("s0") with nothing of their backup on chain, and since when (`forgetDeleted`).
    private var deletedSince: [String: Date] = [:]
    private var forgotAt: Date?
    private var missingSince: Date?
    /// In `saved`, so a relaunch keeps it; a day at most.
    private var sentAt: [String: Date] {
        get { (saved.sentAt ?? [:]).mapValues { Date(timeIntervalSince1970: $0) } }
        set {
            let now = Date().timeIntervalSince1970
            saved.sentAt = newValue.mapValues { $0.timeIntervalSince1970 }.filter { now - $0.value < 86_400 }
        }
    }
    /// When `tellUntold` last looked at each vault's history: once an hour (audit 2026-12-17-2).
    private var untoldLookedAt: [Int: Date] = [:]
    /// Checked in just now: for a moment no node lists its Kaspa, which is no empty vault (its reminders would go).
    private var checkingIn: [InheritanceID: Date] = [:]
    /// Worked out once: a key from the words, and a hash for each day.
    private var contracts: [InheritanceID: Inheritance] = [:]
    /// `learnAddresses`: each one's day, and the last day done.
    private var everyDay: [InheritanceID: (through: Int, dayOf: [String: Int])] = [:]
    private var seals: [Int: InheritanceSeal] = [:]
    private var leftLookedAt: Date?
    /// Where the next look at vaults somebody's coins name goes on: a few at a time (audit 2026-12-16 S3).
    private var leftOffset = 0
    private static let leftEach = 40
    /// When vaults made on another phone, and the temporary addresses, were last looked for.
    private var mergedAt: Date?
    private var fundsCheckedAt: Date?
    private var tails: [Inheritance: [Int: String]] = [:]
    /// Nil until it's been worked out once: the first time always puts the phone's own right.
    private var remindedFor: String?

    static func key(_ wallet: String) -> String { "kachat_inheritance_v4_\(wallet.lowercased())" }
    static var isComingSoon: Bool { WaitingPeriodManager.isComingSoon }

    // MARK: State

    func load() {
        let current = WalletManager.shared.currentWallet?.publicAddress
        guard current != account else { return }
        clear()
        account = current
        guard let current, let data = UserDefaults.standard.data(forKey: Self.key(current)) else { return }
        // one that can't be read is kept aside, never lost to the next save; the vaults are found again on chain (audit 2026-12-17 I8)
        if let found = try? JSONDecoder().decode(Saved.self, from: data) { saved = found } else { SavedList.setAside(data, key: Self.key(current)) }
    }

    func reset() {
        account = nil
        loop?.cancel()
        loop = nil
        clear()
    }

    private func clear() {
        saved = Saved()
        contracts = [:]
        everyDay = [:]
        seals = [:]
        tails = [:]
        held = [:]
        leftHeld = [:]
        leftLookedAt = nil
        leftOffset = 0
        mergedAt = nil
        fundsCheckedAt = nil
        needsBackup = false
        missingSompi = 0
        scannedAt = [:]
        backupCheckedAt = nil
        deletedSince = [:]
        missingSince = nil
        untoldLookedAt = [:]
        checkingIn = [:]
        remindedFor = nil
        // signed in again, it looks at once
        restoreLook = VaultLook()
        hasLooked = false
    }

    private func save() {
        guard let account, let data = try? JSONEncoder().encode(saved) else { return }
        UserDefaults.standard.set(data, forKey: Self.key(account))
    }

    /// Anything saved for an account that isn't signed in (Delete Account's warning, audit 2026-12-16 MON-2).
    static func hasSavedVaults(forWalletAddress address: String) -> Bool {
        guard let data = UserDefaults.standard.data(forKey: key(address)) else { return false }
        return ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["vaults"] as? [Any])?.isEmpty == false
    }

    static func removeAllData(forWalletAddress address: String) {
        UserDefaults.standard.removeObject(forKey: key(address))
        UserDefaults.standard.removeObject(forKey: key(address) + "_unreadable")
        UserDefaults.standard.removeObject(forKey: "kachat_inheritance_v3_\(address.lowercased())")
        let prefix = reminderPrefix(address)
        UNUserNotificationCenter.current().getPendingNotificationRequests { requests in
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: requests.map(\.identifier).filter { $0.hasPrefix(prefix) })
        }
    }

    var vaults: [InheritanceID] { saved.vaults.map { InheritanceID(raw: $0) }.filter(\.isValid).sorted() }
    /// Only what holds Kaspa: an empty one, or one claimed, has nothing for anyone here.
    var left: [Left] { saved.left.filter { !(leftHeld[$0.id]?.isEmpty ?? false) } }
    func isWatched(_ left: Left) -> Bool { saved.watched.contains(left.trusted) }
    var generation: Int { saved.generation }

    private func resetScript(_ generation: Int) -> Data? { (saved.setups["\(generation)"] ?? saved.tried["\(generation)"]).flatMap { Data(hexString: $0) } }
    private func trustedScript(_ id: InheritanceID) -> Data? { saved.trusted["\(id.raw)"].flatMap { Data(hexString: $0) } }
    /// What a vault hides, and what takes its backup back; nil when its Reset Address isn't known.
    private func seal(_ id: InheritanceID) -> InheritanceSeal? {
        if let known = seals[id.place] { return known }
        guard let reset = resetScript(id.generation), let root = CovenantKeys.root() else { return nil }
        let made = InheritanceSeal(root: root, place: id.place, reset: reset)
        seals[id.place] = made
        return made
    }
    var hasSetup: Bool { saved.setups["\(generation)"] != nil }
    var resetAddress: String? { saved.setups["\(generation)"].flatMap { Data(hexString: $0) }.flatMap { KaspaAddress.address(fromScriptPublicKey: $0, hrp: KachatNamesService.addressPrefix) } }
    /// Who a vault is left to.
    func trustedAddress(_ id: InheritanceID) -> String? { trustedScript(id).flatMap { KaspaAddress.address(fromScriptPublicKey: $0, hrp: KachatNamesService.addressPrefix) } }

    func contract(_ id: InheritanceID) -> Inheritance? {
        if let known = contracts[id] { return known }
        guard let trusted = trustedScript(id), let seal = seal(id) else { return nil }
        let made = Inheritance(seal: seal.bytes, mark: id.mark, limitDays: id.limitDays, trusted: trusted, clock: id.clock)
        contracts[id] = made
        return made
    }

    private func address(_ contract: Inheritance, _ day: Int) -> String? {
        if let known = tails[contract]?[day] { return known }
        guard let made = contract.address(day: day)?.lowercased() else { return nil }
        tails[contract, default: [:]][day] = made
        return made
    }

    private func days(_ id: InheritanceID) -> [Int] { saved.days["\(id.raw)"] ?? [] }
    /// Where one that goes in today ends: another phone's deposit or check-in lands there, and an empty vault showed it ten minutes later
    /// (2026-12-17).
    private static func newest(_ id: InheritanceID) -> [Int] {
        guard id.clock == .days else { return [] }
        let day = id.clock.now() + InheritanceID.firstDays(months: id.months)
        return [day - 1, day, day + 1]
    }
    private func note(_ day: Int, for id: InheritanceID) {
        guard !days(id).contains(day) else { return }
        saved.days["\(id.raw)", default: []].append(day)
        save()
    }

    func balance(_ id: InheritanceID) -> UInt64? { held[id].map { $0.values.reduce(UInt64(0)) { $0.addingSaturated($1) } } }
    /// What runs, what has ended and when; nil with none in it.
    func standing(_ id: InheritanceID) -> InheritanceStanding? { Self.standing(held[id], id) }
    func standing(_ left: Left) -> InheritanceStanding? { Self.standing(leftHeld[left.id], left.vault) }
    private static func standing(_ held: [Int: UInt64]?, _ id: InheritanceID) -> InheritanceStanding? {
        guard let held, !held.isEmpty else { return nil }
        return InheritanceStanding(held, isOver: id.clock.isOver)
    }
    /// The day its Kaspa can first be claimed; nil with none in it.
    func endDay(_ id: InheritanceID) -> Int? { standing(id)?.day }
    var totalSompi: UInt64 { held.values.flatMap(\.values).reduce(UInt64(0)) { $0.addingSaturated($1) } }
    /// Some of it ends before a check-in today would have it end.
    func canCheckIn(_ id: InheritanceID) -> Bool { held[id]?.keys.contains { $0 < id.clock.now() + id.limitDays } ?? false }

    /// One of theirs has ended, or one left to them: the row in Covenants has a dot.
    var needsLook: Bool {
        vaults.contains { (standing($0)?.ended ?? 0) > 0 } || saved.left.contains { (standing($0)?.ended ?? 0) > 0 }
    }

    /// The same for the dock's Wallet and the Covenants square: not for a little anyone could have left there (audit 2026-12-17 I2).
    var readyCount: Int {
        vaults.filter { (standing($0)?.ended ?? 0) > Self.leastToTell }.count + saved.left.filter { (standing($0)?.ended ?? 0) > Self.leastToTell }.count
    }
    nonisolated private static let leastToTell: UInt64 = 100_000_000

    /// One left to them is over: in the bell, and it rings, once. The reminder set for that moment may never have been: the vault can be
    /// found after it ended (audit 2026-12-17 I2).
    private func tellReady() {
        guard let account else { return }
        for left in saved.left where !(saved.told?.contains(left.id) ?? false) {
            guard let ended = standing(left)?.ended, ended > Self.leastToTell else { continue }
            saved.told = Array(((saved.told ?? []) + [left.id]).suffix(200))
            save()
            let title = AppLocalization.string("An Inheritance Is Ready")
            let body = String(format: AppLocalization.string("%@ was left to you and can be claimed now, in Wallet > Covenants > Inheritance Vaults."), WaitingPeriodText.amount(ended))
            GlobalNotificationCenter.shared.record(id: "inheritance-ready-\(left.id.suffix(24))", source: .wallet, title: title, body: body,
                                                   timestamp: Int64(Date().timeIntervalSince1970 * 1000), targetId: Covenants.bellTarget)
            // in place of the reminder for that moment, which could only say it may be
            let reminder = Self.reminderPrefix(account) + "claim-" + String(left.id.suffix(24))
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [reminder])
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [reminder])
            let settings = AppSettings.load()
            guard settings.notificationsEnabled else { continue }
            let content = UNMutableNotificationContent()
            content.title = title
            if WalletManager.shared.savedAccounts.count > 1, let name = WalletManager.shared.currentWallet?.alias { content.subtitle = name }
            content.body = body
            content.sound = settings.incomingNotificationSoundEnabled ? .default : nil
            content.threadIdentifier = Self.threadId
            content.userInfo = ["k_account": account]
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "inheritance-ready-\(left.id.suffix(24))", content: NotificationPrivacy.inApp(content), trigger: nil))
        }
    }

    /// One of this account's inheritance vault addresses: Wallet's Send leaves the Chatting Address out for it.
    func isVaultAddress(_ text: String) -> Bool { place(of: text) != nil }

    /// Its date has passed, by the phone's clock: never mind the few minutes the network's is behind.
    func hasEnded(_ text: String) -> Bool { place(of: text).map { $0.id.clock.date($0.day) <= Date() } ?? false }

    /// Why nothing can be sent there, from anywhere in K: an address whose date has passed, or of a vault deleted for good.
    func refusal(_ text: String) -> Error? {
        if hasEnded(text) { return Failure.ended }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if WaitingPeriodManager.shared.isGone(typed) || (saved.gone?.contains(typed) == true && place(of: typed) == nil) { return WaitingPeriodManager.Failure.deletedVault }
        return nil
    }

    /// What the Review of a send there says: that address's own date, which a check-in since may have left behind.
    func depositNote(_ text: String) -> String? {
        place(of: text).map {
            String(format: AppLocalization.string("What arrives here ends on %@ unless you check in. Before that it can only go to your Reset Address."), InheritanceText.day($0.day, $0.id.clock))
        }
    }

    private func place(of text: String) -> (id: InheritanceID, day: Int)? {
        load()
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for id in vaults {
            if let day = everyDay[id]?.dayOf[typed] { return (id, day) }
            if let contract = contract(id), let day = days(id).first(where: { address(contract, $0) == typed }) { return (id, day) }
        }
        return nil
    }

    /// Every address a vault may have had, worked out away from the screen: one of any day is told to be its own, one from before
    /// this phone knew it too. Of one counted in minutes (testnet), the last day's.
    private func learnAddresses(_ id: InheritanceID, _ contract: Inheritance) async {
        let range = id.ends
        let first = everyDay[id].map { $0.through + 1 } ?? (id.clock == .minutes ? max(range.lowerBound, id.clock.now() - 1_440) : range.lowerBound)
        guard first <= range.upperBound else { return }
        let owner = account
        let made = await Task.detached(priority: .utility) { contract.addresses(days: first...range.upperBound) }.value
        guard owner == account, contracts[id] == contract else { return }
        everyDay[id] = (range.upperBound, (everyDay[id]?.dayOf ?? [:]).merging(made) { $1 })
    }

    /// Vault Addresses (owner, 2026-12-16): one for each date it could have ended, the newest first.
    func addressLines(of id: InheritanceID) async -> [VaultAddressLine] {
        load()
        guard let contract = contract(id) else { return [] }
        let range = id.ends
        let dayOf = await Task.detached(priority: .userInitiated) { contract.addresses(days: range) }.value
        // only those it can really have been at: up to the whole limit from now, as a check-in has it
        let known = days(id).filter { !range.contains($0) }.compactMap { day in address(contract, day).map { ($0, day) } }
        let now = endDay(id)
        return (dayOf.filter { $0.value <= id.clock.now() + id.limitDays }.map { ($0.key, $0.value) } + known).sorted { $0.1 > $1.1 }.map { address, day in
            .init(address: address, title: String(format: AppLocalization.string(id.clock.isOver(day) ? "Ended %@" : "Ends %@"), InheritanceText.day(day, id.clock)),
                  state: day == now ? .current : nil)
        }
    }

    /// What each holds, on every date, as a node has it now. Anything found is the vault's again: Check In and End Early take it.
    func addressBalances(of id: InheritanceID) async throws -> [String: UInt64] {
        load()
        guard let owner = account, let contract = contract(id) else { throw WaitingPeriodManager.Failure.signedOut }
        let sums = Self.sums(try await scan(contract, id, known: days(id), all: true))
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
        for day in sums.keys { note(day, for: id) }
        noteHolding(id, !sums.isEmpty)
        if held[id] != sums { held[id] = sums }
        return Dictionary(sums.compactMap { day, sompi in address(contract, day).map { ($0, sompi) } }, uniquingKeysWith: { first, _ in first })
    }

    /// The day what goes in now ends, beside what it holds (`held`, by day).
    nonisolated static func depositDay(_ held: [Int: UInt64], today: Int, whole: Int, isTest: Bool) -> Int {
        // a test one always takes Kaspa that a check-in can still put off, whatever else it holds
        // nor one that holds next to nothing: whoever it's left to could have put that there, on an address that ends tomorrow (audit
        // 2026-12-17 I4)
        // nor a day with less than half the limit left: they could have put any amount there, and it comes back to them
        let sum = held.values.reduce(UInt64(0)) { $0.addingSaturated($1) }
        return (isTest || sum < leastToTell ? nil : held.filter { $0.value >= leastToTell / 2 }.keys.max())
            .flatMap { ($0 - today) * 2 < whole ? nil : $0 } ?? today + whole
    }

    /// Where Kaspa goes in now: the day what's in it ends, or the whole limit from today for an empty one. Kept before it's
    /// shown.
    func depositAddress(_ id: InheritanceID) async throws -> (address: String, day: Int) {
        load()
        try await checkClock(needsAnswer: true)
        await refresh()
        // one found with no node answering could be anywhere: nothing is shown
        guard let contract = contract(id), let now = held[id] else { throw Failure.noNode }
        // nothing goes in before the words, and whoever it's left to, can find it
        // looked at every time: another phone may have deleted it since (2026-12-17)
        do {
            guard let owner = account, let root = CovenantKeys.root(), let reset = resetScript(id.generation) else { throw WaitingPeriodManager.Failure.signedOut }
            let left = try Self.payments(try await readBackup(id), root) + Self.missing(try await readData(root, .reset(id.generation)), reset, root, .reset(id.generation))
            guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
            guard left.isEmpty else { throw Date().timeIntervalSince(sentAt["\(id.raw)"] ?? .distantPast) < 900 ? Failure.backingUp : Failure.notBackedUp }
        }
        let day = Self.depositDay(now, today: id.clock.now(), whole: InheritanceID.firstDays(months: id.months), isTest: id.isTest)
        guard let address = address(contract, day) else { throw Failure.noNode }
        note(day, for: id)
        return (address, day)
    }

    /// The end is a date, worked out by this phone's clock: far off from the network's, Kaspa could end at once, or on a day
    /// nobody looks at (audit 2026-12-16 I6). `needsAnswer`: before Kaspa goes where a wrong date can't be put right.
    private func checkClock(needsAnswer: Bool = false) async throws {
        guard let seconds = await networkTime() else {
            if needsAnswer { throw Failure.noNode }
            return
        }
        guard abs(Date().timeIntervalSince1970 - seconds) <= 3_600 else { throw Failure.clock }
    }
    /// The network's clock, seconds since 1970, a few minutes behind; nil when no node answered.
    private func networkTime() async -> TimeInterval? {
        guard let point = try? await NodePoolService.shared.currentDagPoint(), point.pastMedianTimeMs > 0 else { return nil }
        return Double(point.pastMedianTimeMs) / 1000
    }

    // MARK: History: read from the Kaspa REST API, only to show it

    func moves(of id: InheritanceID) -> [Move] { (saved.moves ?? []).filter { $0.vault == id.raw } }
    /// Every vault's, the newest first.
    var allMoves: [Move] { saved.moves ?? [] }

    private func keep(_ moves: [Move]) {
        var all = saved.moves ?? []
        for move in moves {
            if let at = all.firstIndex(where: { $0.id == move.id }) { all[at] = move } else { all.append(move) }
        }
        all = Array(all.sorted { ($0.at ?? .max) > ($1.at ?? .max) }.prefix(500))
        if all != saved.moves { saved.moves = all; save() }
    }

    /// Every transaction of one vault, across each day's address it has been at. False when some couldn't be read.
    /// `knownOnly`: only the addresses this phone knows of, at once.
    func readHistory(of id: InheritanceID, knownOnly: Bool = false) async -> Bool {
        load()
        guard let owner = account, let contract = contract(id) else { return false }
        let range = id.ends
        let dayOf = await Task.detached(priority: .userInitiated) { contract.addresses(days: range) }.value
        var complete = true
        // the ones this phone knows of first: which of all the others were used can take the server half a minute to say (2026-12-17)
        let known = Set(days(id))
        let first = dayOf.filter { known.contains($0.value) }.sorted { $0.value > $1.value }.map(\.key)
        let firstMoves = await readMoves(of: Array(first.prefix(100)), vault: id, dayOf: dayOf)
        guard owner == account, !Task.isCancelled else { return false }
        if !firstMoves.complete { complete = false }
        keep(firstMoves.moves)
        if knownOnly { return complete }
        var asked: [String] = []
        let rest = dayOf.keys.filter { !first.contains($0) }
        // remembered between looks: a long limit is thousands of addresses, each counted by the server (audit 2026-12-28)
        if let active = await AddressActivityService.everUsed(rest, owner: owner) {
            asked = active.used.map { $0.lowercased() }.sorted { (dayOf[$0] ?? 0) > (dayOf[$1] ?? 0) }
        } else {
            complete = false
        }
        if asked.count > 100 {
            asked = Array(asked.prefix(100))
            complete = false
        }
        let others = await readMoves(of: asked, vault: id, dayOf: dayOf)
        guard owner == account, !Task.isCancelled else { return false }
        if !others.complete { complete = false }
        keep(others.moves)
        return complete
    }

    private func readMoves(of asked: [String], vault id: InheritanceID, dayOf: [String: Int]) async -> (moves: [Move], complete: Bool) {
        let owner = account
        var complete = true
        var byId: [String: KaspaFullTransactionResponse] = [:]
        for start in stride(from: 0, to: asked.count, by: 4) {
            guard owner == account, !Task.isCancelled else { return ([], false) }
            await withTaskGroup(of: ChatService.HistoryFetchResult.self) { group in
                for address in asked[start..<min(start + 4, asked.count)] {
                    group.addTask { await ChatService.shared.fetchFullTransactionsResult(for: address, pageSize: 50, maxTransactions: 200) }
                }
                for await result in group {
                    if !result.complete { complete = false }
                    for tx in result.transactions where tx.belongsInHistory && tx.isAccepted != false { byId[tx.transactionId.lowercased()] = tx }
                }
            }
        }
        return (byId.values.map { Self.move($0, vault: id, dayOf: dayOf) }, complete)
    }

    private static func move(_ tx: KaspaFullTransactionResponse, vault id: InheritanceID, dayOf: [String: Int]) -> Move {
        let isOut = (tx.inputs ?? []).contains { dayOf[$0.previousOutpointAddress?.lowercased() ?? ""] != nil }
        let landed = tx.outputs.filter { dayOf[$0.scriptPublicKeyAddress?.lowercased() ?? ""] != nil }
        let back = landed.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        let at = tx.blockTime.flatMap { $0 > 0 ? Int64($0) : nil }
        let txId = tx.transactionId.lowercased()
        guard isOut else { return Move(txId: txId, vault: id.raw, kind: .received, sompi: back, at: at) }
        if back > 0 { return Move(txId: txId, vault: id.raw, kind: .checkedIn, sompi: back, at: at, day: landed.compactMap { dayOf[$0.scriptPublicKeyAddress?.lowercased() ?? ""] }.max()) }
        return Move(txId: txId, vault: id.raw, kind: tx.kind == .inheritanceClaimed ? .claimed : .ended, sompi: tx.outputs.first?.amount ?? 0, at: at)
    }

    // MARK: Reading

    /// On opening K, on its screens, and while they're up.
    /// `look`: for vaults left to someone here too, now; else once an hour.
    func run(look: Bool = false) async {
        load()
        guard let owner = account, runningFor != owner, !WaitingPeriodManager.shared.isActing else { return }
        runningFor = owner
        defer { if runningFor == owner { runningFor = nil } }
        if !saved.unfinished.isEmpty { await settleUnfinished() }
        if !Self.isComingSoon { await checkFunds() }
        guard owner == account else { return }
        if !saved.owedVaults.isEmpty || !saved.owedFunds.isEmpty || !saved.owedSetups.isEmpty { await settleReturns() }
        guard owner == account else { return }
        if !saved.setups.isEmpty || !saved.unfinished.isEmpty {
            if !hasLooked { hasLooked = true }
            // any made on another phone with the same words (audit 2026-12-16 I2)
            if !Self.isComingSoon, look || Date().timeIntervalSince(mergedAt ?? .distantPast) > 3_600 {
                mergedAt = Date()
                do { _ = try await restore() } catch {
                    AppLog.log("[Inheritance] merge: %@", error.localizedDescription)
                    guard owner == account else { return }
                    mergedAt = Date().addingTimeInterval(-3_000)
                }
            }
        } else if !Self.isComingSoon, look || restoreLook.isDue {
            restoreLook.began()
            do {
                let found = try await restore()
                guard owner == account else { return }
                if !found { restoreLook.foundNone() }
                hasLooked = true
            } catch {
                AppLog.log("[Inheritance] restore: %@", error.localizedDescription)
                guard owner == account else { return }
                // no answer says nothing: again by itself, with no screen of its open
                if restoreLook.triesAgain { Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                    guard let self, self.account == owner else { return }
                    await self.run()
                } }
            }
        }
        guard owner == account else { return }
        await refresh()
        guard owner == account else { return }
        // before what others left here is looked at: nothing there may hold up the owner's own (audit 2026-12-16 S3)
        remind()
        startLoop()
        await refreshLeft(look: look)
        guard owner == account else { return }
        tellReady()
        tellUntold()
        if !Self.isComingSoon, look || Date().timeIntervalSince(forgotAt ?? .distantPast) > (deletedSince.isEmpty ? 600 : 50) {
            forgotAt = Date()
            await forgetDeleted()
            guard owner == account else { return }
        }
        await checkBackup()
        guard owner == account else { return }
        remind()
        startLoop()
    }

    /// Pull to refresh: everything, on every day, and any vault made on another phone.
    func lookAgain() async {
        load()
        if !Self.isComingSoon { _ = try? await restore() }
        await refresh(all: true)
        await refreshLeft(look: true, all: true)
        // what each one found holds, read now: a find alone left a new one off the list until the screen was opened again
        // (vault test 2026-12-20)
        await refreshLeft()
        tellReady()
        remind()
    }

    /// Coins of a setup that stopped, or of a deleted vault, still on chain.
    private var isComingBack: Bool { !saved.unfinished.isEmpty || !saved.owedVaults.isEmpty || !saved.owedFunds.isEmpty || !saved.owedSetups.isEmpty }

    private func startLoop() {
        guard loop == nil, !saved.vaults.isEmpty || !saved.left.isEmpty || isComingBack else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                // dates move in days: every quarter of an hour is plenty. A backup that stopped halfway comes back with K just left open
                // too (audit 2026-12-17). Counted in the shared beats, so the radio wakes once (audit 2026-12-21 B8)
                let slept = Date()
                repeat {
                    await ForegroundBeat.sleepUntilNextBeat(offset: 6)
                } while !Task.isCancelled && Date().timeIntervalSince(slept) < (self?.isComingBack == true ? 118 : 898)
                guard let self, !Task.isCancelled, self.account == WalletManager.shared.currentWallet?.publicAddress else { break }
                guard UIApplication.shared.applicationState == .active else { continue }
                await self.run()
            }
            if !Task.isCancelled { self?.loop = nil }
        }
    }

    /// Coins on these days' addresses, by day. Throws when no node answered.
    private func coins(_ contract: Inheritance, days: [Int]) async throws -> [Int: [UTXO]] {
        var dayOf: [String: Int] = [:]
        for day in days { if let address = address(contract, day) { dayOf[address] = day } }
        return try await read(dayOf)
    }

    /// `evenSpent`: a coin this phone just spent too, until the network stops listing it.
    private func read(_ dayOf: [String: Int], evenSpent: Bool = false) async throws -> [Int: [UTXO]] {
        let asked = Array(dayOf.keys)
        var found: [Int: [UTXO]] = [:]
        for start in stride(from: 0, to: asked.count, by: 300) {
            let some = Array(asked[start..<min(start + 300, asked.count)])
            let coins = try await ChatService.shared.nodeAnsweredUtxos(some)
            for (address, held) in UTXOsByAddress.group(coins, asked: some) {
                let real = held.filter { $0.amount >= 1_000_000 && $0.isPlainSpendable && (evenSpent || !WaitingPeriodManager.shared.isSpentHere(WaitingPeriodManager.name($0))) }
                if let day = dayOf[address], !real.isEmpty { found[day] = real }
            }
        }
        return found
    }

    /// Every day one could end: where its Kaspa is, on any full node, with nothing else known. Never before the whole limit from
    /// the day it was made (a check-in only moves it later), nor after the whole limit from now: one address for each day
    /// of its age. One counted in minutes (testnet) has 1,440 a day: unless `all`, only the `known` ones, the last hour's and
    /// those still to come (audit 2026-12-16 BAT-4).
    private func scan(_ contract: Inheritance, _ id: InheritanceID, known: [Int] = [], all: Bool = false, evenSpent: Bool = false) async throws -> [Int: [UTXO]] {
        let range = id.ends
        if id.clock == .minutes, !all {
            var dayOf: [String: Int] = [:]
            for day in known + Array(max(range.lowerBound, id.clock.now() - 60)...range.upperBound) { if let address = address(contract, day) { dayOf[address] = day } }
            return try await read(dayOf, evenSpent: evenSpent)
        }
        var dayOf = await Task.detached(priority: .userInitiated) { contract.addresses(days: range) }.value
        // one handed out while a clock was wrong can be outside of it (audit 2026-12-16 R3)
        for day in known where !range.contains(day) { if let address = address(contract, day) { dayOf[address] = day } }
        return try await read(dayOf, evenSpent: evenSpent)
    }

    /// What's on each day, specks left out: they're nobody's vault (audit 2026-12-16 I10).
    private static func sums(_ coins: [Int: [UTXO]]) -> [Int: UInt64] {
        coins.mapValues { $0.reduce(UInt64(0)) { $0.addingSaturated($1.amount) } }.filter { $0.value > Inheritance.speckSompi }
    }
    private static func total(_ held: [Int: UInt64]) -> UInt64 { held.values.reduce(UInt64(0)) { $0.addingSaturated($1) } }

    /// `all`: looks at every day, as after a check-in on another phone.
    func refresh(all: Bool = false) async {
        load()
        let owner = account
        for id in vaults {
            guard let contract = contract(id) else { continue }
            await learnAddresses(id, contract)
            guard owner == account else { return }
            guard let found = try? await coins(contract, days: Array(Set(days(id) + Self.newest(id)))) else { continue }
            guard owner == account else { return }
            var sums = Self.sums(found)
            for day in sums.keys { note(day, for: id) }
            // less where it should be than last time: checked in on another phone, ended or claimed. Every day is looked at,
            // before it's shown (audit 2026-12-16 I11); one already empty, or never filled, now and then
            let seen = scannedAt["\(id.raw)"] ?? .distantPast
            if all || Self.total(sums) < (balance(id) ?? 1) || (sums.isEmpty && Date().timeIntervalSince(seen) > (id.clock == .minutes ? 20 : 600)) {
                guard let everywhere = try? await scan(contract, id, known: days(id), all: all) else { continue }
                guard owner == account else { return }
                scannedAt["\(id.raw)"] = Date()
                sums = Self.sums(everywhere)
                for day in sums.keys { note(day, for: id) }
            }
            if sums.isEmpty, held[id]?.isEmpty == false, let at = checkingIn[id], Date().timeIntervalSince(at) < 180 { continue }
            noteHolding(id, !sums.isEmpty)
            if held[id] != sums { held[id] = sums }
        }
    }

    private func noteHolding(_ id: InheritanceID, _ holds: Bool) {
        let name = "\(id.raw)"
        if holds {
            guard saved.holding?[name] == nil || saved.emptySince?[name] != nil else { return }
            saved.holding = (saved.holding ?? [:]).merging([name: Date().timeIntervalSince1970]) { $1 }
            saved.emptySince?[name] = nil
        } else {
            guard saved.holding?[name] != nil, saved.emptySince?[name] == nil else { return }
            saved.emptySince = (saved.emptySince ?? [:]).merging([name: Date().timeIntervalSince1970]) { $1 }
            saved.untold = (saved.untold ?? []).filter { $0 != id.raw } + [id.raw]
            Task { await tellClaimed(id) }
        }
        save()
    }

    /// Its Kaspa is gone: claimed by whoever it was left to, and the owner is told once (2026-12-17: the card only said Add Kaspa to
    /// start). A history is a moment behind a node, so a few looks.
    private func tellClaimed(_ id: InheritanceID) async {
        let owner = account
        guard telling.insert(id.raw).inserted else { return }
        defer { telling.remove(id.raw) }
        for wait in [5, 20, 60] {
            try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
            guard owner == account, owner != nil else { return }
            // where its Kaspa was is one this phone knows
            _ = await readHistory(of: id, knownOnly: true)
            guard owner == account, let last = moves(of: id).first(where: { $0.kind != .received }), last.kind != .checkedIn else { continue }
            if last.kind == .claimed {
                // more than one when it held many coins
                let since = saved.holding?["\(id.raw)"] ?? 0
                let all = moves(of: id).filter { $0.kind == .claimed && Double($0.at ?? .max) / 1000 > since - 3_600 }
                let sompi = max(last.sompi, all.reduce(UInt64(0)) { $0.addingSaturated($1.sompi) })
                GlobalNotificationCenter.shared.record(id: "inheritance-claimed-\(last.txId)", source: .wallet, title: AppLocalization.string("Your Inheritance Vault Was Claimed"),
                                                       body: String(format: AppLocalization.string("%@ went to its Trusted Address, because its limit passed without a check-in."), WaitingPeriodText.amount(sompi)),
                                                       timestamp: last.at ?? Int64(Date().timeIntervalSince1970 * 1000), targetId: Covenants.bellTarget)
            }
            saved.untold?.removeAll { $0 == id.raw }
            save()
            return
        }
    }
    private var telling: Set<Int> = []

    /// What K was closed on, or no server could say: for a week after it was seen empty.
    private func tellUntold() {
        for raw in saved.untold ?? [] {
            if Date().timeIntervalSince1970 - (saved.emptySince?["\(raw)"] ?? 0) > 7 * 86_400 {
                saved.untold?.removeAll { $0 == raw }
                save()
            } else if Date().timeIntervalSince(untoldLookedAt[raw] ?? .distantPast) > 3_600 {
                untoldLookedAt[raw] = Date()
                Task { await tellClaimed(InheritanceID(raw: raw)) }
            }
        }
    }

    /// Before a vault is let go of for good (audit 2026-12-16 I3): nothing on any day, a coin this phone just tried to spend
    /// counted until the network has it gone; and one last seen holding Kaspa needs to show where that went, or to have been
    /// empty for an hour, when no history can say.
    private func confirmEmpty(_ id: InheritanceID) async throws {
        guard let owner = account, let contract = contract(id) else { throw WaitingPeriodManager.Failure.signedOut }
        // a clock that's behind would look at too few days
        try await checkClock()
        let found = Self.sums(try await scan(contract, id, known: days(id), all: true, evenSpent: true))
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
        guard found.isEmpty else { throw Failure.holdsKaspa }
        // a Timed Vault's withdrawal for it, started before K refused them or by another phone (owner, 2026-12-16)
        let range = id.ends
        let own = Set(await Task.detached(priority: .userInitiated) { contract.addresses(days: range) }.value.keys).union(days(id).compactMap { address(contract, $0) })
        guard try await !vaultManager.isExpected(at: { own.contains($0.lowercased()) }) else { throw WaitingPeriodManager.ActionFailure.expected }
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
        noteHolding(id, false)
        guard let since = saved.holding?["\(id.raw)"] else { return }
        func hasLeft() -> Bool { moves(of: id).contains { ($0.kind == .ended || $0.kind == .claimed) && Double($0.at ?? 0) / 1000 > since - 3_600 } }
        if hasLeft() { return }
        _ = await readHistory(of: id)
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
        if hasLeft() { return }
        guard let empty = saved.emptySince?["\(id.raw)"], Date().timeIntervalSince1970 - empty > 3_600 else { throw Failure.unsure }
    }

    // MARK: Inheritances left to someone here: found from their own address, on any full node

    enum LeftFailure: LocalizedError {
        case notAnAddress
        case nothing
        case own
        var errorDescription: String? {
            switch self {
            case .notAnAddress: return AppLocalization.string("That isn't a Kaspa address.")
            case .own: return AppLocalization.string("That's the Trusted Address of your own vault.")
            case .nothing: return AppLocalization.string("No inheritance vault with Kaspa in it is left to this address.")
            }
        }
    }

    /// A Trusted Address that isn't in K (another wallet's): followed only when something is left to it.
    func lookUp(_ text: String) async throws {
        load()
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard KaspaAddress.isValidOnActiveNetwork(typed), let script = KaspaAddress.scriptPublicKey(from: typed) else { throw LeftFailure.notAnAddress }
        let owner = account
        let look = try await find([script], all: true)
        let found = look.found
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
        // some of it couldn't be read: not the same as nothing there
        guard !found.isEmpty || look.isComplete else { throw Failure.noNode }
        guard !found.isEmpty else { throw vaults.contains { trustedScript($0) == script } ? LeftFailure.own : LeftFailure.nothing }
        if !saved.watched.contains(script.hexString) { saved.watched.append(script.hexString) }
        saved.left.removeAll { $0.trusted == script.hexString && look.checked.contains($0.id) }
        for item in found {
            saved.left.append(item.left)
            leftHeld[item.left.id] = item.held
        }
        save()
        remind()
        startLoop()
    }

    func stopFollowing(_ left: Left) {
        saved.watched.removeAll { $0 == left.trusted }
        for gone in saved.left where gone.trusted == left.trusted { leftHeld[gone.id] = nil }
        saved.left.removeAll { $0.trusted == left.trusted }
        save()
        remind()
    }

    /// Every address this account could be left something on: its own, its Cold Storage's and the ones looked up.
    private func ownScripts() async -> [Data] {
        guard let account else { return [] }
        var texts = [account] + WalletManager.shared.cachedSpendingAddresses(ofAccount: account)
        let network = AppSettings.activeNetwork
        for cold in ColdStorageManager.shared.accounts {
            texts += await ColdStorageManager.shared.addressList(of: cold, network: network) + cold.quantumAddresses.map(\.address)
        }
        // its multisig wallets' too (audit 2026-12-16 I9)
        for wallet in MultisigManager.shared.wallets { texts += Array(await MultisigManager.shared.ownAddresses(of: wallet.id)) }
        var seen = Set<Data>()
        return (texts.filter { KaspaAddress.isValidOnActiveNetwork($0) }.compactMap { KaspaAddress.scriptPublicKey(from: $0) } + saved.watched.compactMap { Data(hexString: $0) })
            .filter { seen.insert($0).inserted }
    }

    private func plain(_ addresses: [String]) async throws -> [String: [UTXO]] {
        var found: [String: [UTXO]] = [:]
        for start in stride(from: 0, to: addresses.count, by: 300) {
            let some = Array(addresses[start..<min(start + 300, addresses.count)])
            for (address, coins) in UTXOsByAddress.group(try await ChatService.shared.nodeAnsweredUtxos(some), asked: some) {
                let real = coins.filter(\.isPlainSpendable)
                if !real.isEmpty { found[address] = real }
            }
        }
        return found
    }

    /// Every vault with Kaspa in it that's left to one of these. Anyone can leave coins at these addresses: what they say is
    /// believed only once the vault it names is there. `checked`: the ones that could be read, with Kaspa or without; one that
    /// couldn't never drops the others, and not every one anybody's coins name is looked at in one go (audit 2026-12-16 S3).
    private func find(_ scripts: [Data], all: Bool = false) async throws -> (found: [(left: Left, held: [Int: UInt64])], checked: Set<String>, isComplete: Bool) {
        let beacons = await Task.detached(priority: .utility) {
            Dictionary(scripts.compactMap { script in InheritanceBeacon.address(script).map { ($0.lowercased(), script) } }, uniquingKeysWith: { first, _ in first })
        }.value
        let said = try await plain(Array(beacons.keys))
        let own = Set(vaults.compactMap { seal($0)?.bytes })
        let pairs = said.flatMap { address, coins -> [(trusted: Data, seal: Data)] in
            guard let trusted = beacons[address] else { return [] }
            return InheritanceBeacon.seals(coins).filter { !own.contains($0) }.map { (trusted, $0) }
        }
        // the ones already followed are looked at whatever their coins say: their owner's backup may have gone, not the vault
        // (audit 2026-12-16 R6)
        let asked = Set(scripts.map(\.hexString))
        let known = saved.left.filter { asked.contains($0.trusted) }
        guard !pairs.isEmpty || !known.isEmpty else { return ([], [], true) }
        let markers = await Task.detached(priority: .utility) {
            Dictionary(pairs.compactMap { pair in InheritanceMarker.address(pair.seal).map { ($0.lowercased(), [pair]) } }, uniquingKeysWith: { $0 + $1 })
        }.value
        var others: [Left] = []
        var named = Set(known.map(\.id))
        for (address, coins) in try await plain(Array(markers.keys)) {
            for pair in markers[address] ?? [] {
                for id in InheritanceMarker.ids(coins, generation: 0, slot: 0) {
                    let left = Left(trusted: pair.trusted.hexString, seal: pair.seal.hexString, raw: id.raw)
                    if named.insert(left.id).inserted { others.append(left) }
                }
            }
        }
        // a few of the rest, the next few the next time
        others.sort { $0.id < $1.id }
        let from = others.count > Self.leftEach && leftOffset < others.count ? leftOffset : 0
        let some = others.dropFirst(from).prefix(Self.leftEach)
        leftOffset = from + some.count
        var isComplete = some.count == others.count
        var checked = Set<String>()
        var found: [(left: Left, held: [Int: UInt64])] = []
        for item in known + some where !checked.contains(item.id) {
            var left = item
            guard let contract = left.contract else { continue }
            guard let coins = try? await scan(contract, left.vault, known: left.days, all: all) else { isComplete = false; continue }
            checked.insert(left.id)
            let held = Self.sums(coins)
            guard !held.isEmpty else { continue }
            left.days = held.keys.sorted()
            found.append((left, held))
        }
        return (found, checked, isComplete)
    }

    func refreshLeft(look: Bool = false, all: Bool = false) async {
        guard !Self.isComingSoon else { return }
        load()
        let owner = account
        if look || Date().timeIntervalSince(leftLookedAt ?? .distantPast) > 3_600 {
            let watched = saved.watched
            let asked = await ownScripts()
            guard let looked = try? await find(asked, all: all), owner == account else { return }
            var found = looked.found
            // what's left to look at: again in ten minutes
            leftLookedAt = looked.isComplete ? Date() : Date().addingTimeInterval(-3_000)
            // one looked up by hand, or let go of, while this was reading: neither undone by it
            let before = Set(asked.map(\.hexString))
            found.removeAll { item in watched.contains(item.left.trusted) && !saved.watched.contains(item.left.trusted) }
            found += saved.left.filter { !before.contains($0.trusted) || !looked.checked.contains($0.id) }.map { ($0, leftHeld[$0.id] ?? [:]) }
            // one this account made itself, seen here before it was found on its own list: it's on that one
            let own = Set(vaults.compactMap { seal($0)?.bytes.hexString })
            found.removeAll { own.contains($0.left.seal) }
            let left = found.map(\.left).sorted { $0.id < $1.id }
            var held = Dictionary(found.map { ($0.left.id, $0.held) }, uniquingKeysWith: { first, _ in first })
            // one never read yet isn't an empty one: its reminder stays
            for item in left where leftHeld[item.id] == nil && !looked.checked.contains(item.id) { held[item.id] = nil }
            if leftHeld != held { leftHeld = held }
            if saved.left != left { saved.left = left; save() }
            return
        }
        for left in saved.left {
            guard let contract = left.contract, let found = try? await coins(contract, days: left.days) else { continue }
            guard owner == account else { return }
            var sums = Self.sums(found)
            // its owner checked in: it ends another day now
            let isLess = Self.total(sums) < (leftHeld[left.id].map { Self.total($0) } ?? 1)
            if isLess || left.vault.clock == .minutes, Date().timeIntervalSince(scannedAt[left.id] ?? .distantPast) > (left.vault.clock == .minutes ? 20 : 600) {
                guard let everywhere = try? await scan(contract, left.vault, known: left.days) else { continue }
                guard owner == account else { return }
                scannedAt[left.id] = Date()
                sums = Self.sums(everywhere)
                if let at = saved.left.firstIndex(where: { $0.id == left.id }), Set(saved.left[at].days) != Set(sums.keys) {
                    saved.left[at].days = sums.keys.sorted()
                    save()
                }
            }
            if leftHeld[left.id] != sums { leftHeld[left.id] = sums }
        }
    }

    // MARK: What each button does, as a plan its Review shows (`VaultActionView`)

    enum Failure: LocalizedError {
        case nothing
        case upToDate(InheritanceClock)
        case notOver
        case holdsKaspa
        case noNode
        case tooMany
        case clock
        case givenUp
        case returning
        case unsure
        /// An address whose date has passed: what's sent there can be claimed at once (owner, 2026-12-16).
        case ended
        /// The Reset Address and the Trusted Address are one: End Early would give it all to whoever it's left to.
        case sameAddress
        case vaultAddress
        /// Paid for, and not all of it in a block yet.
        case backingUp
        case notBackedUp
        var errorDescription: String? {
            switch self {
            case .backingUp: return AppLocalization.string("This vault's backup is still on its way to the network. Receive opens by itself once it's there.")
            case .notBackedUp: return AppLocalization.string("Part of your vaults' backup isn't on chain, so your account's words alone wouldn't bring them all back.")
            case .ended: return AppLocalization.string("This vault address has ended, so Kaspa sent here could be claimed right away. Open the vault and tap Receive for its address now.")
            case .sameAddress: return AppLocalization.string("The Trusted Address and the Reset Address can't be the same. End Early would send everything to the person you're leaving it to.")
            case .vaultAddress: return AppLocalization.string("That address belongs to one of your vaults. Pick an address outside them.")
            case .nothing: return AppLocalization.string("There's no Kaspa here to move.")
            case .upToDate(let clock): return InheritanceText.nextCheckIn(clock)
            case .notOver: return AppLocalization.string("This can't be claimed yet.")
            case .holdsKaspa: return AppLocalization.string("This vault still holds Kaspa. End it early first.")
            case .noNode: return AppLocalization.string("No Kaspa node answered. Try again in a moment.")
            case .tooMany: return AppLocalization.string("You have as many vaults as K can keep. Delete an empty one first.")
            case .clock: return AppLocalization.string("Your phone's clock is more than an hour off from the Kaspa network's. Turn on Set Automatically in iPhone Settings, then try again.")
            case .givenUp: return AppLocalization.string("K gave up on this try and is sending its Kaspa back to you. Try again to start over.")
            case .returning: return AppLocalization.string("Your vault backup is already on its way back to you.")
            case .unsure: return AppLocalization.string("This vault held Kaspa when K last saw it, and K can't see where it went. Try again in an hour.")
            }
        }
    }

    private var vaultManager: WaitingPeriodManager { WaitingPeriodManager.shared }

    /// What it's signed with and every coin it holds now, on whatever day.
    private func everything(_ id: InheritanceID) async throws -> (owner: String, contract: Inheritance, seal: InheritanceSeal, key: Data, coins: [Inheritance.Coin]) {
        load()
        vaultManager.load()
        guard let owner = account, let root = CovenantKeys.root(), let contract = contract(id), let seal = seal(id) else { throw WaitingPeriodManager.Failure.signedOut }
        // every day, whatever is on the known ones: some may have come in from another phone (audit 2026-12-16 I2)
        let found = try await scan(contract, id, known: days(id))
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
        for day in Self.sums(found).keys { note(day, for: id) }
        let all = found.flatMap { day, coins in coins.map { Inheritance.Coin(utxo: $0, day: day) } }.sorted { $0.utxo.amount > $1.utxo.amount }
        return (owner, contract, seal, InheritanceSeal.ownerKey(root: root, place: id.place), all)
    }

    private static func batches(_ coins: [Inheritance.Coin]) -> [[Inheritance.Coin]] {
        stride(from: 0, to: coins.count, by: Inheritance.maxCoins).map { Array(coins[$0..<min($0 + Inheritance.maxCoins, coins.count)]) }
            // specks anyone can send there don't stop the rest
            .filter { $0.reduce(UInt64(0)) { $0.addingSaturated($1.utxo.amount) } > Inheritance.speckSompi }
    }

    /// One line for each end date it has Kaspa on, the soonest first: every date is another address of the same vault.
    private static func parties(_ contract: Inheritance, _ id: InheritanceID?, _ coins: [Inheritance.Coin], detail: String? = nil) -> [VaultPlan.Party] {
        Set(coins.map(\.day)).sorted().map { day in
            .init(name: partyName(contract, id, day), address: contract.address(day: day), icon: "hourglass", detail: detail)
        }
    }
    /// "1 Year · Ends Dec 18, 2027".
    private static func partyName(_ contract: Inheritance, _ id: InheritanceID?, _ day: Int) -> String {
        (id.map { InheritanceText.title($0) } ?? AppLocalization.string("Inheritance Vaults")) + " \u{00B7} "
            + String(format: AppLocalization.string(contract.clock.isOver(day) ? "Ended %@" : "Ends %@"), InheritanceText.day(day, contract.clock))
    }

    /// Check In: the whole limit again from today.
    func planCheckIn(_ id: InheritanceID) async throws -> VaultPlan {
        let (owner, contract, seal, key, all) = try await everything(id)
        // the network's day, whatever the phone's clock says: the contract takes none that hasn't come (audit 2026-12-16 R3)
        let networkDay = await networkTime().map { Int($0 * 1000 / Double(id.clock.millis)) }
        let today = networkDay ?? id.clock.now()
        let until = today + contract.limitDays
        let coins = all.filter { $0.day < until }
        guard !all.isEmpty else { throw Failure.nothing }
        guard !coins.isEmpty else { throw Failure.upToDate(id.clock) }
        var plan = VaultPlan(headline: "Check In", note: String(format: AppLocalization.string("It will end on %@ instead."), InheritanceText.day(until, id.clock)) + " "
                                + AppLocalization.string("Your Kaspa stays in this vault. Only the network fee leaves it."),
                             to: .init(name: Self.partyName(contract, id, until), address: contract.address(day: until), icon: "hourglass",
                                       detail: AppLocalization.string("The same vault's address for the new end date.")))
        plan.from = Self.parties(contract, id, coins, detail: AppLocalization.string("This vault's address for its end date now."))
        plan.groups = [AppLocalization.string("Move the end date")]
        let rate = await WaitingPeriodManager.shared.urgentRate()
        for batch in Self.batches(coins) {
            let transaction = try contract.checkIn(batch, today: today, seal: seal, ownerKey: key, feeRate: rate)
            plan.add(transaction, fee: WaitingPeriodManager.fee(of: transaction, coins: batch.map(\.utxo)))
            plan.steps.append(step(0, transaction, owner: owner, leaves: false, move: (id, .checkedIn, until)) { [weak self] in self?.note(until, for: id) })
        }
        guard !plan.steps.isEmpty else { throw Failure.nothing }
        let moved = plan.sompi
        plan.onEnd = { [weak self] allSent in
            if allSent, let self, self.account == owner {
                // its reminders move now, not when a node shows it: K may be closed right after (audit 2026-12-17 I6)
                self.held[id] = (self.held[id] ?? [:]).filter { $0.key > until }.merging([until: moved]) { $1 }
                self.remind()
            }
            Task { await self?.run() }
            guard allSent else { return nil }
            return String(format: AppLocalization.string("You're checked in. It ends on %@ now."), InheritanceText.day(until, id.clock))
        }
        return plan
    }

    /// End Early: everything to the Reset Address.
    func planEnd(_ id: InheritanceID) async throws -> VaultPlan {
        let (owner, contract, seal, key, coins) = try await everything(id)
        guard !coins.isEmpty else { throw Failure.nothing }
        var plan = VaultPlan(headline: "End Early", note: AppLocalization.string("Everything in this vault goes to your Reset Address now."),
                             to: .init(name: AppLocalization.string("Reset Address"), address: KaspaAddress.address(fromScriptPublicKey: seal.reset, hrp: KachatNamesService.addressPrefix), icon: "arrow.uturn.backward"))
        plan.from = Self.parties(contract, id, coins)
        plan.groups = [AppLocalization.string("Everything in the vault")]
        let rate = await WaitingPeriodManager.shared.urgentRate()
        for batch in Self.batches(coins) {
            let transaction = try contract.end(batch, seal: seal, ownerKey: key, feeRate: rate)
            plan.add(transaction, fee: WaitingPeriodManager.fee(of: transaction, coins: batch.map(\.utxo)))
            plan.steps.append(step(0, transaction, owner: owner, leaves: true, move: (id, .ended, nil)))
        }
        guard !plan.steps.isEmpty else { throw Failure.nothing }
        plan.onEnd = { [weak self] _ in Task { await self?.run() }; return nil }
        return plan
    }

    /// Its day has come: to the Trusted Address. By the one it's left to, or by its owner.
    func planClaim(_ contract: Inheritance, vault: InheritanceID, id: InheritanceID? = nil) async throws -> VaultPlan {
        load()
        vaultManager.load()
        guard let owner = account else { throw WaitingPeriodManager.Failure.signedOut }
        let known = id.map { days($0) } ?? saved.left.first { $0.contract == contract }?.days ?? []
        let found = try await scan(contract, vault, known: known)
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
        guard !found.isEmpty else { throw Failure.nothing }
        let coins = found.flatMap { day, coins in coins.map { Inheritance.Coin(utxo: $0, day: day) } }.filter { vault.clock.isOver($0.day) && $0.utxo.amount > Inheritance.speckSompi }
            .sorted { $0.utxo.amount > $1.utxo.amount }
        guard !coins.isEmpty else { throw Failure.notOver }
        var plan = VaultPlan(headline: "Claim", note: AppLocalization.string("It can only go to the Trusted Address its owner chose."),
                             to: .init(name: AppLocalization.string("Trusted Address"), address: contract.trustedAddress, icon: "person.badge.shield.checkmark.fill"))
        plan.from = Self.parties(contract, id, coins)
        plan.groups = [AppLocalization.string("Everything in the vault")]
        let rate = await WaitingPeriodManager.shared.urgentRate()
        for coin in coins {
            let transaction = try contract.claim(coin, feeRate: rate)
            plan.add(transaction, fee: WaitingPeriodManager.fee(of: transaction, coins: [coin.utxo]))
            plan.steps.append(step(0, transaction, owner: owner, leaves: true, move: id.map { ($0, .claimed, nil) }))
        }
        plan.onEnd = { [weak self] _ in Task { await self?.run() }; return nil }
        return plan
    }

    /// An address of one of this account's vaults, of either kind: no Reset Address. A vault moves on, ends or is deleted, and the
    /// Reset Address can't change (owner, 2026-12-16).
    static func isVault(_ script: Data) -> Bool {
        guard let address = KaspaAddress.address(fromScriptPublicKey: script, hrp: KachatNamesService.addressPrefix) else { return false }
        return WaitingPeriodManager.shared.isOwnPlace(address, script: script) || shared.isVaultAddress(address)
    }

    /// One transaction already signed: exactly what the Review showed. `before`: kept before it goes.
    private func step(_ group: Int, _ transaction: KaspaRpcTransaction, owner: String, leaves: Bool, move: (id: InheritanceID, kind: Move.Kind, day: Int?)? = nil,
                      before: @escaping @MainActor () -> Void = {}) -> VaultPlan.Step {
        let inner = vaultManager.step(group, transaction, owner: owner, leaves: leaves)
        return VaultPlan.Step(group: group) { [weak self] in
            before()
            if let self, let move { self.checkingIn[move.id] = move.kind == .checkedIn ? Date() : nil }
            let txId = try await inner.send()
            // in its history at once, whenever the REST API lists it
            if let self, self.account == owner, let move {
                self.keep([Move(txId: txId.lowercased(), vault: move.id.raw, kind: move.kind, sompi: transaction.outputs.first?.value ?? 0,
                                at: Int64(Date().timeIntervalSince1970 * 1000), day: move.day)])
            }
            return txId
        }
    }

    // MARK: The backup: a setup's Reset Address for its owner, and for each vault its Trusted Address for its owner, what tells
    // that address, and which vault it is

    /// The most making one can cost, the first with the Reset Address's part too: what its payer must hold. About 8 KAS of it
    /// stays on chain, and 3 more the first time.
    static func mostSompi(first: Bool) -> UInt64 {
        let part: UInt64 = (1 << 24) - 1
        let address = UInt64(InheritanceData.coins) * (InheritanceData.base + part + VaultPayment.usualFeeSompi)
        let beacon = UInt64(InheritanceBeacon.parts) * (InheritanceBeacon.base + part) + 1_000_000
        let most = address * (first ? 2 : 1) + beacon + InheritanceMarker.base + part + 2_000_000 + 5_000_000
        return (most + 9_999_999) / 10_000_000 * 10_000_000
    }

    /// Each of an address's coins, in order: where, what's there, and what should be.
    private typealias DataCoin = (place: (address: String, key: Data, redeem: Data), coins: [UTXO])
    private func readData(_ root: Data, _ item: InheritanceData.Item) async throws -> [DataCoin] {
        let places = InheritanceData.places(root: root, item)
        guard places.count == InheritanceData.coins else { throw WaitingPeriodManager.Failure.signedOut }
        let held = try await plain(places.map { $0.address.lowercased() })
        return places.map { ($0, held[$0.address.lowercased()] ?? []) }
    }
    /// The address they say, the oldest at each place first, then the others: one anyone sent there never hides it, before it or after
    /// (audit 2026-12-17 I1).
    private func said(_ data: [DataCoin], _ root: Data, _ item: InheritanceData.Item) -> Data? {
        InheritanceData.read(data.map { $0.coins.filter { InheritanceData.isInRange($0.amount) }.sorted { $0.blockDaaScore < $1.blockDaaScore }.prefix(16).map(\.amount) }, root: root, item)
    }
    /// More than half of its places hold a coin that could be its own: a backup that lost a piece or was muddled, never one that was
    /// only begun.
    private static func isMostlyThere(_ data: [DataCoin]) -> Bool {
        data.filter { $0.coins.contains { InheritanceData.isInRange($0.amount) } }.count * 2 > data.count
    }
    private static func missing(_ data: [DataCoin], _ script: Data, _ root: Data, _ item: InheritanceData.Item) throws -> [VaultPayment] {
        guard let expected = InheritanceData.encode(script, root: root, item) else { throw KasiaError.invalidAddress }
        return zip(data, expected).filter { data, amount in !data.coins.contains { $0.amount == amount } }.map { VaultPayment($0.place.address, $1) }
    }

    /// One vault's part of the backup as a node has it.
    private struct Backup {
        let id: InheritanceID
        let trusted: Data
        let seal: InheritanceSeal
        let markerAddress: String
        /// Its own coin only: anyone can send another there.
        let marker: [UTXO]
        let data: [DataCoin]
        let beacon: [UTXO]
    }
    private func readBackup(_ id: InheritanceID, trusted: Data, seal: InheritanceSeal) async throws -> Backup {
        guard let root = CovenantKeys.root(), let marker = InheritanceMarker.address(seal.bytes), let beacon = InheritanceBeacon.address(trusted)?.lowercased() else { throw WaitingPeriodManager.Failure.signedOut }
        let owner = account
        let data = try await readData(root, .trusted(id))
        let held = try await plain([marker.lowercased(), beacon])
        let backup = Backup(id: id, trusted: trusted, seal: seal, markerAddress: marker, marker: (held[marker.lowercased()] ?? []).filter { $0.amount == InheritanceMarker.amount(id) },
                            data: data, beacon: held[beacon] ?? [])
        // its marker on chain once: from then on, nothing of its backup there means it was taken back (`forgetDeleted`)
        if !backup.marker.isEmpty, owner != nil, owner == account, saved.vaults.contains(id.raw), saved.markerSeen?.contains(id.raw) != true {
            saved.markerSeen = (saved.markerSeen ?? []) + [id.raw]
            save()
        }
        return backup
    }
    private func readBackup(_ id: InheritanceID) async throws -> Backup {
        guard let trusted = trustedScript(id), let seal = seal(id) else { throw WaitingPeriodManager.Failure.signedOut }
        return try await readBackup(id, trusted: trusted, seal: seal)
    }

    /// What tells the one it's left to: whichever of its two transactions isn't there.
    private static func beaconPayments(_ backup: Backup) throws -> [VaultPayment] {
        guard let address = InheritanceBeacon.address(backup.trusted) else { throw KasiaError.invalidAddress }
        let amounts = InheritanceBeacon.amounts(backup.seal.bytes)
        return InheritanceBeacon.missing(backup.beacon, seal: backup.seal.bytes).map { half in
            VaultPayment(amounts[half * InheritanceBeacon.each..<(half + 1) * InheritanceBeacon.each].map { (address: address, amount: $0) })
        }
    }
    /// Everything of it that isn't on chain, in the order it has to go: the words find the coin that says which vault it is, from
    /// that the Trusted Address, and from that the rest. So whatever it stops at can be taken back.
    private static func payments(_ backup: Backup, _ root: Data) throws -> [VaultPayment] {
        (backup.marker.isEmpty ? [VaultPayment(backup.markerAddress, InheritanceMarker.amount(backup.id))] : [])
            + (try missing(backup.data, backup.trusted, root, .trusted(backup.id))) + (try beaconPayments(backup))
    }

    /// One line of the backup on chain, for its screen.
    struct BackupLine: Identifiable {
        enum Kind { case reset, vault(InheritanceID) }
        let id: String
        let kind: Kind
        let coins: [(address: String, sompi: UInt64)]
        var sompi: UInt64 { coins.reduce(UInt64(0)) { $0.addingSaturated($1.sompi) } }
    }

    /// Everything of it a node holds now. Nil when none answered.
    func backupLines() async -> [BackupLine]? {
        load()
        guard let owner = account, let root = CovenantKeys.root() else { return nil }
        func held(_ data: [DataCoin]) -> [(address: String, sompi: UInt64)] { data.flatMap { item in item.coins.map { (address: item.place.address, sompi: $0.amount) } } }
        var lines: [BackupLine] = []
        if hasSetup {
            guard let data = try? await readData(root, .reset(generation)), owner == account else { return nil }
            lines.append(.init(id: "reset", kind: .reset, coins: held(data)))
        }
        for id in vaults {
            guard let backup = try? await readBackup(id), owner == account else { return nil }
            var coins = backup.marker.map { (address: backup.markerAddress, sompi: $0.amount) } + held(backup.data)
            if let own = InheritanceBeacon.own(backup.beacon, seal: backup.seal.bytes), let address = InheritanceBeacon.address(backup.trusted) {
                coins.append((address, own.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }))
            }
            lines.append(.init(id: "\(id.raw)", kind: .vault(id), coins: coins))
        }
        return lines.filter { !$0.coins.isEmpty }
    }

    /// A new vault left to `trusted`: its whole backup, the Reset Address's too the first time, paid by the address picked. On the
    /// list once every coin went.
    func planCreate(trusted: Data, reset newReset: Data?, months: Int, payerIndex index: Int) async throws -> VaultPlan {
        load()
        vaultManager.load()
        guard let owner = account, let root = CovenantKeys.root(), !Self.isComingSoon else { throw WaitingPeriodManager.Failure.signedOut }
        try await checkClock(needsAnswer: true)
        // none on this phone: never before knowing there are none on chain. Taken for a try given up, the backup of vaults not found
        // yet would be sent back, and they'd be lost (2026-12-16). And any made on another phone since, so this one isn't put
        // in a place that's taken (audit 2026-12-16 I2)
        _ = try await restore()
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
        if newReset != nil, hasSetup {
            hasLooked = true
            throw WaitingPeriodManager.BackupFailure.foundEarlier
        }
        var setup = generation
        // the first one ever here
        if !hasSetup, setup == 0, let newReset { setup = InheritanceData.firstSetup(newReset) }
        let known = saved.setups["\(setup)"].flatMap { Data(hexString: $0) }
        guard let reset = known ?? newReset else { throw KasiaError.invalidAddress }
        guard reset != trusted else { throw Failure.sameAddress }
        if known == nil, Self.isVault(reset) { throw Failure.vaultAddress }
        while known == nil, setup < InheritanceData.generations - 1, saved.owedSetups.contains(setup) { setup += 1 }
        var setupData = try await readData(root, .reset(setup))
        if known == nil {
            // another address's coins there (a try given up): the next setup, never one stream over two contents; those come back
            while setup < InheritanceData.generations - 1, let expected = InheritanceData.encode(reset, root: root, .reset(setup)),
                  zip(setupData, expected).contains(where: { data, amount in data.coins.contains { InheritanceData.isInRange($0.amount) && $0.amount != amount } }) {
                // any of it exactly this address's: a try that goes on, whatever a stranger sent there
                if zip(setupData, expected).contains(where: { data, amount in data.coins.contains { $0.amount == amount } }) { break }
                // one that can't be read and wasn't begun here may be a vault's: left alone, never sent back (audit 2026-12-17 I1)
                let isTry = saved.tried["\(setup)"] != nil || !Self.isMostlyThere(setupData)
                if isTry, !saved.owedSetups.contains(setup) { saved.owedSetups.append(setup); save() }
                setup += 1
                setupData = try await readData(root, .reset(setup))
            }
        }
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }

        // the same one again after a try that stopped goes on where that did
        let again = saved.unfinished.keys.compactMap { Int($0) }.map { InheritanceID(raw: $0) }
            .first { $0.generation == setup && $0.months == months && trustedScript($0) == trusted && (known != nil || saved.tried["\(setup)"] == reset.hexString) }
        let id: InheritanceID
        if let again { id = again } else {
            let taken = Set((saved.vaults + saved.owedVaults + saved.unfinished.keys.compactMap { Int($0) }).map { InheritanceID(raw: $0).place })
            var free = (0..<InheritanceID.slots).map { setup * InheritanceID.slots + $0 }.filter { !taken.contains($0) }
            // nor one where a coin says there's a vault already: two in one place have one seal, and share what tells whoever
            // they're left to
            var placeOf: [String: Int] = [:]
            for place in free {
                if let seal = InheritanceSeal(root: root, place: place, reset: reset), let address = InheritanceMarker.address(seal.bytes) { placeOf[address.lowercased()] = place }
            }
            let full = Set(try await plain(Array(placeOf.keys)).keys.compactMap { placeOf[$0] })
            guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
            free.removeAll { full.contains($0) }
            guard InheritanceClock.days.now() <= InheritanceID.lastDay else { throw Failure.clock }
            // any of them, not the first: after a reinstall nothing says which were used, and one used before has an address that paid
            // for another vault
            var pick = free.filter({ !saved.used.contains($0) }).randomElement() ?? free.randomElement()
            // nor, after a reinstall, a deleted vault's place: its funding address has been on chain, and paying from it again ties the
            // two together (audit 2026-12-20). Asked of a node and the history; one that can't be checked keeps the pick above.
            var foundUsed: Set<Int> = []
            for candidate in free.filter({ !saved.used.contains($0) }).shuffled().prefix(8) {
                guard let address = InheritanceData.fund(root: root, candidate)?.address else { continue }
                let used = await ChatService.shared.freshAddressUsedState(address)
                guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
                if used == false { pick = candidate; break }
                if used == nil { break }
                foundUsed.insert(candidate)
            }
            // never one just found used: only one not checked, or proven unused (audit 2026-12-21 L-Vaults)
            if let chosen = pick, foundUsed.contains(chosen) {
                let rest = free.filter { !foundUsed.contains($0) }
                // every free one found used: the pick stands rather than no vault at all (review)
                if let other = rest.filter({ !saved.used.contains($0) }).randomElement() ?? rest.randomElement() { pick = other }
            }
            guard let place = pick else { throw Failure.tooMany }
            id = InheritanceID(generation: setup, slot: place % InheritanceID.slots, months: months, madeDay: max(InheritanceID.firstDay, InheritanceClock.days.now()), nonce: Int.random(in: 0..<InheritanceID.nonces))
        }
        guard id.isValid, let seal = InheritanceSeal(root: root, place: id.place, reset: reset) else { throw WaitingPeriodManager.Failure.signedOut }
        let backup = try await readBackup(id, trusted: trusted, seal: seal)
        // a setup in use has its Reset Address's coins; any gone missing aren't this vault's to pay for (`planRepair`)
        let sends = try (known == nil ? Self.missing(setupData, reset, root, .reset(setup)) : []) + Self.payments(backup, root)
        guard owner == account, let fund = InheritanceData.fund(root: root, id.place) else { throw WaitingPeriodManager.Failure.signedOut }
        var plan = VaultPlan(
            headline: "Create an Inheritance Vault",
            note: AppLocalization.string("This is kept on chain as the vault's backup. It lets your account's words restore the vault, and its Trusted Address find it. It comes back when you delete the vault or reset."),
            to: .init(name: String(format: AppLocalization.string("%@: Vault Backup"), InheritanceText.title(id)), address: nil, icon: "lock.shield.fill")
        )
        plan.groups = [AppLocalization.string("Payment for the backup"), AppLocalization.string("Backup coins")]
        plan.isChained = true
        plan.leavesYou = true
        plan.madeInheritance = id
        if !sends.isEmpty { try await vaultManager.pay(sends, from: fund, into: &plan, payerIndex: index, owner: owner) }
        // given up while the Review was up, and some of it on its way back: worked out again (audit 2026-12-16 I8)
        let (planned, isAgain) = (setup, again != nil)
        plan.recheck = { [weak self] in
            guard let self, self.account == owner else { throw WaitingPeriodManager.Failure.signedOut }
            guard !self.saved.owedVaults.contains(id.raw), !self.saved.owedSetups.contains(planned), !isAgain || self.saved.unfinished["\(id.raw)"] != nil else { throw Failure.givenUp }
        }
        plan.onFirst = { [weak self] in
            guard let self, self.account == owner else { return }
            // before any of it is on chain: whatever this stops at can be finished, or taken back
            if known == nil { self.saved.tried["\(setup)"] = reset.hexString }
            self.saved.trusted["\(id.raw)"] = trusted.hexString
            self.saved.unfinished["\(id.raw)"] = Date().timeIntervalSince1970
            if !self.saved.used.contains(id.place) { self.saved.used.append(id.place) }
            self.seals[id.place] = seal
            self.contracts[id] = nil
            self.isWanted(id)
            self.save()
        }
        plan.onEnd = { [weak self] allSent in
            guard allSent, let self, self.account == owner else { return nil }
            self.made(id)
            return nil
        }
        return plan
    }

    /// Nothing of its backup is owed back any more.
    private func isWanted(_ id: InheritanceID) {
        saved.owedVaults.removeAll { $0 == id.raw }
        saved.owedSetups.removeAll { $0 == id.generation }
        saved.owedFunds.removeAll { $0 == id.place }
    }

    /// Its whole backup is out: on the list.
    private func made(_ id: InheritanceID) {
        let setup = "\(id.generation)"
        isWanted(id)
        if let reset = saved.tried[setup] {
            saved.setups[setup] = reset
            saved.tried[setup] = nil
            saved.generation = max(saved.generation, id.generation)
        }
        saved.unfinished["\(id.raw)"] = nil
        if !saved.vaults.contains(id.raw) { saved.vaults.append(id.raw) }
        sentAt["\(id.raw)"] = Date()
        if held[id] == nil { held[id] = [:] }
        save()
    }

    /// One that stopped halfway (K closed, no answer): all of it there after all is a vault; else, after a while, it comes back.
    private func settleUnfinished() async {
        guard let owner = account, let root = CovenantKeys.root() else { return }
        for raw in saved.unfinished.keys.sorted() {
            guard let id = Int(raw).map({ InheritanceID(raw: $0) }) else { saved.unfinished[raw] = nil; continue }
            guard let backup = try? await readBackup(id), let left = try? Self.payments(backup, root), let reset = resetScript(id.generation),
                  let data = try? await readData(root, .reset(id.generation)), let missing = try? Self.missing(data, reset, root, .reset(id.generation)), owner == account else { continue }
            // being made this very moment, or tried again since
            guard !vaultManager.isActing, let since = saved.unfinished[raw] else { continue }
            if left.isEmpty, missing.isEmpty || saved.setups["\(id.generation)"] != nil {
                made(id)
            } else if Date().timeIntervalSince1970 - since > 600 {
                // what it was paid with isn't there yet (audit 2026-12-17 T-A)
                if let fund = InheritanceData.fund(root: root, id.place), await vaultManager.isFundingComing(to: fund.address) { continue }
                guard owner == account, !vaultManager.isActing, saved.unfinished[raw] != nil else { continue }
                saved.unfinished[raw] = nil
                saved.owedVaults.append(id.raw)
                if !saved.owedFunds.contains(id.place) { saved.owedFunds.append(id.place) }
                // its setup never came to be
                if saved.setups["\(id.generation)"] == nil, !saved.owedSetups.contains(id.generation) { saved.owedSetups.append(id.generation) }
                save()
            }
        }
    }

    /// An empty vault for good: its backup back.
    func planDelete(_ id: InheritanceID) async throws -> VaultPlan {
        load()
        vaultManager.load()
        guard let owner = account else { throw WaitingPeriodManager.Failure.signedOut }
        guard contract(id) != nil else { throw saved.goneAt?["\(id.raw)"] != nil ? Failure.returning : WaitingPeriodManager.Failure.signedOut }
        // another phone's in the same place keeps what they share
        _ = try await restore()
        try await confirmEmpty(id)
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
        // its history stays in Details: whatever of it isn't on this phone yet, while its addresses are still known
        Task { _ = await readHistory(of: id) }
        var plan = try await returns(headline: "Delete for Good", note: AppLocalization.string("K can't find it again after this, so Kaspa sent to it later is lost. Its backup coin comes back to you."),
                                     owner: owner, vaults: [id], setups: [])
        // Kaspa that arrived while the Review was up (audit 2026-12-16 I3)
        plan.recheck = { [weak self] in try await self?.confirmEmpty(id) }
        return plan
    }

    /// Everything this setup has on chain back, for a new Reset Address: only with every vault empty.
    func planReset() async throws -> VaultPlan {
        load()
        vaultManager.load()
        guard let owner = account else { throw WaitingPeriodManager.Failure.signedOut }
        guard hasSetup else { throw saved.owedSetups.isEmpty ? WaitingPeriodManager.Failure.signedOut : Failure.returning }
        // another phone's vaults go with it, so they're looked at too (audit 2026-12-16 I2)
        _ = try await restore()
        let gone = vaults
        let setups = saved.setups.keys.compactMap { Int($0) }.sorted()
        for id in gone { try await confirmEmpty(id) }
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
        Task { for id in gone { _ = await readHistory(of: id) } }
        var plan = try await returns(headline: "Reset Inheritance Vaults", note: AppLocalization.string("You Can't Recover These Vaults After This") + "\n"
            + AppLocalization.string("K and your account's words can't find them again. Kaspa sent to one of their addresses later can be lost for good."),
                                     owner: owner, vaults: gone, setups: setups)
        // Kaspa that arrived while the Review was up: its vault isn't deleted under it
        plan.recheck = { [weak self] in
            guard let self else { return }
            _ = try await self.restore()
            guard Set(self.vaults) == Set(gone) else { throw WaitingPeriodManager.BackupFailure.foundEarlier }
            for id in gone { try await self.confirmEmpty(id) }
        }
        return plan
    }

    /// Coins of the backup that one transaction takes back.
    private struct Back {
        let coins: [UTXO]
        /// All of them or none.
        var isWhole = false
        let make: ([UTXO], _ home: String, _ score: UInt64?) throws -> KaspaRpcTransaction
    }
    private static func isEmpty(_ coins: [UTXO]) -> Bool { coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) } <= 3_000_000 }
    private static func script(_ home: String) throws -> Data {
        guard let script = KaspaAddress.scriptPublicKey(from: home) else { throw KasiaError.invalidAddress }
        return script
    }
    private static func plainBack(_ place: (address: String, key: Data, redeem: Data), _ coins: [UTXO]) -> Back? {
        guard !isEmpty(coins) else { return nil }
        return Back(coins: coins) { coins, home, score in
            try WaitingPeriodManager.shared.returnTransaction(coins, key: place.key, redeem: place.redeem, from: place.address, to: home, score: score).transaction
        }
    }

    /// A vault's part, what was sent last first: while the rest is there, the words alone can take it back.
    private func onChain(_ id: InheritanceID) async throws -> [Back] {
        guard let root = CovenantKeys.root(), let seal = seal(id) else { throw WaitingPeriodManager.Failure.signedOut }
        let backupKey = InheritanceSeal.backupKey(root: root, place: id.place)
        var back: [Back] = []
        // another vault in the same place (made on another phone) may be told by the same coins
        let isShared = vaults.contains { $0 != id && $0.place == id.place && trustedScript($0) == trustedScript(id) }
        if !isShared, let trusted = trustedScript(id), let address = InheritanceBeacon.address(trusted)?.lowercased(),
           let own = InheritanceBeacon.own(try await plain([address])[address] ?? [], seal: seal.bytes) {
            back.append(Back(coins: own, isWhole: true) { coins, home, _ in try InheritanceBeacon.take(coins, trusted: trusted, seal: seal, backupKey: backupKey, to: Self.script(home)) })
        }
        back += try await readData(root, .trusted(id)).compactMap { Self.plainBack($0.place, $0.coins) }
        if let address = InheritanceMarker.address(seal.bytes)?.lowercased() {
            let coins = (try await plain([address])[address] ?? []).filter { $0.amount == InheritanceMarker.amount(id) }
            if !Self.isEmpty(coins) { back.append(Back(coins: Array(coins.prefix(20))) { coins, home, _ in try InheritanceMarker.take(coins, seal: seal, backupKey: backupKey, to: Self.script(home)) }) }
        }
        return back
    }
    private func fundOnChain(_ number: Int) async throws -> [Back] {
        guard let root = CovenantKeys.root(), let fund = InheritanceData.fund(root: root, number) else { throw WaitingPeriodManager.Failure.signedOut }
        return Self.plainBack(fund, try await plain([fund.address.lowercased()])[fund.address.lowercased()] ?? []).map { [$0] } ?? []
    }
    private func setupOnChain(_ setup: Int) async throws -> [Back] {
        guard let root = CovenantKeys.root() else { throw WaitingPeriodManager.Failure.signedOut }
        return try await readData(root, .reset(setup)).compactMap { Self.plainBack($0.place, $0.coins) }
    }

    /// Off the list, with what of them is still on chain on its way back.
    private func letGo(_ gone: [InheritanceID], setups: [Int]) {
        for id in gone {
            saved.vaults.removeAll { $0 == id.raw }
            // its Trusted Address is kept until it's all back: it takes it
            if !saved.owedVaults.contains(id.raw) { saved.owedVaults.append(id.raw) }
            if !saved.owedFunds.contains(id.place) { saved.owedFunds.append(id.place) }
            held[id] = nil
            if let contract = contract(id) { saved.gone = (saved.gone ?? []) + days(id).compactMap { address(contract, $0) } }
            saved.days["\(id.raw)"] = nil
            saved.holding?["\(id.raw)"] = nil
            saved.emptySince?["\(id.raw)"] = nil
            saved.markerSeen?.removeAll { $0 == id.raw }
            let now = Date().timeIntervalSince1970
            saved.goneAt = (saved.goneAt ?? [:]).filter { now - $0.value < 86_400 }.merging(["\(id.raw)": now]) { $1 }
        }
        for setup in setups {
            saved.tried["\(setup)"] = saved.setups["\(setup)"]
            saved.setups["\(setup)"] = nil
            if !saved.owedSetups.contains(setup) { saved.owedSetups.append(setup) }
            let fund = InheritanceData.resetFunds + setup
            if !saved.owedFunds.contains(fund) { saved.owedFunds.append(fund) }
            saved.generation = min(max(saved.generation, setup + 1), InheritanceData.generations - 1)
            needsBackup = false
        }
        save()
    }

    /// Deleted, or reset, on another phone with the same words: nothing of its backup is left, only these words can have taken that back,
    /// and it holds nothing. It leaves the list here too, where it was offered to be backed up again (2026-12-17). Seen twice, a minute
    /// apart beside the rest of its setup, an hour when the whole setup is gone, and never one being made.
    private func forgetDeleted() async {
        guard let owner = account, let root = CovenantKeys.root(), hasSetup else { return }
        func isSettled(_ name: String, after wait: TimeInterval) -> Bool {
            let since = deletedSince[name] ?? Date()
            deletedSince[name] = since
            return Date().timeIntervalSince(since) >= wait
        }
        for setup in Set(vaults.map(\.generation) + saved.setups.keys.compactMap { Int($0) }).sorted() {
            let mine = vaults.filter { $0.generation == setup }
            guard !mine.contains(where: { saved.unfinished["\($0.raw)"] != nil || Date().timeIntervalSince(sentAt["\($0.raw)"] ?? .distantPast) < 900 }),
                  Date().timeIntervalSince(sentAt["reset\(setup)"] ?? .distantPast) >= 900,
                  let reset = try? await readData(root, .reset(setup)), owner == account else { continue }
            let isSetupThere = reset.contains { !$0.coins.isEmpty }
            var without: [InheritanceID] = []
            for id in mine {
                guard let backup = try? await readBackup(id), owner == account else { return }
                // its own coins at the beacon: anybody can send others there
                let beacon = InheritanceBeacon.missing(backup.beacon, seal: backup.seal.bytes).count
                // only one whose marker this phone has seen on chain: one just made, its backup still on its way, reads empty too
                // (audit 2026-12-17-2 #9)
                if saved.markerSeen?.contains(id.raw) == true, backup.marker.isEmpty, backup.data.allSatisfy({ $0.coins.isEmpty }),
                   beacon * InheritanceBeacon.each >= InheritanceBeacon.amounts(backup.seal.bytes).count {
                    without.append(id)
                } else { deletedSince["\(id.raw)"] = nil }
            }
            if isSetupThere {
                deletedSince["s\(setup)"] = nil
                for id in without where isSettled("\(id.raw)", after: 50) {
                    guard (try? await confirmEmpty(id)) != nil, owner == account else { continue }
                    AppLog.log("[Inheritance] one deleted on another phone left the list")
                    letGo([id], setups: [])
                }
            } else if without.count == mine.count, isSettled("s\(setup)", after: 3_600) {
                for id in mine { guard (try? await confirmEmpty(id)) != nil, owner == account else { return } }
                AppLog.log("[Inheritance] setup %d was reset on another phone", setup)
                letGo(mine, setups: [setup])
            }
        }
    }

    private func returns(headline: LocalizedStringKey, note: String, owner: String, vaults gone: [InheritanceID], setups: [Int]) async throws -> VaultPlan {
        var back: [Back] = []
        for id in gone { back += try await onChain(id) + fundOnChain(id.place) }
        for setup in setups { back += try await fundOnChain(InheritanceData.resetFunds + setup) + setupOnChain(setup) }
        let score = await NodePoolService.shared.currentVirtualDaaScore()
        // a fresh quantum-protected address, always: the payer remembered is the Timed Vaults', and two vaults' coins back on one address
        // would tie them together (audit 2026-12-17)
        guard let home = await vaultManager.homeForReturns(payer: WalletManager.quantumIndexBase), owner == account else { throw Failure.noNode }
        var plan = VaultPlan(headline: headline, note: note,
                             to: .init(name: WalletManager.shared.ownAddressLabel(for: home) ?? AppLocalization.string("Fresh Quantum-Resistant Address"), address: home, icon: "wallet.pass.fill"))
        plan.from = [.init(name: AppLocalization.string("Vault Backup"), address: nil, icon: "lock.shield.fill")]
        plan.groups = [AppLocalization.string("Your vault backup back to you")]
        for item in back {
            let coins = item.coins.filter { !vaultManager.isSpentHere(WaitingPeriodManager.name($0)) }
            guard coins.count == item.coins.count || !item.isWhole, !Self.isEmpty(coins) else { continue }
            let transaction = try item.make(coins, home, score)
            plan.add(transaction, fee: WaitingPeriodManager.fee(of: transaction, coins: coins))
            plan.steps.append(vaultManager.step(0, transaction, owner: owner, leaves: false, quiet: true))
        }
        // once the first coin is on its way back: one that couldn't go forgets nothing
        plan.afterFirst = { [weak self] in
            guard let self, self.account == owner else { return }
            self.letGo(gone, setups: setups)
        }
        plan.onEnd = { [weak self] _ in
            self?.vaultManager.usedTakeOutAddress(home)
            self?.remind()
            return nil
        }
        return plan
    }

    /// Kaspa left on a temporary address: a try that ended before anything of it was kept, or K removed halfway (audit
    /// 2026-12-16 I7). Only what's been there an hour: a vault may be being made right now, here or on another phone. Every hour
    /// the ones of the setups in use and of tries; `all`, and the first time on this phone, every one there could be.
    /// True when there's one too new to take back.
    @discardableResult
    private func checkFunds(all: Bool = false) async -> Bool {
        guard let owner = account, let root = CovenantKeys.root() else { return false }
        guard all || Date().timeIntervalSince(fundsCheckedAt ?? .distantPast) > 3_600 else { return false }
        let isWide = all || saved.fundsLooked != true
        var numbers = Set(saved.unfinished.keys.compactMap { Int($0) }.map { InheritanceID(raw: $0).place })
        if isWide {
            numbers = Set(0..<InheritanceData.resetFunds + InheritanceData.generations)
        } else {
            for setup in Set(Array(saved.setups.keys) + Array(saved.tried.keys)).compactMap({ Int($0) }) {
                numbers.formUnion(setup * InheritanceID.slots..<(setup + 1) * InheritanceID.slots)
                numbers.insert(InheritanceData.resetFunds + setup)
            }
        }
        let wanted = numbers
        let numberOf = await Task.detached(priority: .utility) {
            Dictionary(wanted.compactMap { number in InheritanceData.fund(root: root, number).map { ($0.address.lowercased(), number) } }, uniquingKeysWith: { first, _ in first })
        }.value
        guard owner == account, let held = try? await plain(Array(numberOf.keys)), owner == account else { return false }
        // a little is what a payment leaves over
        let some = held.filter { $0.value.reduce(UInt64(0)) { $0.addingSaturated($1.amount) } > 25_000_000 }
        var isYoung = false
        if !some.isEmpty {
            guard let score = await NodePoolService.shared.currentVirtualDaaScore(), score > 36_000, owner == account else { return false }
            for (address, coins) in some {
                guard let number = numberOf[address], !saved.owedFunds.contains(number) else { continue }
                guard coins.allSatisfy({ $0.blockDaaScore < score - 36_000 }) else { isYoung = true; continue }
                saved.owedFunds.append(number)
                save()
            }
        }
        fundsCheckedAt = Date()
        // one that's still young is looked for again
        if isWide, !isYoung, saved.fundsLooked != true { saved.fundsLooked = true; save() }
        return isYoung
    }

    /// What a delete, a reset or a given-up vault couldn't finish, until none of it is left on chain: the vaults, then the
    /// temporary address, then the setup.
    private func settleReturns() async {
        guard let owner = account, let root = CovenantKeys.root() else { return }
        vaultManager.load()
        var home: String?
        func send(_ all: [Back]) async {
            let score = await NodePoolService.shared.currentVirtualDaaScore()
            for item in all {
                // an action began meanwhile: what it just paid in isn't left over
                guard !vaultManager.isActing else { return }
                let coins = item.coins.filter { !vaultManager.isSpentHere(WaitingPeriodManager.name($0)) }
                guard coins.count == item.coins.count || !item.isWhole, !Self.isEmpty(coins) else { continue }
                if home == nil { home = await vaultManager.homeForReturns(payer: WalletManager.quantumIndexBase) }
                guard owner == account, let home, let transaction = try? item.make(coins, home, score) else { continue }
                do { _ = try await vaultManager.step(0, transaction, owner: owner, leaves: false, quiet: true).send() } catch {
                    AppLog.log("[Inheritance] coin not given back: %@", error.localizedDescription)
                }
                guard owner == account else { return }
            }
        }
        for raw in saved.owedVaults {
            let id = InheritanceID(raw: raw)
            // half of what tells the one it's left to can't be taken back alone (a backup that stopped there): what was to pay
            // for the other half is still on the temporary address
            if let backup = try? await readBackup(id), let halves = try? Self.beaconPayments(backup), halves.count == 1,
               let fund = InheritanceData.fund(root: root, id.place), let script = KaspaAddress.scriptPublicKey(from: fund.address),
               let coins = try? await plain([fund.address.lowercased()])[fund.address.lowercased()], owner == account,
               let transaction = try? halves[0].transaction(from: fund, script: script, utxos: coins.filter { !vaultManager.isSpentHere(WaitingPeriodManager.name($0)) }) {
                _ = try? await vaultManager.step(0, transaction, owner: owner, leaves: false, quiet: true).send()
                guard owner == account else { return }
                continue
            }
            guard let all = try? await onChain(id), owner == account else { continue }
            if all.isEmpty {
                saved.owedVaults.removeAll { $0 == raw }
                saved.trusted["\(raw)"] = nil
                contracts[id] = nil
                save()
            } else {
                await send(all)
                // two vaults' coins never on one address
                if saved.owedVaults.count > 1, owner == account, let used = home { vaultManager.usedTakeOutAddress(used); home = nil }
            }
            guard owner == account else { return }
        }
        func isDone(_ setup: Int) -> Bool { !(saved.owedVaults + saved.unfinished.keys.compactMap { Int($0) }).contains { InheritanceID(raw: $0).generation == setup } }
        for number in saved.owedFunds where !(saved.owedVaults + saved.unfinished.keys.compactMap { Int($0) }).contains(where: { InheritanceID(raw: $0).place == number }) {
            guard let all = try? await fundOnChain(number), owner == account else { continue }
            if all.isEmpty {
                if let fund = InheritanceData.fund(root: root, number), await vaultManager.isFundingComing(to: fund.address) { continue }
                guard owner == account else { return }
                saved.owedFunds.removeAll { $0 == number }
                save()
            } else { await send(all) }
            guard owner == account else { return }
        }
        for setup in saved.owedSetups where isDone(setup) {
            // another phone finished one with the same words and Reset Address: the coins that say it are its backup too, and this
            // setup is one with a vault in it (audit 2026-12-31). No answer: nothing is taken back, and it's asked again
            if let reset = saved.tried["\(setup)"] {
                guard let hasOther = try? await hasAnotherVault(setup), owner == account else { continue }
                if hasOther {
                    saved.owedSetups.removeAll { $0 == setup }
                    saved.setups["\(setup)"] = reset
                    saved.tried["\(setup)"] = nil
                    saved.generation = max(saved.generation, setup)
                    save()
                    AppLog.log("[Inheritance] setup %d has a vault made on another phone, kept", setup)
                    _ = try? await restore()
                    guard owner == account else { return }
                    continue
                }
            }
            guard let all = try? await setupOnChain(setup), owner == account else { continue }
            if all.isEmpty {
                saved.owedSetups.removeAll { $0 == setup }
                saved.tried["\(setup)"] = nil
                save()
            } else { await send(all) }
            guard owner == account else { return }
        }
    }

    /// Whether a setup holds a vault this phone didn't make: a marker at one of its places, with that vault's own coins there, scrambled
    /// with these words (anyone it's left to can send a marker).
    private func hasAnotherVault(_ setup: Int) async throws -> Bool {
        guard let root = CovenantKeys.root(), let reset = resetScript(setup) else { return false }
        var slotOf: [String: Int] = [:]
        for slot in 0..<InheritanceID.slots {
            if let seal = InheritanceSeal(root: root, place: setup * InheritanceID.slots + slot, reset: reset), let address = InheritanceMarker.address(seal.bytes) { slotOf[address.lowercased()] = slot }
        }
        let own = Set(saved.owedVaults + saved.unfinished.keys.compactMap { Int($0) } + (saved.goneAt ?? [:]).keys.compactMap { Int($0) })
        let named = try await plain(Array(slotOf.keys)).flatMap { address, coins in
            slotOf[address].map { InheritanceMarker.ids(coins, generation: setup, slot: $0, most: 16) } ?? []
        }.filter { !own.contains($0.raw) }
        for id in named {
            let data = try await readData(root, .trusted(id))
            // all of it: one nobody can finish or read would bring a setup the owner reset back, every time
            if said(data, root, .trusted(id)) != nil { return true }
        }
        return false
    }

    /// Everything of the backup that isn't on chain: the Reset Address's part, then each vault's, every one paid from an address of
    /// its own. Without what was only just sent.
    private func missingParts() async throws -> [(id: InheritanceID?, name: String, fund: Int, sends: [VaultPayment])] {
        guard let root = CovenantKeys.root(), hasSetup else { throw WaitingPeriodManager.Failure.signedOut }
        func isRecent(_ name: String) -> Bool { Date().timeIntervalSince(sentAt[name] ?? .distantPast) < 600 }
        let mine = vaults
        var parts: [(id: InheritanceID?, name: String, fund: Int, sends: [VaultPayment])] = []
        // an older setup's too, while a vault of it is on the list
        for setup in Set(mine.map(\.generation) + [generation]).sorted() {
            guard let reset = resetScript(setup), !isRecent("reset\(setup)"), !mine.contains(where: { $0.generation == setup && isRecent("\($0.raw)") }) else { continue }
            parts.append((nil, "reset\(setup)", InheritanceData.resetFunds + setup, try Self.missing(try await readData(root, .reset(setup)), reset, root, .reset(setup))))
        }
        for id in mine where !isRecent("\(id.raw)") { parts.append((id, "\(id.raw)", id.place, try Self.payments(try await readBackup(id), root))) }
        return parts.filter { !$0.sends.isEmpty }
    }

    /// Whether the account's words would bring everything back: looked at every hour, said once it's been missing a while.
    private func checkBackup() async {
        guard let owner = account, hasSetup, Date().timeIntervalSince(backupCheckedAt ?? .distantPast) > 3_600, let missing = try? await missingParts(), owner == account else { return }
        if let first = missing.first {
            let since = missingSince ?? Date()
            missingSince = since
            // the next part's, with what its transactions and the one that pays for them can take
            missingSompi = first.sends.reduce(UInt64(25_000_000)) { $0.addingSaturated($1.sompi).addingSaturated(1_000_000) }
            needsBackup = Date().timeIntervalSince(since) > 60
        } else {
            missingSince = nil
            needsBackup = false
            backupCheckedAt = Date()
        }
    }

    /// What's missing of the backup, sent again: one part at a time, each with a payment and an address of its own, so nothing on
    /// chain puts two vaults together. The card stays until there's no more.
    func planRepair(payerIndex: Int) async throws -> VaultPlan {
        load()
        vaultManager.load()
        guard let owner = account, let root = CovenantKeys.root() else { throw WaitingPeriodManager.Failure.signedOut }
        let part = try await missingParts().first
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
        let name = part?.id.map { String(format: AppLocalization.string("%@: Vault Backup"), InheritanceText.title($0)) } ?? AppLocalization.string("Vault Backup")
        var plan = VaultPlan(headline: "Back Up Again", note: "", to: .init(name: name, address: nil, icon: "lock.shield.fill"))
        plan.groups = [AppLocalization.string("Payment for the backup"), AppLocalization.string("Backup coins")]
        plan.isChained = true
        plan.leavesYou = true
        if let part {
            guard let fund = InheritanceData.fund(root: root, part.fund) else { throw WaitingPeriodManager.Failure.signedOut }
            try await vaultManager.pay(part.sends, from: fund, into: &plan, payerIndex: payerIndex, owner: owner)
        }
        plan.onEnd = { [weak self] allSent in
            guard allSent, let self, self.account == owner else { return nil }
            if let part { self.sentAt[part.name] = Date(); self.save() }
            self.needsBackup = false
            // and whatever else is missing
            self.backupCheckedAt = nil
            return nil
        }
        return plan
    }

    // MARK: Restoring: the account's words and the UTXO set alone

    /// Scan for Past Vaults (owner, 2026-12-16): this account's, and any left to it, now. Throws when no node answered.
    func scanForPast() async throws -> VaultScanResult {
        load()
        guard let owner = account else { throw WaitingPeriodManager.Failure.signedOut }
        _ = try await restore()
        let found = !vaults.isEmpty || hasSetup
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
        hasLooked = true
        await refreshLeft(look: true)
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
        tellReady()
        let isFundYoung = await checkFunds(all: true)
        let isSetupYoung = await noteBrokenSetups()
        guard owner == account else { throw WaitingPeriodManager.Failure.signedOut }
        let isOwed = !saved.owedFunds.isEmpty || !saved.owedSetups.isEmpty || !saved.owedVaults.isEmpty
        if found || isOwed { Task { await run() } }
        if found || !left.isEmpty { return .found }
        return isOwed || !saved.unfinished.isEmpty ? .returning : isFundYoung || isSetupYoung ? .recentDay : .nothing
    }

    /// What's left of a first vault that was never finished (K removed halfway): Reset Address coins that don't read as a whole, a
    /// day old or more, with no vault known under them. They come back (audit 2026-12-16 R7). Only when asked to scan.
    /// True when there's one too new to take back.
    private func noteBrokenSetups() async -> Bool {
        guard let owner = account, let root = CovenantKeys.root() else { return false }
        var isYoung = false
        let setupOf = await Task.detached(priority: .utility) {
            Dictionary((0..<InheritanceData.generations).flatMap { setup in InheritanceData.places(root: root, .reset(setup)).map { ($0.address.lowercased(), setup) } },
                       uniquingKeysWith: { first, _ in first })
        }.value
        guard let held = try? await plain(Array(setupOf.keys)), !held.isEmpty,
              let score = await NodePoolService.shared.currentVirtualDaaScore(), score > 864_000 else { return false }
        for setup in Set(held.keys.compactMap { setupOf[$0] }).sorted() {
            // again by itself: one answer of one node, for the whole of it
            guard let data = try? await readData(root, .reset(setup)), owner == account else { return isYoung }
            let coins = data.flatMap { $0.coins }.filter { InheritanceData.isInRange($0.amount) }
            // most of it there: a vault whose backup lost a piece, never one that wasn't finished. Left alone (audit 2026-12-16, third look)
            guard data.filter({ !$0.coins.isEmpty }).count * 2 <= data.count else { continue }
            guard !coins.isEmpty, said(data, root, .reset(setup)) == nil else { continue }
            let hasVault = (saved.vaults + saved.owedVaults + saved.unfinished.keys.compactMap { Int($0) }).contains { InheritanceID(raw: $0).generation == setup }
            guard !hasVault, saved.setups["\(setup)"] == nil, saved.tried["\(setup)"] == nil, !saved.owedSetups.contains(setup) else { continue }
            guard coins.allSatisfy({ $0.blockDaaScore < score - 864_000 }) else { isYoung = true; continue }
            saved.owedSetups.append(setup)
            save()
        }
        return isYoung
    }

    /// Every setup whose Reset Address is all there, each of its vaults by the coins at its place, that vault's Trusted Address, and
    /// where its Kaspa is. What isn't on this phone is put on the list, beside what is: vaults made on another phone with the
    /// same words too (audit 2026-12-16 I2). True when there was any.
    func restore() async throws -> Bool {
        load()
        guard let owner = account, let root = CovenantKeys.root() else { throw WaitingPeriodManager.Failure.signedOut }
        let mine = saved.setups
        var setupOf: [String: Int] = [:]
        // one being made or given back here isn't one to find
        for setup in 0..<InheritanceData.generations where mine["\(setup)"] == nil && saved.tried["\(setup)"] == nil && !saved.owedSetups.contains(setup) {
            if let place = InheritanceData.place(InheritanceData.key(root: root, .reset(setup), coin: 0)) { setupOf[place.address.lowercased()] = setup }
        }
        let there = try await plain(Array(setupOf.keys)).compactMap { setupOf[$0.key] }.sorted()
        if !there.isEmpty { AppLog.log("[Inheritance] restore: setups with coins %@", there.map(String.init).joined(separator: ",")) }
        var resets: [Int: Data] = [:]
        for (setup, reset) in mine { if let setup = Int(setup), let reset = Data(hexString: reset) { resets[setup] = reset } }
        for setup in there {
            let data = try await readData(root, .reset(setup))
            guard let reset = said(data, root, .reset(setup)) else {
                AppLog.log("[Inheritance] restore: setup %d has %d of %d coins, unread", setup, data.filter { !$0.coins.isEmpty }.count, InheritanceData.coins)
                continue
            }
            resets[setup] = reset
        }
        func isKnown(_ id: InheritanceID) -> Bool {
            let name = "\(id.raw)"
            if let at = saved.goneAt?[name], Date().timeIntervalSince1970 - at < 86_400 { return true }
            return saved.vaults.contains(id.raw) || saved.owedVaults.contains(id.raw) || saved.unfinished[name] != nil
        }
        var trusted: [InheritanceID: Data] = [:]
        for (setup, reset) in resets {
            var places: [String: Int] = [:]
            for slot in 0..<InheritanceID.slots {
                if let seal = InheritanceSeal(root: root, place: setup * InheritanceID.slots + slot, reset: reset), let address = InheritanceMarker.address(seal.bytes) { places[address.lowercased()] = slot }
            }
            // anyone it's left to can send a coin there too: only one whose Trusted Address is there, scrambled with these words. All
            // of them: two phones may have made one each in the same place
            let named = try await plain(Array(places.keys)).flatMap { address, coins in
                places[address].map { InheritanceMarker.ids(coins, generation: setup, slot: $0, most: 16) } ?? []
            }.filter { !isKnown($0) }
            guard owner == account else { return false }
            let asked = named.map { (id: $0, places: InheritanceData.places(root: root, .trusted($0))) }
            let held = try await plain(asked.flatMap { $0.places.map { $0.address.lowercased() } })
            for item in asked {
                let data: [DataCoin] = item.places.map { ($0, held[$0.address.lowercased()] ?? []) }
                guard let script = said(data, root, .trusted(item.id)) else {
                    AppLog.log("[Inheritance] restore: place %d has %d of %d coins, unread", item.id.place, data.filter { !$0.coins.isEmpty }.count, InheritanceData.coins)
                    continue
                }
                trusted[item.id] = script
            }
            guard owner == account else { return false }
        }
        // as it is now: another look, or a vault made, may have come first
        let found = trusted.filter { !isKnown($0.key) }
        // one before the setup in use, with nothing in it, is one that was reset
        let fresh = resets.filter { setup, _ in
            saved.setups["\(setup)"] == nil && saved.tried["\(setup)"] == nil && !saved.owedSetups.contains(setup)
                && (setup >= saved.generation || found.contains { $0.key.generation == setup })
        }
        guard !fresh.isEmpty || !found.isEmpty else { return false }
        AppLog.log("[Inheritance] restore: %d vaults", found.count)
        for (setup, reset) in fresh { saved.setups["\(setup)"] = reset.hexString }
        saved.generation = max(fresh.keys.max() ?? 0, saved.generation)
        for (id, script) in found {
            saved.trusted["\(id.raw)"] = script.hexString
            saved.vaults.append(id.raw)
            if !saved.used.contains(id.place) { saved.used.append(id.place) }
        }
        save()
        if !found.isEmpty { await refresh(all: true) }
        return true
    }

    // MARK: Reminders

    nonisolated static let reminderPrefix = "inheritance-"
    nonisolated static func reminderPrefix(_ wallet: String) -> String {
        reminderPrefix + SHA256.hash(data: Data(wallet.lowercased().utf8)).prefix(4).map { String(format: "%02x", $0) }.joined() + "-"
    }
    static let threadId = "inheritance"

    /// Three months (with a limit of six or more; owner, 2026-12-30), a month, a week and a day before a vault ends, and the day it does; for one left to someone here, the day it ends. The
    /// nearest few: iOS keeps 64 for all of K. They stay through Log Out: forgetting to check in is what this is about.
    func remind() {
        guard let account else { return }
        // not known yet: an empty list says nothing
        guard !saved.vaults.isEmpty || !saved.left.isEmpty || hasLooked else { return }
        struct Reminder { let id: String; let at: Date; let title: String; let body: String }
        var all: [Reminder] = []
        var others: [Reminder] = []
        // not read yet, or no node answered: theirs stay as they are (audit 2026-12-16 I11)
        var unread: [String] = []
        for id in vaults {
            guard let now = held[id] else { unread.append("\(id.raw)-"); continue }
            guard let main = endDay(id), !id.clock.isOver(main), let sompi = now[main] else { continue }
            func add(_ day: Int, _ sompi: UInt64, _ name: String) {
                let amount = WaitingPeriodText.amount(sompi)
                for before in [90, 30, 7, 1] where before < id.limitDays && (before < 90 || id.limitDays >= 180) {
                    all.append(.init(id: "\(id.raw)-\(name)\(before)", at: id.clock.date(day - before), title: AppLocalization.string("Check In to Your Inheritance Vault"),
                                     body: String(format: AppLocalization.string("%1$@ goes to your Trusted Address after %2$@ unless you check in."), amount, InheritanceText.day(day, id.clock))))
                }
                all.append(.init(id: "\(id.raw)-\(name)0", at: id.clock.date(day), title: AppLocalization.string("Your Inheritance Vault Has Ended"),
                                 body: String(format: AppLocalization.string("%@ can go to your Trusted Address now. Open K to check in and keep it."), amount)))
            }
            add(main, sompi, "")
            // a smaller part that ends first (sent to an old address, or left by a check-in) has its own, unless it's next to nothing,
            // which anyone could leave there (audit 2026-12-16 R2)
            if let first = now.filter({ $0.key < main && !id.clock.isOver($0.key) && $0.value > 100_000_000 }).min(by: { $0.key < $1.key }) { add(first.key, first.value, "sooner-") }
        }
        for left in saved.left {
            let name = "claim-" + String(left.id.suffix(24))
            guard leftHeld[left.id] != nil else { unread.append(name); continue }
            guard let day = standing(left)?.day else { continue }
            others.append(.init(id: name, at: left.vault.clock.claimable(day).addingTimeInterval(left.vault.clock == .days ? 3_600 : 10), title: AppLocalization.string("An Inheritance May Be Ready"),
                             body: AppLocalization.string("Open K to see whether it can be claimed.")))
        }
        let isOn = AppSettings.load().notificationsEnabled
        // theirs never push out the owner's own: anyone can leave somebody vaults (audit 2026-12-17 I3)
        func nearest(_ some: [Reminder], _ most: Int) -> [Reminder] { Array(some.filter { $0.at > Date().addingTimeInterval(60) }.sorted { $0.at < $1.at }.prefix(most)) }
        let next = isOn ? nearest(all, 12) + nearest(others, 4) : []
        // it may come while another account is signed in (audit 2026-12-17 I5)
        let name = WalletManager.shared.savedAccounts.count > 1 ? WalletManager.shared.currentWallet?.alias : nil
        let signature = ([name ?? ""] + next.map { "\($0.id)@\(Int($0.at.timeIntervalSince1970))\($0.body)" } + (isOn ? unread : [])).joined(separator: "|")
        guard signature != remindedFor else { return }
        remindedFor = signature
        let prefix = Self.reminderPrefix(account)
        let kept = isOn ? unread.map { prefix + $0 } : []
        let sound = AppSettings.load().incomingNotificationSoundEnabled
        let requests = next.map { reminder -> UNNotificationRequest in
            let content = UNMutableNotificationContent()
            content.title = reminder.title
            if let name { content.subtitle = name }
            content.body = reminder.body
            content.sound = sound ? .default : nil
            content.threadIdentifier = Self.threadId
            return UNNotificationRequest(identifier: prefix + reminder.id, content: NotificationPrivacy.inApp(content),
                                         trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(60, reminder.at.timeIntervalSinceNow), repeats: false))
        }
        UNUserNotificationCenter.current().getPendingNotificationRequests { pending in
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: pending.map(\.identifier).filter { id in id.hasPrefix(prefix) && !kept.contains { id.hasPrefix($0) } })
            for request in requests { center.add(request) }
        }
    }
}

/// A limit and a date, in the app's language.
enum InheritanceText {
    /// "1 Year, 6 Months".
    static func length(months: Int) -> String {
        if months == InheritanceID.testDay { return WaitingPeriodText.heading(86_400) }
        if months == InheritanceID.testMinutes { return WaitingPeriodText.heading(300) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = AppLocalization.locale
        let formatter = DateComponentsFormatter()
        formatter.calendar = calendar
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.year, .month]
        let text = formatter.string(from: DateComponents(year: months / 12, month: months % 12)) ?? ""
        return AppLocalization.locale.identifier.hasPrefix("en") ? text.capitalized : text
    }
    static func title(_ id: InheritanceID) -> String { length(months: id.months) }

    /// Who an address is, as this account knows them, else the address cut in the middle.
    @MainActor
    static func who(_ address: String) -> String {
        WalletManager.shared.ownAddressLabel(for: address)
            ?? ContactsManager.shared.getContact(byAddress: address).map { ContactsManager.shared.displayName(for: $0) }
            ?? "\(address.prefix(16))…\(address.suffix(6))"
    }

    /// The moment a day begins for the contract, which is when it ends (00:00 UTC), by this phone's clock: the evening before
    /// in America (audit 2026-12-16 I5).
    static func day(_ day: Int, _ clock: InheritanceClock) -> String {
        guard clock == .days else { return moment(clock.date(day)) }
        return clock.date(day).formatted(.dateTime.year().month(.abbreviated).day().hour().minute().locale(AppLocalization.locale))
    }
    static func moment(_ date: Date) -> String { date.formatted(.dateTime.month(.abbreviated).day().hour().minute().locale(AppLocalization.locale)) }

    /// Why there's nothing to check in: it has its whole limit, until the day changes.
    static func nextCheckIn(_ clock: InheritanceClock) -> String {
        String(format: AppLocalization.string("This vault already has its full limit. You can check in from %@."), moment(clock.claimable(clock.now() + 1)))
    }

    /// "1 year, 5 months"; nil once it's over.
    static func left(until day: Int, _ clock: InheritanceClock, now: Date = Date()) -> String? { span(now, clock.date(day), clock) }
    /// How long until the network has it over; nil once it does.
    static func wait(_ day: Int, _ clock: InheritanceClock, now: Date = Date()) -> String? {
        clock.isOver(day) ? nil : span(now, clock.claimable(day), .minutes)
    }
    private static func span(_ now: Date, _ date: Date, _ clock: InheritanceClock) -> String? {
        guard date > now else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = AppLocalization.locale
        let formatter = DateComponentsFormatter()
        formatter.calendar = calendar
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 2
        formatter.allowedUnits = date.timeIntervalSince(now) > 60 * 86_400 ? [.year, .month] : date.timeIntervalSince(now) > 86_400 ? [.month, .day] : clock == .days ? [.hour] : date.timeIntervalSince(now) > 3_600 ? [.hour, .minute] : [.minute, .second]
        return formatter.string(from: now, to: date)
    }
}
