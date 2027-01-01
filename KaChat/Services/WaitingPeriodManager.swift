import Combine
import CryptoKit
import Foundation
import P256K
import SwiftUI
import UIKit
import UserNotifications

/// This account's waiting periods (Wallet > Covenants): what each holds, and the sends on hold. Each is a chain of
/// addresses, one for every spend, and its Kaspa moves along it (`WaitingPeriod`). Everything comes back from the words:
/// the addresses are worked out from them, and a send's own transaction says who it's for.
@MainActor
final class WaitingPeriodManager: ObservableObject {
    static let shared = WaitingPeriodManager()

    /// A send, from the moment it's put on hold, and for good after that.
    struct Hold: Codable, Equatable, Identifiable {
        /// `escaped`: to the Trusted Address, for a lost Recovery Phrase (owner, 2026-12-15). `back`: into the vault again.
        enum End: String, Codable { case sent, cancelled, escaped, back }

        /// The transaction that put it on hold; the Kaspa is its first output.
        let txId: String
        let wait: Int
        /// Which vault, beside its wait; nil for one from before vaults had their own keys: only history.
        var vaultRaw: Int?
        var vault: VaultID? { vaultRaw.map { VaultID(raw: $0) } }
        /// The rule it was started from.
        let index: Int
        /// Where it vaults.
        let address: String
        /// Empty when only the node's coin is known: found with no history to say who it was for (owner, 2026-12-16). It can
        /// still be put back, cancelled or sent to the Trusted Address.
        var to: String
        /// What shows the contract who it's for (`WaitingPeriod.proof`), hex.
        var proof: String?
        var isKnown: Bool { !to.isEmpty }
        /// What they were called when it was started.
        var name: String?
        var sompi: UInt64
        let startedAt: Date
        /// When the network counts its wait from, once it's in a block.
        var score: UInt64?
        var end: End?
        var endTxId: String?
        var endedAt: Date?
        /// The network gave no answer: it may not be there.
        var isUnsure = false
        /// Cancelled or let through from here, until the chain says which one it was.
        var pending: End?
        var pendingAt: Date?
        /// The rule's coins it used: given back if it never lands.
        var spent: [String]?
        /// Started on this phone: the only ones K lets through by itself. Nil for one saved before 2026-12-17.
        var startedHere: Bool?
        var wasStartedHere: Bool { startedHere ?? (spent != nil) }
        /// A Put Back, Cancel or Escape was tried on it (audit 2026-12-20 M10): whatever the answer, K never lets it through by itself
        /// after that, so a refused or unanswered stop can't end with it sent to the person it was stopped from. Send It still sends it.
        var stopTriedAt: Date?
        var letsThroughBySelf: Bool { wasStartedHere && stopTriedAt == nil }
        /// Since when a node no longer has it: it has left, and it's being found out where to (2026-12-17: it still offered Cancel).
        var goneAt: Date?
        /// Its warning was given, or isn't news (a vault found again): one that left before anyone saw it is told once.
        var warned: Bool?
        /// A stranger's coin at a hold address, never a withdrawal (audit 2026-12-21 M2): listed so Put Back or Send to Safe Address can
        /// take it, with no red dot, banner or alarm, and it holds up no delete or reset.
        var stray: Bool?
        var id: String { txId }

        /// What became of it, as far as is known.
        var outcome: End? { end ?? pending }

        /// By the clock: what's shown. The network's own count decides.
        var leavesAt: Date { startedAt.addingTimeInterval(TimeInterval(wait)) }
    }

    /// The vaults, shortest wait first: one list (owner, 2026-12-16; Open and Closed for a day before).
    @Published private(set) var vaults: [VaultID] = []
    /// Deleted for good here: their marker slots are used last, and the ones whose marker isn't back yet (`settleReturns`).
    private var deleted: Set<Int> = []
    private var owedMarkers: Set<Int> = []
    /// Setups with no vault left whose coins aren't all back, and those waiting for their Safe Address to be emptied.
    private var owedSetups: Set<Int> = []
    private var safeFirst: Set<Int> = []
    /// Found by their marker coins, their sends not read from the history yet: how far along they are isn't certain.
    private var unread: Set<Int> = []
    /// What each holds, on hold left out; nil until read.
    @Published private(set) var balances: [VaultID: UInt64] = [:]
    @Published private(set) var holds: [Hold] = []
    /// What the Safe Addresses hold, kept across launches: after a sweep the vault reads 0, and where it went has to show
    /// (audit 2026-12-17).
    @Published private(set) var onSafe: UInt64 = 0
    private var isSafeRead = false
    /// Timed Vaults is on screen: the Kaspa Is on Hold banner has nothing to add, and covered its Back button.
    @Published var isListShown = false
    /// Saved holds this build couldn't read, written back unchanged on every save (audit 2026-12-10-3 M1).
    private var unreadableHolds: [Data] = []
    /// Being cancelled or pushed through.
    @Published private(set) var busy: Set<String> = []
    /// Marker coins sent or moved and not yet seen on chain, by vault: never twice (owner, 2026-12-15).
    /// Kept through a relaunch (`keepSentAt`), so coins still on their way aren't paid for again (audit 2026-12-17-2).
    private var markerSentAt: [VaultID: Date] = [:] { didSet { keepSentAt() } }
    /// Part of the backup (a marker or a data coin) isn't on chain: the account's words alone wouldn't bring every vault back.
    /// Never paid for by itself (owner, 2026-12-15: nothing leaves an address without its Review): Back Up Again asks.
    @Published private(set) var needsBackup = false
    /// None of a setup's data coins is on chain any more: reset on another phone, or spent by someone with the words. Nothing is
    /// paid for again; it says to reset here too (audit 2026-12-16 VA-3).
    @Published private(set) var isBackupGone = false
    private var missingMarkers: Set<VaultID> = []
    /// Data coins sent and not yet seen, by setup and coin.
    private var dataSentAt: [Int: Date] = [:] { didSet { keepSentAt() } }
    /// What each setup's backup looked like last time. `since`: when a piece was first seen missing, as a moment is only the
    /// network catching up.
    private struct BackupLook {
        var at = Date()
        var since: Date?
        var isGone = false
        /// Sent a moment ago and not seen yet.
        var isSettling = false
        var isSure: Bool { since.map { at.timeIntervalSince($0) > 60 } ?? false }
    }
    private var backupLooks: [Int: BackupLook] = [:]
    /// Setups begun and not finished, since when: what went out is found again, or comes back (audit 2026-12-16 VA-4).
    private var unfinished: [String: Double] = [:]
    /// Of `owedSetups`, the ones never finished: their notice says so.
    private var stopped: Set<Int> = []
    /// The setup's screen is up: an unfinished one isn't taken back under it.
    var isSettingUp = false
    private var isLookingThrough = false
    /// What the Safe Addresses of vaults of an earlier setup hold: only their own card can send it on (audit 2026-12-16 VR-7).
    @Published private(set) var retiredSafe: [VaultID: UInt64] = [:]
    /// Marker coins that read as vaults and weren't, and when that was seen: a stranger's.
    private var notVaults: [Int: Date] = [:]
    /// The account's vault read back from its data coins, at most every few minutes while there's none on this phone.
    private var restoreLook = VaultLook()
    /// Whether this account's vaults have been looked for on chain: until then an empty list may only be unfound.
    @Published private(set) var hasLooked = false
    /// Being settled, marked or saved: one pass at a time, or two would pay for the same coin.
    private var isSettling = false
    private var isMarking = false
    /// An action's Review was swiped and its transactions are going out: nothing else touches its coins meanwhile.
    private(set) var isActing = false
    /// Coins at a hold address that didn't come from the vault: a stranger's, never a withdrawal.
    private var notHolds: Set<String> = []
    private var originRead: Set<String> = []
    /// Put Backs and moves made here: what they left at an older address walks on to the current one with no bell row.
    private var ownWalks: Set<String> = []
    /// The last histories read, by vault, for drawing at once.
    private var histories: [VaultID: [VaultMove]] = [:]

    private var account: String?
    /// Worked out once, off the main thread: a chain is a thousand addresses.
    private var chains: [VaultID: [WaitingPeriod]] = [:]
    /// Each vault's own and hold scripts (`isOwn`).
    private var ownScripts: [VaultID: Set<Data>] = [:]
    private var chainTasks: [VaultID: Task<[WaitingPeriod], Never>] = [:]
    /// The first rule of each vault whose key hasn't been shown: where Kaspa is added.
    /// How far along each vault's chain is (the rule Kaspa goes to now). Past the last rule once that one has spent.
    @Published private var current: [String: Int] = [:]
    /// The rules' coins as last seen ("txid:index" and the rule they're under), and those spent from here: one gone any
    /// other way was spent by someone else with the words.
    private var seenCoins: [String: String] = [:]
    /// Every address Kaspa was ever put on, for histories (`OwnCovenants`).
    private var ruleAddresses: Set<String> = [] { didSet { OwnCovenants.setRules(ruleAddresses) } }
    private var spentHere: Set<String> = []
    /// When coins were moved on from here: still listed minutes later, they weren't.
    private var movedAt: [String: Date] = [:]
    /// Coins spent by someone else, kept until the spend is found ("vault:index:txid:n", since when), and rules still to be
    /// read ("vault:index"). A thief's send must never go unseen because one read was early or failed (audit 2026-12-04 H4).
    private var lookUp: [String: Date] = [:]
    /// When each was last asked about, so one that can't be answered isn't asked on every beat (audit 2026-12-16 BAT-5).
    private var lookUpTriedAt: [String: Date] = [:]
    /// Holds whose coin a node's answer didn't have, by txid, and since when: `settleByNode` closes one for good only once a read
    /// minutes later says the same (audit 2026-12-17-2).
    private var absentSince: [String: Date] = [:]
    /// The last address `discover` read for each vault: it goes on from there.
    private var discovered: [VaultID: Int] = [:]
    private var followedAt: [VaultID: Date] = [:]
    /// When each vault's Kaspa was last said to be moving from elsewhere (`warnMoving`).
    private var movingToldAt: [VaultID: Date] = [:]
    /// When the transaction that started a hold was last looked for.
    private var startReadAt: [String: Date] = [:]
    /// When a vault that reads as empty was last looked through, all 1,000 addresses.
    private var lookedThroughAt: [VaultID: Date] = [:]
    private var fundsCheckedAt: Date?
    /// How long a fee waits, as a node last said it (`networkRate`).
    private var market: (scale: Double, at: Date)?
    /// Vaults whose whole backup has been seen on chain: the only ones that take Kaspa in (2026-12-17).
    private var backedUp: Set<Int> = []
    private var reminded: Set<String> = []
    private var runningFor: String?
    /// When `run` last began (`isDueOnBeat`).
    private var lastRunAt: Date?
    /// When the vault's record was last looked for, by account, and last tried on chain.
    private var loop: Task<Void, Never>?

    static func holdsKey(_ wallet: String) -> String { "kachat_vault_holds_v6_\(wallet.lowercased())" }
    /// The vaults, the deleted ones, and what's still to be done for them (`Saved`).
    static func vaultsKey(_ wallet: String) -> String { "kachat_vaults_v6_\(wallet.lowercased())" }
    static func onSafeKey(_ wallet: String) -> String { "kachat_vault_safe_v6_\(wallet.lowercased())" }
    static func coinsKey(_ wallet: String) -> String { "kachat_vault_coins_v6_\(wallet.lowercased())" }
    static func currentKey(_ wallet: String) -> String { "kachat_vault_current_v6_\(wallet.lowercased())" }
    /// Kept across the 2026-12-21 and 2026-12-31 contracts: every send still refuses the addresses of vaults deleted before.
    static func addressesKey(_ wallet: String) -> String { "kachat_vault_addresses_v4_\(wallet.lowercased())" }
    static func lookUpKey(_ wallet: String) -> String { "kachat_vault_lookup_v6_\(wallet.lowercased())" }
    static func sentAtKey(_ wallet: String) -> String { "kachat_vault_sent_v6_\(wallet.lowercased())" }
    /// The old contracts' addresses are in `goneAddresses` (audit 2026-12-21 L-Vaults).
    static func retiredKey(_ wallet: String) -> String { "kachat_vault_v5_retired_\(wallet.lowercased())" }
    /// From contracts K doesn't have any more: removed, never read.
    private static func oldKeys(_ wallet: String) -> [String] {
        ["kachat_waiting_waits_", "kachat_waiting_looked_v2_", "kachat_waiting_coins_", "kachat_waiting_current_", "kachat_waiting_lookup_",
         "kachat_vault_closed_", "kachat_waiting_holds_", "kachat_vaults_v1_", "kachat_vaults_v2_", "kachat_vault_coins_v2_", "kachat_vault_current_v2_",
         "kachat_waiting_addresses_", "kachat_vault_lookup_v2_", "kachat_vault_coins_v1_", "kachat_vault_current_v1_", "kachat_vault_lookup_v1_",
         // the contracts before Put Back could go straight to the vault's address now (2026-12-21); the deleted vaults' addresses stay refused
         "kachat_vault_holds_v4_", "kachat_vaults_v4_", "kachat_vault_safe_v4_", "kachat_vault_coins_v4_", "kachat_vault_current_v4_", "kachat_vault_lookup_v4_",
         "kachat_vault_sent_v4_", "kachat_vault_v4_retired_",
         // before an escape's fee depended on what moves (2026-12-31)
         "kachat_vault_holds_v5_", "kachat_vaults_v5_", "kachat_vault_safe_v5_", "kachat_vault_coins_v5_", "kachat_vault_current_v5_", "kachat_vault_lookup_v5_",
         "kachat_vault_sent_v5_"].map { $0 + wallet.lowercased() }
    }

    /// A payment to a temporary address that went out and isn't there yet.
    private struct Funding: Codable {
        /// Nil when the network gave no answer.
        var txId: String?
        let sompi: UInt64
        let at: Date
    }
    /// By temporary address, Inheritance Vaults' too (`pay`): a busy network can take minutes, and a try again must wait for the same
    /// payment, never make a second one (audit 2026-12-17 T-A).
    private var fundings: [String: Funding] = [:]
    /// Every address of a deleted vault that was ever handed out: nothing finds Kaspa sent there again (audit 2026-12-17 V3).
    private var goneAddresses: Set<String> = []

    private struct Saved: Codable {
        var open: [Int] = []
        /// From when a vault could be closed (2026-12-15): read into `open`, always empty since.
        var closed: [Int] = []
        var deleted: [Int] = []
        var owedMarkers: [Int] = []
        var owedSetups: [Int] = []
        var safeFirst: [Int] = []
        var unread: [Int] = []
        var unfinished: [String: Double] = [:]
        var stopped: [Int] = []
        var fundings: [String: Funding] = [:]
        var gone: [String] = []

        init(open: [Int], deleted: [Int], owedMarkers: [Int], owedSetups: [Int], safeFirst: [Int], unread: [Int], unfinished: [String: Double], stopped: [Int],
             fundings: [String: Funding], gone: [String]) {
            self.open = open
            self.deleted = deleted
            self.owedMarkers = owedMarkers
            self.owedSetups = owedSetups
            self.safeFirst = safeFirst
            self.unread = unread
            self.unfinished = unfinished
            self.stopped = stopped
            self.fundings = fundings
            self.gone = gone
        }

        /// Field by field: one a later or earlier K doesn't write never loses the list of vaults (audit 2026-12-16 VA-7).
        init(from decoder: Decoder) throws {
            let box = try decoder.container(keyedBy: CodingKeys.self)
            open = try box.decodeIfPresent([Int].self, forKey: .open) ?? []
            closed = try box.decodeIfPresent([Int].self, forKey: .closed) ?? []
            deleted = try box.decodeIfPresent([Int].self, forKey: .deleted) ?? []
            owedMarkers = try box.decodeIfPresent([Int].self, forKey: .owedMarkers) ?? []
            owedSetups = try box.decodeIfPresent([Int].self, forKey: .owedSetups) ?? []
            safeFirst = try box.decodeIfPresent([Int].self, forKey: .safeFirst) ?? []
            unread = try box.decodeIfPresent([Int].self, forKey: .unread) ?? []
            unfinished = try box.decodeIfPresent([String: Double].self, forKey: .unfinished) ?? [:]
            stopped = try box.decodeIfPresent([Int].self, forKey: .stopped) ?? []
            fundings = try box.decodeIfPresent([String: Funding].self, forKey: .fundings) ?? [:]
            gone = try box.decodeIfPresent([String].self, forKey: .gone) ?? []
        }
    }

    /// The account left, or was deleted: nothing of it stays to be written back.
    func reset() {
        account = nil
        loop?.cancel()
        loop = nil
        clear()
    }

    private func clear() {
        chainTasks.values.forEach { $0.cancel() }
        chains = [:]
        ownScripts = [:]
        chainTasks = [:]
        balances = [:]
        onSafe = 0
        isSafeRead = false
        busy = []
        spentHere = []
        movedAt = [:]
        movingToldAt = [:]
        followedAt = [:]
        startReadAt = [:]
        reminded = []
        vaults = []
        deleted = []
        owedMarkers = []
        owedSetups = []
        safeFirst = []
        unread = []
        histories = [:]
        markerSentAt = [:]
        backupLooks = [:]
        dataSentAt = [:]
        needsBackup = false
        isBackupGone = false
        retiredSafe = [:]
        missingMarkers = []
        unfinished = [:]
        stopped = []
        fundings = [:]
        goneAddresses = []
        lookedThroughAt = [:]
        fundsCheckedAt = nil
        lastRunAt = nil
        market = nil
        backedUp = []
        notVaults = [:]
        lookUpTriedAt = [:]
        absentSince = [:]
        discovered = [:]
        // signed in again, it looks at once
        restoreLook = VaultLook()
        hasLooked = false
        isActing = false
        holds = []
        unreadableHolds = []
        seenCoins = [:]
        ruleAddresses = []
        lookUp = [:]
        current = [:]
    }

    /// This account's own, read again after a switch.
    func load() {
        let current = WalletManager.shared.currentWallet?.publicAddress
        guard current != account else { return }
        clear()
        account = current
        let defaults = UserDefaults.standard
        let blob = current.flatMap { defaults.data(forKey: Self.vaultsKey($0)) }
        let read = blob.flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        // one that can't be read is kept aside, never lost to the next save; the vaults are found again by their marker coins
        // (`checkBackup`, audit 2026-12-16 VA-7)
        if let current, let blob, read == nil { SavedList.setAside(blob, key: Self.vaultsKey(current)) }
        if let saved = read {
            vaults = Set(saved.open + saved.closed).map { VaultID(raw: $0) }.filter(\.isValid).sorted()
            deleted = Set(saved.deleted)
            owedMarkers = Set(saved.owedMarkers)
            owedSetups = Set(saved.owedSetups)
            safeFirst = Set(saved.safeFirst)
            unread = Set(saved.unread)
            unfinished = saved.unfinished
            stopped = Set(saved.stopped)
            fundings = saved.fundings
            goneAddresses = Set(saved.gone)
        }
        // entry by entry: one hold this build can't read no longer empties the list for the next save (audit 2026-12-10-3 M1)
        let savedHolds = current.flatMap { SavedList.load(Hold.self, key: Self.holdsKey($0)) }
        holds = savedHolds?.items ?? []
        unreadableHolds = savedHolds?.unreadable ?? []
        onSafe = current.flatMap { defaults.string(forKey: Self.onSafeKey($0)) }.flatMap(UInt64.init) ?? 0
        ruleAddresses = Set(current.flatMap { defaults.stringArray(forKey: Self.addressesKey($0)) } ?? [])
        seenCoins = current.flatMap { defaults.dictionary(forKey: Self.coinsKey($0)) as? [String: String] } ?? [:]
        self.current = current.flatMap { defaults.dictionary(forKey: Self.currentKey($0)) as? [String: Int] } ?? [:]
        lookUp = current.flatMap { defaults.dictionary(forKey: Self.lookUpKey($0)) as? [String: Date] } ?? [:]
        if let current, let sent = defaults.dictionary(forKey: Self.sentAtKey(current)) as? [String: Double] {
            let now = Date().timeIntervalSince1970
            var markers: [VaultID: Date] = [:]
            var data: [Int: Date] = [:]
            for (key, at) in sent where now - at < 86_400 {
                if key.hasPrefix("m"), let raw = Int(key.dropFirst()) {
                    markers[VaultID(raw: raw)] = Date(timeIntervalSince1970: at)
                } else if key.hasPrefix("d"), let index = Int(key.dropFirst()) {
                    data[index] = Date(timeIntervalSince1970: at)
                }
            }
            markerSentAt = markers
            dataSentAt = data
        }
        // a vault of earlier contracts: not read any more
        if let current {
            // and every send still refuses their deleted vaults' addresses and every address their vaults used, read before the old
            // record goes (audit 2026-12-21 L-Vaults)
            if !defaults.bool(forKey: Self.retiredKey(current)) {
                let old = ["kachat_vaults_v5_", "kachat_vaults_v4_"].compactMap { defaults.data(forKey: $0 + current.lowercased()) }
                if !old.isEmpty {
                    for record in old { goneAddresses.formUnion(((try? JSONDecoder().decode(Saved.self, from: record))?.gone ?? []).map { $0.lowercased() }) }
                    // nothing of the 2026-12-31 contracts has run here yet: every rule address kept is the old ones'
                    goneAddresses.formUnion(ruleAddresses)
                    defaults.set(true, forKey: Self.retiredKey(current))
                    save()
                } else {
                    Task { await self.retireOldRuleAddresses(owner: current) }
                }
            }
            // nor "Your send can leave now" for a withdrawal K has no contract for any more (audit 2026-12-31)
            for key in ["kachat_vault_holds_v5_", "kachat_vault_holds_v4_"] {
                guard let data = defaults.data(forKey: key + current.lowercased()) else { continue }
                for hold in SavedList.decodeEach(Hold.self, from: data)?.items ?? [] { forgetReminder(hold.txId) }
            }
            for key in Self.oldKeys(current) where defaults.object(forKey: key) != nil { defaults.removeObject(forKey: key) }
            if holds.contains(where: { $0.vault == nil && $0.outcome == nil }) {
                for hold in holds where hold.vault == nil && hold.outcome == nil { forgetReminder(hold.txId) }
                holds.removeAll { $0.vault == nil && $0.outcome == nil }
                save()
            }
        }
        spentHere = Set(holds.filter { $0.end == nil }.flatMap { $0.spent ?? [] })
    }

    /// An earlier build already dropped the old record: the rule addresses kept that none of this phone's vaults has are the
    /// old contracts' (audit 2026-12-21 L-Vaults). Their deleted vaults' list went with that record.
    private func retireOldRuleAddresses(owner: String) async {
        // what was kept before any await: a vault added from another phone meanwhile never has its addresses refused (review)
        let kept = ruleAddresses
        var own: Set<String> = []
        for vault in vaults {
            let rules = await chain(vault)
            // a chain that can't be worked out now: tried again at the next load, never a live vault's address refused
            guard owner == account, !rules.isEmpty else { return }
            for rule in rules { own.formUnion([rule.address, rule.holdAddress, rule.safeAddress].compactMap { $0?.lowercased() }) }
        }
        guard owner == account else { return }
        goneAddresses.formUnion(kept.subtracting(own))
        UserDefaults.standard.set(true, forKey: Self.retiredKey(owner))
        save()
    }

    private var all: [VaultID] { vaults }
    /// The setup in use (its Recovery Phrase and Trusted Address): 0 for the first, one more after every reset.
    var generation: Int { account.map { VaultRecovery.generation(account: $0) } ?? 0 }
    private func keys(_ generation: Int) -> VaultRecovery.Keys? { account.flatMap { VaultRecovery.setups(account: $0)[generation] } }
    /// Of a setup before the one in use: its Recovery Phrase was let go of, so only its Trusted Address is offered.
    func isRetired(_ vault: VaultID) -> Bool { vault.generation != generation }

    /// One vault's rules; empty without the words.
    private func chain(_ vault: VaultID) async -> [WaitingPeriod] {
        load()
        if let known = chains[vault] { return known }
        // a vault is made with the Recovery Phrase's public key (VaultRecovery): none, no vault
        guard let owner = account, let root = CovenantKeys.root(), vault.isValid, let keys = keys(vault.generation) else { return [] }
        let task = chainTasks[vault] ?? Task.detached(priority: .userInitiated) {
            WaitingPeriod.chain(root: root, vault: vault, recoveryKey: keys.recovery, safeKey: keys.safe, trusted: keys.trusted)
        }
        chainTasks[vault] = task
        let made = await task.value
        guard owner == account, !made.isEmpty else { return [] }
        chains[vault] = made
        chainTasks[vault] = nil
        // the push service can be told its addresses only now (audit 2026-12-16 BAT-3)
        if vaults.contains(vault) { Task { await PushNotificationManager.shared.updateWatchedAddresses() } }
        return made
    }

    /// Which of its addresses the vault is at now; Receive watches it, as another phone may move it on.
    func currentIndex(_ vault: VaultID) -> Int { min(current["\(vault.raw)"] ?? 0, WaitingPeriod.chainLength - 1) }

    /// The addresses a vault's chain has left, the one Kaspa goes to now included (owner, 2026-12-14): 0 once its last
    /// has sent something, which put that one's key on chain. Nothing more can go in then; what's there is swept.
    func addressesLeft(_ vault: VaultID) -> Int { max(0, WaitingPeriod.chainLength - (current["\(vault.raw)"] ?? 0)) }

    /// From this many left, the vault's card says it's nearly used up.
    static let fewAddressesLeft = 10

    private func advance(_ vault: VaultID, to index: Int) {
        guard index > currentIndex(vault) else { return }
        current["\(vault.raw)"] = index
        save()
        // the push service watches the vault's current rule (`vault_addresses`): it moved on
        Task { await PushNotificationManager.shared.updateWatchedAddresses() }
    }

    enum Deposit: Equatable {
        case address(String)
        case signedOut
        /// How far along the rule is couldn't be found out: no address is better than one whose key has been shown.
        case unreachable
        /// Every address of its chain has sent: the last one's key has been shown, and there's none after it.
        case usedUp
        /// Its backup isn't on chain, so the words alone wouldn't find what's put in (audit 2026-12-16 VA-14).
        case notBackedUp
        /// Paid for, and not all of it in a block yet: nothing goes in before it is (2026-12-17: a busy network left one out for an hour,
        /// and the vault couldn't be found after a reinstall).
        case backingUp
    }

    /// The address a vault is on now, for its history's card (owner, 2026-12-15): to look at, never handed out from here
    /// (`depositAddress` checks first). Nil while a vault found again hasn't had its sends read: it may be further along.
    func knownAddress(_ vault: VaultID) -> String? {
        guard Self.isFake || isPlaceKnown(vault), let rules = chains[vault], rules.indices.contains(currentIndex(vault)) else { return nil }
        return rules[currentIndex(vault)].address
    }

    func currentAddress(_ vault: VaultID) async -> String? {
        _ = await chain(vault)
        return knownAddress(vault)
    }

    /// Whether how far along a vault is can be told: its history read, or Kaspa on it, which sits on the address it's on. An empty
    /// one found again with no history could be anywhere on its chain: nothing is taken there until that's known.
    private func isPlaceKnown(_ vault: VaultID) -> Bool { !unread.contains(vault.raw) || (balances[vault] ?? 0) > 0 }

    /// Where Kaspa goes under the rule now: an address whose key nobody has seen.
    func depositAddress(_ vault: VaultID) async -> Deposit {
        load()
        guard let owner = account else { return .signedOut }
        // how far along it is: just after the words were typed in, or with another phone using it too
        for _ in 0..<60 where runningFor == owner { try? await Task.sleep(nanoseconds: 250_000_000) }
        followedAt[vault] = nil
        await run()
        let rules = await chain(vault)
        guard owner == account, !rules.isEmpty else { return .signedOut }
        // found again from its marker, its sends not read yet: an address whose key was shown is never handed out
        if !Self.isFake, !isPlaceKnown(vault) { return .unreachable }
        guard owner == account else { return .signedOut }
        // the last address's key is on chain and nothing follows it: never handed out again (owner, 2026-12-14)
        if addressesLeft(vault) == 0 { return .usedUp }
        // part of its backup seen missing: looked for again now, and nothing is put in until it's there
        // looked at again after a minute: another phone may have deleted it since (2026-12-17)
        func isFresh() -> Bool { Date().timeIntervalSince(backupLooks[vault.generation]?.at ?? .distantPast) < 60 }
        if !Self.isFake, isUnsafe(vault) || !backedUp.contains(vault.raw) || !isFresh() {
            // a look already under way (`run`'s) is waited for, not taken for none
            for _ in 0..<40 where isMarking { try? await Task.sleep(nanoseconds: 250_000_000) }
            guard owner == account else { return .signedOut }
            backupLooks[vault.generation]?.at = .distantPast
            await checkBackup()
            guard owner == account else { return .signedOut }
            // still missing, or nobody answered just now
            if isUnsafe(vault) || backupLooks[vault.generation]?.since != nil { return .notBackedUp }
            // no look could be had just now (no node answered): said so, never "on its way" (audit 2026-12-17-2)
            guard backedUp.contains(vault.raw), isFresh() else { return isFresh() ? .backingUp : .unreachable }
        }
        guard let address = rules[currentIndex(vault)].address else { return .signedOut }
        // known before anything goes there: its send is never just "Sent"
        if ruleAddresses.insert(address.lowercased()).inserted { save() }
        return .address(address)
    }

