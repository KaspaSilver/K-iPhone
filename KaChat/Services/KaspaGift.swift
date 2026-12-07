import Combine
import CryptoKit
import Foundation
import P256K
import UIKit

// Kaspa Gift (owner, 2026-12-04): Kaspa set aside behind a link, shown as a QR code too. The first to open it gets
// it, in K already or not yet; not opened by the day the giver picked, it goes back to them. The network holds both
// rules (contracts/kaspa_gift.sil) and nothing else has a part in it: no indexer, no server. MESSAGING.md, "Kaspa Gifts".

/// The contract: its script, its address, and the two ways to spend it.
struct KaspaGift: Equatable {
    /// X-only keys: the link's one-time one, and the giver's chatting address.
    let recipient: Data
    let sender: Data
    /// Milliseconds since 1970: from then on the sender can take it back.
    let expiresAt: UInt64

    /// How long someone has to open one: what's offered, a week unless another is picked, and the most.
    static let lifetimes: [TimeInterval] = [300, 900, 1800, 3600, 86_400, 3 * 86_400, 7 * 86_400, 30 * 86_400]
    static let usualLifetime: TimeInterval = 7 * 86_400
    static let longest: TimeInterval = 365 * 86_400
    static let shortest: TimeInterval = 300
    /// Enough to be worth opening after the network fee.
    static let minimumSompi: UInt64 = 20_000_000
    /// What Max leaves on the Chatting Address for the note that brings a gift back from the words, as one coin a
    /// transaction can carry.
    static let messageReserveSompi: UInt64 = 20_000_000

    enum Entry {
        /// Whoever has the link opens it, any time.
        case open
        /// The giver takes it back, once it has expired.
        case takeBack

        /// silverc's dispatch tags: the first four bytes the script looks at.
        fileprivate var tag: Data { Data(self == .open ? [0x24, 0x26, 0xad, 0x45] : [0x5e, 0x85, 0x49, 0x3e]) }
    }

    /// Nil for a time the script can't hold in six bytes.
    init?(recipient: Data, sender: Data, expiresAt: UInt64) {
        guard recipient.count == 32, sender.count == 32, recipient != sender, expiresAt >= 1 << 40, expiresAt < 1 << 47 else { return nil }
        self.recipient = recipient
        self.sender = sender
        self.expiresAt = expiresAt
    }

    /// The chatting address of whoever gave it.
    var senderAddress: String { KaspaAddress(hrp: KachatNamesService.addressPrefix, type: .pubKey, payload: sender).address }

    /// What silverc makes of contracts/kaspa_gift.sil, with these three values in it (checked by `KaspaGiftSelfTest`).
    var redeem: Data {
        var script = Data([0x76, 0x04]) + Entry.open.tag + Data([0x87, 0x63, 0x75, 0x76, 0x82, 0x01, 0x41, 0x9d, 0x75, 0x76, 0x20])
        script += recipient
        script += Data([0xac, 0x69, 0x75, 0x51, 0x67, 0x76, 0x04]) + Entry.takeBack.tag + Data([0x87, 0x63, 0x75, 0x76, 0x82, 0x01, 0x41, 0x9d, 0x75, 0x06])
        script += (0..<6).map { UInt8(truncatingIfNeeded: expiresAt >> (8 * $0)) }
        script += Data([0x76, 0x05, 0x00, 0x88, 0x52, 0x6a, 0x74, 0xa2, 0x69, 0xb0, 0x76, 0x20])
        script += sender
        script += Data([0xac, 0x69, 0x75, 0x51, 0x67, 0x6a, 0x68, 0x68])
        return script
    }

    /// The gift a script is, or nil: the three values read out of it must make the same script again.
    init?(redeem: Data) {
        let bytes = [UInt8](redeem)
        guard bytes.count == 128,
              let gift = KaspaGift(recipient: Data(bytes[17..<49]), sender: Data(bytes[88..<120]),
                                   expiresAt: (0..<6).reduce(UInt64(0)) { $0 | UInt64(bytes[70 + $1]) << (8 * UInt64($1)) }),
              gift.redeem == Data(bytes) else { return nil }
        self = gift
    }

    /// Which way a spend with this tag went; nil for neither.
    static func entry(tag: Data) -> Entry? { [.open, .takeBack].first { $0.tag == tag } }

    var lockingScript: Data { KachatNames.Codec.p2shScript(redeem) }
    var address: String? { KachatNamesService.p2shAddress(script: lockingScript) }

    /// Which way a transaction spent the gift at `address`: its signature script is the signature, then the tag.
    static func entry(of transaction: KaspaFullTransactionResponse, at address: String) -> Entry? {
        for input in transaction.inputs ?? [] where input.previousOutpointAddress?.lowercased() == address {
            let tag = (input.signatureScript ?? "").lowercased().dropFirst(132)
            if tag.hasPrefix("04" + Entry.open.tag.hexString) { return .open }
            if tag.hasPrefix("04" + Entry.takeBack.tag.hexString) { return .takeBack }
        }
        return nil
    }

    /// Everything on the gift's address, to one of the spender's own.
    func spend(_ entry: Entry, coins: [UTXO], to address: String, privateKey: Data) throws -> KaspaRpcTransaction {
        try KasiaTransactionBuilder.buildContractSpend(
            coins: coins, redeem: redeem, lockingScript: lockingScript, tag: entry.tag, sigOps: 2,
            // the script asks for a lock time of at least `expiresAt`; the network takes it once its own clock is past it
            lockTime: entry == .takeBack ? expiresAt : 0, to: address, privateKey: privateKey
        )
    }
}

/// What opens a gift: a one-time key made for the link stands in the contract where a person's would, and the link
/// carries what makes it. It's after the `#`, which a browser never sends, so the site can't see it.
/// Whoever has the link can open the gift, once.
struct KaspaGiftLink: Equatable, Identifiable {
    let secret: Data
    let sender: Data
    let expiresAt: UInt64
    let claimKey: Data
    let gift: KaspaGift

