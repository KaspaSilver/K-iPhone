import Combine
import CryptoKit
import Foundation
import Security
import UIKit

// Gift Requests (owner, 2026-12-05): a permanent link for a bio. Someone new to K taps it, makes an account and asks its
// owner for a gift; the owner sees who asked and decides. Someone new has no Kaspa, so the owner's request pot pays
// the network fee of a request: a transaction spending one of the pot's coins straight back to the pot, carrying a
// note sealed to the owner (contracts/gift_request_pot.sil). The network keeps the pot's rules: asking needs no key, and
// nothing but the fee leaves; only the owner takes the Kaspa out. Nothing else has a part in it: no indexer, no server.

/// The contract: its script around the owner's key, its address, and its two ways to spend.
struct GiftRequestPot: Equatable {
    /// The owner's chatting key (x-only): the pot's address comes from their chatting address alone, so the link needs
    /// nothing more.
    let owner: Data
    /// 1: contracts/gift_request_pot.sil, notes sealed today's way. 2 (owner, 2026-12-19): contracts/gift_request_pot_v2.sil,
    /// the same with room for a note sealed to the owner's quantum-safe key (a box). One link, two pots: someone asking
    /// uses version 2 when the owner has published a quantum-safe key, and the owner's K reads both and moves version 1's
    /// Kaspa over (`GiftRequestManager`).
    let version: Int

    /// What one request may cost the pot at most (as its version's contract has it), how often each coin can be asked
    /// with (DAA score, ten a second), and the least a request leaves on a coin.
    var maxFee: UInt64 { version == 2 ? Self.maxFeeV2 : Self.maxFeeV1 }
    static let maxFeeV1: UInt64 = 250_000
    static let maxFeeV2: UInt64 = 500_000
    /// The larger of the two: what a coin needs to take a request in either pot.
    static let maxFee: UInt64 = maxFeeV2
    static let gap: UInt64 = 6_000
    static let least: UInt64 = 10_000_000

    enum Entry {
        case ask, takeOut

        /// silverc's dispatch tags.
        var tag: Data { Data(self == .ask ? [0x03, 0x0e, 0x31, 0x47] : [0x8e, 0x53, 0xbe, 0xf6]) }
    }

    /// What silverc makes of contracts/gift_request_pot.sil, before and after the owner's key (checked by
    /// `GiftRequestSelfTest`).
    static let head = Data([
        0x76, 0x04, 0x03, 0x0e, 0x31, 0x47, 0x87, 0x63, 0x75, 0xb3, 0x51, 0x9c, 0x69, 0xb4, 0x51, 0x9c, 0x69, 0x02, 0x70, 0x17,
        0x76, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00, 0x01, 0xa5, 0x69, 0xb1, 0xb9, 0xbf, 0x00, 0xc3, 0x78, 0x87, 0x69, 0x00, 0xd5,
        0x20, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x87, 0x69, 0x00, 0xc2, 0xb9, 0xbe, 0x03,
        0x90, 0xd0, 0x03, 0x94, 0xa2, 0x69, 0x00, 0xc2, 0x04, 0x80, 0x96, 0x98, 0x00, 0xa2, 0x69, 0x75, 0x51, 0x67, 0x76, 0x04,
        0x8e, 0x53, 0xbe, 0xf6, 0x87, 0x63, 0x75, 0x76, 0x82, 0x01, 0x41, 0x9d, 0x75, 0x76, 0x20,
    ])
    static let tail = Data([0xac, 0x69, 0x75, 0x51, 0x67, 0x6a, 0x68, 0x68])
    /// Version 2's script is version 1's with MAX_FEE pushed as 500,000 instead of 250,000 (checked against silverc by
    /// `GiftRequestSelfTest`).
    static let headV2: Data = {
        let old = Data([0x03, 0x90, 0xd0, 0x03]), new = Data([0x03, 0x20, 0xa1, 0x07])
        guard let at = head.range(of: old) else { return head }
        var made = head
        made.replaceSubrange(at, with: new)
        return made
    }()

    /// The version of a pot's script, or nil when it isn't one.
    static func version(ofRedeem redeem: Data) -> Int? {
        guard redeem.count == head.count + 32 + tail.count, redeem.suffix(tail.count) == tail else { return nil }
        if redeem.starts(with: head) { return 1 }
        if redeem.starts(with: headV2) { return 2 }
        return nil
    }

    init?(owner: Data, version: Int = 1) {
        guard owner.count == 32, version == 1 || version == 2 else { return nil }
        self.owner = owner
        self.version = version
    }

    /// The pot of whoever's chatting address this is.
    init?(ownerAddress: String, version: Int = 1) {
        guard let parsed = KaspaAddress(address: ownerAddress.lowercased()), parsed.type == .pubKey else { return nil }
        self.init(owner: parsed.payload, version: version)
    }

    /// The same owner's pot of the other version.
    var other: GiftRequestPot { GiftRequestPot(owner: owner, version: version == 2 ? 1 : 2)! }

    /// What a link's phone records are kept by (asked before, its mark): version 1's address, whichever pot is asked, so
    /// the same phone asking both shows as Asked Before.
    var linkKey: String? { version == 1 ? address : other.address }

    var ownerAddress: String { KaspaAddress(hrp: KachatNamesService.addressPrefix, type: .pubKey, payload: owner).address }
    var redeem: Data { (version == 2 ? Self.headV2 : Self.head) + owner + Self.tail }
    var lockingScript: Data { KachatNames.Codec.p2shScript(redeem) }
    var address: String? { KachatNamesService.p2shAddress(script: lockingScript) }

    /// A coin a request can use: ordinary, and able to pay one.
    /// Each pot by its own contract's cap: version 1's as K Android and K Desktop judge it too.
    func takesRequests(_ coin: UTXO) -> Bool { coin.isPlainSpendable && coin.amount >= Self.least + maxFee }

    /// A request: the coin back to the pot, less the network fee, with the sealed note. No key has a part in it.
    func ask(coin: UTXO, payload: Data) throws -> KaspaRpcTransaction {
        let script = lockingScript
        let cap = maxFee
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: [coin], redeem: redeem, lockingScript: script, arguments: Data(), tag: Entry.ask.tag, sigOps: 0,
            // the contract asks the coin to be GAP old
            lockTime: 0, sequence: Self.gap, payload: payload, privateKey: nil
        ) { fee in
            fee <= cap && coin.amount >= fee + Self.least ? [(value: coin.amount - fee, script: script)] : nil
        }
    }

    /// Everything in the pot, to one of the owner's addresses.
    func takeOut(coins: [UTXO], to address: String, privateKey: Data) throws -> KaspaRpcTransaction {
        try KasiaTransactionBuilder.buildContractSpend(
            coins: coins, redeem: redeem, lockingScript: lockingScript, tag: Entry.takeOut.tag, sigOps: 1,
            lockTime: 0, to: address, privateKey: privateKey
        )
    }

    /// The owner's coins back into the pot as `count` coins of one size: how K keeps the pot as several coins, each
    /// with its own 10-minute clock (owner, 2026-12-06). Taking out with the owner's key, to the pot itself.
    func rebuild(coins: [UTXO], into count: Int, privateKey: Data) throws -> KaspaRpcTransaction {
        let script = lockingScript
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        let parts = UInt64(max(1, count))
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: coins, redeem: redeem, lockingScript: script, arguments: Data(), tag: Entry.takeOut.tag, sigOps: 1,
            lockTime: 0, sequence: 0, payload: Data(), privateKey: privateKey
        ) { fee in
            guard total > fee else { return nil }
            let each = (total - fee) / parts
            let last = (total - fee) - each * (parts - 1)
            return (0..<Int(parts)).map { index in (value: index == Int(parts) - 1 ? last : each, script: script) }
        }
    }

    /// How many coins a pot of `total` is kept as: up to `mostCoins`, each big enough for many requests, and few
    /// enough that splitting it fits the network's limit on small outputs (KIP-9 storage mass: about (k²−1)·0.1 KAS).
    static func coinCount(for total: UInt64) -> Int {
        var count = mostCoins
        while count > 1 {
            let massFloor = UInt64(count * count - 1) * 12_000_000   // 0.1 KAS per (k²−1), with room for the fee
            if total >= massFloor, total / UInt64(count) >= least * 3 / 2 { return count }
            count -= 1
        }
        return 1
    }

    /// Up to five requests back to back, then one about every two minutes: each coin takes one every ten (owner,
    /// 2026-12-06; one coin and one every ten minutes before). Spam burns at most about 1.8 KAS a day.
    static let mostCoins = 5

    /// Which way a signature script spent a pot: a request is the tag first, taking out the signature then the tag.
    static func entry(signatureScriptHex hex: String) -> Entry? {
        let script = hex.lowercased()
        if script.hasPrefix("04" + Entry.ask.tag.hexString) { return .ask }
        if script.dropFirst(132).hasPrefix("04" + Entry.takeOut.tag.hexString) { return .takeOut }
        return nil
    }
}

/// What someone new tells the owner, signed by the asker's chatting key, so a request can't claim someone else's address
/// (audit 2026-12-05-2 M3). To a version 2 pot it's sealed to the owner's published quantum-safe key (a box: only the
/// owner's words open it, and a quantum computer can't); to version 1, to the owner's chatting key as before.
struct GiftRequestNote: Codable, Equatable {
    /// Their Chatting Address, where a gift goes.
    let a: String
    /// Their message, at most `messageLimit` characters and `messageBytes` bytes.
    let m: String
    /// This phone, for this pot only (`GiftRequestPhone.mark(for:)`): the same phone asking again shows as Asked Before.
    let d: String
    /// Schnorr signature (hex) by `a`'s key over `signingHash`.
    var s: String = ""

    static let messageLimit = 100
    /// So that a request always costs the pot less than the contract's MAX_FEE (audit 2026-12-05-2 L5).
    static let messageBytes = 300
    static let maxPayloadBytes = 700
    /// A box is about 1,160 bytes more: version 2's request then costs about 0.0045 KAS at most, under its 0.005.
    static let maxPayloadBytesV2 = 1_900
    static func maxPayloadBytes(version: Int) -> Int { version == 2 ? maxPayloadBytesV2 : maxPayloadBytes }
    static let prefix = Data("kchat:1:giftask:".utf8)

    enum Failure: LocalizedError {
        case tooLong
        var errorDescription: String? { AppLocalization.string("Your message is too long. Make it shorter and try again.") }
    }

    /// A message as it can go: trimmed, then cut to the characters and bytes a note holds.
    static func trimmed(_ text: String) -> String {
        var out = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(messageLimit))
        while out.utf8.count > messageBytes { out.removeLast() }
        return out
    }

    static func signingHash(pot: String, a: String, m: String, d: String) -> Data {
        Data(SHA256.hash(data: Data("kachat-giftask-v1|\(pot.lowercased())|\(a.lowercased())|\(m)|\(d)".utf8)))
    }

    /// The note, signed with the asker's chatting key.
    static func make(pot: String, address: String, message: String, mark: String, key: Data) throws -> GiftRequestNote {
        var note = GiftRequestNote(a: address.lowercased(), m: trimmed(message), d: mark)
        note.s = try GroupCipher.sign(signingHash(pot: pot, a: note.a, m: note.m, d: note.d), privateKey: key).hexString
        return note
    }

    /// Sealed for `pot`: to `ownerKey` (the owner's published quantum-safe key) for version 2, which needs it, else to the
    /// owner's chatting key.
    func sealed(for pot: GiftRequestPot, ownerKey: QuantumSafeKeyRecord?, senderKey: Data) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let json = try encoder.encode(self)
        let sealed: Data
        if pot.version == 2 {
            guard let ownerKey else { throw GiftRequestAsker.Failure.unchecked }
            let (ciphertext, ssX) = try QuantumSafeKEM.encapsulate(to: ownerKey.kemPublicKey)
            sealed = try QuantumSafeCipher.sealBox(json, kid: ownerKey.kid, ciphertext: ciphertext, ssX: ssX,
                                                    recipient: pot.ownerAddress.lowercased())
        } else {
            sealed = try KasiaCipher.encrypt(data: json, recipientPublicKey: pot.owner, senderPrivateKey: senderKey).toBytes()
        }
        let payload = Self.prefix + sealed
        guard payload.count <= Self.maxPayloadBytes(version: pot.version) else { throw Failure.tooLong }
        return payload
    }

    /// The note in a request's payload to `pot`, opened with the owner's key: a box with the owner's quantum-safe keys
    /// (`quantumSafe`), anything else today's way. Nil for anything else, a note on another network, or one its address
    /// didn't sign.
    static func open(payloadHex: String, privateKey: Data, pot: String, quantumSafe: QuantumSafeReader.Context? = nil) -> GiftRequestNote? {
        guard payloadHex.count <= maxPayloadBytesV2 * 4, let payload = Data(hexString: payloadHex), payload.starts(with: prefix) else { return nil }
        let sealed = Data(payload.dropFirst(prefix.count))
        var opened: Data?
        if QuantumSafeCipher.kind(of: sealed) == QuantumSafeCipher.Kind.box.rawValue,
           case .opened(let plain) = QuantumSafeReader.open(sealed, context: quantumSafe) {
            opened = plain
        } else if let message = KasiaCipher.EncryptedMessage(fromBytes: sealed),
                  let text = try? KasiaCipher.decrypt(message, privateKey: privateKey) {
            opened = Data(text.utf8)
        }
        guard let opened,
              let note = try? JSONDecoder().decode(GiftRequestNote.self, from: opened),
              let address = KaspaAddress.onActiveNetwork(note.a)?.lowercased(),
              let parsed = KaspaAddress(address: address), parsed.type == .pubKey,
              let signature = Data(hexString: note.s),
              GroupCipher.verify(signature, message: signingHash(pot: pot, a: address, m: note.m, d: note.d), xOnlyPublicKey: parsed.payload)
        else { return nil }
        return GiftRequestNote(a: address, m: trimmed(note.m), d: String(note.d.prefix(32)), s: note.s)
    }
}