    private func isUnsafe(_ vault: VaultID) -> Bool {
        missingMarkers.contains(vault) || backupLooks[vault.generation].map { $0.isGone || $0.isSure } ?? false
    }

    /// The "just sent" graces, by account, a day at most. Never while an account is being left: `clear` runs before `account`
    /// changes, and would empty the one left.
    private func keepSentAt() {
        guard let account, account == WalletManager.shared.currentWallet?.publicAddress else { return }
        let now = Date()
        var all: [String: Double] = [:]
        for (vault, at) in markerSentAt where now.timeIntervalSince(at) < 86_400 { all["m\(vault.raw)"] = at.timeIntervalSince1970 }
        for (index, at) in dataSentAt where now.timeIntervalSince(at) < 86_400 { all["d\(index)"] = at.timeIntervalSince1970 }
        UserDefaults.standard.set(all, forKey: Self.sentAtKey(account))
    }

    private func save() {
        guard let account else { return }
        let defaults = UserDefaults.standard
        let saved = Saved(open: vaults.map(\.raw),
                          deleted: Array(deleted), owedMarkers: Array(owedMarkers), owedSetups: Array(owedSetups),
                          safeFirst: Array(safeFirst), unread: Array(unread), unfinished: unfinished, stopped: Array(stopped),
                          fundings: fundings, gone: Array(goneAddresses))
        if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: Self.vaultsKey(account)) }
        SavedList.save(holds, keeping: unreadableHolds, key: Self.holdsKey(account))
        defaults.set(seenCoins, forKey: Self.coinsKey(account))
        defaults.set(current, forKey: Self.currentKey(account))
        defaults.set(lookUp, forKey: Self.lookUpKey(account))
        defaults.set(Array(ruleAddresses), forKey: Self.addressesKey(account))
    }

    static func removeAllData(forWalletAddress address: String) {
        removeGeneration(forWalletAddress: address)
        if let data = UserDefaults.standard.data(forKey: holdsKey(address)), let holds = SavedList.decodeEach(Hold.self, from: data)?.items {
            let ids = holds.map { reminderId($0.txId) }
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
        for key in [vaultsKey(address), vaultsKey(address) + "_unreadable", holdsKey(address), holdsKey(address) + "_unreadable", coinsKey(address), onSafeKey(address), currentKey(address), lookUpKey(address),
                    addressesKey(address), sentAtKey(address), retiredKey(address)] + oldKeys(address) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// The ones still waiting, the next to leave first.
    var waiting: [Hold] { holds.filter { $0.outcome == nil && $0.goneAt == nil && $0.stray != true }.sorted { $0.leavesAt < $1.leavesAt } }
    /// Strangers' coins at hold addresses (`Hold.stray`): shown with the withdrawals on the vault's screen only.
    var strays: [Hold] { holds.filter { $0.outcome == nil && $0.goneAt == nil && $0.stray == true } }
    /// Left, and not known yet where to.
    var left: [Hold] { holds.filter { $0.outcome == nil && $0.goneAt != nil && $0.stray != true }.sorted { $0.leavesAt < $1.leavesAt } }
    var past: [Hold] { holds.filter { $0.outcome != nil }.sorted { ($0.endedAt ?? $0.startedAt) > ($1.endedAt ?? $1.startedAt) } }

    /// The Vault (owner, 2026-12-14; Waiting Period was Coming Soon and nobody used it): on testnet first, while it's
    /// tested there; mainnet stays Coming Soon until the owner says so.
    static var isComingSoon: Bool { AppSettings.activeNetwork == .mainnet }

    /// Someone who tried one before still has Kaspa in it, or may have: it's shown to them, to send or take out.
    var hasKaspaUnderRules: Bool { !waiting.isEmpty || vaults.contains { balances[$0] != 0 } }

    /// Everything under a rule, on hold or not, and on the Safe Addresses.
    var totalSompi: UInt64 {
        balances.values.reduce(onSafe) { $0.addingSaturated($1) }.addingSaturated(waiting.reduce(UInt64(0)) { $0.addingSaturated($1.sompi) })
    }

    // MARK: What a vault holds (audit 2026-12-16 VA-1, VA-2)

    /// Anyone can send specks to an address that's been on chain, and no transaction can move them: up to this much on an address
    /// is nothing.
    nonisolated static let speckSompi: UInt64 = 5_000_000
    /// The least that's believed to be a withdrawal K didn't start.
    static let leastHoldSompi: UInt64 = 10_000_000

    /// A node's coins at addresses of K's own contracts. One bound to a covenant id is as good as any there: the contracts don't ask
    /// for one, and whoever has the words can bind it, which would hide it from everything here (audit 2026-12-16 V4).
    private func ownCoins(_ addresses: [String]) async throws -> [UTXO] {
        Self.unbound(try await ChatService.shared.nodeAnsweredUtxos(addresses))
    }
    /// Without mined coins too young to spend: one would stop the whole transaction (audit 2026-12-17 V9).
    private func ripe(_ coins: [UTXO]) async -> [UTXO] {
        guard coins.contains(where: \.isCoinbase) else { return coins }
        return KasiaTransactionBuilder.spendableForBuild(coins, virtualDaaScore: await NodePoolService.shared.currentVirtualDaaScore())
    }
    private static func unbound(_ coins: [UTXO]) -> [UTXO] {
        coins.map { coin in
            var coin = coin
            coin.covenantId = nil
            return coin
        }
    }

    private struct Contents {
        /// On the vault's own addresses, on hold, and on its Safe Addresses, specks left out.
        var held: UInt64 = 0
        var onHold: UInt64 = 0
        var onSafe: UInt64 = 0
        /// The furthest rule any of it points to.
        var last = 0
        /// What each address has, lowercased.
        var at: [String: UInt64] = [:]
        var isEmpty: Bool { held == 0 && onHold == 0 && onSafe == 0 }
    }

    /// What a node has at the first `count` rules of a vault. Throws when none answered.
    private func contents(of rules: [WaitingPeriod], count: Int = .max) async throws -> Contents {
        enum Kind { case own, hold, safe }
        var found = Contents()
        let end = min(count, rules.count)
        // a stranger's coin at a hold address is no withdrawal: it never holds up a delete or reset (audit 2026-12-21 M2)
        let strays = notHolds.union(holds.filter { $0.stray == true }.map(\.txId))
        for start in stride(from: 0, to: end, by: 100) {
            var placeOf: [String: (kind: Kind, index: Int)] = [:]
            for rule in rules[start..<min(start + 100, end)] {
                if let address = rule.address { placeOf[address.lowercased()] = (.own, rule.index) }
                if let address = rule.holdAddress { placeOf[address.lowercased()] = (.hold, rule.index) }
                if let address = rule.safeAddress { placeOf[address.lowercased()] = (.safe, rule.index) }
            }
            let asked = Array(placeOf.keys)
            for (address, coins) in UTXOsByAddress.group(try await ownCoins(asked), asked: asked) {
                guard let place = placeOf[address], !coins.isEmpty else { continue }
                // on hold from a rule, or on its Safe Address: the vault had gone past it
                found.last = max(found.last, place.kind == .own ? place.index : min(place.index + 1, rules.count - 1))
                // a withdrawal is always its transaction's first output; a coin under 0.01 KAS is left out of every spend, so it
                // holds nothing up either
                let real = coins.filter {
                    place.kind == .hold ? $0.outpoint.index == 0 && $0.amount >= Self.leastHoldSompi && !strays.contains($0.outpoint.transactionId.lowercased())
                                        : $0.amount >= 1_000_000
                }
                guard Self.isWorthMoving(real) else { continue }
                let sum = real.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
                found.at[address] = sum
                switch place.kind {
                case .own: found.held = found.held.addingSaturated(sum)
                case .hold: found.onHold = found.onHold.addingSaturated(sum)
                case .safe: found.onSafe = found.onSafe.addingSaturated(sum)
                }
            }
        }
        return found
    }

    /// A withdrawal of it hasn't ended, or was started, cancelled or sent a moment ago: a node may not show where it went yet. One
    /// whose end nobody can tell (no history left) holds nothing up for more than a day.
    private func isLeaving(_ vault: VaultID) -> Bool {
        holds.contains { hold in
            // a stray holds nothing up, unless a Put Back or Send to Safe Address of it is on its way (review)
            guard hold.vault == vault, hold.end == nil, hold.stray != true || hold.pending != nil else { return false }
            if Date().timeIntervalSince(hold.pendingAt ?? hold.startedAt) < 60 { return true }
            return hold.pending == nil && hold.leavesAt.timeIntervalSinceNow > -86_400
        }
    }

    /// All 1,000 of a vault's addresses, holds and Safe Addresses as a node has them, and K goes on from the furthest of them: another
    /// phone may be further along, and finding Kaspa never depends on a history (audit 2026-12-16 VR-5).
    @discardableResult
    private func lookThrough(_ vault: VaultID, owner: String, count: Int = .max) async throws -> Contents {
        let rules = await chain(vault)
        guard owner == account, !rules.isEmpty else { throw Failure.signedOut }
        guard var found = try? await contents(of: rules, count: count) else { throw ActionFailure.noNode }
        guard owner == account else { throw Failure.signedOut }
        let isFurther = found.last > currentIndex(vault)
        if isFurther { advance(vault, to: found.last) }
        // what's on hold there is put on the list, to be cancelled or sent back
        if isFurther || (found.onHold > 0 && !waiting.contains { $0.vault == vault }) {
            // nothing is moved along meanwhile: it would be on its way and missing from what's being worked out
            isLookingThrough = true
            defer { isLookingThrough = false }
            let straysBefore = strays.count
            await refresh()
            // what that found to be a stranger's no longer counts as on hold (audit 2026-12-21 M2)
            if found.onHold > 0, strays.count != straysBefore, owner == account, let again = try? await contents(of: rules, count: count) { found = again }
        }
        guard owner == account else { throw Failure.signedOut }
        return found
    }

    /// Nothing in a vault, on its way out of it, or on its Safe Addresses, as a node has it now: what a delete or a reset needs.
    /// `whole`: all 1,000 of its addresses, as another phone may be further along.
    private func checkEmpty(_ vault: VaultID, owner: String, whole: Bool) async throws {
        let now = try await lookThrough(vault, owner: owner, count: whole ? .max : currentIndex(vault) + 6)
        guard now.held == 0, now.onHold == 0, !isLeaving(vault) else { throw ActionFailure.holdsKaspa }
        guard now.onSafe == 0 else { throw ActionFailure.safeHoldsKaspa }
        guard try await !isExpected(at: { isOwn($0, of: vault) }) else { throw ActionFailure.expected }
        guard owner == account else { throw Failure.signedOut }
        // it held some the last time, and this node says it doesn't: where it went is found first, as the node may be behind
        if (balances[vault] ?? 0) > Self.speckSompi { await refresh() }
        guard owner == account else { throw Failure.signedOut }
        guard (balances[vault] ?? 0) <= Self.speckSompi else { throw ActionFailure.holdsKaspa }
        guard !isMissingKaspa(vault) else { throw ActionFailure.notSeenLeaving }
    }

    /// Vault Addresses (owner, 2026-12-16): all 1,000 of them, in order, and where a vault is on them. Never through here to put
    /// Kaspa in: that's `depositAddress`.
    func addressLines(of vault: VaultID) async -> [VaultAddressLine] {
        let rules = await chain(vault)
        let now = isPlaceKnown(vault) ? currentIndex(vault) : nil
        let isUsedUp = addressesLeft(vault) == 0
        return rules.compactMap { rule in
            guard let address = rule.address?.lowercased() else { return nil }
            return .init(address: address, title: "#\(rule.index + 1)",
                         state: now.map { rule.index < $0 || isUsedUp ? .used : rule.index == $0 ? .current : .unused })
        }
    }

    /// What each holds, with what's on hold and on its Safe Addresses, as a node has it now. Anything found is the vault's again:
    /// K goes on from the furthest, and what's on one already used moves along.
    func addressBalances(of vault: VaultID) async throws -> (lines: [VaultAddressLine], at: [String: UInt64]) {
        load()
        guard let owner = account else { throw Failure.signedOut }
        let found = try await lookThrough(vault, owner: owner)
        var lines: [VaultAddressLine] = []
        for rule in await chain(vault) {
            for (address, state) in [(rule.holdAddress, VaultAddressLine.State.onHold), (rule.safeAddress, .safe)] {
                if let address = address?.lowercased(), found.at[address] != nil { lines.append(.init(address: address, title: "#\(rule.index + 1)", state: state)) }
            }
        }
        guard owner == account else { throw Failure.signedOut }
        Task { await refresh() }
        return (lines, found.at)
    }

    private func checkSetupEmpty(_ setup: Int, owner: String, whole: Bool) async throws {
        for vault in all where vault.generation == setup {
            do { try await checkEmpty(vault, owner: owner, whole: whole) } catch let failure as ActionFailure {
                switch failure {
                case .holdsKaspa, .safeHoldsKaspa: throw ActionFailure.notEmpty
                default: throw failure
                }
            }
        }
    }

    /// A vault off this phone for good: its marker coin is owed back, and the last of its setup takes the setup with it
    /// (its Recovery Phrase, Trusted Address and data coins) unless its Safe Address still holds Kaspa.
    private func forgetVault(_ vault: VaultID, isLast: Bool, safeHolds: UInt64) {
        // Receive, its Safe Addresses: whoever still has one is told it's gone
        for rule in (chains[vault] ?? []).prefix(currentIndex(vault) + 2) {
            goneAddresses.formUnion([rule.address, rule.holdAddress, rule.safeAddress].compactMap { $0?.lowercased() })
        }
        vaults.removeAll { $0 == vault }
        // a stranger's coin it was offered to take in stays where the stranger put it (audit 2026-12-21 M2)
        holds.removeAll { $0.vault == vault && $0.stray == true && $0.end == nil }
        balances[vault] = nil
        retiredSafe[vault] = nil
        chains[vault] = nil
        ownScripts[vault] = nil
        histories[vault] = nil
        current["\(vault.raw)"] = nil
        lookUp = lookUp.filter { !$0.key.hasPrefix("\(vault.raw):") }
        seenCoins = seenCoins.filter { !$0.value.hasPrefix("\(vault.raw):") }
        unread.remove(vault.raw)
        missingMarkers.remove(vault)
        deleted.insert(vault.raw)
        owedMarkers.insert(vault.raw)
        if isLast {
            if safeHolds > 0 { safeFirst.insert(vault.generation) } else { release(vault.generation) }
        }
        save()
    }

    // MARK: Safe Addresses (owner, 2026-12-16: a new one for every withdrawal, all from the one Recovery Phrase)

    private struct SafeCoins {
        let place: WaitingPeriod.Place
        let address: String
        let coins: [UTXO]
    }

    /// Every Safe Address of a setup that can hold Kaspa, with its coins, largest first: one for each address its vaults have
    /// been on and a few past them. `only`: one vault's. Throws when no node answered.
    private func safeCoins(_ setup: Int, only: VaultID? = nil) async throws -> [SafeCoins] {
        guard let owner = account, keys(setup) != nil else { throw Failure.signedOut }
        var placeOf: [String: WaitingPeriod.Place] = [:]
        var order: [String] = []
        func add(_ address: String?, _ place: WaitingPeriod.Place) {
            guard let address = address?.lowercased(), placeOf.updateValue(place, forKey: address) == nil else { return }
            order.append(address)
        }
        for vault in all where vault.generation == setup && (only == nil || vault == only) {
            let rules = await chain(vault)
            guard owner == account, !rules.isEmpty else { throw Failure.signedOut }
            for rule in rules.prefix(currentIndex(vault) + 6) { add(rule.safeAddress, .init(vault: vault, index: rule.index)) }
        }
        var held: [String: [UTXO]] = [:]
        for start in stride(from: 0, to: order.count, by: 100) {
            let asked = Array(order[start..<min(start + 100, order.count)])
            let read = try await ownCoins(asked)
            guard owner == account else { throw Failure.signedOut }
            for (address, coins) in UTXOsByAddress.group(read, asked: asked) {
                held[address.lowercased()] = coins.filter { $0.isPlainSpendable && $0.amount >= 1_000_000 && !isSpentHere(Self.name($0)) }
            }
        }
        return order.compactMap { address in
            guard let place = placeOf[address], let coins = held[address], Self.isWorthMoving(coins) else { return nil }
            return SafeCoins(place: place, address: address, coins: coins.sorted { $0.amount > $1.amount })
        }
    }

    private static func sum(_ places: [SafeCoins]) -> UInt64 {
        places.flatMap(\.coins).reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
    }

    /// What a setup's Safe Addresses hold; nil when no node answered.
    private func safeHeld(_ setup: Int) async -> UInt64? {
        guard keys(setup) != nil else { return 0 }
        return (try? await safeCoins(setup)).map(Self.sum)
    }

    /// The Safe Addresses holding Kaspa, for Timed Vault Details. Nil when no node answered.
    func safeHoldings() async -> [(address: String, sompi: UInt64)]? {
        load()
        guard let owner = account, keys(generation) != nil else { return [] }
        guard let places = try? await safeCoins(generation) else { return nil }
        let total = Self.sum(places)
        if owner == account, total != onSafe {
            onSafe = total
            UserDefaults.standard.set(String(total), forKey: Self.onSafeKey(owner))
        }
        return places.map { ($0.address, Self.sum([$0])) }
    }

    /// A setup let go of: its keys go from this phone and its coins come back (`settleReturns`). The
    /// next vault begins another setup, with new addresses and streams: nothing links the two.
    private func release(_ setup: Int) {
        guard let owner = account else { return }
        owedSetups.insert(setup)
        safeFirst.remove(setup)
        owedMarkers = owedMarkers.filter { VaultID(raw: $0).generation != setup }
        VaultRecovery.forget(account: owner, generation: setup)
        if setup == generation {
            VaultRecovery.setGeneration(setup + 1, account: owner)
            needsBackup = false
            isBackupGone = false
            dataSentAt = [:]
            // let go of only once it's empty, and with its keys gone nothing reads it again
            onSafe = 0
            UserDefaults.standard.removeObject(forKey: Self.onSafeKey(owner))
        }
        backupLooks[setup] = nil
        save()
    }

    // MARK: Starting a send

    enum Failure: LocalizedError {
        case signedOut
        case gone
        /// A withdrawal to the vault itself (owner, 2026-12-16): it would wait, pay two fees and land on an address whose key
        /// has been shown.
        case ownAddress
        /// An Inheritance Vault's address has an end date of its own (owner, 2026-12-16): it could pass before the wait does.
        case inheritance
        /// An address of a vault deleted for good.
        case deletedVault

        var errorDescription: String? {
            switch self {
            case .deletedVault: return AppLocalization.string("This address belongs to a vault you deleted. Kaspa sent there can't be found again.")
            case .inheritance: return AppLocalization.string("A Timed Vault can't send to an Inheritance Vault, because that address could end before the wait is over. Take the Kaspa out first, then add it there.")
            case .ownAddress: return AppLocalization.string("That's one of this vault's own addresses. Pick an address outside it.")
            case .signedOut: return AppLocalization.string("Sign in again to do this.")
            case .gone: return AppLocalization.string("It has already left, or come back.")
            }
        }
    }

    /// Spent from here, as far as is known.
    func isSpentHere(_ name: String) -> Bool {
        guard spentHere.contains(name) else { return false }
        return movedAt[name].map { Date().timeIntervalSince($0) < 180 } ?? true
    }

    nonisolated static func name(_ coin: UTXO) -> String { "\(coin.outpoint.transactionId.lowercased()):\(coin.outpoint.index)" }

    #if DEBUG
    /// Debug builds launched with `KACHAT_FAKE_WAITING=1`: 100 KAS that isn't there under every rule, to see the screens.
    /// Nothing is sent to the network.
    static let isFake = ProcessInfo.processInfo.environment["KACHAT_FAKE_WAITING"] == "1"
    #else
    static let isFake = false
    #endif

    /// The rule to spend from and its coins, without those just spent or the specks anyone can send there. Kaspa is under
    /// one rule at a time but for a moment after a spend; then the one holding the most.
    private func source(_ vault: VaultID) async throws -> (rule: WaitingPeriod, coins: [UTXO], isAll: Bool)? {
        let rules = await chain(vault)
        guard !rules.isEmpty else { throw Failure.signedOut }
        if Self.isFake {
            let rule = rules[currentIndex(vault)]
            return (rule, [UTXO(address: rule.address ?? "", outpoint: .init(transactionId: String(repeating: "ab", count: 32), index: 0), amount: 10_000_000_000,
                                scriptPublicKey: rule.lockingScript, blockDaaScore: 1, isCoinbase: false)], true)
        }
        var byAddress: [String: WaitingPeriod] = [:]
        // keyed lowercased, as `UTXOsByAddress.group` names them (audit 2026-12-10-6 MO7)
        for rule in rules.prefix(currentIndex(vault) + 2) { if let address = rule.address { byAddress[address.lowercased()] = rule } }
        // only the backup server answered: say so, never "not enough" (audit 2026-12-08-2 L21), told by the read itself
        // (2026-12-08-5 L26)
        let read = await ripe(try await ownCoins(Array(byAddress.keys)))
        let coins = ChatService.shared.unreservedUtxos(read)
            .filter { $0.amount >= 1_000_000 && $0.isPlainSpendable && !isSpentHere(Self.name($0)) }
        // by the address each was read for: the node pool can leave a coin's own address empty (audit 2026-12-10-6 MO7)
        let groups = UTXOsByAddress.group(coins, asked: Array(byAddress.keys))
        let most = groups.max { a, b in a.value.reduce(UInt64(0)) { $0.addingSaturated($1.amount) } < b.value.reduce(UInt64(0)) { $0.addingSaturated($1.amount) } }
        return most.flatMap { group in byAddress[group.key].map { ($0, group.value, groups.count == 1) } }
    }

    /// Whether an address is this vault's own, used or not, or one its withdrawals wait at: nothing is sent from it to itself.
    /// Another vault's is fine. Read from what's made already (`source` makes it), so false before that.
    func isOwn(_ address: String, of vault: VaultID) -> Bool {
        guard let rules = chains[vault], let script = KaspaAddress.scriptPublicKey(from: address.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        if let known = ownScripts[vault] { return known.contains(script) }
        let made = Set(rules.flatMap { [$0.lockingScript, $0.holdScript] })
        ownScripts[vault] = made
        return made.contains(script)
    }

    /// Where a withdrawal can't go: refused before anything is built.
    private func checkRecipient(_ address: String, of vault: VaultID) throws {
        guard !isOwn(address, of: vault) else { throw Failure.ownAddress }
        guard !isGone(address) else { throw Failure.deletedVault }
        guard !InheritanceManager.shared.isVaultAddress(address) else { throw Failure.inheritance }
        // a deleted Inheritance Vault's address too (audit 2026-12-17-2)
        if let refusal = InheritanceManager.shared.refusal(address) { throw refusal }
    }

    /// Whether a withdrawal still on hold, or sent a moment ago, is for one of these places: a vault isn't deleted before it's in.
    /// Throws when no node answered.
    func isExpected(at isPlace: (String) -> Bool) async throws -> Bool {
        load()
        for hold in holds where hold.isKnown && isPlace(hold.to) {
            if let end = hold.end {
                // a node may not show it there yet
                if end == .sent, Date().timeIntervalSince(hold.endedAt ?? .distantPast) < 120 { return true }
                continue
            }
            if hold.leavesAt.timeIntervalSinceNow > -86_400 { return true }
            // long over, and where it went was never found out: only while it's still there
            if try await coin(of: hold) != nil { return true }
        }
        return false
    }

    /// The transaction a send would be, and what it pays the network. `amount` nil is everything one send can carry.
    func quote(_ vault: VaultID, amount: UInt64?, to address: String) async throws -> (amount: UInt64, fee: UInt64, feeRate: Double) {
        load()
        guard let root = CovenantKeys.root() else { throw Failure.signedOut }
        guard let source = try await source(vault) else { throw WaitingPeriod.Failure.notEnough }
        try checkRecipient(address, of: vault)
        let rate = await networkRate()
        let transaction = try source.rule.start(amount: amount, to: address, coins: source.coins, root: root, feeRate: rate)
        return (transaction.outputs[0].value, Self.fee(of: transaction, coins: source.coins), rate)
    }

    nonisolated static func fee(of transaction: KaspaRpcTransaction, coins: [UTXO]) -> UInt64 {
        let spent = Set(transaction.inputs.map { "\($0.previousOutpoint.transactionId.lowercased()):\($0.previousOutpoint.index)" })
        let total = coins.filter { spent.contains(name($0)) }.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        let paid = transaction.outputs.reduce(UInt64(0)) { $0.addingSaturated($1.value) }
        return total > paid ? total - paid : 0
    }

    /// Puts it on hold. Saved before it goes: whatever happens next, K knows where the Kaspa is.
    func start(_ vault: VaultID, amount: UInt64, to address: String, name: String?, expectedFee: UInt64?, feeRate: Double?) async throws -> Hold {
        load()
        guard let root = CovenantKeys.root(), let owner = account else { throw Failure.signedOut }
        guard let source = try await source(vault) else { throw WaitingPeriod.Failure.notEnough }
        try checkRecipient(address, of: vault)
        let rule = source.rule
        let coins = source.coins
        guard owner == account, let holdAddress = rule.holdAddress?.lowercased() else { throw Failure.signedOut }
        // the Review's own rate, so the same transaction
        var rate = feeRate ?? 0
        if feeRate == nil { rate = await networkRate() }
        guard owner == account else { throw Failure.signedOut }
        let transaction = try rule.start(amount: amount, to: address, coins: coins, root: root, feeRate: rate)
        // what the Review showed, or the Review again
        if let expectedFee, Self.fee(of: transaction, coins: coins) > expectedFee { throw SendFeeChangedError(feeSompi: Self.fee(of: transaction, coins: coins)) }
        let txId = KasiaTransactionBuilder.computeTransactionId(transaction).lowercased()
        let spent = transaction.inputs.map { "\($0.previousOutpoint.transactionId.lowercased()):\($0.previousOutpoint.index)" }
        // unsure until the node has answered: K closed in between can't tell
        var hold = Hold(txId: txId, wait: vault.wait, vaultRaw: vault.raw, index: rule.index, address: holdAddress, to: address.lowercased(), proof: WaitingPeriod.proof(of: transaction)?.hexString,
                        name: name, sompi: transaction.outputs[0].value, startedAt: Date(),
                        isUnsure: !Self.isFake, spent: spent, startedHere: true)
        holds.removeAll { $0.txId == txId }
        holds.append(hold)
        spentHere.formUnion(spent)
        if !Self.isFake { save() }
        if Self.isFake { return hold }
        // its key is about to be seen: nothing goes there any more, whatever becomes of this
        advance(vault, to: rule.index + 1)
        // before it goes, as in `submit`: its push can be here first, and it's this phone's own
        VaultSpends.note([txId] + spent)
        do {
            // never into a node's orphan pool, and an unknown outcome remembers its coins: Kaspa leaves here
            // (audit 2026-12-10-2 L7)
            _ = try await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false, escalateOrphan: false,
                                                                  marksUnknownOutcome: true)
        } catch let unknown as SendOutcomeUnknownError {
            throw unknown
        } catch {
            guard ChatService.shared.acceptedTransactionId(from: error) != nil else {
                if owner == account {
                    holds.removeAll { $0.txId == txId }
                    spentHere.subtract(spent)
                    // refused: its Kaspa stays where it is, so the vault does too. Moving on would only spend it to the next
                    // address with the same key (audit 2026-12-20). Kaspa that lands further on moves it up again (`refresh`).
                    if current["\(vault.raw)"] == rule.index + 1 {
                        current["\(vault.raw)"] = rule.index
                        Task { await PushNotificationManager.shared.updateWatchedAddresses() }
                    }
                    save()
                }
                throw error
            }
        }
        guard owner == account else { return hold }
        hold.isUnsure = false
        update(txId) { $0.isUnsure = false }
        if let held = balances[vault] {
            let left = Self.fee(of: transaction, coins: coins).addingSaturated(hold.sompi)
            balances[vault] = held > left ? held - left : 0
        }
        remind(about: hold)
        startLoop()
        return hold
    }

    private func update(_ txId: String, _ change: (inout Hold) -> Void) {
        guard let at = holds.firstIndex(where: { $0.txId == txId }) else { return }
        var hold = holds[at]
        change(&hold)
        guard hold != holds[at] else { return }
        holds[at] = hold
        save()
    }

    // MARK: Cancelling, and letting one through

    private func coin(of hold: Hold) async throws -> UTXO? {
        // no node answered: said so, never "it has already left" (audit 2026-12-08-3 L16, 2026-12-08-4 L13)
        let read = try await ownCoins([hold.address])
        return read.first { $0.outpoint.transactionId.lowercased() == hold.txId && $0.outpoint.index == 0 && $0.isPlainSpendable }
    }

    private func rule(of hold: Hold) async -> WaitingPeriod? {
        guard let vault = hold.vault else { return nil }
        let rules = await chain(vault)
        return rules.indices.contains(hold.index) ? rules[hold.index] : nil
    }

    /// This account has a Recovery Phrase and a Trusted Address for its vaults.
    var hasSetup: Bool { VaultRecovery.keys(account: account ?? WalletManager.shared.currentWallet?.publicAddress) != nil }

    /// One vault's Trusted Address: its setup's.
    func trustedAddress(of vault: VaultID?) -> String? {
        vault.flatMap { keys($0.generation) }.flatMap { KaspaAddress.address(fromScriptPublicKey: $0.trusted, hrp: KachatNamesService.addressPrefix) }
    }

    /// Where I Lost My Recovery Phrase takes everything (owner, 2026-12-15).
    var trustedAddress: String? {
        VaultRecovery.keys(account: account ?? WalletManager.shared.currentWallet?.publicAddress)
            .flatMap { KaspaAddress.address(fromScriptPublicKey: $0.trusted, hrp: KachatNamesService.addressPrefix) }
    }

    /// The addresses a withdrawal would be spent from (each vault's current rule and the one after it), for the push
    /// service's `vault_addresses`: a push the moment one is spent (kachat-indexer docs/VAULT_SPENT_PUSH.md).
    func pushAddresses() -> [String] {
        guard let owner = account ?? WalletManager.shared.currentWallet?.publicAddress, owner == account else { return [] }
        var addresses: [String] = []
        // the service takes so many: the ones with the most in them first
        for vault in vaults.sorted(by: { (balances[$0] ?? 0) > (balances[$1] ?? 0) }) {
            guard let rules = chains[vault], !rules.isEmpty else { continue }
            let at = currentIndex(vault)
            for rule in rules[at..<min(at + 2, rules.count)] { if let address = rule.address { addresses.append(address.lowercased()) } }
        }
        return Array(addresses.prefix(24))
    }

    /// `leaves`: the Kaspa goes out of the account (a send let through), so an unknown outcome
    /// remembers its coins. Never into a node's orphan pool (audit 2026-12-10-2 L7).
    func submit(_ transaction: KaspaRpcTransaction, leaves: Bool) async throws -> String {
        let txId = KasiaTransactionBuilder.computeTransactionId(transaction).lowercased()
        // before it goes: its push can be here first
        VaultSpends.note([txId] + transaction.inputs.map { "\($0.previousOutpoint.transactionId.lowercased()):\($0.previousOutpoint.index)" })
        do {
            _ = try await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false, escalateOrphan: false,
                                                                  marksUnknownOutcome: leaves)
        } catch {
            guard ChatService.shared.acceptedTransactionId(from: error) != nil else { throw error }
        }
        return txId
    }

    /// Taken by one node: over as far as this phone knows. The chain has the last word: another phone may have let it
    /// through at the same moment, or the node may drop it (audit 2026-12-04 H5).
    private func close(_ txId: String, _ end: Hold.End, _ endTxId: String) {
        update(txId) {
            $0.pending = end
            $0.pendingAt = Date()
            $0.endTxId = endTxId
            $0.isUnsure = false
        }
        forgetReminder(txId)
        NotificationCenter.default.post(name: .ownAddressActivity, object: nil)
    }

    /// What its accepted spend says.
    private func finish(_ txId: String, _ end: Hold.End, _ endTxId: String, at date: Date) {
        update(txId) {
            $0.end = end
            $0.endTxId = endTxId
            $0.endedAt = date
            $0.pending = nil
            $0.pendingAt = nil
            $0.isUnsure = false
            $0.spent = nil
        }
        forgetReminder(txId)
        // one this phone didn't start and never told of is said however long ago it left (owner, 2026-12-31)
        if end == .sent, let hold = holds.first(where: { $0.txId == txId }),
           Date().timeIntervalSince(date) < 24 * 60 * 60 || (!hold.wasStartedHere && hold.warned != true && VaultSpends.covers(date)) {
            let amount = "\(KaspaUnit.plain(hold.sompi)) \(KaspaUnit.symbol)"
            let title = AppLocalization.string(hold.wasStartedHere ? "Your send left" : "A send left your vault")
            let body = String(format: AppLocalization.string(hold.wasStartedHere ? "%1$@ is on its way to %2$@." : "%1$@ went to %2$@. It wasn't started on this phone."), amount, Self.title(of: hold))
            GlobalNotificationCenter.shared.record(id: "waiting-sent-\(txId)", source: .wallet, title: title, body: body,
                                                   timestamp: Int64(date.timeIntervalSince1970 * 1000), targetId: Covenants.bellTarget)
            // gone before this phone ever saw it on hold: told now (audit 2026-12-17 V1)
            if !hold.wasStartedHere, hold.warned != true { ring(title, body, id: "waiting-foreign-\(txId)") }
        }
        NotificationCenter.default.post(name: .ownAddressActivity, object: nil)
    }

    /// It never landed: its coins are under the rule again.
    private func drop(_ hold: Hold) {
        holds.removeAll { $0.txId == hold.txId }
        spentHere.subtract(hold.spent ?? [])
        forgetReminder(hold.txId)
        save()
    }

    private func forgetReminder(_ txId: String) {
        reminded.remove(txId)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.reminderId(txId)])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.reminderId(txId)])
    }

    /// The ones whose wait is over by the network's count.
    private func letThrough() async {
        guard !isActing, let owner = account else { return }
        // one nobody knows the recipient of can't leave: it's never due (audit 2026-12-16 BAT-7)
        // and one nobody started on this phone waits for its Send It: it could be a thief's (audit 2026-12-17 V1)
        // and one a stop was tried on waits for Send It too (audit 2026-12-20 M10)
        let due = waiting.filter { $0.letsThroughBySelf && $0.isKnown && $0.proof != nil && $0.leavesAt.timeIntervalSinceNow < 60 }
        guard !due.isEmpty, let score = await NodePoolService.shared.currentVirtualDaaScore() else { return }
        for hold in due {
            guard owner == account else { return }
            do { _ = try await send(hold, owner: owner, score: score) } catch {
                AppLog.log("[Rules] letting one through: %@", error.localizedDescription)
            }
        }
    }

    /// False when the network doesn't count its wait as over yet, or another pass is at it.
    private func send(_ hold: Hold, owner: String, score: UInt64) async throws -> Bool {
        guard let proof = hold.proof.flatMap({ Data(hexString: $0) }), hold.isKnown else { throw ActionFailure.unknownRecipient }
        guard let rule = await rule(of: hold), owner == account else { throw Failure.signedOut }
        guard !busy.contains(hold.txId) else { return false }
        guard let coin = try await coin(of: hold) else { throw Failure.gone }
        let rate = await networkRate()
        guard owner == account else { throw Failure.signedOut }
        guard coin.blockDaaScore > 0, score > coin.blockDaaScore.addingSaturated(rule.waitScore).addingSaturated(5) else { return false }
        guard holds.contains(where: { $0.txId == hold.txId && $0.outcome == nil }), busy.insert(hold.txId).inserted else { return false }
        defer { busy.remove(hold.txId) }
        let txId = try await submit(try rule.send(coin, to: hold.to, proof: proof, feeRate: rate), leaves: true)
        if owner == account { close(hold.txId, .sent, txId) }
        return true
    }

    /// Send It, on one whose wait is over that this phone didn't start: what to say when it can't go yet.
    func sendNow(_ hold: Hold) async -> String? {
        load()
        // nil is "sent": never for one that didn't go (audit 2026-12-20)
        guard let owner = account else { return UserFacingError.message(for: Failure.signedOut) }
        guard !isActing else { return AppLocalization.string("K is busy with another vault action. Try again in a moment.") }
        guard let score = await NodePoolService.shared.currentVirtualDaaScore() else { return ActionFailure.noNode.localizedDescription }
        do { return try await send(hold, owner: owner, score: score) ? nil : AppLocalization.string("The network isn't done counting its wait yet. Try again in a minute.") } catch {
            Task { await refresh() }
            return error is SendOutcomeUnknownError ? SendOutcomeUnknownError.message : UserFacingError.message(for: error)
        }
    }

    static func title(of hold: Hold) -> String {
        guard hold.isKnown else { return AppLocalization.string("Unknown Recipient") }
        if let name = hold.name, !name.isEmpty { return name }
        if let own = WalletManager.shared.ownAddressLabel(for: hold.to) { return own }
        if let contact = ContactsManager.shared.getContact(byAddress: hold.to) { return ContactsManager.shared.displayName(for: contact) }
        return "\(hold.to.prefix(12))...\(hold.to.suffix(6))"
    }

    // MARK: Reading

    /// What the network says: what each rule holds, and what became of each send.
    func refresh(again: Bool = false) async {
        load()
        if Self.isFake {
            balances = Dictionary(all.map { ($0, 10_000_000_000) }, uniquingKeysWith: { first, _ in first })
            return
        }
        guard let owner = account, !all.isEmpty || holds.contains(where: { $0.end == nil }) else { return }
        // every rule up to the current one, and a few past it: another phone may have gone on
        var ruleAt: [String: WaitingPeriod] = [:]
        var nearest: Set<String> = []
        var used = ruleAddresses
        for vault in vaults {
            let rules = await chain(vault)
            guard owner == account, !rules.isEmpty else { return }
            for rule in rules.prefix(currentIndex(vault) + 6) {
                guard let address = rule.address else { continue }
                ruleAt[address] = rule
                if rule.index <= currentIndex(vault) { used.insert(address.lowercased()) }
                if rule.index >= currentIndex(vault), rule.index < currentIndex(vault) + 2 { nearest.insert(address) }
            }
        }
        if used != ruleAddresses {
            ruleAddresses = used
            save()
        }
        let open = holds.filter { $0.end == nil }
        let holdAddresses = Set(open.map(\.address))
        // where each of those rules puts a withdrawal: one another phone, or someone else, started shows on the node by itself
        // (owner, 2026-12-16: never by history alone)
        let holdRuleAt = Dictionary(ruleAt.values.compactMap { rule in rule.holdAddress.map { ($0.lowercased(), rule) } }, uniquingKeysWith: { first, _ in first })
        var asked = Set(ruleAt.keys).union(holdAddresses).union(holdRuleAt.keys)
        guard !asked.isEmpty else { return }
        let all: [UTXO]
        // Only some addresses read (the fallback below): a vault none of whose coins were seen is
        // unknown, never 0, since 0 is what allows Remove (audit 2026-12-10-2 L6).
        var partial = false
        if let found = try? await NodePoolService.shared.getUtxosByAddresses(Array(asked), allowRestFallback: false) {
            all = Self.unbound(found)
        } else {
            partial = true
            // the REST API takes one request an address: only what matters now
            asked = nearest.union(holdAddresses)
            guard owner == account, let found = try? await NodePoolService.shared.getUtxosByAddressesSourced(Array(asked)) else { return }
            // the REST API alone: an empty answer is no "nothing held", and its coins can't be spent anyway; nothing changes
            // until a node answers (audit 2026-12-08-4 L9)
            if found.fromRest, found.utxos.isEmpty {
                // the holds waiting to be told cancelled or sent only need the REST history, which still answers (audit
                // 2026-12-08-5 L25)
                for hold in holds where hold.end == nil && hold.pending != nil {
                    guard owner == account else { return }
                    await settle(hold)
                }
                return
            }
            all = Self.unbound(found.utxos)
        }
        guard owner == account else { return }
        let askedPlaces = Set(ruleAt.filter { asked.contains($0.key) }.map { "\($0.value.vault.raw):\($0.value.index)" })
        var held: [VaultID: UInt64] = [:]
        var coins: [String: String] = [:]
        var stale: [(rule: WaitingPeriod, coins: [UTXO])] = []
        // by the address each coin was read for: the node pool can leave a coin's own address empty (audit 2026-12-10-6 MO7)
        let ruleAtLowered = Dictionary(ruleAt.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        for (address, found) in UTXOsByAddress.group(all, asked: Array(asked)) {
            guard let rule = ruleAtLowered[address] else { continue }
            for coin in found { coins[Self.name(coin)] = "\(rule.vault.raw):\(rule.index)" }
            let real = found.filter { $0.amount >= 1_000_000 && !isSpentHere(Self.name($0)) }
            // specks anyone can send there are nothing: no transaction can move them (audit 2026-12-16 VA-1)
            guard Self.isWorthMoving(real) else { continue }
            held[rule.vault] = real.reduce(held[rule.vault] ?? 0) { $0.addingSaturated($1.amount) }
            if rule.index > currentIndex(rule.vault) { advance(rule.vault, to: rule.index) }
            stale.append((rule, real))
        }
        for vault in vaults where held[vault] == nil {
            if partial {
                // as it was, or unknown (L6)
                if let known = balances[vault] { held[vault] = known }
            } else {
                held[vault] = 0
            }
        }
        if held != balances { balances = held }
        // gone, and not by a spend from here: looked up until the spend is found
        for (name, place) in seenCoins where coins[name] == nil && askedPlaces.contains(place) && !spentHere.contains(name) {
            note("\(place):\(name)")
        }
        let seen = coins.merging(seenCoins.filter { !askedPlaces.contains($0.value) }) { now, _ in now }
        if seen != seenCoins || lookUp.count > 0 {
            seenCoins = seen
            save()
        }
        var gone: [Hold] = []
        for hold in open {
            guard let coin = all.first(where: { $0.outpoint.transactionId.lowercased() == hold.txId && $0.outpoint.index == 0 }) else {
                gone.append(hold)
                continue
            }
            // a stranger's speck an earlier build took for one (audit 2026-12-16 VA-1)
            if !hold.isKnown, coin.amount < Self.leastHoldSompi {
                drop(hold)
                continue
            }
            update(hold.txId) {
                $0.score = coin.blockDaaScore
                $0.sompi = coin.amount
                $0.isUnsure = false
                $0.goneAt = nil
                // still there two minutes after it was cancelled or let through: it wasn't
                if let at = $0.pendingAt, Date().timeIntervalSince(at) > 120 {
                    $0.pending = nil
                    $0.pendingAt = nil
                    $0.endTxId = nil
                }
            }
        }
        // the ones whose wait is over go now, before anything slow is read (audit 2026-12-16 BAT-2)
        await letThrough()
        guard owner == account else { return }
        for hold in gone {
            // a stranger's coin taken by a Put Back or a cancel: nothing to tell or settle. Seen again, it's listed again (audit 2026-12-21 M2)
            if hold.stray == true {
                if !partial { drop(hold) }
                continue
            }
            // a node had it and doesn't any more: no history is needed to say it has left
            if !partial, hold.score != nil, hold.pending == nil, hold.goneAt == nil { update(hold.txId) { $0.goneAt = Date() } }
            if hold.pending != nil || Date().timeIntervalSince(hold.startedAt) > 60 {
                // ten minutes on, with every coin it used still under the rule: it never went
                let used = hold.spent ?? []
                if hold.score == nil, hold.pending == nil, !used.isEmpty, Date().timeIntervalSince(hold.startedAt) > 600, used.allSatisfy({ coins[$0] != nil }) {
                    drop(hold)
                } else {
                    await settle(hold)
                }
            }
            guard owner == account else { return }
        }
        // spent by another phone, or by someone else who has the words: what it started shows here too, and whatever came
        // after it
        await lookUpSpent(coins)
        guard owner == account else { return }
        await noteHolds(UTXOsByAddress.group(all, asked: Array(holdRuleAt.keys.filter { asked.contains($0) })), at: holdRuleAt)
        guard owner == account else { return }
        // nothing where Kaspa should be: another phone may be further along than the few rules looked at
        // (one found again is read from its start instead, `discover`: what it sent isn't news)
        for vault in vaults where held[vault] == 0 && !unread.contains(vault.raw) && Date().timeIntervalSince(followedAt[vault] ?? .distantPast) > 600 {
            followedAt[vault] = Date()
            await follow(vault, from: currentIndex(vault), coins: coins)
            guard owner == account else { return }
        }
        // and on any full node, with no history to say: every one of its addresses. Soon when Kaspa that was there is gone and where
        // to isn't known, else once an hour (audit 2026-12-17 V2)
        var isFurther = false
        for vault in vaults where !again && !partial && held[vault] == 0 && !isLookingThrough && !isActing {
            guard Date().timeIntervalSince(lookedThroughAt[vault] ?? .distantPast) > (isMissingKaspa(vault) ? 60 : 3_600) else { continue }
            lookedThroughAt[vault] = Date()
            let rules = await chain(vault)
            guard let found = try? await contents(of: rules), owner == account else { continue }
            if found.last > currentIndex(vault) {
                advance(vault, to: found.last)
                isFurther = true
            }
        }
        guard owner == account else { return }
        if isFurther { return await refresh(again: true) }
        for (rule, coins) in stale where rule.index < currentIndex(rule.vault) { await moveOn(rule, coins) }
    }

    /// Kaspa that was in it is gone, not by anything done here, and where it went hasn't been found.
    func isMissingKaspa(_ vault: VaultID) -> Bool {
        lookUp.keys.contains { $0.hasPrefix("\(vault.raw):") && $0.split(separator: ":").count == 4 }
    }

    /// Withdrawals on hold the node shows: one K doesn't know is looked up (who it's for is only in the transaction that
    /// started it) and goes on the list either way. One whose recipient isn't known is looked up again now and then.
    private func noteHolds(_ found: [String: [UTXO]], at rules: [String: WaitingPeriod]) async {
        let owner = account
        for (address, coins) in found {
            guard let rule = rules[address] else { continue }
            // a withdrawal is never this small: a stranger's specks aren't one (audit 2026-12-16 VA-1)
            for coin in coins where coin.outpoint.index == 0 && coin.amount >= Self.leastHoldSompi && coin.isPlainSpendable {
                let txId = coin.outpoint.transactionId.lowercased()
                let known = holds.first { $0.txId == txId }
                if let known, known.end != nil || known.stray == true || (known.isKnown && known.proof != nil) { continue }
                // anyone can send Kaspa to an address that's been on chain: what didn't come from the vault is no withdrawal, and
                // never a permanent "on hold" with the red dot (audit 2026-12-20). Asked once a launch; a history that can't say
                // keeps it, as before.
                var isStray = notHolds.contains(txId)
                if !isStray, !originRead.contains(txId) {
                    let tx = await ChatService.shared.fetchFullTransaction(txId: txId)
                    guard owner == account else { return }
                    if let tx {
                        originRead.insert(txId)
                        let from = (tx.inputs ?? []).compactMap { $0.previousOutpointAddress?.lowercased() }
                        if !from.isEmpty, from.count == tx.inputs?.count, let own = rule.address?.lowercased(), !from.contains(own) {
                            notHolds.insert(txId)
                            isStray = true
                        }
                    }
                }
                // but not left where nothing can move it either: listed quietly, for Put Back or Send to Safe Address (audit 2026-12-21
                // M2). One an earlier build listed as a withdrawal turns into one.
                if isStray {
                    if let listed = holds.first(where: { $0.txId == txId && $0.end == nil && !$0.wasStartedHere }) {
                        update(listed.txId) {
                            $0.stray = true
                            $0.warned = true
                        }
                    } else if !holds.contains(where: { $0.txId == txId }) {
                        holds.append(Hold(txId: txId, wait: rule.wait, vaultRaw: rule.vault.raw, index: rule.index, address: address, to: "",
                                          sompi: coin.amount, startedAt: Date(), score: coin.blockDaaScore, startedHere: false, warned: true, stray: true))
                        save()
                    }
                    continue
                }
                let isOld = unread.contains(rule.vault.raw)
                if Date().timeIntervalSince(startReadAt[txId] ?? .distantPast) > 600 {
                    startReadAt[txId] = Date()
                    _ = await read(vault: rule.vault, index: rule.index, isNews: !isOld)
                    guard owner == account else { return }
                }
                guard !holds.contains(where: { $0.txId == txId }) else { continue }
                // its age by the network's own count, ten a second
                let score = await NodePoolService.shared.currentVirtualDaaScore()
                guard owner == account, !holds.contains(where: { $0.txId == txId }) else { return }
                let age = score.map { $0 > coin.blockDaaScore ? TimeInterval(($0 - coin.blockDaaScore) / WaitingPeriod.scorePerSecond) : 0 } ?? 0
                let hold = Hold(txId: txId, wait: rule.wait, vaultRaw: rule.vault.raw, index: rule.index, address: address, to: "",
                                sompi: coin.amount, startedAt: Date().addingTimeInterval(-age), score: coin.blockDaaScore, startedHere: false, warned: isOld ? true : nil)
                holds.append(hold)
                advance(rule.vault, to: rule.index + 1)
                save()
                guard !isOld else { continue }
                // not from the vault was left out above (audit 2026-12-17 V4): the alarm
                warn(about: hold)
            }
        }
    }

    private func note(_ key: String) { if lookUp[key] == nil { lookUp[key] = Date() } }

    /// On every look for its first five minutes, as a history is a moment behind, then every ten.
    private func isDue(_ key: String) -> Bool {
        guard let tried = lookUpTriedAt[key] else { return true }
        return Date().timeIntervalSince(lookUp[key] ?? .distantPast) < 300 || Date().timeIntervalSince(tried) > 600
    }

    /// Pulled down: everything is asked for again at once, whenever it last was.
    func lookAgain() async {
        lookUpTriedAt = [:]
        followedAt = [:]
        startReadAt = [:]
        lookedThroughAt = [:]
        fundsCheckedAt = nil
        for setup in backupLooks.keys { backupLooks[setup]?.at = .distantPast }
        await run()
    }

    private func lookUpSpent(_ coins: [String: String]) async {
        let owner = account
        struct Place: Hashable { let vault: VaultID; let index: Int }
        var namesAt: [Place: [(key: String, name: String)]] = [:]
        for key in lookUp.keys {
            let parts = key.split(separator: ":").map(String.init)
            guard parts.count >= 2, let raw = Int(parts[0]), let index = Int(parts[1]), all.contains(VaultID(raw: raw)) else {
                lookUp[key] = nil
                continue
            }
            let name = parts.count == 4 ? "\(parts[2]):\(parts[3])" : ""
            // back on the node: the one asked before was behind
            if !name.isEmpty, coins[name] != nil { lookUp[key] = nil } else if isDue(key) { namesAt[Place(vault: VaultID(raw: raw), index: index), default: []].append((key, name)) }
        }
        lookUpTriedAt = lookUpTriedAt.filter { lookUp[$0.key] != nil }
        for (place, entries) in namesAt {
            let found = await read(vault: place.vault, index: place.index, isNews: true)
            guard owner == account else { return }
            var isNew = false
            for entry in entries {
                lookUpTriedAt[entry.key] = Date()
                if let found, entry.name.isEmpty || found.spent.contains(entry.name) {
                    lookUp[entry.key] = nil
                    isNew = true
                } else if !entry.name.isEmpty, !VaultSpends.isKnown(entry.name), Date().timeIntervalSince(lookUp[entry.key] ?? Date()) > 180,
                          !holds.contains(where: { $0.vault == place.vault && !$0.wasStartedHere && Date().timeIntervalSince($0.startedAt) < 3_600 }) {
                    // three minutes gone from the node, and no history says where to: said all the same
                    VaultSpends.note([entry.name])
                    warnMoving(place.vault, id: entry.name, at: Date())
                } else if Date().timeIntervalSince(lookUp[entry.key] ?? Date()) > 24 * 60 * 60 {
                    // a day, and no spend or no answer: the coin was never really there, or nobody can say
                    lookUp[entry.key] = nil
                }
            }
            if isNew, let found, !found.spent.isEmpty { await follow(place.vault, from: place.index + 1, coins: coins) }
            guard owner == account else { return }
            save()
        }
    }

    /// Along the chain for as long as each rule has been spent from. Something received and not spent that the node doesn't
    /// have was spent a moment ago: looked up again.
    private func follow(_ vault: VaultID, from start: Int, coins: [String: String]) async {
        let owner = account
        for index in start..<max(start, WaitingPeriod.chainLength) {
            let found = await read(vault: vault, index: index, isNews: true)
            guard owner == account else { return }
            guard let found else {
                if index > start { note("\(vault.raw):\(index)") }
                return
            }
            for name in found.received.subtracting(found.spent).subtracting(spentHere) where coins[name] == nil { note("\(vault.raw):\(index):\(name)") }
            if found.spent.isEmpty { return }
        }
    }

    /// Kaspa on an address whose key has been shown (more coins than one send could take, a cancelled send that came back
    /// after another had gone, something added late) goes along to the next, with no wait.
    private func moveOn(_ rule: WaitingPeriod, _ coins: [UTXO]) async {
        guard !isActing, !isLookingThrough, let owner = account, let root = CovenantKeys.root() else { return }
        // never a coin another refresh or a send is already spending from here (audit 2026-12-07 L20)
        // never coins only the REST API listed: it can't say whether one is still there (audit 2026-12-08-2 L21)
        let rate = await networkRate()
        guard owner == account, !isActing, !isLookingThrough else { return }
        let free = ChatService.shared.unreservedUtxos(coins).filter { $0.isPlainSpendable && !$0.isCoinbase && !isSpentHere(Self.name($0)) }
        // Down to the least a cancelled send comes back as (a hold is at least the minimum, its
        // cancel leaves at most MAX_FEE to the miners): 2 × the minimum left cancelled holds under
        // 0.4 KAS behind a shown key. `move` itself refuses when the coins can't pay its fee or
        // storage mass (audit 2026-12-07 L21).
        guard free.reduce(UInt64(0), { $0.addingSaturated($1.amount) }) >= WaitingPeriod.minimumSompi - WaitingPeriod.maxFeeSompi,
              let transaction = try? rule.move(free, root: root, feeRate: rate) else { return }
        let spent = transaction.inputs.map { "\($0.previousOutpoint.transactionId.lowercased()):\($0.previousOutpoint.index)" }
        // A failure takes back only the marks this call added: an overlapping refresh's move of
        // the same coins failed as a double spend and cleared the one that went out (L20).
        let added = Set(spent).subtracting(spentHere)
        do {
            spentHere.formUnion(spent)
            for name in spent { movedAt[name] = Date() }
            _ = try await submit(transaction, leaves: false)
            AppLog.log("[Rules] moved %d coins on from rule %d", spent.count, rule.index)
            let txId = KasiaTransactionBuilder.computeTransactionId(transaction).lowercased()
            // Kaspa K itself put there (a Put Back from an older address, or the move before) walks on quietly: it didn't
            // "arrive" (audit 2026-12-20)
            let isOwnWalk = free.allSatisfy { ownWalks.contains($0.outpoint.transactionId.lowercased()) }
            ownWalks.insert(txId)
            guard !isOwnWalk else { return }
            GlobalNotificationCenter.shared.record(
                id: "vault-moved-\(txId)", source: .wallet, title: AppLocalization.string("Moved Within Your Timed Vault"),
                body: String(format: AppLocalization.string("%1$@ arrived at an address your vault had already used, so K moved it to the vault's next one. The network fee was %2$@."),
                             WaitingPeriodText.amount(transaction.outputs.first?.value ?? 0), WaitingPeriodText.amount(Self.fee(of: transaction, coins: free))),
                timestamp: Int64(Date().timeIntervalSince1970 * 1000), targetId: Covenants.bellTarget
            )
        } catch {
            if owner == account, !(error is SendOutcomeUnknownError) { spentHere.subtract(added) }
            AppLog.log("[Rules] moving on: %@", error.localizedDescription)
        }
    }

    /// Its Kaspa isn't there any more: where it went.
    private func settle(_ hold: Hold) async {
        let owner = account
        let history = await ChatService.shared.fetchFullTransactionsResult(for: hold.address, pageSize: 50, maxTransactions: 1_000)
        guard owner == account else { return }
        guard history.complete else {
            await settleByNode(hold, after: 3_600)
            return
        }
        let rule = await rule(of: hold)
        guard owner == account else { return }
        let spend = history.transactions.first { tx in
            tx.isAccepted != false && (tx.inputs ?? []).contains { $0.previousOutpointHash?.lowercased() == hold.txId && $0.previousOutpointIndex == "0" }
        }
        if let spend {
            // each one spent with others pays at its own place (audit 2026-12-17 V7)
            let inputs = spend.inputs ?? []
            let place = inputs.firstIndex { $0.previousOutpointHash?.lowercased() == hold.txId && $0.previousOutpointIndex == "0" }.map { inputs[$0].index ?? $0 } ?? 0
            let went = (spend.outputs.first { $0.index == place } ?? spend.outputs.first)?.scriptPublicKeyAddress?.lowercased()
            // a 0 block time is now, never 1970 (audit 2026-12-08-6 M8)
            let end: Hold.End
            if went == rule?.safeAddress?.lowercased() { end = .cancelled }
            else if let went, let vault = hold.vault, await chain(vault).contains(where: { $0.index > hold.index && $0.address?.lowercased() == went }) { end = .back }
            else if went != hold.to, went == trustedAddress(of: hold.vault)?.lowercased() { end = .escaped }
            else {
                end = .sent
                if !hold.isKnown, let went { update(hold.txId) { $0.to = went } }
            }
            finish(hold.txId, end, spend.transactionId.lowercased(), at: GiftRequestManager.when(spend))
        } else if hold.score == nil, history.transactions.count < 1_000, !history.transactions.contains(where: { $0.transactionId.lowercased() == hold.txId }),
                  Date().timeIntervalSince(hold.startedAt) > 30 * 60 {
            // it never got there: no node ever showed it either (one that did, and a history that's behind, is still a send)
            drop(hold)
        } else { await settleByNode(hold, after: 600) }
    }

    /// No history says where one that left went (2026-12-17): its Kaspa, less a fee, is looked for at the places the contract lets it go, on a
    /// node. Found at none of them after a while, it left for somebody else: said, never left offering a Cancel that can't work.
    private func settleByNode(_ hold: Hold, after wait: TimeInterval) async {
        // what was done here an hour ago, gone from the node since, was done
        if let end = hold.pending, let at = hold.pendingAt, let txId = hold.endTxId, Date().timeIntervalSince(at) > 3_600 { return finish(hold.txId, end, txId, at: at) }
        guard let goneAt = holds.first(where: { $0.txId == hold.txId })?.goneAt, hold.pending == nil, let score = hold.score,
              Date().timeIntervalSince(goneAt) > 60, let rule = await rule(of: hold) else { return }
        let owner = account
        // who it's for first: that can be the Trusted Address too, and a send to it is a send
        // a Put Back goes to any later rule (owner, 2026-12-21): another phone's to where it has the vault, so every later one up to a few
        // past where this phone has it (audit 2026-12-21 L-Vaults)
        let later = await chain(rule.vault).filter { $0.index > rule.index && $0.index <= max(currentIndex(rule.vault), rule.index + 1) + 5 }
        guard owner == account else { return }
        // each by what its contract lets the fee be: a Put Back or a send pays up to `maxFeeSompi`, a cancel or escape `maxExitFeeSompi`
        // the Safe and Trusted Addresses keep the old 0.05 KAS: either may be a busy wallet, and a wide window there would file
        // someone else's coin as this one (review)
        var places: [(address: String?, end: Hold.End, fee: UInt64)] = [(hold.isKnown ? hold.to : nil, .sent, WaitingPeriod.maxFeeSompi),
                                                                        (rule.safeAddress, .cancelled, 5_000_000)]
        for next in later { places.append((next.address, .back, WaitingPeriod.maxFeeSompi)) }
        places.append((trustedAddress(of: hold.vault), .escaped, 5_000_000))
        let asked = places.compactMap { $0.address?.lowercased() } + [hold.address.lowercased()]
        guard let coins = try? await ChatService.shared.nodeAnsweredUtxos(asked), owner == account,
              holds.contains(where: { $0.txId == hold.txId && $0.outcome == nil && $0.goneAt != nil }) else { return }
        let found = UTXOsByAddress.group(coins, asked: asked)
        guard !(found[hold.address.lowercased()] ?? []).contains(where: { $0.outpoint.transactionId.lowercased() == hold.txId && $0.outpoint.index == 0 }) else {
            absentSince[hold.txId] = nil
            return
        }
        for place in places {
            guard let address = place.address?.lowercased() else { continue }
            // less than it was by a fee: never a deposit of the same amount, nor what the withdrawal itself left in the vault
            if let coin = (found[address] ?? []).first(where: {
                $0.outpoint.transactionId.lowercased() != hold.txId && $0.blockDaaScore >= score && $0.amount < hold.sompi && $0.amount.addingSaturated(place.fee) >= hold.sompi
            }) {
                AppLog.log("[Vault] one that left was found by a node alone: %@", place.end.rawValue)
                return finish(hold.txId, place.end, coin.outpoint.transactionId.lowercased(), at: goneAt)
            }
        }
        guard Date().timeIntervalSince(goneAt) > wait else { return }
        // one node's answer alone never closes it for good: the coin's absence seen again by a read minutes later
        guard let firstAbsent = absentSince[hold.txId] else { absentSince[hold.txId] = Date(); return }
        guard Date().timeIntervalSince(firstAbsent) > 180 else { return }
        absentSince[hold.txId] = nil
        AppLog.log("[Vault] one left, and nothing says where to")
        finish(hold.txId, .sent, hold.txId, at: goneAt)
    }

    /// One rule's history: the coins it received and the ones spent from it. The sends it started that this phone didn't are
    /// put on the list. Nil when it couldn't be read.
    private func read(vault: VaultID, index: Int, isNews: Bool) async -> (received: Set<String>, spent: Set<String>)? {
        guard let owner = account else { return nil }
        let rules = await chain(vault)
        guard rules.indices.contains(index), let address = rules[index].address else { return nil }
        let rule = rules[index]
        let history = await ChatService.shared.fetchFullTransactionsResult(for: address, pageSize: 50, maxTransactions: 2_000)
        guard owner == account, history.complete else { return nil }
        var received: Set<String> = []
        var spent: Set<String> = []
        for tx in history.transactions where tx.isAccepted != false {
            for output in tx.outputs where output.scriptPublicKeyAddress?.lowercased() == address {
                // with no number it can't be named (an optional written out read "Optional(0)", which matched no coin)
                guard let at = output.index else { continue }
                received.insert("\(tx.transactionId.lowercased()):\(at)")
            }
            let used = (tx.inputs ?? []).filter { $0.previousOutpointAddress?.lowercased() == address }
            guard !used.isEmpty else { continue }
            for input in used { if let hash = input.previousOutpointHash?.lowercased(), let at = input.previousOutpointIndex { spent.insert("\(hash):\(at)") } }
            let txId = tx.transactionId.lowercased()
            let known = holds.first { $0.txId == txId }
            if let known, known.isKnown, known.proof != nil { continue }
            guard let output = tx.outputs.first, let holdAddress = rule.holdAddress?.lowercased(),
                  output.scriptPublicKeyAddress?.lowercased() == holdAddress else {
                // moved on, swept or sent to the Trusted Address: no withdrawal to warn about, and nothing done here either
                // (owner, 2026-12-31)
                if isNews, !VaultSpends.isKnown(txId) {
                    VaultSpends.note([txId])
                    warnMoving(vault, id: txId, at: GiftRequestManager.when(tx))
                }
                continue
            }
            // who it's for, believed only when the transaction told here has that very id: the contract checks the same
            let start = Self.start(tx)
            guard let to = start.flatMap({ WaitingPeriod.recipient(payload: $0.payload) }) else { continue }
            let proof = start.flatMap { WaitingPeriod.proof(of: $0) }?.hexString
            if known != nil {
                update(txId) {
                    $0.to = to
                    $0.proof = proof
                }
                if let hold = holds.first(where: { $0.txId == txId }), hold.outcome == nil, hold.wasStartedHere { remind(about: hold) }
                continue
            }
            // a 0 block time is now, never 1970: dated 1970 it read as already over and never warned (audit 2026-12-08-6 M8)
            let at = GiftRequestManager.when(tx)
            var hold = Hold(txId: txId, wait: vault.wait, vaultRaw: vault.raw, index: index, address: holdAddress, to: to, proof: proof, sompi: output.amount, startedAt: at,
                            startedHere: false, warned: isNews ? nil : true)
            // a history says it began, not whether it's still there: one put back or sent long ago came up as waiting again
            // (2026-12-17). No answer: taken as there
            var isThere = true
            do { isThere = try await coin(of: hold) != nil } catch {}
            guard owner == account else { return nil }
            guard !holds.contains(where: { $0.txId == txId }) else { continue }
            if !isThere {
                // what became of it, from its own history, right away
                hold.pending = .sent
                hold.pendingAt = Date()
            }
            holds.append(hold)
            save()
            // its wait may be over and the Kaspa still there: there's time to stop it (audit 2026-12-17 V1)
            if !isThere { await settle(hold) } else if isNews { warn(about: hold) }
            guard owner == account else { return nil }
            // started and taken back again before this phone saw it: only one that left is told by `finish`
            if !isThere, isNews, !VaultSpends.isKnown(txId), holds.first(where: { $0.txId == txId })?.end != .sent {
                VaultSpends.note([txId])
                warnMoving(vault, id: txId, at: at)
            }
        }
        if !spent.isEmpty { advance(vault, to: index + 1) }
        return (received, spent)
    }

    /// A transaction as the history tells it, built again and hashed: nil unless its id is the one it's listed under.
    private static func start(_ tx: KaspaFullTransactionResponse) -> KaspaRpcTransaction? {
        guard let payload = tx.payload.flatMap({ Data(hexString: $0) }), payload.starts(with: WaitingPeriod.payloadPrefix) else { return nil }
        var inputs: [KaspaRpcTransactionInput] = []
        for input in tx.inputs ?? [] {
            guard let hash = input.previousOutpointHash?.lowercased(), let index = input.previousOutpointIndex.flatMap({ UInt32($0) }) else { return nil }
            inputs.append(.init(previousOutpoint: .init(transactionId: hash, index: index), signatureScript: Data(), sequence: input.sequence?.value ?? 0, sigOpCount: 1))
        }
        var outputs: [KaspaRpcTransactionOutput] = []
        for output in tx.outputs {
            guard let script = output.scriptPublicKeyAddress.flatMap({ KaspaAddress.scriptPublicKey(from: $0) }) else { return nil }
            outputs.append(.init(value: output.amount, scriptPublicKey: .init(version: 0, script: script)))
        }
        let made = KaspaRpcTransaction(version: 0, inputs: inputs, outputs: outputs, lockTime: 0, subnetworkId: Data(repeating: 0, count: 20), gas: 0, payload: payload)
        return KasiaTransactionBuilder.computeTransactionId(made).lowercased() == tx.transactionId.lowercased() ? made : nil
    }

    /// How far along a vault found again is, and the sends it started, from its addresses' histories. False when they couldn't
    /// be read to the end.
    private func discover(_ vault: VaultID) async -> Bool {
        guard let owner = account else { return false }
        let rules = await chain(vault)
        guard owner == account, !rules.isEmpty else { return false }
        // on from where it stopped the last time (audit 2026-12-16 BAT-5)
        let done = discovered[vault] ?? -1
        var from = max(0, done) / 100 * 100
        // a hundred at a time, on while the last of them still show something
        while from < rules.count {
            let window = Array(rules[from..<min(from + 100, rules.count)])
            var indexOf: [String: Int] = [:]
            for rule in window { if let address = rule.address { indexOf[address] = rule.index } }
            guard let active = await AddressActivityService.lastActivity(for: Array(indexOf.keys)), owner == account else { return false }
            let used = active.keys.compactMap { indexOf[$0.lowercased()] }.sorted()
            for index in used where index > done {
                guard await read(vault: vault, index: index, isNews: false) != nil, owner == account else { return false }
                advance(vault, to: index)
                discovered[vault] = index
            }
            guard let last = used.last, last >= from + window.count - 20 else { break }
            from += window.count
        }
        discovered[vault] = nil
        return true
    }

    /// On opening K, coming back to it, and while it's open.
    func run() async {
        load()
        if Self.isFake {
            vaults = [VaultID(generation: 0, slot: 0, nonce: 1, wait: 600), VaultID(generation: 0, slot: 1, nonce: 1, wait: 86_400)]
            return await refresh()
        }
        // one left running for the account before never holds this one up
        guard let owner = account, runningFor != owner, !isActing else { return }
        runningFor = owner
        VaultSpends.begin()
        lastRunAt = Date()
        defer { if runningFor == owner { runningFor = nil } }
        if !unfinished.isEmpty { await settleUnfinished() }
        guard owner == account else { return }
        await checkFunds()
        guard owner == account else { return }
        if !owedMarkers.isEmpty || !owedSetups.isEmpty || !safeFirst.isEmpty { await settleReturns() }
        guard owner == account else { return }
        // no setup on this phone: the account's data coins bring every vault back from the UTXO set alone (owner, 2026-12-15).
        if VaultRecovery.setups(account: owner).isEmpty {
            guard !Self.isComingSoon, restoreLook.isDue else { return }
            restoreLook.began()
            do {
                let found = try await restoreFromData()
                guard owner == account else { return }
                if !found { restoreLook.foundNone() }
                hasLooked = true
            } catch {
                AppLog.log("[Vault] restore: %@", error.localizedDescription)
                guard owner == account else { return }
                // answered, and it can't be read: said when asked for (`scanForPast`), and looked at again later
                if error is BackupFailure {
                    hasLooked = true
                    restoreLook.foundNone()
                    return
                }
                // no answer says nothing: again by itself, with no screen of its open
                if restoreLook.triesAgain { Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                    guard let self, self.account == owner else { return }
                    await self.run()
                } }
                return
            }
        } else if !hasLooked { hasLooked = true }
        guard owner == account else { return }
        // with no vault here too: one made on another phone shows up by its marker. One missing is said, never paid for by itself
        await checkBackup()
        guard owner == account, !all.isEmpty || holds.contains(where: { $0.end == nil }) else { return }
        await refresh()
        // once a launch: Covenants counts it with no screen of its open
        if !isSafeRead, owner == account, await safeHoldings() != nil { isSafeRead = true }
        for vault in all where isRetired(vault) {
            guard let places = try? await safeCoins(vault.generation, only: vault), owner == account else { break }
            let sompi = Self.sum(places)
            if retiredSafe[vault] != sompi { retiredSafe[vault] = sompi }
        }
        guard owner == account else { return }
        // the histories last: what a node knows is dealt with whether or not any server has them
        for vault in all where unread.contains(vault.raw) {
            guard await discover(vault), owner == account else { break }
            unread.remove(vault.raw)
            save()
        }
        guard owner == account else { return }
        remindAll()
        startLoop()
    }

    /// With anything under a rule, the network is asked on the shared beat while K is open, every minute or so.
    private func startLoop() {
        guard loop == nil, !all.isEmpty else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await ForegroundBeat.sleepUntilNextBeat(offset: 3)
                guard let self, self.account == WalletManager.shared.currentWallet?.publicAddress, self.account != nil else { break }
                guard UIApplication.shared.applicationState == .active, self.isDueOnBeat else { continue }
                await self.run()
            }
            if !Task.isCancelled { self?.loop = nil }
        }
    }

    /// On a beat (the loop's, and the Timed Vaults screen's): what's about to matter every beat, else about once a minute counted from
    /// the last run, whatever ran it (audit 2026-12-21 B8: an odd-minute rule ran every other 60 s beat, and the screen every beat).
    var isDueOnBeat: Bool {
        let isSoon = lookUp.keys.contains { isDue($0) } || holds.contains { $0.pending != nil } || waiting.contains { $0.isKnown && $0.letsThroughBySelf && $0.leavesAt.timeIntervalSinceNow < 90 || Date().timeIntervalSince($0.startedAt) < 180 }
        return isSoon || Date().timeIntervalSince(lastRunAt ?? .distantPast) > 55
    }

    /// The next moment K could let one through, for a wake-up in the background.
    var nextLeavesAt: Date? {
        load()
        return waiting.first { $0.isKnown && $0.letsThroughBySelf }?.leavesAt
    }

    // MARK: Telling

    static let threadId = "money-rules"
    /// Kept by Log Out: the send still leaves only once K is open (`WalletManager.clearNotificationsForSignedOutAccount`).
    nonisolated static let reminderPrefix = "waiting-period-"
    private static func reminderId(_ txId: String) -> String { reminderPrefix + txId }

    /// Every send on hold has its reminder, whatever was switched on or off since it was started. `again`: as K goes to the
    /// background, where nothing can put one right any more.
    func remindAll(again: Bool = false) {
        guard !Self.isFake else { return }
        load()
        if again { reminded = [] }
        let open = waiting.filter { !$0.isUnsure && $0.isKnown && $0.letsThroughBySelf }
        guard AppSettings.load().notificationsEnabled else {
            for hold in open { forgetReminder(hold.txId) }
            return
        }
        for hold in open where !reminded.contains(hold.txId) && hold.leavesAt.addingTimeInterval(60) > Date() { remind(about: hold) }
    }

    /// The network lets it through, but something has to ask it to: K, when it's open. This says when to open it.
    private func remind(about hold: Hold) {
        // one K can't send has nothing to open it for
        guard AppSettings.load().notificationsEnabled, hold.isKnown, hold.letsThroughBySelf else { return }
        reminded.insert(hold.txId)
        let content = UNMutableNotificationContent()
        content.title = AppLocalization.string("Your send can leave now")
        // it may come while another account is signed in
        if WalletManager.shared.savedAccounts.count > 1, let name = WalletManager.shared.currentWallet?.alias { content.subtitle = name }
        content.body = String(format: AppLocalization.string("Open K for a moment and %1$@ goes to %2$@."), "\(KaspaUnit.plain(hold.sompi)) \(KaspaUnit.symbol)", Self.title(of: hold))
        content.sound = AppSettings.load().incomingNotificationSoundEnabled ? .default : nil
        content.threadIdentifier = Self.threadId
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(60, hold.leavesAt.timeIntervalSinceNow + 60), repeats: false)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.reminderId(hold.txId), content: NotificationPrivacy.inApp(content), trigger: trigger))
    }

    /// A send nobody started here: there's time to stop it.
    private func warn(about hold: Hold) {
        update(hold.txId) { $0.warned = true }
        let title = AppLocalization.string("A send was started")
        let body = String(format: AppLocalization.string("%1$@ is on hold for %2$@, and it wasn't started on this phone. Not you? Cancel it in Wallet > Covenants."),
                          "\(KaspaUnit.plain(hold.sompi)) \(KaspaUnit.symbol)", Self.title(of: hold))
        GlobalNotificationCenter.shared.record(id: "waiting-foreign-\(hold.txId)", source: .wallet, title: title, body: body,
                                               timestamp: Int64(Date().timeIntervalSince1970 * 1000), targetId: Covenants.bellTarget)
        VaultSpends.note([hold.txId])
        // its push already rang
        guard !InAppBanner.pushArrived(hold.txId) else { return }
        ring(title, body, id: "waiting-foreign-\(hold.txId)")
    }

    /// Kaspa left one of a vault's addresses, and not by anything done on this phone: whoever has the account's words can do that
    /// (owner, 2026-12-31). In the bell, and it rings unless its push did; at most once in ten minutes a vault, however many
    /// transactions there are.
    private func warnMoving(_ vault: VaultID, id: String, at date: Date) {
        let told = movingToldAt[vault] ?? .distantPast
        // however long ago, K closed and no push having come (owner, 2026-12-31)
        guard VaultSpends.covers(date), date > told, Date().timeIntervalSince(told) > 600 else { return }
        movingToldAt[vault] = Date()
        let title = AppLocalization.string("Kaspa Is Moving in Your Timed Vault")
        let body = AppLocalization.string("It wasn't done on this phone. Not you? Use Sweep to Safe Address with your Recovery Phrase, in Wallet > Covenants.")
        GlobalNotificationCenter.shared.record(id: "vault-moving-\(id)", source: .wallet, title: title, body: body,
                                               timestamp: Int64(date.timeIntervalSince1970 * 1000), targetId: Covenants.bellTarget)
        guard !InAppBanner.pushArrived(id) else { return }
        ring(title, body, id: "vault-moving-\(id)")
    }

    private func ring(_ title: String, _ body: String, id: String) {
        guard AppSettings.load().notificationsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = AppSettings.load().incomingNotificationSoundEnabled ? .default : nil
        content.threadIdentifier = Self.threadId
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: NotificationPrivacy.inApp(content), trigger: nil))
    }
}

