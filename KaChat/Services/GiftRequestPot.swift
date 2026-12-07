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

    /// What one request may cost the pot at most, how often each coin can be asked with (DAA score, ten a second), and
    /// the least a request leaves on a coin: all as the contract has them.
    static let maxFee: UInt64 = 250_000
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

    init?(owner: Data) {
        guard owner.count == 32 else { return nil }
        self.owner = owner
    }

    /// The pot of whoever's chatting address this is.
    init?(ownerAddress: String) {
        guard let parsed = KaspaAddress(address: ownerAddress.lowercased()), parsed.type == .pubKey else { return nil }
        self.init(owner: parsed.payload)
    }

    var ownerAddress: String { KaspaAddress(hrp: KachatNamesService.addressPrefix, type: .pubKey, payload: owner).address }
    var redeem: Data { Self.head + owner + Self.tail }
    var lockingScript: Data { KachatNames.Codec.p2shScript(redeem) }
    var address: String? { KachatNamesService.p2shAddress(script: lockingScript) }

    /// A coin a request can use: ordinary, and able to pay one.
    static func takesRequests(_ coin: UTXO) -> Bool { coin.covenantId == nil && coin.amount >= least + maxFee }

    /// A request: the coin back to the pot, less the network fee, with the sealed note. No key has a part in it.
    func ask(coin: UTXO, payload: Data) throws -> KaspaRpcTransaction {
        let script = lockingScript
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: [coin], redeem: redeem, lockingScript: script, arguments: Data(), tag: Entry.ask.tag, sigOps: 0,
            // the contract asks the coin to be GAP old
            lockTime: 0, sequence: Self.gap, payload: payload, privateKey: nil
        ) { fee in
            fee <= Self.maxFee && coin.amount >= fee + Self.least ? [(value: coin.amount - fee, script: script)] : nil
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

/// What someone new tells the owner, sealed to the owner's chatting key and readable by the sender's words too, and
/// signed by the asker's chatting key, so a request can't claim someone else's address (audit 2026-12-05-2 M3).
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

    func sealed(to owner: Data, senderKey: Data) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let json = try encoder.encode(self)
        let payload = Self.prefix + (try KasiaCipher.encrypt(data: json, recipientPublicKey: owner, senderPrivateKey: senderKey)).toBytes()
        guard payload.count <= Self.maxPayloadBytes else { throw Failure.tooLong }
        return payload
    }

    /// The note in a request's payload to `pot`, opened with the owner's key: nil for anything else, a note on another
    /// network, or one its address didn't sign.
    static func open(payloadHex: String, privateKey: Data, pot: String) -> GiftRequestNote? {
        guard payloadHex.count <= maxPayloadBytes * 4, let payload = Data(hexString: payloadHex), payload.starts(with: prefix),
              let sealed = KasiaCipher.EncryptedMessage(fromBytes: payload.dropFirst(prefix.count)),
              let text = try? KasiaCipher.decrypt(sealed, privateKey: privateKey),
              let note = try? JSONDecoder().decode(GiftRequestNote.self, from: Data(text.utf8)),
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
        /// The reset this record was made after (`resetVersion`); nil for one from before any.
        var reset: Int? = nil
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.kachat.app.giftask", kSecAttrAccount as String: "phone"]
    }

    /// Bump to make every phone forget once which links it asked through and start a new mark (owner, 2026-12-07: 1
    /// reset the phones that tested before the referral link went out). Kept in the Keychain record itself, so it
    /// happens once per phone and a reinstall doesn't reset it again.
    private static let resetVersion = 1

    private static func read() -> Saved? {
        var item = query
        item[kSecReturnData as String] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &found)
        if status == errSecSuccess, let data = found as? Data {
            guard let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return nil }
            if (saved.reset ?? 0) >= resetVersion { return saved }
            // from before the reset: a new mark and nothing asked, once
        } else if status != errSecItemNotFound {
            return nil
        }
        var secret = Data(count: 32)
        guard secret.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess else { return nil }
        let made = Saved(secret: secret, reset: resetVersion)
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
        case closed, busy, signedOut, ownLink, alreadyAsked, phoneRecords, anotherWaiting

        var errorDescription: String? {
            switch self {
            case .closed: return AppLocalization.string("This link isn't accepting requests right now.")
            case .busy: return AppLocalization.string("Lots of people are asking right now. Try again in a minute.")
            case .signedOut: return AppLocalization.string("Sign in again to do this.")
            case .ownLink: return AppLocalization.string("This is your own gift request link.")
            case .alreadyAsked: return AppLocalization.string("You've already asked for a gift with this link.")
            case .phoneRecords: return AppLocalization.string("K couldn't read this phone's records. Unlock your phone and try again.")
            case .anotherWaiting: return AppLocalization.string("Your other gift request is still waiting for its turn. Try again once it's sent.")
            }
        }
    }

    /// A request waiting for its turn, kept so it goes out even if K closes: per account, one at a time.
    struct Pending: Codable, Equatable {
        let account: String
        let owner: String
        let message: String
        let since: Date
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
    private static func pendingKey(_ account: String) -> String { "kachat_gift_request_pending_v2_\(account.lowercased())" }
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
    }

    /// The signed-in account's waiting request; set to nil, it's that account's that goes.
    static var pending: Pending? {
        get { WalletManager.shared.currentWallet.flatMap { pending(for: $0.publicAddress.lowercased()) } }
        set {
            if let newValue { setPending(newValue, for: newValue.account) }
            else if let me = WalletManager.shared.currentWallet?.publicAddress.lowercased() { setPending(nil, for: me) }
        }
    }

    /// Whether the pot behind a link can pay for a request, and when its next turn is if not now.
    static func status(of link: GiftAskLink) async -> (status: Status, readyAt: Date?) {
        guard let pot = GiftRequestPot(ownerAddress: link.address), let address = pot.address,
              let coins = try? await NodePoolService.shared.getUtxosByAddresses([address]) else { return (.unknown, nil) }
        let usable = coins.filter(GiftRequestPot.takesRequests)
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
        let history = await ChatService.shared.fetchFullTransactionsResult(for: address, pageSize: 5, maxTransactions: 5)
        if !history.transactions.isEmpty { return false }
        if history.complete { return true }
        guard let coins = try? await NodePoolService.shared.getUtxosByAddresses([address]) else { return nil }
        return coins.isEmpty
    }

    /// Everything that can be told before anything waits: whose link, which account, asked before, the note sealed.
    static func prepare(_ link: GiftAskLink, message: String) throws -> Prepared {
        guard let pot = GiftRequestPot(ownerAddress: link.address), let potAddress = pot.address else { throw Failure.closed }
        guard let me = WalletManager.shared.currentWallet?.publicAddress.lowercased(), let key = WalletManager.shared.getPrivateKey() else {
            throw Failure.signedOut
        }
        guard me != pot.ownerAddress.lowercased() else { throw Failure.ownLink }
        guard !GiftRequestPhone.hasAsked(potAddress) else { throw Failure.alreadyAsked }
        // one at a time: a second one while another waits was dropped, or took its place (audit 2026-12-06 M3)
        if running { throw Failure.anotherWaiting }
        if let waiting = pending(for: me), waiting.owner != link.address, Date().timeIntervalSince(waiting.since) < 86_400 {
            throw Failure.anotherWaiting
        }
        guard let mark = GiftRequestPhone.mark(for: potAddress) else { throw Failure.phoneRecords }
        let note = try GiftRequestNote.make(pot: potAddress, address: me, message: message, mark: mark, key: key)
        let payload = try note.sealed(to: pot.owner, senderKey: key)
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
    private static func send(_ request: Prepared, onWait: @escaping (Date?) -> Void) async throws -> String {
        let pot = request.pot
        let potAddress = request.potAddress
        let me = request.account
        let payload = request.payload
        // the first time it was asked stays: a resume doesn't start its day over (audit 2026-12-06 L10)
        let since = pending(for: me).flatMap { $0.owner == request.link.address ? $0.since : nil } ?? Date()
        setPending(Pending(account: me, owner: request.link.address, message: request.message, since: since), for: me)
        var lost = Set<String>()
        let deadline = Date().addingTimeInterval(12 * 60)
        while Date() < deadline {
            // A failed read waits and asks again: leaving K closes its connections, and that ended the wait with an
            // error, so the screen went back to the start (owner's tester, 2026-12-06).
            let read: [UTXO]
            do {
                read = try await NodePoolService.shared.getUtxosByAddresses([potAddress])
            } catch {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                continue
            }
            let coins = read.filter(GiftRequestPot.takesRequests)
            guard !coins.isEmpty else {
                setPending(nil, for: me)
                throw Failure.closed
            }
            guard WalletManager.shared.currentWallet?.publicAddress.lowercased() == me else { throw Failure.signedOut }
            // no DAA score: no countdown worked out from 0, which read "500000:00" (audit 2026-12-06 L9)
            guard let daa = await NodePoolService.shared.currentVirtualDaaScore() else {
                onWait(nil)
                try await Task.sleep(nanoseconds: 3_000_000_000)
                continue
            }
            let fresh = coins.filter { !lost.contains($0.outpoint.transactionId + ":\($0.outpoint.index)") }
            // the largest coin old enough for the network: the contract asks GAP, the sequence lock the same
            let ready = fresh.filter { daa >= $0.blockDaaScore + GiftRequestPot.gap + 1 }.sorted { $0.amount > $1.amount }
            guard let coin = ready.first else {
                let next = readyAt(fresh.isEmpty ? coins : fresh, daa: daa)
                onWait(next)
                let seconds = min(max(next.map { $0.timeIntervalSinceNow } ?? 3, 2), 20)
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                continue
            }
            onWait(nil)
            let transaction = try pot.ask(coin: coin, payload: payload)
            let id = KasiaTransactionBuilder.computeTransactionId(transaction)
            do {
                _ = try await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false)
            } catch {
                if ChatService.shared.acceptedTransactionId(from: error) == nil {
                    // A lost answer isn't a lost race (audit 2026-12-05-2 M5): the pot says whether ours went in.
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    // unreadable says nothing: look again, and never count the coin as someone else's
                    guard let after = try? await NodePoolService.shared.getUtxosByAddresses([potAddress]) else {
                        try await Task.sleep(nanoseconds: 3_000_000_000)
                        continue
                    }
                    if !after.contains(where: { $0.outpoint.transactionId.lowercased() == id.lowercased() }) {
                        // the coin is still there: try it again; gone to someone else: the next one
                        if !after.contains(where: { $0.outpoint.transactionId == coin.outpoint.transactionId && $0.outpoint.index == coin.outpoint.index }) {
                            lost.insert(coin.outpoint.transactionId + ":\(coin.outpoint.index)")
                        }
                        try await Task.sleep(nanoseconds: 3_000_000_000)
                        continue
                    }
                }
            }
            GiftRequestPhone.noteAsked(potAddress)
            setPending(nil, for: me)
            addOwnersChat(request.link.address, account: me)
            // what you asked, in their chat (owner, 2026-12-06)
            if WalletManager.shared.currentWallet?.publicAddress.lowercased() == me {
                GiftRequestChat.post(txId: GiftRequestChat.askId(account: me, owner: request.link.address, message: request.message),
                                     with: request.link.address, message: request.message, at: Date(), isOutgoing: true)
            }
            return id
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
    static func resumePending() {
        guard !running, let me = WalletManager.shared.currentWallet?.publicAddress.lowercased(), let saved = pending(for: me) else { return }
        guard Date().timeIntervalSince(saved.since) < 86_400 else {
            setPending(nil, for: me)
            return
        }
        do {
            // counted down on its message in the owner's chat, as when it was asked (owner, 2026-12-06)
            let request = try prepare(GiftAskLink(address: saved.owner), message: saved.message)
            GiftRequestCountdown.shared.start(request)
        } catch {
            // signed out, another going, or the phone's records locked: it waits for the next time; anything else
            // (asked already, its own link, a message that can't go) has nothing left to send
            if let failure = error as? Failure, [.signedOut, .anotherWaiting, .phoneRecords].contains(failure) { return }
            setPending(nil, for: me)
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
        let at: Date
        var answer: Answer = .waiting
        var username: String?
        /// Nothing received or sent before asking; nil until checked.
        var isNewAccount: Bool?
        /// The same phone or address asked this pot before.
        var askedBefore = false
        /// Its username and history were looked up (a request without a username is never looked up again).
        var factsChecked: Bool? = nil

        var isWaiting: Bool { answer == .waiting }
        var isIgnored: Bool { answer == .ignored }
        var isGifted: Bool { if case .gifted = answer { return true } else { return false } }
    }

    private struct Saved: Codable {
        var requests: [Request] = []
        /// Deleted request ids, oldest first (audit 2026-12-05-2 L4: a set's order is arbitrary).
        var deleted: [String] = []
    }

    @Published private(set) var requests: [Request] = []
    /// What the pot holds; nil until the node has said.
    @Published private(set) var potSompi: UInt64?
    @Published private(set) var isTaking = false
    @Published private(set) var isRefreshing = false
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

    /// This account's pot for the push service, if it was ever used.
    static func registeredPot() -> String? {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress else { return nil }
        return UserDefaults.standard.string(forKey: potKey(wallet))
    }

    var pot: GiftRequestPot? { WalletManager.shared.currentWallet.flatMap { GiftRequestPot(ownerAddress: $0.publicAddress) } }
    var link: GiftAskLink? { WalletManager.shared.currentWallet.map { GiftAskLink(address: $0.publicAddress) } }
    var waiting: [Request] { requests.filter(\.isWaiting) }
    var gifted: [Request] { requests.filter(\.isGifted) }
    var ignored: [Request] { requests.filter(\.isIgnored) }
    var giftedSompi: UInt64 {
        requests.reduce(0) { sum, request in
            if case .gifted(let sompi, _) = request.answer { return sum.addingSaturated(sompi) }
            return sum
        }
    }

    func load() {
        let current = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        guard current != account else { return }
        account = current
        requests = []
        deleted = []
        deletedSet = []
        potSompi = nil
        isTaking = false
        lastRefresh = nil
        guard let current, let data = UserDefaults.standard.data(forKey: Self.key(current)),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        requests = saved.requests
        deleted = saved.deleted
        deletedSet = Set(saved.deleted)
    }

    func reset() {
        account = nil
        requests = []
        deleted = []
        deletedSet = []
        potSompi = nil
        isTaking = false
        refreshingFor = nil
    }

    private func save() {
        guard let account else { return }
        let saved = Saved(requests: requests, deleted: Array(deleted.suffix(2_000)))
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: Self.key(account)) }
    }

    private var lastBackgroundCheck: Date?

    /// With K open, every two minutes or so, while this account's link has ever held Kaspa: new requests come into Chats
    /// without the Referral Link screen open (the push asks at once when it comes).
    func checkWhileOpen() {
        guard Self.registeredPot() != nil, UIApplication.shared.applicationState == .active else { return }
        if let lastBackgroundCheck, Date().timeIntervalSince(lastBackgroundCheck) < 110 { return }
        lastBackgroundCheck = Date()
        Task { await refresh() }
    }

    /// The pot's coins, then any request not read yet. `force` reads again within the half minute.
    func refresh(force: Bool = false) async {
        load()
        guard let owner = account, let pot, let address = pot.address, refreshingFor != owner else { return }
        if !force, let lastRefresh, Date().timeIntervalSince(lastRefresh) < 30 { return }
        refreshingFor = owner
        isRefreshing = true
        defer {
            if refreshingFor == owner {
                refreshingFor = nil
                isRefreshing = false
            }
        }
        if let coins = try? await NodePoolService.shared.getUtxosByAddresses([address]), owner == account {
            let ordinary = coins.filter { $0.covenantId == nil }
            potSompi = ordinary.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            isTaking = coins.contains(where: GiftRequestPot.takesRequests)
            if (potSompi ?? 0) > 0, UserDefaults.standard.string(forKey: Self.potKey(owner)) != address {
                UserDefaults.standard.set(address, forKey: Self.potKey(owner))
                Task { await PushNotificationManager.shared.updateWatchedAddresses() }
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
        let newest = requests.map(\.at).max()
        let stop = newest.map { UInt64(max(0, $0.timeIntervalSince1970 - 900) * 1000) } ?? 0
        let history = await ChatService.shared.fetchFullTransactionsResult(for: address, stopAtBlockTime: stop, pageSize: 50, maxTransactions: 1_000)
        guard owner == account, let key = WalletManager.shared.getPrivateKey() else { return }
        var known = Set(requests.map(\.id))
        var found: [Request] = []
        // a read that failed part way adds nothing and isn't counted: a request in the part it missed would be older
        // than the newest one added, and never read again (audit 2026-12-06 M5)
        if history.complete { lastRefresh = Date() }
        for tx in history.transactions where history.complete && tx.isAccepted != false && !known.contains(tx.transactionId) && !deletedSet.contains(tx.transactionId) {
            guard let input = (tx.inputs ?? []).first(where: { $0.previousOutpointAddress?.lowercased() == address }),
                  GiftRequestPot.entry(signatureScriptHex: input.signatureScript ?? "") == .ask,
                  let note = GiftRequestNote.open(payloadHex: tx.payload ?? "", privateKey: key, pot: address),
                  note.a != owner else { continue }
            let at = Date(timeIntervalSince1970: Double(tx.blockTime ?? tx.acceptingBlockTime ?? UInt64(Date().timeIntervalSince1970 * 1000)) / 1000)
            found.append(Request(id: tx.transactionId, address: note.a, message: note.m, mark: note.d, at: at))
            known.insert(tx.transactionId)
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
        }
        // rows an older build put in the bell go (owner, 2026-12-06: a request is a chat, not a notification)
        let bellRows = GlobalNotificationCenter.shared.entries.map(\.id).filter { $0.hasPrefix("giftask-") }
        if !bellRows.isEmpty { GlobalNotificationCenter.shared.remove(ids: bellRows) }
        // each one waiting is a message in the asker's chat (owner, 2026-12-06), which also rings like one; a request
        // from before this, or found while the chat list wasn't loaded, goes in on the next read
        for request in requests.reversed() where request.isWaiting && Date().timeIntervalSince(request.at) < 30 * 86_400 {
            GiftRequestChat.post(txId: request.id, with: request.address, message: request.message, at: request.at, isOutgoing: false)
        }
        await lookUpFacts(owner: owner)
    }

    /// The pot's coins into one, back to the pot, with the owner's key (`takeOut` to its own address).
    /// The pot as `coinCount` coins, touching as few that are ready as it can: Kaspa just added (or anything too small to
    /// take a request) is folded in, so the coins already ready keep their clocks and the link doesn't stop to wait.
    /// A pot already that many coins is left alone, so a split never splits again.
    private func keepCoins(_ coins: [UTXO], daa: UInt64, owner: String, pot: GiftRequestPot) async {
        guard !isMerging, !coins.isEmpty else { return }
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        let target = GiftRequestPot.coinCount(for: total)
        let usable = coins.filter(GiftRequestPot.takesRequests)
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
        var parts = max(1, target - keep.count)
        // one coin made into one coin changes nothing
        if redo.count == 1, parts == 1 { return }
        let redoTotal = redo.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        while parts > 1, redoTotal / UInt64(parts) < GiftRequestPot.least * 3 / 2 { parts -= 1 }
        guard let key = WalletManager.shared.getPrivateKey() else { return }
        isMerging = true
        defer { isMerging = false }
        // fewer parts if the network's limit on small outputs won't take this many
        var transaction: KaspaRpcTransaction?
        while transaction == nil, parts >= 1 {
            transaction = try? pot.rebuild(coins: Array(redo.prefix(40)), into: parts, privateKey: key)
            if transaction == nil { parts -= 1 }
        }
        guard let transaction, owner == account else { return }
        AddressActivityNotifier.shared.markOwnTransaction(KasiaTransactionBuilder.computeTransactionId(transaction))
        _ = try? await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false)
    }

    /// Who asked: a username confirmed on chain, and whether the address had anything before asking. Once per request.
    private func lookUpFacts(owner: String) async {
        var changed = false
        for request in requests where request.isWaiting && request.factsChecked != true {
            let name = await KachatNamesRegistry.shared.verifiedUsername(address: request.address)
            let history = await ChatService.shared.fetchFullTransactionsResult(for: request.address, pageSize: 20, maxTransactions: 20)
            guard owner == account, let at = requests.firstIndex(where: { $0.id == request.id }) else { return }
            requests[at].username = name
            let before = history.transactions.filter { ($0.blockTime ?? .max) < UInt64(request.at.timeIntervalSince1970 * 1000) }
            if !before.isEmpty { requests[at].isNewAccount = false } else if history.complete { requests[at].isNewAccount = true }
            requests[at].factsChecked = history.complete || !before.isEmpty
            changed = true
        }
        if changed { save() }
    }

    /// A gift sent through Send Kaspa is known by its transaction: how much it gave, once the network has it.
    private func fillGiftAmounts(owner: String) async {
        var changed = false
        for request in requests {
            guard case .gifted(let sompi, let txId?) = request.answer, sompi == 0 else { continue }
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

    func answer(_ id: String, _ answer: Request.Answer) {
        guard let at = requests.firstIndex(where: { $0.id == id }) else { return }
        requests[at].answer = answer
        save()
    }

    func delete(_ id: String) {
        requests.removeAll { $0.id == id }
        if deletedSet.insert(id).inserted { deleted.append(id) }
        save()
    }

    func clearIgnored() {
        for request in ignored where deletedSet.insert(request.id).inserted { deleted.append(request.id) }
        requests.removeAll(where: \.isIgnored)
        save()
    }

    /// Everything in the pot to the Chatting Address, 40 coins a transaction (audit 2026-12-05-2 L3): the link stops
    /// taking requests. What's left is read again after, never assumed.
    func takeOut() async throws {
        load()
        guard let owner = account, let pot, let address = pot.address, let key = WalletManager.shared.getPrivateKey() else {
            throw GiftRequestAsker.Failure.signedOut
        }
        isTakingOut = true
        defer { isTakingOut = false }
        var spent = Set<String>()
        for _ in 0..<5 {
            let coins = Array(try await NodePoolService.shared.getUtxosByAddresses([address])
                .filter { $0.covenantId == nil && !spent.contains($0.outpoint.transactionId + ":\($0.outpoint.index)") }
                .sorted { $0.amount > $1.amount }
                .prefix(40))
            guard !coins.isEmpty, owner == account else { break }
            let transaction = try pot.takeOut(coins: coins, to: owner, privateKey: key)
            AddressActivityNotifier.shared.markOwnTransaction(KasiaTransactionBuilder.computeTransactionId(transaction))
            do {
                _ = try await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false)
            } catch {
                guard ChatService.shared.acceptedTransactionId(from: error) != nil else { throw error }
            }
            for coin in coins { spent.insert(coin.outpoint.transactionId + ":\(coin.outpoint.index)") }
        }
        guard owner == account else { return }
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
        case waiting
        case gifted(sompi: UInt64)
        case ignored
    }

    private static var loadedFor: String?
    private static var ids = Set<String>()

    private static func key(_ wallet: String) -> String { "kachat_gift_request_rows_v1_\(wallet.lowercased())" }

    private static func load() {
        let wallet = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        guard wallet != loadedFor else { return }
        loadedFor = wallet
        ids = wallet.map { Set(UserDefaults.standard.stringArray(forKey: key($0)) ?? []) } ?? []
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

    private static func failedKey(_ wallet: String) -> String { "kachat_gift_request_rows_failed_v1_\(wallet.lowercased())" }

    /// An asked request that can't go: its row says why from now on.
    static func markFailed(_ txId: String, why: String) {
        load()
        guard let account = loadedFor else { return }
        var failed = UserDefaults.standard.dictionary(forKey: failedKey(account)) as? [String: String] ?? [:]
        failed[txId.lowercased()] = why
        UserDefaults.standard.set(failed, forKey: failedKey(account))
    }

    private static func failure(_ txId: String) -> String? {
        guard let account = loadedFor else { return nil }
        return (UserDefaults.standard.dictionary(forKey: failedKey(account)) as? [String: String])?[txId.lowercased()]
    }

    static func contains(_ txId: String) -> Bool {
        load()
        return ids.contains(txId.lowercased())
    }

    /// What the row shows, nil for any other message.
    static func card(for message: ChatMessage) -> Card? {
        guard contains(message.txId) else { return nil }
        if message.isOutgoing {
            let countdown = GiftRequestCountdown.shared
            if countdown.rowId == message.txId.lowercased(), countdown.account == loadedFor, let phase = countdown.phase {
                switch phase {
                case .waiting(let at): return .sending(at)
                case .sent: return .asked
                case .later: return .later
                case .failed(let why): return .failed(why)
                }
            }
            if let why = failure(message.txId) { return .failed(why) }
            return .asked
        }
        switch GiftRequestManager.shared.requests.first(where: { $0.id.lowercased() == message.txId.lowercased() })?.answer {
        case .gifted(let sompi, _): return .gifted(sompi: sompi)
        case .ignored: return .ignored
        default: return .waiting
        }
    }

    /// The text a request with no message of its own reads as (the chat list's preview and the banner too).
    static func bareText(isOutgoing: Bool) -> String {
        AppLocalization.string(isOutgoing ? "You asked for a gift." : "Asked you for a gift.")
    }

    /// The request in `address`'s chat, once: accepted, as New Chat adds someone. Someone blocked, or a chat deleted after
    /// the request, stays that way.
    static func post(txId: String, with address: String, message: String, at: Date, isOutgoing: Bool) {
        load()
        guard let me = WalletManager.shared.currentWallet?.publicAddress, let account = loadedFor else { return }
        let id = txId.lowercased()
        let address = address.lowercased()
        guard !ids.contains(id), address != account else { return }
        let ms = UInt64(max(0, at.timeIntervalSince1970) * 1000)
        guard !ChatService.shared.isChatBlocked(address),
              !ContactsManager.shared.isDeletedAsOf(address, txId: id, blockTime: Int64(ms)) else { return }
        ids.insert(id)
        UserDefaults.standard.set(Array(ids.suffix(2_000)), forKey: key(account))
        let existed = ContactsManager.shared.getContact(byAddress: address) != nil
        guard (try? ContactsManager.shared.addContact(address: address, alias: "")) != nil else { return }
        ChatService.shared.acceptChat(address)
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
        ChatService.shared.addMessageToConversation(row, contactAddress: address)
        ChatService.shared.saveMessages()
        if !existed {
            Task { await ChatService.shared.syncContactHistoryFromGenesis(address) }
        }
    }

    /// The request waiting from `address`, the newest.
    static func waitingRequest(from address: String) -> GiftRequestManager.Request? {
        GiftRequestManager.shared.waiting.filter { $0.address.lowercased() == address.lowercased() }.max { $0.at < $1.at }
    }
}