    var id: Data { secret }

    init?(secret: Data, sender: Data, expiresAt: UInt64) {
        guard secret.count == 16 else { return nil }
        let key = CovenantKeys.derive(secret, "kachat-gift-claim-v1", 32)
        guard let claim = try? P256K.Schnorr.PrivateKey(dataRepresentation: key),
              let gift = KaspaGift(recipient: Data(claim.xonly.bytes), sender: sender, expiresAt: expiresAt) else { return nil }
        self.secret = secret
        self.sender = sender
        self.expiresAt = expiresAt
        self.claimKey = key
        self.gift = gift
    }

    /// One's own: worked out from the words, so they bring every link back, and nothing on chain leads to it. `sender` is
    /// the chatting address's key, which takes it back.
    init?(root: Data, sender: Data, expiresAt: UInt64) {
        self.init(secret: CovenantKeys.derive(root, Self.secretName(expiresAt), 16), sender: sender, expiresAt: expiresAt)
    }

    /// Testnet's are its own (audit 2026-12-05 M1): nothing else in a gift's script names the network, so a testnet link
    /// opened the mainnet gift that ended in the same slot. Mainnet's never change: the words find what was given.
    static func secretName(_ expiresAt: UInt64, testnet: Bool = KachatNamesService.addressPrefix != "kaspa") -> String {
        testnet ? "gift-testnet:\(expiresAt)" : "gift:\(expiresAt)"
    }

    // MARK: The link: version (the network), secret, sender, expiry, in URL-safe base64

    private static var version: UInt8 { KachatNamesService.addressPrefix == "kaspa" ? 1 : 2 }

    var url: URL? {
        let bytes = Data([Self.version]) + secret + sender + Data((0..<6).map { UInt8(truncatingIfNeeded: expiresAt >> (8 * $0)) })
        let code = bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return URL(string: "https://\(KaChatInternalLink.universalLinkHost)/gift/open#\(code)")
    }

    /// What's after the `#`.
    init?(code: String) {
        var text = code.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        guard code.count < 100, let bytes = Data(base64Encoded: text).map({ [UInt8]($0) }), bytes.count == 55, bytes[0] == Self.version else { return nil }
        let expiresAt = (0..<6).reduce(UInt64(0)) { $0 | UInt64(bytes[49 + $1]) << (8 * UInt64($1)) }
        self.init(secret: Data(bytes[1..<17]), sender: Data(bytes[17..<49]), expiresAt: expiresAt)
    }

    /// Whether a text has one in it: its secret is never shown in a list, a quote or a banner.
    /// Any case (K Android's audit): `KaChatInternalLink.parse` reads the scheme, host and path in
    /// any case, and takes a gift only where its link holds this exact path (`giftLink`), so a
    /// hand-edited `/GIFT/Open#` that opens a gift is hidden here too.
    static func isIn(_ text: String) -> Bool {
        text.contains("#") && text.range(of: "/gift/open#", options: .caseInsensitive) != nil
    }

    /// The line those show instead.
    static func preview(of text: String, sentYou: Bool = false) -> String? {
        guard isIn(text) else { return nil }
        if InviteLink.isIn(text) { return "💌 " + AppLocalization.string(sentYou ? "Sent you an invite" : "Invite to K") }
        return "🎁 " + AppLocalization.string(sentYou ? "Sent you a Kaspa gift" : "Kaspa gift")
    }
}

/// The note to oneself that brings a gift back on another phone, or after the words are typed in: sent to one's own
/// address, never shown.
struct KaspaGiftNote: Codable, Equatable {
    static let kind = "kaspa_gift_link"
    var type: String = Self.kind
    let address: String
    let amountSompi: UInt64
    let expiresAt: UInt64
    let txId: String

    /// Every message asks: most text is ruled out by its first character.
    static func parse(_ text: String) -> KaspaGiftNote? {
        guard text.utf8.first == UInt8(ascii: "{"), text.utf8.count < 600, text.contains("\"kaspa_gift_link\""),
              let note = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)), note.type == kind else { return nil }
        return note
    }

    var text: String? { (try? JSONEncoder().encode(self)).flatMap { String(data: $0, encoding: .utf8) } }
}

/// A gift on its way to a send: its link and the address it goes to.
struct KaspaGiftDraft {
    let link: KaspaGiftLink
    let address: String

    @MainActor
    init?(until expiry: Date, excluding skipped: Set<UInt64> = []) {
        guard let root = CovenantKeys.root(), let sender = KaspaGiftManager.ownKey,
              let expires = KaspaGiftManager.shared.freeExpiry(from: expiry, excluding: skipped),
              let link = KaspaGiftLink(root: root, sender: sender, expiresAt: expires), let address = link.gift.address else { return nil }
        self.link = link
        self.address = address
    }
}

/// The moments a gift can end on, so the words alone find one (audit 2026-12-04 M1): a quarter of an hour (owner,
/// 2026-12-04: 12:15 is 12:15; whole hours before), and one of a few milliseconds in it, so gifts for the same quarter
/// have addresses of their own. One for a day at most can end on any minute: there are too many of those to look through
/// for all time, so the words look at the ones around now (`minutesBack`). Add to them; never drop one.
enum KaspaGiftSlots {
    static let hour: UInt64 = 3_600_000
    static let quarter: UInt64 = 900_000
    static let minute: UInt64 = 60_000
    /// A gift given for no longer than this ends on the minute.
    static let shortGift: TimeInterval = 86_400 + 300
    /// How far back, and ahead, the words look at every minute.
    static let minutesBack: TimeInterval = 30 * 86_400
    static let minutesAhead: TimeInterval = 2 * 86_400

    /// Four on the hour, as it was when there was nothing else; two on the other quarters, so there's less to look through.
    static func count(at moment: UInt64) -> UInt64 { moment % hour == 0 ? 4 : moment % quarter == 0 ? 2 : 1 }

    /// The first quarter at or after a moment.
    static func quarter(from date: Date) -> UInt64 { moment(from: date, step: quarter) }