// MARK: - Marker coins (owner, 2026-12-15): a vault found again from the UTXO set alone

/// A small coin per vault at one of 32 addresses made from the account's words: 0.2 KAS plus the vault's wait in minutes and
/// its random number, XORed with a mask from the words, so nobody else reads them. Every node keeps the UTXO set, so the
/// account's words find which vaults there are with no history. A vault could be closed for a
/// day (2026-12-15); for a few hours of it its coin moved to its slot's closed address, 0.01 KAS smaller:
/// `closed` still reads those, and nothing makes one.
/// Each address is quantum resistant (KIP-22: a key behind its hash) until its coin moves. Every setup is a generation of its
/// own (`WaitingPeriodManager.generation`): new addresses and new masks, so nothing links one setup to the next.
/// What Scan for Past Vaults found, of either kind.
enum VaultScanResult {
    case found, nothing
    /// A backup that was never finished: its Kaspa is on its way back.
    case returning
    /// One too new to take back: another phone may still be making it. Half an hour for a Timed Vault's, a day for an Inheritance Vault's.
    case recent, recentDay
}

enum VaultMarker {
    static let slots = VaultRecovery.maxVaults
    static let base: UInt64 = 20_000_000
    static let closeCost: UInt64 = 1_000_000

    static func key(root: Data, generation: Int, slot: Int, closed: Bool) -> Data {
        CovenantKeys.derive(root, "vault:\(closed ? "closed-mark" : "mark"):\(generation):\(slot)", 32)
    }
    static func redeem(root: Data, generation: Int, slot: Int, closed: Bool) -> Data? {
        WaitingPeriod.publicKey(key(root: root, generation: generation, slot: slot, closed: closed)).map { Data([0x20]) + $0 + Data([0xac]) }
    }
    static func address(root: Data, generation: Int, slot: Int, closed: Bool) -> String? {
        redeem(root: root, generation: generation, slot: slot, closed: closed).flatMap { KachatNamesService.p2shAddress(script: KachatNames.Codec.p2shScript($0)) }
    }
    private static func mask(root: Data, generation: Int, slot: Int) -> UInt64 {
        CovenantKeys.derive(root, "vault:mark-mask:\(generation):\(slot)", 3).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }
    static func amount(_ vault: VaultID, root: Data, closed: Bool) -> UInt64 {
        let plain = UInt64(vault.nonce) << 16 | UInt64(vault.wait / 60)
        return base + (plain ^ mask(root: root, generation: vault.generation, slot: vault.slot)) - (closed ? closeCost : 0)
    }
    /// The vault a coin of this amount at this slot names; nil when it names none.
    static func vault(amount: UInt64, root: Data, generation: Int, slot: Int, closed: Bool) -> VaultID? {
        let full = amount.addingSaturated(closed ? closeCost : 0)
        guard full >= base, full - base < 1 << 24 else { return nil }
        let plain = Int((full - base) ^ mask(root: root, generation: generation, slot: slot))
        guard plain < 1 << 23 else { return nil }
        let vault = VaultID(generation: generation, slot: slot, nonce: plain >> 16, wait: (plain & 0xffff) * 60)
        return vault.isValid ? vault : nil
    }
}

