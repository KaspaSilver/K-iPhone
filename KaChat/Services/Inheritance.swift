import CryptoKit
import Foundation
import P256K

/// What a vault's end is counted in, since 1970 (UTC): days, or on testnet minutes, for one that goes through everything in five
/// (owner, 2026-12-16). Wherever this says a day, it's one of these.
enum InheritanceClock: Hashable {
    case days
    case minutes

    var millis: UInt64 { self == .days ? 86_400_000 : 60_000 }
    /// The network's clock is the middle of its last blocks' times, over two minutes behind: two hours is plenty for days, three
    /// minutes enough.
    var lag: TimeInterval { self == .days ? 7_200 : 180 }
    /// Today, or this minute, as the network would have it.
    func now(_ date: Date = Date()) -> Int { Int((date.timeIntervalSince1970 - lag) / (Double(millis) / 1000)) }
    func date(_ day: Int) -> Date { Date(timeIntervalSince1970: Double(day) * Double(millis) / 1000) }
    /// Over as the network has it: it can be claimed.
    func isOver(_ day: Int) -> Bool { day <= now() }
    /// When the network will have it over.
    func claimable(_ day: Int) -> Date { date(day).addingTimeInterval(lag) }
}

/// Which inheritance vault (owner, 2026-12-16): its setup (its Reset Address), its place among the setup's, its limit
/// in months, the day it was made and a small random number, in one whole number. All of it is in the marker coin, so the
/// account's words find it again on any full node.
struct InheritanceID: Hashable, Codable, Comparable {
    static let slots = 32
    static let nonces = 16
    /// The longest that's read, ten years: testnet has vaults made with one.
    static let maximumMonths = 120
    /// The longest a new one gets, two years (owner, 2026-12-30): a check-in starts it again whenever its owner likes, and whoever
    /// it's left to never waits longer. It can go up later; a vault keeps the limit it was made with.
    static let longestNewMonths = 24
    /// In place of the months: one day, to try a claim out (owner, 2026-12-16). Offered on testnet only.
    static let testDay = 127
    /// And five minutes, to go through everything (owner, 2026-12-16). Testnet only too.
    static let testMinutes = 126
    /// 2026-12-01, in days since 1970: the first day any was made.
    static let firstDay = 20_788
    private static let days = 8_192
    /// The last day one can be made (May 2049): there's no room in the marker coin for a later one (audit 2026-12-16 I11).
    static let lastDay = firstDay + days - 1

    let raw: Int