    static func moment(from date: Date, step: UInt64) -> UInt64 {
        (UInt64(max(0, date.timeIntervalSince1970) * 1000) + step - 1) / step * step
    }
    /// The first hour a gift could end in: 2026-12-04, 00:00 UTC.
    static let first: UInt64 = 1_796_342_400_000

    /// Every address one's own links could have, with the day each ends on.
    static func addresses(root: Data, sender: Data, from start: UInt64, to end: UInt64, now: Date = Date()) -> [String: UInt64] {
        var found: [String: UInt64] = [:]
        func look(from start: UInt64, to end: UInt64, step: UInt64, skipping: UInt64? = nil) {
            var at = start
            while at <= end, !Task.isCancelled {
                if skipping.map({ at % $0 != 0 }) ?? true {
                    for slot in 0..<count(at: at) {
                        if let address = KaspaGiftLink(root: root, sender: sender, expiresAt: at + slot)?.gift.address { found[address] = at + slot }
                    }
                }
                at += step
            }
        }
        look(from: start, to: end, step: quarter)
        look(from: max(start, moment(from: now.addingTimeInterval(-minutesBack), step: minute)),
             to: min(end, moment(from: now.addingTimeInterval(minutesAhead), step: minute)), step: minute, skipping: quarter)
        return found
    }
}

@MainActor
final class KaspaGiftManager: ObservableObject {
    static let shared = KaspaGiftManager()

    enum State: Equatable {
        /// Not looked at yet, or the network couldn't be asked.
        case unknown
        /// The Kaspa isn't on its address (yet).
        case empty
        case waiting(UInt64)
        /// What was in it, when known.
        case opened(UInt64?)
        case returned(UInt64?)

        var isOver: Bool {
            switch self {
            case .opened, .returned: return true
            case .unknown, .empty, .waiting: return false
            }
        }
    }

    /// A gift this person gave, kept from before its Kaspa moves, and for good after that: Wallet's Gifts lists them.
    struct Given: Codable, Equatable, Identifiable {
        let address: String
        let expiresAt: UInt64
        var amountSompi: UInt64
        var txId: String?
        var createdAt = Date()
        /// The note that brings it back from the words is on chain.
        var isNoted = false
        var checks = 0
        /// The send gave no answer: it may be there.
        var isUnsure = false
        var id: String { address }
    }

    /// Remembered: screens ask as they're drawn.
    private var links: [UInt64: KaspaGiftLink] = [:]
    private var linksOwner: String?

    /// The chatting address's key, as the scripts have it.
    static var ownKey: Data? {
        WalletManager.shared.currentWallet.flatMap { KaspaAddress(address: $0.publicAddress.lowercased()) }
            .flatMap { $0.type == .pubKey && $0.payload.count == 32 ? $0.payload : nil }
    }

    func ownLink(expiresAt: UInt64) -> KaspaGiftLink? {
        let owner = WalletManager.shared.currentWallet?.publicAddress
        if owner != linksOwner {
            links = [:]
            linksOwner = owner
        }
        if let known = links[expiresAt] { return known }
        guard let root = CovenantKeys.root(), let sender = Self.ownKey else { return nil }
        var made = KaspaGiftLink(root: root, sender: sender, expiresAt: expiresAt)
        // a testnet one given before testnet's links had their own (audit 2026-12-05 M1)
        if let item = given.first(where: { $0.expiresAt == expiresAt }), item.address != made?.gift.address,
           let older = KaspaGiftLink(secret: CovenantKeys.derive(root, KaspaGiftLink.secretName(expiresAt, testnet: false), 16), sender: sender, expiresAt: expiresAt),
           older.gift.address == item.address {
            made = older
        }
        // one given by a test build before 2026-12-04, when links came from the chatting key
        if let item = given.first(where: { $0.expiresAt == expiresAt }), item.address != made?.gift.address, let key = WalletManager.shared.getPrivateKey() {
            let old = KaspaGiftLink(secret: CovenantKeys.derive(key, "kachat-gift-link-v1:\(expiresAt)", 16), sender: sender, expiresAt: expiresAt)
            if old?.gift.address == item.address { made = old }
        }
        links[expiresAt] = made
        return made
    }

    /// What Wallet's Gifts lists, the newest first: not one whose Kaspa never left.
    var sent: [Given] {
        given.filter { item in
            if item.txId != nil || item.isUnsure { return true }
            if case .waiting = state(of: item.address) { return true }
            return false
        }.sorted { $0.createdAt > $1.createdAt }
    }

    /// Given and sent, not yet opened or back: the push service watches these (`GiftLinkWatch`).
    /// Given and sent, not over; newest first (the push registration keeps the newest 100, audit 2026-12-05-2 L10).
    var waitingAddresses: [String] {
        load()
        return given.filter { ($0.txId != nil || $0.isUnsure) && over[$0.address] == nil }
            .sorted { $0.createdAt > $1.createdAt }
            .map { $0.address.lowercased() }
    }

    /// Still on their addresses, waiting to be opened or to come back.
    var lockedSompi: UInt64 {
        sent.reduce(0) { sum, item in
            switch state(of: item.address) {
            case .waiting(let sompi): return sum.addingSaturated(sompi)
            case .unknown, .empty: return sum.addingSaturated(item.amountSompi)
            case .opened, .returned: return sum
            }
        }
    }

    @Published private(set) var states: [String: State] = [:]
    /// Addresses being opened or taken back.
    @Published private(set) var busy: Set<String> = []

    private var account: String?
    @Published private(set) var given: [Given] = [] {
        // histories and the Explorer call a send to one by its name
        didSet { OwnCovenants.setGifts(Set(given.map { $0.address.lowercased() })) }
    }
    /// What became of gifts that are over, by address: "opened:500000000" or "returned:500000000".
    private var over: [String: String] = [:]
    /// What this phone has just sent, until the chain shows it: the coins stay listed a few seconds, and someone
    /// opening one at the very moment it goes back settles who got it.
    /// Gifts whose Kaspa was seen gone before the history showed the spend, followed once (`refresh`).
    private var followedGone = Set<String>()
    private var justSent: [String: (state: State, at: Date)] = [:]
    private var runningFor: String?
    /// Until the next gift ends, while K is open.
    private var wake: Task<Void, Never>?
    /// Opened by this account, on this phone: whose a spent link was, when it's tapped again.
    private(set) var openedHere: Set<String> = []