extension WaitingPeriodManager {
    /// One of this account's vault addresses: Wallet's Send leaves the Chatting Address out for it.
    func isVaultAddress(_ address: String) -> Bool { ruleAddresses.contains(address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }

    /// Of a vault deleted for good: Kaspa sent there is lost, so no send goes to it (audit 2026-12-17 V3).
    func isGone(_ address: String) -> Bool {
        load()
        let typed = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard goneAddresses.contains(typed) else { return false }
        // found again since: it's a vault's once more
        return !vaults.contains { isOwn(typed, of: $0) }
    }

    /// Any address of a vault's on this phone: its own, on hold, or a Safe Address.
    func isOwnPlace(_ address: String, script: Data) -> Bool {
        isVaultAddress(address) || chains.values.contains { rules in rules.contains { $0.lockingScript == script || $0.holdScript == script || $0.safe == script } }
    }

    // MARK: One vault's history (owner, 2026-12-15: all its transactions, like any address's)

    /// What one transaction did to a vault.
    struct VaultMove: Identifiable {
        enum Kind { case received, started, sent, cancelled, swept, escaped, back, moved }
        let tx: KaspaFullTransactionResponse
        let kind: Kind
        let sompi: UInt64
        /// Who a withdrawal is for.
        var to: String?
        var id: String { tx.transactionId }
    }

    /// The last one read while K runs.
    func knownHistory(of vault: VaultID) -> [VaultMove]? { histories[vault] }

    /// Every transaction of one vault, newest first: across all the addresses its chain has used and its withdrawals on hold.
    /// `complete` is false when some couldn't be read.
    func history(of vault: VaultID) async -> (moves: [VaultMove], complete: Bool) {
        load()
        guard let owner = account else { return ([], false) }
        let rules = await chain(vault)
        guard owner == account, !rules.isEmpty else { return ([], false) }
        let placeOf = Dictionary(rules.prefix(currentIndex(vault) + 2).compactMap { rule in rule.address.map { ($0.lowercased(), rule) } },
                                 uniquingKeysWith: { first, _ in first })
        var complete = true
        var asked: [String]
        if let active = await AddressActivityService.lastActivity(for: Array(placeOf.keys)) {
            asked = active.sorted { $0.value > $1.value }.map { $0.key.lowercased() }
        } else {
            // which were used isn't known: the newest of them
            asked = placeOf.sorted { $0.value.index > $1.value.index }.map(\.key)
        }
        if asked.count > 100 {
            asked = Array(asked.prefix(100))
            complete = false
        }
        var onHold = Set(holds.filter { $0.vault == vault }.map { $0.address.lowercased() })
        var byId: [String: KaspaFullTransactionResponse] = [:]
        func read(_ addresses: [String]) async {
            for start in stride(from: 0, to: addresses.count, by: 4) {
                guard owner == account, !Task.isCancelled else { return }
                await withTaskGroup(of: ChatService.HistoryFetchResult.self) { group in
                    for address in addresses[start..<min(start + 4, addresses.count)] {
                        group.addTask { await ChatService.shared.fetchFullTransactionsResult(for: address, pageSize: 50, maxTransactions: 200) }
                    }
                    for await result in group {
                        if !result.complete { complete = false }
                        for tx in result.transactions where tx.belongsInHistory && tx.isAccepted != false { byId[tx.transactionId.lowercased()] = tx }
                    }
                }
            }
        }
        await read(asked + onHold.filter { !asked.contains($0) })
        // withdrawals this phone doesn't know of: what each waits at, from its start
        var more: Set<String> = []
        for tx in byId.values {
            guard Self.recipient(of: tx) != nil, let from = (tx.inputs ?? []).compactMap({ $0.previousOutpointAddress?.lowercased() }).first(where: { placeOf[$0] != nil }),
                  let address = placeOf[from]?.holdAddress?.lowercased(), !onHold.contains(address) else { continue }
            more.insert(address)
        }
        onHold.formUnion(more)
        await read(Array(more))
        guard owner == account else { return ([], false) }
        let own = Set(placeOf.keys).union(onHold)
        let moves = byId.values.map { Self.move($0, own: own, onHold: onHold) }
            .sorted { ($0.tx.blockTime ?? .max) > ($1.tx.blockTime ?? .max) }
        if complete || histories[vault] == nil { histories[vault] = moves }
        return (moves, complete)
    }

    private static func recipient(of tx: KaspaFullTransactionResponse) -> String? {
        tx.payload.flatMap { Data(hexString: $0) }.flatMap { WaitingPeriod.recipient(payload: $0) }
    }

    private static func move(_ tx: KaspaFullTransactionResponse, own: Set<String>, onHold: Set<String>) -> VaultMove {
        let from = (tx.inputs ?? []).compactMap { $0.previousOutpointAddress?.lowercased() }.filter { own.contains($0) }
        let landed = tx.outputs.filter { own.contains($0.scriptPublicKeyAddress?.lowercased() ?? "") }.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        guard !from.isEmpty else { return VaultMove(tx: tx, kind: .received, sompi: landed) }
        let first = tx.outputs.first?.amount ?? 0
        switch tx.kind {
        case .waitingHeld: return VaultMove(tx: tx, kind: .started, sompi: first, to: recipient(of: tx))
        case .waitingSent: return VaultMove(tx: tx, kind: .sent, sompi: first, to: tx.outputs.first?.scriptPublicKeyAddress?.lowercased())
        case .waitingCancelled: return VaultMove(tx: tx, kind: from.contains { onHold.contains($0) } ? .cancelled : .swept, sompi: first)
        case .waitingEscaped: return VaultMove(tx: tx, kind: .escaped, sompi: first)
        case .waitingBack: return VaultMove(tx: tx, kind: .back, sompi: first)
        default:
            return landed > 0 ? VaultMove(tx: tx, kind: .moved, sompi: landed)
                : VaultMove(tx: tx, kind: .sent, sompi: first, to: tx.outputs.first?.scriptPublicKeyAddress?.lowercased())
        }
    }

    // MARK: Which setup, and who pays (owner, 2026-12-15)

    static func removeGeneration(forWalletAddress address: String) {
        UserDefaults.standard.removeObject(forKey: payerKey(address))
        UserDefaults.standard.removeObject(forKey: takeOutKey(address))
        UserDefaults.standard.removeObject(forKey: returnsKey(address))
    }

    /// The most a first vault's backup can cost (owner, 2026-12-15): 35 data coins at their largest, their fees, the payment
    /// that fills the temporary address, and the first vault's marker. What the paying address must hold before setup goes on; about 10 KAS of it is what stays.
    nonisolated static let backupMostSompi: UInt64 = {
        let most = UInt64(VaultData.coins) * (VaultData.base + (1 << 24) - 1 + VaultPayment.usualFeeSompi) + VaultMarker.base + (1 << 24) - 1 + 2_000_000 + 5_000_000
        // up to the next tenth of a Kaspa, a number people can read
        return (most + 9_999_999) / 10_000_000 * 10_000_000
    }()

    /// What the payer of one more vault's backup coin must hold: 0.2 to 0.37 KAS goes, and the change left has to be large
    /// enough for the network to take (a tiny one costs too much storage mass).
    static let markerPayerSompi: UInt64 = 100_000_000

    private static func takeOutKey(_ account: String) -> String { "kachat_vault_take_out_\(account.lowercased())" }
    /// Returns keep a fresh address of their own: one shared with a Take Out tied the two together (audit 2026-12-20).
    private static func returnsKey(_ account: String) -> String { "kachat_vault_returns_\(account.lowercased())" }

    /// Where Take Out and the Safe Address's shortcut send Kaspa (owner, 2026-12-15: never the Chatting Address, which would
    /// tie it to the vault): a fresh quantum-protected address reserved for this alone, as a payment request's is, so
    /// Receive never shows it during the wait and it stays off Manage Addresses until the Kaspa lands. The one reserved
    /// last is given again until a withdrawal uses it, so opening the screen and leaving uses nothing up. Nil when none
    /// could be checked on chain.
    func freshTakeOutAddress(forReturns: Bool = false) async -> String? {
        load()
        guard let owner = account else { return nil }
        let key = forReturns ? Self.returnsKey(owner) : Self.takeOutKey(owner)
        if let saved = UserDefaults.standard.string(forKey: key), KaspaAddress.isValidOnActiveNetwork(saved),
           !holds.contains(where: { $0.to.lowercased() == saved.lowercased() }),
           ChatService.shared.cachedSpendingAddressUsedState(saved) != true {
            // coins that came back there by themselves leave no trace on this phone: a node says (audit 2026-12-17)
            // a failed read says nothing: never handed out again on it (audit 2026-12-17-2)
            let sompi = try? await held(on: saved)
            guard owner == account else { return nil }
            if sompi == 0 { return saved }
        }
        guard let fresh = await WalletManager.shared.reserveFreshSpendingAddresses(count: 1).first?.address, owner == account else { return nil }
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }

    /// Kaspa went to it: the next one is another.
    func usedTakeOutAddress(_ address: String) {
        guard let account else { return }
        for key in [Self.takeOutKey(account), Self.returnsKey(account)]
        where UserDefaults.standard.string(forKey: key)?.lowercased() == address.lowercased() {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private static func payerKey(_ account: String) -> String { "kachat_vault_payer_\(account.lowercased())" }

    /// The address picked to pay the backup: later vaults' markers are paid from it too while it holds enough.
    func rememberPayer(_ index: Int) {
        guard let account else { return }
        UserDefaults.standard.set(index, forKey: Self.payerKey(account))
    }

    /// What pays a marker or a repair: never the Chatting Address, so nothing ties it to a vault (owner, 2026-12-15). The
    /// address picked in setup when it holds at least `needed`, else the one holding the most, quantum or regular.
    private func payerIndex(needed: UInt64) async -> Int? {
        let manager = WalletManager.shared
        let chatting = manager.currentWallet?.publicAddress.lowercased()
        let list = await manager.getSpendingAddressList()
            .filter { $0.address.lowercased() != chatting && $0.balanceUnknown != true && $0.balanceSompi >= needed }
        let picked = account.flatMap { UserDefaults.standard.object(forKey: Self.payerKey($0)) as? Int }
        return (list.first { $0.index == picked } ?? list.max { $0.balanceSompi < $1.balanceSompi })?.index
    }

    /// The addresses that can pay a vault's coins in setup (owner, 2026-12-15): quantum-protected and regular, fullest first;
    /// never the Chatting Address.
    func backupPayers() async -> [SpendingAddressEntry] {
        let manager = WalletManager.shared
        let chatting = manager.currentWallet?.publicAddress.lowercased()
        return await manager.getSpendingAddressList()
            .filter { $0.address.lowercased() != chatting }
            .sorted { $0.balanceSompi > $1.balanceSompi }
    }

    enum BackupFailure: LocalizedError {
        case notEnough
        case notAllSent
        /// Paid, and not in a block yet.
        case stillWaiting
        case tooMany
        /// The account's own vaults turned up while a first one was being made.
        case foundEarlier
        /// Vaults whose backup is there and can't be read, or was written by a later K: never taken for none, or for a try given up
        /// (audit 2026-12-16 VA-6).
        case unreadable
        case madeWithNewer
        /// Every setup an account can have was used.
        case noSetupsLeft
        var errorDescription: String? {
            switch self {
            case .foundEarlier: return AppLocalization.string("K just found your earlier vaults on the Kaspa network. Close this to see them.")
            case .unreadable: return AppLocalization.string("K found your vaults' backup but couldn't read it. Try again in a moment.")
            case .madeWithNewer: return AppLocalization.string("This backup can't be read. It may have been made by a newer version of K.")
            case .noSetupsLeft: return AppLocalization.string("This account has used every vault setup it can have. Use another account for new Timed Vaults.")
            case .notEnough: return AppLocalization.string("That address doesn't hold enough. Pick another, or add Kaspa to it.")
            case .stillWaiting: return AppLocalization.string("The network is busy, and your payment isn't in yet. It isn't lost: try again and K keeps waiting for it, with nothing more to pay.")
            case .notAllSent: return AppLocalization.string("Not every part of the backup went out. Try again: what went is kept.")
            case .tooMany: return AppLocalization.string("You have as many vaults as K can keep. Delete an empty one first.")
            }
        }
    }

    /// The setup's keys kept on this phone, once its backup is on chain.
    private func keep(_ keys: VaultRecovery.Keys, setup: Int) {
        guard let account else { return }
        VaultRecovery.setKeys(keys, account: account, generation: setup)
        unfinished["\(setup)"] = nil
        save()
        objectWillChange.send()
    }

    /// Where a vault's coins go back to (never the Chatting Address): a fresh quantum-protected address when one paid, else
    /// the regular address that paid, else the regular one holding the most. Ask once per batch, so all of it lands together.
    func homeForReturns(payer: Int? = nil) async -> String? {
        let manager = WalletManager.shared
        let picked = payer ?? account.flatMap { UserDefaults.standard.object(forKey: Self.payerKey($0)) as? Int }
        let chatting = manager.currentWallet?.publicAddress.lowercased()
        let regular = await manager.getSpendingAddressList().filter { !$0.isQuantum && $0.address.lowercased() != chatting }
        if let picked, !WalletManager.isQuantumIndex(picked), let paid = regular.first(where: { $0.index == picked }) { return paid.address }
        // a payer nobody remembers (K was reinstalled) too: never the fullest regular address, which tied it all together (audit 2026-12-17)
        if (picked.map { WalletManager.isQuantumIndex($0) } ?? true) || regular.isEmpty {
            if let fresh = await freshTakeOutAddress(forReturns: true) { return fresh }
            // none could be checked right now: tried again later, never a regular one instead
            if manager.spendingAddress(at: WalletManager.quantumIndexBase) != nil { return nil }
        }
        return regular.max(by: { $0.balanceSompi < $1.balanceSompi })?.address ?? manager.spendingAddress(at: 0)
    }

    // MARK: The temporary paying address (owner, 2026-12-15: a quantum address can pay too)

    /// The data coins go out as 35 transactions, each showing its payer's key, so they're paid from one temporary KIP-22
    /// address made from the words (per setup), funded by a single payment from the address picked: that one shows one
    /// ordinary send. What's left on it comes back after.
    private static func fundKey(root: Data, generation: Int) -> Data { CovenantKeys.derive(root, "vault:fund:\(generation)", 32) }

    private func fund(root: Data, generation: Int) -> (address: String, key: Data, redeem: Data)? {
        let key = Self.fundKey(root: root, generation: generation)
        guard let shown = WaitingPeriod.publicKey(key) else { return nil }
        let redeem = Data([0x20]) + shown + Data([0xac])
        guard let address = KachatNamesService.p2shAddress(script: KachatNames.Codec.p2shScript(redeem)) else { return nil }
        return (address, key, redeem)
    }

    func held(on address: String) async throws -> UInt64 {
        try await ChatService.shared.nodeAnsweredUtxos([address]).filter { $0.isPlainSpendable }.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
    }

    /// What's left on the temporary address back home, quietly. `home` is worked out (a fresh quantum address may be handed
    /// out) only when there's something to send.
    private func emptyFund(root: Data, generation: Int, home: String? = nil, payer: Int? = nil) async -> UInt64 {
        guard let fund = fund(root: root, generation: generation),
              let coins = try? await ChatService.shared.nodeAnsweredUtxos([fund.address]).filter({ $0.isPlainSpendable && !isSpentHere(Self.name($0)) }) else { return 0 }
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        guard total > 3_000_000 else { return 0 }
        var target = home
        if target == nil { target = await homeForReturns(payer: payer) }
        guard let home = target else { return 0 }
        return await giveBack(coins, key: fund.key, redeem: fund.redeem, from: fund.address, to: home)
    }

    /// Coins on one of the vault's own KIP-22 addresses back to `home`, all of them less the fee, and what comes back.
    func returnTransaction(_ coins: [UTXO], key: Data, redeem: Data, from address: String, to home: String,
                                   score: UInt64?) throws -> (transaction: KaspaRpcTransaction, sompi: UInt64) {
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        guard let from = KaspaAddress.scriptPublicKey(from: address), let destination = KaspaAddress.scriptPublicKey(from: home) else { throw KasiaError.invalidAddress }
        // what the builder charges a send of everything: worked out from a trial, it paid six times that (audit 2026-12-16 MON-6)
        let fee = KasiaTransactionBuilder.estimateSendAllFee(utxos: coins, payload: Data(), recipientScriptPubKey: destination, senderScriptPubKey: from,
                                                             virtualDaaScore: score, signatureScriptSize: KasiaTransactionBuilder.kip22SignatureScriptSize)
        guard total > fee else { throw WaitingPeriod.Failure.notEnough }
        let transaction = try KasiaTransactionBuilder.buildPlainTransferTx(from: address, to: home, amount: total - fee, senderPrivateKey: key, utxos: coins,
                                                                           manualUtxos: coins, virtualDaaScore: score, senderRedeemScript: redeem)
        return (transaction, transaction.outputs.first?.value ?? 0)
    }

    /// Before one of those goes: neither K's Received check nor the push extension announces it (owner, 2026-12-15: one notice
    /// says what a deleted vault gave back).
    private func keepQuiet(_ transaction: KaspaRpcTransaction) {
        let txId = KasiaTransactionBuilder.computeTransactionId(transaction).lowercased()
        AddressActivityNotifier.shared.markOwnTransaction(txId)
        QuietReceives.note(txId)
    }

    /// Sent by itself: what a delete couldn't finish. Returns what came back, in sompi.
    @discardableResult
    func giveBack(_ coins: [UTXO], key: Data, redeem: Data, from address: String, to home: String) async -> UInt64 {
        do {
            let made = try returnTransaction(coins, key: key, redeem: redeem, from: address, to: home,
                                             score: await NodePoolService.shared.currentVirtualDaaScore())
            keepQuiet(made.transaction)
            _ = try await submit(made.transaction, leaves: false)
            // listed until the network takes it: not sent again meanwhile
            markSpent(made.transaction)
            return made.sompi
        } catch {
            AppLog.log("[Vault] coin not given back: %@", error.localizedDescription)
            return 0
        }
    }

    /// A coin spent here, until the network stops listing it.
    private func markSpent(_ transaction: KaspaRpcTransaction) {
        for input in transaction.inputs {
            let name = "\(input.previousOutpoint.transactionId.lowercased()):\(input.previousOutpoint.index)"
            spentHere.insert(name)
            movedAt[name] = Date()
        }
    }

    /// One notice for everything a deleted vault gave back (owner, 2026-12-15), in the bell and as a notification.
    /// `rings`: not when the person just watched it happen.
    /// `neverMade`: it was a setup that stopped halfway.
    private func announceReturned(_ sompi: UInt64, rings: Bool = true, neverMade: Bool = false) {
        guard sompi > 0 else { return }
        let amount = "\(KaspaUnit.plain(sompi)) \(KaspaUnit.symbol)"
        let title = AppLocalization.string(neverMade ? "Vault Backup" : "Timed Vault Deleted")
        let body = String(format: AppLocalization.string(neverMade ? "%@ came back from a Timed Vault you didn't finish making." : "%@ came back from your deleted Timed Vault."), amount)
        let id = "vault-returned-\(UUID().uuidString)"
        GlobalNotificationCenter.shared.record(id: id, source: .wallet, title: title, body: body,
                                               timestamp: Int64(Date().timeIntervalSince1970 * 1000), targetId: Covenants.bellTarget)
        guard rings, AppSettings.load().notificationsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = AppSettings.load().incomingNotificationSoundEnabled ? .default : nil
        content.threadIdentifier = Self.threadId
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: NotificationPrivacy.inApp(content), trigger: nil))
    }

    // MARK: Marker coins

    private struct Marker {
        let slot: Int
        let closed: Bool
        let coin: UTXO
        /// Nil: an amount that names no vault, anyone's coin.
        let vault: VaultID?
    }

    /// Every coin on one setup's marker addresses, open and closed.
    private func readMarkers(root: Data, generation: Int) async throws -> [Marker] {
        var placeOf: [String: (slot: Int, closed: Bool)] = [:]
        for slot in 0..<VaultMarker.slots {
            for closed in [false, true] {
                if let address = VaultMarker.address(root: root, generation: generation, slot: slot, closed: closed) { placeOf[address.lowercased()] = (slot, closed) }
            }
        }
        let read = try await ChatService.shared.nodeAnsweredUtxos(Array(placeOf.keys))
        var found: [Marker] = []
        for (address, coins) in UTXOsByAddress.group(read, asked: Array(placeOf.keys)) {
            guard let place = placeOf[address] else { continue }
            for coin in coins where coin.isPlainSpendable {
                found.append(Marker(slot: place.slot, closed: place.closed, coin: coin,
                                    vault: VaultMarker.vault(amount: coin.amount, root: root, generation: generation, slot: place.slot, closed: place.closed)))
            }
        }
        return found
    }

    /// The vaults a setup's marker coins name, the oldest at each place first (`isFirst`), a few of each: a stranger's coin there can
    /// read as one too (audit 2026-12-16 V1).
    private static func candidates(_ markers: [Marker]) -> [(vault: VaultID, isFirst: Bool)] {
        var found: [(vault: VaultID, isFirst: Bool)] = []
        var count: [String: Int] = [:]
        for marker in markers.sorted(by: { $0.coin.blockDaaScore < $1.coin.blockDaaScore }) {
            guard let vault = marker.vault else { continue }
            let place = "\(marker.slot):\(marker.closed)"
            let before = count[place] ?? 0
            count[place] = before + 1
            if before < 8, !found.contains(where: { $0.vault == vault }) { found.append((vault, before == 0)) }
        }
        return found
    }

    /// Vaults of a setup this phone has that it doesn't know: made on another phone, or missed by a node that was behind when they were
    /// looked for. On the list, where their coins are (audit 2026-12-16 VA-3). True when there was one.
    @discardableResult
    private func adopt(_ markers: [Marker], setup: Int, root: Data) async throws -> Bool {
        guard let owner = account, let keys = keys(setup) else { return false }
        var isNew = false
        // one deleted here is left out while its coin is on its way back; after that another phone put it there again, and it
        // counts once it holds Kaspa (audit 2026-12-16 VR-4)
        for (vault, isFirst) in Self.candidates(markers) where !vaults.contains(vault) && !owedMarkers.contains(vault.raw) {
            if let at = notVaults[vault.raw], Date().timeIntervalSince(at) < 3_600 { continue }
            let rules = await Self.rules(vault, keys: keys, root: root)
            guard owner == account, !rules.isEmpty else { throw Failure.signedOut }
            let found = try await contents(of: rules)
            guard owner == account else { throw Failure.signedOut }
            guard !vaults.contains(vault) else { continue }
            // beside a vault already here, only one with Kaspa in it is believed
            guard !found.isEmpty || (isFirst && !deleted.contains(vault.raw) && !vaults.contains { $0.generation == setup && $0.slot == vault.slot }) else {
                notVaults[vault.raw] = Date()
                continue
            }
            deleted.remove(vault.raw)
            chains[vault] = rules
            current["\(vault.raw)"] = found.last
            unread.insert(vault.raw)
            vaults = (vaults + [vault]).sorted()
            save()
            isNew = true
            AppLog.log("[Vault] found one made elsewhere, at %d", found.last)
            Task { await PushNotificationManager.shared.updateWatchedAddresses() }
        }
        return isNew
    }
    private static func rules(_ vault: VaultID, keys: VaultRecovery.Keys, root: Data) async -> [WaitingPeriod] {
        await Task.detached(priority: .userInitiated) {
            WaitingPeriod.chain(root: root, vault: vault, recoveryKey: keys.recovery, safeKey: keys.safe, trusted: keys.trusted)
        }.value
    }

    /// Whether the account's words would bring every vault back: each has its marker coin on chain, and every
    /// setup its data coins. Anything missing is said (`needsBackup`), never paid for by itself. Looked at on every `run` until it's all
    /// there, then every ten minutes (an earlier setup's, every hour), and every ten once something is missing.
    func checkBackup() async {
        guard !Self.isFake, !isMarking, !isActing, let owner = account, let root = CovenantKeys.root() else { return }
        isMarking = true
        defer { isMarking = false }
        var older: [(index: Int, setup: Int, coins: [UTXO])] = []
        for setup in VaultRecovery.setups(account: owner).keys.sorted() {
            if let look = backupLooks[setup], Date().timeIntervalSince(look.at) < Self.pause(look, isInUse: setup == generation) { continue }
            guard let coins = try? await readMarkers(root: root, generation: setup), let keys = keys(setup),
                  let data = try? await readData(root: root, generation: setup), owner == account, !isActing else { return }
            _ = try? await adopt(coins, setup: setup, root: root)
            guard owner == account, !isActing else { return }
            var look = BackupLook()
            var missing = false
            for vault in all where vault.generation == setup {
                if coins.contains(where: { $0.vault == vault }) {
                    missingMarkers.remove(vault)
                } else if Date().timeIntervalSince(markerSentAt[vault] ?? .distantPast) > 600 {
                    missing = true
                    missingMarkers.insert(vault)
                } else {
                    look.isSettling = true
                }
            }
            let expected = VaultData.encode(keys, root: root, generation: setup) ?? []
            for index in expected.indices {
                let held = (data.coins[index] ?? []).filter { VaultData.isInRange($0) }
                guard let own = held.filter({ $0.amount == expected[index] }).map(\.blockDaaScore).min() else {
                    if Date().timeIntervalSince(dataSentAt[setup * 100 + index] ?? .distantPast) > 600 { missing = true } else { look.isSettling = true }
                    continue
                }
                // a stranger's coin there before ours, where a restore looks first: out of the way (audit 2026-12-16 V1)
                let before = held.filter { $0.amount != expected[index] && $0.blockDaaScore <= own && !isSpentHere(Self.name($0)) }
                if !before.isEmpty { older.append((index, setup, before)) }
            }
            let these = all.filter { $0.generation == setup }.map(\.raw)
            if !missing, !look.isSettling { backedUp.formUnion(these) } else if missing { backedUp.subtract(these) }
            look.isGone = data.coins.isEmpty && missing
            if missing { look.since = backupLooks[setup]?.since ?? Date() }
            backupLooks[setup] = look
        }
        let needs = backupLooks.values.contains { $0.isSure && !$0.isGone }
        // its button resets the setup in use
        let gone = backupLooks[generation].map { $0.isSure && $0.isGone } ?? false
        if needsBackup != needs { needsBackup = needs }
        if isBackupGone != gone { isBackupGone = gone }
        guard !older.isEmpty, let home = await homeForReturns(), owner == account, !isActing else { return }
        for (index, setup, coins) in older {
            guard let redeem = VaultData.redeem(root: root, generation: setup, coin: index), let address = VaultData.address(root: root, generation: setup, coin: index) else { continue }
            _ = await giveBack(coins, key: VaultData.key(root: root, generation: setup, coin: index), redeem: redeem, from: address, to: home)
            guard owner == account, !isActing else { return }
        }
    }

    /// How long a look at the backup holds.
    private static func pause(_ look: BackupLook, isInUse: Bool) -> TimeInterval {
        if look.since != nil { return look.isSure ? 600 : 0 }
        return look.isSettling ? 0 : isInUse ? 600 : 3_600
    }

    // MARK: A setup that stopped halfway (audit 2026-12-16 VA-4)

    /// Its coins found all there after all, or on their way back once nobody is at it any more.
    private func settleUnfinished() async {
        guard !Self.isFake, !isActing, !isSettingUp, let owner = account, let root = CovenantKeys.root() else { return }
        for (key, since) in unfinished {
            guard let setup = Int(key), VaultRecovery.setups(account: owner)[setup] == nil else {
                unfinished[key] = nil
                save()
                continue
            }
            guard let data = try? await readData(root: root, generation: setup) else { continue }
            let reading = await Self.reading(data.coins, root: root, generation: setup)
            guard owner == account, !isActing, !isSettingUp else { return }
            if case .keys(let keys) = reading {
                VaultRecovery.setKeys(keys, account: owner, generation: setup)
                unfinished[key] = nil
                save()
                objectWillChange.send()
            } else if Date().timeIntervalSince1970 - since > 600 {
                // what it was paid with isn't there yet
                if let fund = fund(root: root, generation: setup), await isFundingComing(to: fund.address) { continue }
                guard owner == account, !isActing, !isSettingUp else { return }
                giveUp(setup)
            }
        }
    }

    /// Kaspa on the temporary address of a setup that's over: a payment a busy network let in long after the try was given up (2026-12-17:
    /// one still waited an hour later). Once an hour, one question to a node, and it comes back.
    private func checkFunds() async {
        guard !Self.isFake, !isActing, !isSettingUp, generation > 0, Date().timeIntervalSince(fundsCheckedAt ?? .distantPast) > 3_600,
              let owner = account, let root = CovenantKeys.root() else { return }
        let kept = VaultRecovery.setups(account: owner)
        var setupOf: [String: Int] = [:]
        for setup in 0..<min(generation, VaultData.generations) where kept[setup] == nil && !owedSetups.contains(setup) && unfinished["\(setup)"] == nil {
            if let fund = fund(root: root, generation: setup) { setupOf[fund.address.lowercased()] = setup }
        }
        guard !setupOf.isEmpty, let coins = try? await ChatService.shared.nodeAnsweredUtxos(Array(setupOf.keys)),
              let score = await NodePoolService.shared.currentVirtualDaaScore(), owner == account, !isActing, !isSettingUp else { return }
        fundsCheckedAt = Date()
        for (address, held) in UTXOsByAddress.group(coins, asked: Array(setupOf.keys)) {
            guard let setup = setupOf[address], held.filter(\.isPlainSpendable).reduce(UInt64(0), { $0.addingSaturated($1.amount) }) > 3_000_000,
                  // half an hour old: another phone with the same words may be making its backup there right now
                  held.allSatisfy({ $0.blockDaaScore > 0 && $0.blockDaaScore.addingSaturated(18_000) < score }) else { continue }
            owedSetups.insert(setup)
            stopped.insert(setup)
            save()
        }
    }

    /// No vault was ever made with it: its coins come back (`settleReturns`), and the next one is another.
    private func giveUp(_ setup: Int) {
        guard let owner = account else { return }
        unfinished["\(setup)"] = nil
        owedSetups.insert(setup)
        stopped.insert(setup)
        if setup == generation { VaultRecovery.setGeneration(setup + 1, account: owner) }
        dataSentAt = [:]
        save()
    }

    /// What the paying address must hold for a setup to go on: less what a try that stopped left on the temporary address. Coins of
    /// one that went further belong to a phrase nobody has any more, and are sent back at once.
    func backupNeeds() async -> UInt64 {
        (await leastNeeded()).addingSaturated(await busyExtra(payments: VaultData.coins + 1))
    }
    private func leastNeeded() async -> UInt64 {
        load()
        let setup = generation
        guard let owner = account, let root = CovenantKeys.root(), unfinished["\(setup)"] != nil,
              let data = try? await readData(root: root, generation: setup), owner == account else { return Self.backupMostSompi }
        if !data.coins.isEmpty {
            let reading = await Self.reading(data.coins, root: root, generation: setup)
            guard owner == account, unfinished["\(setup)"] != nil, !isActing else { return Self.backupMostSompi }
            if case .keys = reading { return Self.backupMostSompi }
            giveUp(setup)
            Task { await run() }
            return Self.backupMostSompi
        }
        guard let fund = fund(root: root, generation: setup), let coming = try? await onItsWay(to: fund.address),
              let left = try? await held(on: fund.address).addingSaturated(coming) else { return Self.backupMostSompi }
        return max(Self.backupMostSompi > left ? Self.backupMostSompi - left : 0, Self.markerPayerSompi)
    }

    /// Deleted vaults' marker coins, and everything of the setups let go of (data coins, markers, the temporary address), back to
    /// one address: tried again on every `run` until none is left on chain. One notice a pass.
    func settleReturns() async {
        guard !Self.isFake, !isSettling, !isActing, let owner = account, let root = CovenantKeys.root() else { return }
        isSettling = true
        defer { isSettling = false }
        // no vault left but Kaspa on the Safe Address: once it's out, the setup goes
        for setup in safeFirst {
            // the setup in use stays until its reset (owner, 2026-12-16)
            if setup == generation || all.contains(where: { $0.generation == setup }) { safeFirst.remove(setup) }
            // only once a node said its Safe Addresses are empty: with its keys not read (yet), `safeHeld` says 0 without asking,
            // and a release would give back the backup of Kaspa still there (audit 2026-12-20)
            else if keys(setup) != nil, let held = await safeHeld(setup), held == 0, owner == account { release(setup) }
            guard owner == account else { return }
        }
        var home: String?
        var returned: UInt64 = 0
        var fromStopped: UInt64 = 0
        func giveBackMarker(_ marker: Marker, _ setup: Int) async {
            if home == nil { home = await homeForReturns() }
            guard owner == account, let home, !isSpentHere(Self.name(marker.coin)), marker.coin.amount > 3_000_000,
                  let redeem = VaultMarker.redeem(root: root, generation: setup, slot: marker.slot, closed: marker.closed),
                  let address = VaultMarker.address(root: root, generation: setup, slot: marker.slot, closed: marker.closed) else { return }
            returned = returned.addingSaturated(await giveBack([marker.coin], key: VaultMarker.key(root: root, generation: setup, slot: marker.slot, closed: marker.closed),
                                                               redeem: redeem, from: address, to: home))
        }
        for setup in Set(owedMarkers.map { VaultID(raw: $0).generation }) {
            guard let coins = try? await readMarkers(root: root, generation: setup), owner == account else { continue }
            for raw in owedMarkers where VaultID(raw: raw).generation == setup {
                let own = coins.filter { $0.vault?.raw == raw }
                // none: back already, unless it was sent or moved a moment ago
                if own.isEmpty, Date().timeIntervalSince(markerSentAt[VaultID(raw: raw)] ?? .distantPast) > 600 { owedMarkers.remove(raw) }
                for marker in own { await giveBackMarker(marker, setup) }
                guard owner == account else { return }
            }
        }
        for setup in owedSetups {
            guard let coins = try? await readMarkers(root: root, generation: setup), let data = try? await readData(root: root, generation: setup),
                  let fund = fund(root: root, generation: setup), let onFund = try? await held(on: fund.address), owner == account else { continue }
            // finished after all, on another phone: it's a vault's backup, not a try to give back (audit 2026-12-17 V6)
            if stopped.contains(setup) {
                var isWhole = Self.isMostlyThere(data) && coins.contains { $0.vault != nil }
                if !isWhole, case .keys = await Self.reading(data.coins, root: root, generation: setup) { isWhole = true }
                guard owner == account else { return }
                if isWhole {
                    owedSetups.remove(setup)
                    stopped.remove(setup)
                    restoreLook = VaultLook()
                    save()
                    continue
                }
            }
            let isComing = await isFundingComing(to: fund.address)
            guard owner == account else { return }
            let markers = coins.filter { $0.coin.amount > 3_000_000 }
            // a stranger's speck that can't be moved never keeps it open
            let dataLeft = data.coins.filter { $0.value.reduce(UInt64(0)) { $0.addingSaturated($1.amount) } > 3_000_000 }
            let before = returned
            defer {
                if stopped.contains(setup) {
                    fromStopped = fromStopped.addingSaturated(returned - before)
                    returned = before
                }
            }
            if markers.isEmpty, dataLeft.isEmpty, onFund <= 3_000_000, !isComing {
                owedSetups.remove(setup)
                deleted = deleted.filter { VaultID(raw: $0).generation != setup }
                continue
            }
            for marker in markers { await giveBackMarker(marker, setup) }
            if home == nil { home = await homeForReturns() }
            guard owner == account, let target = home else { return }
            returned = returned.addingSaturated(await emptyFund(root: root, generation: setup, home: target))
            for (index, held) in dataLeft {
                let left = held.filter { !isSpentHere(Self.name($0)) }
                guard owner == account, !left.isEmpty, let redeem = VaultData.redeem(root: root, generation: setup, coin: index),
                      let address = VaultData.address(root: root, generation: setup, coin: index) else { continue }
                returned = returned.addingSaturated(await giveBack(left, key: VaultData.key(root: root, generation: setup, coin: index),
                                                                   redeem: redeem, from: address, to: target))
            }
        }
        guard owner == account else { return }
        stopped.formIntersection(owedSetups)
        save()
        announceReturned(returned)
        announceReturned(fromStopped, neverMade: true)
    }

    // MARK: Restoring (owner, 2026-12-15): from the account's words and the UTXO set alone

    /// Scan for Past Vaults (owner, 2026-12-16): looks now, whenever it last did. Throws when no node answered.
    func scanForPast() async throws -> VaultScanResult {
        load()
        guard let owner = account else { throw Failure.signedOut }
        guard VaultRecovery.setups(account: owner).isEmpty else { return vaults.isEmpty ? .nothing : .found }
        let found = try await restoreFromData()
        guard owner == account else { throw Failure.signedOut }
        hasLooked = true
        let result = found ? VaultScanResult.found : try await noteUnfinishedSetups()
        if result == .found || result == .returning { Task { await run() } }
        return result
    }

    /// A backup another phone, or K before it was deleted here, stopped paying for halfway (owner, 2026-12-17): this phone has no
    /// note of it (`unfinished`), so its coins and what its temporary address holds are looked for, and come back
    /// (`settleReturns`). Only when asked to scan, and half an hour after the last of it: another phone may be at it now.
    private func noteUnfinishedSetups() async throws -> VaultScanResult {
        guard let owner = account, let root = CovenantKeys.root() else { throw Failure.signedOut }
        var setupOf: [String: Int] = [:]
        for setup in 0..<VaultData.generations where !owedSetups.contains(setup) && unfinished["\(setup)"] == nil {
            for coin in 0..<3 { if let address = VaultData.address(root: root, generation: setup, coin: coin) { setupOf[address.lowercased()] = setup } }
            if let fund = fund(root: root, generation: setup) { setupOf[fund.address.lowercased()] = setup }
        }
        let first = try await ChatService.shared.nodeAnsweredUtxos(Array(setupOf.keys))
        let there = Set(UTXOsByAddress.group(first, asked: Array(setupOf.keys)).compactMap { $0.value.contains { $0.isPlainSpendable } ? setupOf[$0.key] : nil })
        var isRecent = false
        if !there.isEmpty {
            guard let score = await NodePoolService.shared.currentVirtualDaaScore() else { throw ActionFailure.noNode }
            for setup in there.sorted() {
                let data = try await readData(root: root, generation: setup)
                let markers = try await readMarkers(root: root, generation: setup)
                guard let fund = fund(root: root, generation: setup) else { continue }
                let onFund = try await ChatService.shared.nodeAnsweredUtxos([fund.address]).filter { $0.isPlainSpendable }
                let coins = data.coins.values.flatMap { $0 } + onFund
                // a stranger's speck isn't a backup
                guard coins.reduce(UInt64(0), { $0.addingSaturated($1.amount) }) > 3_000_000 else { continue }
                // a vault is only made once all 35 are out: with a marker that names one, or with all of them there, it's never this
                guard !markers.contains(where: { $0.vault != nil }) else { continue }
                if !data.coins.isEmpty {
                    guard await Self.reading(data.coins, root: root, generation: setup) == .incomplete else { continue }
                }
                // most of it there could be a finished one that lost a piece: only when no marker was ever sent, and the history says so
                if Self.isMostlyThere(data) {
                    let places = (0..<VaultMarker.slots).flatMap { slot in
                        [false, true].compactMap { VaultMarker.address(root: root, generation: setup, slot: slot, closed: $0) }
                    }
                    guard let activity = await AddressActivityService.lastActivity(for: places) else { throw ActionFailure.noNode }
                    guard activity.isEmpty else { continue }
                }
                guard owner == account, !isActing, !isSettingUp else { throw Failure.signedOut }
                guard coins.allSatisfy({ $0.blockDaaScore > 0 && $0.blockDaaScore.addingSaturated(18_000) < score }) else {
                    isRecent = true
                    continue
                }
                AppLog.log("[Vault] scan: setup %d was never finished (%d data coins), given back", setup, data.coins.count)
                giveUp(setup)
            }
        }
        guard owner == account else { throw Failure.signedOut }
        if !stopped.isEmpty || !unfinished.isEmpty { return .returning }
        return isRecent ? .recent : .nothing
    }

    /// Every setup whose data coins are all there: its keys and Trusted Address, then the vaults its markers name, each put where
    /// its coins are. The newest is the one in use. Nothing is kept unless all of it could be read. False when this account has none;
    /// throws when it has some K can't read (`BackupFailure`).
    func restoreFromData() async throws -> Bool {
        load()
        guard let owner = account, let root = CovenantKeys.root() else { throw Failure.signedOut }
        // one read says which setups there are: their first coins (three, as one may be gone)
        var setupOf: [String: Int] = [:]
        for setup in 0..<VaultData.generations where !owedSetups.contains(setup) {
            for coin in 0..<3 { if let address = VaultData.address(root: root, generation: setup, coin: coin) { setupOf[address.lowercased()] = setup } }
        }
        let first = try await ChatService.shared.nodeAnsweredUtxos(Array(setupOf.keys))
        let there = Set(UTXOsByAddress.group(first, asked: Array(setupOf.keys)).compactMap { $0.value.isEmpty ? nil : setupOf[$0.key] }).sorted()
        guard owner == account, !there.isEmpty else { return false }
        var setups: [Int: VaultRecovery.Keys] = [:]
        var open: Set<VaultID> = []
        var places: [VaultID: Int] = [:]
        var made: [VaultID: [WaitingPeriod]] = [:]
        var isUnreadable = false
        for setup in there {
            let data = try await readData(root: root, generation: setup)
            let reading = await Self.reading(data.coins, root: root, generation: setup)
            guard owner == account else { return false }
            let markers = try await readMarkers(root: root, generation: setup)
            guard owner == account else { return false }
            let keys: VaultRecovery.Keys
            switch reading {
            case .keys(let found): keys = found
            case .newer: throw BackupFailure.madeWithNewer
            // of contracts K doesn't have any more (testnet)
            case .older: continue
            case .incomplete, .unreadable:
                // a vault is only made once all of them are out: with one, it's no try given up
                if Self.isMostlyThere(data), markers.contains(where: { $0.vault != nil }) { isUnreadable = true }
                AppLog.log("[Vault] restore: setup %d has %d of %d data coins, unread", setup, data.coins.count, VaultData.coins)
                continue
            }
            setups[setup] = keys
            // every one of them: a stranger's may be listed, empty, but none of the account's own is ever left out
            for (vault, _) in Self.candidates(markers) where !owedMarkers.contains(vault.raw) {
                let rules = await Self.rules(vault, keys: keys, root: root)
                guard owner == account, !rules.isEmpty else { throw Failure.signedOut }
                let found = try await contents(of: rules)
                guard owner == account else { throw Failure.signedOut }
                if found.isEmpty, deleted.contains(vault.raw) { continue }
                open.insert(vault)
                places[vault] = found.last
                made[vault] = rules
            }
        }
        guard let newest = setups.keys.max() else {
            if isUnreadable { throw BackupFailure.unreadable }
            return false
        }
        // the ones that could be read are kept; that others are there is said, never left out in silence (audit 2026-12-31)
        if isUnreadable {
            GlobalNotificationCenter.shared.record(
                id: "vault-unread-backup", source: .wallet, title: AppLocalization.string("Some Timed Vaults Couldn't Be Read"),
                body: AppLocalization.string("K found the backup of more Timed Vaults than it could bring back: part of it is missing on the network. If another phone still has them, use them from there."),
                timestamp: Int64(Date().timeIntervalSince1970 * 1000), targetId: Covenants.bellTarget
            )
        }
        for (setup, keys) in setups {
            VaultRecovery.setKeys(keys, account: owner, generation: setup)
            unfinished["\(setup)"] = nil
        }
        VaultRecovery.setGeneration(newest, account: owner)
        vaults = open.sorted()
        deleted.subtract(open.map(\.raw))
        chains.merge(made) { _, new in new }
        for (vault, index) in places { current["\(vault.raw)"] = index }
        // what holds Kaspa is all found now, from any full node: each vault's own, on hold, and on Safe Addresses. Who a
        // withdrawal was for, and how far an empty vault had got, come from the histories, if there still are any
        unread.formUnion(open.map(\.raw))
        save()
        Task { await PushNotificationManager.shared.updateWatchedAddresses() }
        return true
    }

    // MARK: Data coins (owner, 2026-12-15)

    private struct DataCoins { var coins: [Int: [UTXO]] = [:] }

    /// More than half of a setup's places hold a coin that could be its own. Anyone can send a few to the addresses of one long gone,
    /// which must never stand in the way of a new one (audit 2026-12-16 VR-2).
    private static func isMostlyThere(_ data: DataCoins) -> Bool {
        data.coins.values.filter { $0.contains { VaultData.isInRange($0) } }.count > VaultData.coins / 2
    }

    /// One generation's data coins on chain, by their place, strangers' coins there too.
    private func readData(root: Data, generation: Int) async throws -> DataCoins {
        var indexOf: [String: Int] = [:]
        for index in 0..<VaultData.coins {
            if let address = VaultData.address(root: root, generation: generation, coin: index) { indexOf[address.lowercased()] = index }
        }
        let read = try await ChatService.shared.nodeAnsweredUtxos(Array(indexOf.keys))
        var found = DataCoins()
        for (address, held) in UTXOsByAddress.group(read, asked: Array(indexOf.keys)) {
            guard let index = indexOf[address] else { continue }
            let usable = held.filter { $0.isPlainSpendable }
            if !usable.isEmpty { found.coins[index] = usable }
        }
        return found
    }

    /// What they say: each place's coins oldest first, and the others tried when those say nothing, as anyone can send one there
    /// (audit 2026-12-16 V1).
    private static func reading(_ coins: [Int: [UTXO]], root: Data, generation: Int) async -> VaultData.Reading {
        let amounts: [[UInt64]] = (0..<VaultData.coins).map { index in
            let held = (coins[index] ?? []).filter { VaultData.isInRange($0) }.sorted { $0.blockDaaScore < $1.blockDaaScore }
            return held.prefix(16).map { $0.amount }
        }
        return await Task.detached(priority: .userInitiated) { VaultData.read(amounts, root: root, generation: generation) }.value
    }

    // MARK: Actions (owner, 2026-12-15): everything that goes on chain has its Review first, then shows each transaction

    enum ActionFailure: LocalizedError {
        case holdsKaspa
        case noNode
        case nothingToMove
        case notEmpty
        case safeHoldsKaspa
        case unknownRecipient
        /// Kaspa a node showed here before is gone, and where it went isn't known: that node, or this one, is behind.
        case notSeenLeaving
        /// A withdrawal on hold is for this vault (owner, 2026-12-16): deleted, its Kaspa would arrive where K no longer looks.
        case expected
        var errorDescription: String? {
            switch self {
            case .expected: return AppLocalization.string("A withdrawal from a Timed Vault is on its way to this vault. Wait until it arrives, or cancel it first.")
            case .holdsKaspa: return AppLocalization.string("This vault holds Kaspa or has a withdrawal waiting. Move it out first.")
            case .noNode: return AppLocalization.string("No Kaspa node answered. Try again in a moment.")
            case .nothingToMove: return AppLocalization.string("There's no Kaspa here to move.")
            case .unknownRecipient: return AppLocalization.string("K can't find who this was for. Put it back in the vault, then send it again.")
            case .notSeenLeaving: return AppLocalization.string("Kaspa that was in this vault is gone, and K hasn't found where it went yet. Pull down to refresh, then try again.")
            case .safeHoldsKaspa: return AppLocalization.string("This vault's Safe Address still holds Kaspa. Move it out first.")
            case .notEmpty: return AppLocalization.string("Your vaults or your Safe Address still hold Kaspa. Move it all out first.")
            }
        }
    }

    /// From the swipe to the last transaction: the loop, the repairs and the returns keep away.
    func beginAction() { isActing = true }
    func endAction() {
        isActing = false
        for setup in backupLooks.keys { backupLooks[setup]?.at = .distantPast }
        save()
        NotificationCenter.default.post(name: .ownAddressActivity, object: nil)
        Task {
            await PushNotificationManager.shared.updateWatchedAddresses()
            await run()
        }
    }

    /// One transaction already signed: exactly the one the Review showed.
    func step(_ group: Int, _ transaction: KaspaRpcTransaction, owner: String, leaves: Bool, quiet: Bool = false, stops: String? = nil,
                      then: @escaping @MainActor (String) -> Void = { _ in }) -> VaultPlan.Step {
        VaultPlan.Step(group: group) { [weak self] in
            guard let self, self.account == owner else { throw Failure.signedOut }
            if quiet { self.keepQuiet(transaction) }
            // stamped and saved before it goes: refused or unanswered, the hold still never leaves by itself (audit 2026-12-20 M10)
            if let stops {
                self.update(stops) { $0.stopTriedAt = Date() }
                self.forgetReminder(stops)
            }
            let before = self.spentHere
            self.markSpent(transaction)
            do {
                let txId = try await self.submit(transaction, leaves: leaves)
                guard self.account == owner else { return txId }
                then(txId)
                return txId
            } catch {
                if self.account == owner, !(error is SendOutcomeUnknownError) { self.spentHere = before }
                throw error
            }
        }
    }

    private static func short(_ vault: VaultID) -> String { WaitingPeriodText.title(vault.wait) }

    /// What the network asks of a transaction that shouldn't wait, sompi a gram, as a node says: 0, the least, when none does. In a
    /// rush, a cancel at the least could still be waiting when the withdrawal leaves (audit 2026-12-16 VA-8).
    func urgentRate() async -> Double {
        guard let rate = try? await NodePoolService.shared.feeEstimate().priority.feerate, rate.isFinite, rate >= 0 else { return 0 }
        // the contracts cap what it comes to (audit 2026-12-17 V5: one above this read as the least)
        return min(rate, KachatNames.maxFeerate)
    }

    /// What gets a transaction in within about `seconds`, sompi for each gram of its larger mass: 0, the least, when the network is quiet or
    /// no node says. A node's estimate is a curve, the wait falling with the cube of the rate (rusty-kaspa's feerate estimator): two
    /// points of it give the rest. Asked for once a minute (audit 2026-12-17 T-A, V5).
    func networkRate(within seconds: Double = 15) async -> Double {
        if market == nil || Date().timeIntervalSince(market?.at ?? .distantPast) > 60 {
            guard let found = try? await NodePoolService.shared.feeEstimate() else { return 0 }
            let (fast, slow) = (found.priority, found.normal)
            guard [fast.feerate, fast.seconds, slow.feerate, slow.seconds].allSatisfy({ $0.isFinite && $0 >= 0 }) else { return 0 }
            var scale = 0.0
            // the same rate for both: nothing waits
            if slow.feerate > 1, fast.feerate > slow.feerate * 1.001, slow.seconds > fast.seconds {
                scale = (slow.seconds - fast.seconds) / (pow(slow.feerate, -3) - pow(fast.feerate, -3))
            }
            market = (scale, Date())
        }
        guard let scale = market?.scale, scale.isFinite, scale > 0 else { return 0 }
        return min(pow(scale / max(seconds, 0.5), 1 / 3), KachatNames.maxFeerate)
    }
    /// About how long one paying `rate` a gram waits, by the same curve; nil when the network is quiet or no node says.
    func networkWait(atRate rate: Double) async -> Double? {
        _ = await networkRate()
        guard let scale = market?.scale, scale.isFinite, scale > 0, rate > 0 else { return nil }
        return scale / pow(rate, 3)
    }
    /// Each of a chain of payments waits for the one before it, so each has to be quick.
    static let chainedSeconds = 4.0

    /// What coins of a backup can cost over the usual while the network is busy.
    func busyExtra(payments: Int) async -> UInt64 {
        let rate = await networkRate(within: Self.chainedSeconds)
        // a coin at its smallest
        let each = min(VaultPayment.mostFeeSompi, UInt64(50_000 * rate))
        return each > VaultPayment.usualFeeSompi ? UInt64(payments) * (each - VaultPayment.usualFeeSompi) : 0
    }

    // MARK: The backup, listed (owner, 2026-12-15: its addresses could be found nowhere)

    /// One line of the vault backup on chain: a vault's own coin, or a setup's data coins.
    struct BackupEntry: Identifiable {
        let id: String
        /// The vault it's for; nil for the Recovery Phrase's public keys and the Trusted Address.
        let vault: VaultID?
        let coins: [(address: String, sompi: UInt64)]
        var sompi: UInt64 { coins.reduce(UInt64(0)) { $0.addingSaturated($1.sompi) } }
    }

    /// Everything of it a node holds now. Nil when none answered.
    func backupEntries() async -> [BackupEntry]? {
        load()
        guard let owner = account, let root = CovenantKeys.root() else { return nil }
        var entries: [BackupEntry] = []
        var data: [BackupEntry] = []
        for setup in VaultRecovery.setups(account: owner).keys.sorted(by: >) {
            guard let markers = try? await readMarkers(root: root, generation: setup), let held = try? await readData(root: root, generation: setup),
                  owner == account else { return nil }
            for vault in all where vault.generation == setup {
                let own = markers.filter { $0.vault == vault }.compactMap { marker in
                    VaultMarker.address(root: root, generation: setup, slot: marker.slot, closed: marker.closed).map { (address: $0, sompi: marker.coin.amount) }
                }
                if !own.isEmpty { entries.append(.init(id: "\(vault.raw)", vault: vault, coins: own)) }
            }
            let coins = (0..<VaultData.coins).flatMap { index -> [(address: String, sompi: UInt64)] in
                guard let address = VaultData.address(root: root, generation: setup, coin: index) else { return [] }
                return (held.coins[index] ?? []).map { (address: address, sompi: $0.amount) }
            }
            if !coins.isEmpty { data.append(.init(id: "data\(setup)", vault: nil, coins: coins)) }
        }
        return entries + data
    }

    /// An empty vault for good: its own backup coin comes back, and nothing K has finds it again. The Recovery Phrase, the
    /// Trusted Address and the main backup stay for the other waits, the last vault's delete too (owner, 2026-12-16): only a
    /// reset gives those back. The last of an older setup (an earlier build's Start Over) takes its data coins with it.
    func planDelete(_ vault: VaultID) async throws -> VaultPlan {
        load()
        let setup = vault.generation
        guard let owner = account, let root = CovenantKeys.root(), vaults.contains(vault) else { throw Failure.signedOut }
        // its Safe Addresses go with it: nothing of it is left behind where K no longer looks
        try await checkEmpty(vault, owner: owner, whole: true)
        guard owner == account else { throw Failure.signedOut }
        let isLast = setup != generation && !all.contains { $0 != vault && $0.generation == setup }
        var safeHolds: UInt64 = 0
        if isLast {
            guard let total = await safeHeld(setup), owner == account else { throw ActionFailure.noNode }
            safeHolds = total
        }
        let releases = isLast && safeHolds == 0
        let markers = try await readMarkers(root: root, generation: setup)
            .filter { (releases || $0.vault == vault) && $0.coin.amount > 3_000_000 && !isSpentHere(Self.name($0.coin)) }
        let data = releases ? try await readData(root: root, generation: setup).coins : [:]
        let score = await NodePoolService.shared.currentVirtualDaaScore()
        guard let home = await homeForReturns(), owner == account else { throw ActionFailure.noNode }
        var note = AppLocalization.string("K can't find it again after this, so Kaspa sent to it later is lost. Its backup coin comes back to you.")
        if isLast {
            note += "\n\n" + (safeHolds > 0
                ? String(format: AppLocalization.string("Your Recovery Phrase stays, since your Safe Address still holds %@."), WaitingPeriodText.amount(safeHolds))
                : AppLocalization.string("Its backup of about 10 KAS comes back too."))
        }
        var plan = VaultPlan(headline: "Delete for Good", note: note,
                             to: .init(name: WalletManager.shared.ownAddressLabel(for: home) ?? AppLocalization.string("Fresh Quantum-Resistant Address"), address: home, icon: "wallet.pass.fill"))
        plan.groups = [AppLocalization.string("This vault's backup coin back to you"), AppLocalization.string("Your vault backup back to you")]
        // Kaspa that arrived while the Review was up: its vault isn't deleted under it (audit 2026-12-16 VA-2)
        plan.recheck = { [weak self] in try await self?.checkEmpty(vault, owner: owner, whole: false) }
        plan.afterFirst = { [weak self] in
            guard let self, self.account == owner else { return }
            self.forgetVault(vault, isLast: isLast, safeHolds: safeHolds)
        }
        try await addReturns(to: &plan, setup: setup, vault: vault, markers: markers, data: data, releases: releases, home: home, score: score, owner: owner, root: root)
        let total = plan.sompi
        plan.onEnd = { [weak self] allSent in
            self?.usedTakeOutAddress(home)
            if allSent { self?.announceReturned(total, rings: false) }
            return nil
        }
        return plan
    }

    /// What comes back to `home`, as a plan's steps: the markers (group 0 for `vault`'s own, else 1), the data coins and, when
    /// the setup goes, what's left on its temporary address.
    private func addReturns(to plan: inout VaultPlan, setup: Int, vault: VaultID?, markers: [Marker], data: [Int: [UTXO]], releases: Bool,
                            home: String, score: UInt64?, owner: String, root: Data) async throws {
        func add(_ group: Int, _ coins: [UTXO], key: Data, redeem: Data, from address: String) throws {
            // a stranger's coin too small to move never stops the rest
            guard let made = try? returnTransaction(coins, key: key, redeem: redeem, from: address, to: home, score: score) else { return }
            plan.add(made.transaction, fee: Self.fee(of: made.transaction, coins: coins))
            plan.steps.append(step(group, made.transaction, owner: owner, leaves: false, quiet: true))
        }
        for marker in markers {
            guard let redeem = VaultMarker.redeem(root: root, generation: setup, slot: marker.slot, closed: marker.closed),
                  let address = VaultMarker.address(root: root, generation: setup, slot: marker.slot, closed: marker.closed) else { continue }
            let isOwn = vault != nil && marker.vault == vault
            try add(isOwn ? 0 : 1, [marker.coin], key: VaultMarker.key(root: root, generation: setup, slot: marker.slot, closed: marker.closed), redeem: redeem, from: address)
            if isOwn, let vault { plan.from = [.init(name: String(format: AppLocalization.string("%@: Vault Backup"), Self.short(vault)), address: address, icon: "lock.shield.fill")] }
        }
        for (index, held) in data.sorted(by: { $0.key < $1.key }) {
            let left = held.filter { !isSpentHere(Self.name($0)) && $0.amount > 3_000_000 }
            guard !left.isEmpty, let redeem = VaultData.redeem(root: root, generation: setup, coin: index),
                  let address = VaultData.address(root: root, generation: setup, coin: index) else { continue }
            try add(1, left, key: VaultData.key(root: root, generation: setup, coin: index), redeem: redeem, from: address)
        }
        if releases, let fund = fund(root: root, generation: setup) {
            let left = try await ChatService.shared.nodeAnsweredUtxos([fund.address]).filter { $0.isPlainSpendable && !isSpentHere(Self.name($0)) }
            if left.reduce(UInt64(0), { $0.addingSaturated($1.amount) }) > 3_000_000 { try add(1, left, key: fund.key, redeem: fund.redeem, from: fund.address) }
        }
        // many addresses: named, not listed
        if plan.steps.count > 1 || (vault == nil && !plan.steps.isEmpty) { plan.from = [.init(name: AppLocalization.string("Vault Backup"), address: nil, icon: "lock.shield.fill")] }
        if !plan.steps.isEmpty {
            plan.paidBy = String(format: AppLocalization.string("When you made your vaults, %1$@ of your Kaspa was put on chain as their backup. %2$@ of it pays the network fee, and the rest comes back to you."),
                                 WaitingPeriodText.amount(plan.sompi.addingSaturated(plan.fee)), WaitingPeriodText.amount(plan.fee))
        }
    }

    // MARK: Reset (owner, 2026-12-16): a new Recovery Phrase and Trusted Address, once nothing holds Kaspa

    /// One place that may still hold Kaspa, for the Reset screen.
    struct ResetPlace: Identifiable {
        enum Kind { case vault, safe }
        let id: String
        let kind: Kind
        let title: String
        let sompi: UInt64
        /// A withdrawal of it is waiting to leave.
        let isWaiting: Bool
        var isClear: Bool { sompi == 0 && !isWaiting }
    }

    /// Every vault of the setup in use, and its Safe Addresses together, as a node has them now. Nil when none answered.
    func resetPlaces() async -> [ResetPlace]? {
        load()
        let setup = generation
        guard let owner = account, keys(setup) != nil else { return nil }
        var places: [ResetPlace] = []
        var safe: UInt64 = 0
        for vault in all where vault.generation == setup {
            let rules = await chain(vault)
            guard !rules.isEmpty, let now = try? await contents(of: rules, count: currentIndex(vault) + 6), owner == account else { return nil }
            places.append(.init(id: "\(vault.raw)", kind: .vault, title: Self.short(vault), sompi: now.held.addingSaturated(now.onHold),
                                isWaiting: now.onHold > 0 || isLeaving(vault)))
            safe = safe.addingSaturated(now.onSafe)
        }
        guard setup == generation else { return nil }
        places.append(.init(id: "safe", kind: .safe, title: AppLocalization.string("Safe Address"), sompi: safe, isWaiting: false))
        return places
    }

    /// The setup in use let go of: its vaults deleted for good, its whole backup back, and the next vault starts with a new
    /// Recovery Phrase and Trusted Address. Only with nothing in any vault, waiting to leave one, or on the Safe Address.
    func planReset() async throws -> VaultPlan {
        load()
        let setup = generation
        guard let owner = account, let root = CovenantKeys.root(), keys(setup) != nil else { throw Failure.signedOut }
        let found = try await readMarkers(root: root, generation: setup)
        guard owner == account else { throw Failure.signedOut }
        // one made on another phone is never let go of unseen (audit 2026-12-16 VA-3)
        try await adopt(found, setup: setup, root: root)
        try await checkSetupEmpty(setup, owner: owner, whole: true)
        let markers = found.filter { $0.coin.amount > 3_000_000 && !isSpentHere(Self.name($0.coin)) }
        let data = try await readData(root: root, generation: setup).coins
        let score = await NodePoolService.shared.currentVirtualDaaScore()
        guard let home = await homeForReturns(), owner == account else { throw ActionFailure.noNode }
        var plan = VaultPlan(headline: "Reset Timed Vaults",
                             note: AppLocalization.string("You Can't Recover These Vaults After This") + "\n" + AppLocalization.string("K and your account's words can't find them again. Kaspa sent to one of their addresses later can be lost for good."),
                             to: .init(name: WalletManager.shared.ownAddressLabel(for: home) ?? AppLocalization.string("Fresh Quantum-Resistant Address"), address: home, icon: "wallet.pass.fill"))
        plan.groups = ["", AppLocalization.string("Your vault backup back to you")]
        try await addReturns(to: &plan, setup: setup, vault: nil, markers: markers, data: data, releases: true, home: home, score: score, owner: owner, root: root)
        guard owner == account, setup == generation else { throw Failure.signedOut }
        let total = plan.sompi
        // Kaspa that arrived since: its vault isn't deleted under it
        plan.recheck = { [weak self] in
            guard let self else { return }
            try await self.adopt(try await self.readMarkers(root: root, generation: setup), setup: setup, root: root)
            try await self.checkSetupEmpty(setup, owner: owner, whole: false)
        }
        plan.afterFirst = { [weak self] in
            guard let self, self.account == owner else { return }
            self.forgetSetup(setup)
        }
        plan.onEnd = { [weak self] allSent in
            self?.usedTakeOutAddress(home)
            if allSent { self?.announceReturned(total, rings: false) }
            return AppLocalization.string("Deleted. Your Recovery Phrase and Trusted Address were reset too: a new vault starts with new ones.")
        }
        return plan
    }

    /// Every vault of a setup off this phone, and the setup with them; what didn't come back yet does later (`settleReturns`).
    private func forgetSetup(_ setup: Int) {
        guard account != nil, keys(setup) != nil else { return }
        for vault in all where vault.generation == setup {
            forgetVault(vault, isLast: false, safeHolds: 0)
        }
        release(setup)
        // one made on another phone since is looked for at once
        restoreLook = VaultLook()
    }

    /// A new vault, with keys of its own whatever its wait: its backup coin, paid by the address picked for it (owner,
    /// 2026-12-16; the first backup's before), so it's restorable the moment it's on the list.
    func planCreate(wait: Int, payerIndex index: Int) async throws -> VaultPlan {
        load()
        let setup = generation
        guard let owner = account, let root = CovenantKeys.root(), WaitingPeriod.isValid(wait), keys(setup) != nil, !Self.isComingSoon else { throw Failure.signedOut }
        let coins = try await readMarkers(root: root, generation: setup)
        guard owner == account else { throw Failure.signedOut }
        // a slot never used here first; one a deleted vault left is as good, its number is new
        let taken = Set(coins.map(\.slot)).union(all.filter { $0.generation == setup }.map(\.slot))
        let before = Set(deleted.map { VaultID(raw: $0) }.filter { $0.generation == setup }.map(\.slot))
        let free = (0..<VaultMarker.slots).filter { !taken.contains($0) }
        // the one whose coin got no answer, tried again: the same, never a second beside it (audit 2026-12-16 VA-14)
        let again = all.first { $0.generation == setup && $0.wait == wait && missingMarkers.contains($0) }
        var made = again
        while made == nil {
            guard let slot = free.first(where: { !before.contains($0) }) ?? free.first else { throw BackupFailure.tooMany }
            let picked = VaultID(generation: setup, slot: slot, nonce: Int.random(in: 0..<VaultID.nonces), wait: wait)
            if !deleted.contains(picked.raw) { made = picked }
        }
        guard let vault = made, let address = VaultMarker.address(root: root, generation: setup, slot: vault.slot, closed: false) else { throw Failure.signedOut }
        if coins.contains(where: { $0.vault == vault }) {
            // it went after all: nothing to pay
            missingMarkers.remove(vault)
            var plan = VaultPlan(headline: "Create a Timed Vault", note: "",
                                 to: .init(name: String(format: AppLocalization.string("%@: Vault Backup"), Self.short(vault)), address: address, icon: "lock.shield.fill"))
            plan.made = vault
            return plan
        }
        let amount = VaultMarker.amount(vault, root: root, closed: false)
        guard let payer = WalletManager.shared.spendingAddress(at: index), payer.lowercased() != owner.lowercased() else { throw Failure.signedOut }
        let paying = try await held(on: payer)
        guard paying > amount.addingSaturated(2_000_000) else { throw BackupFailure.notEnough }
        let rate = await networkRate(within: 5)
        guard owner == account else { throw Failure.signedOut }
        let least = try await ChatService.shared.estimateSpendingAddressWithdrawalFee(index: index, toAddress: address, amountSompi: amount).total(extra: 0)
        // enough left to be a coin of its own after it too
        let extra = paying - amount > 30_000_000 ? Self.extraFee(least, rate, moving: amount, left: paying - amount) : 0
        let fee = least.addingSaturated(extra)
        var plan = VaultPlan(
            headline: "Create a Timed Vault",
            note: AppLocalization.string("This small coin stays on chain so your account's words can always find this vault. It comes back when you delete the vault."),
            to: .init(name: String(format: AppLocalization.string("%@: Vault Backup"), Self.short(vault)), address: address, icon: "lock.shield.fill")
        )
        plan.from = [.init(name: WalletManager.shared.ownAddressLabel(for: payer) ?? "", address: payer, icon: "wallet.pass.fill")]
        plan.fromCanChange = true
        plan.groups = [AppLocalization.string("This vault's backup coin")]
        plan.sompi = amount
        plan.fee = fee
        plan.leavesYou = true
        plan.made = vault
        plan.steps = [VaultPlan.Step(group: 0) { [weak self] in
            guard let self, self.account == owner else { throw Failure.signedOut }
            // on the list before it's paid: K closed in between, `checkBackup` looks whether it went
            if again == nil { self.vaults = (self.vaults + [vault]).sorted() }
            self.safeFirst.remove(setup)
            self.markerSentAt[vault] = Date()
            self.save()
            do {
                return try await ChatService.shared.sendFromSpendingAddress(index: index, toAddress: address, amountSompi: amount, extraFeeSompi: extra, expectedFeeSompi: fee, expectedAddress: payer, isWatched: false)
            } catch {
                if self.account == owner {
                    self.markerSentAt[vault] = nil
                    if error is SendOutcomeUnknownError {
                        // no answer: it may be there, so the vault stays and is looked at again, and takes nothing in until it's
                        // seen (audit 2026-12-16 VA-14)
                        self.missingMarkers.insert(vault)
                    } else if again == nil {
                        self.vaults.removeAll { $0 == vault }
                        self.save()
                    }
                }
                throw error
            }
        }]
        plan.onEnd = { [weak self] _ in
            Task { _ = await self?.chain(vault) }
            return nil
        }
        return plan
    }

    /// The setup's backup (owner, 2026-12-15: a vault is always restorable): every data coin of these keys, paid by the address
    /// picked through the temporary paying address, before the first vault can be made. Coins already there for these keys
    /// are kept (a try that stopped halfway), and so is what the temporary address still holds.
    func planBackup(keys: VaultRecovery.Keys, payerIndex: Int) async throws -> VaultPlan {
        load()
        guard let owner = account, let root = CovenantKeys.root(), !Self.isComingSoon else { throw Failure.signedOut }
        // none on this phone: never before knowing there are none on chain. Taken for a try given up, the backup of vaults
        // not found yet would be sent back, and they'd be lost (2026-12-16)
        if VaultRecovery.setups(account: owner).isEmpty, try await restoreFromData() {
            hasLooked = true
            // these very keys: the last try got all of it out, and there's nothing more to pay (audit 2026-12-16 VR-8)
            guard VaultRecovery.keys(account: owner) == keys else { throw BackupFailure.foundEarlier }
        }
        // The first setup free: never one stream over two contents, and nothing linked to what was there. One whose coins are coming
        // back, another phrase's or Trusted Address's, or one this account's words used before on another phone: the next instead
        var setup = generation
        var open: (expected: [UInt64], coins: [Int: [UTXO]])?
        while open == nil {
            guard setup < VaultData.generations else { throw BackupFailure.noSetupsLeft }
            guard let expected = VaultData.encode(keys, root: root, generation: setup) else { throw WaitingPeriod.Failure.notThisVault }
            let read = try await readData(root: root, generation: setup)
            guard owner == account else { throw Failure.signedOut }
            var isTaken = owedSetups.contains(setup)
            var next = setup + 1
            if !isTaken, !read.coins.isEmpty {
                // any of it exactly these keys': a try that stopped goes on, whatever a stranger sent there
                let isOurs = (0..<VaultData.coins).contains { index in (read.coins[index] ?? []).contains { $0.amount == expected[index] } }
                if !isOurs {
                    isTaken = true
                    if try await isGivenUp(setup, read, root: root) { giveUp(setup) }
                    guard owner == account else { throw Failure.signedOut }
                }
            } else if !isTaken, dataSentAt.isEmpty, unfinished["\(setup)"] == nil, let first = VaultData.address(root: root, generation: setup, coin: 0) {
                if let activity = await AddressActivityService.lastActivity(for: [first]) {
                    isTaken = !activity.isEmpty
                } else if !VaultRecovery.hasGeneration(account: owner) {
                    // no history to say, and nothing on this phone either: somewhere an earlier one wouldn't be, as a restore looks
                    // at every setup. Never a reason to stop (audit 2026-12-16 V8)
                    isTaken = true
                    next = Int.random(in: 8..<24)
                }
                guard owner == account else { throw Failure.signedOut }
            }
            if isTaken {
                setup = next
                dataSentAt = [:]
                VaultRecovery.setGeneration(setup, account: owner)
                save()
            } else {
                open = (expected, read.coins)
            }
        }
        guard let free = open else { throw Failure.signedOut }
        let chosen = setup
        var plan = try await backupPlan(setups: [(chosen, free.expected, free.coins)], markers: [], payerIndex: payerIndex, owner: owner, root: root)
        plan.headline = "Back Up Your Vault"
        // before any of it is paid: whatever this stops at is found again, or comes back (audit 2026-12-16 VA-4)
        plan.onFirst = { [weak self] in
            guard let self, self.account == owner else { return }
            self.unfinished["\(chosen)"] = Date().timeIntervalSince1970
            self.save()
        }
        plan.onEnd = { [weak self] allSent in
            guard let self, self.account == owner, allSent else { return nil }
            self.rememberPayer(payerIndex)
            // kept on this phone; on chain as data coins, so the account's words alone bring it back anywhere
            self.keep(keys, setup: chosen)
            return nil
        }
        return plan
    }

    /// Whether what's on a setup's data addresses is a try nobody finished, whose coins can come back. Vaults are only made once all 35
    /// are out: with a marker that names one, or with all of them there, it's never that (audit 2026-12-16 VA-6).
    private func isGivenUp(_ setup: Int, _ data: DataCoins, root: Data) async throws -> Bool {
        let reading = await Self.reading(data.coins, root: root, generation: setup)
        let markers = try await readMarkers(root: root, generation: setup)
        switch reading {
        case .newer: throw BackupFailure.madeWithNewer
        case .keys: throw BackupFailure.foundEarlier
        case .older: return true
        case .incomplete, .unreadable:
            if markers.contains(where: { $0.vault != nil }) {
                if Self.isMostlyThere(data) { throw BackupFailure.unreadable }
                // strangers' coins on an old setup's addresses, most likely: left alone, and the next setup is used
                return false
            }
            guard reading == .incomplete else { return false }
            // another phone may be at it this minute (audit 2026-12-17 V6): then the next setup is used, and this one left alone
            guard let score = await NodePoolService.shared.currentVirtualDaaScore() else { throw ActionFailure.noNode }
            return data.coins.values.allSatisfy { $0.allSatisfy { $0.blockDaaScore > 0 && $0.blockDaaScore.addingSaturated(18_000) < score } }
        }
    }

    /// What's missing of the backup, sent again: the data coins and markers `checkBackup` didn't find.
    func planRepair() async throws -> VaultPlan {
        load()
        guard let owner = account, let root = CovenantKeys.root() else { throw Failure.signedOut }
        var setups: [(Int, [UInt64], [Int: [UTXO]])] = []
        var markers: [VaultID] = []
        // none of it there any more: reset elsewhere, and never paid for again (`isBackupGone`)
        for setup in VaultRecovery.setups(account: owner).keys.sorted() where backupLooks[setup]?.isGone != true {
            guard let keys = keys(setup), let expected = VaultData.encode(keys, root: root, generation: setup) else { continue }
            setups.append((setup, expected, try await readData(root: root, generation: setup).coins))
            let there = Set(try await readMarkers(root: root, generation: setup).compactMap(\.vault))
            markers += all.filter { $0.generation == setup && !there.contains($0) }
            guard owner == account else { throw Failure.signedOut }
        }
        var plan = try await backupPlan(setups: setups, markers: markers, payerIndex: nil, owner: owner, root: root)
        plan.headline = "Back Up Again"
        plan.onEnd = { [weak self] allSent in
            if allSent { self?.needsBackup = false }
            return nil
        }
        return plan
    }

    /// The change each of the temporary address's payments spends next.
    private final class FundChange { var coins: [UTXO] = [] }

    /// Data coins and markers paid from the temporary address, filled first by one ordinary send from the payer: exactly what
    /// they and their fees take, worked out by building every one of them.
    private func backupPlan(setups: [(setup: Int, expected: [UInt64], there: [Int: [UTXO]])], markers: [VaultID], payerIndex picked: Int?, owner: String, root: Data) async throws -> VaultPlan {
        var sends: [VaultPayment] = []
        for item in setups {
            for index in 0..<VaultData.coins where !(item.there[index] ?? []).contains(where: { $0.amount == item.expected[index] }) {
                guard let address = VaultData.address(root: root, generation: item.setup, coin: index) else { throw Failure.signedOut }
                sends.append(.init(address, item.expected[index]) { [weak self] in self?.dataSentAt[item.setup * 100 + index] = Date() })
            }
        }
        for vault in markers {
            guard let address = VaultMarker.address(root: root, generation: vault.generation, slot: vault.slot, closed: false) else { continue }
            sends.append(.init(address, VaultMarker.amount(vault, root: root, closed: false)) { [weak self] in self?.markerSentAt[vault] = Date() })
        }
        var plan = VaultPlan(
            headline: "Back Up Your Vault",
            note: AppLocalization.string("About 10 KAS is kept on chain as a backup, so your account's words alone restore your vaults. It comes back when you reset."),
            to: .init(name: AppLocalization.string("Vault Backup"), address: nil, icon: "lock.shield.fill")
        )
        plan.groups = [AppLocalization.string("Payment for the backup"), AppLocalization.string("Backup coins")]
        plan.isChained = true
        plan.leavesYou = true
        guard !sends.isEmpty else { return plan }
        guard let fund = fund(root: root, generation: setups.last?.setup ?? generation) else { throw Failure.signedOut }
        try await pay(sends, from: fund, into: &plan, payerIndex: picked, owner: owner)
        return plan
    }

    /// Coins of exact amounts paid from a temporary KIP-22 address, filled first by one ordinary send from the payer (group 0):
    /// the steps of `plan`, what they cost, and who pays. Inheritance's backup goes out this way too (`InheritanceManager`).
    func pay(_ sends: [VaultPayment], from fund: (address: String, key: Data, redeem: Data),
             into plan: inout VaultPlan, payerIndex picked: Int?, owner: String) async throws {
        guard let fundScript = KaspaAddress.scriptPublicKey(from: fund.address) else { throw Failure.signedOut }
        let rate = await networkRate(within: Self.chainedSeconds)
        // what each of them pays the network
        let trial = UTXO(address: fund.address, outpoint: .init(transactionId: String(repeating: "00", count: 32), index: 0), amount: 10_000_000_000,
                         scriptPublicKey: fundScript, blockDaaScore: 0, isCoinbase: false)
        let each = try sends.map { try $0.fee(from: fund, script: fundScript, trial: trial, feeRate: rate) }
        let fees = each.reduce(UInt64(0)) { $0.addingSaturated($1) }
        let coins = sends.reduce(UInt64(0)) { $0.addingSaturated($1.sompi) }
        let needed = coins.addingSaturated(fees)
        // a payment for it that went out and isn't there yet counts: never paid twice (audit 2026-12-17 T-A)
        let coming = try await onItsWay(to: fund.address)
        let onFund = try await held(on: fund.address)
        let have = onFund.addingSaturated(coming)
        // never one on top of a payment still coming: the two could land apart, the first unaccounted for. Short once it's there (fees went
        // up meanwhile), the next try pays the rest
        let short = needed > have && coming == 0 ? max(needed - have, 20_000_000) : 0
        plan.sompi = coins
        plan.fee = fees
        plan.through = fund.address
        if fees > 50_000_000 {
            plan.note = AppLocalization.string("The network is busy right now, so the fee is higher than usual. You can wait for a quieter time and pay much less.") + (plan.note.isEmpty ? "" : "\n\n" + plan.note)
        }
        if short > 0 {
            var index = picked
            if index == nil { index = await self.payerIndex(needed: short.addingSaturated(5_000_000)) }
            guard let index, let payer = WalletManager.shared.spendingAddress(at: index), owner == account else { throw BackupFailure.notEnough }
            let paying = try await held(on: payer)
            guard paying > short else { throw BackupFailure.notEnough }
            let least = try await ChatService.shared.estimateSpendingAddressWithdrawalFee(index: index, toAddress: fund.address, amountSompi: short).total(extra: 0)
            let extra = Self.extraFee(least, rate, moving: short, left: paying - short)
            let fee = least.addingSaturated(extra)
            guard owner == account else { throw Failure.signedOut }
            plan.fee = plan.fee.addingSaturated(fee)
            plan.from = [.init(name: WalletManager.shared.ownAddressLabel(for: payer) ?? "", address: payer, icon: "wallet.pass.fill")]
            plan.fromCanChange = true
            plan.steps.append(VaultPlan.Step(group: 0) { [weak self] in
                guard let self, self.account == owner else { throw Failure.signedOut }
                let key = fund.address.lowercased()
                let before = self.fundings[key]
                // kept before it goes: K closed in between still knows there's one
                self.fundings[key] = Funding(txId: nil, sompi: short.addingSaturated(coming), at: Date())
                self.save()
                let txId: String
                do {
                    txId = try await ChatService.shared.sendFromSpendingAddress(index: index, toAddress: fund.address, amountSompi: short, extraFeeSompi: extra,
                                                                                expectedFeeSompi: fee, expectedAddress: payer, isWatched: false)
                } catch {
                    if self.account == owner {
                        // no answer: followed by its id, so another address never pays for the same again
                        if let lost = error as? SendOutcomeUnknownError { self.fundings[key]?.txId = lost.txId.lowercased() } else { self.fundings[key] = before }
                        self.save()
                    }
                    throw error
                }
                if self.account == owner {
                    self.fundings[key]?.txId = txId.lowercased()
                    self.save()
                }
                // the rest is paid from it
                try await self.waitForFunding(fund.address, needed: needed, owner: owner)
                return txId
            })
        } else if coming > 0 {
            let needed = min(needed, have)
            let txId = fundings[fund.address.lowercased()]?.txId ?? ""
            plan.from = [.init(name: AppLocalization.string("Your payment, already on its way"), address: fund.address, icon: "lock.shield.fill")]
            plan.leavesYou = false
            plan.steps.append(VaultPlan.Step(group: 0) { [weak self] in
                guard let self, self.account == owner else { throw Failure.signedOut }
                try await self.waitForFunding(fund.address, needed: needed, owner: owner)
                return txId
            })
        } else {
            plan.from = [.init(name: AppLocalization.string("What's left of your last try"), address: fund.address, icon: "lock.shield.fill")]
        }
        let change = FundChange()
        for (send, fee) in zip(sends, each) {
            plan.steps.append(VaultPlan.Step(group: 1) { [weak self] in
                guard let self, self.account == owner else { throw Failure.signedOut }
                // a node that hasn't seen the one before it yet refuses this one: a moment, then again
                var tries = 0
                while true {
                    do {
                        let node = ChatService.shared.unreservedUtxos(try await NodePoolService.shared.getUtxosByAddresses([fund.address])).filter { $0.isPlainSpendable && !self.isSpentHere(Self.name($0)) }
                        let known = Set(node.map { Self.name($0) })
                        let utxos = node + change.coins.filter { !known.contains(Self.name($0)) && !self.isSpentHere(Self.name($0)) }
                        let transaction = try send.transaction(from: fund, script: fundScript, utxos: utxos, fee: fee)
                        let txId = try await self.submit(transaction, leaves: false)
                        self.markSpent(transaction)
                        // its change pays for the next one before any node lists it
                        if transaction.outputs.count > send.outputs.count, let rest = transaction.outputs.last {
                            change.coins.append(UTXO(address: fund.address, outpoint: .init(transactionId: txId, index: UInt32(send.outputs.count)), amount: rest.value,
                                                     scriptPublicKey: rest.scriptPublicKey.script, blockDaaScore: 0, isCoinbase: false))
                        }
                        send.sent()
                        return txId
                    } catch {
                        tries += 1
                        // no answer says nothing: never a second one beside it
                        guard tries < 8, !(error is SendOutcomeUnknownError), self.account == owner else { throw error }
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                    }
                }
            })
        }
    }

    /// What an ordinary send pays over the least to go in at the network's rate: at most 0.1 KAS, and only when its address has
    /// that left.
    private static func extraFee(_ least: UInt64, _ rate: Double, moving sompi: UInt64, left: UInt64) -> UInt64 {
        let storage = KasiaTransactionBuilder.storageMass(inputAmounts: [sompi.addingSaturated(left)], outputAmounts: left > least ? [sompi, left - least] : [sompi])
        let extra = WaitingPeriod.priced(least, feeRate: rate, storage: storage, moving: .max, cap: max(least, VaultPayment.mostFeeSompi)) - least
        return left > least.addingSaturated(extra) ? extra : 0
    }

    /// What was paid to a temporary address and isn't there yet. 0 once it landed, or when the network doesn't have it any more.
    /// Throws when no node answered.
    func onItsWay(to address: String) async throws -> UInt64 {
        load()
        let key = address.lowercased()
        guard let owner = account, let funding = fundings[key] else { return 0 }
        func hasLanded() async throws -> Bool {
            try await ChatService.shared.nodeAnsweredUtxos([address]).contains { coin in
                funding.txId.map { coin.outpoint.transactionId.lowercased() == $0 } ?? (coin.amount == funding.sompi)
            }
        }
        func forget() {
            guard owner == account, fundings[key]?.txId == funding.txId else { return }
            fundings[key] = nil
            save()
        }
        if try await hasLanded() { forget(); return 0 }
        guard owner == account else { throw Failure.signedOut }
        let age = Date().timeIntervalSince(funding.at)
        guard let txId = funding.txId else {
            // no answer, or K closed before it came: nothing may have marked its coins, so a new one could land beside it. Still
            // coming for ten minutes (audit 2026-12-17-2)
            if age > 600 { forget(); return 0 }
            return funding.sompi
        }
        if age < 120 { return funding.sompi }
        if await NodePoolService.shared.getMempoolEntry(txId: txId) != nil { return funding.sompi }
        // into a block between the two looks
        if try await hasLanded() { forget(); return 0 }
        guard age > 900 else { return funding.sompi }
        forget()
        return 0
    }
    /// Whether one is, as far as anybody can tell: nothing is let go of before it's there.
    func isFundingComing(to address: String) async -> Bool {
        guard fundings[address.lowercased()] != nil else { return false }
        guard let sompi = try? await onItsWay(to: address) else { return true }
        return sompi > 0 || fundings[address.lowercased()] != nil
    }

    /// Until the payment is in a block, however busy the network is: ten minutes, then it's said, and a try again goes on waiting.
    private func waitForFunding(_ address: String, needed: UInt64, owner: String) async throws {
        for _ in 0..<300 {
            guard account == owner else { throw Failure.signedOut }
            if let now = try? await held(on: address), now >= needed {
                fundings[address.lowercased()] = nil
                save()
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        throw BackupFailure.stillWaiting
    }

    /// Everything on a vault's addresses handed out so far, as spends of at most eight coins of one address.
    private func batches(_ vault: VaultID) async throws -> [(rule: WaitingPeriod, coins: [UTXO])] {
        let rules = await chain(vault)
        guard !rules.isEmpty else { throw Failure.signedOut }
        // what isn't held at the current one (more coins than a spend takes, something added late) is on one before it
        var byAddress: [String: WaitingPeriod] = [:]
        for rule in rules.prefix(currentIndex(vault) + 2) { if let address = rule.address { byAddress[address.lowercased()] = rule } }
        let coins = await ripe(try await ownCoins(Array(byAddress.keys))).filter { $0.isPlainSpendable && $0.amount >= 1_000_000 && !isSpentHere(Self.name($0)) }
        var found: [(rule: WaitingPeriod, coins: [UTXO])] = []
        for (address, held) in UTXOsByAddress.group(coins, asked: Array(byAddress.keys)) {
            guard let rule = byAddress[address] else { continue }
            for batch in Self.split(held) { found.append((rule, batch)) }
        }
        return found.sorted { $0.rule.index < $1.rule.index }
    }

    /// One address's coins as spends of at most eight, the largest first. Specks no transaction can move by themselves are left out:
    /// they never stop the rest (audit 2026-12-16 VA-1).
    nonisolated static func split(_ coins: [UTXO]) -> [[UTXO]] {
        let sorted = coins.sorted { $0.amount > $1.amount }
        return stride(from: 0, to: sorted.count, by: WaitingPeriod.maxCoins)
            .map { Array(sorted[$0..<min($0 + WaitingPeriod.maxCoins, sorted.count)]) }
            .filter { isWorthMoving($0) }
    }

    private static func party(_ vault: VaultID, _ spends: [(rule: WaitingPeriod, coins: [UTXO])]) -> VaultPlan.Party {
        let addresses = Set(spends.compactMap(\.rule.address))
        return .init(name: short(vault), address: addresses.count == 1 ? addresses.first : nil, icon: "lock.shield.fill")
    }

    /// One withdrawal to the Safe Address, signed by the Recovery Phrase typed in (never kept): the account's words can't cancel.
    func planCancel(_ hold: Hold, recoveryWords: [String]) async throws -> VaultPlan {
        load()
        guard let owner = account, let rule = await rule(of: hold), let keys = hold.vault.flatMap({ keys($0.generation) }) else { throw Failure.signedOut }
        guard let key = VaultRecovery.recoveryKey(words: recoveryWords, matching: keys) else { throw WaitingPeriod.Failure.notThisVault }
        guard let coin = try await coin(of: hold), owner == account else {
            await refresh()
            throw Failure.gone
        }
        let transaction = try rule.cancel(coin, recoveryKey: key, feeRate: await urgentRate())
        var plan = VaultPlan(headline: "Cancel the Send", note: String(format: AppLocalization.string("It never reaches %@. It goes to your Safe Address, not back into the vault."), Self.title(of: hold)),
                             to: .init(name: AppLocalization.string("Safe Address"), address: rule.safeAddress, icon: "lock.shield.fill"))
        plan.from = [.init(name: AppLocalization.string("On Hold"), address: hold.address, icon: "hourglass")]
        plan.groups = [AppLocalization.string("Cancel the withdrawal")]
        plan.add(transaction, fee: Self.fee(of: transaction, coins: [coin]))
        plan.steps = [step(0, transaction, owner: owner, leaves: true, stops: hold.txId) { [weak self] txId in self?.close(hold.txId, .cancelled, txId) }]
        return plan
    }

    /// Speed Up (owner, 2026-12-16): one withdrawal to who it was started for, now, signed by the Recovery Phrase typed in.
    func planHurry(_ hold: Hold, recoveryWords: [String]) async throws -> VaultPlan {
        load()
        guard let owner = account, let rule = await rule(of: hold), let keys = hold.vault.flatMap({ keys($0.generation) }) else { throw Failure.signedOut }
        guard let proof = hold.proof.flatMap({ Data(hexString: $0) }), hold.isKnown else { throw ActionFailure.unknownRecipient }
        guard let key = VaultRecovery.recoveryKey(words: recoveryWords, matching: keys) else { throw WaitingPeriod.Failure.notThisVault }
        guard let coin = try await coin(of: hold), owner == account else {
            await refresh()
            throw Failure.gone
        }
        let transaction = try rule.hurry(coin, to: hold.to, proof: proof, recoveryKey: key, feeRate: await urgentRate())
        var plan = VaultPlan(headline: "Speed Up", note: AppLocalization.string("It goes out now instead of waiting, and can't be cancelled after that."),
                             to: .init(name: Self.title(of: hold), address: hold.to, icon: "person.fill"))
        plan.from = [.init(name: AppLocalization.string("On Hold"), address: hold.address, icon: "hourglass")]
        plan.groups = [AppLocalization.string("Send it now")]
        plan.add(transaction, fee: Self.fee(of: transaction, coins: [coin]))
        plan.steps = [step(0, transaction, owner: owner, leaves: true) { [weak self] txId in self?.close(hold.txId, .sent, txId) }]
        return plan
    }

    /// Put Back in Vault (owner, 2026-12-16): one withdrawal back into the vault, signed by the account's words. Straight to the
    /// address the vault is on now (owner, 2026-12-21), never one it already used. Nothing but the words and a node is needed, so it
    /// works for one found with no history.
    func planBack(_ hold: Hold) async throws -> VaultPlan {
        load()
        guard let owner = account, let root = CovenantKeys.root(), let vault = hold.vault, let rule = await rule(of: hold) else { throw Failure.signedOut }
        // the last rule has none after it: Send to Safe Address is its way back (audit 2026-12-21 L-Vaults)
        guard !rule.isLast else { throw WaitingPeriod.Failure.lastAddress }
        let rules = await chain(vault)
        guard owner == account, !rules.isEmpty else { throw Failure.signedOut }
        guard let coin = try await coin(of: hold), owner == account else {
            await refresh()
            throw Failure.gone
        }
        // how far along the vault is as a node has it, all 1,000 addresses: another phone may have moved it on, and a Put Back to an
        // address already used lands where its key is on chain (audit 2026-12-21 L-Vaults). A read that fails falls back to where
        // this phone has it: Kaspa landing on a used rule is walked on (review)
        _ = try? await lookThrough(vault, owner: owner)
        guard owner == account else { throw Failure.signedOut }
        // where the vault is now, or the one after the hold's if this phone hasn't seen it move that far
        let place = max(currentIndex(vault), rule.index + 1)
        guard rules.indices.contains(place) else { throw WaitingPeriod.Failure.lastAddress }
        let target = rules[place]
        let transaction = try rule.back(coin, to: target, chain: rules, root: root, feeRate: await urgentRate())
        var plan = VaultPlan(headline: "Put Back in Vault", note: AppLocalization.string("It goes back into your vault. Sending it again starts a new wait."),
                             to: .init(name: Self.short(vault), address: target.address, icon: "lock.shield.fill"))
        plan.from = [.init(name: AppLocalization.string("On Hold"), address: hold.address, icon: "hourglass")]
        plan.groups = [AppLocalization.string("Back into the vault")]
        plan.add(transaction, fee: Self.fee(of: transaction, coins: [coin]))
        plan.steps = [step(0, transaction, owner: owner, leaves: false, stops: hold.txId) { [weak self] txId in
            self?.ownWalks.insert(txId.lowercased())
            self?.close(hold.txId, .back, txId)
        }]
        return plan
    }

    /// Everything in the vault to the Safe Address, signed by the Recovery Phrase typed in: what to do the moment a withdrawal you
    /// didn't start shows up, or the account's words may have leaked. Withdrawals on hold are cancelled first.
    func planSweep(_ vault: VaultID, recoveryWords: [String]) async throws -> VaultPlan {
        load()
        guard let owner = account, let keys = keys(vault.generation) else { throw Failure.signedOut }
        guard let key = VaultRecovery.recoveryKey(words: recoveryWords, matching: keys) else { throw WaitingPeriod.Failure.notThisVault }
        var plan = VaultPlan(
            headline: "Sweep to Safe Address",
            note: AppLocalization.string("Every withdrawal on hold is cancelled and everything in the vault goes to your Safe Address. Do this if your account's words may have leaked."),
            to: .init(name: AppLocalization.string("Safe Address"), address: nil, icon: "lock.shield.fill")
        )
        var landing: [String] = []
        plan.groups = [AppLocalization.string("Cancel the withdrawal"), AppLocalization.string("Everything in the vault")]
        try await lookThrough(vault, owner: owner)
        let rate = await urgentRate()
        // a stranger's coin there too: nothing is left where only these words could move it (audit 2026-12-21 M2)
        for hold in waiting + strays where hold.vault == vault {
            guard let rule = await rule(of: hold), let coin = try await coin(of: hold), owner == account else { continue }
            // too small to move: the rest still goes
            guard let transaction = try? rule.cancel(coin, recoveryKey: key, feeRate: rate) else { continue }
            if let safe = rule.safeAddress { landing.append(safe) }
            plan.add(transaction, fee: Self.fee(of: transaction, coins: [coin]))
            plan.steps.append(step(0, transaction, owner: owner, leaves: true, stops: hold.txId) { [weak self] txId in self?.close(hold.txId, .cancelled, txId) })
        }
        if !plan.steps.isEmpty { plan.from.append(.init(name: AppLocalization.string("On Hold"), address: nil, icon: "hourglass")) }
        let spends = try await batches(vault)
        guard owner == account else { throw Failure.signedOut }
        for (rule, coins) in spends {
            guard let transaction = try? rule.recover(coins, recoveryKey: key, feeRate: rate) else { continue }
            if let safe = rule.safeAddress { landing.append(safe) }
            plan.add(transaction, fee: Self.fee(of: transaction, coins: coins))
            // on to the next address, so the next sweep has a Safe Address of its own
            plan.steps.append(step(1, transaction, owner: owner, leaves: true) { [weak self] _ in self?.advance(vault, to: rule.index + 1) })
        }
        // each has its own: one is shown, several are named
        if Set(landing).count == 1 { plan.to.address = landing.first }
        if !spends.isEmpty { plan.from.insert(Self.party(vault, spends), at: 0) }
        guard !plan.steps.isEmpty else { throw ActionFailure.nothingToMove }
        return plan
    }

    /// Vaults' Kaspa to their Trusted Address, at once, signed by the account's words: withdrawals on hold first, then every rule
    /// up to just past the current one. The contracts allow the Trusted Address only. Nil: every vault of the setup in use and
    /// its Safe Address (I Lost My Recovery Phrase). One: a vault whose Recovery Phrase was let go of.
    func planEscape(_ only: VaultID?) async throws -> VaultPlan {
        load()
        let setup = only?.generation ?? generation
        guard let owner = account, let root = CovenantKeys.root(), let keys = keys(setup) else { throw Failure.signedOut }
        // everything means the ones made on another phone too, with what they have on hold (audit 2026-12-16 VA-3)
        if only == nil, try await adopt(try await readMarkers(root: root, generation: setup), setup: setup, root: root) { await refresh() }
        guard owner == account else { throw Failure.signedOut }
        let ids = only.map { [$0] } ?? all.filter { $0.generation == setup }
        for vault in ids { try await lookThrough(vault, owner: owner) }
        let rate = await urgentRate()
        var plan = VaultPlan(
            headline: only == nil ? "Send Everything to Trusted Address" : "Send to Trusted Address",
            note: AppLocalization.string(only == nil
                ? "Everything in your Timed Vaults goes to your Trusted Address now, with no wait: Kaspa in them, withdrawals waiting to leave, and your Safe Address. Then you can make a new vault."
                : "Everything in this vault goes to its Trusted Address now, with no wait."),
            to: .init(name: AppLocalization.string("Trusted Address"), address: KaspaAddress.address(fromScriptPublicKey: keys.trusted, hrp: KachatNamesService.addressPrefix),
                      icon: "person.badge.shield.checkmark.fill")
        )
        plan.groups = [AppLocalization.string("Withdrawals on hold"), AppLocalization.string("Everything in the vault"), AppLocalization.string("Safe Address")]
        for hold in waiting + strays where hold.vault.map({ ids.contains($0) }) ?? false {
            guard let rule = await rule(of: hold), let coin = try await coin(of: hold), owner == account else { continue }
            guard let transaction = try? rule.escapeHold(coin, root: root, feeRate: rate) else { continue }
            plan.add(transaction, fee: Self.fee(of: transaction, coins: [coin]))
            plan.steps.append(step(0, transaction, owner: owner, leaves: true, stops: hold.txId) { [weak self] txId in self?.close(hold.txId, .escaped, txId) })
        }
        if !plan.steps.isEmpty { plan.from.append(.init(name: AppLocalization.string("On Hold"), address: nil, icon: "hourglass")) }
        for vault in ids {
            let spends = try await batches(vault)
            guard owner == account else { throw Failure.signedOut }
            for (rule, coins) in spends {
                guard let transaction = try? rule.escape(coins, root: root, feeRate: rate) else { continue }
                plan.add(transaction, fee: Self.fee(of: transaction, coins: coins))
                // this rule's key is on chain then: what arrives next goes to the one after it
                plan.steps.append(step(1, transaction, owner: owner, leaves: true) { [weak self] _ in self?.advance(vault, to: rule.index + 1) })
            }
            if !spends.isEmpty { plan.from.append(Self.party(vault, spends)) }
        }
        // one vault's too: nothing else could take Kaspa from a Safe Address whose phrase was let go of (audit 2026-12-16 VR-7)
        for place in try await safeCoins(setup, only: only) {
            for start in stride(from: 0, to: place.coins.count, by: WaitingPeriod.maxCoins) {
                let batch = Array(place.coins[start..<min(start + WaitingPeriod.maxCoins, place.coins.count)])
                guard Self.isWorthMoving(batch) else { continue }
                guard let transaction = try? WaitingPeriod.escapeSafe(batch, at: place.place, safeKey: keys.safe, trusted: keys.trusted, root: root, feeRate: rate) else { continue }
                plan.add(transaction, fee: Self.fee(of: transaction, coins: batch))
                plan.steps.append(step(2, transaction, owner: owner, leaves: true))
            }
            plan.from.append(.init(name: AppLocalization.string("Safe Address"), address: place.address, icon: "lock.shield.fill"))
        }
        if only != nil, plan.steps.isEmpty { throw ActionFailure.nothingToMove }
        return plan
    }

    /// Specks anyone can send there don't stop the rest from moving.
    private nonisolated static func isWorthMoving(_ coins: [UTXO]) -> Bool { coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) } > speckSompi }

    /// Everything on every Safe Address to `destination`, signed with the Recovery Phrase's Safe Address key (typed in, never
    /// kept): each emptied whole, eight coins a spend, so no address whose key this shows still holds anything.
    func planMoveFromSafe(to destination: String, recoveryWords: [String]) async throws -> VaultPlan {
        load()
        let setup = generation
        guard let owner = account, let keys = keys(setup), let root = CovenantKeys.root() else { throw Failure.signedOut }
        guard let key = VaultRecovery.safeKey(words: recoveryWords, matching: keys) else { throw WaitingPeriod.Failure.notThisVault }
        guard KaspaAddress.isValidOnActiveNetwork(destination), let to = KaspaAddress.scriptPublicKey(from: destination) else { throw KasiaError.invalidAddress }
        if let refusal = InheritanceManager.shared.refusal(destination) { throw refusal }
        // what another phone moved further along too, and vaults made there, as an escape does (audit 2026-12-31)
        if try await adopt(try await readMarkers(root: root, generation: setup), setup: setup, root: root) { await refresh() }
        guard owner == account else { throw Failure.signedOut }
        for vault in all where vault.generation == setup { try await lookThrough(vault, owner: owner) }
        let places = try await safeCoins(setup)
        guard owner == account else { throw Failure.signedOut }
        guard !places.isEmpty else { throw ActionFailure.nothingToMove }
        let rate = await networkRate()
        var plan = VaultPlan(headline: "Move from Safe Address", note: InheritanceManager.shared.depositNote(destination) ?? "",
                             to: .init(name: WalletManager.shared.ownAddressLabel(for: destination) ?? "", address: destination, icon: "wallet.pass.fill"))
        plan.groups = [AppLocalization.string("Safe Address")]
        for place in places {
            for start in stride(from: 0, to: place.coins.count, by: WaitingPeriod.maxCoins) {
                let batch = Array(place.coins[start..<min(start + WaitingPeriod.maxCoins, place.coins.count)])
                guard Self.isWorthMoving(batch) else { continue }
                let transaction = try WaitingPeriod.spendSafe(batch, at: place.place, to: to, safePrivateKey: key, trusted: keys.trusted, root: root, feeRate: rate)
                plan.add(transaction, fee: Self.fee(of: transaction, coins: batch))
                plan.steps.append(step(0, transaction, owner: owner, leaves: true))
            }
            plan.from.append(.init(name: AppLocalization.string("Safe Address"), address: place.address, icon: "lock.shield.fill"))
        }
        plan.onEnd = { [weak self] _ in
            self?.usedTakeOutAddress(destination)
            return nil
        }
        return plan
    }
}

/// When a phone with none of an account's vaults looks for them on chain again: soon after no answer, once more a minute after
/// finding none, then once an hour. Started over at every sign-in: an hour's wait kept an account deleted and brought back from
/// finding its own (2026-12-16).
struct VaultLook {
    private var next = Date.distantPast
    private var empties = 0
    private var failures = 0