/// This phone, in the Keychain so it outlives K being deleted: a secret that makes its mark for each pot (never the
/// same one twice, so two owners can't tell it's the same phone), and the pots it asked. Made only when there's none:
/// a Keychain that can't be read now says so (audit 2026-12-05-2 L2).
enum GiftRequestPhone {
    private struct Saved: Codable {
        var secret: Data
        var asked: [String] = []
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.kachat.app.giftask", kSecAttrAccount as String: "phone"]
    }

    private static func read() -> Saved? {
        var item = query
        item[kSecReturnData as String] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &found)
        if status == errSecSuccess, let data = found as? Data { return try? JSONDecoder().decode(Saved.self, from: data) }
        guard status == errSecItemNotFound else { return nil }
        var secret = Data(count: 32)
        guard secret.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess else { return nil }
        let made = Saved(secret: secret)
        return write(made) ? made : nil
    }

    @discardableResult
    private static func write(_ saved: Saved) -> Bool {
        guard let data = try? JSONEncoder().encode(saved) else { return false }
        if SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess { return true }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func mark(for pot: String) -> String? {
        read().map { SHA256.hash(data: $0.secret + Data(pot.lowercased().utf8)).prefix(8).map { String(format: "%02x", $0) }.joined() }
    }

    static func hasAsked(_ pot: String) -> Bool { read()?.asked.contains(pot.lowercased()) ?? false }

    static func noteAsked(_ pot: String) {
        guard var now = read(), !now.asked.contains(pot.lowercased()) else { return }
        now.asked = Array((now.asked + [pot.lowercased()]).suffix(200))
        write(now)
    }
}

// MARK: - Asking

/// Someone new asking: what the link's pot can do, and the request itself. A pot takes one request every ten minutes
/// from each coin, so a request may wait its turn: the screen counts it down, and one K couldn't finish (K closed) goes
/// out the next time K is open (`resumePending`).
@MainActor
enum GiftRequestAsker {
    enum Status: Equatable { case checking, open, closed, unknown }

    enum Failure: LocalizedError {
        case closed, busy, signedOut, ownLink, alreadyAsked, phoneRecords, anotherWaiting, unchecked

        var errorDescription: String? {
            switch self {
            case .closed: return AppLocalization.string("This link isn't accepting requests right now.")
            case .busy: return AppLocalization.string("Lots of people are asking right now. Try again in a minute.")
            case .signedOut: return AppLocalization.string("Sign in again to do this.")
            case .ownLink: return AppLocalization.string("This is your own gift request link.")
            case .alreadyAsked: return AppLocalization.string("You've already asked for a gift with this link.")
            case .phoneRecords: return AppLocalization.string("K couldn't read this phone's records. Unlock your phone and try again.")
            case .anotherWaiting: return AppLocalization.string("Your other gift request is still waiting for its turn. Try again once it's sent.")
            case .unchecked: return AppLocalization.string("K couldn't check this link just now. Try again in a moment.")
            }
        }
    }

    /// A request waiting for its turn, kept so it goes out even if K closes: per account, one at a time.
    struct Pending: Codable, Equatable {
        let account: String
        let owner: String
        let message: String
        let since: Date
        /// The request's transaction, saved right before it's submitted: K closed between the submit and clearing this,
        /// a resume finds it on the pot instead of sending it again (Android's audit 2026-12-07, M5).
        var sentTxId: String? = nil
        /// Every transaction tried for it, so a later try doesn't hide an earlier one that landed (audit 2026-12-07-2 L12).
        var triedTxIds: [String]? = nil
        /// The pot it was asked of (nil: version 1, from before there were two): a resume keeps to it, so one request
        /// never goes to both.
        var potVersion: Int? = nil

        var allTried: [String] { Array(Set((triedTxIds ?? []) + [sentTxId].compactMap { $0 }).map { $0.lowercased() }) }

        /// The pot a resume keeps to: none while nothing was ever tried on version 1, so a request whose owner moved the
        /// pot to version 2 mid-wait asks there, never reading as closed (audit 2026-12-20). Once tried, kept.
        var keptVersion: Int? { (potVersion ?? 1) == 1 && allTried.isEmpty ? nil : (potVersion ?? 1) }
    }

    /// A request checked and sealed, ready to go: the screen closes only once this is made, so what's wrong is said
    /// there (audit 2026-12-06 M2).
    struct Prepared {
        let link: GiftAskLink
        let message: String
        let pot: GiftRequestPot
        let potAddress: String
        let account: String
        let payload: Data
    }

    /// One key for every account before (audit 2026-12-06 L8): read once, then moved to its account's own key.
    private static let legacyPendingKey = "kachat_gift_request_pending_v1"
    static func pendingKey(_ account: String) -> String { "kachat_gift_request_pending_v2_\(account.lowercased())" }
    private static var running = false
    /// A request is going out from this phone right now (the screen joins it when it's opened again).
    static var isRunning: Bool { running }

    /// The waiting request of an account.
    static func pending(for account: String) -> Pending? {
        let defaults = UserDefaults.standard
        if let old = defaults.data(forKey: legacyPendingKey) {
            defaults.removeObject(forKey: legacyPendingKey)
            if let saved = try? JSONDecoder().decode(Pending.self, from: old), defaults.data(forKey: pendingKey(saved.account)) == nil {
                defaults.set(old, forKey: pendingKey(saved.account))
            }
        }
        return defaults.data(forKey: pendingKey(account)).flatMap { try? JSONDecoder().decode(Pending.self, from: $0) }
    }

