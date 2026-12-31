import Foundation
import CryptoKit
import P256K
import UIKit

extension KachatNames {
    /// A registration in flight: commit -> wait `tCommit` DAA -> register. Kept per wallet in
    /// Application Support (the salt in the Keychain), so it resumes after a relaunch.
    struct PendingRegistration: Codable, Identifiable, Equatable {
        enum Stage: String, Codable {
            /// the commit transaction was built and is being submitted
            case committing
            /// the commit is on chain (or about to be); waiting until it is `tCommit` deep
            case waiting
            /// the registration was submitted
            case registering
            case registered
            /// someone registered the name first; the commit can be cancelled
            case taken
            case failed
            case cancelling
            case cancelled
        }

        /// Names the salt in the Keychain.
        var id: String
        var name: String
        var years: Int64
        /// x-only owner key, hex
        var owner: String
        var commitTxId: String
        /// the commit's P2SH script, hex
        var commitScript: String
        /// the commit UTXO's DAA score once seen
        var commitDaa: UInt64?
        var registerTxId: String?
        /// Every register sent (a resend after two minutes replaces `registerTxId`), so one that
        /// lands late still counts as this claim's registration.
        var registerTxIds: [String]? = nil
        /// The reclaim this registration sent to free a lapsed old record of the name first, and
        /// the gap it reopens (hex), which is that reclaim's output 0.
        var reclaimTxId: String? = nil
        var reclaimLo: String? = nil
        var reclaimHi: String? = nil
        /// When the current commit went out, and how many times it was sent again after a node
        /// dropped it (a busy network evicts low-fee transactions).
        var commitSentAt: Int64? = nil
        var commitResends: Int? = nil
        /// Every commit sent: an earlier one can still be waiting in a mempool.
        var commitTxIds: [String]? = nil
        /// The coins ("txid:index") every send of the commit spent; nil for claims from before it
        /// was kept, whose coins are unknown. Once all are spent by something else, no send of the
        /// commit can ever land (`canDismissUnsent`).
        var commitInputs: [String]? = nil
        var cancelTxId: String?
        var stage: Stage
        var createdAt: Int64
        var updatedAt: Int64
        var lastError: String?
        /// The price the person confirmed for the whole registration (sompi). The registration
        /// never pays more (registry v4's prices are fixed, so it never has to).
        var maxPrice: UInt64?
        /// The fee speed chosen when claiming (`WithdrawFeeTier` raw value), applied to the commit
        /// and, at the current network rate, to the register. nil (claims from before): Priority.
        var feeTier: String? = nil
        /// A fee of the person's own (the claim review's Edit), as a rate in sompi per gram: used
        /// for the commit and the register in place of `feeTier`.
        var customFeerate: Double? = nil
        /// A newer claim of the same name started while this one had failed (its id): this one's Try Again is refused
        /// while that one runs, so two commits never go out for one name (audit 2026-12-10-6 R1).
        var supersededBy: String? = nil

        /// Still shown on the hub.
        var isOpen: Bool { stage != .cancelled }
        /// The driver has work to do.
        var needsDriving: Bool { [.committing, .waiting, .registering, .cancelling].contains(stage) }
    }
}