    var isDue: Bool { Date() >= next }
    mutating func began() { next = Date().addingTimeInterval(15) }
    mutating func foundNone() {
        empties += 1
        next = Date().addingTimeInterval(empties == 1 ? 60 : 3_600)
    }
    /// After no answer: whether to look again without being asked to.
    var triesAgain: Bool {
        mutating get {
            failures += 1
            return failures <= 6
        }
    }
}

/// One transaction of a backup: coins of exact amounts, paid from its temporary address.
struct VaultPayment {
    /// On a busy network one can pay ten times the usual, and no more.
    static let mostFeeSompi: UInt64 = 10_000_000
    static let usualFeeSompi: UInt64 = 300_000

    let outputs: [(address: String, amount: UInt64)]
    let sent: @MainActor () -> Void

    init(_ address: String, _ amount: UInt64, sent: @escaping @MainActor () -> Void = {}) {
        outputs = [(address, amount)]
        self.sent = sent
    }
    init(_ outputs: [(address: String, amount: UInt64)]) {
        self.outputs = outputs
        sent = {}
    }
    var sompi: UInt64 { outputs.reduce(UInt64(0)) { $0.addingSaturated($1.amount) } }

    /// Its change, when there's enough to be a coin of its own, is the last output.
    /// What it pays at the network's own rate (0: the least), worked out on `trial`, a coin with plenty on it: the same is paid when its
    /// turn comes, or the last of them would find too little left.
    func fee(from fund: (address: String, key: Data, redeem: Data), script: Data, trial: UTXO, feeRate: Double) throws -> UInt64 {
        let made = try transaction(from: fund, script: script, utxos: [trial])
        let least = WaitingPeriodManager.fee(of: made, coins: [trial])
        let storage = KasiaTransactionBuilder.storageMass(inputAmounts: [trial.amount], outputAmounts: made.outputs.map(\.value))
        return WaitingPeriod.priced(least, feeRate: feeRate, storage: storage, moving: .max, cap: max(least, Self.mostFeeSompi * UInt64(outputs.count)))
    }