    static func givenKey(_ wallet: String) -> String { "kachat_gifts_given_\(wallet.lowercased())" }
    static func openedKey(_ wallet: String) -> String { "kachat_gifts_opened_\(wallet.lowercased())" }
    static func overKey(_ wallet: String) -> String { "kachat_gifts_over_\(wallet.lowercased())" }
    static func lookedKey(_ wallet: String) -> String { "kachat_gifts_looked_\(wallet.lowercased())" }

    /// The account left, or was deleted: nothing of it stays to be written back.
    func reset() {
        account = nil
        wake?.cancel()
        wake = nil
        links = [:]
        linksOwner = nil
        states = [:]
        busy = []
        justSent = [:]
        given = []
        openedHere = []
        over = [:]
    }

    /// The first free slot at or after a moment.
    func freeExpiry(from date: Date, excluding skipped: Set<UInt64> = []) -> UInt64? {
        load()
        let step = date.timeIntervalSinceNow <= KaspaGiftSlots.shortGift ? KaspaGiftSlots.minute : KaspaGiftSlots.quarter
        var at = KaspaGiftSlots.moment(from: date, step: step)
        let taken = Set(given.map(\.expiresAt)).union(skipped)
        for _ in 0..<200 {
            // any of them: another phone may be giving one for the same moment
            if let free = (0..<KaspaGiftSlots.count(at: at)).map({ at + $0 }).filter({ !taken.contains($0) }).randomElement() { return free }
            at += step
        }
        return nil
    }

    /// Once per account on this phone: gifts still waiting that only the words know of. Notes bring them back too, with the
    /// ones that are over, but a note needs Kaspa on the Chatting Address.
    private func discover() async {
        guard let owner = account, !UserDefaults.standard.bool(forKey: Self.lookedKey(owner)),
              let root = CovenantKeys.root(), let sender = Self.ownKey else { return }
        let end = UInt64(Date().addingTimeInterval(KaspaGift.longest + 2 * 86_400).timeIntervalSince1970 * 1000)
        let all = await Task.detached(priority: .utility) { KaspaGiftSlots.addresses(root: root, sender: sender, from: KaspaGiftSlots.first, to: end) }.value
        let addresses = Array(all.keys)
        for start in stride(from: 0, to: addresses.count, by: 1_000) {
            guard owner == account,
                  let coins = try? await NodePoolService.shared.getUtxosByAddresses(Array(addresses[start..<min(start + 1_000, addresses.count)]), allowRestFallback: false),
                  owner == account else { return }
            for (address, found) in Dictionary(grouping: coins.filter({ $0.covenantId == nil && $0.amount >= 1_000_000 }), by: { $0.address.lowercased() }) {
                guard let expiresAt = all[address], let coin = found.max(by: { $0.amount < $1.amount }), !given.contains(where: { $0.address == address }) else { continue }
                given.append(Given(address: address, expiresAt: expiresAt, amountSompi: found.reduce(UInt64(0)) { $0.addingSaturated($1.amount) },
                                   txId: coin.outpoint.transactionId.lowercased()))
                save()
            }
        }
        UserDefaults.standard.set(true, forKey: Self.lookedKey(owner))
    }

    /// This account's own, read again after a switch.
    func load() {
        let current = WalletManager.shared.currentWallet?.publicAddress
        guard current != account else { return }
        account = current
        states = [:]
        busy = []
        justSent = [:]
        given = current.flatMap { UserDefaults.standard.data(forKey: Self.givenKey($0)) }.flatMap { try? JSONDecoder().decode([Given].self, from: $0) } ?? []
        openedHere = Set(current.flatMap { UserDefaults.standard.stringArray(forKey: Self.openedKey($0)) } ?? [])
        over = current.flatMap { UserDefaults.standard.dictionary(forKey: Self.overKey($0)) as? [String: String] } ?? [:]
    }

    private func save() {
        guard let account else { return }
        if let data = try? JSONEncoder().encode(given) { UserDefaults.standard.set(data, forKey: Self.givenKey(account)) }
        UserDefaults.standard.set(over, forKey: Self.overKey(account))
        GiftLinkWatch.changed()
    }

    private func recentlySent(_ address: String) -> State? {
        justSent[address].flatMap { Date().timeIntervalSince($0.at) < 90 ? $0.state : nil }
    }

    private func settle(_ address: String, _ state: State) {
        states[address] = state
        switch state {
        case .opened(let sompi): over[address] = "opened:\(sompi ?? 0)"
        case .returned(let sompi): over[address] = "returned:\(sompi ?? 0)"
        case .unknown, .empty, .waiting: return
        }
        save()
    }

    private func update(_ address: String, _ change: (inout Given) -> Void) {
        guard let at = given.firstIndex(where: { $0.address == address }) else { return }
        change(&given[at])
        save()
    }

    // MARK: Giving

    /// Right before the Kaspa leaves: whatever happens next, K knows where it went.
    func willSend(_ draft: KaspaGiftDraft, amountSompi: UInt64) {
        load()
        given.removeAll { $0.address == draft.address }
        given.append(Given(address: draft.address, expiresAt: draft.link.expiresAt, amountSompi: amountSompi))
        save()
    }

    /// It's on its way: the note goes after it.
    func didSend(_ draft: KaspaGiftDraft, txId: String) {
        load()
        update(draft.address) { $0.txId = txId.lowercased() }
        lookSoon()
    }

    /// A send whose answer was lost: its address says whether it went.
    func didLose(_ draft: KaspaGiftDraft) {
        load()
        update(draft.address) { $0.isUnsure = true }
        lookSoon()
    }

