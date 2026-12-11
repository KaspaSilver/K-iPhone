import Combine
import Foundation
import P256K
import Security

// Invites (owner, 2026-12-04, INVITES.md): whoever owns a .kachat username can give someone new about 0.2 KAS to start
// with, one a week, up to five saved. It comes out of a pot anyone can add to and nobody can take from. The network holds
// every rule (contracts/invite_pot.sil, invite_book.sil, invite_link.sil); no server and no indexer has a part in it.
//
// Three contracts: the pot; what a username took from it and hasn't given away yet (the book); and one invite behind a
// link. A username's own age is the only memory: taking invites spends it back to its owner, which starts the count over.

extension InviteContracts {
    /// The most one username saves up.
    static let most = 5
    /// What leaves the pot for each, what's behind a link, and what the person gets at least: the rest pays the network.
    static let amount: UInt64 = 20_800_000
    static let linkAmount: UInt64 = 20_400_000
    static let givenSompi: UInt64 = 20_000_000
    static let maxInviteFee: UInt64 = 3_000_000
    static let maxBackFee: UInt64 = 1_000_000
    static let mergeFeePerCoin: UInt64 = 800_000
    /// What can be put together: coins that aren't enough for five invites alone, and no specks.
    static let mergeable: Range<UInt64> = 2_000_000..<200_000_000
    /// Five years of DAA score, after which the pot asks for no username's expiry any more.
    static let far: UInt64 = 1_576_800_000
    static let leastPotCoin: UInt64 = 30_000_000
    static let maxPotCoins = 8
    /// Anything can go in; K asks for enough to be used without putting coins together first.
    static let leastAddedSompi: UInt64 = 100_000_000

    static var current: InviteContracts { KachatNamesService.addressPrefix == "kaspa" ? mainnet : testnet }

    var potScript: Data { KachatNames.Codec.p2shScript(pot) }
    /// The pot's script with its version, as the others hold it.
    private var potKey: Data { Data([0, 0]) + potScript }

    func linkRedeem(key: Data) -> Data { linkHead + key + Data([0x25]) + potKey + linkTail }
    func bookRedeem(keeper: Data) -> Data { bookHead + keeper + Data([0x25]) + potKey + bookTail }
    func linkScript(key: Data) -> Data { KachatNames.Codec.p2shScript(linkRedeem(key: key)) }
    func bookScript(keeper: Data) -> Data { KachatNames.Codec.p2shScript(bookRedeem(keeper: keeper)) }

    /// How many a username whose coin is this old can take, and whether it may at all.
    func earned(coinDaa: UInt64, nowDaa: UInt64, price: Int64, expiresAt: Int64) -> Int {
        guard price == 0, nowDaa > coinDaa, isPaid(coinDaa: coinDaa, expiresAt: expiresAt) else { return 0 }
        return min(Self.most, Int((nowDaa - coinDaa - 1) / week))
    }

    /// The contract's own rule: it was paid for when its coin was made (invite_pot.sil says what `far` is for).
    func isPaid(coinDaa: UInt64, expiresAt: Int64) -> Bool {
        coinDaa > clockDaa + Self.far || expiresAt > clockMs + (Int64(clamping: coinDaa) - Int64(clamping: clockDaa)) * 100
    }

    // MARK: Transactions