    /// `fee`: what `fee(from:script:trial:feeRate:)` said, at least (0: the least).
    func transaction(from fund: (address: String, key: Data, redeem: Data), script: Data, utxos: [UTXO], fee planned: UInt64 = 0) throws -> KaspaRpcTransaction {
        if outputs.count == 1 {
            func made(extra: UInt64) throws -> KaspaRpcTransaction {
                try KasiaTransactionBuilder.buildPlainTransferTx(from: fund.address, to: outputs[0].address, amount: outputs[0].amount, senderPrivateKey: fund.key,
                                                                 utxos: utxos, extraFeeSompi: extra, senderRedeemScript: fund.redeem)
            }
            let least = try made(extra: 0)
            // none left over, so there's nothing to pay it with
            guard least.outputs.count > 1 else { return least }
            let paid = WaitingPeriodManager.fee(of: least, coins: utxos)
            return planned <= paid ? least : (try? made(extra: planned - paid)) ?? least
        }
        let paid = try outputs.map { output -> (value: UInt64, script: Data) in
            guard let script = KaspaAddress.scriptPublicKey(from: output.address) else { throw KasiaError.invalidAddress }
            return (output.amount, script)
        }
        // the largest first, as many as it takes
        var coins: [UTXO] = []
        for coin in utxos.sorted(by: { $0.amount > $1.amount }) where coins.reduce(UInt64(0), { $0.addingSaturated($1.amount) }) < sompi.addingSaturated(max(2_000_000, planned)) { coins.append(coin) }
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: coins.map { ($0, fund.redeem, script) }, arguments: Data(), tag: Data(), sigOps: 1, lockTime: 0, sequence: 0, payload: Data(), privateKey: fund.key
        ) { least in
            guard total >= sompi.addingSaturated(least) else { return nil }
            let fee = least == 0 ? 0 : min(max(least, planned), total - sompi)
            let rest = total - sompi - fee
            // a change too small for the network to keep goes to its fee
            let keeps = rest >= 20_000_000 && KasiaTransactionBuilder.fitsStorageMass(inputAmounts: coins.map(\.amount), outputAmounts: paid.map(\.value) + [rest])
            return keeps ? paid + [(rest, script)] : paid
        }
    }
}