    /// Once, to one's own address. It waits for Kaspa on the Chatting Address: the gift doesn't need it to be opened.
    private func sendNote(_ address: String) async {
        guard let owner = account, let item = given.first(where: { $0.address == address }), !item.isNoted, let txId = item.txId,
              let text = KaspaGiftNote(address: item.address, amountSompi: item.amountSompi, expiresAt: item.expiresAt, txId: txId).text else { return }
        let own = ContactsManager.shared.getContact(byAddress: owner) ?? Contact(address: owner)
        do {
            _ = try await ChatService.shared.enqueueOutgoingTxOperation {
                try await ChatService.shared.sendEnvelopeInternal(to: own, payload: text, owner: owner)
            }
            guard owner == account else { return }
            update(address) { $0.isNoted = true }
        } catch {
            AppLog.log("[Gift] its note didn't go: %@", error.localizedDescription)
        }
    }

    /// One of ours read back on another phone, or after typing the words in: it can come back from here too.
    func noteOwn(_ note: KaspaGiftNote, at date: Date) {
        load()
        guard account != nil, !given.contains(where: { $0.address == note.address }),
              ownLink(expiresAt: note.expiresAt)?.gift.address == note.address else { return }
        given.append(Given(address: note.address, expiresAt: note.expiresAt, amountSompi: note.amountSompi, txId: note.txId, createdAt: date, isNoted: true))
        save()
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

    /// Asks the network.
    @discardableResult
    func refresh(_ gift: KaspaGift) async -> State {
        load()
        guard let address = gift.address, let owner = account else { return .unknown }
        let known = state(of: address)
        guard over[address] == nil else { return known }
        guard let coins = try? await Self.coins(at: address), owner == account else { return known }
        if let sent = recentlySent(address), !coins.isEmpty { return sent }
        // a speck sent to a gift that was opened isn't the gift waiting again (audit 2026-12-05 L2): less than it was, or
        // than a gift's least, the history says
        let held = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        let least = given.first(where: { $0.address == address }).map { $0.amountSompi / 2 } ?? 10_000_000
        if !coins.isEmpty, held >= least {
            let sompi = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            states[address] = .waiting(sompi)
            return .waiting(sompi)
        }
        // nothing there: not landed yet, or already spent, by one of the two
        let history = await ChatService.shared.fetchFullTransactionsResult(for: address, pageSize: 50, maxTransactions: 1_000)
        guard owner == account, history.complete else { return known }
        let spends = history.transactions.filter { tx in tx.isAccepted != false && (tx.inputs ?? []).contains { $0.previousOutpointAddress?.lowercased() == address } }
        // the one that took the most: specks can be sent to its address, and opened, after it
        func taken(_ tx: KaspaFullTransactionResponse) -> UInt64 {
            (tx.inputs ?? []).filter { $0.previousOutpointAddress?.lowercased() == address }.reduce(UInt64(0)) { $0.addingSaturated($1.previousOutpointAmount ?? 0) }
        }
        if let spend = spends.max(by: { taken($0) < taken($1) }), let entry = KaspaGift.entry(of: spend, at: address) {
            let sompi = taken(spend)
            // one's own link opened by oneself is a gift taken back early
            // its largest output, never any: whoever opens it picks the outputs, and a speck sent to the giver read as
            // "returned" (Desktop's audit 2026-12-07 L8)
            let wentHome = entry == .takeBack
                || spend.outputs.max(by: { $0.amount < $1.amount })?.scriptPublicKeyAddress?.lowercased() == gift.senderAddress
            // two people can open one at the same moment: whose it is, the chain says (audit 2026-12-04 M7)
            let isOurs = !wentHome && spend.outputs.contains { $0.scriptPublicKeyAddress?.lowercased() == owner.lowercased() }
            if isOurs != openedHere.contains(address) {
                if isOurs { openedHere.insert(address) } else { openedHere.remove(address) }
                UserDefaults.standard.set(Array(openedHere.suffix(200)), forKey: Self.openedKey(owner))
            }
            if entry == .takeBack, given.contains(where: { $0.address == address }) {
                let at = spend.blockTime.map(Double.init) ?? Date().timeIntervalSince1970 * 1000
                // its time ran out and it came home (owner, 2026-12-05): in the bell, and as a notification while it's news,
                // unless its push (`gift_opened`, worded by the extension) already said so
                let title = AppLocalization.string("Your gift has returned")
                let body = String(format: AppLocalization.string("Nobody opened your gift link, so %@ is yours again."),
                                  locale: AppLocalization.locale, "\(KaspaUnit.plain(sompi)) \(KaspaUnit.symbol)")
                if Date().timeIntervalSince1970 * 1000 - at < 86_400_000 {
                    GlobalNotificationCenter.shared.record(id: "gift-back-\(address)", source: .wallet, title: title, body: body,
                                                           timestamp: Int64(at), targetId: GiftLinkWatch.bellTarget)
                }
                if InAppBanner.isRecent(blockTimeMs: Int64(at)) {
                    GiftLinkWatch.banner(txId: spend.transactionId, title: title, body: body, thread: "gifts")
                }
            }
            // someone else opened one this account gave (owner, 2026-12-05): who, in the bell and as a banner, unless its
            // push (`gift_opened`) already said so
            // (once: a gift already over never gets here)
            if !wentHome, !isOurs, given.contains(where: { $0.address == address }) {
                let at = spend.blockTime.map(Double.init) ?? Date().timeIntervalSince1970 * 1000
                let opener = spend.outputs.filter { $0.scriptPublicKeyAddress?.lowercased() != address }.max { $0.amount < $1.amount }?.scriptPublicKeyAddress
                Task { await GiftLinkWatch.announceOpened(kind: "gift", txId: spend.transactionId, opener: opener, sompi: sompi, atMs: at, owner: owner) }
            }
            settle(address, wentHome ? .returned(sompi) : .opened(sompi))
        } else {
            // its Kaspa left, and the history doesn't say how yet: read again over the next minutes, once per gift
            // (a funded one: `known` is nothing yet right after K opens)
            if coins.isEmpty, given.contains(where: { $0.address == address && $0.txId != nil }),
               followedGone.insert(address).inserted {
                GiftLinkWatch.followOpened(restart: false)
            }
            if recentlySent(address) == nil, known == .unknown { states[address] = .empty }
        }
        return state(of: address)
    }

    /// What's on a gift's address, without specks anyone can send there to get in the way; the largest first, as
    /// many as one transaction carries easily.
    private static func coins(at address: String) async throws -> [UTXO] {
        Array(try await NodePoolService.shared.getUtxosByAddresses([address])
            .filter { $0.amount >= 1_000_000 && $0.covenantId == nil }
            .sorted { $0.amount > $1.amount }
            .prefix(20))
    }

    // MARK: Opening, and taking back

    enum Failure: LocalizedError {
        case gone
        case signedOut

        var errorDescription: String? {
            switch self {
            case .gone: return AppLocalization.string("This gift isn't there any more. It may have been opened or gone back.")
            case .signedOut: return AppLocalization.string("Sign in again to do this.")
            }
        }
    }

    /// Its Kaspa to the Chatting Address, with the link's key. The network fee comes out of it, so an empty wallet can
    /// open one. For the one who made it, that's taking it back before its day.
    func open(_ link: KaspaGiftLink) async throws { try await spend(link.gift, .open, key: link.claimKey) }

    /// The spend's transaction id once it's out; nil when there was nothing to do.
    @discardableResult
    private func spend(_ gift: KaspaGift, _ entry: KaspaGift.Entry, key linkKey: Data? = nil) async throws -> String? {
        load()
        guard let address = gift.address, let owner = account, let key = linkKey ?? WalletManager.shared.getPrivateKey() else { throw Failure.signedOut }
        guard busy.insert(address).inserted else { return nil }
        defer { busy.remove(address) }
        let coins = try await Self.coins(at: address)
        guard owner == account else { throw Failure.signedOut }
        guard !coins.isEmpty else {
            await refresh(gift)
            throw Failure.gone
        }
        let transaction = try gift.spend(entry, coins: coins, to: owner, privateKey: key)
        let txId = KasiaTransactionBuilder.computeTransactionId(transaction)
        // known before the network says so: never "Received Kaspa" of its own
        AddressActivityNotifier.shared.markOwnTransaction(txId)
        // one's own gift taken back by hand: its push (`gift_opened`) isn't news, and isn't "Nobody opened your gift
        // link" either (audit 2026-12-06 M11)
        if entry == .open, gift.senderAddress == owner { GiftLinkWatch.noteTakenBack(txId) }
        do {
            _ = try await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false)
        } catch {
            // an answer that was lost is thrown too: the gift's address says what happened, and a second try spends
            // the same coins
            guard ChatService.shared.acceptedTransactionId(from: error) != nil else { throw error }
        }
        guard owner == account else { return txId }
        let sompi = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        let state: State = entry == .open && gift.senderAddress != owner ? .opened(sompi) : .returned(sompi)
        justSent[address] = (state, Date())
        if case .opened = state {
            openedHere.insert(address)
            UserDefaults.standard.set(Array(openedHere.suffix(200)), forKey: Self.openedKey(owner))
            // whoever gave it joins Chats, with the gift in it, so a thank-you is one tap away (owner, 2026-12-07); the
            // giver is in the gift's own script
            GiftRequestChat.postNote(id: txId, with: gift.senderAddress,
                                     text: String(format: AppLocalization.string("Sent you a gift: %@"), locale: AppLocalization.locale,
                                                  "\(KaspaUnit.plain(sompi)) \(KaspaUnit.symbol)"),
                                     icon: "gift.fill", at: Date(), accepted: true)
        }
        states[address] = state
        NotificationCenter.default.post(name: .ownAddressActivity, object: nil)
        // what the chain says of it, once it's there
        Task {
            try? await Task.sleep(nanoseconds: 95_000_000_000)
            guard owner == self.account else { return }
            await self.refresh(gift)
        }
        return txId
    }