    init(raw: Int) { self.raw = raw }
    init(generation: Int, slot: Int, months: Int, madeDay: Int, nonce: Int) {
        raw = (((generation * Self.slots + slot) * 128 + months) * Self.days + (madeDay - Self.firstDay)) * Self.nonces + nonce
    }
    init(from decoder: Decoder) throws { raw = try decoder.singleValueContainer().decode(Int.self) }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(raw)
    }

    var nonce: Int { raw % Self.nonces }
    var madeDay: Int { raw / Self.nonces % Self.days + Self.firstDay }
    var months: Int { raw / Self.nonces / Self.days % 128 }
    var slot: Int { raw / Self.nonces / Self.days / 128 % Self.slots }
    /// Its setup and slot: what its keys are made of.
    var place: Int { raw >> 24 }
    var generation: Int { raw / Self.nonces / Self.days / 128 / Self.slots }
    var isValid: Bool { isValid(on: AppSettings.activeNetwork) }
    /// The test limits only on testnet, read from a coin too: anyone can leave one (audit 2026-12-16 S3).
    func isValid(on network: NetworkType) -> Bool {
        raw > 0 && generation < InheritanceData.generations && ((1...Self.maximumMonths).contains(months) || (isTest && network != .mainnet))
    }
    /// Its limit, the day it was made and its random number: what its marker coin says, and what its contract holds to be told
    /// from the owner's others. Never changed.
    var low: Int { raw & 0xff_ffff }
    var mark: Data { Data([UInt8(low >> 16 & 0xff), UInt8(low >> 8 & 0xff), UInt8(low & 0xff)]) }
    init(generation: Int, slot: Int, low: Int) { raw = (generation * Self.slots + slot) << 24 | low & 0xff_ffff }

    /// A limit in whole days, never shorter than its months: an average month is 30.436875 days, and a day more for the one
    /// it's counted from. Never changed.
    /// Eight minutes for the test one: what the network's clock is behind comes off it, which leaves five.
    static func limitDays(months: Int) -> Int { months == testMinutes ? 8 : months == testDay ? 2 : (months * 30_436_875 + 999_999) / 1_000_000 + 1 }
    var limitDays: Int { Self.limitDays(months: months) }
    /// How many days from today Kaspa put in an empty one ends. The testnet day's is one short of its limit, so it can be checked
    /// in at once, to try that out (owner, 2026-12-16): the first day it's ever looked for, never an earlier one.
    static func firstDays(months: Int) -> Int { months == testDay ? 1 : limitDays(months: months) }
    var isTest: Bool { months == Self.testDay || months == Self.testMinutes }
    static func clock(months: Int) -> InheritanceClock { months == testMinutes ? .minutes : .days }
    var clock: InheritanceClock { Self.clock(months: months) }
    /// Where its Kaspa could first end: never before the whole limit from the start of the day it was made (a check-in only moves
    /// it later). One made by a phone whose clock ran ahead is looked for from today (audit 2026-12-16 I6).
    var firstEnd: Int {
        let made = min(madeDay, InheritanceClock.days.now())
        return (clock == .days ? made : made * 1_440) + limitDays - 1
    }
    /// Every end it could have, up to one made now.
    var ends: ClosedRange<Int> { firstEnd...max(firstEnd, clock.now() + 1 + limitDays) }

    static func < (a: InheritanceID, b: InheritanceID) -> Bool { a.months == b.months ? a.raw < b.raw : a.months < b.months }
}

/// What's in a vault, as its card says it (audit 2026-12-16 I10): anyone can send a little to any day's address, so the day
/// shown is the one a real part of it ends, with what ended already and what ends before it told apart.
struct InheritanceStanding: Equatable {
    /// The first day a tenth or more of what still runs ends; with nothing running, the day most of it ended.
    let day: Int?
    /// What can be claimed now.
    let ended: UInt64
    /// What ends before `day`.
    let sooner: UInt64
    let soonerDay: Int?

    /// `isOver`: whether a day has ended, as the network has it.
    init(_ held: [Int: UInt64], isOver: (Int) -> Bool) {
        func sum(_ days: [Int: UInt64]) -> UInt64 { days.values.reduce(UInt64(0)) { $0.addingSaturated($1) } }
        let over = held.filter { isOver($0.key) }
        let running = held.filter { !isOver($0.key) }
        let least = sum(running) / 10
        let first = running.filter { $0.value >= least }.keys.min()
        let before = running.filter { $0.key < first ?? .min }
        day = first ?? over.max(by: { $0.value < $1.value })?.key
        ended = sum(over)
        sooner = sum(before)
        soonerDay = before.keys.min()
    }
}

/// What a vault hides behind 24 bytes: the key that checks in and ends it, the one that takes its backup back, and the Reset
/// Address. Shown only when it's used. Every vault has keys, a Trusted Address and a funding address of its own (owner,
/// 2026-12-16), so whoever one is left to finds nothing of the others from what's left for them or who paid for it. The Reset
/// Address is the one link: a check-in, an early end or a delete shows it to everyone, and vaults that share it can then be told
/// to be one owner's. So can ones paid for from the same address.
struct InheritanceSeal: Hashable {
    /// X-only, both: from the account's words.
    let owner: Data
    let backup: Data
    let reset: Data

    static func ownerKey(root: Data, place: Int) -> Data { CovenantKeys.derive(root, "inherit:3:\(place):owner", 32) }
    static func backupKey(root: Data, place: Int) -> Data { CovenantKeys.derive(root, "inherit:3:\(place):backup", 32) }
    init?(root: Data, place: Int, reset: Data) {
        guard let owner = WaitingPeriod.publicKey(Self.ownerKey(root: root, place: place)),
              let backup = WaitingPeriod.publicKey(Self.backupKey(root: root, place: place)) else { return nil }
        self.init(owner: owner, backup: backup, reset: reset)
    }
    init(owner: Data, backup: Data, reset: Data) {
        self.owner = owner
        self.backup = backup
        self.reset = reset
    }