    static func setPending(_ value: Pending?, for account: String) {
        if let value, let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: pendingKey(account)) }
        else { UserDefaults.standard.removeObject(forKey: pendingKey(account)) }
        GiftRequestChat.pendingChanged(value, account: account)
    }

    /// The signed-in account's waiting request; set to nil, it's that account's that goes.
    static var pending: Pending? {
        get { WalletManager.shared.currentWallet.flatMap { pending(for: $0.publicAddress.lowercased()) } }
        set {
            if let newValue { setPending(newValue, for: newValue.account) }
            else if let me = WalletManager.shared.currentWallet?.publicAddress.lowercased() { setPending(nil, for: me) }
        }
    }

    /// The pot each link was found to use this run (`pot(for:)`): what `prepare` seals for.
    private static var chosen: [String: GiftRequestPot] = [:]

    /// Which of a link's two pots to ask (owner, 2026-12-19): version 2, the note sealed to the owner's quantum-safe key, once
    /// they have published one; version 1 when a read says they haven't (they can't open a box). Nil when that couldn't be
    /// read: nothing goes the old way by mistake. A request already started keeps to its pot.
    static func pot(for link: GiftAskLink, keeping version: Int? = nil) async -> GiftRequestPot? {
        let owner = link.address.lowercased()
        let found: GiftRequestPot?
        if let version, version == 1 || !QuantumSafe.sends {
            found = GiftRequestPot(ownerAddress: owner, version: version)
        } else if !QuantumSafe.sends {
            found = GiftRequestPot(ownerAddress: owner)
        } else {
            switch await QuantumSafeKeyDirectory.shared.lookup(owner) {
            case .key: found = GiftRequestPot(ownerAddress: owner, version: 2)
            case .none: found = version == 2 ? nil : GiftRequestPot(ownerAddress: owner)
            case .unknown: found = nil
            }
        }
        if let found { chosen[owner] = found }
        return found
    }

    /// Whether the pot behind a link can pay for a request, and when its next turn is if not now.
    static func status(of link: GiftAskLink) async -> (status: Status, readyAt: Date?) {
        // only the REST API answered, empty or not: it can't say which coins can take a request, so nothing is known yet
        // (audit 2026-12-08 M12, 2026-12-08-3 L16, 2026-12-08-4 L13)
        let keeping = pending.flatMap { $0.owner == link.address ? $0.keptVersion : nil }
        guard var pot = await pot(for: link, keeping: keeping), var address = pot.address,
              var coins = try? await ChatService.shared.nodeAnsweredUtxos([address]) else { return (.unknown, nil) }
        // version 2 closed while version 1 still takes requests: the owner's K hasn't moved its Kaspa over yet (or they use
        // only K Desktop or K Android), so version 1 is asked, sealed today's way (audit 2026-12-21 M6)
        if pot.version == 2, keeping == nil, !coins.contains(where: pot.takesRequests),
           let old = GiftRequestPot(ownerAddress: link.address, version: 1), let oldAddress = old.address,
           let oldCoins = try? await ChatService.shared.nodeAnsweredUtxos([oldAddress]), oldCoins.contains(where: old.takesRequests) {
            chosen[link.address.lowercased()] = old
            (pot, address, coins) = (old, oldAddress, oldCoins)
        }
        // version 1 closed while no key was known: the owner may have published one since (a "no key" is kept a day), and
        // moved the pot to version 2 (audit 2026-12-19)
        if pot.version == 1, keeping == nil, QuantumSafe.sends, !coins.contains(where: pot.takesRequests),
           case .key = await QuantumSafeKeyDirectory.shared.lookup(link.address, refresh: true),
           let fresh = GiftRequestPot(ownerAddress: link.address, version: 2), let freshAddress = fresh.address,
           let freshCoins = try? await ChatService.shared.nodeAnsweredUtxos([freshAddress]) {
            chosen[link.address.lowercased()] = fresh
            (pot, address, coins) = (fresh, freshAddress, freshCoins)
        }
        _ = address
        let usable = coins.filter(pot.takesRequests)
        guard !usable.isEmpty else { return (.closed, nil) }
        guard let daa = await NodePoolService.shared.currentVirtualDaaScore() else { return (.open, nil) }
        return (.open, readyAt(usable, daa: daa))
    }

    /// When the first of these coins can be asked with: nil for now.
    private static func readyAt(_ coins: [UTXO], daa: UInt64) -> Date? {
        let wait = coins.map { coin -> UInt64 in
            let ready = coin.blockDaaScore + GiftRequestPot.gap + 1
            return ready > daa ? ready - daa : 0
        }.min() ?? 0
        return wait == 0 ? nil : Date().addingTimeInterval(Double(wait) / 10)
    }

    /// Whether an address has never received or sent anything: only those can ask (nil: couldn't tell). Its history
    /// from the Kaspa REST API; when that can't be read (a slow or blocked connection), the node: an address holding
    /// nothing counts as new, as the owner's K still tags it by its history.
    static func isUnused(_ address: String) async -> Bool? {
        let history = await ChatService.shared.fetchFullTransactionsResult(for: address, pageSize: 5, maxTransactions: 5, waitsForLimit: false)
        if !history.transactions.isEmpty { return false }
        if history.complete { return true }
        guard let coins = try? await NodePoolService.shared.getUtxosByAddresses([address]) else { return nil }
        return coins.isEmpty
    }

    /// Everything that can be told before anything waits: whose link, which account, asked before, the note sealed.
    /// The pot is the one `pot(for:)` found this run (the screen's check, or a resume): not read yet, it says so.
    static func prepare(_ link: GiftAskLink, message: String, resealing: Bool = false) throws -> Prepared {
        guard let pot = chosen[link.address.lowercased()] else { throw Failure.unchecked }
        guard let potAddress = pot.address, let linkKey = pot.linkKey else { throw Failure.closed }
        guard let me = WalletManager.shared.currentWallet?.publicAddress.lowercased(), let key = WalletManager.shared.getPrivateKey() else {
            throw Failure.signedOut
        }
        guard me != pot.ownerAddress.lowercased() else { throw Failure.ownLink }
        guard !GiftRequestPhone.hasAsked(linkKey) else { throw Failure.alreadyAsked }
        // one at a time: a second one while another waits was dropped, or took its place (audit 2026-12-06 M3)
        if running, !resealing { throw Failure.anotherWaiting }
        if let waiting = pending(for: me), waiting.owner != link.address, Date().timeIntervalSince(waiting.since) < 86_400 {
            throw Failure.anotherWaiting
        }
        // the same link asked again with other words while the first waits: the first goes (or went) as it was, never shown
        // as this one (audit 2026-12-08-6 L26)
        if let waiting = pending(for: me), waiting.owner == link.address, waiting.message != message,
           Date().timeIntervalSince(waiting.since) < 86_400 {
            throw Failure.anotherWaiting
        }
        guard let mark = GiftRequestPhone.mark(for: linkKey) else { throw Failure.phoneRecords }
        let note = try GiftRequestNote.make(pot: potAddress, address: me, message: message, mark: mark, key: key)
        let ownerKey = pot.version == 2 ? QuantumSafeKeyDirectory.shared.pinned(link.address) : nil
        if pot.version == 2, ownerKey == nil { throw Failure.unchecked }
        let payload = try note.sealed(for: pot, ownerKey: ownerKey, senderKey: key)
        return Prepared(link: link, message: message, pot: pot, potAddress: potAddress, account: me, payload: payload)
    }

    /// The request goes out, waiting for the pot's turn (`onWait` hears when it's expected): nil when one is already
    /// going. Marked as going before this returns, so two started in one turn can't both go (audit 2026-12-06 L5).
    static func start(_ request: Prepared, onWait: @escaping (Date?) -> Void = { _ in }) -> Task<String, Error>? {
        guard !running else { return nil }
        running = true
        return Task { @MainActor in
            defer { running = false }
            return try await send(request, onWait: onWait)
        }
    }

    /// The request, from this account's Chatting Address, waiting for the pot's turn for up to about twelve minutes;
    /// past that it stays `pending`. The transaction id once sent.
    /// `fellBack`: this is already the other pot's try, so a closed one doesn't go back to the first.
    private static func send(_ request: Prepared, onWait: @escaping (Date?) -> Void, fellBack: Bool = false) async throws -> String {
        let pot = request.pot
        let potAddress = request.potAddress
        let me = request.account
        let payload = request.payload
        // the first time it was asked stays: a resume doesn't start its day over (audit 2026-12-06 L10)
        // a request to another link still kept (a day or more old) is let go for this one: its row says it's not known,
        // never read as gone (audit 2026-12-08-5 L19)
        if let other = pending(for: me), other.owner != request.link.address {
            let otherRow = GiftRequestChat.askId(account: me, owner: other.owner, message: other.message)
            GiftRequestChat.markFailed(otherRow, why: AppLocalization.string("K couldn't tell whether this request went out."), account: me)
        }
        let earlier = pending(for: me).flatMap { $0.owner == request.link.address ? $0 : nil }
        let since = earlier?.since ?? Date()
        var tried = earlier?.allTried ?? []
        setPending(Pending(account: me, owner: request.link.address, message: request.message, since: since,
                           sentTxId: earlier?.sentTxId, triedTxIds: tried, potVersion: pot.version), for: me)
        // what a request that went out does, once
        func finish(_ id: String) -> String {
            GiftRequestPhone.noteAsked(pot.linkKey ?? potAddress)
            setPending(nil, for: me)
            addOwnersChat(request.link.address, account: me)
            let row = GiftRequestChat.askId(account: me, owner: request.link.address, message: request.message)
            // an old failure on the same row goes: this one went (audit 2026-12-07 M7)
            GiftRequestChat.clearFailure(row, account: me)
            if WalletManager.shared.currentWallet?.publicAddress.lowercased() == me {
                GiftRequestChat.post(txId: row, with: request.link.address, message: request.message, at: Date(), isOutgoing: true)
            }
            return id
        }
        // submitted before K closed: on the pot already, it's done; unreadable, it waits for the next time
        // every one tried counts, and one still in the mempool or past the history read isn't taken as lost (audit
        // 2026-12-07-2 L12)
        if !tried.isEmpty {
            guard let sourced = try? await NodePoolService.shared.getUtxosByAddressesSourced([potAddress]) else { throw Failure.busy }
            let coins = sourced.utxos
            if let went = coins.first(where: { tried.contains($0.outpoint.transactionId.lowercased()) }) { return finish(went.outpoint.transactionId) }
            // the mempool's "nothing" means something only from a node that's there: with none, or the REST API alone, it
            // waits for the next time, never asks again while one may still be on its way (audit 2026-12-08-2 L22,
            // 2026-12-08-4 L7)
            guard NodePoolService.shared.isConnected, !sourced.fromRest else { throw Failure.busy }
            for id in tried where await NodePoolService.shared.getMempoolEntry(txId: id) != nil { return finish(id) }
            // read back to a quarter of an hour before it was first asked, however busy the pot (audit 2026-12-07-3 M3:
            // a 200 cap made every resume on a busy pot read as unsure)
            let back = UInt64(max(0, since.timeIntervalSince1970 - 900) * 1000)
            let history = await ChatService.shared.fetchFullTransactionsResult(for: potAddress, stopAtBlockTime: back, pageSize: 50,
                                                                              maxTransactions: 5_000)
            if let went = history.transactions.first(where: { tried.contains($0.transactionId.lowercased()) && $0.isAccepted != false }) {
                return finish(went.transactionId)
            }
            guard history.complete, !history.hitCap else { throw Failure.busy }
        }
        var lost = Set<String>()
        /// Each transaction the node refused, how many times: three and it waits for the next time K opens, rather than
        /// every few seconds for twelve minutes (Android's audit 2026-12-07, L15).
        var refusals: [String: Int] = [:]
        /// The coin tried last: tried again first, so a retry after a lost answer can't pick an equal coin and send a
        /// second request (Desktop's audit 2026-12-07, L5).
        var lastCoin: String?
        /// Reads in a row that found the pot taking no requests: one alone may be a node that hasn't caught up, or the
        /// REST API's empty answer (audit 2026-12-08-2 L22).
        var closedReads = 0
        let deadline = Date().addingTimeInterval(12 * 60)
        while Date() < deadline {
            // signed out or switched: it stops here, never loops on for another account (Android's L15)
            guard WalletManager.shared.currentWallet?.publicAddress.lowercased() == me else { throw Failure.signedOut }
            // A failed read waits and asks again: leaving K closes its connections, and that ended the wait with an
            // error, so the screen went back to the start (owner's tester, 2026-12-06).
            let read: [UTXO]
            let readFromRest: Bool
            do {
                (read, readFromRest) = try await NodePoolService.shared.getUtxosByAddressesSourced([potAddress])
            } catch {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                continue
            }
            // no node answered (the REST API alone, empty or not): waits and reads again, as for a failed read; the request
            // isn't dropped as if the link had closed (audit 2026-12-08 M12, 2026-12-08-4 L7)
            if readFromRest {
                // still waiting, said so on its row (audit 2026-12-08-2 L22)
                onWait(nil)
                try await Task.sleep(nanoseconds: 3_000_000_000)
                continue
            }
            let coins = read.filter(pot.takesRequests)
            guard !coins.isEmpty else {
                // closed only when a node says so twice: an empty REST answer or one lagging node never ends the request
                // (audit 2026-12-08-2 L22)
                closedReads += 1
                guard closedReads >= 2, NodePoolService.shared.isConnected else {
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                    continue
                }
                // version 1 closed with nothing tried on it: the owner may have moved the pot to version 2 meanwhile, so it
                // asks there, sealed again for it (audit 2026-12-20)
                if pot.version == 1, tried.isEmpty, !fellBack, QuantumSafe.sends,
                   let other = await Self.pot(for: request.link), other.version == 2,
                   let again = try? prepare(request.link, message: request.message, resealing: true) {
                    return try await send(again, onWait: onWait, fellBack: true)
                }
                // version 2 closed with nothing tried on it while version 1 still takes requests (the owner's K hasn't moved
                // it over): asked there, sealed today's way (audit 2026-12-21 M6)
                if pot.version == 2, tried.isEmpty, !fellBack,
                   let old = GiftRequestPot(ownerAddress: request.link.address, version: 1), let oldAddress = old.address,
                   let oldCoins = try? await ChatService.shared.nodeAnsweredUtxos([oldAddress]), oldCoins.contains(where: old.takesRequests) {
                    chosen[request.link.address.lowercased()] = old
                    if let again = try? prepare(request.link, message: request.message, resealing: true) {
                        return try await send(again, onWait: onWait, fellBack: true)
                    }
                }
                setPending(nil, for: me)
                throw Failure.closed
            }
            closedReads = 0
            guard WalletManager.shared.currentWallet?.publicAddress.lowercased() == me else { throw Failure.signedOut }
            // no DAA score: no countdown worked out from 0, which read "500000:00" (audit 2026-12-06 L9)
            guard let daa = await NodePoolService.shared.currentVirtualDaaScore() else {
                onWait(nil)
                try await Task.sleep(nanoseconds: 3_000_000_000)
                continue
            }
            let fresh = coins.filter { !lost.contains($0.outpoint.transactionId + ":\($0.outpoint.index)") }
            // the largest coin old enough for the network: the contract asks GAP, the sequence lock the same
            let key = { (coin: UTXO) in coin.outpoint.transactionId + ":\(coin.outpoint.index)" }
            // equal coins (a split makes them) in a fixed order, and the one tried last first
            let ready = fresh.filter { daa >= $0.blockDaaScore + GiftRequestPot.gap + 1 }
                .sorted { $0.amount != $1.amount ? $0.amount > $1.amount : key($0) < key($1) }
            guard let coin = ready.first(where: { key($0) == lastCoin }) ?? ready.first else {
                let next = readyAt(fresh.isEmpty ? coins : fresh, daa: daa)
                onWait(next)
                let seconds = min(max(next.map { $0.timeIntervalSinceNow } ?? 3, 2), 20)
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                continue
            }
            onWait(nil)
            let transaction = try pot.ask(coin: coin, payload: payload)
            let id = KasiaTransactionBuilder.computeTransactionId(transaction)
            lastCoin = key(coin)
            // saved before it goes: a resume after K closed looks for this on the pot before asking again
            if !tried.contains(id.lowercased()) { tried.append(id.lowercased()) }
            setPending(Pending(account: me, owner: request.link.address, message: request.message, since: since, sentTxId: id,
                               triedTxIds: tried, potVersion: pot.version), for: me)
            do {
                // never into a node's orphan pool (audit 2026-12-10-2 L7)
                _ = try await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false, escalateOrphan: false)
            } catch {
                if ChatService.shared.acceptedTransactionId(from: error) == nil {
                    // A lost answer isn't a lost race (audit 2026-12-05-2 M5): the pot says whether ours went in.
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    // unreadable says nothing: look again, and never count the coin as someone else's
                    // the REST API alone says nothing either (L7)
                    guard let afterRead = try? await NodePoolService.shared.getUtxosByAddressesSourced([potAddress]), !afterRead.fromRest else {
                        try await Task.sleep(nanoseconds: 3_000_000_000)
                        continue
                    }
                    let after = afterRead.utxos
                    if !after.contains(where: { $0.outpoint.transactionId.lowercased() == id.lowercased() }) {
                        // the coin is still there: try it again; gone to someone else: the next one
                        if !after.contains(where: { $0.outpoint.transactionId == coin.outpoint.transactionId && $0.outpoint.index == coin.outpoint.index }) {
                            // the coin is gone: maybe ours, already rebuilt by the owner's K (audit 2026-12-08-3 L19)
                            if await NodePoolService.shared.getMempoolEntry(txId: id) != nil { return finish(id) }
                            let recent = await ChatService.shared.fetchFullTransactionsResult(
                                for: potAddress, stopAtBlockTime: UInt64(max(0, Date().timeIntervalSince1970 - 900) * 1000),
                                pageSize: 50, maxTransactions: 500)
                            if recent.transactions.contains(where: { $0.transactionId.lowercased() == id.lowercased() && $0.isAccepted != false }) {
                                return finish(id)
                            }
                            // unreadable: it may be ours, so no second request this run
                            guard recent.complete else { throw Failure.busy }
                            lost.insert(key(coin))
                            lastCoin = nil
                        } else {
                            refusals[id, default: 0] += 1
                            if refusals[id, default: 0] >= 3 { throw Failure.busy }
                        }
                        try await Task.sleep(nanoseconds: 3_000_000_000)
                        continue
                    }
                }
            }
            // what you asked, in their chat (owner, 2026-12-06)
            return finish(id)
        }
        throw Failure.busy
    }

    /// Whoever's link it was joins the chat list, accepted, as New Chat does it (owner, 2026-12-06): once Kaspa comes,
    /// the asker can write to them at once, and what they send isn't held as a stranger's.
    private static func addOwnersChat(_ owner: String, account: String) {
        guard WalletManager.shared.currentWallet?.publicAddress.lowercased() == account else { return }
        // someone blocked, or a chat deleted, stays that way (audit 2026-12-06 L11)
        guard !ChatService.shared.isChatBlocked(owner), !ContactsManager.shared.isAddressDeleted(owner) else { return }
        let existed = ContactsManager.shared.getContact(byAddress: owner) != nil
        guard let contact = try? ContactsManager.shared.addContact(address: owner, alias: "") else { return }
        ChatService.shared.acceptChat(contact.address)
        if !existed {
            Task { await ChatService.shared.syncContactHistoryFromGenesis(contact.address) }
        }
    }

    /// A request that was waiting its turn when K closed: on with it now (on every activation).
    enum WentOut { case went(String), notOut, unknown }

    /// Whether one of `tried` reached the pot: on it now, in the mempool, or in its history back to a quarter of an hour
    /// before it was first asked. `.unknown` when nothing could be read in full.
    static func wentOut(tried: [String], potAddress: String, since: Date) async -> WentOut {
        let tried = Set(tried.map { $0.lowercased() })
        guard let sourced = try? await NodePoolService.shared.getUtxosByAddressesSourced([potAddress]) else { return .unknown }
        let coins = sourced.utxos
        if let went = coins.first(where: { tried.contains($0.outpoint.transactionId.lowercased()) }) { return .went(went.outpoint.transactionId) }
        guard NodePoolService.shared.isConnected, !sourced.fromRest else { return .unknown }
        for id in tried where await NodePoolService.shared.getMempoolEntry(txId: id) != nil { return .went(id) }
        let back = UInt64(max(0, since.timeIntervalSince1970 - 900) * 1000)
        let history = await ChatService.shared.fetchFullTransactionsResult(for: potAddress, stopAtBlockTime: back, pageSize: 50,
                                                                          maxTransactions: 5_000)
        if let went = history.transactions.first(where: { tried.contains($0.transactionId.lowercased()) && $0.isAccepted != false }) {
            return .went(went.transactionId)
        }
        return history.complete && !history.hitCap ? .notOut : .unknown
    }

    /// When a request past a day was last looked for on its pot (`resumePending`), per account (audit 2026-12-08-5 L20).
    private static var lastLateCheck: [String: Date] = [:]

    static func resumePending() {
        guard !running, let me = WalletManager.shared.currentWallet?.publicAddress.lowercased(), let saved = pending(for: me) else { return }
        // the asker's row in the owner's chat says it didn't go, never "Sent" (audit 2026-12-07 M6)
        let row = GiftRequestChat.askId(account: me, owner: saved.owner, message: saved.message)
        guard Date().timeIntervalSince(saved.since) < 86_400 else {
            // one sent before K closed may have gone: the pot says so first, never failed and asked again (audit
            // 2026-12-08-3 L18)
            let tried = saved.allTried
            let savedPot = GiftRequestPot(ownerAddress: saved.owner, version: saved.potVersion ?? 1)
            guard !tried.isEmpty, let potAddress = savedPot?.address else {
                setPending(nil, for: me)
                GiftRequestChat.markFailed(row, why: AppLocalization.string("This request couldn't go out. Ask again from the link."), account: me)
                return
            }
            // a week on, unreadable all that time: let go, so it never holds a new request back or re-reads a busy pot
            // forever (audit 2026-12-08-4 L6); its row says it's not known (2026-12-08-5 L19)
            if Date().timeIntervalSince(saved.since) > 7 * 86_400 {
                setPending(nil, for: me)
                GiftRequestCountdown.shared.settled(row)
                GiftRequestChat.markFailed(row, why: AppLocalization.string("K couldn't tell whether this request went out."), account: me)
                return
            }
            // checked at most every six hours per account, not on every return to K (L6, 2026-12-08-5 L20)
            if let last = lastLateCheck[me], Date().timeIntervalSince(last) < 6 * 3600 { return }
            lastLateCheck[me] = Date()
            running = true
            Task { @MainActor in
                defer { running = false }
                let went = await wentOut(tried: tried, potAddress: potAddress, since: saved.since)
                guard WalletManager.shared.currentWallet?.publicAddress.lowercased() == me else { return }
                switch went {
                case .went(let id):
                    GiftRequestCountdown.shared.settled(row)
                    GiftRequestPhone.noteAsked(savedPot?.linkKey ?? potAddress)
                    setPending(nil, for: me)
                    addOwnersChat(saved.owner, account: me)
                    GiftRequestChat.clearFailure(row, account: me)
                    GiftRequestChat.post(txId: row, with: saved.owner, message: saved.message, at: Date(), isOutgoing: true)
                    AppLog.log("[GiftRequests] a request from before K closed went: %@", String(id.prefix(12)))
                case .notOut:
                    GiftRequestCountdown.shared.settled(row)
                    setPending(nil, for: me)
                    GiftRequestChat.markFailed(row, why: AppLocalization.string("This request couldn't go out. Ask again from the link."), account: me)
                case .unknown:
                    // nothing could be read: the next time K opens asks again
                    break
                }
            }
            return
        }
        Task { @MainActor in
            // the pot it was asked of (a request from before two pots is version 1's); not readable now, the next time
            let link = GiftAskLink(address: saved.owner)
            guard await pot(for: link, keeping: saved.keptVersion) != nil, !running,
                  WalletManager.shared.currentWallet?.publicAddress.lowercased() == me else { return }
            do {
                // counted down on its message in the owner's chat, as when it was asked (owner, 2026-12-06)
                let request = try prepare(link, message: saved.message)
                GiftRequestCountdown.shared.start(request)
            } catch {
                // signed out, another going, the phone's records locked or the owner's key not read: it waits for the next
                // time; anything else (asked already, its own link, a message that can't go) has nothing left to send
                if let failure = error as? Failure, [.signedOut, .anotherWaiting, .phoneRecords, .unchecked].contains(failure) { return }
                setPending(nil, for: me)
                GiftRequestChat.markFailed(row, why: UserFacingError.message(for: error), account: me)
            }
        }
    }
}