/// The `.kachat` actions: every operation the screens offer, built with the pure builders over
/// UTXOs re-read from a node, signed with the wallet key and submitted (`KachatNamesService`),
/// plus the registration driver (commit, wait, register - resumable). Testnet-10 only: each entry
/// goes through `KachatNamesService.requireLaunched()`. Every action returns its txid and refreshes
/// the registry once the transaction is accepted.
@MainActor
final class KachatNamesActions: ObservableObject {
    /// A name in a log line: the first bytes of its hash, never the name, so the Diagnostics file doesn't pair a claim
    /// still being committed (hidden until it registers) with its commit (audit 2026-12-10-4 L4).
    nonisolated static func logTag(_ name: String) -> String {
        SHA256.hash(data: Data(name.lowercased().utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    static let shared = KachatNamesActions()

    @Published private(set) var pending: [KachatNames.PendingRegistration] = []
    /// Saved claims this build couldn't read, written back unchanged on every save (audit 2026-12-10-3 M1).
    private var unreadablePending: [Data] = []
    /// The registrations still open (in progress, or finished and not yet dismissed): the
    /// .kachat screen's claims button lists them.
    var openRegistrations: [KachatNames.PendingRegistration] { pending.filter(\.isOpen) }

    /// The registration whose progress half sheet the app shows by itself
    /// (`KachatRegistrationPresenter`): set once per launch when a claim is still in progress,
    /// since it needs the app open to finish. Swiping the sheet away clears it.
    @Published var autoPresentedRegistration: String?
    private var autoPresentedThisLaunch = false
    /// The virtual DAA score the driver last saw (registration progress).
    @Published private(set) var virtualDaa: UInt64?
    /// Expired offers this app is sending back to their buyers (see `returnExpiredOffers`).
    @Published private(set) var returningOffers: Set<String> = []

    private var pendingWallet: String?
    private var driver: Task<Void, Never>?
    /// Which driver is the current one: a cancelled driver ending late never clears a newer one's slot (audit 2026-12-10-5 M3).
    private var driverToken = UUID()

    private init() {}

    private var service: KachatNamesService { KachatNamesService.shared }
    private var registry: KachatNamesRegistry { KachatNamesRegistry.shared }

    enum ActionError: LocalizedError {
        case noWallet
        case keyMismatch
        case invalidKey(String)
        case noSalt
        case notRegisterable(String)
        /// renew before its window: the network's time has not reached `expiresAt - renewWindowMs`
        case renewalNotOpen(opensMs: Int64)
        /// extend past `periodStart + maxYears`
        case periodFull(renewalOpensMs: Int64)
        /// the record has no periodStart (an indexer without the field), so its state is unknown
        case periodUnknown
        /// the transaction would pay more than the price the person confirmed
        case priceChanged(UInt64)
        /// the rebuilt transaction's network fee is above the one the person saw
        case feeChanged(UInt64)
        /// registry v5: registering opens at the migration deadline, once the old registry's names
        /// are imported
        case registrationNotOpen(opensMs: Int64)
        /// a claim of this name is already running on this account (`id`): a second would pay a second commit
        /// (audit 2026-12-10-5 M1)
        case alreadyClaiming(name: String, id: String)

        /// Registering can't start yet - shown as a notice, not an error.
        var isNotOpenYet: Bool {
            switch self {
            case .registrationNotOpen: return true
            default: return false
            }
        }

        var errorDescription: String? {
            switch self {
            case .noWallet: return AppLocalization.string("No wallet is open.")
            case .keyMismatch: return AppLocalization.string("This wallet's key does not match its address.")
            case .invalidKey(let what): return String(format: AppLocalization.string("%@ is not a valid key (not on the secp256k1 curve)."), what)
            case .noSalt: return AppLocalization.string("The secret for this registration is missing on this device.")
            case .notRegisterable(let why): return why
            case .renewalNotOpen(let opens):
                return String(format: AppLocalization.string("Renewal opens on %@"), KachatNamesActions.dayString(opens))
            case .periodFull(let opens):
                return String(format: AppLocalization.string("This name is already paid up to its longest period. Renewal opens on %@."),
                              KachatNamesActions.dayString(opens))
            case .periodUnknown:
                return AppLocalization.string("The names indexer didn't send this name's paid period. Pull to refresh and try again.")
            case .priceChanged(let price):
                return String(format: AppLocalization.string("The price changed to %@ since you confirmed. Nothing was sent. Check the new price and confirm again."),
                              KaspaUnit.groupedAmount(price))
            case .feeChanged(let fee):
                return String(format: AppLocalization.string("The network fee went up to %@ since you confirmed. Nothing was sent. Check the new fee and confirm again."),
                              KaspaUnit.groupedAmount(fee))
            case .registrationNotOpen(let opens):
                return String(format: AppLocalization.string("Names are moving to the new registry. New names can be claimed from %@."),
                              KachatNamesActions.dayString(opens))
            case .alreadyClaiming(let name, _):
                return String(format: AppLocalization.string("You're already claiming %@. Its progress is under Names being claimed."),
                              KachatNameLabel.display(name))
            }
        }
    }

    /// A unix-ms day ("Oct 12, 2027") in the in-app language, with the time when it is within two
    /// days (testnet's 24-hour periods, or a renewal that opens tomorrow).
    /// Registry v5 refuses `register` until the migration deadline; checked against the wall clock
    /// with the 3-minute margin `registerNow` takes off it.
    static func requireRegistrationOpen(_ m: KachatNames.Manifest) async throws {
        guard let deadline = m.params.migration?.deadlineMs,
              KachatNames.nowMs() - 180_000 < deadline else { return }
        throw ActionError.registrationNotOpen(opensMs: deadline + 180_000)
    }

    nonisolated static func dayString(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.locale = AppLocalization.locale
        f.dateStyle = .medium
        f.timeStyle = abs(ms - KachatNames.nowMs()) < 2 * 86_400_000 ? .short : .none
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
    }

    // MARK: - Wallet

    struct Signer {
        let address: String
        let privateKey: Data
        let me: Data
    }

    /// The current wallet's address on this network, its key and x-only key (they must agree).
    func signer() throws -> Signer {
        try service.requireLaunched()
        guard let address = WalletManager.shared.currentWallet?.publicAddress.lowercased(), address.hasPrefix(KachatNamesService.addressPrefix + ":"),
              let key = WalletManager.shared.getPrivateKey() else { throw ActionError.noWallet }
        let me = try KachatNamesService.xonlyKey(privateKey: key)
        guard KachatNamesRegistry.keyOf(address) == me else { throw ActionError.keyMismatch }
        return Signer(address: address, privateKey: key, me: me)
    }

    /// The current wallet's chatting address and key on the network the app runs on - the
    /// profile record's signer. Unlike `signer()` it isn't testnet-only: profiles work on mainnet
    /// before its registry launches (`KachatNamesService.profilesEnabled`).
    func profileSigner() throws -> Signer {
        guard KachatNamesService.profilesEnabled else { throw KachatNamesService.ServiceError.testnetOnly }
        guard let address = WalletManager.shared.currentWallet?.publicAddress.lowercased(),
              let key = WalletManager.shared.getPrivateKey() else { throw ActionError.noWallet }
        guard NetworkType.isOnActiveNetwork(address) else { throw KachatNamesService.ServiceError.wrongAddressNetwork }
        let me = try KachatNamesService.xonlyKey(privateKey: key)
        guard let a = KaspaAddress(address: address), a.type == .pubKey, a.payload == me else { throw ActionError.keyMismatch }
        return Signer(address: address, privateKey: key, me: me)
    }

    /// Which of this wallet's own addresses holds a name.
    enum OwnAddress: Equatable {
        case chatting
        /// A spending address: the app derives its key, so owner actions sign with it.
        case spending(index: Int, address: String)
        /// A KasSigner (watch-only) address: owner actions need the device to sign.
        case kasSigner(account: String, index: Int, address: String)
    }

    /// Whether `owner` (an x-only key) is one of this wallet's addresses, and which: the main
    /// address, a revealed spending address, or a KasSigner account address. nil = someone else.
    func ownAddress(of owner: Data) -> OwnAddress? {
        if owner == myKey { return .chatting }
        let wallet = WalletManager.shared
        let spending = wallet.spendingAddresses(inRange: 0..<(max(0, wallet.maxSpendingAddressIndex) + 1))
        for (index, address) in spending.sorted(by: { $0.key < $1.key }) where KachatNamesRegistry.keyOf(address) == owner {
            return .spending(index: index, address: address)
        }
        let cold = ColdStorageManager.shared
        for account in cold.accounts {
            for index in 0...max(0, account.maxAddressIndex) {
                if let address = cold.address(for: account, at: index), KachatNamesRegistry.keyOf(address) == owner {
                    return .kasSigner(account: account.label, index: index, address: address)
                }
            }
        }
        return nil
    }

    /// The signer for `op`. Owner-only actions (transfer, list/delist, accept, release) on a name
    /// held by one of this wallet's spending addresses sign - and pay their fee - from that
    /// address. Everything else, including extend and renew (anyone may pay those), uses the
    /// chatting address.
    private func signer(for op: Operation) throws -> Signer {
        let heldBy: Data?
        switch op {
        case .transfer(let n, _), .list(let n, _), .release(let n): heldBy = n.owner
        case .accept(_, let n): heldBy = n.owner
        // the seller declines with the key the offer was made to
        case .decline(let o): heldBy = o.seller
        default: heldBy = nil
        }
        if let owner = heldBy, case .spending(let index, let address)? = ownAddress(of: owner) {
            return try spendingSigner(index: index, address: address, expected: owner)
        }
        switch op {
        // an offer is withdrawn with the key it was made from (a refund is anyone's, but the
        // buyer's own address pays its fee the same way)
        case .withdraw(let o), .refund(let o):
            if let mine = try? ownerSigner(o.buyer) { return mine }
            return try signer()
        // paid by, and (buy, offer) belonging to, the chatting address
        case .buy, .offer, .extend, .renew:
            return try buyerSigner()
        default:
            return try signer()
        }
    }

    /// A spending address's signer, checked against the key it must have.
    private func spendingSigner(index: Int, address: String, expected: Data?) throws -> Signer {
        try service.requireLaunched()
        guard address.lowercased().hasPrefix(KachatNamesService.addressPrefix + ":"), NetworkType.isOnActiveNetwork(address) else {
            throw KachatNamesService.ServiceError.wrongAddressNetwork
        }
        guard let key = WalletManager.shared.spendingPrivateKey(at: index) else { throw ActionError.noWallet }
        let me = try KachatNamesService.xonlyKey(privateKey: key)
        guard me == (expected ?? KachatNamesRegistry.keyOf(address)) else { throw ActionError.keyMismatch }
        return Signer(address: address.lowercased(), privateKey: key, me: me)
    }

    /// The signer for whichever of this wallet's addresses holds `owner` (the chatting address or
    /// a spending address) - a claim in progress keeps the address it was started from.
    func ownerSigner(_ owner: Data) throws -> Signer {
        switch ownAddress(of: owner) {
        case .chatting?: return try signer()
        case .spending(let index, let address)?: return try spendingSigner(index: index, address: address, expected: owner)
        default: throw ActionError.keyMismatch
        }
    }

    /// Who buys: claims, purchases, offers, extend and renew always pay from - and a new name
    /// always belongs to - the chatting address (owner's call, 2026-10-21: no Buy From picker).
    /// Names an earlier build bought from a spending address keep that owner, and the owner's
    /// own key still signs for them (`signer(for:)`, `ownAddress(of:)`).
    func buyerSigner() throws -> Signer {
        try signer()
    }

    /// Who pays `op` (and, for a buy or an offer, who it belongs to), for the confirmation's
    /// balance line - the same choice `signer(for:)` makes, without touching a private key.
    func payer(for op: Operation) -> (address: String, key: Data)? {
        let held: Data?
        switch op {
        case .transfer(let n, _), .list(let n, _), .release(let n): held = n.owner
        case .accept(_, let n): held = n.owner
        case .decline(let o): held = o.seller
        case .withdraw(let o), .refund(let o): held = o.buyer
        default: held = nil
        }
        if let held, case .spending(_, let address)? = ownAddress(of: held) {
            return (address.lowercased(), held)
        }
        guard let me = myKey, let address = myAddress else { return nil }
        return (address, me)
    }

    // MARK: - Addresses the marketplace bought with

    private var marketAddressesKey: String? {
        myAddress.map { "kachat_market_addresses.\($0)" }
    }

    /// Spending addresses an earlier build bought with (the retired Buy From picker), per wallet:
    /// Your Domains and the marketplace still list the names and offers they hold next to the
    /// chatting address's. Nothing adds to it any more.
    var marketAddresses: [String] {
        guard let key = marketAddressesKey else { return [] }
        return UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    // MARK: - This wallet's keys (IOS-085 / XP-024)

    private var ownKeyCache: (key: String, keys: Set<Data>)?

    /// The main key and every revealed spending address's key: a name or an offer on any of
    /// them is this wallet's, on every device restored from the seed - not only on the one that
    /// bought it. Worked out once per account and address count, so a view body may ask.
    var allOwnKeys: Set<Data> {
        guard let wallet = myAddress else { return [] }
        let manager = WalletManager.shared
        let cacheKey = "\(wallet)|\(manager.maxSpendingAddressIndex)|\(marketAddresses.count)"
        if let cached = ownKeyCache, cached.key == cacheKey { return cached.keys }
        var keys: Set<Data> = []
        if let me = myKey { keys.insert(me) }
        for (_, address) in manager.spendingAddresses(inRange: 0..<(max(0, manager.maxSpendingAddressIndex) + 1)) {
            if let key = KachatNamesRegistry.keyOf(address) { keys.insert(key) }
        }
        for address in marketAddresses {
            if let key = KachatNamesRegistry.keyOf(address) { keys.insert(key) }
        }
        ownKeyCache = (cacheKey, keys)
        return keys
    }

    func isOwnKey(_ key: Data) -> Bool { allOwnKeys.contains(key) }

    private var nameKeysCache: (key: String, at: Date, keys: [Data])?

    /// The keys worth asking the registry about (one lookup each): the main key, then every
    /// revealed spending address that has ever been used - a name or an offer needs KAS on its
    /// address - and the addresses Buy From was set to. The used/unused answers are cached (used
    /// is for good), so after the first time this costs no requests; the list itself is kept
    /// ten minutes.
    func ownNameKeys() async -> [Data] {
        guard let wallet = myAddress, let me = myKey else { return [] }
        let manager = WalletManager.shared
        let cacheKey = "\(wallet)|\(manager.maxSpendingAddressIndex)|\(marketAddresses.count)"
        if let cached = nameKeysCache, cached.key == cacheKey, Date().timeIntervalSince(cached.at) < 600 {
            return cached.keys
        }
        let spending = manager.spendingAddresses(inRange: 0..<(max(0, manager.maxSpendingAddressIndex) + 1))
            .sorted { $0.key < $1.key }.map(\.value)
        let hints = Set(marketAddresses)
        let chat = ChatService.shared
        var used: [String: Bool] = [:]
        var toProbe: [String] = []
        for address in spending {
            if hints.contains(address.lowercased()) { used[address] = true; continue }
            if let known = chat.cachedSpendingAddressUsedState(address) { used[address] = known } else { toProbe.append(address) }
        }
        var pending = toProbe.makeIterator()
        await withTaskGroup(of: (String, Bool?).self) { group in
            for _ in 0..<8 {
                guard let address = pending.next() else { break }
                group.addTask { (address, await chat.spendingAddressUsedState(address)) }
            }
            while let (address, answer) = await group.next() {
                used[address] = answer ?? false
                if let next = pending.next() {
                    group.addTask { (next, await chat.spendingAddressUsedState(next)) }
                }
            }
        }
        var keys = [me]
        for address in spending where used[address] == true {
            if let key = KachatNamesRegistry.keyOf(address), !keys.contains(key) { keys.append(key) }
        }
        for address in marketAddresses {
            if let key = KachatNamesRegistry.keyOf(address), !keys.contains(key) { keys.append(key) }
        }
        guard myAddress == wallet else { return [] }
        nameKeysCache = (cacheKey, Date(), keys)
        return keys
    }

    /// Every name (`includeInactive`) or held name, and every open offer, on this wallet's keys
    /// (`ownNameKeys`), asked a few at a time.
    func ownNamesAndOffers(heldOnly: Bool) async throws -> (names: [KachatNames.NameInfo], offers: [KachatNames.OfferInfo]) {
        let keys = await ownNameKeys()
        let registry = KachatNamesRegistry.shared
        var names: [KachatNames.NameInfo] = []
        var offers: [KachatNames.OfferInfo] = []
        let lookUp: @MainActor (Data) async throws -> ([KachatNames.NameInfo], [KachatNames.OfferInfo]) = { key in
            let n = heldOnly ? try await registry.heldNames(owner: key) : try await registry.names(owner: key, includeInactive: true)
            let o = try await registry.myOffers(buyer: key)
            return (n, o)
        }
        try await withThrowingTaskGroup(of: ([KachatNames.NameInfo], [KachatNames.OfferInfo]).self) { group in
            var it = keys.makeIterator()
            for _ in 0..<4 {
                guard let key = it.next() else { break }
                group.addTask { try await lookUp(key) }
            }
            while let (n, o) = try await group.next() {
                names += n
                offers += o
                if let key = it.next() { group.addTask { try await lookUp(key) } }
            }
        }
        return (names, offers)
    }

    /// The current wallet's x-only key, without touching the private key.
    var myKey: Data? {
        guard let address = WalletManager.shared.currentWallet?.publicAddress else { return nil }
        return KachatNamesRegistry.keyOf(address)
    }

    var myAddress: String? { WalletManager.shared.currentWallet?.publicAddress.lowercased() }

    /// A key a name or an offer will be locked to must be a point on the curve: the contracts
    /// cannot check it, and an invalid owner locks a name until it lapses.
    nonisolated static func validateKey(_ xonly: Data, _ what: String) throws {
        guard xonly.count == 32, xonly != KachatNames.zero32 else { throw ActionError.invalidKey(what) }
        do {
            _ = try P256K.KeyAgreement.PublicKey(dataRepresentation: Data([0x02]) + xonly, format: .compressed)
        } catch {
            throw ActionError.invalidKey(what)
        }
    }

    // MARK: - Fees

    /// The network's fee picture: what Normal pays (sompi per gram) and how long it is expected
    /// to wait, and the priority rate. From a node; the REST API only if no node answers.
    struct FeeEstimate: Equatable {
        var normal: Double
        var normalSeconds: Double
        var priority: Double
        var prioritySeconds: Double

        /// Busy: Normal costs above the relay floor, or isn't expected in the next few blocks.
        var isBusy: Bool { normal > KachatNames.minFeerate * 1.5 || normalSeconds > 10 }
    }

    /// The fee a name transaction pays: a speed (the Send screens' Normal / Fast / Priority, as
    /// multiples of the network's Normal rate), or a total the person typed.
    enum FeeChoice: Equatable {
        case tier(WithdrawFeeTier)
        /// the whole network fee, sompi
        case customTotal(UInt64)
    }

    /// A fee somebody typed is paid as typed: it doesn't count storage mass on top (`Env.countsStorageMass`).
    private static func isTyped(_ fee: FeeChoice?) -> Bool {
        if case .customTotal = fee { return true }
        return false
    }

    @Published private(set) var feeEstimate: FeeEstimate?

    /// Reads the fee estimate (node first) and publishes it; nil when nothing answers.
    @discardableResult
    func refreshFeeEstimate() async -> FeeEstimate? {
        if let e = try? await NodePoolService.shared.feeEstimate(),
           let estimate = Self.sane(FeeEstimate(normal: e.normal.feerate, normalSeconds: e.normal.seconds,
                                                priority: e.priority.feerate, prioritySeconds: e.priority.seconds)) {
            feeEstimate = estimate
            return estimate
        }
        let base = AppSettings.load().kaspaRestAPIURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "\(base.hasSuffix("/") ? String(base.dropLast()) : base)/info/fee-estimate"),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let priority = j["priorityBucket"] as? [String: Any] else { return feeEstimate }
        let normal = (j["normalBuckets"] as? [[String: Any]])?.first ?? priority
        func num(_ d: [String: Any], _ k: String) -> Double { (d[k] as? NSNumber)?.doubleValue ?? 0 }
        guard let estimate = Self.sane(FeeEstimate(normal: num(normal, "feerate"), normalSeconds: num(normal, "estimatedSeconds"),
                                                   priority: num(priority, "feerate"), prioritySeconds: num(priority, "estimatedSeconds")))
        else { return feeEstimate }
        feeEstimate = estimate
        return estimate
    }

    /// An estimate only if every rate is a real, non-negative number at most `maxFeerate`: one
    /// node (any pool node, or the REST API) answering NaN, infinity or 1e300 is ignored rather
    /// than paid (IOS-061).
    private static func sane(_ e: FeeEstimate) -> FeeEstimate? {
        for rate in [e.normal, e.priority] {
            guard rate.isFinite, rate >= 0, rate <= KachatNames.maxFeerate else { return nil }
        }
        return FeeEstimate(normal: e.normal, normalSeconds: e.normalSeconds.isFinite ? max(0, e.normalSeconds) : 0,
                           priority: e.priority, prioritySeconds: e.prioritySeconds.isFinite ? max(0, e.prioritySeconds) : 0)
    }

    /// The most a transaction sent without a sheet pays per gram (the claim driver, returning
    /// expired offers, declining, withdrawing, freeing an expired name): 20x the floor, above the
    /// busiest rate seen, and a few hundredths of a KAS on these transactions (IOS-061).
    static let backgroundMaxFeerate = KachatNames.minFeerate * 20

    /// The rate a speed pays: the network's Normal rate (never under the relay floor) times the
    /// speed's multiplier, the same 1x / 2x / 5x the Send screens use.
    func feerate(for tier: WithdrawFeeTier) async -> Double {
        let estimate = await refreshFeeEstimate()
        knowsFeerate = estimate != nil
        let base = estimate.map { max(KachatNames.minFeerate, $0.normal) } ?? Self.unknownFeerate
        return KachatNames.safeFeerate(base * Double(tier.multiplier))
    }

    /// The rate for a choice; nil keeps the old default (the priority rate). A typed total is
    /// turned into a rate by building the transaction once at the floor to learn its mass.
    private func feerate(for choice: FeeChoice?, op: Operation, s: Signer) async throws -> Double {
        switch choice {
        case nil:
            return await feerate()
        case .tier(let tier):
            return await feerate(for: tier)
        case .customTotal(let total):
            let probe = try await build(op, s, feerate: KachatNames.minFeerate).plan
            let mass = max(1, Double(probe.costs.minFee) / KachatNames.minFeerate)
            return KachatNames.safeFeerate(Double(total) / mass)
        }
    }

    /// `max(100, the priority fee rate)` in sompi per gram.
    /// The rate for a transaction sent without a sheet (nobody saw its fee): the priority rate,
    /// capped at `backgroundMaxFeerate`.
    func feerate() async -> Double {
        guard let e = await refreshFeeEstimate(), e.priority > 0 else {
            knowsFeerate = false
            return Self.unknownFeerate
        }
        knowsFeerate = true
        return min(KachatNames.safeFeerate(e.priority), Self.backgroundMaxFeerate)
    }

    /// When the fee estimate can't be read: well above the floor, since the floor is exactly what
    /// a busy network drops (testnet-10 asked 115-894 sompi/gram on 2026-10-07). Still a tiny fee
    /// on these small transactions, as storage mass isn't counted at a guess (it came to 0.5 KAS, audit 2026-12-28).
    private static let unknownFeerate = KachatNames.minFeerate * 10
    /// The last rate worked out came from an estimate, not that guess.
    private var knowsFeerate = true

    /// Builder, environment and the wallet's funding UTXOs for one transaction, at `feerate`
    /// (default: the priority rate).
    /// `includingHeld`: the coins a send just spent count too (`resendCommit`).
    private func context(_ s: Signer, feerate rate: Double? = nil, typedFee: Bool = false, includingHeld: Bool = false) async throws -> (KachatNames.Builder, KachatNames.Env, [KachatNames.Utxo]) {
        let builder = try await service.builder()
        let chosen: Double
        if let rate { chosen = rate } else { chosen = await feerate() }
        let env = try await service.environment(privateKey: s.privateKey, feerate: chosen, countsStorageMass: !typedFee && knowsFeerate)
        setVirtualDaa(env.blockDaa)
        // not coins a send still in flight spent
        let fetched = try await NodePoolService.shared.getUtxosByAddresses([s.address])
        let utxos = includingHeld ? fetched : ChatService.shared.unreservedUtxos(fetched)
        let funding = KachatNamesService.fundingUtxos(utxos, me: s.me, virtualDaaScore: env.blockDaa)
        return (builder, env, funding)
    }

    /// Reads the virtual DAA score (for "refundable now" on offers).
    func refreshVirtualDaa() async {
        if let daa = await NodePoolService.shared.currentVirtualDaaScore() { setVirtualDaa(daa) }
    }

    /// Published only when it moved about five seconds' worth (50 DAA) or more, or was unknown: it was republished every
    /// tick and redrew whatever watches it (audit 2026-12-10-2 L10). Readers compare it with block scores seconds to
    /// days apart (a commit's maturity, refund times); a stale value only reads a little early.
    private func setVirtualDaa(_ daa: UInt64) {
        if let known = virtualDaa, daa >= known, daa - known < 50 { return }
        virtualDaa = daa
    }

    // MARK: - Live records

    private func liveName(_ n: KachatNames.NameInfo, _ m: KachatNames.Manifest) async throws -> KachatNames.NameRecord {
        guard let fields = n.fields else { throw ActionError.periodUnknown }
        let u = try await service.liveRegistryUtxo(script: m.name.script(fields.encoded), outpoint: n.outpoint)
        return KachatNames.NameRecord(fields: fields, value: u.entry.amount, utxo: u)
    }

    private func liveGap(_ g: KachatNames.GapInfo, _ m: KachatNames.Manifest) async throws -> KachatNames.GapRecord {
        let u = try await service.liveRegistryUtxo(script: m.gap.script(KachatNames.Codec.gapState(lo: g.lo, hi: g.hi)), outpoint: g.outpoint)
        return KachatNames.GapRecord(lo: g.lo, hi: g.hi, value: u.entry.amount, utxo: u)
    }

    private func liveOffer(_ o: KachatNames.OfferInfo, _ m: KachatNames.Manifest) async throws -> KachatNames.OfferRecord {
        let u = try await service.liveUtxo(script: m.offer.script(o.fields.encoded), outpoint: o.outpoint)
        return KachatNames.OfferRecord(fields: o.fields, value: u.entry.amount, utxo: u, name: o.name)
    }

    /// Longest an offer can run before its buyer may take it back (the app's cap, registry v3).
    nonisolated static let maxOfferDays: UInt64 = 7
    /// Kaspa's DAA scores per second (offer refund times are DAA scores).
    nonisolated static let daaPerSecond: UInt64 = 10

    // MARK: - Operations

    enum Operation {
        /// add years to the current paid period (anyone, any time, up to 2 years past periodStart)
        case extend(KachatNames.NameInfo, years: Int64)
        /// start the next period at the current expiry (anyone, once the renewal window opened)
        case renew(KachatNames.NameInfo, years: Int64)
        case transfer(KachatNames.NameInfo, to: Data)
        /// price 0 delists
        case list(KachatNames.NameInfo, price: UInt64)
        case buy(KachatNames.NameInfo)
        /// made to the name's current owner, the only one who can accept or decline it
        case offer(target: KachatNames.NameInfo, amount: UInt64, refundAfterDaa: UInt64)
        case withdraw(KachatNames.OfferInfo)
        case refund(KachatNames.OfferInfo)
        case accept(KachatNames.OfferInfo, name: KachatNames.NameInfo)
        /// the seller sends it back to the buyer (registry v3); the network fee comes out of the offer
        case decline(KachatNames.OfferInfo)
        case release(KachatNames.NameInfo)
        case reclaim(KachatNames.NameInfo)
    }

    /// Builds `op` against live UTXOs without submitting anything: the fee and outputs a sheet
    /// shows before the person confirms, with the fee rate it was built at - the rate `perform(exactFeerate:)` then sends at,
    /// so the fee sent is the fee shown (IOS-061).
    ///
    /// A preview never sends anything (IOS-075). When the KAS is there but in more small coins
    /// than the transaction can take, it is planned as if they were already combined, and
    /// `combinesCoins` says so: the combine itself is sent by `perform`, after the slide and
    /// Face ID / passcode.
    func planWithRate(_ op: Operation, fee: FeeChoice? = nil) async throws -> (plan: KachatNames.Plan, feerate: Double, combinesCoins: Bool) {
        let s = try signer(for: op)
        let rate = try await feerate(for: fee, op: op, s: s)
        do {
            return (try await build(op, s, feerate: rate, typedFee: Self.isTyped(fee)).plan, rate, false)
        } catch let error where Self.isTooManyCoins(error) {
            return (try await build(op, s, feerate: rate, typedFee: Self.isTyped(fee), previewCombined: true).plan, rate, true)
        }
    }

    // MARK: - Many small coins (mainnet, 2026-10-09)

    /// A name transaction takes at most a few funding inputs (`KachatNames.maxInputsFeeEntry`
    /// all in), so a wallet holding enough KAS in many small coins couldn't pay: "insufficient
    /// funds ... at most N funding inputs fit". The builder says that only when the spendable KAS
    /// would cover the transaction (IOS-075): a wallet that is simply short never combines.
    nonisolated static func isTooManyCoins(_ error: Error) -> Bool {
        (error as? KachatNames.Failure)?.message.contains("funding inputs fit") == true
    }

    /// The wallet as it will be once `combineCoins` ran: its largest coins (as many as a send
    /// takes) as one coin, less room for that send's fee. Only ever planned against, for a
    /// preview - never signed or sent.
    static func combinedPreviewWallet(_ wallet: [KachatNames.Utxo]) -> [KachatNames.Utxo] {
        let sorted = wallet.sorted { $0.entry.amount > $1.entry.amount }
        let merged = sorted.prefix(KasiaTransactionBuilder.maxInputsPerTransaction)
        guard merged.count > 1, var entry = merged.first?.entry else { return wallet }
        // only a preview: saturated, never trapping (audit 2026-12-10 L7)
        let total = merged.reduce(UInt64(0)) { $0.addingSaturated($1.entry.amount) }
        let feeRoom: UInt64 = 5_000_000
        guard total > feeRoom else { return wallet }
        entry.amount = total - feeRoom
        let standIn = KachatNames.Utxo(outpoint: KachatNames.Outpoint(txid: Data(repeating: 0xcc, count: 32), index: 0), entry: entry)
        return [standIn] + sorted.dropFirst(merged.count)
    }

    /// Combines the wallet's coins into one: a plain send of up to `maxInputsPerTransaction`
    /// largest coins to the same address (a tiny network fee), then waits until a node has the
    /// combined coin, so the name transaction can be built from it. Never a coin carrying a
    /// covenant.
    @discardableResult
    func combineCoins(_ s: Signer) async throws -> String {
        let utxos = await ChatService.shared.ripened(try await NodePoolService.shared.getUtxosByAddresses([s.address]))
        // Not a coin a send still in flight spent, nor a mining reward that isn't mature.
        let plain = Array(ChatService.shared.unreservedUtxos(utxos)
            .filter { $0.isPlainSpendable && $0.blockDaaScore > 0 && !$0.isCoinbase }
            .sorted { $0.amount > $1.amount }
            .prefix(KasiaTransactionBuilder.maxInputsPerTransaction))
        // a node's amounts that overflow send nothing (audit 2026-12-10 L7)
        guard let total = KachatNames.checkedSum(plain.map { $0.amount }), total <= UInt64.max / 4,
              plain.count > 1, let script = KaspaAddress.scriptPublicKey(from: s.address) else {
            throw KachatNames.Failure(forPeople: AppLocalization.string("Not enough KAS on your chatting address for this."))
        }
        // All of it, less the fee: a fixed fee allowance left change too small to keep, which
        // the builder gave to the network. (As KaPost.)
        let daa = await NodePoolService.shared.currentVirtualDaaScore()
        let fee = KasiaTransactionBuilder.estimateSendAllFee(
            utxos: plain, payload: Data(), recipientScriptPubKey: script, senderScriptPubKey: script, virtualDaaScore: daa
        )
        guard total > fee * 2 else {
            throw KachatNames.Failure(forPeople: AppLocalization.string("Not enough KAS on your chatting address for this."))
        }
        let tx = try KasiaTransactionBuilder.buildPlainTransferTx(
            from: s.address, to: s.address, amount: total - fee,
            senderPrivateKey: s.privateKey, utxos: plain, virtualDaaScore: daa
        )
        let (txId, _) = try await NodePoolService.shared.submitTransaction(tx)
        // a move between your own coins, not a payment
        AppLog.log("[KachatNames] combined %d coins into one: %@", plain.count, String(txId.prefix(12)))
        for _ in 0..<30 {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let now = (try? await NodePoolService.shared.getUtxosByAddresses([s.address])) ?? []
            if now.contains(where: { $0.outpoint.transactionId.lowercased() == txId.lowercased() }) { break }
        }
        return txId
    }

    private func build(_ op: Operation, _ s: Signer, feerate rate: Double? = nil, typedFee: Bool = false, previewCombined: Bool = false) async throws -> (plan: KachatNames.Plan, env: KachatNames.Env) {
        let m = try await registry.prepare()
        let (b, env, live) = try await context(s, feerate: rate, typedFee: typedFee)
        let wallet = previewCombined ? Self.combinedPreviewWallet(live) : live
        let plan: KachatNames.Plan
        switch op {
        case .extend(let n, let years):
            guard n.periodStart != nil else { throw ActionError.periodUnknown }
            guard years >= 1, years <= n.extendableYears(m.params) else { throw ActionError.periodFull(renewalOpensMs: n.renewOpens(m.params)) }
            plan = try b.extend(env: env, wallet: wallet, name: try await liveName(n, m), years: years)
        case .renew(let n, let years):
            // Valid only once the network's median time passes the window opening (the mempool
            // keeps no future-dated transactions): refuse before, and say when it opens.
            guard KachatNames.Builder.renewWindowOpen(env: env, params: m.params, expiresAt: n.expiresAt) else {
                throw ActionError.renewalNotOpen(opensMs: n.renewOpens(m.params))
            }
            // A renewal counts from the old expiry, not from today: one that would still end in
            // the past is paid for nothing, and anyone could reclaim the name right after.
            guard n.expiresAt + years * m.params.periodMs > env.wallMs else {
                throw KachatNames.Failure(forPeople: AppLocalization.string("This name has been expired too long to renew. It can only be reclaimed and registered again."))
            }
            plan = try b.renew(env: env, wallet: wallet, name: try await liveName(n, m), years: years)
        case .transfer(let n, let to):
            try Self.validateKey(to, AppLocalization.string("The new owner"))
            plan = try b.transfer(env: env, wallet: wallet, name: try await liveName(n, m), newOwner: to)
        case .list(let n, let price):
            if price > 0, n.status(graceMs: m.params.graceMs) != .active {
                throw ActionError.notRegisterable(AppLocalization.string("An expired name can't be listed. Renew it first."))
            }
            plan = try b.list(env: env, wallet: wallet, name: try await liveName(n, m), price: price)
        case .buy(let n):
            try Self.validateKey(env.me, AppLocalization.string("Your key"))
            // An expired listing can be reclaimed by anyone soon: the buyer would pay for nothing
            // (audit 2026-12-17-2), as `.offer` and `.accept` refuse.
            guard n.status(graceMs: m.params.graceMs) == .active else {
                throw KachatNames.Failure(forPeople: AppLocalization.string("This name has expired, so it can't be bought."))
            }
            plan = try b.buy(env: env, wallet: wallet, name: try await liveName(n, m))
        case .offer(let target, let amount, let refundAfter):
            try Self.validateKey(env.me, AppLocalization.string("Your key"))
            // an expired name can be reclaimed by anyone soon: the buyer would pay for nothing
            guard target.status(graceMs: m.params.graceMs) == .active else {
                throw KachatNames.Failure(forPeople: AppLocalization.string("Offers can only be made on active names."))
            }
            guard target.owner != env.me else {
                throw KachatNames.Failure(forPeople: AppLocalization.string("You can't make an offer on your own name."))
            }
            // the app's cap: the buyer's funds come back within a week at most
            let cap = env.blockDaa + Self.maxOfferDays * 86_400 * Self.daaPerSecond
            guard refundAfter > env.blockDaa, refundAfter <= cap else {
                throw KachatNames.Failure(forPeople: AppLocalization.string("An offer can run for up to 7 days."))
            }
            // MAINNET.md C1: refundable before the name expires - past that the seller could
            // accept it and then reclaim the name, leaving the buyer only the bond
            let refundAtMs = env.wallMs + Int64(refundAfter - env.blockDaa) * 1000 / Int64(Self.daaPerSecond)
            guard refundAtMs <= target.expiresAt else {
                throw KachatNames.Failure(forPeople: AppLocalization.string("An offer must be refundable before the name expires."))
            }
            plan = try b.offer(env: env, wallet: wallet, target: try await liveName(target, m), amount: amount, refundAfter: refundAfter)
        case .withdraw(let o):
            plan = try b.withdrawOffer(env: env, offer: try await liveOffer(o, m))
        case .refund(let o):
            plan = try b.refundOffer(env: env, offer: try await liveOffer(o, m))
        case .accept(let o, let n):
            // The contract would still take an expired offer; the app doesn't - it goes back.
            if o.refundable(atDaa: env.blockDaa) {
                throw KachatNames.Failure(forPeople: AppLocalization.string("This offer has expired. It's going back to the buyer."))
            }
            // The contract would hand over an expired name too; the buyer would get a name anyone
            // can reclaim. Only an active name is accepted.
            guard n.status(graceMs: m.params.graceMs) == .active else {
                throw KachatNames.Failure(forPeople: AppLocalization.string("This name has expired. Offers can only be accepted while the name is active. Renew it first."))
            }
            // Made to an earlier owner: the contract refuses it, and it goes back to the buyer.
            if o.isDeclined(currentOwner: n.owner) {
                throw KachatNames.Failure(forPeople: AppLocalization.string("This offer was made before the name changed hands, so it's declined and going back to the buyer."))
            }
            try Self.validateKey(o.buyer, AppLocalization.string("The buyer"))
            // The offer's script doesn't commit to its amount, so the amount the screen showed is only
            // the indexer's word. The name doesn't go unless the coins really are there.
            let liveOffered = try await liveOffer(o, m)
            guard liveOffered.value == o.amount else {
                throw KachatNames.Failure(forPeople: AppLocalization.string("This offer holds a different amount than was shown. Nothing was sent."))
            }
            plan = try b.acceptOffer(env: env, name: try await liveName(n, m), offer: liveOffered)
        case .decline(let o):
            plan = try b.declineOffer(env: env, offer: try await liveOffer(o, m))
        case .release(let n):
            let gaps = try await registry.exitGaps(for: n)
            plan = try b.release(env: env, parts: KachatNames.ExitParts(
                below: try await liveGap(gaps.below, m), name: try await liveName(n, m), above: try await liveGap(gaps.above, m)))
        case .reclaim(let n):
            let gaps = try await registry.exitGaps(for: n)
            plan = try b.reclaim(env: env, parts: KachatNames.ExitParts(
                below: try await liveGap(gaps.below, m), name: try await liveName(n, m), above: try await liveGap(gaps.above, m)))
        }
        return (plan, env)
    }

    /// Builds, signs and submits `op`; returns the txid. The registry refreshes once the
    /// transaction is accepted.
    /// `maxPrice` is the price the person saw and confirmed (a plan's `priceFee`): a register,
    /// extend or renew never pays more. Prices can change at any time in the price record.
    @discardableResult
    /// `exactFeerate` (from `planWithRate`) sends at the rate the person saw instead of reading it
    /// again, with `fee` the choice it came from; `maxNetworkFee` refuses a rebuild whose network fee is above the one shown (the
    /// inputs can change between the two builds), like `maxPrice` does for the price.
    func perform(_ op: Operation, maxPrice: UInt64? = nil, fee: FeeChoice? = nil,
                 exactFeerate: Double? = nil, maxNetworkFee: UInt64? = nil) async throws -> String {
        let s = try signer(for: op)
        let rate: Double
        if let exactFeerate { rate = KachatNames.safeFeerate(exactFeerate) } else { rate = try await feerate(for: fee, op: op, s: s) }
        // A name that leaves this owner takes no offers with it: the ones made to this owner
        // can never be accepted any more, so they go back to their buyers - once the change is
        // in a block, never while it could still be dropped. Worked out before the send, so a send whose answer was
        // lost is followed with it too (audit 2026-12-10-5 L6).
        var onAccepted: (@MainActor () -> Void)?
        switch op {
        case .transfer(let n, _), .release(let n):
            onAccepted = { [weak self] in self?.declineOpenOffers(on: n, except: nil) }
        case .accept(let o, let n):
            onAccepted = { [weak self] in self?.declineOpenOffers(on: n, except: o) }
        default:
            break
        }
        let (txId, plan) = try await submit(op, s, maxPrice: maxPrice, maxNetworkFee: maxNetworkFee, feerate: rate, typedFee: Self.isTyped(fee),
                                            onAccepted: onAccepted)
        // An offer you withdrew or refunded yourself isn't news in the Profile bell; the ones
        // this app returns on its own (expired, made to an earlier owner) are.
        switch op {
        case .withdraw(let o) where !withdrawingOffers.contains(o.id),
             .refund(let o) where !returningOffers.contains(o.id):
            KachatNamesNotifier.shared.selfClosedOffers.insert(o.id)
        default:
            break
        }
        follow(txId: txId, plan: plan, onAccepted: onAccepted)
        return txId
    }

    /// Signs and submits `op`, rebuilt against live UTXOs. It never pays more than `maxPrice`,
    /// the price the person confirmed.
    private func submit(_ op: Operation, _ s: Signer, maxPrice: UInt64?, maxNetworkFee: UInt64? = nil,
                        feerate rate: Double?, typedFee: Bool, onAccepted: (@MainActor () -> Void)? = nil) async throws -> (String, KachatNames.Plan) {
        let built: (plan: KachatNames.Plan, env: KachatNames.Env)
        do {
            built = try await build(op, s, feerate: rate, typedFee: typedFee)
        } catch let error where Self.isTooManyCoins(error) {
            try await combineCoins(s)
            built = try await build(op, s, feerate: rate, typedFee: typedFee)
        }
        let (plan, env) = built
        if let maxPrice, plan.priceFee > maxPrice { throw ActionError.priceChanged(plan.priceFee) }
        // A few percent of slack: the same rate on a rebuild with other inputs can weigh a little more.
        if let maxNetworkFee, plan.networkFee > maxNetworkFee + maxNetworkFee / 20 + 1_000 {
            throw ActionError.feeChanged(plan.networkFee)
        }
        let txId: String
        do {
            txId = try await service.signAndSubmit(plan, privateKey: s.privateKey, env: env)
        } catch let unknown as SendOutcomeUnknownError {
            // it may still land: followed like a sent one, so the registry (and any offers it closes) catch up if it
            // does, instead of its txid being thrown away (audit 2026-12-10-5 L6)
            follow(txId: unknown.txId, plan: plan, onAccepted: onAccepted)
            throw unknown
        }
        if case .offer = op, let o = plan.newOffer {
            registry.trackOffer(KachatNames.OfferInfo(
                outpoint: o.utxo.outpoint, key: o.fields.key, name: o.name, buyer: o.fields.buyer, seller: o.fields.seller,
                amount: o.value, refundAfter: o.fields.refundAfter, createdAt: KachatNames.nowMs()))
        }
        return (txId, plan)
    }

    // MARK: - Following a sent transaction (node only)

    /// Where a sent name transaction is: sent, waiting in a node's mempool, in a block (its output
    /// is in the UTXO set), shown (the registry has it), or dropped (no node has it).
    enum TxStage: Equatable { case sent, inMempool, accepted, shown, dropped }

    /// The stage of every transaction sent from this app this session, by txid.
    @Published private(set) var txStages: [String: TxStage] = [:]

    /// Follows `txId` on a node until it is in a block, then refreshes the registry so the change
    /// shows. "In a block" is the node's UTXO set holding the transaction's own output - no
    /// indexer or explorer involved.
    /// Without a plan (a transaction built elsewhere, like a profile save) only the mempool, then
    /// the REST API, can tell.
    /// `onAccepted` runs once, when it is in a block.
    func follow(txId: String, plan: KachatNames.Plan?, onAccepted: (@MainActor () -> Void)? = nil) {
        txStages[txId] = .sent
        // a registry or offer output (P2SH) if there is one, else the first output
        let outputs = plan?.unsignedTx.outputs ?? []
        let index = outputs.firstIndex { KachatNamesService.p2shAddress(script: $0.script) != nil } ?? 0
        let address: String? = index < outputs.count
            ? (KachatNamesService.p2shAddress(script: outputs[index].script) ?? Self.p2pkAddress(script: outputs[index].script))
            : nil
        let account = myAddress
        Task { @MainActor in
            var sawMempool = false
            var started = Date()
            // 1, 2, 4, 8, then every 15 s, not every second for five minutes (audit 2026-12-10-2 L10)
            var pause: UInt64 = 1
            while Date().timeIntervalSince(started) < 300 {
                // the account changed: not this one's any more; K not in front: it waits for K, never on a timer
                guard self.myAddress == account else { return }
                if !AppActiveGate.isActive {
                    let away = Date()
                    await AppActiveGate.untilActive()
                    // time away doesn't count against the five minutes
                    started = started.addingTimeInterval(Date().timeIntervalSince(away))
                    continue
                }
                if let address, let utxos = try? await NodePoolService.shared.getUtxosByAddresses([address]),
                   let landed = utxos.first(where: { $0.outpoint.transactionId.lowercased() == txId.lowercased() && $0.outpoint.index == UInt32(index) }) {
                    txStages[txId] = .accepted
                    onAccepted?()
                    // until the registry (indexer or walk) has caught up with this block
                    await registry.refreshUntilIncludes(txId: txId, daa: landed.blockDaaScore)
                    txStages[txId] = .shown
                    return
                }
                if await NodePoolService.shared.getMempoolEntry(txId: txId) != nil {
                    sawMempool = true
                    if txStages[txId] == .sent { txStages[txId] = .inMempool }
                } else if sawMempool || address == nil || Date().timeIntervalSince(started) > 20 {
                    // Out of the mempool and not found by its output: in a block whose output was
                    // spent right away, or dropped. A node-held answer is preferred; the REST API
                    // settles the rare case.
                    if await KachatNamesRegistry.isAccepted(txId: txId) {
                        txStages[txId] = .accepted
                        onAccepted?()
                        await registry.refreshUntilIncludes(txId: txId, daa: await NodePoolService.shared.currentVirtualDaaScore())
                        txStages[txId] = .shown
                        return
                    }
                    if Date().timeIntervalSince(started) > 60 {
                        txStages[txId] = .dropped
                        return
                    }
                }
                try? await Task.sleep(nanoseconds: pause * 1_000_000_000)
                pause = min(pause * 2, 15)
            }
            txStages[txId] = .dropped
        }
    }

    /// The address (this network's prefix) of a P2PK output script (`<32-byte key> OP_CHECKSIG`).
    private static func p2pkAddress(script: Data) -> String? {
        let b = [UInt8](script)
        guard b.count == 34, b[0] == 0x20, b[33] == 0xac else { return nil }
        return KachatNamesRegistry.address(of: Data(b[1..<33]))
    }

    // MARK: - Expired offers

    /// Sends expired offers back to their buyers. Past its refund time an offer can still be
    /// accepted on chain until someone refunds it, so it would otherwise hang on the name. The
    /// refund needs nobody's key and its network fee comes out of the offer itself, so whichever
    /// app sees one first - its buyer's, or the owner's of the name it's on - returns it, at no
    /// cost to either. Each offer is tried once per session; a refund someone else got in first
    /// just fails quietly.
    func returnExpiredOffers(_ offers: [KachatNames.OfferInfo]) async {
        guard KachatNamesService.isLaunched, !offers.isEmpty else { return }
        await refreshVirtualDaa()
        guard let daa = virtualDaa else { return }
        for o in offers where o.refundable(atDaa: daa) && !returningOffers.contains(o.id) {
            returningOffers.insert(o.id)
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let txId = try await self.perform(.refund(o))
                    AppLog.log("[KachatNames] returned expired offer %@ to its buyer: %@", String(o.id.prefix(12)), String(txId.prefix(12)))
                } catch {
                    AppLog.log("[KachatNames] expired offer %@ not returned: %@", String(o.id.prefix(12)), KachatNames.detail(error))
                }
            }
        }
    }

    /// Offers this app is withdrawing because the name changed hands (see `withdrawDeclinedOffers`).
    @Published private(set) var withdrawingOffers: Set<String> = []
    /// Offers this app is declining for their seller (see `declineOpenOffers`).
    @Published private(set) var decliningOffers: Set<String> = []

    /// Sends back every open offer on `n` made to its owner, once the name leaves them (transfer,
    /// release, or an accepted offer - `except` is that one). Each is the seller's `decline`, so
    /// it costs the seller nothing: the network fee comes out of the offer.
    func declineOpenOffers(on n: KachatNames.NameInfo, except accepted: KachatNames.OfferInfo?) {
        guard KachatNamesService.isLaunched else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let open = ((try? await self.registry.offers(for: n.name)) ?? [])
                .filter { $0.seller == n.owner && $0.id != accepted?.id && !self.decliningOffers.contains($0.id) }
            for o in open {
                self.decliningOffers.insert(o.id)
                do {
                    let txId = try await self.perform(.decline(o))
                    AppLog.log("[KachatNames] declined offer %@ on %@ (the name left this owner): %@", String(o.id.prefix(12)), n.name, String(txId.prefix(12)))
                } catch {
                    AppLog.log("[KachatNames] offer %@ not declined: %@", String(o.id.prefix(12)), KachatNames.detail(error))
                }
            }
        }
    }