    private var hidden: Data { KachatNames.blake2b256(backup) }
    private var versioned: Data { Data([0, 0]) + reset }
    var bytes: Data { Data(KachatNames.blake2b256(owner + hidden + versioned).prefix(24)) }
    private static func pushed(_ data: Data) -> Data { Data([UInt8(data.count)]) + data }
    /// Shown to a vault: not the backup key itself, so using the owner's key never gives the backup away.
    fileprivate var shownToVault: Data { Self.pushed(owner) + Self.pushed(hidden) + Self.pushed(versioned) }
    fileprivate var shownToBackup: Data { Self.pushed(owner) + Self.pushed(backup) + Self.pushed(versioned) }
}

/// An inheritance vault's contract (contracts/inheritance.sil): everything in it but the day it ends. None of it can move
/// anything early. Whoever it's left to works all of it out from the Trusted Address alone (`InheritanceBeacon`).
///
/// The day is a date, not an age in blocks as a Timed Vault's wait is: limits are years, and the network may make blocks faster
/// by then.
struct Inheritance: Hashable {
    /// `InheritanceSeal.bytes`.
    let seal: Data
    /// `InheritanceID.mark`.
    let mark: Data
    let limitDays: Int
    /// Where it goes if its owner stops checking in: a script.
    let trusted: Data
    var clock: InheritanceClock = .days

    static let maxCoins = 8
    /// The most the owner's own spends (a check-in, an end) may pay the network, as the contract has it: a limit is years, and
    /// fees may rise far in that time (owner, 2026-12-16). A claim, which anyone can push through, may take a tenth of it.
    static let maxOwnerFeeSompi: UInt64 = 100_000_000
    static let maxFeeSompi: UInt64 = 10_000_000
    /// No more than this on one day's address is a speck anyone can leave there: never taken for the vault's own
    /// (audit 2026-12-16 I10).
    static let speckSompi: UInt64 = 5_000_000
    enum Failure: Error { case badDay }

    // MARK: The script, as silverc makes it (`InheritanceSelfTest`, scripts/inheritance_check)

    private static let checkInTag = Data([0x64, 0x10, 0x2a, 0xf3])
    private static let claimTag = Data([0x26, 0xaa, 0x3f, 0xc0])
    private static let endTag = Data([0x19, 0x80, 0xf7, 0x1c])

    private static func hex(_ text: String) -> Data { Data(hexString: text) ?? Data() }
    private enum Piece {
        /// What it pays is tied to no contract (audit 2026-12-16 VR-1).
        static let free = hex("d520" + String(repeating: "00", count: 32) + "87")
        static let loop = hex(String(repeating: "7652799f6376547978be93557a75785193537a757b75727b68", count: maxCoins))
        static let start = hex("6c7604") + checkInTag + hex("876375567982599f697555798201209d7554798201209d755379825197009d7552798201419d75557955797e54797eaa0001187f18")
        static let limit = hex("876952795679ac69b2009c695679")
        static let afterUnit = hex("9576050088526a74a269b0")
        static let length = hex("93765379a069b4519c697652790108527958cd7e010352797e7eb976c9")
        static let rest = hex("94765193bc7c7eb976c976")
        static let checkIn = hex("937cbc7eaa02000001aa7e01207e7c7e01877e00c38800b358a16900b3787853799458a169") + loop
            + hex("00c254790400e1f50594a269757575757575757575757575757551677604") + claimTag + hex("87637578")
        // one output, or a version 0 transaction: never shared with another contract
        static let pays = hex("b2009cb4519c9b69b976") + free + hex("6976c3")
        static let claim = hex("876976c278be048096980094a26975757551677604") + endTag
            + hex("87637555798201209d7554798201209d755379825197009d7552798201419d75557955797e54797eaa0001187f18")
        static let finish = hex("876952795679ac69b4519c6900") + free + hex("6900c35479876900b358a16900b3787853799458a169") + loop + hex("00c254790400e1f50594a2697575757575757575757551676a686868")
    }