// MARK: - The owner's side

/// The owner's pot and the requests it paid for, read from the network: the pot's coins from the node, its history from
/// the Kaspa REST API (a node keeps no history by address), each note opened with the owner's key.
@MainActor
final class GiftRequestManager: ObservableObject {
    static let shared = GiftRequestManager()

    struct Request: Codable, Equatable, Identifiable {
        enum Answer: Codable, Equatable {
            case waiting
            case gifted(sompi: UInt64, txId: String?)
            case ignored
        }

        /// The request's transaction.
        let id: String
        let address: String
        let message: String
        let mark: String
        var at: Date
        var answer: Answer = .waiting
        var username: String?
        /// Nothing received or sent before asking; nil until checked.
        var isNewAccount: Bool?
        /// The same phone or address asked this pot before.
        var askedBefore = false
        /// Its username and history were looked up (a request without a username is never looked up again).
        var factsChecked: Bool? = nil

        var isWaiting: Bool { answer == .waiting }
    }

    private struct Saved: Codable {
        var requests: [Request] = []
        /// Deleted request ids, oldest first (audit 2026-12-05-2 L4: a set's order is arbitrary).
        var deleted: [String] = []
        /// How far the pot's history has been read (`readThrough`).
        var readThrough: UInt64? = nil
        /// Answered requests trimmed past `mostKept`: id -> sompi gifted, 0 for ignored. Their chat rows still say how
        /// they were answered, never come back as waiting (audit 2026-12-08-6 L27).
        var droppedAnswers: [String: UInt64]? = nil
        /// The sealed notes read so far (`sealEnd`) and the request each came in, "end txid", oldest first. Nil until the pot's
        /// history was read for the ones from before this was kept.
        var seals: [String]? = nil
    }

    /// The sealed notes read so far. Anyone can copy a request off the chain and send it again: each asker seals theirs afresh, so
    /// the same one a second time isn't them asking (audit 2027-01-01).
    private var seals: [String] = []
    private var sealsOwed = true
    /// For the push extension: a copy of one it finds here rings nothing (NotificationService.swift).
    private static let sharedSealsKey = "shared_gift_request_seals_v1"
    private func shareSeals() {
        guard let shared = UserDefaults(suiteName: "group.com.kachat.app") else { return }
        let held = shared.stringArray(forKey: Self.sharedSealsKey) ?? []
        let heldSet = Set(held)
        let new = seals.suffix(1_000).filter { !heldSet.contains($0) }
        if !new.isEmpty { shared.set(Array((held + new).suffix(2_000)), forKey: Self.sharedSealsKey) }
    }
    private static func sealEnd(_ payloadHex: String) -> String { String(payloadHex.lowercased().suffix(64)) }

    @Published private(set) var requests: [Request] = []
    private var droppedAnswers: [String: UInt64] = [:]

    /// How a request trimmed from the record was answered: sompi gifted, 0 for ignored; nil if it wasn't trimmed.
    func droppedAnswer(_ id: String) -> UInt64? {
        guard account == WalletManager.shared.currentWallet?.publicAddress.lowercased() else { return nil }
        return droppedAnswers[id.lowercased()]
    }
    /// What the pot holds; nil until the node has said.
    @Published private(set) var potSompi: UInt64?
    @Published private(set) var isTaking = false
    @Published private(set) var isTakingOut = false

    private var account: String?
    private var deleted: [String] = []
    private var deletedSet = Set<String>()
    private var lastRefresh: Date?
    /// The account a refresh is running for (audit 2026-12-05-2 L25: another account's doesn't hold this one's back).
    private var refreshingFor: String?
    private var isMerging = false

    private init() {}

    /// Notifications of requests: the push's, and K's own.
    static let threadId = "gift-requests"
    /// A bell row's target that opens Gift Requests (`GlobalNotificationCenter.open`).
    static let bellTarget = "route:giftRequests"

    static func key(_ wallet: String) -> String { "kachat_gift_requests_v1_\(wallet.lowercased())" }
    /// The pot, once it has held Kaspa: what the push registration sends.
    static func potKey(_ wallet: String) -> String { "kachat_gift_request_pot_\(wallet.lowercased())" }

    /// This account's pots for the push service, once one was ever used: both versions, since requests can still come to
    /// version 1 from K before 5.6, K Android and K Desktop.
    static func registeredPots() -> [String] {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress,
              UserDefaults.standard.string(forKey: potKey(wallet)) != nil else { return [] }
        return [1, 2].compactMap { GiftRequestPot(ownerAddress: wallet, version: $0)?.address }
    }

    /// Accounts whose own quantum-safe key a read found on chain: only then does their link turn to version 2 and the old
    /// pot's Kaspa move over, so nobody asking meets an empty pot while the record is still on its way to the indexer.
    private var quantumSafeConfirmed = Set<String>()
    private var quantumSafeConfirmTried: [String: Date] = [:]

    /// The pot this account's link takes requests in now: version 2 once its quantum-safe key is on chain, else version 1.
    var pot: GiftRequestPot? {
        guard let owner = WalletManager.shared.currentWallet?.publicAddress else { return nil }
        let version = QuantumSafe.sends && quantumSafeConfirmed.contains(owner.lowercased()) ? 2 : 1
        return GiftRequestPot(ownerAddress: owner, version: version)
    }

    /// Whether this account's own key record is on chain, read once a run after it was published.
    private func confirmQuantumSafe(_ owner: String) async {
        let account = owner.lowercased()
        guard QuantumSafe.sends, !quantumSafeConfirmed.contains(account), ChatService.isQuantumSafeKeyPublished(account),
              let keys = QuantumSafeAccount.keys(), keys.account == account else { return }
        // read fresh (the publish's own read left a day's "no key" behind), at most every five minutes until it's there
        if let tried = quantumSafeConfirmTried[account], Date().timeIntervalSince(tried) < 300 { return }
        quantumSafeConfirmTried[account] = Date()
        guard case .key(let record) = await QuantumSafeKeyDirectory.shared.lookup(account, refresh: true) else { return }
        // the key these words make, never someone's forgery
        if (try? QuantumSafeKEM.publicKey(seed: keys.kemSeed(kid: record.kid))) == record.kemPublicKey {
            quantumSafeConfirmed.insert(account)
        }
    }
    var link: GiftAskLink? { WalletManager.shared.currentWallet.map { GiftAskLink(address: $0.publicAddress) } }
    var waiting: [Request] { requests.filter(\.isWaiting) }