/// What a vault action puts on chain, worked out before anything goes (owner, 2026-12-15): its Review (`VaultActionView`)
/// shows who pays what to whom, and a swipe sends exactly these, one after another.
struct VaultPlan {
    struct Party: Identifiable {
        let id = UUID()
        var name: String
        var address: String?
        let icon: String
        var detail: String?
    }
    struct Step {
        /// Which line of `groups` it's shown under.
        let group: Int
        /// Sends it; its transaction's id.
        let send: @MainActor () async throws -> String
    }

    var headline: LocalizedStringKey
    var note: String
    var from: [Party] = []
    var to: Party
    /// What arrives, and what the network is paid, over all of them.
    var sompi: UInt64 = 0
    var fee: UInt64 = 0
    var groups: [String] = []
    var steps: [Step] = []
    /// A temporary address of the account's own the Kaspa passes through.
    var through: String?
    /// Each needs the one before it: the first that fails stops the rest.
    var isChained = false
    /// What pays when it isn't one of the account's addresses, and how it came to hold Kaspa.
    var paidBy: String?
    /// Paid by one of the account's addresses: the Review says the total leaving it.
    var leavesYou = false
    /// Its From is an address another could pay in place of (not what's left of an earlier try).
    var fromCanChange = false
    /// Looked at again at the swipe, before anything goes: the Review may have been up a while. Throws: nothing is sent.
    var recheck: (@MainActor () async throws -> Void)?
    /// Right before the first goes out (at once with none to send): what's kept so nothing that stops halfway is lost.
    var onFirst: (@MainActor () -> Void)?
    /// Once the first is out (at once with none to send): what's only done when something went. Then after the last, with what else
    /// to say.
    var afterFirst: (@MainActor () -> Void)?
    var onEnd: (@MainActor (_ allSent: Bool) -> String?)?
    /// The vault it makes.
    var made: VaultID?
    var madeInheritance: InheritanceID?