    /// One of the saved invites behind a link. The rest goes back to the book.
    func make(coin: UTXO, link: Data, keeperKey: Data) throws -> KaspaRpcTransaction {
        let keeper = Data(try P256K.Schnorr.PrivateKey(dataRepresentation: keeperKey).xonly.bytes)
        let script = bookScript(keeper: keeper)
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: [coin], redeem: bookRedeem(keeper: keeper), lockingScript: script, arguments: KachatNames.Codec.pushData(link),
            tag: Tag.make, sigOps: 1, lockTime: 0, sequence: 0, payload: Data(), privateKey: keeperKey
        ) { fee in
            // the contract sets what the network gets
            guard fee <= Self.amount - Self.linkAmount, coin.amount >= Self.amount else { return nil }
            let first = (value: Self.linkAmount, script: linkScript(key: link))
            return coin.amount >= 2 * Self.amount ? [first, (value: coin.amount - Self.amount, script: script)] : [first]
        }
    }

    /// Whoever has the link, to any address.
    func open(coins: [UTXO], linkKey: Data, to address: String) throws -> KaspaRpcTransaction {
        let key = Data(try P256K.Schnorr.PrivateKey(dataRepresentation: linkKey).xonly.bytes)
        guard let target = KaspaAddress.scriptPublicKey(from: address) else { throw KasiaError.invalidAddress }
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        // everything the link has beyond what was promised goes to the network: the least it asks for is what a busy one drops
        let extra = total > Self.givenSompi ? min(total - Self.givenSompi, Self.linkAmount - Self.givenSompi) : 0
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: coins, redeem: linkRedeem(key: key), lockingScript: linkScript(key: key), arguments: Data(), tag: Tag.open, sigOps: 1,
            lockTime: 0, sequence: 0, payload: Data(), privateKey: linkKey
        ) { fee in
            let paid = max(fee, extra)
            return total > paid ? [(value: total - paid, script: target)] : nil
        }
    }

    /// Nobody opened it in time: back to the pot. No key has a part in it.
    func linkGoesBack(coin: UTXO, key: Data) throws -> KaspaRpcTransaction {
        try goBack(coin: coin, redeem: linkRedeem(key: key), tag: Tag.linkBack, age: linkBack)
    }

    /// Nobody used them for a long time.
    func bookGoesBack(coin: UTXO, keeper: Data) throws -> KaspaRpcTransaction {
        try goBack(coin: coin, redeem: bookRedeem(keeper: keeper), tag: Tag.bookBack, age: bookBack)
    }

    private func goBack(coin: UTXO, redeem: Data, tag: Data, age: UInt64) throws -> KaspaRpcTransaction {
        try KasiaTransactionBuilder.buildContractSpend(
            coins: [coin], redeem: redeem, lockingScript: KachatNames.Codec.p2shScript(redeem), arguments: Data(),
            tag: tag, sigOps: 0, lockTime: 0, sequence: age, payload: Data(), privateKey: nil
        ) { fee in fee <= Self.maxBackFee && coin.amount > fee ? [(value: coin.amount - fee, script: potScript)] : nil }
    }

    /// Small coins of the pot into one, when none of them is big enough alone.
    func merge(coins: [UTXO]) throws -> KaspaRpcTransaction {
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: coins, redeem: pot, lockingScript: potScript, arguments: Data(),
            tag: Tag.merge, sigOps: 0, lockTime: 0, sequence: 0, payload: Data(), privateKey: nil
        ) { fee in fee <= UInt64(coins.count) * Self.mergeFeePerCoin && total > fee ? [(value: total - fee, script: potScript)] : nil }
    }

    // MARK: Reading

    enum Move { case made, opened, returned, merged }

    /// What a spend of one of the three did; nil for any other script.
    static func move(redeem: Data, tag: Data) -> (contracts: InviteContracts, move: Move)? {
        for c in [mainnet, testnet] {
            if redeem == c.pot { return tag == Tag.invite ? (c, .made) : tag == Tag.merge ? (c, .merged) : nil }
            let bytes = Data(redeem)
            if bytes.count == c.linkHead.count + 70 + c.linkTail.count, bytes == c.linkRedeem(key: bytes.dropFirst(c.linkHead.count).prefix(32)) {
                return tag == Tag.open ? (c, .opened) : tag == Tag.linkBack ? (c, .returned) : nil
            }
            if bytes.count == c.bookHead.count + 70 + c.bookTail.count, bytes == c.bookRedeem(keeper: bytes.dropFirst(c.bookHead.count).prefix(32)) {
                return tag == Tag.make ? (c, .made) : tag == Tag.bookBack ? (c, .returned) : nil
            }
        }
        return nil
    }
}

/// What opens an invite: a one-time key made from what the link carries after its `#`, which no browser sends, and who
/// it's from. It looks like a gift's link and opens the same page, so someone without K is told how to get it.
struct InviteLink: Equatable, Identifiable {
    let secret: Data
    /// The chatting address's key of whoever made it.
    let inviter: Data
    let claimKey: Data
    /// X-only.
    let key: Data