    /// This account's requests for a view's body: never loads (publishing during a view update, audit 2026-12-07-4 L7);
    /// before `load()` has run for the account, what's saved, read once, and the load is put off to after the update.
    func currentRequests() -> [Request] {
        let current = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        if current == account { return requests }
        guard let current else { return [] }
        if peeked?.account != current {
            let saved = UserDefaults.standard.data(forKey: Self.key(current))
                .flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }?.requests ?? []
            peeked = (current, saved)
            Task { @MainActor in self.load() }
        }
        return peeked?.requests ?? []
    }
    private var peeked: (account: String, requests: [Request])?

    func load() {
        let current = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        guard current != account else { return }
        peeked = nil
        account = current
        requests = []
        deleted = []
        deletedSet = []
        seals = []
        sealsOwed = true
        droppedAnswers = [:]
        potSompi = nil
        isTaking = false
        lastRefresh = nil
        readThrough = nil
        guard let current, let data = UserDefaults.standard.data(forKey: Self.key(current)),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        requests = saved.requests
        droppedAnswers = saved.droppedAnswers ?? [:]
        seals = saved.seals ?? []
        sealsOwed = saved.seals == nil
        deleted = saved.deleted
        deletedSet = Set(saved.deleted)
        readThrough = saved.readThrough
        // read by an earlier build from a transaction not in a block yet, and dated 1970: dated now, so it's shown (audit
        // 2026-12-07-3 L2)
        if requests.contains(where: { $0.at.timeIntervalSince1970 < 1_262_304_000 }) {
            for index in requests.indices where requests[index].at.timeIntervalSince1970 < 1_262_304_000 { requests[index].at = Date() }
            requests.sort { $0.at > $1.at }
            save()
        }
        GiftRequestCards.shared.note(requests)
    }

    /// Pot transactions this account's key didn't open, newest 2,000 (audit 2026-12-10-2 L11).
    private var unopenableOwner: String?
    private var unopenable: Set<String> = []
    private var unopenableOrder: [String] = []

    private func noteUnopenable(_ id: String) {
        guard unopenable.insert(id).inserted else { return }
        unopenableOrder.append(id)
        if unopenableOrder.count > 2_000 {
            unopenable.remove(unopenableOrder.removeFirst())
        }
    }

    func reset() {
        account = nil
        unopenableOwner = nil
        unopenable = []
        unopenableOrder = []
        requests = []
        deleted = []
        deletedSet = []
        seals = []
        sealsOwed = true
        droppedAnswers = [:]
        potSompi = nil
        isTaking = false
        refreshingFor = nil
        // the next account starts clean: no rebuild held, its own first check (audit 2026-12-07 L9)
        isTakingOut = false
        isMerging = false
        lastBackgroundCheck = nil
        lastGiftScan = nil
        GiftRequestChat.reset()
        GiftRequestCards.shared.reset()
    }

    /// The newest requests kept, the waiting ones first: spam can't grow the record without end (audit 2026-12-07 M5).
    static let mostKept = 500

    private func save() {
        guard let account else { return }
        if requests.count > Self.mostKept {
            let waiting = requests.filter(\.isWaiting)
            let rest = requests.filter { !$0.isWaiting }
            let kept = Array((waiting + rest).prefix(Self.mostKept))
            // how the trimmed ones were answered stays (L27)
            let keptIds = Set(kept.map(\.id))
            for request in requests where !keptIds.contains(request.id) {
                switch request.answer {
                case .gifted(let sompi, _): droppedAnswers[request.id.lowercased()] = max(sompi, 1)
                case .ignored: droppedAnswers[request.id.lowercased()] = 0
                case .waiting: break
                }
            }
            if droppedAnswers.count > 2_000 {
                for key in droppedAnswers.keys.prefix(droppedAnswers.count - 2_000) { droppedAnswers[key] = nil }
            }
            requests = kept.sorted { $0.at > $1.at }
        }
        let saved = Saved(requests: requests, deleted: Array(deleted.suffix(2_000)), readThrough: readThrough,
                          droppedAnswers: droppedAnswers.isEmpty ? nil : droppedAnswers,
                          seals: sealsOwed ? nil : Array(seals.suffix(5_000)))
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: Self.key(account)) }
        if !sealsOwed { shareSeals() }
        GiftRequestCards.shared.note(requests)
    }

    private var lastBackgroundCheck: Date?
    private var lastGiftScan: Date?
    /// Where the next gift scan starts among askers with no username (`findGifts`).
    private var giftScanTurn = 0
    /// Accounts checked once since K opened, whether or not their link has held Kaspa on this phone: a new install, a
    /// restore or a second device finds its requests without Referral Link opened first (audit 2026-12-07 L10).
    private var checkedOnce = Set<String>()
    /// How far the pot's history has been read (block time, ms): a read starts there, not from the beginning while no
    /// request is stored (audit 2026-12-07 L8).
    private var readThrough: UInt64?

    /// With K open, every two minutes or so, while this account's link has ever held Kaspa (once per launch otherwise):
    /// new requests come into Chats without the Referral Link screen open (the push asks at once when it comes). An
    /// empty pot is read every half hour, and a read waits for a message on its way (audit 2026-12-07 L7, L8).
    func checkWhileOpen() {
        guard UIApplication.shared.applicationState == .active,
              let me = WalletManager.shared.currentWallet?.publicAddress.lowercased() else { return }
        let firstTime = checkedOnce.insert(me).inserted
        guard firstTime || !Self.registeredPots().isEmpty else { return }
        let gap: TimeInterval = (potSompi == 0 && account == me) ? 1_800 : 110
        if !firstTime, let lastBackgroundCheck, Date().timeIntervalSince(lastBackgroundCheck) < gap { return }
        lastBackgroundCheck = Date()
        Task {
            await SendFlight.shared.rest()
            await refresh()
        }
    }

    /// Requests pushes named that aren't read yet, and who waits for each: one shared loop reads the pot for all of them,
    /// never one per request (audit 2026-12-10-6 B7).
    private var followPending: Set<String> = []
    private var followWaiters: [String: [CheckedContinuation<Bool, Never>]] = [:]
    private var followLoop: Task<Void, Never>?
    private var followSleep: Task<Void, Never>?
    private var followStep = 0
    /// When each pushed request joined the reads.
    private var followAdded: [String: Date] = [:]
    private var followAccount: String?
    private static let followWaits: [UInt64] = [0, 3, 5, 8, 15, 30, 60, 120]

    /// Whether the request `txId` is read (listed, or deleted here).
    func knows(_ txId: String) -> Bool {
        let id = txId.lowercased()
        return deletedSet.contains(id) || requests.contains { $0.id.lowercased() == id }
    }

    /// A request a `gift_request` push named, read until the pot's history has it (owner, 2026-12-09: the push came,
    /// tapping it did nothing, and the request showed only after K was restarted). The push comes once the request is
    /// accepted, and the Kaspa REST API often lists it seconds later, so a single read right then found nothing and
    /// the next one was two minutes off. Reads again after 3, 5, 8, 15, 30, 60 and 120 seconds, stopping once it's in.
    /// A push while the reads run joins them (audit 2026-12-20).
    @discardableResult
    func follow(txId: String?) async -> Bool {
        guard let id = txId?.lowercased(), !id.isEmpty else {
            await refresh(force: true, scansGifts: false)
            return false
        }
        if knows(id) { return true }
        let account = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        if followAccount != account {
            finishAllFollows(false)
            followAccount = account
            followStep = 0
        }
        // A push while the reads run joins them, never starting them over (audit 2026-12-20: a push every two minutes
        // kept them reading every few seconds); it's read for the whole schedule's length from when it came.
        if followPending.insert(id).inserted { followAdded[id] = Date() }
        if followLoop == nil { followStep = 0 }
        startFollowLoop()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            followWaiters[id, default: []].append(continuation)
        }
    }

    private func startFollowLoop() {
        guard followLoop == nil else { return }
        followLoop = Task { @MainActor [weak self] in
            while let self, !self.followPending.isEmpty {
                let step = self.followStep
                guard step < Self.followWaits.count else {
                    // the ones that came late get their last reads at the schedule's slowest pace
                    let whole = TimeInterval(Self.followWaits.reduce(0, +))
                    let late = self.followPending.filter { Date().timeIntervalSince(self.followAdded[$0] ?? .distantPast) < whole }
                    let given = self.followPending.subtracting(late)
                    if !given.isEmpty {
                        AppLog.log("[GiftRequests] %d pushed requests were never found in the pot's history", given.count)
                        for id in given { self.finishFollow(id, false) }
                    }
                    if late.isEmpty { break }
                    self.followStep = Self.followWaits.count - 1
                    continue
                }
                let wait = Self.followWaits[step]
                if wait > 0 {
                    let sleeper = Task { _ = try? await Task.sleep(nanoseconds: wait * 1_000_000_000) }
                    self.followSleep = sleeper
                    await sleeper.value
                    self.followSleep = nil
                }
                guard WalletManager.shared.currentWallet?.publicAddress.lowercased() == self.followAccount else {
                    self.finishAllFollows(false)
                    break
                }
                await self.refresh(force: true, scansGifts: false)
                for id in self.followPending where self.knows(id) { self.finishFollow(id, true) }
                self.followStep = step + 1
            }
            self?.followLoop = nil
        }
    }

    private func finishFollow(_ id: String, _ found: Bool) {
        followPending.remove(id)
        followAdded.removeValue(forKey: id)
        let waiters = followWaiters.removeValue(forKey: id) ?? []
        for waiter in waiters { waiter.resume(returning: found) }
    }

    private func finishAllFollows(_ found: Bool) {
        for id in followPending.union(followWaiters.keys) { finishFollow(id, found) }
    }

    /// A tapped request's notification: waits for `follow` to find it, at most `seconds`, so its chat can open. The
    /// reads go on past that (a limit on a wait is never a task group around the task, which waits for both).
    func waitForRequest(txId: String?, upTo seconds: Double) async {
        guard let id = txId?.lowercased(), !id.isEmpty else {
            await refresh(force: true, scansGifts: false)
            return
        }
        let reading = Task { await self.follow(txId: id) }
        let deadline = Date().addingTimeInterval(seconds)
        while !knows(id), Date() < deadline {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        _ = reading
    }

    /// The pot's coins, then any request not read yet. `force` reads again within the half minute.
    /// `scansGifts`: a forced read also looks for gifts at once; the Referral Link screen's beat reads the pot without it,
    /// so the 10-minute rule for people's histories holds (audit 2026-12-08-3 L20).
    func refresh(force: Bool = false, scansGifts: Bool = true) async {
        load()
        guard let owner = account else { return }
        await confirmQuantumSafe(owner)
        guard owner == account, let pot, let address = pot.address, let otherAddress = pot.other.address else { return }
        // a forced read (a push tapped) waits for one already running, then reads, never dropped: the asker's chat it opens
        // needs what's new (audit 2026-12-08-5 L23)
        if refreshingFor == owner {
            guard force else { return }
            for _ in 0..<80 where refreshingFor == owner { try? await Task.sleep(nanoseconds: 250_000_000) }
            guard refreshingFor != owner, owner == account else { return }
        }
        if !force, let lastRefresh, Date().timeIntervalSince(lastRefresh) < 30 { return }
        refreshingFor = owner
        defer {
            if refreshingFor == owner { refreshingFor = nil }
        }
        // the REST API alone is no read of the pot: nothing it says is stored (audit 2026-12-08-4 L7)
        // both pots: the one the link uses now and the other (version 1's Kaspa moves to version 2, `moveOver`)
        if let sourced = try? await NodePoolService.shared.getUtxosByAddressesSourced([address, otherAddress]), !sourced.fromRest, owner == account {
            let coins = sourced.utxos.filter { $0.scriptPublicKey == pot.lockingScript }
            let otherCoins = sourced.utxos.filter { $0.scriptPublicKey == pot.other.lockingScript }
            let ordinary = coins.filter { $0.covenantId == nil }
            let otherOrdinary = otherCoins.filter { $0.covenantId == nil }
            potSompi = (ordinary + otherOrdinary).reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            // the REST API alone can't say: the last answer stands (M12)
            if coins.isEmpty || !coins.allSatisfy(\.fromRest) { isTaking = coins.contains(where: pot.takesRequests) }
            if (potSompi ?? 0) > 0, UserDefaults.standard.string(forKey: Self.potKey(owner)) != address {
                UserDefaults.standard.set(address, forKey: Self.potKey(owner))
                Task { await PushNotificationManager.shared.updateWatchedAddresses() }
            }
            // the old pot's Kaspa, once the link is version 2's (owner, 2026-12-19): moved over whole, with the owner's key
            let otherWorth = otherOrdinary.filter { $0.amount >= 1_000_000 }
            if pot.version == 2, !otherWorth.isEmpty {
                await moveOver(otherWorth, from: pot.other, to: address, owner: owner)
            }
            // Kept as up to five coins (`GiftRequestPot.mostCoins`): each takes a request every ten minutes and can lose
            // MAX_FEE to spam each time, so five cap spam at about 1.8 KAS a day (owner, 2026-12-06; one coin before,
            // audit 2026-12-05-2 H1). Specks someone sends aren't worth their fee.
            let worth = ordinary.filter { $0.amount >= 1_000_000 }
            if let daa = await NodePoolService.shared.currentVirtualDaaScore(), owner == account {
                await keepCoins(worth, daa: daa, owner: owner, pot: pot)
            }
        }
        // only what's newer than the newest request known (with room for late blocks), after the first read
        // the newest block time actually read, not a request's date: one dated by this phone's clock (a spend not in a
        // block yet) could sit ahead of the chain and skip requests (audit 2026-12-07-3 L3)
        let newest = requests.map(\.at).max().map { UInt64(max(0, $0.timeIntervalSince1970) * 1000) }
        let from = readThrough ?? newest
        let stop = from.map { $0 > 900_000 ? $0 - 900_000 : 0 } ?? 0
        // up to 5,000 back: a spammed pot takes about 720 asks a day, so a week away reads in full (audit 2026-12-08-3 M10:
        // 1,000 lost every request older than the newest thousand); a read that stops there still says so in the log
        // both pots' histories: a request to either is one (version 1's from K before 5.6, K Android and K Desktop)
        // the first time, all of it: the notes of requests from before copies were told apart are only noted (audit 2027-01-01)
        let readFrom = sealsOwed ? 0 : stop
        let current = await ChatService.shared.fetchFullTransactionsResult(for: address, stopAtBlockTime: readFrom, pageSize: 50, maxTransactions: 5_000)
        let older = await ChatService.shared.fetchFullTransactionsResult(for: otherAddress, stopAtBlockTime: readFrom, pageSize: 50, maxTransactions: 5_000)
        let history = (transactions: current.transactions + older.transactions, complete: current.complete && older.complete,
                       hitCap: current.hitCap || older.hitCap)
        if history.hitCap { AppLog.log("[GiftRequests] pot history read stopped at 5,000 transactions; older requests unread") }
        guard owner == account, let key = WalletManager.shared.getPrivateKey() else { return }
        let potAddresses: Set<String> = [address.lowercased(), otherAddress.lowercased()]
        // a version 2 note is a box to the owner's quantum-safe key
        let quantumSafe = QuantumSafeAccount.keys().flatMap { keys in
            keys.account == owner.lowercased()
                ? QuantumSafeReader.Context(account: keys.account, keys: keys, privateKey: key, counterpart: nil) : nil
        }
        var known = Set(requests.map(\.id))
        var found: [Request] = []
        // a read that failed part way adds nothing and isn't counted: a request in the part it missed would be older
        // than the newest one added, and never read again (audit 2026-12-06 M5)
        if history.complete {
            lastRefresh = Date()
            if let latest = history.transactions.compactMap({ $0.blockTime }).max(), latest > (readThrough ?? 0) { readThrough = latest }
        }
        // Opened off the main actor, a hundred at a time, and what didn't open (spam, another network) isn't opened again
        // (audit 2026-12-10-2 L11).
        if unopenableOwner != owner {
            unopenableOwner = owner
            unopenable = []
            unopenableOrder = []
        }
        var read = Set(seals.map { String($0.prefix(64)) })
        if history.complete, sealsOwed {
            for tx in history.transactions.reversed() where tx.isAccepted != false
                && (known.contains(tx.transactionId) || deletedSet.contains(tx.transactionId) || (tx.blockTime.map { $0 < stop } ?? false)) {
                let seal = Self.sealEnd(tx.payload ?? "")
                if seal.count == 64, read.insert(seal).inserted { seals.append("\(seal) \(tx.transactionId)") }
            }
            sealsOwed = false
        }
        var asks: [KaspaFullTransactionResponse] = []
        for tx in history.transactions where history.complete && tx.isAccepted != false && !known.contains(tx.transactionId)
            && !deletedSet.contains(tx.transactionId) && !unopenable.contains(tx.transactionId)
            && (readFrom == stop || (tx.blockTime ?? .max) >= stop) {
            guard let input = (tx.inputs ?? []).first(where: { potAddresses.contains($0.previousOutpointAddress?.lowercased() ?? "") }),
                  GiftRequestPot.entry(signatureScriptHex: input.signatureScript ?? "") == .ask else { continue }
            asks.append(tx)
        }
        // oldest first: of two with the same note, the first is the one that was asked
        asks.sort { ($0.blockTime ?? .max) < ($1.blockTime ?? .max) }
        var start = 0
        while start < asks.count {
            let chunk = Array(asks[start..<min(start + 100, asks.count)])
            start += chunk.count
            // each note is signed for the pot it went to
            let asked = chunk.map { tx in
                (payload: tx.payload ?? "",
                 pot: (tx.inputs ?? []).first(where: { potAddresses.contains($0.previousOutpointAddress?.lowercased() ?? "") })?
                    .previousOutpointAddress?.lowercased() ?? address)
            }
            let notes = await Task.detached(priority: .userInitiated) {
                asked.map { GiftRequestNote.open(payloadHex: $0.payload, privateKey: key, pot: $0.pot, quantumSafe: quantumSafe) }
            }.value
            guard owner == account else { return }
            for (tx, note) in zip(chunk, notes) {
                guard let note else {
                    noteUnopenable(tx.transactionId)
                    continue
                }
                guard note.a != owner, !known.contains(tx.transactionId) else { continue }
                let seal = Self.sealEnd(tx.payload ?? "")
                guard read.insert(seal).inserted else {
                    noteUnopenable(tx.transactionId)
                    continue
                }
                seals.append("\(seal) \(tx.transactionId)")
                let at = Self.when(tx)
                found.append(Request(id: tx.transactionId, address: note.a, message: note.m, mark: note.d, at: at))
                known.insert(tx.transactionId)
            }
        }
        await fillGiftAmounts(owner: owner)
        // anything slow before rows are added re-checks the account (audit 2026-12-05-2 M8)
        guard owner == account else { return }
        if !found.isEmpty {
            // oldest first, so "Asked Before" marks the later ones
            for var request in found.sorted(by: { $0.at < $1.at }) {
                request.askedBefore = requests.contains { $0.at < request.at && ($0.address == request.address || $0.mark == request.mark) }
                // someone you blocked: set aside, and nothing rings (audit 2026-12-05-2 L12)
                if ChatService.shared.isChatBlocked(request.address) {
                    request.answer = .ignored
                    requests.append(request)
                    continue
                }
                // no row in Profile's bell: it's a message in their chat, and rings like one (owner, 2026-12-06)
                requests.append(request)
            }
            requests.sort { $0.at > $1.at }
            save()
        } else if history.complete {
            save()
        }
        // rows an older build put in the bell go (owner, 2026-12-06: a request is a chat, not a notification)
        let bellRows = GlobalNotificationCenter.shared.entries.map(\.id).filter { $0.hasPrefix("giftask-") }
        if !bellRows.isEmpty { GlobalNotificationCenter.shared.remove(ids: bellRows) }
        // a request in a chat that was deleted or blocked is set aside, and its history isn't read for a gift again
        // (audit 2026-12-07-2 L8)
        var setAside = false
        for index in requests.indices where requests[index].isWaiting {
            let asker = requests[index].address
            if ChatService.shared.isChatBlocked(asker) || ContactsManager.shared.isAddressDeleted(asker) {
                requests[index].answer = .ignored
                setAside = true
            }
        }
        if setAside { save() }
        // each one waiting is a message in the asker's chat (owner, 2026-12-06), which also rings like one; a request
        // from before this, or found while the chat list wasn't loaded, goes in on the next read
        for request in requests.reversed() where request.isWaiting && Date().timeIntervalSince(request.at) < 30 * 86_400 {
            GiftRequestChat.post(txId: request.id, with: request.address, message: request.message, at: request.at, isOutgoing: false)
        }
        await lookUpFacts(owner: owner)
        // up to 10 reads of people's histories: every 10 minutes at most, on a pot read every 2 (a forced read, as the
        // Referral Link screen or a push, looks at once)
        if (force && scansGifts) || lastGiftScan.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
            lastGiftScan = Date()
            await findGifts(owner: owner)
        }
    }

    /// The pot's coins into one, back to the pot, with the owner's key (`takeOut` to its own address).
    /// The pot as `coinCount` coins, touching as few that are ready as it can: Kaspa just added (or anything too small to
    /// take a request) is folded in, so the coins already ready keep their clocks and the link doesn't stop to wait.
    /// A pot already that many coins is left alone, so a split never splits again.
    private func keepCoins(_ coins: [UTXO], daa: UInt64, owner: String, pot: GiftRequestPot) async {
        // never while Take Out spends the same coins
        guard !isMerging, !isTakingOut, !coins.isEmpty else { return }
        // read from the REST API alone: nothing is spent on it (audit 2026-12-07-4 L2)
        guard !coins.contains(where: \.fromRest) else { return }
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        let target = GiftRequestPot.coinCount(for: total)
        let usable = coins.filter(pot.takesRequests)
        // left alone unless a coin can't take a request, there are too many, or clearly too few for its size: a split's
        // own fee can't set off another split
        guard usable.count < coins.count || coins.count > GiftRequestPot.mostCoins || coins.count < target - 1 else { return }
        let isReady = { (coin: UTXO) in daa >= coin.blockDaaScore + GiftRequestPot.gap + 1 }
        // kept as they are: ready coins that can take a request, the largest first
        var keep = usable.filter(isReady).sorted { $0.amount > $1.amount }
        let kept = Set(keep.map { "\($0.outpoint.transactionId):\($0.outpoint.index)" })
        var redo = coins.filter { !kept.contains("\($0.outpoint.transactionId):\($0.outpoint.index)") }
        if redo.isEmpty {
            // every coin ready but too few of them (a pot from before, as one coin): split once, a 10-minute wait once
            guard keep.count < target else { return }
            redo = keep
            keep = []
        }
        // too many kept: the smallest join the ones being redone
        while keep.count > target - 1, !keep.isEmpty { redo.append(keep.removeLast()) }
        var parts = 1
        func plan() {
            parts = max(1, target - keep.count)
            let redoTotal = redo.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            while parts > 1, redoTotal / UInt64(parts) < GiftRequestPot.least * 3 / 2 { parts -= 1 }
        }
        plan()
        // One coin made into one coin changes nothing, and re-spent on every check it burned itself away and never let
        // the big coin split (audit 2026-12-07 M2): a lone small coin joins the largest kept one, and they split together.
        if redo.count == 1, parts == 1 {
            guard !keep.isEmpty else { return }
            redo.append(keep.removeFirst())
            plan()
        }
        // An older K merges the pot into one coin and this one splits it again: each round costs two fees and resets every
        // coin's clock. A split goes at most once in six hours per pot, so the two can't keep the link busy (audit
        // 2026-12-07 M3).
        let splitKey = "kachat_gift_request_pot_split_at_\(owner.lowercased())"
        if parts > 1, Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: splitKey) < 6 * 3600 {
            guard redo.count > 1 else { return }
            parts = 1
        }
        guard let key = WalletManager.shared.getPrivateKey() else { return }
        isMerging = true
        defer { isMerging = false }
        // fewer parts if the network's limit on small outputs won't take this many
        var transaction: KaspaRpcTransaction?
        while transaction == nil, parts >= 1 {
            transaction = try? pot.rebuild(coins: Array(redo.prefix(40)), into: parts, privateKey: key)
            if transaction == nil { parts -= 1 }
        }
        // and never a lone coin into one coin, whatever the steps down above left (M2)
        guard let transaction, owner == account, !(redo.count == 1 && parts == 1) else { return }
        AddressActivityNotifier.shared.markOwnTransaction(KasiaTransactionBuilder.computeTransactionId(transaction))
        // never into a node's orphan pool (audit 2026-12-10-2 L7)
        if (try? await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false, escalateOrphan: false)) != nil, parts > 1 {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: splitKey)
        }
    }

    /// Version 1's Kaspa into version 2 (owner, 2026-12-19): taken out whole with the owner's key, to the new pot, where
    /// `keepCoins` splits it. Never beside a rebuild or Take Out; a try that fails is tried again on the next read.
    private func moveOver(_ coins: [UTXO], from old: GiftRequestPot, to address: String, owner: String) async {
        guard !isMerging, !isTakingOut, !coins.contains(where: \.fromRest), let key = WalletManager.shared.getPrivateKey() else { return }
        isMerging = true
        defer { isMerging = false }
        guard let transaction = try? old.takeOut(coins: Array(coins.prefix(40)), to: address, privateKey: key), owner == account else { return }
        let id = KasiaTransactionBuilder.computeTransactionId(transaction)
        AddressActivityNotifier.shared.markOwnTransaction(id)
        if (try? await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false, escalateOrphan: false)) != nil {
            AppLog.log("[GiftRequests] the old pot's Kaspa moved to the quantum-safe one: %@", String(id.prefix(12)))
        }
    }

    /// Gifted on another device (K Desktop, another phone): read from the chain, so every device's card says so (owner,
    /// 2026-12-07, "on both", as K Desktop d8f1b44). For requests still waiting and under 30 days old, at most 10 people a
    /// read: their newest 20 transactions, and a payment is one spending any of this account's addresses with something
    /// paid to them. Oldest first, each payment answers the newest still-waiting request of theirs made before it, once.
    /// Ignored stays per device: nothing on the network says it.
    private func findGifts(owner: String) async {
        let used = Set(requests.compactMap { request -> String? in
            if case .gifted(_, let txId?) = request.answer { return txId.lowercased() }
            return nil
        })
        // ten a scan: askers with a username first, then the rest in turn, so a burst of requests from throwaway
        // accounts never keeps the real ones from being checked (audit 2026-12-07-2 L9)
        var named: [String] = []
        var others: [String] = []
        for request in requests where request.isWaiting && Date().timeIntervalSince(request.at) < 30 * 86_400 {
            let address = request.address.lowercased()
            if named.contains(address) || others.contains(address) { continue }
            if request.username != nil { named.append(address) } else { others.append(address) }
        }
        if !others.isEmpty {
            let start = giftScanTurn % others.count
            others = Array(others[start...] + others[..<start])
            giftScanTurn += 10
        }
        let people = Array((named + others).prefix(10))
        guard !people.isEmpty else { return }
        let mine = WalletManager.shared.ownAddressSetLowercased()
        guard !mine.isEmpty else { return }
        var gifted: [String] = []
        for person in people {
            let history = await ChatService.shared.fetchFullTransactionsResult(for: person, pageSize: 20, maxTransactions: 20)
            guard owner == account else { return }
            let payments: [(txId: String, sompi: UInt64, at: Date)] = history.transactions.compactMap { tx in
                // a plain payment, never a message, handshake, tip or anything else with K's payload that pays them
                // too (audit 2026-12-07-2 M8)
                guard tx.isAccepted != false, Self.isPlainPayment(tx), !used.contains(tx.transactionId.lowercased()),
                      (tx.inputs ?? []).contains(where: { mine.contains($0.previousOutpointAddress?.lowercased() ?? "") }) else { return nil }
                let sompi = tx.outputs.filter { $0.scriptPublicKeyAddress?.lowercased() == person }
                    .reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
                guard sompi > 0 else { return nil }
                return (tx.transactionId.lowercased(), sompi, Self.when(tx))
            }.sorted { $0.at < $1.at }
            if answer(person, with: payments) { gifted.append(person) }
        }
        guard !gifted.isEmpty, owner == account else { return }
        save()
        // gifted: their chat leaves Message & Gift Requests, as a gift from this device does; never one deleted or
        // blocked, which accepting would bring back (audit 2026-12-07-2 L8)
        for person in Set(gifted) where Self.mayAccept(person) { ChatService.shared.acceptChat(person) }
    }

    /// Payments to `person`, oldest first: each answers the newest still-waiting request of theirs made before it, and a
    /// transaction already answering one is never used again. True when something was marked (not saved).
    private func answer(_ person: String, with payments: [(txId: String, sompi: UInt64, at: Date)]) -> Bool {
        let person = person.lowercased()
        var used = Set(requests.compactMap { request -> String? in
            if case .gifted(_, let txId?) = request.answer { return txId.lowercased() }
            return nil
        })
        var marked = false
        for payment in payments.sorted(by: { $0.at < $1.at }) where used.insert(payment.txId.lowercased()).inserted {
            guard let at = requests.indices
                .filter({ requests[$0].isWaiting && requests[$0].address.lowercased() == person && requests[$0].at <= payment.at })
                .max(by: { requests[$0].at < requests[$1].at }) else { continue }
            requests[at].answer = .gifted(sompi: payment.sompi, txId: payment.txId.lowercased())
            marked = true
        }
        return marked
    }

    /// A payment of this account's to `person` was just filed in their chat (a gift from another device, read back): their
    /// waiting request reads Gifted at once rather than at the next scan (K Desktop 14055b4). Its amount, when not known,
    /// comes from their history (`fillGiftAmounts`).
    /// Someone's request is waiting here: what's worth a read before `noteGift`.
    func hasWaitingRequest(from person: String) -> Bool {
        load()
        let person = person.lowercased()
        return requests.contains { $0.isWaiting && $0.address.lowercased() == person }
    }

    func noteGift(to person: String, txId: String, sompi: UInt64 = 0, at: Date) {
        load()
        guard account != nil, requests.contains(where: { $0.isWaiting && $0.address.lowercased() == person.lowercased() }) else { return }
        guard answer(person, with: [(txId, sompi, at)]) else { return }
        save()
        if Self.mayAccept(person) { ChatService.shared.acceptChat(person.lowercased()) }
    }

    /// Neither blocked nor deleted: accepting lifts both.
    private static func mayAccept(_ person: String) -> Bool {
        !ChatService.shared.isChatBlocked(person) && !ContactsManager.shared.isAddressDeleted(person)
    }

    /// A transaction's time: its block's, else its accepting block's, else now. The REST API reads 0 for one not in a
    /// block yet, and a request dated 1970 was never shown (audit 2026-12-07-2 M5).
    static func when(_ tx: KaspaFullTransactionResponse) -> Date {
        let floor: UInt64 = 1_262_304_000_000
        let ms = [tx.blockTime, tx.acceptingBlockTime].compactMap { $0 }.first { $0 > floor }
        return ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? Date()
    }

    /// No payload, or a K payment's (`kchat:1:pay:`, `ciph_msg:1:pay:`, `ciph_msg:pay:`).
    private static func isPlainPayment(_ tx: KaspaFullTransactionResponse) -> Bool {
        guard let hex = tx.payload, !hex.isEmpty else { return true }
        guard let bytes = Data(hexString: String(hex.prefix(32))) else { return false }
        let text = String(decoding: bytes, as: UTF8.self)
        return ["kchat:1:pay:", "ciph_msg:1:pay:", "ciph_msg:pay:"].contains { text.hasPrefix($0) }
    }

    /// Who asked: a username confirmed on chain, and whether the address had anything before asking. Once per request.
    private func lookUpFacts(owner: String) async {
        var changed = false
        // at most 10 a pass, the newest first: under spam every refresh walked them all, holding the next one back (audit
        // 2026-12-08-5 L24)
        // one whose read came back incomplete waits half an hour before its next (audit 2026-12-21 L-Gifts)
        let unchecked = requests.filter { $0.isWaiting && $0.factsChecked != true && mayReadHistory("facts:" + $0.id) }
            .sorted { $0.at > $1.at }.prefix(10)
        for request in unchecked {
            historyReadAt["facts:" + request.id] = Date()
            let name = await KachatNamesRegistry.shared.verifiedUsername(address: request.address)
            let history = await ChatService.shared.fetchFullTransactionsResult(for: request.address, pageSize: 20, maxTransactions: 20)
            guard owner == account, let at = requests.firstIndex(where: { $0.id == request.id }) else { return }
            requests[at].username = name
            let before = history.transactions.filter { ($0.blockTime ?? .max) < UInt64(request.at.timeIntervalSince1970 * 1000) }
            // nothing before asking counts only when the read reached their oldest (Desktop's audit 2026-12-07 M13)
            if !before.isEmpty { requests[at].isNewAccount = false } else if history.complete && !history.hitCap { requests[at].isNewAccount = true }
            requests[at].factsChecked = history.complete || !before.isEmpty
            changed = true
        }
        if changed { save() }
    }

    /// When each request's history was last read for its facts or its gift's amount (in memory): at most every half hour,
    /// not on every pot read (audit 2026-12-21 L-Gifts).
    private var historyReadAt: [String: Date] = [:]
    private func mayReadHistory(_ key: String) -> Bool {
        historyReadAt[key].map { Date().timeIntervalSince($0) > 30 * 60 } ?? true
    }

    /// A gift sent through Send Kaspa is known by its transaction: how much it gave, once the network has it.
    private func fillGiftAmounts(owner: String) async {
        var changed = false
        // a week at most: a gift that never shows in their newest 20 isn't read again every two minutes for good
        // (audit 2026-12-07 L8)
        for request in requests where Date().timeIntervalSince(request.at) < 7 * 86_400 {
            guard case .gifted(let sompi, let txId?) = request.answer, sompi == 0, mayReadHistory("gift:" + request.id) else { continue }
            historyReadAt["gift:" + request.id] = Date()
            let history = await ChatService.shared.fetchFullTransactionsResult(for: request.address, pageSize: 20, maxTransactions: 20)
            guard owner == account, let tx = history.transactions.first(where: { $0.transactionId == txId }),
                  let at = requests.firstIndex(where: { $0.id == request.id }) else { continue }
            let given = tx.outputs.filter { $0.scriptPublicKeyAddress?.lowercased() == request.address }.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            if given > 0 {
                requests[at].answer = .gifted(sompi: given, txId: txId)
                changed = true
            }
        }
        if changed, owner == account { save() }
    }

    /// Raise the Fee replaced a gift's payment (`SlowSends.follow`): the request it answered names the try that counts,
    /// at its amount (audit 2026-12-21).
    func sendReplaced(old: String, new: String, sompi: UInt64) {
        load()
        let old = old.lowercased()
        var changed = false
        for at in requests.indices {
            guard case .gifted(_, let txId?) = requests[at].answer, txId.lowercased() == old else { continue }
            requests[at].answer = .gifted(sompi: sompi, txId: new.lowercased())
            changed = true
        }
        if changed { save() }
    }

    /// A gift's payment the network dropped: the request it answered waits again (audit 2026-12-21 review).
    func sendDropped(_ txIds: [String]) {
        load()
        let dropped = Set(txIds.map { $0.lowercased() })
        var changed = false
        for at in requests.indices {
            guard case .gifted(_, let txId?) = requests[at].answer, dropped.contains(txId.lowercased()) else { continue }
            requests[at].answer = .waiting
            changed = true
        }
        if changed { save() }
    }

    func answer(_ id: String, _ answer: Request.Answer) {
        guard let at = requests.firstIndex(where: { $0.id == id }) else { return }
        requests[at].answer = answer
        save()
    }

    /// Everything in the pot to the Chatting Address, 40 coins a transaction (audit 2026-12-05-2 L3): the link stops
    /// taking requests. What's left is read again after, never assumed.
    func takeOut() async throws {
        load()
        guard let owner = account, let current = pot, let key = WalletManager.shared.getPrivateKey() else {
            throw GiftRequestAsker.Failure.signedOut
        }
        // one at a time, and never racing the pot's own rebuild for the same coins: a second tap does nothing, and a
        // rebuild already going is waited for, up to 30 s (Desktop's and Android's audits 2026-12-07)
        guard !isTakingOut else { return }
        isTakingOut = true
        defer { isTakingOut = false }
        for _ in 0..<60 where isMerging { try await Task.sleep(nanoseconds: 500_000_000) }
        guard !isMerging, owner == account else { throw GiftRequestAsker.Failure.busy }
        var spent = Set<String>()
        // both pots: what's left in version 1 comes out too
        for pot in [current, current.other] {
        guard let address = pot.address else { continue }
        for _ in 0..<5 {
            let sourced = try await NodePoolService.shared.getUtxosByAddressesSourced([address])
            // no node answered: said so, never a Take Out that moved nothing and reported success (M12); once something
            // went, a later REST-only read just ends it, never a failure for what succeeded (audit 2026-12-08-4 L8)
            if sourced.fromRest {
                if spent.isEmpty { throw KasiaError.networkError(ChatService.noNodeAnsweredMessage) }
                break
            }
            let read = sourced.utxos.filter { $0.scriptPublicKey == pot.lockingScript }
            let coins = Array(read
                .filter { $0.isPlainSpendable && !spent.contains($0.outpoint.transactionId + ":\($0.outpoint.index)") }
                .sorted { $0.amount > $1.amount }
                .prefix(40))
            guard !coins.isEmpty, owner == account else { break }
            let transaction = try pot.takeOut(coins: coins, to: owner, privateKey: key)
            AddressActivityNotifier.shared.markOwnTransaction(KasiaTransactionBuilder.computeTransactionId(transaction))
            do {
                // Take Out: Kaspa leaves the pot, so an unknown outcome remembers its coins; never an orphan
                // (audit 2026-12-10-2 L7)
                _ = try await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false, escalateOrphan: false,
                                                                      marksUnknownOutcome: true)
            } catch {
                guard ChatService.shared.acceptedTransactionId(from: error) != nil else { throw error }
            }
            for coin in coins { spent.insert(coin.outpoint.transactionId + ":\(coin.outpoint.index)") }
        }
        }
        guard owner == account else { return }
        // what went is gone from it: unknown until a node reads it again, never the figure from before (audit 2026-12-08-5
        // L21)
        if !spent.isEmpty {
            potSompi = nil
            isTaking = false
        }
        lastRefresh = nil
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        await refresh(force: true)
    }

    /// A send into the pot just went out: its balance again shortly (and its coins made one).
    func addedToPot() {
        lastRefresh = nil
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await refresh(force: true)
        }
    }
}