    /// A script number, pushed: little-endian, its top bit the sign.
    private static func pushed(_ value: Int) -> Data {
        // 1 to 16 are one byte (the testnet day's limit)
        if (1...16).contains(value) { return Data([UInt8(0x50 + value)]) }
        var bytes: [UInt8] = []
        var rest = abs(value)
        while rest > 0 {
            bytes.append(UInt8(rest & 0xff))
            rest >>= 8
        }
        if let last = bytes.last, last & 0x80 != 0 { bytes.append(0) }
        if value < 0 { bytes[bytes.count - 1] |= 0x80 }
        return Data([UInt8(bytes.count)] + bytes)
    }
    private static func pushed(script: Data) -> Data { Data([UInt8(script.count + 2), 0, 0]) + script }

    /// What comes before the rest: the day, and which vault it is.
    private static let headCount = 14
    /// All of it after the day, the same whatever the day: it names its own length, to put a new day in.
    var tail: Data {
        func made(_ length: Int) -> Data {
            let time = Self.pushed(Int(clock.millis)) + Piece.afterUnit
            return [Data([UInt8(mark.count)]), mark, Piece.start, seal, Piece.limit, time, Data([0x56, 0x79]), Self.pushed(limitDays), Piece.length, Self.pushed(length), Piece.rest,
             Self.pushed(Self.headCount - length), Piece.checkIn, time, Piece.pays, Self.pushed(script: trusted), Piece.claim, seal, Piece.finish]
                .reduce(into: Data()) { $0.append($1) }
        }
        var length = 860
        var script = made(length)
        // its length is in it: until they agree
        while script.count + 10 != length {
            length = script.count + 10
            script = made(length)
        }
        return script
    }

    static func redeem(day: Int, tail: Data) -> Data {
        var bytes = UInt64(day).littleEndian
        return Data([0x6b, 0x08]) + Data(bytes: &bytes, count: 8) + tail
    }
    func redeem(day: Int) -> Data { Self.redeem(day: day, tail: tail) }
    func lockingScript(day: Int) -> Data { KachatNames.Codec.p2shScript(redeem(day: day)) }
    func address(day: Int) -> String? { KachatNamesService.p2shAddress(script: lockingScript(day: day)) }
    /// The address of each of these days, lowercased.
    func addresses(days: ClosedRange<Int>) -> [String: Int] {
        let tail = tail
        return Dictionary(days.compactMap { day in
            KachatNamesService.p2shAddress(script: KachatNames.Codec.p2shScript(Self.redeem(day: day, tail: tail))).map { ($0.lowercased(), day) }
        }, uniquingKeysWith: { first, _ in first })
    }

    var trustedAddress: String? { KaspaAddress.address(fromScriptPublicKey: trusted, hrp: KachatNamesService.addressPrefix) }

    // MARK: Spending

    struct Coin {
        let utxo: UTXO
        /// The day it ends.
        let day: Int
    }