    init(headline: LocalizedStringKey, note: String, to: Party) {
        self.headline = headline
        self.note = note
        self.to = to
    }

    mutating func add(_ transaction: KaspaRpcTransaction, fee paid: UInt64) {
        sompi = sompi.addingSaturated(transaction.outputs.first?.value ?? 0)
        fee = fee.addingSaturated(paid)
    }
}

/// The account's vault keys and Trusted Address on chain as 35 coins (owner, 2026-12-15), so its words alone bring the
/// vaults back from the UTXO set, which every node keeps. Each coin is 0.2 KAS plus three bytes in the last digits of its
/// amount (about 10 KAS in all), at one of 35 KIP-22 addresses made from the words, new ones for every vault setup. The 105 bytes: a version (1), the
/// Recovery Phrase's recovery key (32) and Safe Address key (32), the Trusted Address's script with its length (1 + 35,
/// zero-padded), the first four bytes of the SHA-256 of all that; XORed with a stream made from the words, so
/// nobody else reads the Trusted Address from them. Public keys only: they find the vaults, never move them.
enum VaultData {
    static let coins = 35
    static let base: UInt64 = 20_000_000
    static let length = coins * 3
    static let version: UInt8 = 3

    /// The most vault setups an account looks through: each reset is the next one.
    static let generations = 32

    static func key(root: Data, generation: Int, coin: Int) -> Data { CovenantKeys.derive(root, "vault:data:\(generation):\(coin)", 32) }
    static func redeem(root: Data, generation: Int, coin: Int) -> Data? {
        WaitingPeriod.publicKey(key(root: root, generation: generation, coin: coin)).map { Data([0x20]) + $0 + Data([0xac]) }
    }
    static func address(root: Data, generation: Int, coin: Int) -> String? {
        redeem(root: root, generation: generation, coin: coin).flatMap { KachatNamesService.p2shAddress(script: KachatNames.Codec.p2shScript($0)) }
    }
    /// Its own stream for every generation: never one stream over two different contents.
    private static func stream(root: Data, generation: Int) -> [UInt8] { [UInt8](CovenantKeys.derive(root, "vault:data-stream:\(generation)", length)) }

    /// The 35 amounts, in order.
    static func encode(_ keys: VaultRecovery.Keys, root: Data, generation: Int) -> [UInt64]? {
        guard keys.recovery.count == 32, keys.safe.count == 32, (1...35).contains(keys.trusted.count) else { return nil }
        // 3: the contracts of 2026-12-16 (`Place`, the hold with nobody's name in it); 1 and 2 were testnet's before
        var plain = Data([version]) + keys.recovery + keys.safe + Data([UInt8(keys.trusted.count)]) + keys.trusted
            + Data(repeating: 0, count: 35 - keys.trusted.count)
        // four bytes of it: a restore may try many combinations (`read`)
        plain += Data(SHA256.hash(data: plain)).prefix(4)
        let sealed = zip([UInt8](plain), stream(root: root, generation: generation)).map { $0 ^ $1 }
        return (0..<coins).map { j -> UInt64 in
            let high = UInt64(sealed[3 * j]) << 16
            let middle = UInt64(sealed[3 * j + 1]) << 8
            let low = UInt64(sealed[3 * j + 2])
            return base + (high | middle | low)
        }
    }

    static func isInRange(_ coin: UTXO) -> Bool { coin.amount >= base && coin.amount - base < 1 << 24 }

    /// What a setup's data coins say.
    enum Reading: Equatable {
        case keys(VaultRecovery.Keys)
        /// Whole, and written by a later K, or by one before 2026-12-16 (testnet).
        case newer, older
        /// One of them isn't there.
        case incomplete
        /// All there, and they say nothing.
        case unreadable
    }

    /// The same from everything at each place, the likeliest first: the first of each, then the others a stranger's coin hid (audit
    /// 2026-12-16 V1). At most 65,536 tries.
    static func read(_ amounts: [[UInt64]], root: Data, generation: Int) -> Reading {
        guard amounts.count == coins, amounts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0 >= base && $0 - base < 1 << 24 } }) else { return .incomplete }
        let pad = stream(root: root, generation: generation)
        var plain = [UInt8](repeating: 0, count: length)
        func put(_ index: Int, _ amount: UInt64) {
            let value = amount - base
            plain[3 * index] = UInt8(value >> 16 & 0xff) ^ pad[3 * index]
            plain[3 * index + 1] = UInt8(value >> 8 & 0xff) ^ pad[3 * index + 1]
            plain[3 * index + 2] = UInt8(value & 0xff) ^ pad[3 * index + 2]
        }
        func isWhole() -> Bool { Data(SHA256.hash(data: Data(plain[0..<101]))).prefix(4) == Data(plain[101..<105]) }
        func keys() -> VaultRecovery.Keys? {
            let count = Int(plain[65])
            guard plain[0] == version, (1...35).contains(count), isWhole() else { return nil }
            return VaultRecovery.Keys(recovery: Data(plain[1..<33]), safe: Data(plain[33..<65]), trusted: Data(plain[66..<66 + count]))
        }
        for index in 0..<coins { put(index, amounts[index][0]) }
        if let found = keys() { return .keys(found) }
        if plain[0] != version, isWhole() { return plain[0] > version ? .newer : .older }
        let several = (0..<coins).filter { amounts[$0].count > 1 }
        guard !several.isEmpty else { return .unreadable }
        var picks = [Int](repeating: 0, count: several.count)
        for _ in 1..<65_536 {
            // the next combination, as a number goes up by one
            var at = 0
            while at < several.count {
                let index = several[at]
                picks[at] = (picks[at] + 1) % amounts[index].count
                put(index, amounts[index][picks[at]])
                if picks[at] != 0 { break }
                at += 1
            }
            if at == several.count { break }
            if let found = keys() { return .keys(found) }
        }
        return .unreadable
    }

    /// The keys back from the 35 amounts in order; nil when any is off, or they were made from other words.
    static func decode(_ amounts: [UInt64], root: Data, generation: Int) -> VaultRecovery.Keys? {
        guard amounts.count == coins, amounts.allSatisfy({ $0 >= base && $0 - base < 1 << 24 }) else { return nil }
        var sealed: [UInt8] = []
        for amount in amounts { let value = amount - base; sealed += [UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)] }
        let plain = zip(sealed, stream(root: root, generation: generation)).map { $0 ^ $1 }
        let count = Int(plain[65])
        guard plain[0] == version, (1...35).contains(count), Data(SHA256.hash(data: Data(plain[0..<101]))).prefix(4) == Data(plain[101..<105]) else { return nil }
        return VaultRecovery.Keys(recovery: Data(plain[1..<33]), safe: Data(plain[33..<65]), trusted: Data(plain[66..<66 + count]))
    }
}

/// Transactions of K's own whose Received push the notification extension silences (owner, 2026-12-15: a deleted vault's
/// returning coins, announced once together instead). App Group `shared_quiet_receives_v1`: txid -> when, 2 hours, the
/// newest 200. Noted before the transaction goes out.
@MainActor
enum QuietReceives {
    static let key = "shared_quiet_receives_v1"

    static func note(_ txId: String) {
        guard let defaults = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier) else { return }
        let now = Date().timeIntervalSince1970
        var ledger = ((defaults.dictionary(forKey: key) as? [String: Double]) ?? [:]).filter { now - $0.value < 2 * 60 * 60 }
        ledger[txId.lowercased()] = now
        if ledger.count > 200 {
            ledger = Dictionary(ledger.sorted { $0.value > $1.value }.prefix(200).map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
        }
        defaults.set(ledger, forKey: key)
    }
}

/// What this phone did with a vault, or already told of: a transaction's id, and the coins it spent ("txid:index"). Anything
/// else that leaves a vault's address rings, and the push extension reads the same list, so what you do yourself never comes
/// back as an alarm (owner, 2026-12-31). App Group `shared_vault_spends_v1`: id -> when, the newest
/// 1,000.
@MainActor
enum VaultSpends {
    static let key = "shared_vault_spends_v1"

    private static func ledger() -> [String: Double] {
        (UserDefaults(suiteName: SharedDataManager.appGroupIdentifier)?.dictionary(forKey: key) as? [String: Double]) ?? [:]
    }

    /// From when on the list is whole: what's older may be this phone's own, so nothing is said of it.
    private static let sinceKey = "shared_vault_spends_since_v1"

    /// Whether something at that time, not on the list, wasn't done here.
    static func covers(_ date: Date) -> Bool {
        guard let defaults = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier) else { return false }
        begin(defaults)
        return date.timeIntervalSince1970 > defaults.double(forKey: sinceKey)
    }

    /// The list begins the first time a vault is looked at with it (an update, a new install).
    static func begin() {
        if let defaults = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier) { begin(defaults) }
    }

    private static func begin(_ defaults: UserDefaults) {
        if defaults.object(forKey: sinceKey) == nil { defaults.set(Date().timeIntervalSince1970, forKey: sinceKey) }
    }

    static func isKnown(_ id: String) -> Bool { ledger()[id.lowercased()] != nil }

    static func note(_ ids: [String]) {
        guard let defaults = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier) else { return }
        let now = Date().timeIntervalSince1970
        begin(defaults)
        var kept = ledger()
        for id in ids { kept[id.lowercased()] = now }
        if kept.count > 1_000 {
            let newest = kept.sorted { $0.value > $1.value }.prefix(1_000)
            kept = Dictionary(newest.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
            if let oldest = newest.last?.value { defaults.set(max(oldest, defaults.double(forKey: sinceKey)), forKey: sinceKey) }
        }
        defaults.set(kept, forKey: key)
    }
}