// MARK: - In the chat list

/// A gift request as a message in a 1:1 chat (owner, 2026-12-06: "it is them chatting with you already"). On the owner's
/// side the asker joins Chats with their message and a Send a Gift button; on the asker's side the owner's chat shows what
/// they asked. Nothing is sent for it: the row's txid is the request's own, and only this phone knows the row is one
/// (`kachat_gift_request_rows_v1_<wallet>`). A gift is the chat's own Send KAS (any From address; the payment notice shows
/// it to them either way).
///
/// The owner's side isn't accepted (audit 2026-12-07 M1): an ask costs the asker nothing, so the asker is added as an
/// auto-added contact and the request lands in Message Requests (owner, 2026-12-07), shown even with Who Can Message on
/// usernames only (`ChatService.isHiddenRequest`); Send a Gift, a reply or Accept moves it to Chats. Until then it's a
/// stranger to the push extension and the push registration (`isUnansweredRequestChat`). A deleted or blocked chat never
/// comes back for a request.
@MainActor
enum GiftRequestChat {
    enum Card: Equatable {
        /// Yours, as the asker, gone out.
        case asked
        /// Yours, waiting for the pot's turn (when, nil while it's being sent): the countdown is in the chat, not a toast
        /// (owner, 2026-12-06).
        case sending(Date?)
        /// Yours, kept: it goes the next time K opens.
        case later
        /// Yours, and it can't go: why.
        case failed(String)
        /// The owner's, unanswered: what K knows of who asked (audit 2026-12-07 M5).
        case waiting(Facts)
        case gifted(sompi: UInt64)
        case ignored
        /// A gift or invite between two people, on either side (owner, 2026-12-07): "Sent you a gift: 5 KAS",
        /// "Opened your gift: 5 KAS", "Invited you to K.", "Joined K with your invite." Its symbol; the row's text says it.
        case note(String)
    }