    private func spend(_ coins: [Coin], arguments: Data, tag: Data, time: UInt64, privateKey: Data?, to script: Data,
                       feeRate: Double, cap: UInt64) throws -> KaspaRpcTransaction {
        let tail = tail
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.utxo.amount) }
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: coins.map { coin in
                let redeem = Self.redeem(day: coin.day, tail: tail)
                return (coin.utxo, redeem, KachatNames.Codec.p2shScript(redeem))
            },
            arguments: arguments, tag: tag, sigOps: 1, lockTime: time, sequence: 0, payload: Data(), privateKey: privateKey
        ) { least in
            // at the network's own rate when it asks for more than the least, as a Timed Vault's way out
            let fee = WaitingPeriod.priced(least, feeRate: feeRate, moving: total, cap: cap)
            return fee < total ? [(total - fee, script)] : nil
        }
    }

    /// Check In: up to eight coins, whatever days they end, into one that ends the whole limit from `today`.
    func checkIn(_ coins: [Coin], today: Int, seal: InheritanceSeal, ownerKey: Data, feeRate: Double = 0) throws -> KaspaRpcTransaction {
        // a lock time reads a minus as a very late date
        guard today > 0 else { throw Failure.badDay }
        return try spend(coins, arguments: Self.pushed(today) + seal.shownToVault, tag: Self.checkInTag, time: UInt64(today) * clock.millis, privateKey: ownerKey,
                  to: lockingScript(day: today + limitDays), feeRate: feeRate, cap: Self.maxOwnerFeeSompi)
    }

    /// Its day has come: one coin to the Trusted Address. Nobody's signature is needed.
    func claim(_ coin: Coin, feeRate: Double = 0) throws -> KaspaRpcTransaction {
        try spend([coin], arguments: Data(), tag: Self.claimTag, time: UInt64(coin.day) * clock.millis, privateKey: nil, to: trusted, feeRate: feeRate, cap: Self.maxFeeSompi)
    }

    /// End Early: up to eight coins to the Reset Address, at any time.
    func end(_ coins: [Coin], seal: InheritanceSeal, ownerKey: Data, feeRate: Double = 0) throws -> KaspaRpcTransaction {
        try spend(coins, arguments: seal.shownToVault, tag: Self.endTag, time: 0, privateKey: ownerKey, to: seal.reset, feeRate: feeRate, cap: Self.maxOwnerFeeSompi)
    }

    /// What a spend of one of these did, by its tag; nil when it isn't one.
    static func move(redeem: Data, tag: Data) -> ExplorerTxKind? {
        guard redeem.count > headCount + Piece.start.count, redeem.dropFirst(headCount).starts(with: Piece.start), redeem.suffix(Piece.finish.count) == Piece.finish else { return nil }
        switch tag {
        case checkInTag: return .inheritanceCheckedIn
        case claimTag: return .inheritanceClaimed
        case endTag: return .inheritanceEnded
        default: return nil
        }
    }

    #if DEBUG
    static var tagsForTest: [String: Data] { ["checkIn": checkInTag, "claim": claimTag, "end": endTag, "take": Data([0x43, 0x3e, 0x86, 0x98])] }
    #endif
}

/// An address's script in 33 bytes: what kind, then its key or hash.
enum PackedScript {
    static let count = 33

    static func pack(_ script: Data) -> Data? {
        let bytes = [UInt8](script)
        if bytes.count == 34, bytes[0] == 0x20, bytes[33] == 0xac { return Data([0] + bytes[1..<33]) }
        if bytes.count == 35, bytes[0] == 0xaa, bytes[1] == 0x20, bytes[34] == 0x87 { return Data([1] + bytes[2..<34]) }
        if bytes.count == 35, bytes[0] == 0x21, bytes[34] == 0xab, bytes[1] == 2 || bytes[1] == 3 { return Data([bytes[1]] + bytes[2..<34]) }
        return nil
    }

    static func unpack(_ packed: Data) -> Data? {
        let bytes = [UInt8](packed)
        guard bytes.count == count else { return nil }
        switch bytes[0] {
        case 0: return Data([0x20] + bytes[1...] + [0xac])
        case 1: return Data([0xaa, 0x20] + bytes[1...] + [0x87])
        case 2, 3: return Data([0x21] + bytes + [0xab])
        default: return nil
        }
    }
}

// MARK: - The backup on chain: the same idea as Timed Vaults' (`VaultData`, `VaultMarker`)

/// An address kept for the vaults' owner as 12 coins, three bytes each, scrambled with the account's words, so nobody else reads
/// it: whoever has the words finds every inheritance vault on any full node, with no server and no history.
enum InheritanceData {
    enum Item: Hashable {
        /// One for all of a setup's vaults.
        case reset(Int)
        /// A vault's own.
        case trusted(InheritanceID)

        var name: String {
            switch self {
            case .reset(let generation): return "reset:\(generation)"
            case .trusted(let id): return "trusted:\(id.raw)"
            }
        }
    }
    static let coins = 12
    static let base: UInt64 = 20_000_000
    static let length = coins * 3
    static let version: UInt8 = 3
    static let generations = 32
    /// Where an account's first setup goes: it follows from its Reset Address, so after a reset and a reinstall, when nothing on
    /// this phone or in the UTXO set says which were used, another address most likely gets another setup, and the stream
    /// that scrambled the last one isn't used twice (audit 2026-12-16 I11). Any of the 32 is found, so it never has to be known.
    static func firstSetup(_ reset: Data) -> Int { Int(Data(SHA256.hash(data: reset)).first ?? 0) % 16 }