    /// On opening K and coming back to it: notes still owed, sends whose outcome was lost, what became of the ones out
    /// there, and gifts nobody opened, which come home by themselves.
    func run() async {
        load()
        guard let owner = account, runningFor != owner else { return }
        runningFor = owner
        defer { if runningFor == owner { runningFor = nil } }
        GiftRequestChat.redateEpochNotes()
        await discover()
        guard owner == account else { return }
        for item in given {
            guard owner == account else { return }
            guard over[item.address] == nil, let gift = ownLink(expiresAt: item.expiresAt)?.gift, gift.address == item.address else { continue }
            if item.txId == nil { await findLost(item) }
            await sendNote(item.address)
            guard owner == account, given.contains(where: { $0.address == item.address }) else { continue }
            let state = await refresh(gift)
            if isExpired(item.expiresAt), case .waiting = state, recentlySent(item.address) == nil { await takeBack(gift) }
        }
        wakeForNext()
        GiftLinkWatch.changed()
    }

    /// One given for a few minutes ends with K still open: it comes back then, not on the next opening. One the network
    /// wouldn't give back yet (its clock runs behind) is tried again each minute for half an hour.
    private func wakeForNext() {
        wake?.cancel()
        wake = nil
        let now = Date().timeIntervalSince1970 * 1000
        let waits = given.compactMap { item -> Double? in
            guard over[item.address] == nil, item.txId != nil || item.isUnsure else { return nil }
            let left = Double(item.expiresAt) + 185_000 - now
            if left > 0 { return left < 43_200_000 ? left : nil }
            return left > -1_800_000 ? 60_000 : nil
        }
        guard let next = waits.min() else { return }
        wake = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(next * 1_000_000))
            guard !Task.isCancelled else { return }
            // not from inside the task it would cancel
            Task { await self?.run() }
        }
    }

    /// The moments after a send: the payment's own change can pay for the note only once it's in a block.
    private func lookSoon() {
        Task {
            for wait in [3, 12, 30, 60, 120] as [UInt64] {
                try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
                await run()
            }
        }
    }

    /// The network's own clock runs a little behind.
    func isExpired(_ expiresAt: UInt64) -> Bool {
        Date().timeIntervalSince1970 * 1000 > Double(expiresAt) + 180_000
    }

    /// A send with no answer, or K closed in the middle of it: kept if the Kaspa is there, dropped a day later if not.
    private func findLost(_ item: Given) async {
        guard let coins = try? await Self.coins(at: item.address) else { return }
        if let coin = coins.first {
            update(item.address) {
                $0.txId = coin.outpoint.transactionId.lowercased()
                $0.amountSompi = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            }
        } else if Date().timeIntervalSince(item.createdAt) > 24 * 60 * 60 {
            update(item.address) { $0.checks += 1 }
            // two looks: one lagging node isn't the last word on someone's Kaspa
            if item.checks >= 1 {
                given.removeAll { $0.address == item.address }
                save()
            }
        }
    }

    private func takeBack(_ gift: KaspaGift) async {
        do {
            // nobody opened it in time, and it goes home: "Your gift has returned" only once the chain says it did
            // (`refresh`, keyed by its address, and its push's transaction): the one it was given to can still open it at
            // that very moment (audit 2026-12-06 M13)
            try await spend(gift, .takeBack)
        } catch {
            AppLog.log("[Gift] taking one back: %@", error.localizedDescription)
        }
    }
}