    /// Pulls this wallet's declined offers back: those made to an earlier owner of the name (the
    /// contract refuses them now) or on a name since released. A withdraw, signed by the buyer -
    /// you - and paid back to you. Before its refund time only the buyer or the seller can return
    /// an offer, so the buyer's app does it as soon as it sees the name changed hands; after that,
    /// `returnExpiredOffers` covers it from any app. Each offer is tried once per session.
    func withdrawDeclinedOffers(_ offers: [KachatNames.OfferInfo]) async {
        let keys = allOwnKeys
        guard KachatNamesService.isLaunched, !keys.isEmpty else { return }
        let mine = offers.filter { keys.contains($0.buyer) && !withdrawingOffers.contains($0.id) && !returningOffers.contains($0.id) }
        guard !mine.isEmpty else { return }
        // Withdrawing gives up a live offer, so it waits for an answer that is current.
        guard registry.answersAreCurrent else { return }
        var ownerByName: [String: Data?] = [:]
        for o in mine {
            // the name is the indexer's word: the offer's own key (on chain) has to be that name's
            guard let name = o.name, KachatNames.Codec.key(name) == o.key else { continue }
            if ownerByName[name] == nil {
                switch try? await registry.lookup(name) {
                // MAINNET.md C1: once the name has expired the seller could accept the offer
                // and then reclaim the name, so it counts as declined - it comes back
                case .registered(let n)? where n.status(graceMs: registry.graceMs) != .active:
                    guard (try? await registry.confirmOnChain(n)) != nil else { continue }
                    ownerByName[name] = .some(Data?.none)
                case .registered(let n)?:
                    // whose it is decides whether this offer is withdrawn: not on an unchecked word
                    guard (try? await registry.confirmOnChain(n)) != nil else { continue }
                    ownerByName[name] = .some(n.owner)
                case .free(_, let g)?:
                    // "free" is a claim too (a lagging or lying indexer would cost the buyer a
                    // network fee and their offer): only a gap a node holds right now, around this
                    // very name, proves nobody holds it
                    guard let g, g.contains(KachatNames.Codec.key(name)),
                          let m = try? await registry.prepare(),
                          (try? await liveGap(g, m)) != nil else { continue }
                    ownerByName[name] = .some(Data?.none)
                case nil: continue
                }
            }
            // still made to the name's current owner, who still holds it: it stands
            if case .some(.some(let current)) = ownerByName[name], !o.isDeclined(currentOwner: current) { continue }
            withdrawingOffers.insert(o.id)
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let txId = try await self.perform(.withdraw(o))
                    AppLog.log("[KachatNames] withdrew declined offer %@ (the name changed hands): %@", String(o.id.prefix(12)), String(txId.prefix(12)))
                } catch {
                    AppLog.log("[KachatNames] declined offer %@ not withdrawn: %@", String(o.id.prefix(12)), KachatNames.detail(error))
                }
            }
        }
    }

    // MARK: - Profile record

    /// What saving `profile` will cost: the profile record is a self-transfer from the main
    /// address, so the network fee is all it spends. Built (and signed) the same way the save
    /// builds it, never sent.
    func profileFee(_ profile: KachatNames.Profile) async throws -> UInt64 {
        let s = try profileSigner()
        let json = try profile.sanitized().recordJSON()
        let utxos = ChatService.shared.unreservedUtxos(try await NodePoolService.shared.getUtxosByAddresses([s.address]))
        let tx = try service.buildProfileRecord(address: s.address, privateKey: s.privateKey, utxos: utxos, json: json)
        // only shown: saturated, never trapping (audit 2026-12-10 L7)
        let spent = tx.inputs.reduce(UInt64(0)) { total, input in
            total.addingSaturated(utxos.first {
                $0.outpoint.transactionId == input.previousOutpoint.transactionId && $0.outpoint.index == input.previousOutpoint.index
            }?.amount ?? 0)
        }
        let back = tx.outputs.reduce(UInt64(0)) { $0.addingSaturated($1.value) }
        return spent > back ? spent - back : 0
    }

    /// Writes the address profile (`kchat:1:profile:`): a self-transfer, network fee only.
    @discardableResult
    func saveProfile(_ profile: KachatNames.Profile) async throws -> String {
        let s = try profileSigner()
        let clean = profile.sanitized()
        let json = try clean.recordJSON()
        let utxos = ChatService.shared.unreservedUtxos(try await NodePoolService.shared.getUtxosByAddresses([s.address]))
        let txId = try await service.submitProfileRecord(address: s.address, privateKey: s.privateKey, utxos: utxos, json: json)
        registry.noteOwnProfile(clean, address: s.address, txId: txId)
        registry.refreshAfter(txId: txId)
        return txId
    }

    // MARK: - Registration

    struct Quote: Equatable {
        var name: String
        var years: Int64
        /// price per year x years, left to miners
        var price: UInt64
        /// the name's bond, returned on release
        var bond: UInt64
        /// the extra registry gap the registration creates, returned on release
        var gapDeposit: UInt64
        /// the commit's value, returned into the registration
        var commit: UInt64
        var networkFee: UInt64
        /// The fee rate `networkFee` was worked out at (sompi per gram): a fee typed on the review
        /// becomes a rate in proportion to it.
        var feerate: Double = 0
        /// what leaves the wallet in the end: price + bond + gap deposit + network fees
        var total: UInt64
        var spendable: UInt64
        /// The KAS is there but in too many small coins for one transaction: KaChat combines them
        /// into one before registering (`combineCoins`).
        var combinesCoins = false

        var affordable: Bool { spendable >= total + KachatNames.minChange }
    }

    /// The cost of registering `name` for `years`, estimated by building both transactions
    /// (nothing is signed or sent).
    func quote(name: String, years: Int64, gap: KachatNames.GapInfo, feeTier: WithdrawFeeTier = .normal,
               customFeerate: Double? = nil) async throws -> Quote {
        let s = try buyerSigner()
        let m = try await registry.prepare()
        try await Self.requireRegistrationOpen(m)
        let rate = await claimFeerate(feeTier, customFeerate)
        let (b, env, wallet) = try await context(s, feerate: rate, typedFee: customFeerate != nil)
        let salt = try KachatNamesService.newSalt()
        // only shown and compared: saturated, never trapping (audit 2026-12-10 L7)
        let spendable = wallet.reduce(UInt64(0)) { $0.addingSaturated($1.entry.amount) }
        let price = m.params.registerCost(forLength: name.utf8.count, years: years)
        var commitFee: UInt64 = 0
        var registerFee: UInt64 = 0
        // both at the floor rate by their size alone: what a typed fee is worked out from
        var floorFee: UInt64 = 0
        var combinesCoins = false
        if let commitPlan = try? b.commit(env: env, wallet: wallet, name: name, salt: salt) {
            commitFee = commitPlan.networkFee
            floorFee = commitPlan.costs.minFee
            // the registration, with the commit as if it were already mature and the gap as known
            if var commit = commitPlan.newCommit {
                commit.utxo?.entry.blockDaaScore = env.blockDaa > m.params.tCommit ? env.blockDaa - m.params.tCommit : 0
                let gapUtxo = KachatNames.Utxo(outpoint: gap.outpoint, entry: KachatNames.UtxoEntry(
                    amount: m.params.gapValue, script: m.gap.script(KachatNames.Codec.gapState(lo: gap.lo, hi: gap.hi)),
                    blockDaaScore: env.blockDaa, covenantId: m.registryCovenantId))
                let rest = wallet.filter { u in !commitPlan.inputs.contains { $0.utxo.outpoint == u.outpoint } }
                do {
                    let reg = try b.register(env: env, wallet: rest, gap: KachatNames.GapRecord(lo: gap.lo, hi: gap.hi, value: m.params.gapValue, utxo: gapUtxo),
                                             commit: commit, years: years, now: KachatNames.Builder.registerNow(env: env))
                    registerFee = reg.networkFee
                    floorFee += reg.costs.minFee
                } catch {
                    combinesCoins = Self.isTooManyCoins(error)
                }
            }
        }
        let bothBuilt = commitFee > 0 && registerFee > 0
        if registerFee == 0 { registerFee = 400_000 }
        if commitFee == 0 { commitFee = 250_000 }
        let fee = commitFee + registerFee
        // a typed fee is this one in proportion, by size alone (audit 2026-12-28 M5)
        let sizeRate = bothBuilt && floorFee > 0 ? KachatNames.minFeerate * Double(fee) / Double(floorFee) : rate
        return Quote(name: name, years: years, price: price, bond: m.params.bond, gapDeposit: m.params.gapValue,
                     commit: KachatNames.commitValue, networkFee: fee, feerate: sizeRate,
                     total: price + m.params.bond + m.params.gapValue + fee,
                     spendable: spendable, combinesCoins: combinesCoins)
    }

    /// Starts registering `name`: a fresh salt (Keychain), the salted commit (submitted), then the
    /// driver registers once the commit is `tCommit` deep. Returns the commit txid.
    @discardableResult
    func startRegistration(name raw: String, years: Int64, maxPrice: UInt64, feeTier: WithdrawFeeTier = .normal,
                           customFeerate: Double? = nil) async throws -> String {
        let s = try buyerSigner()
        // kept with the wallet's claims (and its salt under the wallet), whichever address pays
        guard let walletAddress = myAddress else { throw ActionError.noWallet }
        let name = KachatNames.Codec.normalize(raw)
        try KachatNames.Codec.validate(name)
        // never a commit that couldn't be registered: v5 opens register at its migration deadline
        let manifest = try await registry.prepare()
        try await Self.requireRegistrationOpen(manifest)
        loadPending(for: walletAddress)
        // a claim of this name still running: a second would send (and lock) a second commit (audit 2026-12-10-5 M1)
        if let open = pending.first(where: { $0.name == name && $0.needsDriving }) {
            throw ActionError.alreadyClaiming(name: name, id: open.id)
        }
        await registry.refresh()
        // a copy minutes old can say "free" of a name taken since, and the commit costs money
        guard registry.answersAreCurrent else {
            throw KachatNames.Failure(forPeople: AppLocalization.string("The registry can't be checked right now. Try again in a moment."))
        }
        // Expired past grace: free to claim. The commit and the reclaim that frees the old
        // record both go out now; the driver registers once the commit has aged.
        let lapsed = try await claimable(name, manifest)
        let (b, env, wallet) = try await context(s, feerate: await claimFeerate(feeTier, customFeerate), typedFee: customFeerate != nil)
        // The reads above can outlast a sign-out or account switch: the claim, its salt and its
        // coins are the account that started it, so nothing goes out for it from another.
        guard myAddress == walletAddress else {
            throw KachatNames.Failure(forPeople: AppLocalization.string("The account changed, so nothing was sent."))
        }
        let salt = try KachatNamesService.newSalt()
        let plan = try b.commit(env: env, wallet: wallet, name: name, salt: salt)
        guard let commit = plan.newCommit, let script = commit.utxo?.entry.script else { throw KachatNames.Failure("commit: no record") }
        let id = UUID().uuidString
        try KeychainService.shared.saveKachatCommitSalt(salt, id: id, walletAddress: walletAddress)
        let now = KachatNames.nowMs()
        var record = KachatNames.PendingRegistration(
            id: id, name: name, years: years, owner: KachatNames.hex(s.me), commitTxId: plan.unsignedTx.idHex,
            commitScript: KachatNames.hex(script), commitDaa: nil, registerTxId: nil, cancelTxId: nil,
            stage: .committing, createdAt: now, updatedAt: now, lastError: nil, maxPrice: maxPrice,
            feeTier: feeTier.rawValue, customFeerate: customFeerate
        )
        record.commitInputs = Self.inputKeys(plan)
        loadPending(for: walletAddress)
        // checked again after the reads above: a claim started meanwhile on another screen (audit 2026-12-10-5 M1)
        if let open = pending.first(where: { $0.name == name && $0.needsDriving }) {
            try? KeychainService.shared.deleteKachatCommitSalt(id: id, walletAddress: walletAddress)
            throw ActionError.alreadyClaiming(name: name, id: open.id)
        }
        // A failed claim of the same name is retired: its Try Again can't send a second commit while this one runs.
        // It keeps its salt (its commit may have landed and still need cancelling) unless it provably never can
        // (`dismissUnsent`, checked once this commit is out) (audit 2026-12-10-6 R1).
        let retired = pending.filter { $0.name == name && $0.stage == .failed && $0.id != id }
        for var old in retired {
            old.supersededBy = id
            upsert(old)
        }
        upsert(record)
        defer {
            if !retired.isEmpty {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    for old in retired {
                        guard self.pendingWallet == walletAddress,
                              let current = self.pending.first(where: { $0.id == old.id }) else { continue }
                        await self.dismissUnsent(current)
                    }
                }
            }
        }
        do {
            let txId = try await service.signAndSubmit(plan, privateKey: s.privateKey, env: env)
            record.commitTxId = txId
            record.commitTxIds = [txId]
            record.commitSentAt = KachatNames.nowMs()
            record.stage = .waiting
            record.updatedAt = KachatNames.nowMs()
            upsert(record, wallet: walletAddress)
            // The reclaim needs nothing from the wallet (its fee comes out of the freed deposit),
            // so it runs while the commit ages instead of after. If it fails (or the account
            // changed meanwhile), the driver sends it once this account is back.
            if let lapsed, myAddress == walletAddress { try? await sendReclaim(of: lapsed, for: record) }
        } catch {
            record.updatedAt = KachatNames.nowMs()
            if Self.commitMayHaveGone(error) {
                // The answer was lost: the commit may still land. The claim goes on (the driver finds it on chain, or
                // gives up on it), and the screen shows it started, never "Failed" with a Try Again that would start a
                // second claim (audit 2026-12-10-5 M1).
                if let unknown = error as? SendOutcomeUnknownError { record.commitTxId = unknown.txId }
                record.commitTxIds = [record.commitTxId]
                record.commitSentAt = KachatNames.nowMs()
                record.stage = .waiting
                record.lastError = UserFacingError.message(for: error)
                upsert(record, wallet: walletAddress)
                AppLog.log("[KachatNames] commit for name %@: outcome unknown, followed", KachatNamesActions.logTag(name))
                if myAddress == walletAddress { startDriver() }
                return record.commitTxId
            }
            // A node refused it (the network doesn't have it): failed, not driven and never sent again by itself.
            // The salt stays, so a commit that landed after all can still be cancelled; Done appears once it provably
            // can't (`canDismissUnsent`) (audit 2026-12-10-5 M1).
            record.stage = .failed
            record.lastError = UserFacingError.message(for: error)
            upsert(record, wallet: walletAddress)
            throw error
        }
        if myAddress == walletAddress { startDriver() }
        return record.commitTxId
    }

    /// `upsert` for a claim whose submit was awaited: the account that started it may have
    /// signed out or switched meanwhile, and then the record goes into that account's own claims
    /// file, never into the list on screen (another account's, or none).
    private func upsert(_ p: KachatNames.PendingRegistration, wallet address: String) {
        if pendingWallet == address {
            upsert(p)
            return
        }
        var list = Self.savedList(address)
        if let i = list.items.firstIndex(where: { $0.id == p.id }) { list.items[i] = p } else { list.items.append(p) }
        Self.writeList(list.items, keeping: list.unreadable, address: address)
    }

    /// Whether a commit whose submit threw may be on its way anyway: an unknown outcome (the answer was lost), a send
    /// cut short, or a node naming another id. Any other error comes after the network was asked and doesn't have it
    /// (`NodePoolService.submitRpcTransaction`), a refusal (audit 2026-12-10-5 M1).
    private static func commitMayHaveGone(_ error: Error) -> Bool {
        if error is SendOutcomeUnknownError || error is CancellationError { return true }
        if let e = error as? KachatNamesService.ServiceError, case .submitMismatch = e { return true }
        return false
    }

    /// What claiming `name` starts from: nil when it is free in a gap a node holds right now, the
    /// old record when it has lapsed. Throws when it is taken, or when the answer can't be checked.
    private func claimable(_ name: String, _ m: KachatNames.Manifest) async throws -> KachatNames.NameInfo? {
        for attempt in 0..<2 {
            switch try await registry.lookup(name) {
            case .registered(let n) where n.status(graceMs: registry.graceMs) == .lapsed:
                return n
            case .registered:
                throw ActionError.notRegisterable(String(format: AppLocalization.string("%@ is already registered."), KachatNameLabel.display(name)))
            case .free(_, let g):
                // the gap must still be live: spent means someone registered into it since
                if let g, (try? await liveGap(g, m)) != nil { return nil }
            }
            // the answer is already out of date: read it again once
            if attempt == 0 { await registry.refresh() }
        }
        throw KachatNames.Failure(forPeople: AppLocalization.string("The registry can't be checked right now. Try again in a moment."))
    }

    /// Spends the commit back (the name was taken, or the person changed their mind).
    @discardableResult
    func cancel(_ p: KachatNames.PendingRegistration) async throws -> String {
        let s = try ownerSigner(try KachatNames.unhex32(p.owner))
        let wallet = pendingWallet ?? s.address
        guard let salt = try KeychainService.shared.loadKachatCommitSalt(id: p.id, walletAddress: wallet) else { throw ActionError.noSalt }
        let b = try await service.builder()
        let rate = await feerate()
        let env = try await service.environment(privateKey: s.privateKey, feerate: rate, countsStorageMass: knowsFeerate)
        // whichever send of the commit landed; with none found, the node's own answer
        let commitUtxo: KachatNames.Utxo
        if case .live(let u) = await findCommit(p) {
            commitUtxo = u
        } else {
            commitUtxo = try await service.liveUtxo(script: try KachatNames.unhex(p.commitScript), outpoint: try commitOutpoint(p))
        }
        let plan = try b.cancelCommit(env: env, commit: KachatNames.CommitRecord(name: p.name, owner: s.me, salt: salt, value: commitUtxo.entry.amount, utxo: commitUtxo))
        func follow(_ txId: String) {
            var q = pending.first { $0.id == p.id } ?? p
            q.commitTxId = KachatNames.hex(commitUtxo.outpoint.txid)
            q.cancelTxId = txId
            q.stage = .cancelling
            q.updatedAt = KachatNames.nowMs()
            upsert(q, wallet: wallet)
            startDriver()
        }
        do {
            let txId = try await service.signAndSubmit(plan, privateKey: s.privateKey, env: env)
            follow(txId)
            return txId
        } catch let unknown as SendOutcomeUnknownError {
            // it may have landed: followed as sent, or its card stayed for good with nothing left to cancel (audit 2026-12-28)
            follow(unknown.txId)
            throw unknown
        }
    }

    /// Try a failed registration again. Refused (false, the reason in its `lastError`) while another claim of the same
    /// name is running, or a newer claim retired this one: a second commit would lock a second 0.2 KAS
    /// (audit 2026-12-10-6 R1). An old registered record of the name (an earlier year's claim) doesn't count
    /// (audit 2026-12-10-7).
    @discardableResult
    func retry(_ p: KachatNames.PendingRegistration) -> Bool {
        let running = pending.first { other in
            other.id != p.id && other.name == p.name && other.needsDriving
        }
        let current = pending.first { $0.id == p.id } ?? p
        let supersededBy = current.supersededBy.flatMap { newer in
            pending.first { $0.id == newer && $0.stage != .failed && $0.stage != .cancelled }
        }
        if let open = running ?? supersededBy {
            var q = current
            q.lastError = ActionError.alreadyClaiming(name: p.name, id: open.id).errorDescription
            q.updatedAt = KachatNames.nowMs()
            upsert(q)
            return false
        }
        combinedFor.remove(p.id) // Try Again may combine coins again
        var q = current
        q.stage = .waiting
        q.lastError = nil
        q.commitResends = 0
        q.supersededBy = nil
        q.updatedAt = KachatNames.nowMs()
        upsert(q)
        startDriver()
        return true
    }


    /// Drop a finished (registered or cancelled) registration from the list.
    func dismiss(_ p: KachatNames.PendingRegistration) {
        guard let address = pendingWallet else { return }
        remove(p.id, address: address)
    }

    /// The coins a commit send spends, as "txid:index".
    private static func inputKeys(_ plan: KachatNames.Plan) -> [String] {
        plan.inputs.map { "\(KachatNames.hex($0.utxo.outpoint.txid).lowercased()):\($0.utxo.outpoint.index)" }
    }

    /// Whether a failed claim whose commit never reached the chain can be dropped, salt and all:
    /// only once no send of its commit can ever land. No UTXO holds the commit, none of its sends
    /// is accepted or waiting in a mempool, no register or cancel was sent, and every coin any send
    /// of it spent is gone from the owner's UTXO set (spent by something else, so a send a node
    /// still keeps somewhere can never be mined). While those coins are still there, Try Again
    /// sends the commit again on them (`resendCommit`), so at most one lands. A claim from before
    /// `commitInputs` was kept can't be proven safe, so it isn't offered.
    func canDismissUnsent(_ p: KachatNames.PendingRegistration) async -> Bool {
        guard p.stage == .failed, p.commitDaa == nil, p.cancelTxId == nil,
              (p.registerTxIds ?? p.registerTxId.map { [$0] } ?? []).isEmpty,
              let inputs = p.commitInputs, !inputs.isEmpty,
              let owner = try? KachatNames.unhex32(p.owner),
              let s = try? ownerSigner(owner) else { return false }
        guard case .gone = await findCommit(p) else { return false }
        for tx in p.commitTxIds ?? [p.commitTxId] {
            if await NodePoolService.shared.getMempoolEntry(txId: tx) != nil { return false }
            if await KachatNamesRegistry.isAccepted(txId: tx) { return false }
        }
        // only a node can say the coins are gone: a REST-only read may lag (audit 2026-12-21 L-Cold)
        guard let read = try? await NodePoolService.shared.getUtxosByAddressesSourced([s.address]), !read.fromRest else { return false }
        let unspent = Set(read.utxos.map { "\($0.outpoint.transactionId.lowercased()):\($0.outpoint.index)" })
        return inputs.allSatisfy { !unspent.contains($0) }
    }

    /// Drops a failed claim whose commit never reached the chain, checked again right before
    /// (`canDismissUnsent`). False when it can't be dropped yet.
    @discardableResult
    func dismissUnsent(_ p: KachatNames.PendingRegistration) async -> Bool {
        guard let address = pendingWallet, await canDismissUnsent(p), pendingWallet == address,
              let current = pending.first(where: { $0.id == p.id }), current.stage == .failed,
              current.updatedAt == p.updatedAt else { return false }
        remove(p.id, address: address)
        return true
    }

    /// Whether any send of `p`'s commit is still waiting in a node's mempool: it can still land,
    /// so the claim's salt has to stay (audit: K Desktop, a second commit's 0.2 KAS).
    private func commitInMempool(_ p: KachatNames.PendingRegistration) async -> Bool {
        for tx in p.commitTxIds ?? [p.commitTxId] {
            if await NodePoolService.shared.getMempoolEntry(txId: tx) != nil { return true }
        }
        return false
    }

    /// Loads the current wallet's registrations and drives the open ones. Call on appear and
    /// when the app becomes active.
    /// `drive: false` only loads the account's claims from disk (the names screen when the registry can't be prepared):
    /// they show, and are driven once it can (audit 2026-12-10-5 M3).
    func resume(drive: Bool = true) {
        // Every network: a profile saved on another device (Android, Desktop) shows here too.
        if let address = myAddress { syncOwnProfileSoon(address) }
        guard KachatNamesService.isLaunched, let address = myAddress else {
            driver?.cancel()
            driver = nil
            pending = []
            unreadablePending = []
            pendingWallet = nil
            return
        }
        // another account's driver (a sign-in with no Log Out first) stops, so this one's starts now (audit 2026-12-10-5 M3)
        if let shown = pendingWallet, shown != address {
            driver?.cancel()
            driver = nil
            driverToken = UUID()
        }
        loadPending(for: address)
        guard drive else { return }
        startDriver()
        // A claim still in progress when the app starts: its half sheet comes back up once.
        if !autoPresentedThisLaunch, let open = pending.first(where: { $0.needsDriving }) {
            autoPresentedThisLaunch = true
            autoPresentedRegistration = open.id
        }
    }

    /// When each account's own profile was last synced: `resume()` runs from loadWallet and on every return to K, so
    /// once a minute per account is plenty (audit 2026-12-10-6 R4).
    private var profileSyncedAt: [String: Date] = [:]

    /// The own-profile sync, only while K is active (a background launch waits for K to open) and at most once a
    /// minute per account (audit 2026-12-10-6 R4).
    private func syncOwnProfileSoon(_ address: String) {
        guard AppActiveGate.isActive else {
            AppActiveGate.whenActive(key: "kachat-own-profile-sync") { @MainActor [weak self] in
                guard let self, self.myAddress == address else { return }
                self.syncOwnProfileSoon(address)
            }
            return
        }
        if let last = profileSyncedAt[address], Date().timeIntervalSince(last) < 60 { return }
        profileSyncedAt[address] = Date()
        Task { await registry.syncOwnProfile(address: address) }
    }

    private func startDriver() {
        guard driver == nil, pending.contains(where: { $0.needsDriving }) else { return }
        let token = UUID()
        driverToken = token
        driver = Task { @MainActor [weak self] in
            // ticks in a row that changed nothing: the wait grows 5 -> 30 -> 60 s, so a registry that can't be read
            // doesn't keep K waking every few seconds for good (audit 2026-12-10 L2)
            var idleTicks = 0
            while let self, !Task.isCancelled {
                guard KachatNamesService.isLaunched, let address = self.myAddress, address == self.pendingWallet,
                      !self.service.registryUpgrading,
                      self.pending.contains(where: { $0.needsDriving }) else { break }
                // nothing while K isn't in front (audit 2026-12-10 L2), so it never wakes in the background (audit
                // 2026-12-10-2 L10). It waits for K to be active rather than stopping: `resume()` runs only on a return
                // from the background, so Control Center or a Face ID prompt left the claim stalled (audit 2026-12-10-3 R2).
                if !AppActiveGate.isActive {
                    await AppActiveGate.untilActive()
                    // the account may have changed while it waited: the checks above run again
                    continue
                }
                let before = self.pending
                for p in self.pending where p.needsDriving {
                    guard self.pendingWallet == address else { break }
                    self.drivenWallet = address
                    await self.advance(p)
                    self.drivenWallet = nil
                }
                idleTicks = self.pending == before ? idleTicks + 1 : 0
                // waiting for a registration's acceptance, or the commit's short maturity: check often, so the receipt
                // shows within a couple of seconds of it
                let now = KachatNames.nowMs()
                let registering = self.pending.contains { $0.stage == .registering && now - $0.updatedAt < 120_000 }
                let maturing = self.pending.contains { $0.stage == .waiting && $0.commitDaa != nil && now - $0.updatedAt < 600_000 }
                let wait: UInt64
                if registering { wait = 2 } else if maturing || idleTicks < 3 { wait = 5 } else if idleTicks < 6 { wait = 30 } else { wait = 60 }
                try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
            }
            if self?.driverToken == token { self?.driver = nil }
        }
    }

    /// Log Out and every switch (audit 2026-12-10-5 M3): the claims on screen, their driver and the once-per-launch
    /// progress sheet were the account leaving's. The next sign-in's `resume()` loads its own.
    func resetForSignOut() {
        driver?.cancel()
        driver = nil
        driverToken = UUID()
        // `drivenWallet` stays: a step under way finishes into its own account's file (audit 2026-12-04 L25)
        pending = []
        unreadablePending = []
        pendingWallet = nil
        autoPresentedThisLaunch = false
        autoPresentedRegistration = nil
        combinedFor = []
    }

    private func commitOutpoint(_ p: KachatNames.PendingRegistration) throws -> KachatNames.Outpoint {
        KachatNames.Outpoint(txid: try KachatNames.unhex32(p.commitTxId), index: 0)
    }

    private enum CommitLookup {
        case live(KachatNames.Utxo)
        /// no UTXO holds the commit script: spent, or not accepted yet
        case gone
        /// the node couldn't be asked
        case unknown
    }

    /// The commit UTXO from whichever send of it landed: a resend changes `commitTxId`, and the
    /// first send can still land after it. The salt makes the commit script unique, so any UTXO
    /// holding it is this claim's; when it isn't the latest send, `commitTxId` follows it.
    private func findCommit(_ p: KachatNames.PendingRegistration) async -> CommitLookup {
        guard let script = try? KachatNames.unhex(p.commitScript),
              let found = try? await service.liveUtxos(script: script) else { return .unknown }
        let latest = try? KachatNames.unhex32(p.commitTxId)
        // only this claim's own sends: anyone can pay the commit address, so a stranger's coin there
        // must never be taken for the commit
        let sent = Set((p.commitTxIds ?? [p.commitTxId]).compactMap { try? KachatNames.unhex32($0) })
        let mine = found.filter { $0.outpoint.index == 0 && sent.contains($0.outpoint.txid) }
        guard let u = mine.first(where: { $0.outpoint.txid == latest }) ?? mine.first else { return .gone }
        let txId = KachatNames.hex(u.outpoint.txid)
        if var q = pending.first(where: { $0.id == p.id }), q.commitTxId.lowercased() != txId {
            AppLog.log("[KachatNames] the commit for name %@ that landed is %@", KachatNamesActions.logTag(p.name), String(txId.prefix(12)))
            q.commitTxId = txId
            upsert(q)
        }
        return .live(u)
    }

    private func cancelInMempool(_ p: KachatNames.PendingRegistration) async -> Bool {
        guard let tx = p.cancelTxId else { return false }
        return await NodePoolService.shared.getMempoolEntry(txId: tx) != nil
    }

    /// The commit UTXO when a node has it (nil when spent, not yet accepted or not answered).
    private func liveCommit(_ p: KachatNames.PendingRegistration) async -> KachatNames.Utxo? {
        if case .live(let u) = await findCommit(p) { return u }
        return nil
    }

    /// true: the node says the commit is no longer in the UTXO set; false: it still is; nil: the
    /// node couldn't be asked (never read as "spent").
    private func commitSpent(_ p: KachatNames.PendingRegistration) async -> Bool? {
        switch await findCommit(p) {
        case .live: return false
        case .gone: return true
        case .unknown: return nil
        }
    }

    /// A claim's rate: a typed one (never under the relay floor), else the speed's.
    private func claimFeerate(_ tier: WithdrawFeeTier, _ custom: Double?) async -> Double {
        if let custom { return KachatNames.safeFeerate(max(KachatNames.minFeerate, custom)) }
        return await feerate(for: tier)
    }

    /// The rate the registration's chosen speed pays now (its claim-time choice), else Priority.
    private func registrationFeerate(_ p: KachatNames.PendingRegistration) async -> Double {
        // A fee the person typed on the review was shown for both transactions: it is kept.
        if let custom = p.customFeerate { return KachatNames.safeFeerate(max(KachatNames.minFeerate, custom)) }
        // The register goes out by itself a minute after the claim: the chosen speed, but never
        // above the background cap - its fee is not shown again.
        if let raw = p.feeTier, let tier = WithdrawFeeTier(rawValue: raw) {
            return min(await feerate(for: tier), Self.backgroundMaxFeerate)
        }
        return await feerate()
    }

    /// The account whose claims the driver is working on: a step takes a while, and another account can be signed in by
    /// the time it answers (audit 2026-12-04 L25).
    private var drivenWallet: String?

    private func set(_ p: KachatNames.PendingRegistration, _ change: (inout KachatNames.PendingRegistration) -> Void) {
        guard let wallet = drivenWallet ?? pendingWallet else { return }
        // only one still there: an account deleted meanwhile gets nothing written back
        guard var q = (wallet == pendingWallet ? pending : Self.saved(wallet)).first(where: { $0.id == p.id }) else { return }
        change(&q)
        q.updatedAt = KachatNames.nowMs()
        upsert(q, wallet: wallet)
    }

    private static func saved(_ address: String) -> [KachatNames.PendingRegistration] {
        savedList(address).items
    }

    /// A wallet's saved claims entry by entry, with the raw JSON of any this build can't read: one unreadable claim no
    /// longer empties the list for the next save to write over, losing a commit's 0.2 KAS (audit 2026-12-10-3 M1). A file
    /// that isn't a list at all is copied aside first.
    private static func savedList(_ address: String) -> (items: [KachatNames.PendingRegistration], unreadable: [Data]) {
        guard let data = KachatNamesRegistry.readFile(file(address)) else { return ([], []) }
        guard let decoded = SavedList.decodeEach(KachatNames.PendingRegistration.self, from: data) else {
            let aside = file(address) + ".unreadable"
            if KachatNamesRegistry.readFile(aside) == nil { KachatNamesRegistry.writeFile(aside, data) }
            AppLog.log("[KachatNames] saved claims unreadable: kept aside")
            return ([], [])
        }
        return decoded
    }

    /// Writes a wallet's claims, the unreadable ones after them as they were (audit 2026-12-10-3 M1).
    private static func writeList(_ items: [KachatNames.PendingRegistration], keeping unreadable: [Data], address: String) {
        guard let data = SavedList.encodeEach(items, keeping: unreadable) else { return }
        KachatNamesRegistry.writeFile(file(address), data)
    }

    /// One step of one registration.
    private func advance(_ p: KachatNames.PendingRegistration) async {
        let sinceUpdate = KachatNames.nowMs() - p.updatedAt
        switch p.stage {
        case .committing, .waiting:
            let found = await findCommit(p)
            if case .unknown = found { return } // the node couldn't be asked: the next tick
            guard case .live(let commit) = found else {
                if p.commitDaa == nil, await commitStillPending(p) { return }
                // the commit is gone: registered by us (another device?), or never confirmed
                let registers = p.registerTxIds ?? p.registerTxId.map { [$0] } ?? []
                // another send of the commit still waiting in a mempool can still land: never
                // finish (and drop the salt that cancels it) until it has landed or gone
                if await commitInMempool(p) { return }
                // a register sent earlier that landed late spent it: the network says so before
                // a lagging registry does
                for tx in registers {
                    guard await KachatNamesRegistry.isAccepted(txId: tx) else { continue }
                    finishRegistered(p)
                    Task {
                        let daa = await NodePoolService.shared.currentVirtualDaaScore()
                        await registry.refreshUntilIncludes(txId: tx, daa: daa)
                    }
                    return
                }
                switch await ownsName(p.name) {
                case true?:
                    finishRegistered(p)
                case false? where !registers.isEmpty && sinceUpdate < 1_800_000:
                    // only this owner's register or cancel can spend the commit, and a register
                    // was sent: the registry is behind it, so it gets half an hour to catch up
                    break
                case false?:
                    let why = p.commitDaa == nil ? "The commit never reached the chain." : "The commit is no longer on chain."
                    set(p) { $0.stage = .failed; $0.lastError = AppLocalization.string(why) }
                case nil:
                    // the registry can't be read right now: asked again on the next tick, not failed
                    break
                }
                return
            }
            if p.commitDaa != commit.entry.blockDaaScore || p.stage == .committing {
                set(p) { $0.commitDaa = commit.entry.blockDaaScore; $0.stage = .waiting }
            }
            guard let m = service.manifest,
                  let dag = try? await NodePoolService.shared.currentDagPoint() else { return }
            setVirtualDaa(dag.virtualDaaScore)
            // a little past maturity, so the block that takes it is surely deep enough
            guard dag.virtualDaaScore >= commit.entry.blockDaaScore + m.params.tCommit + 20 else { return }
            await register(p, commit: commit)
        case .registering:
            // In a block: no node holds it in a mempool any more, and the commit it spends is gone
            // from the UTXO set (only this owner's register or cancel can spend it). Node only.
            if let tx = p.registerTxId, await NodePoolService.shared.getMempoolEntry(txId: tx) == nil,
               await commitSpent(p) == true, await !commitInMempool(p) {
                // Accepted is registered: the gap only accepts a register that mints this owner's
                // name. The receipt shows now; the registry catches up in the background instead
                // of first (a chain walk while the indexer follows another registry).
                finishRegistered(p)
                Task {
                    let daa = await NodePoolService.shared.currentVirtualDaaScore()
                    await registry.refreshUntilIncludes(txId: tx, daa: daa)
                }
                return
            }
            // not accepted after two minutes and the commit is still there: register again
            if sinceUpdate > 120_000, await liveCommit(p) != nil {
                set(p) { $0.stage = .waiting; $0.registerTxId = nil }
            }
        case .cancelling:
            if let tx = p.cancelTxId, await KachatNamesRegistry.isAccepted(txId: tx) {
                // another send of the commit that landed too is cancelled in its turn: finishing drops the salt that can
                // (audit 2026-12-31)
                switch await findCommit(p) {
                case .live(let left) where KachatNames.hex(left.outpoint.txid) != p.commitTxId.lowercased() || sinceUpdate > 120_000:
                    set(p) { $0.stage = .failed; $0.cancelTxId = nil }
                case .live, .unknown:
                    break // a node behind, or none that answered: the next tick
                case .gone:
                    if await !commitInMempool(p) { finishCancelled(p) }
                }
            } else if sinceUpdate > 120_000, await commitSpent(p) == true {
                // a node that couldn't be asked says nothing: only a commit seen gone is cancelled
                finishCancelled(p)
            } else if sinceUpdate > 120_000, await liveCommit(p) != nil, await !cancelInMempool(p) {
                // it never landed and the commit is still there: Cancel Commit is offered again
                set(p) { $0.stage = .failed; $0.cancelTxId = nil }
            }
        case .registered, .taken, .failed, .cancelled:
            break
        }
    }

    /// A commit not on chain yet: still waiting in a node's mempool (true), sent again because
    /// a node dropped it (true), or past saving (false: the caller fails it). On a busy network a
    /// low-fee transaction is evicted instead of mined, so silence must not mean "wait".
    private func commitStillPending(_ p: KachatNames.PendingRegistration) async -> Bool {
        let sinceSent = KachatNames.nowMs() - (p.commitSentAt ?? p.createdAt)
        if sinceSent < 30_000 { return true } // just sent: give it time to show up
        var inMempool = false
        for tx in p.commitTxIds ?? [p.commitTxId] where !inMempool {
            inMempool = await NodePoolService.shared.getMempoolEntry(txId: tx) != nil
        }
        if inMempool {
            if sinceSent > 60_000, p.lastError == nil {
                set(p) { $0.lastError = AppLocalization.string("The network is busy. Your commit is waiting for a block.") }
            }
            return true
        }
        guard (p.commitResends ?? 0) < 3 else { return false }
        await resendCommit(p)
        return true
    }

    /// Sends the commit again - same name, owner and salt, so the same commit script - with
    /// the current fee, after a node dropped the first one.
    private func resendCommit(_ p: KachatNames.PendingRegistration) async {
        do {
            guard let s = try? ownerSigner(try KachatNames.unhex32(p.owner)) else { return }
            guard let salt = try KeychainService.shared.loadKachatCommitSalt(id: p.id, walletAddress: pendingWallet ?? s.address) else { throw ActionError.noSalt }
            // The dropped commit's own coins, which are still on hold, go back in: the resend then
            // picks them again, so if the first one lands after all only one of the two can.
            let (b, env, wallet) = try await context(s, feerate: await registrationFeerate(p), typedFee: p.customFeerate != nil, includingHeld: true)
            let plan = try b.commit(env: env, wallet: wallet, name: p.name, salt: salt)
            guard let script = plan.newCommit?.utxo?.entry.script, KachatNames.hex(script) == p.commitScript else {
                throw KachatNames.Failure("commit: a different script")
            }
            // Noted before it goes: with its answer lost, or K closed right then, one that landed was nobody's, and its
            // 0.2 KAS stayed there (audit 2026-12-31).
            set(p) {
                $0.commitTxIds = ($0.commitTxIds ?? [$0.commitTxId]) + [plan.unsignedTx.idHex]
                // unknown stays unknown: the first send's coins weren't kept
                $0.commitInputs = $0.commitInputs.map { known in known + Self.inputKeys(plan) }
            }
            let txId = try await service.signAndSubmit(plan, privateKey: s.privateKey, env: env)
            AppLog.log("[KachatNames] commit for name %@ sent again: %@", KachatNamesActions.logTag(p.name), String(txId.prefix(12)))
            set(p) {
                $0.commitTxId = txId
                $0.commitSentAt = KachatNames.nowMs()
                $0.commitResends = ($0.commitResends ?? 0) + 1
                $0.lastError = AppLocalization.string("The network is busy, so the commit was sent again.")
            }
        } catch {
            AppLog.log("[KachatNames] resending the commit for name %@ failed: %@", KachatNamesActions.logTag(p.name), KachatNames.detail(error))
            set(p) {
                $0.commitSentAt = KachatNames.nowMs()
                $0.commitResends = ($0.commitResends ?? 0) + 1
                $0.lastError = UserFacingError.message(for: error) // (audit 2026-12-10-5 L6)
            }
        }
    }

    /// Frees a lapsed old record of `p`'s name (a reclaim) and notes the gap it reopens.
    private func sendReclaim(of n: KachatNames.NameInfo, for p: KachatNames.PendingRegistration) async throws {
        let gaps = try await registry.exitGaps(for: n)
        // sent with no fee shown, like the register: the chosen speed under the background cap (IOS-061)
        let txId = try await perform(.reclaim(n), fee: p.customFeerate != nil ? .customTotal(0) : nil, exactFeerate: await registrationFeerate(p))
        set(p) {
            $0.reclaimTxId = txId
            $0.reclaimLo = KachatNames.hex(gaps.below.lo)
            $0.reclaimHi = KachatNames.hex(gaps.above.hi)
            $0.lastError = String(format: AppLocalization.string("Freeing %@ for you..."), KachatNameLabel.display(p.name))
        }
    }

    /// This wallet holds `name` as a live registration (a lapsed old record of it doesn't count:
    /// that is what claiming an expired name registers over). Nil when the registry can't say.
    private func ownsName(_ name: String) async -> Bool? {
        guard registry.answersAreCurrent, let found = try? await registry.lookup(name) else { return nil }
        guard case .registered(let n) = found else { return false }
        return ownAddress(of: n.owner) != nil && n.status(graceMs: registry.graceMs) != .lapsed
    }

    private func register(_ p: KachatNames.PendingRegistration, commit: KachatNames.Utxo) async {
        do {
            // the address the claim was started from signs and pays, main or spending
            guard let s = try? ownerSigner(try KachatNames.unhex32(p.owner)) else { return }
            guard let salt = try KeychainService.shared.loadKachatCommitSalt(id: p.id, walletAddress: pendingWallet ?? s.address) else { throw ActionError.noSalt }
            await registry.refresh()
            let m = try await registry.prepare()
            // A commit isn't bound to a registry: one sent before a migration registers on the
            // new registry once its deadline passes. Until then it waits, saying why.
            do { try await Self.requireRegistrationOpen(m) } catch {
                set(p) { $0.lastError = UserFacingError.message(for: error) }
                return
            }
            let gap: KachatNames.GapInfo
            switch try await registry.lookup(p.name) {
            case .registered(let n) where n.status(graceMs: registry.graceMs) == .lapsed:
                // An expired name is free to claim: this registration frees the old record first
                // (anyone may; its bond goes back to the old owner and the freed deposit comes to
                // you), then registers on a later tick once the registry shows the gap.
                // (Only sending the reclaim touches the record, so `updatedAt` is when it went out.)
                guard let tx = p.reclaimTxId else {
                    try await sendReclaim(of: n, for: p)
                    return
                }
                // The freed gap is the reclaim's output 0: register into it as soon as a node has
                // it, without waiting for the registry (a chain walk, or the indexer) to notice.
                if let lo = p.reclaimLo.flatMap({ try? KachatNames.unhex32($0) }), let hi = p.reclaimHi.flatMap({ try? KachatNames.unhex32($0) }),
                   let txid = try? KachatNames.unhex32(tx) {
                    let freed = KachatNames.GapInfo(lo: lo, hi: hi, outpoint: KachatNames.Outpoint(txid: txid, index: 0))
                    if (try? await liveGap(freed, m)) != nil {
                        gap = freed
                        break
                    }
                }
                if KachatNames.nowMs() - p.updatedAt > 120_000 {
                    set(p) { $0.reclaimTxId = nil } // never accepted: send it again
                }
                return
            case .registered(let n):
                guard n.owner == s.me else {
                    set(p) { $0.stage = .taken; $0.lastError = nil }
                    return
                }
                // Ours already, yet this claim's commit is still unspent: another send of it (or
                // another claim of the name) registered it, and this one is left over. Finishing
                // would drop the salt and lock its 0.2 KAS for good, so it is spent back instead:
                // only once the chain holds the name for us, and no register of this claim is
                // waiting or accepted (a node behind the registry; the next tick looks again).
                guard (try? await registry.confirmOnChain(n)) != nil else { return }
                for tx in p.registerTxIds ?? p.registerTxId.map({ [$0] }) ?? [] {
                    if await NodePoolService.shared.getMempoolEntry(txId: tx) != nil { return }
                    if await KachatNamesRegistry.isAccepted(txId: tx) { return }
                }
                try await cancel(p)
                return
            case .free(_, let g):
                guard let g else { throw KachatNames.Failure("no gap for \(p.name) yet") }
                gap = g
            }
            let (b, env, wallet) = try await context(s, feerate: await registrationFeerate(p), typedFee: p.customFeerate != nil)
            let liveGapRecord = try await liveGap(gap, m)
            let plan: KachatNames.Plan
            do {
                plan = try b.register(
                    env: env, wallet: wallet, gap: liveGapRecord,
                    commit: KachatNames.CommitRecord(name: p.name, owner: s.me, salt: salt, value: commit.entry.amount, utxo: commit),
                    years: p.years, now: KachatNames.Builder.registerNow(env: env)
                )
            } catch let error where Self.isTooManyCoins(error) && !combinedFor.contains(p.id) {
                // the KAS is there in many small coins: combine them, then register on the next
                // tick with the same commit (once per registration; a second time it's real)
                combinedFor.insert(p.id)
                set(p) { $0.lastError = AppLocalization.string("Your KAS is in many small coins. Combining them into one first...") }
                try await combineCoins(s)
                set(p) { $0.lastError = nil }
                return
            }
            // Never pay more than the person confirmed (the fixed prices make this a safeguard).
            if let cap = p.maxPrice, plan.priceFee > cap { throw ActionError.priceChanged(plan.priceFee) }
            let txId: String
            do {
                txId = try await service.signAndSubmit(plan, privateKey: s.privateKey, env: env)
            } catch let unknown as SendOutcomeUnknownError {
                // It may still land: kept as this claim's register and followed. `.registering` sends it again only
                // after two minutes with the commit still unspent, and both spend that commit, so at most one lands
                // (audit 2026-12-10-5 L6).
                set(p) {
                    $0.stage = .registering
                    $0.registerTxId = unknown.txId
                    $0.registerTxIds = ($0.registerTxIds ?? []) + [unknown.txId]
                    $0.lastError = UserFacingError.message(for: unknown)
                }
                follow(txId: unknown.txId, plan: plan)
                return
            }
            set(p) {
                $0.stage = .registering
                $0.registerTxId = txId
                $0.registerTxIds = ($0.registerTxIds ?? []) + [txId]
                $0.lastError = nil
            }
            registry.refreshAfter(txId: txId)
        } catch {
            let detail = KachatNames.detail(error)
            AppLog.log("[KachatNames] register of name %@ failed: %@", KachatNamesActions.logTag(p.name), detail)
            // funds and a missing salt need the person; anything else (a gap that just moved, a
            // node hiccup) is retried on the next tick
            let fatal = detail.contains("insufficient funds") || (error as? ActionError) != nil
            set(p) {
                $0.lastError = UserFacingError.message(for: error) // never the node's raw text (audit 2026-12-10-5 L6)
                if fatal { $0.stage = .failed }
            }
        }
    }

    /// Registrations this session already combined coins for (`combineCoins`).
    private var combinedFor: Set<String> = []

    private func finishRegistered(_ p: KachatNames.PendingRegistration) {
        if let address = drivenWallet ?? pendingWallet { try? KeychainService.shared.deleteKachatCommitSalt(id: p.id, walletAddress: address) }
        set(p) { $0.stage = .registered; $0.lastError = nil }
    }

    private func finishCancelled(_ p: KachatNames.PendingRegistration) {
        if let address = drivenWallet ?? pendingWallet { try? KeychainService.shared.deleteKachatCommitSalt(id: p.id, walletAddress: address) }
        set(p) { $0.stage = .cancelled; $0.lastError = nil }
        if let address = drivenWallet ?? pendingWallet { remove(p.id, address: address) }
    }

    // MARK: - Persistence (Application Support/KachatNames/<network>/pending-<wallet>.json)

    private static func file(_ address: String) -> String { "pending-\(KachatNamesRegistry.walletSuffix(address)).json" }

    /// Delete Account: everything the names feature keeps on this phone for `wallet` (a chatting
    /// address, one network encoding; the caller passes each), on every network - its claims in
    /// progress (`pending-<wallet>.json`), the spending addresses an earlier build bought with,
    /// the names notifier's record, the expired-names banner's dismissal, its own profile copy, and
    /// the owned-names cache of the wallet and of `addresses` (its spending addresses). The commit
    /// salts and the reminders have removers of their own (`deleteAllKachatCommitSalts`,
    /// `KachatNameReminders.removeAll`).
    static func removeAllLocalData(forWallet wallet: String, addresses: [String] = []) {
        let lowered = wallet.lowercased()
        guard !lowered.isEmpty else { return }
        let defaults = UserDefaults.standard
        let marketKey = "kachat_market_addresses.\(lowered)"
        let marketAddresses = defaults.stringArray(forKey: marketKey) ?? []
        defaults.removeObject(forKey: marketKey)
        defaults.removeObject(forKey: "kachatNamesNotifier.\(lowered)")
        defaults.removeObject(forKey: "kachatExpiredBannerDismissed.\(lowered)")
        // `KachatOwnedNamesCache`'s keys, on both networks
        for address in [lowered] + (addresses + marketAddresses).map({ $0.lowercased() }) {
            for network in ["mainnet", "testnet"] {
                defaults.removeObject(forKey: "kachat_owned_names_\(network)_\(address)")
            }
        }
        // `KachatNamesRegistry`'s cache folder (Application Support/KachatNames/<network>/): the
        // claims file and the own-profile copy (`profile-<wallet>.json`)
        if let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let suffix = KachatNamesRegistry.walletSuffix(lowered)
            for network in ["mainnet", "testnet-10"] {
                let dir = base.appendingPathComponent("KachatNames", isDirectory: true)
                    .appendingPathComponent(network, isDirectory: true)
                for name in [file(lowered), file(lowered) + ".unreadable", "profile-\(suffix).json"] {
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
                }
            }
        }
        // the list on screen, so nothing saves it back
        let actions = shared
        if actions.pendingWallet == lowered {
            actions.driver?.cancel()
            actions.driver = nil
            actions.pending = []
            actions.unreadablePending = []
            actions.pendingWallet = nil
        }
    }

    private func loadPending(for address: String) {
        let address = address.lowercased()
        guard pendingWallet != address else { return }
        pendingWallet = address
        let saved = Self.savedList(address)
        pending = saved.items
        unreadablePending = saved.unreadable
    }

    private func save() {
        guard let address = pendingWallet else { return }
        Self.writeList(pending, keeping: unreadablePending, address: address)
    }

    private func upsert(_ p: KachatNames.PendingRegistration) {
        if let i = pending.firstIndex(where: { $0.id == p.id }) { pending[i] = p } else { pending.append(p) }
        save()
    }

    private func remove(_ id: String, address: String) {
        try? KeychainService.shared.deleteKachatCommitSalt(id: id, walletAddress: address)
        guard address == pendingWallet else {
            let saved = Self.savedList(address)
            Self.writeList(saved.items.filter { $0.id != id }, keeping: saved.unreadable, address: address)
            return
        }
        pending.removeAll { $0.id == id }
        save()
    }
}