    static func key(root: Data, _ item: Item, coin: Int) -> Data { CovenantKeys.derive(root, "inherit:3:\(item.name):\(coin)", 32) }
    /// The temporary address that pays for a vault's backup: each vault's own (audit 2026-12-16 I4), since whoever it's left to
    /// can follow what tells them back to it. The first vault's pays for the Reset Address's coins too: one payment fills it,
    /// where a second address would take another from the same payer, which a quantum-protected one can't make.
    static func fundKey(root: Data, place: Int) -> Data { CovenantKeys.derive(root, "inherit:3:fund:\(place)", 32) }
    /// Reset Address coins that went missing are sent again from one of their own, never from another vault's.
    static func resetFundKey(root: Data, generation: Int) -> Data { CovenantKeys.derive(root, "inherit:3:fund-reset:\(generation)", 32) }
    /// Every one of them by a number: a vault's place, then, from here on, a setup.
    static let resetFunds = generations * InheritanceID.slots
    static func fund(root: Data, _ number: Int) -> (address: String, key: Data, redeem: Data)? {
        place(number < resetFunds ? fundKey(root: root, place: number) : resetFundKey(root: root, generation: number - resetFunds))
    }
    /// A key behind its hash (KIP-22), with the script that spends it.
    static func place(_ key: Data) -> (address: String, key: Data, redeem: Data)? {
        guard let redeem = WaitingPeriod.publicKey(key).map({ Data([0x20]) + $0 + Data([0xac]) }),
              let address = KachatNamesService.p2shAddress(script: KachatNames.Codec.p2shScript(redeem)) else { return nil }
        return (address, key, redeem)
    }
    static func places(root: Data, _ item: Item) -> [(address: String, key: Data, redeem: Data)] { (0..<coins).compactMap { place(key(root: root, item, coin: $0)) } }
    private static func stream(root: Data, _ item: Item) -> [UInt8] { [UInt8](CovenantKeys.derive(root, "inherit:3:\(item.name):stream", length)) }
    private static func check(_ packed: Data) -> Data { Data(SHA256.hash(data: Data([version]) + packed)).prefix(length - PackedScript.count) }

    static func encode(_ script: Data, root: Data, _ item: Item) -> [UInt64]? {
        guard let packed = PackedScript.pack(script) else { return nil }
        let sealed = zip([UInt8](packed + check(packed)), stream(root: root, item)).map { $0 ^ $1 }
        return (0..<coins).map { coin -> UInt64 in
            let high = UInt64(sealed[3 * coin]) << 16
            let middle = UInt64(sealed[3 * coin + 1]) << 8
            let low = UInt64(sealed[3 * coin + 2])
            return base + (high | middle | low)
        }
    }

    static func decode(_ amounts: [UInt64], root: Data, _ item: Item) -> Data? { read(amounts.map { [$0] }, root: root, item) }

    static func isInRange(_ amount: UInt64) -> Bool { amount >= base && amount - base < 1 << 24 }

    /// The same from everything at each place, the likeliest first: the first of each, then the others a stranger's coin there hid, as
    /// Timed Vaults' are read (audit 2026-12-17 I1). At most 65,536 tries.
    static func read(_ places: [[UInt64]], root: Data, _ item: Item) -> Data? {
        let amounts = places.map { $0.filter(isInRange) }
        guard amounts.count == coins, amounts.allSatisfy({ !$0.isEmpty }) else { return nil }
        let pad = stream(root: root, item)
        var plain = [UInt8](repeating: 0, count: length)
        func put(_ index: Int, _ amount: UInt64) {
            let value = amount - base
            plain[3 * index] = UInt8(value >> 16 & 0xff) ^ pad[3 * index]
            plain[3 * index + 1] = UInt8(value >> 8 & 0xff) ^ pad[3 * index + 1]
            plain[3 * index + 2] = UInt8(value & 0xff) ^ pad[3 * index + 2]
        }
        func script() -> Data? {
            // what an address can be, before anything is hashed
            guard plain[0] <= 3 else { return nil }
            let packed = Data(plain[0..<PackedScript.count])
            return check(packed) == Data(plain[PackedScript.count...]) ? PackedScript.unpack(packed) : nil
        }
        for index in 0..<coins { put(index, amounts[index][0]) }
        if let found = script() { return found }
        let several = (0..<coins).filter { amounts[$0].count > 1 }
        guard !several.isEmpty else { return nil }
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
            if let found = script() { return found }
        }
        return nil
    }
}