/// A gift link tapped anywhere: kept until K is ready to show it (a new account's first minutes included), in memory
/// only, since it opens the gift.
@MainActor
final class KaspaGiftLinkRouter: ObservableObject {
    static let shared = KaspaGiftLinkRouter()
    enum Link: Equatable, Identifiable {
        case gift(KaspaGiftLink)
        case invite(InviteLink)
        /// Someone's gift request link (the look only, `GiftRequests`).
        case ask(GiftAskLink)

        var id: Data {
            switch self {
            case .gift(let link): return link.id
            case .invite(let link): return link.id
            case .ask(let link): return link.id
            }
        }
    }

    @Published var pending: Link?
    private init() {}
}


// MARK: - Opened notices

/// Gift and invite links this account gave that wait to be opened. Their addresses go to the push service, which sends
/// `gift_opened` when one is spent (owner, 2026-12-05: "for this alone we can introduce the indexer to have
/// notifications when closed"; kachat-indexer docs/GIFT_OPENED_PUSH.md), the indexer's only part in gifts and invites.
/// The notification extension words that push from `shared_gift_links_v1` (address -> "gift" | "invite"), which keeps
/// links after they're over: the push comes after.
@MainActor
enum GiftLinkWatch {
    static let sharedKey = "shared_gift_links_v1"
    /// The shared invite pot's address, for the extension: an invite paid back to it was cancelled or went back, never
    /// opened (audit 2026-12-05-2 M1).
    static let invitePotKey = "shared_invite_pot_v1"
    /// When each gift ends (address -> ms), for the extension: one back on the giver's address before then was taken
    /// back by hand, never "Nobody opened your gift link" (audit 2026-12-06 M11).
    static let expiriesKey = "shared_gift_expiries_v1"
    /// Gifts this phone took back by hand (their spends' txids, newest last), which the extension leaves silent.
    static let takenBackKey = "shared_gift_taken_back_v1"
    /// A bell row's target that opens Kaspa Gifts (`GlobalNotificationCenter.open`).
    static let bellTarget = "route:gifts"
    /// What the push registration last got, so a save that changed nothing sends nothing (audit 2026-12-05-2 L10).
    private static var lastSent: [String]?
    private static var follow: Task<Void, Never>?

    /// A `gift_opened` push came, or was tapped: the gifts and invites are read now and again over the next few minutes.
    /// The push leaves as soon as the spend is seen, before the Kaspa REST API's history has it, so one read right then
    /// found no spend, filed nothing and never looked again until K's next opening: the opener never reached Message &
    /// Gift Requests (owner, 2026-12-07). A read in flight also turned the next one away (`runningFor`).
    static func followOpened(restart: Bool = true) {
        if !restart, follow != nil { return }
        follow?.cancel()
        follow = Task { @MainActor in
            defer { if !Task.isCancelled { follow = nil } }
            for wait in [0, 4, 10, 20, 40, 75, 150, 300] as [UInt64] {
                if wait > 0 { try? await Task.sleep(nanoseconds: wait * 1_000_000_000) }
                guard !Task.isCancelled else { return }
                await KaspaGiftManager.shared.run()
                await InviteManager.shared.run()
            }
        }
    }

    static func waiting() -> [String: String] {
        var links: [String: String] = [:]
        for address in KaspaGiftManager.shared.waitingAddresses { links[address] = "gift" }
        for address in InviteManager.shared.waitingAddresses { links[address] = "invite" }
        return links
    }

    /// The waiting links newest first, gifts and invites together: the push registration's `gift_addresses`.
    static func waitingNewestFirst() -> [String] {
        var seen = Set<String>()
        let gifts = KaspaGiftManager.shared.waitingAddresses
        let invites = InviteManager.shared.waitingAddresses
        var out: [String] = []
        for index in 0..<max(gifts.count, invites.count) {
            for list in [gifts, invites] where index < list.count && seen.insert(list[index]).inserted { out.append(list[index]) }
        }
        return out
    }