    /// What K knows of who asked, shown on the owner's card.
    struct Facts: Equatable {
        var username: String?
        var isNewAccount: Bool?
        var askedBefore = false
    }

    private static var loadedFor: String?
    private static var ids = Set<String>()
    /// The same ids, oldest first: what's kept is the newest 2,000 (audit 2026-12-07 L6: a Set's order is arbitrary).
    private static var order: [String] = []
    /// Rows that can't go and why, in memory: never read from the defaults in a row's body (audit 2026-12-07 L7).
    private static var failures: [String: String] = [:]
    /// The asker's row whose request waits for the next time K opens.
    private static var laterRow: String?
    /// Gift and invite rows (`postNote`): their symbol, by row id.
    private static var notes: [String: String] = [:]
    private static var redating = false

    static func key(_ wallet: String) -> String { "kachat_gift_request_rows_v1_\(wallet.lowercased())" }
    static func failedKey(_ wallet: String) -> String { "kachat_gift_request_rows_failed_v1_\(wallet.lowercased())" }
    static func notesKey(_ wallet: String) -> String { "kachat_gift_rows_notes_v1_\(wallet.lowercased())" }
    static func quietKey(_ wallet: String) -> String { "kachat_gift_rows_quiet_v1_\(wallet.lowercased())" }
    /// Rows filed read (`quiet`): never counted unread when a chat loads, so no read cursor has to move past them (audit
    /// 2026-12-07-4 L10: moving it marked real messages still syncing as read).
    private static var quietIds = Set<String>()

    /// `quietIds` for a chat's load, read once for all its rows.
    static var quietSet: Set<String> {
        load()
        return quietIds
    }

    /// The signed-in account's address as last read, so `load()` doesn't lowercase it for every row drawn (audit
    /// 2026-12-07-3 L8).
    private static var lastWalletRaw: String?

    private static func load() {
        let raw = WalletManager.shared.currentWallet?.publicAddress
        if raw == lastWalletRaw, loadedFor != nil || raw == nil { return }
        lastWalletRaw = raw
        let wallet = raw?.lowercased()
        guard wallet != loadedFor else { return }
        loadedFor = wallet
        trimFoundNothingAt = nil
        order = wallet.map { UserDefaults.standard.stringArray(forKey: key($0)) ?? [] } ?? []
        ids = Set(order)
        failures = wallet.flatMap { UserDefaults.standard.dictionary(forKey: failedKey($0)) as? [String: String] } ?? [:]
        laterRow = wallet.flatMap { me in
            GiftRequestAsker.pending(for: me).map { askId(account: me, owner: $0.owner, message: $0.message) }
        }
        notes = wallet.flatMap { UserDefaults.standard.dictionary(forKey: notesKey($0)) as? [String: String] } ?? [:]
        quietIds = Set(wallet.flatMap { UserDefaults.standard.stringArray(forKey: quietKey($0)) } ?? [])
    }

    /// Log Out, a switch and Delete Account: read again for whoever signs in next (audit 2026-12-07 M4).
    static func reset() {
        loadedFor = nil
        lastWalletRaw = nil
        ids = []
        order = []
        failures = [:]
        laterRow = nil
        notes = [:]
        quietIds = []
    }

    /// Some chat of this account holds one.
    static var hasAny: Bool {
        load()
        return !ids.isEmpty
    }