/// What both backup contracts share: whoever takes a coin of theirs shows what the seal hides and signs with the backup key.
private enum BackupContract {
    static let tag = Data([0x43, 0x3e, 0x86, 0x98])
    static let start = Data(hexString: "7604433e869887637553798201209d7552798201209d7578825197009d75768201419d75")!

    static func take(_ coins: [UTXO], redeem: Data, seal: InheritanceSeal, backupKey: Data, to script: Data) throws -> KaspaRpcTransaction {
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: coins, redeem: redeem, lockingScript: KachatNames.Codec.p2shScript(redeem), arguments: seal.shownToBackup, tag: tag, sigOps: 1,
            lockTime: 0, sequence: 0, payload: Data(), privateKey: backupKey
        ) { $0 < total ? [(total - $0, script)] : nil }
    }
}

/// What tells the one it's left to (contracts/inheritance_beacon.sil; owner, 2026-12-16: on the Kaspa network itself, nothing
/// handed over): eight coins at an address made of the Trusted Address alone, so whoever has that address looks there on any
/// full node. Their amounts say the seal, three bytes each, from which the vaults' own addresses follow.
enum InheritanceBeacon {
    static let parts = 8
    static let base: UInt64 = 45_000_000
    /// Four coins a transaction: what keeps anyone from taking them one by one, and as many as the network lets one have.
    static let each = 4

    private static let check = Data(hexString: "76bfb9bf876976be0440a5ae02947600a2697604000000019f6952797804000000019354cd00537f7e537a757777")!
    static func redeem(_ trusted: Data) -> Data {
        var script = BackupContract.start + Data(hexString: "765379ac69")! + Data([UInt8(trusted.count + 2), 0, 0]) + trusted + Data(hexString: "827c75519600a06900")!
        for part in 0..<parts { script += Data([part == 0 ? 0x00 : UInt8(0x50 + part)]) + check }
        for part in 1..<each { script += Data([UInt8(0x50 + part)]) + Data(hexString: "76ba00ba8769765493ba54ba876975")! }
        return script + Data(hexString: "5379aa5579787e54797eaa0001187f5279876975757575757551676a68")!
    }
    static func address(_ trusted: Data) -> String? { KachatNamesService.p2shAddress(script: KachatNames.Codec.p2shScript(redeem(trusted))) }