    /// After gifts or invites change: the extension's list, then the push registration, only when what it watches changed.
    static func changed() {
        let now = waiting()
        if let defaults = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier) {
            let pot = InviteManager.shared.potAddress
            if defaults.string(forKey: invitePotKey) != pot { defaults.set(pot, forKey: invitePotKey) }
            let before = (defaults.dictionary(forKey: sharedKey) as? [String: String]) ?? [:]
            var known = before.merging(now) { _, new in new }
            if known.count > 300 {
                for key in known.keys where now[key] == nil {
                    known.removeValue(forKey: key)
                    if known.count <= 300 { break }
                }
            }
            if known != before { defaults.set(known, forKey: sharedKey) }
            let endsBefore = (defaults.dictionary(forKey: expiriesKey) as? [String: Double]) ?? [:]
            var ends = endsBefore
            for item in KaspaGiftManager.shared.given where known[item.address.lowercased()] != nil {
                ends[item.address.lowercased()] = Double(item.expiresAt)
            }
            ends = ends.filter { known[$0.key] != nil }
            if ends != endsBefore { defaults.set(ends, forKey: expiriesKey) }
        }
        let watched = Array(waitingNewestFirst().prefix(100))
        guard watched != lastSent else { return }
        lastSent = watched
        Task { await PushNotificationManager.shared.updateWatchedAddresses() }
    }

    /// Delete Account: the extension's list goes with it (audit 2026-12-05-2 L11).
    static func forget() {
        lastSent = nil
        let defaults = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier)
        defaults?.removeObject(forKey: sharedKey)
        defaults?.removeObject(forKey: expiriesKey)
        // the take-backs stay: another account's on this phone would read "Nobody opened your gift" (Android's audit
        // 2026-12-07); they're only transaction ids, the newest 100
    }

    /// Before its spend goes out: a gift taken back by hand on this phone.
    static func noteTakenBack(_ txId: String) {
        guard let defaults = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier) else { return }
        let id = txId.lowercased()
        var ids = defaults.stringArray(forKey: takenBackKey) ?? []
        guard !ids.contains(id) else { return }
        ids.append(id)
        defaults.set(Array(ids.suffix(100)), forKey: takenBackKey)
    }

    /// K's own banner for gifts, invites and gift requests, as its other banners: only with notifications on, and a
    /// sound only with Play Sound on (audit 2026-12-06 M12).
    static func banner(txId: String, title: String, body: String, thread: String) {
        let settings = AppSettings.load()
        guard settings.notificationsEnabled else { return }
        InAppBanner.post(txId: txId, title: title, body: body, threadIdentifier: thread, sound: settings.incomingNotificationSoundEnabled)
    }

    /// What K calls whoever opened it: your name for them, else a username confirmed on chain to be theirs, else nil.
    static func name(of address: String?) async -> String? {
        guard let address = address?.lowercased(), !address.isEmpty else { return nil }
        if let contact = ContactsManager.shared.getContact(byAddress: address), let assigned = contact.assignedName, !assigned.isEmpty {
            return assigned
        }
        if let saved = AddressBookManager.shared.entry(for: address)?.customName, !saved.isEmpty { return saved }
        guard KachatNamesService.isEnabled, let username = await KachatNamesRegistry.shared.verifiedUsername(address: address) else { return nil }
        return KachatNameLabel.display(username)
    }

    /// Someone opened a gift or an invite this account gave: a row in the bell, and a banner while K is open when it's
    /// news (under 3 minutes old) and its push didn't already show it.
    static func announceOpened(kind: String, txId: String, opener: String?, sompi: UInt64?, atMs: Double,
                               owner: String? = nil) async {
        // a spend not yet in a block reads 0 from the REST API: now, never Dec 31, 1969 (owner, 2026-12-07)
        let atMs = atMs > 1_262_304_000_000 ? atMs : Date().timeIntervalSince1970 * 1000
        let account = owner ?? WalletManager.shared.currentWallet?.publicAddress
        guard WalletManager.shared.currentWallet?.publicAddress == account else { return }
        let who = await name(of: opener)
        guard WalletManager.shared.currentWallet?.publicAddress == account else { return }
        let amount = sompi.map { "\(KaspaUnit.plain($0)) \(KaspaUnit.symbol)" }
        let title: String
        let body: String
        if kind == "invite" {
            title = AppLocalization.string("Your invite was opened")
            body = who.map { String(format: AppLocalization.string("%@ joined K with your invite."), locale: AppLocalization.locale, $0) }
                ?? AppLocalization.string("Someone new is on K because of you.")
        } else {
            title = AppLocalization.string("Your gift was opened")
            switch (who, amount) {
            case let (who?, amount?): body = String(format: AppLocalization.string("%@ opened your gift: %@"), locale: AppLocalization.locale, who, amount)
            case let (nil, amount?): body = String(format: AppLocalization.string("Someone opened your gift: %@"), locale: AppLocalization.locale, amount)
            case let (who?, nil): body = String(format: AppLocalization.string("%@ opened your gift."), locale: AppLocalization.locale, who)
            case (nil, nil): body = AppLocalization.string("Someone opened your gift.")
            }
        }
        // whoever opened it, in Message & Gift Requests with what they opened (owner, 2026-12-07): a reply or Accept moves
        // them to Chats
        if let opener, KaspaAddress.isValidOnActiveNetwork(opener.lowercased()) {
            let text: String
            if kind == "invite" {
                text = AppLocalization.string("Joined K with your invite.")
            } else if let amount {
                text = String(format: AppLocalization.string("Opened your gift: %@"), locale: AppLocalization.locale, amount)
            } else {
                text = AppLocalization.string("Opened your gift.")
            }
            GiftRequestChat.postNote(id: txId, with: opener, text: text, icon: kind == "invite" ? "person.badge.plus" : "gift.fill",
                                     at: Date(timeIntervalSince1970: atMs / 1000), accepted: false)
        }
        let id = "\(kind)-opened-\(txId.lowercased())"
        if Date().timeIntervalSince1970 * 1000 - atMs < 86_400_000 {
            GlobalNotificationCenter.shared.record(id: id, source: .wallet, title: title, body: body, timestamp: Int64(atMs), targetId: bellTarget)
        }
        if InAppBanner.isRecent(blockTimeMs: Int64(atMs)) {
            GiftLinkWatch.banner(txId: txId, title: title, body: body, thread: "gifts")
        }
    }
}