    var id: Data { secret }

    init?(secret: Data, inviter: Data) {
        guard secret.count == 16, inviter.count == 32 else { return nil }
        // who it's from has a part in it: nobody can put another name on someone's link
        let claimKey = CovenantKeys.derive(secret + inviter, "kachat-invite-claim-v1", 32)
        guard let claim = try? P256K.Schnorr.PrivateKey(dataRepresentation: claimKey) else { return nil }
        self.secret = secret
        self.inviter = inviter
        self.claimKey = claimKey
        self.key = Data(claim.xonly.bytes)
    }

    /// One's own, from the words and the saved coin it was made from: a coin is spent once, so no link is ever made twice,
    /// and the words find every one again in the book's own history.
    init?(root: Data, coin: String, inviter: Data) {
        self.init(secret: CovenantKeys.derive(root, "invite:link:\(coin)", 16), inviter: inviter)
    }

    var inviterAddress: String { KaspaAddress(hrp: KachatNamesService.addressPrefix, type: .pubKey, payload: inviter).address }
    var address: String? { KachatNamesService.p2shAddress(script: InviteContracts.current.linkScript(key: key)) }

    // MARK: The link: version (the network; gifts have 1 and 2), secret, inviter, in URL-safe base64

    private static var version: UInt8 { KachatNamesService.addressPrefix == "kaspa" ? 3 : 4 }

    var url: URL? {
        let code = (Data([Self.version]) + secret + inviter).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return URL(string: "https://\(KaChatInternalLink.universalLinkHost)/gift/open#\(code)")
    }

    init?(code: String) {
        var text = code.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        guard code.count < 100, let bytes = Data(base64Encoded: text).map({ [UInt8]($0) }), bytes.count == 49, bytes[0] == Self.version else { return nil }
        self.init(secret: Data(bytes[1..<17]), inviter: Data(bytes[17..<49]))
    }

    /// Whether a text's gift link is an invite: the first two characters of its code hold the version.
    static func isIn(_ text: String) -> Bool {
        guard let at = text.range(of: "/gift/open#", options: .caseInsensitive) else { return false }
        let code = text[at.upperBound...].prefix(2)
        guard code.count == 2, let first = code.first, let second = code.last else { return false }
        return first == "A" ? "wxyz0123456789-_".contains(second) : first == "B" && "ABCDEFGHIJKLMNOP".contains(second)
    }
}

/// This phone opened an invite. In the Keychain, which outlives K being deleted: the network can't tell who's new, so
/// this is what keeps one person from opening them all.
enum InviteOpenedHere {
    struct Mark: Codable {
        /// The link's address, and whose it was opened to.
        let link: String
        let opener: String
        var at = Date()
        /// Whose invite it was: their chat gets "Invited you to K." once the chain says it came (audit 2026-12-07-2 L2).
        var inviter: String?
        /// Its note was filed in the opener's account (audit 2026-12-07-3 L4).
        var noted: Bool?
        /// The chain shows it: until then someone else may have been faster, or the network dropped it.
        var isSure = false
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.kachat.app.invite", kSecAttrAccount as String: "opened"]
    }

    static var mark: Mark? {
        get {
            // testnet is there to try it, again and again
            guard KachatNamesService.addressPrefix == "kaspa" else { return nil }
            var item = query
            item[kSecReturnData as String] = true
            var found: CFTypeRef?
            guard SecItemCopyMatching(item as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
            return try? JSONDecoder().decode(Mark.self, from: data)
        }
        set {
            guard KachatNamesService.addressPrefix == "kaspa" else { return }
            guard let newValue else {
                SecItemDelete(query as CFDictionary)
                return
            }
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            // updated in place, added only when there is none: a delete first lost the mark whenever the add then
            // failed (the phone locked), and with it what stops one phone opening every invite (audit 2026-12-10-4 L2)
            let attributes: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecItemNotFound {
                var item = query
                item[kSecValueData as String] = data
                item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                SecItemAdd(item as CFDictionary, nil)
            }
        }
    }
}