    static func amounts(_ seal: Data) -> [UInt64] {
        let bytes = [UInt8](seal)
        return (0..<parts).map { part -> UInt64 in
            let low = UInt64(bytes[3 * part])
            let middle = UInt64(bytes[3 * part + 1]) << 8
            let high = UInt64(bytes[3 * part + 2]) << 16
            return base + (low | middle | high)
        }
    }
    /// The halves on an address: the four coins of one transaction, in order, and the twelve bytes they say.
    private static func halves(_ coins: [UTXO]) -> [(coins: [UTXO], bytes: Data)] {
        Dictionary(grouping: coins) { $0.outpoint.transactionId.lowercased() }.values.compactMap { group in
            let four = group.sorted { $0.outpoint.index < $1.outpoint.index }
            guard four.count == each, four.allSatisfy({ $0.amount >= base && $0.amount - base < 1 << 24 }) else { return nil }
            let bytes = four.flatMap { coin -> [UInt8] in
                let value = coin.amount - base
                return [UInt8(value & 0xff), UInt8(value >> 8 & 0xff), UInt8(value >> 16 & 0xff)]
            }
            return (four, Data(bytes))
        }
        .sorted { $0.coins[0].blockDaaScore < $1.coins[0].blockDaaScore }
    }
    /// Every seal they could say: two transactions each, and whose belong together isn't known until a vault is found with it.
    /// The two of one go out one after the other, so those that landed closest come first (audit 2026-12-16 S6): anyone can leave
    /// coins there, at two Kaspa a try. With more than 64, only the ones near each other are put together.
    static func seals(_ coins: [UTXO]) -> [Data] {
        let some = halves(coins)
        let reach = some.count > 64 ? 8 : some.count
        var pairs: [(apart: UInt64, seal: Data)] = []
        for (i, first) in some.enumerated() {
            for j in max(0, i - reach)..<min(some.count, i + reach + 1) where j != i {
                let (a, b) = (first.coins[0].blockDaaScore, some[j].coins[0].blockDaaScore)
                pairs.append((a > b ? a - b : b - a, first.bytes + some[j].bytes))
            }
        }
        return pairs.sorted { $0.apart < $1.apart }.prefix(4_096).map(\.seal)
    }
    /// The eight that say this one, in order; nil when they aren't all there.
    static func own(_ coins: [UTXO], seal: Data) -> [UTXO]? {
        let some = halves(coins)
        guard let first = some.first(where: { $0.bytes == Data(seal.prefix(12)) }), let second = some.first(where: { $0.bytes == Data(seal.suffix(12)) && $0.coins[0].outpoint.transactionId != first.coins[0].outpoint.transactionId }) else { return nil }
        return first.coins + second.coins
    }
    /// Which of its two transactions aren't there (0 and 1).
    static func missing(_ coins: [UTXO], seal: Data) -> [Int] {
        let there = Set(halves(coins).map(\.bytes))
        return [Data(seal.prefix(12)), Data(seal.suffix(12))].enumerated().filter { !there.contains($0.element) }.map(\.offset)
    }
    static func take(_ coins: [UTXO], trusted: Data, seal: InheritanceSeal, backupKey: Data, to script: Data) throws -> KaspaRpcTransaction {
        try BackupContract.take(coins, redeem: redeem(trusted), seal: seal, backupKey: backupKey, to: script)
    }
}

/// One small coin a vault (contracts/inheritance_marker.sil), at an address made of its seal: its amount says which vault it is.
/// The owner finds it from the words, the one it's left to from the seal.
enum InheritanceMarker {
    static let base: UInt64 = 20_000_000

    /// `slot`: always 0 now that every vault has a seal of its own.
    static func redeem(_ seal: Data, slot: Int = 0) -> Data {
        BackupContract.start + Data([1, UInt8(0x20 + slot)]) + Data(hexString: "827c75519600a069765379ac695279aa5479787e53797eaa0001187f18")! + seal
            + Data(hexString: "8769757575757551676a68")!
    }
    static func address(_ seal: Data) -> String? { KachatNamesService.p2shAddress(script: KachatNames.Codec.p2shScript(redeem(seal))) }
    static func amount(_ id: InheritanceID) -> UInt64 { base + UInt64(id.low) }
    static func id(amount: UInt64, generation: Int, slot: Int, network: NetworkType = AppSettings.activeNetwork) -> InheritanceID? {
        guard amount >= base, amount - base < 1 << 24 else { return nil }
        let id = InheritanceID(generation: generation, slot: slot, low: Int(amount - base))
        return id.isValid(on: network) ? id : nil
    }
    /// The vaults its coins say, the oldest first: anyone can send one there, so a few.
    static func ids(_ coins: [UTXO], generation: Int, slot: Int, most: Int = 6, network: NetworkType = AppSettings.activeNetwork) -> [InheritanceID] {
        var seen = Set<InheritanceID>()
        return Array(coins.sorted { $0.blockDaaScore < $1.blockDaaScore }.compactMap { id(amount: $0.amount, generation: generation, slot: slot, network: network) }
            .filter { seen.insert($0).inserted }.prefix(most))
    }
    static func take(_ coins: [UTXO], seal: InheritanceSeal, backupKey: Data, to script: Data) throws -> KaspaRpcTransaction {
        try BackupContract.take(coins, redeem: redeem(seal.bytes), seal: seal, backupKey: backupKey, to: script)
    }
}