    /// The asker's row for a request: made when it's asked, before it goes out (its transaction isn't known until then),
    /// the same for a request resumed later.
    static func askId(account: String, owner: String, message: String) -> String {
        let data = Data("kachat-giftask-row:\(account.lowercased()):\(owner.lowercased()):\(message)".utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// An asked request that can't go: its row says why from now on. Filed under the account that asked, whoever is
    /// signed in when it fails (audit 2026-12-07 M7).
    static func markFailed(_ txId: String, why: String, account: String) {
        load()
        let account = account.lowercased()
        let id = txId.lowercased()
        var failed = UserDefaults.standard.dictionary(forKey: failedKey(account)) as? [String: String] ?? [:]
        failed[id] = why
        UserDefaults.standard.set(failed, forKey: failedKey(account))
        if account == loadedFor { failures[id] = why }
    }

    /// The request went out after all: an old failure on its row goes (audit 2026-12-07 M7).
    static func clearFailure(_ txId: String, account: String) {
        load()
        let account = account.lowercased()
        let id = txId.lowercased()
        var failed = UserDefaults.standard.dictionary(forKey: failedKey(account)) as? [String: String] ?? [:]
        guard failed.removeValue(forKey: id) != nil else { return }
        UserDefaults.standard.set(failed, forKey: failedKey(account))
        if account == loadedFor { failures[id] = nil }
    }

    /// The signed-in account's waiting request changed (`GiftRequestAsker.setPending`).
    static func pendingChanged(_ pending: GiftRequestAsker.Pending?, account: String) {
        load()
        guard account.lowercased() == loadedFor else { return }
        laterRow = pending.map { askId(account: account, owner: $0.owner, message: $0.message) }
    }

    static func contains(_ txId: String) -> Bool {
        load()
        guard !ids.isEmpty else { return false }
        // rows' ids are lowercase hex already: lowercased only when that misses
        return ids.contains(txId) || ids.contains(txId.lowercased())
    }

    /// Every row id K made for this account.
    static var allIds: Set<String> {
        load()
        return ids
    }

    /// A chat holding only rows K made (requests and gift or invite notes) among what came from them.
    static func isOnlyLocalRows(_ conversation: Conversation) -> Bool {
        load()
        guard !ids.isEmpty else { return false }
        let incoming = conversation.messages.lazy.filter { !$0.isOutgoing }
        guard !incoming.isEmpty else { return false }
        return incoming.allSatisfy { ids.contains($0.txId.lowercased()) }
    }

    /// The owner ignored this request.
    static func isIgnoredRequest(_ txId: String) -> Bool {
        guard contains(txId) else { return false }
        let id = txId.lowercased()
        guard let request = GiftRequestManager.shared.currentRequests().first(where: { $0.id.lowercased() == id }) else { return false }
        if case .ignored = request.answer { return true }
        return false
    }

    /// The chat holds someone's request that nobody gifted or ignored yet: shown whatever Who Can Message says, as the
    /// referral link invites exactly them; their other messages stay as quiet as any stranger's (audit 2026-12-07-4 M2).
    static func holdsWaitingRequest(_ conversation: Conversation) -> Bool {
        load()
        guard !ids.isEmpty else { return false }
        let rows = conversation.messages.filter { message in
            guard !message.isOutgoing else { return false }
            let id = message.txId.lowercased()
            return ids.contains(id) && notes[id] == nil
        }
        guard !rows.isEmpty else { return false }
        let requests = GiftRequestManager.shared.currentRequests()
        return rows.contains { row in
            let id = row.txId.lowercased()
            guard let request = requests.first(where: { $0.id.lowercased() == id }) else {
                // trimmed from the record once answered: not waiting (audit 2026-12-08-6 L27)
                return GiftRequestManager.shared.droppedAnswer(id) == nil
            }
            if case .waiting = request.answer { return true }
            return false
        }
    }

    /// What the row shows, nil for any other message.
    static func card(for message: ChatMessage) -> Card? {
        guard contains(message.txId) else { return nil }
        let id = message.txId.lowercased()
        if let icon = notes[id] { return .note(icon) }
        if message.isOutgoing {
            let countdown = GiftRequestCountdown.shared
            if countdown.rowId == id, countdown.account == loadedFor, let phase = countdown.phase {
                switch phase {
                case .waiting(let at): return .sending(at)
                case .sent: return .asked
                case .later: return .later
                case .failed(let why): return .failed(why)
                }
            }
            if let why = failures[id] { return .failed(why) }
            // kept for the next time K opens: never "Sent" before it went (audit 2026-12-07 M6)
            if laterRow == id { return .later }
            return .asked
        }
        // this account's list, not the last one's right after a switch (audit 2026-12-07-3 L8), read without loading
        // in a view's body (audit 2026-12-07-4 L7)
        let request = GiftRequestManager.shared.currentRequests().first { $0.id.lowercased() == id }
        // answered, then trimmed from the record: still drawn as it was answered (L27)
        if request == nil, let dropped = GiftRequestManager.shared.droppedAnswer(id) {
            return dropped == 0 ? .ignored : .gifted(sompi: dropped)
        }
        switch request?.answer {
        case .gifted(let sompi, _): return .gifted(sompi: sompi)
        case .ignored: return .ignored
        default:
            return .waiting(Facts(username: request?.username, isNewAccount: request?.isNewAccount,
                                  askedBefore: request?.askedBefore ?? false))
        }
    }

    /// The text a request with no message of its own reads as (the chat list's preview and the banner too).
    static func bareText(isOutgoing: Bool) -> String {
        AppLocalization.string(isOutgoing ? "You asked for a gift." : "Asked you for a gift.")
    }

    /// A chat that's only a request nobody answered yet: in the chat list, but a stranger everywhere else (the push
    /// extension, Who Can Message, the push registration) until the owner gifts or writes back (audit 2026-12-07 M1).
    static func isUnansweredRequestChat(_ conversation: Conversation, contact: Contact, accepted: Bool) -> Bool {
        guard !accepted, contact.isAutoAdded, !contact.hasSentOutgoingMessage, hasAny else { return false }
        if conversation.messages.contains(where: \.isOutgoing) { return false }
        return conversation.messages.contains { ids.contains($0.txId.lowercased()) }
    }

    /// The request in `address`'s chat, once. Someone blocked, or a chat deleted (ever: a request never brings one back,
    /// audit 2026-12-07 M1), stays that way.
    /// A gift or invite in the chat with whoever gave it or opened it (owner, 2026-12-07): `accepted` for the one who
    /// opened it (they chose to: the giver's chat joins Chats), not for the giver (whoever opened it lands in Message & Gift
    /// Requests, as a request does). `id` is the opening's transaction, or a stable hash of it.
    /// `quiet`: read, with no banner (the opener's own note: they just did it, audit 2026-12-07-2 L2).
    static func postNote(id: String, with address: String, text: String, icon: String, at: Date, accepted: Bool, quiet: Bool = false) {
        guard !WalletOnly.isOn else { return }
        load()
        guard let account = loadedFor, !ids.contains(id.lowercased()) else { return }
        notes[id.lowercased()] = icon
        UserDefaults.standard.set(notes, forKey: notesKey(account))
        post(txId: id, with: address, message: text, at: at, isOutgoing: false, accepted: accepted, quiet: quiet)
        // not posted after all (a deleted or blocked chat): no stray symbol kept
        if !ids.contains(id.lowercased()) {
            notes[id.lowercased()] = nil
            UserDefaults.standard.set(notes, forKey: notesKey(account))
        }
    }

    /// Notes filed at the epoch by an earlier build (a spend's 0 block time): dated now, once per account, once K has
    /// the chats (audit 2026-12-07-2 L4: it scanned every chat on every run).
    static func redateEpochNotes() {
        load()
        guard let account = loadedFor, !notes.isEmpty else { return }
        let done = "kachat_gift_notes_redated_v1_\(account)"
        guard !UserDefaults.standard.bool(forKey: done), !ChatService.shared.conversations.isEmpty, !redating else { return }
        redating = true
        let ids = Set(notes.keys)
        Task {
            // done only once it ran: a message key not there yet tries again next time (audit 2026-12-07-3 L7)
            if await ChatService.shared.redateEpochRows(ids) { UserDefaults.standard.set(true, forKey: done) }
            redating = false
        }
    }

    /// A stable row id for something with no transaction of its own here (an invite opened on this phone).
    static func noteId(_ text: String) -> String {
        SHA256.hash(data: Data("kachat-gift-note:\(text.lowercased())".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func post(txId: String, with address: String, message: String, at: Date, isOutgoing: Bool, accepted: Bool? = nil, quiet: Bool = false) {
        load()
        guard let me = WalletManager.shared.currentWallet?.publicAddress, let account = loadedFor else { return }
        let id = txId.lowercased()
        let address = address.lowercased()
        guard !ids.contains(id), address != account else { return }
        // a time from before K existed is a missing one (the REST API's 0): now
        let at = at.timeIntervalSince1970 > 1_262_304_000 ? at : Date()
        let ms = UInt64(max(0, at.timeIntervalSince1970) * 1000)
        guard !ChatService.shared.isChatBlocked(address), !ContactsManager.shared.isAddressDeleted(address),
              !ContactsManager.shared.isDeletedAsOf(address, txId: id, blockTime: Int64(ms)) else { return }
        // a row deleted on its own stays deleted, and isn't tried again
        if DeletedMessageLog.contains(id, kind: .chat) {
            remember(id, account: account)
            return
        }
        // the owner's side is an auto-added stranger, never a deliberate add (which lifts tombstones) and never accepted;
        // the asker's side is the chat they chose to ask in
        let accept = accepted ?? isOutgoing
        guard (try? ContactsManager.shared.addContact(address: address, alias: "", isAutoAdded: !accept)) != nil else { return }
        if accept { ChatService.shared.acceptChat(address) }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let row = ChatMessage(
            txId: id,
            senderAddress: isOutgoing ? me : address,
            receiverAddress: isOutgoing ? address : me,
            content: trimmed.isEmpty ? bareText(isOutgoing: isOutgoing) : trimmed,
            timestamp: at,
            blockTime: ms,
            isOutgoing: isOutgoing,
            messageType: .contextual,
            deliveryStatus: .sent
        )
        // recorded first: a card needs it the moment the row draws
        remember(id, account: account)
        ChatService.shared.insertLocalRow(row, contactAddress: address, quiet: quiet)
        // a reaction that named it before it landed (its txid can be watched for) goes (audit 2026-12-08 L24)
        if ChatService.shared.reactionsByTxId[id] != nil { ChatService.shared.reactionsByTxId[id] = nil }
        // the row didn't land (the store refused it): tried again on the next read (audit 2026-12-07 M4)
        guard ChatService.shared.conversations.contains(where: {
            $0.contact.address.lowercased() == address && $0.messages.contains { $0.txId.lowercased() == id }
        }) else {
            forget(id, account: account)
            return
        }
        if quiet, quietIds.insert(id).inserted {
            UserDefaults.standard.set(Array(quietIds), forKey: quietKey(account))
        }
        ChatService.shared.saveMessages()
    }

    private static var trimming = false
    /// How many ids there were when a trim last found nothing it could drop: the next try waits for 200 more, never one
    /// per new row (audit 2026-12-08-2 L20).
    private static var trimFoundNothingAt: Int?

    private static func remember(_ id: String, account: String) {
        guard ids.insert(id).inserted else { return }
        order.append(id)
        // past the cap, only ids whose rows no chat holds any more go, the oldest first: a dropped id left its row
        // answerable, dating chats and lost to a wipe (audit 2026-12-07-4 L8)
        if order.count > 5_000, !trimming, order.count >= (trimFoundNothingAt ?? 0) + 200 || trimFoundNothingAt == nil {
            // held in memory, or still stored (a row outside the memory window counts too; audit 2026-12-08 L23)
            trimming = true
            let candidates = Array(order.prefix(order.count - 4_500))
            Task { @MainActor in
                defer { trimming = false }
                let inMemory = Set(ChatService.shared.conversations.lazy.flatMap(\.messages).map { $0.txId.lowercased() })
                // an unreadable store says nothing about which rows are gone (audit 2026-12-08-2 L20)
                guard let stored = await ChatService.shared.messageStore.existingTxIds(candidates.filter { !inMemory.contains($0) }),
                      loadedFor == account else {
                    trimFoundNothingAt = order.count
                    return
                }
                let drop = Set(candidates.filter { !inMemory.contains($0) && !stored.contains($0) })
                guard !drop.isEmpty else {
                    trimFoundNothingAt = order.count
                    return
                }
                trimFoundNothingAt = nil
                ids.subtract(drop)
                order.removeAll { drop.contains($0) }
                UserDefaults.standard.set(order, forKey: key(account))
            }
        }
        UserDefaults.standard.set(order, forKey: key(account))
    }

    private static func forget(_ id: String, account: String) {
        guard ids.remove(id) != nil else { return }
        order.removeAll { $0 == id }
        UserDefaults.standard.set(order, forKey: key(account))
    }
}

/// What the open chat redraws for: the owner's answers to requests, published only when one changes, so a pot read
/// every two minutes doesn't redraw every open chat (audit 2026-12-07 L7).
@MainActor
final class GiftRequestCards: ObservableObject {
    static let shared = GiftRequestCards()
    @Published private(set) var revision = 0
    private var last: [String: String] = [:]

    func note(_ requests: [GiftRequestManager.Request]) {
        let now = Dictionary(requests.map { ($0.id.lowercased(), "\($0.answer)|\($0.username ?? "")|\(String(describing: $0.isNewAccount))|\($0.askedBefore)") },
                             uniquingKeysWith: { a, _ in a })
        guard now != last else { return }
        last = now
        revision &+= 1
    }

    func reset() {
        last = [:]
        revision &+= 1
    }
}
