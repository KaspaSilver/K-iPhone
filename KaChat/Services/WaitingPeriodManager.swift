import Combine
import Foundation
import P256K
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
        enum End: String, Codable { case sent, cancelled }

        /// The transaction that put it on hold; the Kaspa is its first output.
        let txId: String
        let wait: Int
        /// The rule it was started from.
        let index: Int
        /// Where it waits.
        let address: String
        let to: String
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
        var id: String { txId }

        /// What became of it, as far as is known.
        var outcome: End? { end ?? pending }

        /// By the clock: what's shown. The network's own count decides.
        var leavesAt: Date { startedAt.addingTimeInterval(TimeInterval(wait)) }
    }

    /// The waits set up here, or found with Kaspa under them.
    @Published private(set) var waits: [Int] = []
    /// What each holds, on hold left out; nil until read.
    @Published private(set) var balances: [Int: UInt64] = [:]
    @Published private(set) var holds: [Hold] = []
    /// Saved holds this build couldn't read, written back unchanged on every save (audit 2026-12-10-3 M1).
    private var unreadableHolds: [Data] = []
    /// Being cancelled or pushed through.
    @Published private(set) var busy: Set<String> = []

    private var account: String?
    /// Worked out once, off the main thread: a chain is a thousand addresses.
    private var chains: [Int: [WaitingPeriod]] = [:]
    private var chainTasks: [Int: Task<[WaitingPeriod], Never>] = [:]
    /// The first rule of each wait whose key hasn't been shown: where Kaspa is added.
    /// How far along each wait's chain is (the rule Kaspa goes to now). Past the last rule once that one has spent.
    @Published private var current: [String: Int] = [:]
    /// The rules' coins as last seen ("txid:index" and the rule they're under), and those spent from here: one gone any
    /// other way was spent by someone else with the words.
    private var seenCoins: [String: String] = [:]
    /// Every address Kaspa was ever put on, for histories (`OwnCovenants`).
    private var ruleAddresses: Set<String> = [] { didSet { OwnCovenants.setRules(ruleAddresses) } }
    private var spentHere: Set<String> = []
    /// When coins were moved on from here: still listed minutes later, they weren't.
    private var movedAt: [String: Date] = [:]
    /// Coins spent by someone else, kept until the spend is found ("wait:index:txid:n", since when), and rules still to be
    /// read ("wait:index"). A thief's send must never go unseen because one read was early or failed (audit 2026-12-04 H4).
    private var lookUp: [String: Date] = [:]
    private var followedAt: [Int: Date] = [:]
    private var reminded: Set<String> = []
    private var runningFor: String?
    /// When the vault's record was last looked for, by account, and last tried on chain.
    private var restoreTriedAt: [String: Date] = [:]
    private var recordTriedAt: Date?
    private var loop: Task<Void, Never>?

    static func waitsKey(_ wallet: String) -> String { "kachat_waiting_waits_\(wallet.lowercased())" }
    static func holdsKey(_ wallet: String) -> String { "kachat_waiting_holds_\(wallet.lowercased())" }
    static func lookedKey(_ wallet: String) -> String { "kachat_waiting_looked_v2_\(wallet.lowercased())" }
    static func coinsKey(_ wallet: String) -> String { "kachat_waiting_coins_\(wallet.lowercased())" }
    static func currentKey(_ wallet: String) -> String { "kachat_waiting_current_\(wallet.lowercased())" }
    static func addressesKey(_ wallet: String) -> String { "kachat_waiting_addresses_\(wallet.lowercased())" }
    static func lookUpKey(_ wallet: String) -> String { "kachat_waiting_lookup_\(wallet.lowercased())" }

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
        chainTasks = [:]
        balances = [:]
        busy = []
        spentHere = []
        movedAt = [:]
        followedAt = [:]
        reminded = []
        waits = []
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
        waits = current.flatMap { defaults.array(forKey: Self.waitsKey($0)) as? [Int] }?.filter { WaitingPeriod.isValid($0) }.sorted() ?? []
        // entry by entry: one hold this build can't read no longer empties the list for the next save (audit 2026-12-10-3 M1)
        let savedHolds = current.flatMap { SavedList.load(Hold.self, key: Self.holdsKey($0)) }
        holds = savedHolds?.items ?? []
        unreadableHolds = savedHolds?.unreadable ?? []
        ruleAddresses = Set(current.flatMap { defaults.stringArray(forKey: Self.addressesKey($0)) } ?? [])
        seenCoins = current.flatMap { defaults.dictionary(forKey: Self.coinsKey($0)) as? [String: String] } ?? [:]
        self.current = current.flatMap { defaults.dictionary(forKey: Self.currentKey($0)) as? [String: Int] } ?? [:]
        lookUp = current.flatMap { defaults.dictionary(forKey: Self.lookUpKey($0)) as? [String: Date] } ?? [:]
        spentHere = Set(holds.filter { $0.end == nil }.flatMap { $0.spent ?? [] })
    }

    /// One wait's rules; empty without the words.
    private func chain(_ wait: Int) async -> [WaitingPeriod] {
        load()
        if let known = chains[wait] { return known }
        // a vault is made with the Recovery Phrase's public key (VaultRecovery): none, no vault
        guard let owner = account, let root = CovenantKeys.root(), WaitingPeriod.isValid(wait),
              let keys = VaultRecovery.keys(account: owner) else { return [] }
        let task = chainTasks[wait] ?? Task.detached(priority: .userInitiated) {
            WaitingPeriod.chain(root: root, wait: wait, recoveryKey: keys.recovery, safeKey: keys.safe)
        }
        chainTasks[wait] = task
        let made = await task.value
        guard owner == account, !made.isEmpty else { return [] }
        chains[wait] = made
        chainTasks[wait] = nil
        return made
    }

    private func currentIndex(_ wait: Int) -> Int { min(current["\(wait)"] ?? 0, WaitingPeriod.chainLength - 1) }

    /// The addresses a vault's chain has left, the one Kaspa goes to now included (owner, 2026-12-14): 0 once its last
    /// has sent something, which put that one's key on chain. Nothing more can go in then; what's there is swept.
    func addressesLeft(_ wait: Int) -> Int { max(0, WaitingPeriod.chainLength - (current["\(wait)"] ?? 0)) }

    /// From this many left, the vault's card says it's nearly used up.
    static let fewAddressesLeft = 10

    private func advance(_ wait: Int, to index: Int) {
        guard index > currentIndex(wait) else { return }
        current["\(wait)"] = index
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
    }

    /// Where Kaspa goes under the rule now: an address whose key nobody has seen.
    func depositAddress(_ wait: Int) async -> Deposit {
        load()
        guard let owner = account else { return .signedOut }
        // how far along it is: just after the words were typed in, or with another phone using it too
        for _ in 0..<60 where runningFor == owner { try? await Task.sleep(nanoseconds: 250_000_000) }
        followedAt[wait] = nil
        await run()
        let rules = await chain(wait)
        guard owner == account, !rules.isEmpty else { return .signedOut }
        // one this phone doesn't follow yet: another phone may have
        if !Self.isFake, !waits.contains(wait), await !discover(wait, adds: false) { return .unreachable }
        guard owner == account else { return .signedOut }
        // the last address's key is on chain and nothing follows it: never handed out again (owner, 2026-12-14)
        if addressesLeft(wait) == 0 { return .usedUp }
        guard let address = rules[currentIndex(wait)].address else { return .signedOut }
        // known before anything goes there: its send is never just "Sent"
        if ruleAddresses.insert(address.lowercased()).inserted { save() }
        return .address(address)
    }

    private func save() {
        guard let account else { return }
        let defaults = UserDefaults.standard
        defaults.set(waits, forKey: Self.waitsKey(account))
        SavedList.save(holds, keeping: unreadableHolds, key: Self.holdsKey(account))
        defaults.set(seenCoins, forKey: Self.coinsKey(account))
        defaults.set(current, forKey: Self.currentKey(account))
        defaults.set(lookUp, forKey: Self.lookUpKey(account))
        defaults.set(Array(ruleAddresses), forKey: Self.addressesKey(account))
    }

    static func removeAllData(forWalletAddress address: String) {
        if let data = UserDefaults.standard.data(forKey: holdsKey(address)), let holds = SavedList.decodeEach(Hold.self, from: data)?.items {
            let ids = holds.map { reminderId($0.txId) }
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
        for key in [waitsKey(address), holdsKey(address), holdsKey(address) + "_unreadable", lookedKey(address), coinsKey(address), currentKey(address), lookUpKey(address), addressesKey(address)] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// The ones still waiting, the next to leave first.
    var waiting: [Hold] { holds.filter { $0.outcome == nil }.sorted { $0.leavesAt < $1.leavesAt } }
    var past: [Hold] { holds.filter { $0.outcome != nil }.sorted { ($0.endedAt ?? $0.startedAt) > ($1.endedAt ?? $1.startedAt) } }

    /// The Vault (owner, 2026-12-14; Waiting Period was Coming Soon and nobody used it): on testnet first, while it's
    /// tested there; mainnet stays Coming Soon until the owner says so.
    static var isComingSoon: Bool { AppSettings.activeNetwork == .mainnet }

    /// Someone who tried one before still has Kaspa in it, or may have: it's shown to them, to send or take out.
    var hasKaspaUnderRules: Bool { !waiting.isEmpty || waits.contains { balances[$0] != 0 } }

    /// Everything under a rule, on hold or not.
    var totalSompi: UInt64 {
        balances.values.reduce(UInt64(0)) { $0.addingSaturated($1) }.addingSaturated(waiting.reduce(UInt64(0)) { $0.addingSaturated($1.sompi) })
    }

    func add(wait: Int) {
        load()
        guard WaitingPeriod.isValid(wait), !waits.contains(wait) else { return }
        waits = (waits + [wait]).sorted()
        save()
        Task {
            _ = await chain(wait)
            await PushNotificationManager.shared.updateWatchedAddresses()
            // a wait picked on the wheel goes in the vault's record, so the words find it: once the deposit has gone
            // (its coin is reserved before this; `run` tries again on every opening if this fails)
            guard let owner = account, let keys = VaultRecovery.keys(account: owner),
                  VaultRecovery.needsRecord(account: owner, waits: waits) else { return }
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard owner == account else { return }
            recordTriedAt = Date()
            try? await VaultRecovery.record(keys: keys, waits: waits)
        }
    }

    /// Off the list; only with nothing under it.
    func remove(wait: Int) {
        guard (balances[wait] ?? 1) == 0, !holds.contains(where: { $0.wait == wait && $0.end == nil }), !lookUp.keys.contains(where: { $0.hasPrefix("\(wait):") }) else { return }
        waits.removeAll { $0 == wait }
        save()
    }

    // MARK: Starting a send

    enum Failure: LocalizedError {
        case signedOut
        case gone

        var errorDescription: String? {
            switch self {
            case .signedOut: return AppLocalization.string("Sign in again to do this.")
            case .gone: return AppLocalization.string("It has already left, or come back.")
            }
        }
    }

    /// Spent from here, as far as is known.
    private func isSpentHere(_ name: String) -> Bool {
        guard spentHere.contains(name) else { return false }
        return movedAt[name].map { Date().timeIntervalSince($0) < 180 } ?? true
    }

    private static func name(_ coin: UTXO) -> String { "\(coin.outpoint.transactionId.lowercased()):\(coin.outpoint.index)" }

    #if DEBUG
    /// Debug builds launched with `KACHAT_FAKE_WAITING=1`: 100 KAS that isn't there under every rule, to see the screens.
    /// Nothing is sent to the network.
    static let isFake = ProcessInfo.processInfo.environment["KACHAT_FAKE_WAITING"] == "1"
    #else
    static let isFake = false
    #endif

    /// The rule to spend from and its coins, without those just spent or the specks anyone can send there. Kaspa is under
    /// one rule at a time but for a moment after a spend; then the one holding the most.
    private func source(_ wait: Int) async throws -> (rule: WaitingPeriod, coins: [UTXO], isAll: Bool)? {
        let rules = await chain(wait)
        guard !rules.isEmpty else { throw Failure.signedOut }
        if Self.isFake {
            let rule = rules[currentIndex(wait)]
            return (rule, [UTXO(address: rule.address ?? "", outpoint: .init(transactionId: String(repeating: "ab", count: 32), index: 0), amount: 10_000_000_000,
                                scriptPublicKey: rule.lockingScript, blockDaaScore: 1, isCoinbase: false)], true)
        }
        var byAddress: [String: WaitingPeriod] = [:]
        // keyed lowercased, as `UTXOsByAddress.group` names them (audit 2026-12-10-6 MO7)
        for rule in rules.prefix(currentIndex(wait) + 2) { if let address = rule.address { byAddress[address.lowercased()] = rule } }
        // only the backup server answered: say so, never "not enough" (audit 2026-12-08-2 L21), told by the read itself
        // (2026-12-08-5 L26)
        let read = try await ChatService.shared.nodeAnsweredUtxos(Array(byAddress.keys))
        let coins = ChatService.shared.unreservedUtxos(read)
            .filter { $0.amount >= 1_000_000 && $0.isPlainSpendable && !isSpentHere(Self.name($0)) }
        // by the address each was read for: the node pool can leave a coin's own address empty (audit 2026-12-10-6 MO7)
        let groups = UTXOsByAddress.group(coins, asked: Array(byAddress.keys))
        let most = groups.max { a, b in a.value.reduce(UInt64(0)) { $0.addingSaturated($1.amount) } < b.value.reduce(UInt64(0)) { $0.addingSaturated($1.amount) } }
        return most.flatMap { group in byAddress[group.key].map { ($0, group.value, groups.count == 1) } }
    }

    /// The transaction a send would be, and what it pays the network. `amount` nil is everything one send can carry.
    func quote(_ wait: Int, amount: UInt64?, to address: String) async throws -> (amount: UInt64, fee: UInt64) {
        load()
        guard let root = CovenantKeys.root() else { throw Failure.signedOut }
        guard let source = try await source(wait) else { throw WaitingPeriod.Failure.notEnough }
        let transaction = try source.rule.start(amount: amount, to: address, coins: source.coins, root: root)
        return (transaction.outputs[0].value, Self.fee(of: transaction, coins: source.coins))
    }

    private static func fee(of transaction: KaspaRpcTransaction, coins: [UTXO]) -> UInt64 {
        let spent = Set(transaction.inputs.map { "\($0.previousOutpoint.transactionId.lowercased()):\($0.previousOutpoint.index)" })
        let total = coins.filter { spent.contains(name($0)) }.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        let paid = transaction.outputs.reduce(UInt64(0)) { $0.addingSaturated($1.value) }
        return total > paid ? total - paid : 0
    }

    /// Puts it on hold. Saved before it goes: whatever happens next, K knows where the Kaspa is.
    func start(_ wait: Int, amount: UInt64, to address: String, name: String?, expectedFee: UInt64?) async throws -> Hold {
        load()
        guard let root = CovenantKeys.root(), let owner = account else { throw Failure.signedOut }
        guard let source = try await source(wait) else { throw WaitingPeriod.Failure.notEnough }
        let rule = source.rule
        let coins = source.coins
        guard owner == account, let holdAddress = rule.holdAddress(for: address) else { throw Failure.signedOut }
        let transaction = try rule.start(amount: amount, to: address, coins: coins, root: root)
        // what the Review showed, or the Review again
        if let expectedFee, Self.fee(of: transaction, coins: coins) > expectedFee { throw SendFeeChangedError(feeSompi: Self.fee(of: transaction, coins: coins)) }
        let txId = KasiaTransactionBuilder.computeTransactionId(transaction).lowercased()
        let spent = transaction.inputs.map { "\($0.previousOutpoint.transactionId.lowercased()):\($0.previousOutpoint.index)" }
        // unsure until the node has answered: K closed in between can't tell
        var hold = Hold(txId: txId, wait: wait, index: rule.index, address: holdAddress, to: address.lowercased(), name: name, sompi: transaction.outputs[0].value, startedAt: Date(),
                        isUnsure: !Self.isFake, spent: spent)
        holds.removeAll { $0.txId == txId }
        holds.append(hold)
        spentHere.formUnion(spent)
        if !Self.isFake { save() }
        if Self.isFake { return hold }
        // its key is about to be seen: nothing goes there any more, whatever becomes of this
        advance(wait, to: rule.index + 1)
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
                    save()
                }
                throw error
            }
        }
        guard owner == account else { return hold }
        hold.isUnsure = false
        update(txId) { $0.isUnsure = false }
        if let held = balances[wait] {
            let left = Self.fee(of: transaction, coins: coins).addingSaturated(hold.sompi)
            balances[wait] = held > left ? held - left : 0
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
        let read = try await ChatService.shared.nodeAnsweredUtxos([hold.address])
        return read.first { $0.outpoint.transactionId.lowercased() == hold.txId && $0.outpoint.index == 0 && $0.isPlainSpendable }
    }

    private func rule(of hold: Hold) async -> WaitingPeriod? {
        let rules = await chain(hold.wait)
        return rules.indices.contains(hold.index) ? rules[hold.index] : nil
    }

    /// To the Safe Address, signed by the Recovery Phrase typed in (never kept): the account's words can't cancel.
    func cancel(_ hold: Hold, recoveryWords: [String]) async throws {
        load()
        guard let owner = account, let rule = await rule(of: hold) else { throw Failure.signedOut }
        guard let keys = VaultRecovery.keys(account: owner),
              let key = VaultRecovery.recoveryKey(words: recoveryWords, matching: keys) else { throw WaitingPeriod.Failure.notThisVault }
        guard busy.insert(hold.txId).inserted else { return }
        defer { busy.remove(hold.txId) }
        guard let coin = try await coin(of: hold), owner == account else {
            await refresh()
            throw Failure.gone
        }
        // it leaves the vault: an unknown outcome remembers its coin
        let txId = try await submit(try rule.cancel(coin, for: hold.to, recoveryKey: key), leaves: true)
        guard owner == account else { return }
        close(hold.txId, .cancelled, txId)
    }

    /// Everything in the vault to the Safe Address, signed by the Recovery Phrase typed in: what to do the moment a
    /// withdrawal you didn't start shows up, or the account's words may have leaked. Withdrawals on hold are cancelled
    /// too. Returns what was swept, in sompi.
    @discardableResult
    func sweep(_ wait: Int, recoveryWords: [String]) async throws -> UInt64 {
        load()
        guard let owner = account else { throw Failure.signedOut }
        guard let keys = VaultRecovery.keys(account: owner),
              let key = VaultRecovery.recoveryKey(words: recoveryWords, matching: keys) else { throw WaitingPeriod.Failure.notThisVault }
        var swept: UInt64 = 0
        // the holds first: each is a coin of its own
        for hold in waiting where hold.wait == wait && !busy.contains(hold.txId) {
            guard owner == account else { break }
            if (try? await cancel(hold, recoveryWords: recoveryWords)) != nil { swept = swept.addingSaturated(hold.sompi) }
        }
        let rules = await chain(wait)
        guard owner == account, !rules.isEmpty else { throw Failure.signedOut }
        // every rule up to just past the current one: what isn't held at the current one (more coins than a spend takes,
        // something added late) is on one before it
        var byAddress: [String: WaitingPeriod] = [:]
        for rule in rules.prefix(currentIndex(wait) + 2) { if let address = rule.address { byAddress[address.lowercased()] = rule } }
        let read = try await ChatService.shared.nodeAnsweredUtxos(Array(byAddress.keys))
        guard owner == account else { throw Failure.signedOut }
        let coins = read.filter { $0.isPlainSpendable && $0.amount >= 1_000_000 }
        for (address, found) in UTXOsByAddress.group(coins, asked: Array(byAddress.keys)) {
            guard let rule = byAddress[address], !found.isEmpty else { continue }
            // eight coins a spend, as many spends as it takes
            var left = found.sorted { $0.amount > $1.amount }
            while !left.isEmpty, owner == account {
                let batch = Array(left.prefix(WaitingPeriod.maxCoins))
                left.removeFirst(batch.count)
                let transaction = try rule.recover(batch, recoveryKey: key)
                let spent = transaction.inputs.map { "\($0.previousOutpoint.transactionId.lowercased()):\($0.previousOutpoint.index)" }
                spentHere.formUnion(spent)
                _ = try await submit(transaction, leaves: true)
                swept = swept.addingSaturated(transaction.outputs.first?.value ?? 0)
            }
        }
        guard owner == account else { return swept }
        balances[wait] = 0
        save()
        NotificationCenter.default.post(name: .ownAddressActivity, object: nil)
        return swept
    }

    /// The Safe Address of this account's vaults, once a Recovery Phrase was made.
    var safeAddress: String? {
        VaultRecovery.keys(account: account ?? WalletManager.shared.currentWallet?.publicAddress).flatMap { VaultRecovery.safeAddress(safeKey: $0.safe) }
    }

    /// Everything on the Safe Address to `destination`, signed with the Recovery Phrase's Safe Address key (typed in, never
    /// kept). Returns the transaction id.
    func moveFromSafe(to destination: String, recoveryWords: [String]) async throws -> String {
        load()
        guard let owner = account, let keys = VaultRecovery.keys(account: owner), let safe = VaultRecovery.safeAddress(safeKey: keys.safe) else {
            throw Failure.signedOut
        }
        guard let key = VaultRecovery.safeKey(words: recoveryWords, matching: keys) else { throw WaitingPeriod.Failure.notThisVault }
        guard KaspaAddress.isValidOnActiveNetwork(destination) else { throw KasiaError.invalidAddress }
        let coins = try await ChatService.shared.nodeAnsweredUtxos([safe]).filter { $0.isPlainSpendable }
        guard owner == account else { throw Failure.signedOut }
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        guard total > WaitingPeriod.minimumSompi else { throw WaitingPeriod.Failure.notEnough }
        let redeem = WaitingPeriod.safeRedeem(safeKey: keys.safe)
        let score = await NodePoolService.shared.currentVirtualDaaScore()
        // everything: a first build learns the fee, the second sends all but it, with no change
        func build(_ amount: UInt64) throws -> KaspaRpcTransaction {
            try KasiaTransactionBuilder.buildPlainTransferTx(from: safe, to: destination, amount: amount, senderPrivateKey: key, utxos: coins,
                                                             manualUtxos: coins, virtualDaaScore: score, senderRedeemScript: redeem)
        }
        let probe = try build(total - 1_000_000)
        let fee = total - probe.outputs.reduce(UInt64(0)) { $0.addingSaturated($1.value) }
        let transaction = try build(total - fee)
        let txId = try await submit(transaction, leaves: true)
        NotificationCenter.default.post(name: .ownAddressActivity, object: nil)
        return txId
    }

    /// The addresses a withdrawal would be spent from (each vault's current rule and the one after it), for the push
    /// service's `vault_addresses`: a push the moment one is spent (kachat-indexer docs/VAULT_SPENT_PUSH.md).
    func pushAddresses() -> [String] {
        guard let owner = account ?? WalletManager.shared.currentWallet?.publicAddress, owner == account else { return [] }
        var addresses: [String] = []
        for wait in waits {
            guard let rules = chains[wait], !rules.isEmpty else { continue }
            let at = currentIndex(wait)
            for rule in rules[at..<min(at + 2, rules.count)] { if let address = rule.address { addresses.append(address.lowercased()) } }
        }
        return Array(addresses.prefix(24))
    }

    /// `leaves`: the Kaspa goes out of the account (a send let through), so an unknown outcome
    /// remembers its coins. Never into a node's orphan pool (audit 2026-12-10-2 L7).
    private func submit(_ transaction: KaspaRpcTransaction, leaves: Bool) async throws -> String {
        let txId = KasiaTransactionBuilder.computeTransactionId(transaction).lowercased()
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
        if end == .sent, Date().timeIntervalSince(date) < 24 * 60 * 60, let hold = holds.first(where: { $0.txId == txId }) {
            GlobalNotificationCenter.shared.record(
                id: "waiting-sent-\(txId)", source: .wallet, title: AppLocalization.string("Your send left"),
                body: String(format: AppLocalization.string("%1$@ is on its way to %2$@."), "\(KaspaUnit.plain(hold.sompi)) \(KaspaUnit.symbol)", Self.title(of: hold)),
                timestamp: Int64(date.timeIntervalSince1970 * 1000), targetId: Covenants.bellTarget
            )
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
        guard let owner = account else { return }
        let due = waiting.filter { $0.leavesAt.timeIntervalSinceNow < 60 }
        guard !due.isEmpty, let score = await NodePoolService.shared.currentVirtualDaaScore() else { return }
        for hold in due {
            guard let rule = await rule(of: hold), owner == account, !busy.contains(hold.txId) else { continue }
            guard let coin = try? await coin(of: hold), owner == account else { continue }
            guard coin.blockDaaScore > 0, score > coin.blockDaaScore + rule.waitScore + 5 else { continue }
            guard busy.insert(hold.txId).inserted else { continue }
            defer { busy.remove(hold.txId) }
            do {
                let txId = try await submit(try rule.send(coin, to: hold.to), leaves: true)
                guard owner == account else { return }
                close(hold.txId, .sent, txId)
            } catch {
                AppLog.log("[Rules] letting one through: %@", error.localizedDescription)
            }
        }
    }

    static func title(of hold: Hold) -> String {
        if let name = hold.name, !name.isEmpty { return name }
        if let own = WalletManager.shared.ownAddressLabel(for: hold.to) { return own }
        if let contact = ContactsManager.shared.getContact(byAddress: hold.to) { return ContactsManager.shared.displayName(for: contact) }
        return "\(hold.to.prefix(12))...\(hold.to.suffix(6))"
    }

    // MARK: Reading

    /// What the network says: what each rule holds, and what became of each send.
    func refresh() async {
        load()
        if Self.isFake {
            balances = Dictionary(uniqueKeysWithValues: waits.map { ($0, 10_000_000_000) })
            return
        }
        guard let owner = account, !waits.isEmpty || holds.contains(where: { $0.end == nil }) else { return }
        // every rule up to the current one, and a few past it: another phone may have gone on
        var ruleAt: [String: WaitingPeriod] = [:]
        var nearest: Set<String> = []
        var used = ruleAddresses
        for wait in waits {
            let rules = await chain(wait)
            guard owner == account, !rules.isEmpty else { return }
            for rule in rules.prefix(currentIndex(wait) + 6) {
                guard let address = rule.address else { continue }
                ruleAt[address] = rule
                if rule.index <= currentIndex(wait) { used.insert(address.lowercased()) }
                if rule.index >= currentIndex(wait), rule.index < currentIndex(wait) + 2 { nearest.insert(address) }
            }
        }
        if used != ruleAddresses {
            ruleAddresses = used
            save()
        }
        let open = holds.filter { $0.end == nil }
        let holdAddresses = Set(open.map(\.address))
        var asked = Set(ruleAt.keys).union(holdAddresses)
        guard !asked.isEmpty else { return }
        let all: [UTXO]
        // Only some addresses read (the fallback below): a wait none of whose coins were seen is
        // unknown, never 0, since 0 is what allows Remove (audit 2026-12-10-2 L6).
        var partial = false
        if let found = try? await NodePoolService.shared.getUtxosByAddresses(Array(asked), allowRestFallback: false) {
            all = found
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
            all = found.utxos
        }
        guard owner == account else { return }
        let askedPlaces = Set(ruleAt.filter { asked.contains($0.key) }.map { "\($0.value.wait):\($0.value.index)" })
        var held: [Int: UInt64] = [:]
        var coins: [String: String] = [:]
        var stale: [(rule: WaitingPeriod, coins: [UTXO])] = []
        // by the address each coin was read for: the node pool can leave a coin's own address empty (audit 2026-12-10-6 MO7)
        let ruleAtLowered = Dictionary(ruleAt.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        for (address, found) in UTXOsByAddress.group(all.filter({ $0.covenantId == nil }), asked: Array(asked)) {
            guard let rule = ruleAtLowered[address] else { continue }
            for coin in found { coins[Self.name(coin)] = "\(rule.wait):\(rule.index)" }
            let real = found.filter { $0.amount >= 1_000_000 && !isSpentHere(Self.name($0)) }
            guard !real.isEmpty else { continue }
            held[rule.wait] = real.reduce(held[rule.wait] ?? 0) { $0.addingSaturated($1.amount) }
            if rule.index > currentIndex(rule.wait) { advance(rule.wait, to: rule.index) }
            stale.append((rule, real))
        }
        for wait in waits where held[wait] == nil {
            if partial {
                // as it was, or unknown (L6)
                if let known = balances[wait] { held[wait] = known }
            } else {
                held[wait] = 0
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
        for hold in open {
            if let coin = all.first(where: { $0.outpoint.transactionId.lowercased() == hold.txId && $0.outpoint.index == 0 }) {
                update(hold.txId) {
                    $0.score = coin.blockDaaScore
                    $0.sompi = coin.amount
                    $0.isUnsure = false
                    // still there two minutes after it was cancelled or let through: it wasn't
                    if let at = $0.pendingAt, Date().timeIntervalSince(at) > 120 {
                        $0.pending = nil
                        $0.pendingAt = nil
                        $0.endTxId = nil
                    }
                }
            } else if hold.pending != nil || Date().timeIntervalSince(hold.startedAt) > 60 {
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
        // nothing where Kaspa should be: another phone may be further along than the few rules looked at
        for wait in waits where held[wait] == 0 && Date().timeIntervalSince(followedAt[wait] ?? .distantPast) > 600 {
            followedAt[wait] = Date()
            await follow(wait, from: currentIndex(wait), coins: coins)
            guard owner == account else { return }
        }
        for (rule, coins) in stale where rule.index < currentIndex(rule.wait) { await moveOn(rule, coins) }
    }

    private func note(_ key: String) { if lookUp[key] == nil { lookUp[key] = Date() } }

    private func lookUpSpent(_ coins: [String: String]) async {
        let owner = account
        var namesAt: [[Int]: [(key: String, name: String)]] = [:]
        for key in lookUp.keys {
            let parts = key.split(separator: ":").map(String.init)
            guard parts.count >= 2, let wait = Int(parts[0]), let index = Int(parts[1]) else {
                lookUp[key] = nil
                continue
            }
            let name = parts.count == 4 ? "\(parts[2]):\(parts[3])" : ""
            // back on the node: the one asked before was behind
            if !name.isEmpty, coins[name] != nil { lookUp[key] = nil } else { namesAt[[wait, index], default: []].append((key, name)) }
        }
        for (place, entries) in namesAt {
            let found = await read(wait: place[0], index: place[1], isNews: true)
            guard owner == account else { return }
            guard let found else { continue }
            var isNew = false
            for entry in entries {
                if entry.name.isEmpty || found.spent.contains(entry.name) {
                    lookUp[entry.key] = nil
                    isNew = true
                } else if Date().timeIntervalSince(lookUp[entry.key] ?? Date()) > 24 * 60 * 60 {
                    // read well for a day, and no spend: the coin was never really there
                    lookUp[entry.key] = nil
                }
            }
            if isNew, !found.spent.isEmpty { await follow(place[0], from: place[1] + 1, coins: coins) }
            guard owner == account else { return }
            save()
        }
    }

    /// Along the chain for as long as each rule has been spent from. Something received and not spent that the node doesn't
    /// have was spent a moment ago: looked up again.
    private func follow(_ wait: Int, from start: Int, coins: [String: String]) async {
        let owner = account
        for index in start..<max(start, WaitingPeriod.chainLength) {
            let found = await read(wait: wait, index: index, isNews: true)
            guard owner == account else { return }
            guard let found else {
                if index > start { note("\(wait):\(index)") }
                return
            }
            for name in found.received.subtracting(found.spent).subtracting(spentHere) where coins[name] == nil { note("\(wait):\(index):\(name)") }
            if found.spent.isEmpty { return }
        }
    }

    /// Kaspa on an address whose key has been shown (more coins than one send could take, a cancelled send that came back
    /// after another had gone, something added late) goes along to the next, with no wait.
    private func moveOn(_ rule: WaitingPeriod, _ coins: [UTXO]) async {
        guard let owner = account, let root = CovenantKeys.root() else { return }
        // never a coin another refresh or a send is already spending from here (audit 2026-12-07 L20)
        // never coins only the REST API listed: it can't say whether one is still there (audit 2026-12-08-2 L21)
        let free = ChatService.shared.unreservedUtxos(coins).filter { $0.isPlainSpendable && !isSpentHere(Self.name($0)) }
        // Down to the least a cancelled send comes back as (a hold is at least the minimum, its
        // cancel leaves at most MAX_FEE to the miners): 2 × the minimum left cancelled holds under
        // 0.4 KAS behind a shown key. `move` itself refuses when the coins can't pay its fee or
        // storage mass (audit 2026-12-07 L21).
        guard free.reduce(UInt64(0), { $0.addingSaturated($1.amount) }) >= WaitingPeriod.minimumSompi - WaitingPeriod.maxFeeSompi,
              let transaction = try? rule.move(free, root: root) else { return }
        let spent = transaction.inputs.map { "\($0.previousOutpoint.transactionId.lowercased()):\($0.previousOutpoint.index)" }
        // A failure takes back only the marks this call added: an overlapping refresh's move of
        // the same coins failed as a double spend and cleared the one that went out (L20).
        let added = Set(spent).subtracting(spentHere)
        do {
            spentHere.formUnion(spent)
            for name in spent { movedAt[name] = Date() }
            _ = try await submit(transaction, leaves: false)
            AppLog.log("[Rules] moved %d coins on from rule %d", spent.count, rule.index)
        } catch {
            if owner == account, !(error is SendOutcomeUnknownError) { spentHere.subtract(added) }
            AppLog.log("[Rules] moving on: %@", error.localizedDescription)
        }
    }

    /// Its Kaspa isn't there any more: where it went.
    private func settle(_ hold: Hold) async {
        let owner = account
        let history = await ChatService.shared.fetchFullTransactionsResult(for: hold.address, pageSize: 50, maxTransactions: 1_000)
        guard owner == account, history.complete else { return }
        let spend = history.transactions.first { tx in
            tx.isAccepted != false && (tx.inputs ?? []).contains { $0.previousOutpointHash?.lowercased() == hold.txId && $0.previousOutpointIndex == "0" }
        }
        if let spend {
            let went = spend.outputs.first?.scriptPublicKeyAddress?.lowercased()
            // a 0 block time is now, never 1970 (audit 2026-12-08-6 M8)
            finish(hold.txId, went == hold.to ? .sent : .cancelled, spend.transactionId.lowercased(), at: GiftRequestManager.when(spend))
        } else if hold.score == nil, history.transactions.count < 1_000, !history.transactions.contains(where: { $0.transactionId.lowercased() == hold.txId }),
                  Date().timeIntervalSince(hold.startedAt) > 30 * 60 {
            // it never got there: no node ever showed it either (one that did, and a history that's behind, is still a send)
            drop(hold)
        }
    }

    /// One rule's history: the coins it received and the ones spent from it. The sends it started that this phone didn't are
    /// put on the list. Nil when it couldn't be read.
    private func read(wait: Int, index: Int, isNews: Bool) async -> (received: Set<String>, spent: Set<String>)? {
        guard let owner = account else { return nil }
        let rules = await chain(wait)
        guard rules.indices.contains(index), let address = rules[index].address else { return nil }
        let rule = rules[index]
        let history = await ChatService.shared.fetchFullTransactionsResult(for: address, pageSize: 50, maxTransactions: 2_000)
        guard owner == account, history.complete else { return nil }
        var received: Set<String> = []
        var spent: Set<String> = []
        for tx in history.transactions where tx.isAccepted != false {
            for output in tx.outputs where output.scriptPublicKeyAddress?.lowercased() == address {
                received.insert("\(tx.transactionId.lowercased()):\(output.index)")
            }
            let used = (tx.inputs ?? []).filter { $0.previousOutpointAddress?.lowercased() == address }
            guard !used.isEmpty else { continue }
            for input in used { if let hash = input.previousOutpointHash?.lowercased(), let at = input.previousOutpointIndex { spent.insert("\(hash):\(at)") } }
            guard !holds.contains(where: { $0.txId == tx.transactionId.lowercased() }),
                  let payload = tx.payload.flatMap({ Data(hexString: $0) }).flatMap({ String(data: $0, encoding: .utf8) }),
                  payload.hasPrefix(WaitingPeriod.payloadPrefix) else { continue }
            let to = String(payload.dropFirst(WaitingPeriod.payloadPrefix.count)).lowercased()
            // the payload only says who; the script has to agree
            guard let output = tx.outputs.first, let holdAddress = rule.holdAddress(for: to),
                  output.scriptPublicKeyAddress?.lowercased() == holdAddress else { continue }
            // a 0 block time is now, never 1970: dated 1970 it read as already over and never warned (audit 2026-12-08-6 M8)
            let at = GiftRequestManager.when(tx)
            let hold = Hold(txId: tx.transactionId.lowercased(), wait: wait, index: index, address: holdAddress, to: to, sompi: output.amount, startedAt: at)
            holds.append(hold)
            save()
            if hold.leavesAt > Date() {
                remind(about: hold)
                if isNews { warn(about: hold) }
            }
        }
        if !spent.isEmpty { advance(wait, to: index + 1) }
        return (received, spent)
    }

    /// Once per account on this phone: which waits were ever used, how far along each is, and the sends they started.
    private func discover() async {
        guard let owner = account else { return }
        // the waits K offered as buttons, then any the vault's record names (a wait picked on the wheel)
        let recorded = VaultRecovery.recordedWaits(account: owner).filter { !WaitingPeriod.choices.contains($0) }
        for wait in WaitingPeriod.choices + recorded {
            guard await discover(wait, adds: true), owner == account else { return }
        }
        UserDefaults.standard.set(true, forKey: Self.lookedKey(owner))
        // a wait never used holds nothing: its 1,000 rules leave memory, made again by `chain` if it's ever asked for
        // (audit 2026-12-10 L9: all 6,000 stayed while Waiting Period is Coming Soon)
        chains = chains.filter { entry in waits.contains(entry.key) || holds.contains { $0.wait == entry.key && $0.end == nil } }
    }

    /// False when it couldn't be read to the end.
    private func discover(_ wait: Int, adds: Bool) async -> Bool {
        guard let owner = account else { return false }
        let rules = await chain(wait)
        guard owner == account, !rules.isEmpty else { return false }
        var from = 0
        // a hundred at a time, on while the last of them still show something
        while from < rules.count {
            let window = Array(rules[from..<min(from + 100, rules.count)])
            var indexOf: [String: Int] = [:]
            for rule in window { if let address = rule.address { indexOf[address] = rule.index } }
            guard let active = await AddressActivityService.lastActivity(for: Array(indexOf.keys)), owner == account else { return false }
            let used = active.keys.compactMap { indexOf[$0.lowercased()] }.sorted()
            for index in used {
                guard await read(wait: wait, index: index, isNews: false) != nil, owner == account else { return false }
                advance(wait, to: index)
            }
            if !used.isEmpty, !waits.contains(wait), adds || holds.contains(where: { $0.wait == wait && $0.end == nil }) {
                waits = (waits + [wait]).sorted()
                save()
            }
            guard let last = used.last, last >= from + window.count - 20 else { break }
            from += window.count
        }
        return true
    }

    /// On opening K, coming back to it, and while it's open.
    func run() async {
        load()
        if Self.isFake {
            waits = [600, 86_400]
            return await refresh()
        }
        // one left running for the account before never holds this one up
        guard let owner = account, runningFor != owner else { return }
        runningFor = owner
        defer { if runningFor == owner { runningFor = nil } }
        // the vault's Recovery Phrase public key, found again from the words (its sealed record on chain): read at most
        // once an hour while there's none, since an account with no vault has none to find
        if VaultRecovery.keys(account: owner) == nil {
            guard Date().timeIntervalSince(restoreTriedAt[owner] ?? .distantPast) > 3600 else { return }
            restoreTriedAt[owner] = Date()
            guard await VaultRecovery.restore() == true, owner == account else { return }
            chains = [:]
        }
        if !UserDefaults.standard.bool(forKey: Self.lookedKey(owner)) { await discover() }
        guard owner == account, !waits.isEmpty || holds.contains(where: { $0.end == nil }) else { return }
        // the recovery key's record not on chain yet (no Kaspa on the Chatting Address when the vault was made): again
        // also when a wait picked on the wheel isn't in it yet: without it the words couldn't find that vault
        if let keys = VaultRecovery.keys(account: owner), VaultRecovery.needsRecord(account: owner, waits: waits),
           Date().timeIntervalSince(recordTriedAt ?? .distantPast) > 600 {
            recordTriedAt = Date()
            try? await VaultRecovery.record(keys: keys, waits: waits)
            guard owner == account else { return }
        }
        await refresh()
        await letThrough()
        guard owner == account else { return }
        remindAll()
        startLoop()
    }

    /// With anything under a rule, the network is asked on the shared beat while K is open, every minute or so.
    private func startLoop() {
        guard loop == nil, !waits.isEmpty else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await ForegroundBeat.sleepUntilNextBeat(offset: 3)
                guard let self, self.account == WalletManager.shared.currentWallet?.publicAddress, self.account != nil else { break }
                guard UIApplication.shared.applicationState == .active else { continue }
                let isSoon = !self.lookUp.isEmpty || self.holds.contains { $0.pending != nil } || self.waiting.contains { $0.leavesAt.timeIntervalSinceNow < 90 || Date().timeIntervalSince($0.startedAt) < 180 }
                if !isSoon, Int(Date().timeIntervalSince1970 / 60) % 2 == 1 { continue }
                await self.run()
            }
            if !Task.isCancelled { self?.loop = nil }
        }
    }

    /// The next moment K could let one through, for a wake-up in the background.
    var nextLeavesAt: Date? {
        load()
        return waiting.first?.leavesAt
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
        let open = waiting.filter { !$0.isUnsure }
        guard AppSettings.load().notificationsEnabled else {
            for hold in open { forgetReminder(hold.txId) }
            return
        }
        for hold in open where !reminded.contains(hold.txId) && hold.leavesAt.addingTimeInterval(60) > Date() { remind(about: hold) }
    }

    /// The network lets it through, but something has to ask it to: K, when it's open. This says when to open it.
    private func remind(about hold: Hold) {
        guard AppSettings.load().notificationsEnabled else { return }
        reminded.insert(hold.txId)
        let content = UNMutableNotificationContent()
        content.title = AppLocalization.string("Your send can leave now")
        // it may come while another account is signed in
        if WalletManager.shared.savedAccounts.count > 1, let name = WalletManager.shared.currentWallet?.alias { content.subtitle = name }
        content.body = String(format: AppLocalization.string("Open K for a moment and %1$@ goes to %2$@."), "\(KaspaUnit.plain(hold.sompi)) \(KaspaUnit.symbol)", Self.title(of: hold))
        content.sound = AppSettings.load().incomingNotificationSoundEnabled ? .default : nil
        content.threadIdentifier = Self.threadId
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(60, hold.leavesAt.timeIntervalSinceNow + 60), repeats: false)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.reminderId(hold.txId), content: content, trigger: trigger))
    }

    /// A send nobody started here: there's time to stop it.
    private func warn(about hold: Hold) {
        let body = String(format: AppLocalization.string("%1$@ is on hold for %2$@, and it wasn't started on this phone. Not you? Cancel it in Wallet > Covenants."),
                          "\(KaspaUnit.plain(hold.sompi)) \(KaspaUnit.symbol)", Self.title(of: hold))
        GlobalNotificationCenter.shared.record(id: "waiting-foreign-\(hold.txId)", source: .wallet, title: AppLocalization.string("A send was started"), body: body,
                                               timestamp: Int64(Date().timeIntervalSince1970 * 1000), targetId: Covenants.bellTarget)
        guard AppSettings.load().notificationsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = AppLocalization.string("A send was started")
        content.body = body
        content.sound = AppSettings.load().incomingNotificationSoundEnabled ? .default : nil
        content.threadIdentifier = Self.threadId
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "waiting-foreign-\(hold.txId)", content: content, trigger: nil))
    }
}
