import CryptoKit
import Foundation
import P256K

// Covenants' first rule (owner, 2026-12-04): Kaspa that can't be sent straight away. A send is put on hold first, for
// as long as the rule says, and can be cancelled until it leaves. The network holds the rule
// (contracts/vault.sil, vault_hold.sil and vault_safe.sil), whoever has the key: K only starts sends, pushes them
// through once their time is over, and cancels them. No indexer has a part in it. MESSAGING.md, "Covenants".
//
// Quantum resistant (owner, 2026-12-04): every rule address hides its key, and a spend, which shows it, leaves nothing
// behind: what isn't sent goes to the next rule, whose key nobody has seen. The rules of one wait are a chain made
// beforehand, each naming the one after it. Their keys come from the words, not from the Chatting Address's key, which
// is on chain for all to see.

/// Keys for what the network's scripts hold, from the words: none can be worked out from any other key of the account.
enum CovenantKeys {
    private static var cached: (account: String, root: Data)?

    @MainActor
    static func root() -> Data? {
        let manager = WalletManager.shared
        guard let account = manager.currentWallet?.publicAddress else { return nil }
        if let cached, cached.account == account { return cached.root }
        guard let phrase = try? manager.getSeedPhrase(),
              var seed = BIP39.shared.mnemonicToSeed(phrase.phrase, passphrase: phrase.passphrase ?? "") else { return nil }
        defer { seed.zeroOut() }
        let root = root(seed: seed)
        cached = (account, root)
        return root
    }

    /// Log Out.
    static func reset() { cached = nil }

    static func root(seed: Data) -> Data { derive(seed, "kachat-covenants-v1", 32) }

    static func derive(_ key: Data, _ info: String, _ count: Int) -> Data {
        HKDF<CryptoKit.SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), info: Data(name(info).utf8), outputByteCount: count)
            .withUnsafeBytes { Data($0) }
    }

    /// Vaults' keys (Timed and Inheritance) have names of their own on each network: the same words on testnet would show mainnet's
    /// keys and use its scrambling twice (audit 2026-12-16 MON-1). Gifts and invites have their own names for this. Mainnet's can never
    /// change. Testnet's number goes up when the contracts do: what older ones made isn't looked for.
    static func name(_ info: String, mainnet: Bool = AppSettings.activeNetwork == .mainnet) -> String {
        guard info.hasPrefix("vault:") || info.hasPrefix("inherit:") else { return info }
        if mainnet { return "mainnet:" + info }
        // Timed Vaults' contracts changed on 2026-12-21 (Put Back straight to the vault's address now) and 2026-12-31 (what an escape may
        // pay the network); Inheritance Vaults' didn't
        return (info.hasPrefix("vault:") ? "testnet4:" : "testnet2:") + info
    }
}

/// What one of K's covenants did in a transaction, for anyone to read: spending one shows its script, and nothing
/// else makes the same one. A send to one is only the hash of a script until then, so it looks like any payment, but
/// to whoever made it (`OwnCovenants`).
enum CovenantReader {
    /// Ordinary signatures are never this long (hex), and nothing of K's is longer.
    private static let lengths = 300..<8_000

    /// Worth keeping for `kind`.
    static func isLong(_ signatureScript: String) -> Bool { lengths.contains(signatureScript.utf8.count) }

    /// `outputAmounts`, when given, is each output's amount in `outputs`' order.
    static func kind(signatureScripts: [String], outputs: [String], outputAmounts: [UInt64] = [], payloadHex: String) -> ExplorerTxKind? {
        for script in signatureScripts where isLong(script) {
            guard let (tag, redeem) = lastPushes(script) else { continue }
            if let gift = KaspaGift(redeem: redeem), let entry = KaspaGift.entry(tag: tag) {
                // The giver opening their own link took it back: by its largest output, as
                // `KaspaGiftManager.refresh` reads it, never any output, since whoever opens it picks
                // the outputs and a speck sent to the giver read as "returned". With no amounts,
                // only when every output goes to the giver (audit 2026-12-10-2 L8).
                let paysGiver = { (address: String) in KaspaAddress(address: address)?.payload == gift.sender }
                let wentHome: Bool
                if outputAmounts.count == outputs.count, !outputs.isEmpty,
                   let largest = zip(outputs, outputAmounts).max(by: { $0.1 < $1.1 }) {
                    wentHome = paysGiver(largest.0)
                } else {
                    wentHome = !outputs.isEmpty && outputs.allSatisfy(paysGiver)
                }
                let isHome = entry == .takeBack || wentHome
                return isHome ? .giftReturned : .giftOpened
            }
            if let move = WaitingPeriod.move(redeem: redeem, tag: tag, payloadHex: payloadHex) { return move }
            if let move = Inheritance.move(redeem: redeem, tag: tag) { return move }
            if GiftRequestPot.version(ofRedeem: redeem) != nil {
                if tag == GiftRequestPot.Entry.ask.tag { return .giftRequest }
                if tag == GiftRequestPot.Entry.takeOut.tag { return .giftRequestTakenOut }
            }
            if let (invites, move) = InviteContracts.move(redeem: redeem, tag: tag) {
                switch move {
                case .made: return .inviteMade
                case .returned: return .inviteReturned
                case .merged: return .inviteAdded
                case .opened:
                    // cancelled by whoever made it: opened to the pot
                    let pot = KachatNamesService.p2shAddress(script: invites.potScript)
                    return outputs.contains { $0.lowercased() == pot } ? .inviteReturned : .inviteOpened
                }
            }
        }
        return nil
    }

    /// What a send to the address this script was spent from was.
    static func funding(signatureScript: String) -> ExplorerTxKind? {
        switch kind(signatureScripts: [signatureScript], outputs: [], payloadHex: "") {
        case .giftOpened, .giftReturned: return .giftSent
        case .waitingAdded, .waitingHeld: return .waitingAdded
        // a link is only ever made out of the saved ones; the pot is known by its address
        case .inviteOpened, .inviteReturned: return .inviteMade
        default: return nil
        }
    }

    /// A signature script's last two pushes: how the contract is spent, and the contract.
    private static func lastPushes(_ hex: String) -> (tag: Data, redeem: Data)? {
        guard let data = Data(hexString: hex) else { return nil }
        let bytes = [UInt8](data)
        var at = 0
        var last: (Data, Data) = (Data(), Data())
        while at < bytes.count {
            let count: Int
            switch bytes[at] {
            case 1...75: count = Int(bytes[at]); at += 1
            case 0x4c where at + 1 < bytes.count: count = Int(bytes[at + 1]); at += 2
            case 0x4d where at + 2 < bytes.count: count = Int(bytes[at + 1]) | Int(bytes[at + 2]) << 8; at += 3
            // small numbers (how many invites) are one byte, with nothing after it
            case 0x00, 0x51...0x60: count = 0; at += 1
            default: return nil
            }
            guard at + count <= bytes.count else { return nil }
            last = (last.1, Data(bytes[at..<at + count]))
            at += count
        }
        return last.0.count == 4 ? last : nil
    }
}

/// The addresses of this account's own gifts and waiting periods, for any thread: what goes to one is told by what it
/// is, opened or not.
enum OwnCovenants {
    private static let lock = NSLock()
    private static var gifts: Set<String> = []
    private static var rules: Set<String> = []
    private static var pot: String?

    static func setGifts(_ addresses: Set<String>) { lock.lock(); gifts = addresses; lock.unlock() }
    static func setRules(_ addresses: Set<String>) { lock.lock(); rules = addresses; lock.unlock() }
    /// Everyone's invite pot: the same for every account.
    static func setInvites(pot address: String?) { lock.lock(); pot = address; lock.unlock() }

    static func kind(outputs: [String]) -> ExplorerTxKind? {
        lock.lock()
        defer { lock.unlock() }
        guard !gifts.isEmpty || !rules.isEmpty || pot != nil else { return nil }
        for output in outputs {
            let address = output.lowercased()
            if gifts.contains(address) { return .giftSent }
            if rules.contains(address) { return .waitingAdded }
            if address == pot { return .inviteAdded }
        }
        return nil
    }
}

/// Which vault (owner, 2026-12-15: every vault has its own keys, whatever its wait): the setup it belongs to (its Recovery
/// Phrase and Trusted Address, `VaultRecovery`), its marker coin's slot, a number picked at random when it's made, and its
/// wait, in one whole number. All of it is in the marker coin, so the account's words find it again. A slot freed by a
/// deleted vault can be used again: the random number keeps its keys new.
struct VaultID: Hashable, Codable, Comparable {
    static let nonces = 128
    let raw: Int

    init(raw: Int) { self.raw = raw }
    init(generation: Int, slot: Int, nonce: Int, wait: Int) {
        raw = ((generation * 32 + slot) * Self.nonces + nonce) << 16 | wait / 60
    }
    init(from decoder: Decoder) throws { raw = try decoder.singleValueContainer().decode(Int.self) }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(raw)
    }

    /// Seconds.
    var wait: Int { (raw & 0xffff) * 60 }
    var nonce: Int { raw >> 16 & 0x7f }
    var slot: Int { raw >> 23 & 0x1f }
    var generation: Int { raw >> 28 }
    var isValid: Bool { raw > 0 && generation < VaultData.generations && WaitingPeriod.isValid(wait) }
    /// What its keys are made from, beside the words. Never changed: every address depends on it.
    var seed: String { "\(generation):\(slot):\(nonce):\(wait)" }

    static func < (a: VaultID, b: VaultID) -> Bool { a.wait == b.wait ? a.raw < b.raw : a.wait < b.wait }
}

/// One vault rule's contract (owner, 2026-12-14: the Vault replaced Waiting Period, which nobody had used): its script,
/// its address, and what it puts a withdrawal in. contracts/vault.sil and vault_hold.sil. The account's words start
/// withdrawals; only the Recovery Phrase's key (`VaultRecovery`) cancels them or sweeps the vault, and only to the Safe
/// Address, that key's own address. The type keeps Waiting Period's name in code.
struct WaitingPeriod: Equatable {
    /// Seconds. What's offered: the words bring a vault back because there are only these. Add to them; never change or
    /// drop one.
    static let choices: [Int] = [600, 3600, 43_200, 86_400, 259_200, 604_800]
    /// Any other wait picked on the wheel (owner, 2026-12-14): whole minutes, 10 minutes to 30 days. A vault's marker coin
    /// (`VaultMarker`) carries its wait.
    static let minimumWait = 600
    static let maximumWait = 30 * 86_400
    static func isValid(_ wait: Int) -> Bool { choices.contains(wait) || (wait % 60 == 0 && (minimumWait...maximumWait).contains(wait)) }
    /// More waits a self-test checks against silverc: numbers whose top byte reads as a minus, and the longest.
    static let testWaits: [Int] = [5_400, 9_000, 864_000, maximumWait]
    /// How many rules one vault's chain has, one for every spend. Never changed: every address depends on it.
    static let chainLength = 1_000
    /// Kaspa counts ten a second.
    static let scorePerSecond: UInt64 = 10
    /// As many coins as one spend can use, and the most it can pay the network, as the contracts have them.
    static let maxCoins = 8
    static let maxFeeSompi: UInt64 = 10_000_000
    /// The same for what leaves the vault for good (a sweep, a cancel, an escape): however far the network's fees rise, the way out
    /// stays open (owner, 2026-12-16).
    static let maxExitFeeSompi: UInt64 = 100_000_000
    /// An escape's, which the account's words alone can send: a hundredth of what moves, never under `maxFeeSompi` nor over
    /// `maxExitFeeSompi` (owner, 2026-12-31).
    static func maxEscapeFeeSompi(moving total: UInt64) -> UInt64 { min(maxExitFeeSompi, max(maxFeeSompi, total / 100)) }
    /// The least that can be sent, or left behind: a smaller coin costs too much to keep on the network.
    static let minimumSompi: UInt64 = 20_000_000
    /// The least put in one: enough to send some and leave some.
    static let minimumDepositSompi: UInt64 = 50_000_000

    let vault: VaultID
    var wait: Int { vault.wait }
    /// Its place in the chain.
    let index: Int
    /// X-only, shown by the first spend.
    let owner: Data
    /// The recovery key's BLAKE2b-256: only its hash is in the script.
    let recoveryHash: Data
    /// The Safe Address's script, where a cancel or a sweep goes: a quantum-resistant script address of the Recovery
    /// Phrase's second key.
    let safe: Data
    /// The script of the rule after this one, where everything that isn't sent goes. The last rule's is its own Safe Address: its
    /// end was an address nobody has, and someone with the words could have walked the vault there (owner, 2026-12-16).
    let next: Data
    var isLast: Bool { next == safe }
    /// The root of the tree of every later rule's script (`Ahead`), where Put Back in Vault may go (owner, 2026-12-21).
    let ahead: Data
    /// The Trusted Address's script (owner, 2026-12-15): where `escape` takes everything when the Recovery Phrase is lost,
    /// from the rule, its holds and the Safe Address, and nowhere else. Picked when the vault was made; never changed.
    let trusted: Data
    /// The contracts hold only a hash of this and the Trusted Address, so a spend doesn't show it to everyone (owner, 2026-12-16).
    let trustedSecret: Data
    /// Worked out once, with the chain: asked for on every look (audit 2026-12-16 BAT-6).
    private(set) var holdScript = Data()
    private(set) var lockingScript = Data()
    private(set) var address: String?
    /// What every withdrawal this rule starts waits in (`holdRedeem`).
    private(set) var holdAddress: String?

    init(vault: VaultID, index: Int, owner: Data, recoveryHash: Data, safe: Data, next: Data, ahead: Data, trusted: Data, trustedSecret: Data) {
        self.vault = vault
        self.index = index
        self.owner = owner
        self.recoveryHash = recoveryHash
        self.safe = safe
        self.next = next
        self.ahead = ahead
        self.trusted = trusted
        self.trustedSecret = trustedSecret
        holdScript = KachatNames.Codec.p2shScript(holdRedeem)
        lockingScript = KachatNames.Codec.p2shScript(redeem)
        address = KachatNamesService.p2shAddress(script: lockingScript)
        holdAddress = KachatNamesService.p2shAddress(script: holdScript)
    }

    var waitScore: UInt64 { UInt64(wait) * Self.scorePerSecond }

    private static let spendTag = Data([0xb5, 0xdb, 0x27, 0x31])
    private static let recoverTag = Data([0x0f, 0x92, 0x75, 0xc2])
    private static let sendTag = Data([0xe4, 0x45, 0xfe, 0x19])
    /// Speed Up (owner, 2026-12-16): at once, by the Recovery Phrase.
    private static let hurryTag = Data([0x3d, 0x12, 0xc8, 0x2f])
    private static let cancelTag = Data([0x76, 0x68, 0x51, 0x1c])
    /// The same tag in the rule, the hold and the Safe Address: silverc's for `escape`.
    private static let escapeTag = Data([0x5c, 0x36, 0x47, 0x51])
    /// Put Back in Vault: by the account's words, to any later rule (owner, 2026-12-21).
    private static let backTag = Data([0x8a, 0x3a, 0xe8, 0x21])
    private static let safeSpendTag = Data([0xbf, 0x4a, 0x16, 0x60])
    /// A start's payload: this, then the script (its version first) of who it's for, last. The hold's contract reads it there.
    static let payloadPrefix = Data("kvt:2:hold:".utf8)

    static func spendKey(root: Data, vault: VaultID, index: Int) -> Data { CovenantKeys.derive(root, "vault:\(vault.seed):\(index):spend", 32) }

    static func publicKey(_ key: Data) -> Data? { (try? P256K.Schnorr.PrivateKey(dataRepresentation: key)).map { Data($0.xonly.bytes) } }

    /// One rule of one vault: what its own keys from the Recovery Phrase are made for (owner, 2026-12-16: a new Safe Address
    /// every time, and a recovery key of its own, all from the one phrase). The vault moves to its next rule with every spend,
    /// so a key shown on chain never guards or moves anything again.
    struct Place: Hashable {
        let vault: VaultID
        let index: Int

        /// Added to one of the phrase's two keys. Made from that key's public half, which never goes on chain itself: someone
        /// who works out one place's key can't get from it to another's, or to the phrase's.
        fileprivate func tweak(_ base: Data, _ what: PhraseKey) -> [UInt8] {
            [UInt8](CovenantKeys.derive(base, "vault:\(what.rawValue):\(vault.seed):\(index)", 32))
        }
    }
    /// The phrase's two keys: the one that cancels, sweeps and speeds up, and the Safe Addresses'.
    enum PhraseKey: String { case recovery = "recovery", safe = "safe" }

    /// A place's public key from the phrase's (x-only): K works every one out without the phrase.
    static func placePublicKey(_ base: Data, _ what: PhraseKey, at place: Place) -> Data? {
        (try? P256K.Schnorr.XonlyKey(dataRepresentation: base).add(place.tweak(base, what))).map { Data($0.bytes) }
    }

    /// And its private key, from the phrase's.
    static func placePrivateKey(_ key: Data, _ what: PhraseKey, at place: Place) -> Data? {
        guard let base = publicKey(key) else { return nil }
        return (try? P256K.Signing.PrivateKey(dataRepresentation: key).add(xonly: place.tweak(base, what))).map { Data($0.dataRepresentation) }
    }

    /// The account's key that sends a Safe Address to the Trusted Address (contracts/vault_safe.sil `escape`), from the words
    /// like every vault key. Using it shows it, so each place has its own.
    static func safeEscapeKey(root: Data, at place: Place) -> Data {
        CovenantKeys.derive(root, "vault:safe-escape:\(place.vault.seed):\(place.index)", 32)
    }

    /// What hides a place's Trusted Address in its contracts; shown only when the words send everything there.
    static func trustedSecret(root: Data, at place: Place) -> Data {
        CovenantKeys.derive(root, "vault:trusted:\(place.vault.seed):\(place.index)", 32)
    }
    static func trustedHash(_ trusted: Data, secret: Data) -> Data { KachatNames.blake2b256(secret + versioned(trusted)) }

    /// A place's Safe Address, as a script public key: what a cancel or a sweep pays.
    static func safeScript(_ base: Data, at place: Place, trusted: Data, root: Data) -> Data? {
        guard let safeKey = placePublicKey(base, .safe, at: place), let escape = publicKey(safeEscapeKey(root: root, at: place)) else { return nil }
        return safeScript(safeKey: safeKey, escapeKey: escape, trustedHash: trustedHash(trusted, secret: trustedSecret(root: root, at: place)))
    }

    /// The Safe Address's redeem script (contracts/vault_safe.sil, owner 2026-12-15): the Recovery Phrase's second key
    /// moves it anywhere; the account's escape key only to the Trusted Address. Its script is the hash of that.
    static func safeRedeem(safeKey: Data, escapeKey: Data, trustedHash: Data) -> Data {
        joined([Piece.safeStart, safeKey, Piece.safeMiddle, escapeKey, Piece.safeEscape, trustedHash, Piece.safeEnd])
    }
    static func safeScript(safeKey: Data, escapeKey: Data, trustedHash: Data) -> Data {
        KachatNames.Codec.p2shScript(safeRedeem(safeKey: safeKey, escapeKey: escapeKey, trustedHash: trustedHash))
    }

    /// The chain of one vault, from its last rule back: each has the script of the one after it. `recoveryKey` and `safeKey`
    /// are the phrase's public ones; every rule has its own of each.
    static func chain(root: Data, vault: VaultID, recoveryKey: Data, safeKey: Data, trusted: Data, length: Int = chainLength) -> [WaitingPeriod] {
        guard recoveryKey.count == 32, safeKey.count == 32, !trusted.isEmpty else { return [] }
        var rules: [WaitingPeriod] = []
        var next: Data?
        // what each rule's holds may put back into: the rules after it, so a rule's leaf goes in once it's made
        var ahead = Ahead()
        for index in (0..<length).reversed() {
            let place = Place(vault: vault, index: index)
            guard let owner = publicKey(spendKey(root: root, vault: vault, index: index)),
                  let recovery = placePublicKey(recoveryKey, .recovery, at: place),
                  let safe = safeScript(safeKey, at: place, trusted: trusted, root: root) else { return [] }
            let rule = WaitingPeriod(vault: vault, index: index, owner: owner, recoveryHash: KachatNames.blake2b256(recovery), safe: safe, next: next ?? safe,
                                     ahead: ahead.root, trusted: trusted, trustedSecret: trustedSecret(root: root, at: place))
            rules.append(rule)
            next = rule.lockingScript
            ahead.set(index, script: rule.lockingScript)
        }
        return rules.reversed()
    }

    // MARK: The scripts, as silverc makes them (`VaultSelfTest`, scripts/vault_check)

    private static func hex(_ text: String) -> Data { Data(hexString: text) ?? Data() }
    private static func joined(_ parts: [Data]) -> Data { parts.reduce(into: Data()) { $0.append($1) } }

    /// A script number, pushed: little-endian, with a zero on top when the last byte would read as a minus.
    private static func pushed(number: UInt64) -> Data {
        var bytes: [UInt8] = []
        var rest = number
        while rest > 0 {
            bytes.append(UInt8(rest & 0xff))
            rest >>= 8
        }
        if let last = bytes.last, last & 0x80 != 0 { bytes.append(0) }
        return Data([UInt8(bytes.count)] + bytes)
    }

    /// A small script number as a signature script must push it: the fewest bytes (OP_0, OP_1 to OP_16, else its bytes).
    private static func pushed(small number: Int) -> Data {
        switch number {
        case 0: return Data([0x00])
        case 1...16: return Data([UInt8(0x50 + number)])
        default: return pushed(number: UInt64(number))
        }
    }

    private static func pushed(_ data: Data) -> Data {
        switch data.count {
        case 0...75: return Data([UInt8(data.count)]) + data
        case 76...255: return Data([0x4c, UInt8(data.count)]) + data
        // the hold's tail with the escape is longer than 255 (owner, 2026-12-15)
        default: return Data([0x4d, UInt8(data.count & 0xff), UInt8(data.count >> 8)]) + data
        }
    }

    /// A script as the contracts see it on an output: its version first.
    private static func versioned(_ script: Data) -> Data { Data([0, 0]) + script }

    private enum Piece {
        /// What it pays is tied to no contract: an id on it, and wallets wouldn't spend it (audit 2026-12-16 VR-1).
        static let free = hex("d520" + String(repeating: "00", count: 32) + "87")
        static let loop = hex(String(repeating: "7652799f6376547978be93557a75785193537a757b75727b68", count: maxCoins))
        // the hold
        static let holdStart = hex("7604") + sendTag + hex("87637576825197009d75")
        static let holdSend = hex("7600050000000001a569b1b2009cb4519c9b69b976") + free + hex("6978") + provesWho + hex("78c25279be048096980094a26975757551677604") + hurryTag
            + hex("8763755279825197009d75788201209d75768201419d7578aa20")
        static let holdHurry = hex("8769765279ac69b2009cb4519c9b69b976") + free + hex("695379") + provesWho + hex("78c25279be048096980094a269757575757551677604") + cancelTag
            + hex("876375788201209d75768201419d7578aa20")
        static let holdCancel = hex("8769765279ac69b3519c69b4519c6900") + free + hex("6900c3")
        static let holdEscape = hex("876900c200be0400e1f50594a269757551677604") + escapeTag + hex("876375788201209d75768201419d757620")
        static let holdEscapeMiddle = hex("ac69b3519c69b4519c6900") + free + hex("697800c37eaa20")
        static let holdBack = hex("876900be") + escapeMost + hex("7600c200be527994a269757575757551677604") + backTag + hex("876375527982599f697578825197009d75768201419d757620")
        /// The output's script, hashed, climbs the ten siblings `path` holds to `ahead` (the loop, unrolled ten times).
        static let holdBackMiddle = hex("ac69b2009c69b3519c69b4519c6900c200be048096980094a269527900a253790200049f9a6978827c7551960240019c6900c3aa5379")
            + (0..<10).reduce(into: Data()) { made, level in
                made += pushedLevel(level) + hex("54797801209552790120950120937f0053795297009c63547952797e77677855797e776876aa557a7554795296557a757b757b757b75")
            } + hex("7820")
        static let holdEnd = hex("8769757575757551676a6868686868")
        /// The loop's counter as silverc pushes it: 0 for the first, then OP_1 to OP_9.
        private static func pushedLevel(_ level: Int) -> Data { level == 0 ? Data([0x00]) : Data([UInt8(0x50 + level)]) }
        /// The payload's prefix and the output's script after what was shown, hashed as a transaction's id is, against the outpoint.
        static let provesWho = Data([UInt8(payloadPrefix.count)]) + payloadPrefix + hex("7e78c37e760d") + Data("TransactionID".utf8) + hex("a75279ba8769")
        // the rule
        static let ruleStart = hex("7604") + spendTag + hex("876375768201419d757620")
        static let ruleHold = hex("ac69b2009c6900c376")
        static let ruleFirst = hex("8778")
        static let ruleSecond = hex("879b6900c2b452a169b4529c6351c3")
        static let ruleMiddle = hex("87697651c293776800b358a16900b3787853799458a169") + loop
            + hex("54795479048096980094a2697575757575757551677604") + recoverTag + hex("876375788201209d75768201419d7578aa20")
        static let recoverMiddle = hex("8769765279ac69b4519c6900") + free + hex("6900c3")
        static let recoverEnd = hex("876900b358a16900b3787853799458a169") + loop + hex("00c254790400e1f50594a2697575757575755167")
            + hex("7604") + escapeTag + hex("876375788201209d75768201419d757620")
        static let escapeMiddle = hex("ac69b4519c6900") + free + hex("697800c37eaa20")
        static let ruleEnd = hex("876900b358a16900b3787853799458a169") + loop + escapePays + hex("686868")
        static let safeStart = hex("7604") + safeSpendTag + hex("876375768201419d757620")
        static let safeMiddle = hex("ac697551677604") + escapeTag + hex("876375788201209d75768201419d757620")
        static let safeEscape = hex("ac69b4519c6900") + free + hex("697800c37eaa20")
        static let safeEnd = hex("876900b358a16900b3787853799458a169") + loop + escapePays + hex("6868")
        /// The most an escape may pay the network (`maxEscapeFeeSompi`), worked out from the total on top of the stack.
        static let escapeMost = hex("016496007804809698009f63048096980077670052790400e1f505a0630400e1f505776752797768767b757768")
        /// The end of the rule's escape and the Safe Address's: its one output is all of it but that.
        static let escapePays = hex("5379") + escapeMost + hex("7600c25779527994a26975757575757575757551676a")
    }

    /// What every withdrawal this rule starts waits in, whoever it's for (owner, 2026-12-16): known from the account's words
    /// and the vault's backup alone, so any full node shows what's on hold.
    var holdRedeem: Data {
        Self.joined([Piece.holdStart, Self.pushed(number: waitScore), Piece.holdSend, recoveryHash, Piece.holdHurry, recoveryHash, Piece.holdCancel,
                     Self.pushed(Self.versioned(safe)), Piece.holdEscape, owner, Piece.holdEscapeMiddle, Self.trustedHash(trusted, secret: trustedSecret),
                     Piece.holdBack, owner, Piece.holdBackMiddle, ahead, Piece.holdEnd])
    }

    var redeem: Data {
        Self.joined([
            Piece.ruleStart, owner, Piece.ruleHold, Self.pushed(Self.versioned(holdScript)),
            Piece.ruleFirst, Self.pushed(Self.versioned(next)), Piece.ruleSecond, Self.pushed(Self.versioned(next)), Piece.ruleMiddle,
            recoveryHash, Piece.recoverMiddle, Self.pushed(Self.versioned(safe)), Piece.recoverEnd, owner, Piece.escapeMiddle,
            Self.trustedHash(trusted, secret: trustedSecret), Piece.ruleEnd,
        ])
    }

    var safeAddress: String? { KachatNamesService.p2shAddress(script: safe) }
    /// The rule after this one; nil for the last.
    var nextAddress: String? { isLast ? nil : KachatNamesService.p2shAddress(script: next) }

    /// The tree a hold's `back` checks its output against (contracts/vault_hold.sil): 1,024 leaves, leaf i the BLAKE2b of rule i's
    /// script (version and all) when i comes after the hold's rule, 32 zero bytes otherwise; a node is the BLAKE2b of its two
    /// children, left first.
    struct Ahead {
        static let depth = 10
        static let width = 1 << depth
        /// levels[0] the leaves, levels[depth] the root
        private var levels: [[Data]]

        init() {
            var empty = Data(repeating: 0, count: 32)
            var made: [[Data]] = []
            for level in 0...Self.depth {
                made.append(Array(repeating: empty, count: Self.width >> level))
                empty = KachatNames.blake2b256(empty + empty)
            }
            levels = made
        }

        var root: Data { levels[Self.depth][0] }

        static func leaf(_ script: Data) -> Data { KachatNames.blake2b256(Data([0, 0]) + script) }

        mutating func set(_ place: Int, script: Data) {
            guard (0..<Self.width).contains(place) else { return }
            levels[0][place] = Self.leaf(script)
            var at = place
            for level in 1...Self.depth {
                at /= 2
                levels[level][at] = KachatNames.blake2b256(levels[level - 1][at * 2] + levels[level - 1][at * 2 + 1])
            }
        }

        /// The ten siblings from leaf `place` up.
        func path(_ place: Int) -> Data {
            var at = place
            return (0..<Self.depth).reduce(into: Data()) { made, level in
                made += levels[level][at ^ 1]
                at /= 2
            }
        }

        /// The root `path` climbs to from `script` at `place`, as the contract works it out.
        static func climb(_ script: Data, place: Int, path: Data) -> Data? {
            guard (0..<width).contains(place), path.count == depth * 32 else { return nil }
            var node = leaf(script)
            var at = place
            for level in 0..<depth {
                let sibling = path.subdata(in: level * 32..<(level + 1) * 32)
                node = KachatNames.blake2b256(at % 2 == 0 ? node + sibling : sibling + node)
                at /= 2
            }
            return node
        }

        /// The tree `rule`'s holds were made with, from its vault's whole chain.
        static func of(_ chain: [WaitingPeriod], after index: Int) -> Ahead {
            var tree = Ahead()
            for rule in chain where rule.index > index { tree.set(rule.index, script: rule.lockingScript) }
            return tree
        }
    }

    /// Who a start was for, as its payload says it; nil when it isn't one.
    static func recipient(payload: Data) -> String? {
        guard payload.starts(with: payloadPrefix) else { return nil }
        let script = Data(payload.dropFirst(payloadPrefix.count))
        guard script.count > 2, script.prefix(2) == Data([0, 0]) else { return nil }
        return KaspaAddress.address(fromScriptPublicKey: Data(script.dropFirst(2)), hrp: KachatNamesService.addressPrefix)?.lowercased()
    }

    /// What shows the hold's contract who a start was for: that transaction as its id hashes it, up to its payload's end
    /// before who it's for. Kept with the hold; nil when the transaction isn't a start.
    static func proof(of start: KaspaRpcTransaction) -> Data? {
        guard start.version == 0, start.payload.starts(with: payloadPrefix), start.payload.count > payloadPrefix.count else { return nil }
        return Data(KasiaTransactionBuilder.transactionIdPreimage(start).dropLast(start.payload.count))
    }

    // MARK: Spending

    enum Failure: LocalizedError {
        case tooSmall
        case leavesTooLittle
        case notEnough
        case tooManyCoins(UInt64)
        /// The Recovery Phrase typed isn't this vault's.
        case notThisVault
        /// The chain's last address: nothing can be left behind on it (owner, 2026-12-14).
        case lastAddress

        var errorDescription: String? {
            let minimum = "\(KaspaUnit.plain(WaitingPeriod.minimumSompi)) \(KaspaUnit.symbol)"
            switch self {
            case .tooSmall: return String(format: AppLocalization.string("Send at least %@."), minimum)
            case .leavesTooLittle: return String(format: AppLocalization.string("Leave at least %@, or send everything."), minimum)
            case .notEnough: return AppLocalization.string("This is more than this rule holds.")
            case .tooManyCoins(let most):
                return String(format: AppLocalization.string("One send can carry %@ from here. Send the rest after it."), "\(KaspaUnit.plain(most)) \(KaspaUnit.symbol)")
            case .notThisVault: return AppLocalization.string("That Recovery Phrase isn't this vault's.")
            case .lastAddress: return AppLocalization.string("This is the vault's last address: send everything, or sweep it to your Safe Address.")
            }
        }
    }

    /// The largest first, as many as one spend can use.
    static func usable(_ coins: [UTXO]) -> [UTXO] { Array(coins.sorted { $0.amount > $1.amount }.prefix(maxCoins)) }

    /// What a spend that shouldn't wait pays: its least fee at the node's own rate, `feeRate` in sompi a gram (0: the least), never
    /// more than the contracts allow or a tenth of what moves (audit 2026-12-16 VA-8).
    /// `storage`: its storage mass. A node ranks what waits by the fee over whichever of the two masses is larger, and a coin of 0.2 KAS
    /// carved out of a larger one is fifteen times the size its bytes say: at the least fee it waited for hours (2026-12-17).
    static func priced(_ least: UInt64, feeRate: Double, storage: UInt64 = 0, moving total: UInt64, cap: UInt64 = maxExitFeeSompi) -> UInt64 {
        guard least > 0, feeRate.isFinite, feeRate > 0 else { return least }
        let wanted = max(Double(least) / Double(KaspaFeePolicy.minimumRelayFeePerGramSompi), Double(storage)) * feeRate
        return max(least, UInt64(min(wanted, Double(min(cap, total / 10)))))
    }

    private func spend(_ coins: [UTXO], payload: Data, root: Data, feeRate: Double, outputs: @escaping (UInt64) -> [(value: UInt64, script: Data)]?) throws -> KaspaRpcTransaction {
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: coins, redeem: redeem, lockingScript: lockingScript, arguments: Data(), tag: Self.spendTag, sigOps: 1,
            lockTime: 0, sequence: 0, payload: payload, privateKey: Self.spendKey(root: root, vault: vault, index: index)
        ) { least in
            let storage = outputs(least).map { KasiaTransactionBuilder.storageMass(inputAmounts: coins.map(\.amount), outputAmounts: $0.map(\.value)) } ?? 0
            return outputs(Self.priced(least, feeRate: feeRate, storage: storage, moving: total, cap: Self.maxFeeSompi))
        }
    }

    /// Puts `amount` on hold for `recipientAddress`; the rest goes to the next rule. Nil sends everything one
    /// transaction can carry.
    func start(amount: UInt64?, to recipientAddress: String, coins all: [UTXO], root: Data, feeRate: Double = 0) throws -> KaspaRpcTransaction {
        guard let recipient = KaspaAddress.scriptPublicKey(from: recipientAddress) else { throw KasiaError.invalidAddress }
        let hold = holdScript
        let payload = Self.payloadPrefix + Self.versioned(recipient)
        // every coin that fits, even when fewer would do: this spend shows the key, so nothing should stay behind it
        let coins = Self.usable(all)
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        guard let amount else { return try spend(coins, payload: payload, root: root, feeRate: feeRate) { $0 < total ? [(total - $0, hold)] : nil } }
        guard all.reduce(UInt64(0), { $0.addingSaturated($1.amount) }) > amount else { throw Failure.notEnough }
        guard total > amount else { throw Failure.tooManyCoins(total) }
        // the fee is worked out on what's left before it; the chain's last address can leave nothing behind, only send everything
        guard !isLast, total - amount >= Self.minimumSompi.addingSaturated(feeRate > 0 ? Self.maxFeeSompi : Self.maxFeeSompi / 2) else {
            let whole = try spend(coins, payload: payload, root: root, feeRate: feeRate) { $0 < total ? [(total - $0, hold)] : nil }
            // Max, quoted at one rate and built at a higher one: within the most a fee can be of everything is everything
            // (audit 2026-12-17-2)
            if whole.outputs[0].value < amount, amount.addingSaturated(Self.maxFeeSompi) >= total { return whole }
            // a hundredth of a Kaspa more or less than everything is everything, however little that is
            guard whole.outputs[0].value >= amount, whole.outputs[0].value - amount < min(1_000_000, max(1, amount / 10)) else {
                throw isLast ? Failure.lastAddress : amount < Self.minimumSompi ? Failure.tooSmall : Failure.leavesTooLittle
            }
            return whole
        }
        guard amount >= Self.minimumSompi else { throw Failure.tooSmall }
        return try spend(coins, payload: payload, root: root, feeRate: feeRate) { fee in
            total > amount.addingSaturated(fee) ? [(amount, hold), (total - amount - fee, next)] : nil
        }
    }

    /// Everything to the next rule, with no wait: for Kaspa on an address whose key has been shown.
    func move(_ all: [UTXO], root: Data, feeRate: Double = 0) throws -> KaspaRpcTransaction {
        guard !isLast else { throw Failure.notEnough }
        let coins = Self.usable(all)
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        return try spend(coins, payload: Data(), root: root, feeRate: feeRate) { $0 < total ? [(total - $0, next)] : nil }
    }

    /// One coin on hold: `arguments`, then the signature unless there's no key.
    private func spendHold(_ coin: UTXO, tag: Data, arguments: Data = Data(), sequence: UInt64 = 0, privateKey: Data?, to destination: Data, feeRate: Double = 0, cap: UInt64 = maxFeeSompi,
                           sigOps: UInt8 = 1) throws -> KaspaRpcTransaction {
        try KasiaTransactionBuilder.buildContractSpend(
            coins: [coin], redeem: holdRedeem, lockingScript: holdScript, arguments: arguments, tag: tag, sigOps: sigOps,
            lockTime: 0, sequence: sequence, payload: Data(), privateKey: privateKey
        ) { least in
            let fee = Self.priced(least, feeRate: feeRate, moving: coin.amount, cap: cap)
            return fee < coin.amount ? [(coin.amount - fee, destination)] : nil
        }
    }

    /// Past its wait: to whoever it's for, as `proof` shows. Nobody's signature is needed.
    func send(_ coin: UTXO, to recipientAddress: String, proof: Data, feeRate: Double = 0) throws -> KaspaRpcTransaction {
        guard let recipient = KaspaAddress.scriptPublicKey(from: recipientAddress) else { throw KasiaError.invalidAddress }
        return try spendHold(coin, tag: Self.sendTag, arguments: Self.pushed(proof), sequence: waitScore, privateKey: nil, to: recipient, feeRate: feeRate)
    }

    /// Speed Up: the same, at once, by the Recovery Phrase.
    func hurry(_ coin: UTXO, to recipientAddress: String, proof: Data, recoveryKey: Data, feeRate: Double = 0) throws -> KaspaRpcTransaction {
        guard let recipient = KaspaAddress.scriptPublicKey(from: recipientAddress) else { throw KasiaError.invalidAddress }
        let key = try own(recoveryKey)
        return try spendHold(coin, tag: Self.hurryTag, arguments: Self.pushed(proof) + Self.pushed(key.shown), privateKey: key.key, to: recipient, feeRate: feeRate)
    }

    /// This rule's recovery key from the phrase's, checked against this vault, or `notThisVault`.
    private func own(_ recoveryKey: Data) throws -> (key: Data, shown: Data) {
        guard let key = Self.placePrivateKey(recoveryKey, .recovery, at: Place(vault: vault, index: index)), let shown = Self.publicKey(key),
              KachatNames.blake2b256(shown) == recoveryHash else { throw Failure.notThisVault }
        return (key, shown)
    }

    /// To the Safe Address, at any time until it has left: the Recovery Phrase only.
    func cancel(_ coin: UTXO, recoveryKey: Data, feeRate: Double = 0) throws -> KaspaRpcTransaction {
        let key = try own(recoveryKey)
        return try spendHold(coin, tag: Self.cancelTag, arguments: Self.pushed(key.shown), privateKey: key.key, to: safe, feeRate: feeRate, cap: Self.maxExitFeeSompi)
    }

    /// Put Back in Vault, at any time until it has left: the account's words. Straight to `target`, a later rule of the same vault
    /// (the one it's on now: owner, 2026-12-21), where everything waits again. `chain` is the vault's, for the path.
    func back(_ coin: UTXO, to target: WaitingPeriod, chain: [WaitingPeriod], root: Data, feeRate: Double = 0) throws -> KaspaRpcTransaction {
        // another vault's chain, or a target not on it, isn't "the last address" (audit 2026-12-21 L-Vaults)
        guard target.vault == vault, chain.indices.contains(target.index), chain[target.index] == target else { throw Failure.notThisVault }
        guard target.index > index else { throw Failure.lastAddress }
        let path = Ahead.of(chain, after: index).path(target.index)
        // what the contract will work out, checked here first
        guard Ahead.climb(target.lockingScript, place: target.index, path: path) == ahead else { throw Failure.notThisVault }
        return try spendHold(coin, tag: Self.backTag, arguments: Self.pushed(small: target.index) + Self.pushed(path),
                             privateKey: Self.spendKey(root: root, vault: vault, index: index), to: target.lockingScript, feeRate: feeRate,
                             // its ten hashes run past what one signature operation's worth of script units covers (Kaspa's engine)
                             sigOps: 2)
    }

    /// Everything one spend can carry from this rule to the Safe Address, at any time: the recovery key only.
    func recover(_ all: [UTXO], recoveryKey: Data, feeRate: Double = 0) throws -> KaspaRpcTransaction {
        let key = try own(recoveryKey)
        let coins = Self.usable(all)
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: coins, redeem: redeem, lockingScript: lockingScript, arguments: Self.pushed(key.shown), tag: Self.recoverTag, sigOps: 1,
            lockTime: 0, sequence: 0, payload: Data(), privateKey: key.key
        ) { [safe] least in
            let fee = Self.priced(least, feeRate: feeRate, moving: total)
            return fee < total ? [(total - fee, safe)] : nil
        }
    }

    // MARK: The Trusted Address (owner, 2026-12-15: a lost Recovery Phrase)

    /// Everything one spend can carry from this rule to the Trusted Address, at once: the rule's own key, from the words.
    func escape(_ all: [UTXO], root: Data, feeRate: Double = 0) throws -> KaspaRpcTransaction {
        let coins = Self.usable(all)
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: coins, redeem: redeem, lockingScript: lockingScript, arguments: Self.pushed(trustedSecret), tag: Self.escapeTag, sigOps: 1,
            lockTime: 0, sequence: 0, payload: Data(), privateKey: Self.spendKey(root: root, vault: vault, index: index)
        ) { [trusted] least in
            let fee = Self.priced(least, feeRate: feeRate, moving: total, cap: Self.maxEscapeFeeSompi(moving: total))
            return fee < total ? [(total - fee, trusted)] : nil
        }
    }

    /// A withdrawal on hold to the Trusted Address instead, before it leaves: the key of the rule that started it.
    func escapeHold(_ coin: UTXO, root: Data, feeRate: Double = 0) throws -> KaspaRpcTransaction {
        try spendHold(coin, tag: Self.escapeTag, arguments: Self.pushed(trustedSecret), privateKey: Self.spendKey(root: root, vault: vault, index: index), to: trusted,
                      feeRate: feeRate, cap: Self.maxEscapeFeeSompi(moving: coin.amount))
    }

    /// Up to eight of one Safe Address's coins to the Trusted Address: the account's escape key. `safeKey` is the phrase's public
    /// one.
    static func escapeSafe(_ all: [UTXO], at place: Place, safeKey base: Data, trusted: Data, root: Data, feeRate: Double = 0) throws -> KaspaRpcTransaction {
        let escapeKey = safeEscapeKey(root: root, at: place)
        guard let escape = publicKey(escapeKey), let safeKey = placePublicKey(base, .safe, at: place) else { throw KasiaError.invalidAddress }
        let secret = trustedSecret(root: root, at: place)
        let redeem = safeRedeem(safeKey: safeKey, escapeKey: escape, trustedHash: trustedHash(trusted, secret: secret))
        let coins = usable(all)
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: coins, redeem: redeem, lockingScript: KachatNames.Codec.p2shScript(redeem), arguments: pushed(secret), tag: escapeTag, sigOps: 1,
            lockTime: 0, sequence: 0, payload: Data(), privateKey: escapeKey
        ) { least in
            let fee = priced(least, feeRate: feeRate, moving: total, cap: maxEscapeFeeSompi(moving: total))
            return fee < total ? [(total - fee, trusted)] : nil
        }
    }

    /// Up to eight of one Safe Address's coins anywhere: the Recovery Phrase's Safe Address key (`spend`).
    static func spendSafe(_ all: [UTXO], at place: Place, to destination: Data, safePrivateKey base: Data, trusted: Data, root: Data, feeRate: Double = 0) throws -> KaspaRpcTransaction {
        guard let safePrivateKey = placePrivateKey(base, .safe, at: place), let safeKey = publicKey(safePrivateKey),
              let escape = publicKey(safeEscapeKey(root: root, at: place)) else { throw KasiaError.invalidAddress }
        let secret = trustedSecret(root: root, at: place)
        let redeem = safeRedeem(safeKey: safeKey, escapeKey: escape, trustedHash: trustedHash(trusted, secret: secret))
        let coins = usable(all)
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: coins, redeem: redeem, lockingScript: KachatNames.Codec.p2shScript(redeem), arguments: Data(), tag: safeSpendTag, sigOps: 1,
            lockTime: 0, sequence: 0, payload: Data(), privateKey: safePrivateKey
        ) { least in
            let fee = priced(least, feeRate: feeRate, moving: total, cap: maxFeeSompi)
            return fee < total ? [(total - fee, destination)] : nil
        }
    }

    /// What a spend of one of these scripts did, by its tag; nil when it isn't one of them.
    static func move(redeem: Data, tag: Data, payloadHex: String) -> ExplorerTxKind? {
        if redeem.starts(with: Piece.safeStart), redeem.suffix(Piece.safeEnd.count) == Piece.safeEnd {
            return tag == escapeTag ? .waitingEscaped : nil
        }
        if redeem.starts(with: Piece.ruleStart), redeem.suffix(Piece.ruleEnd.count) == Piece.ruleEnd {
            if tag == recoverTag { return .waitingCancelled }
            if tag == escapeTag { return .waitingEscaped }
            guard tag == spendTag else { return nil }
            return payloadHex.lowercased().hasPrefix(payloadPrefix.hexString) ? .waitingHeld : .waitingAdded
        }
        guard redeem.starts(with: Piece.holdStart), redeem.suffix(Piece.holdEnd.count) == Piece.holdEnd else { return nil }
        switch tag {
        case sendTag, hurryTag: return .waitingSent
        case cancelTag: return .waitingCancelled
        case escapeTag: return .waitingEscaped
        case backTag: return .waitingBack
        default: return nil
        }
    }

    #if DEBUG
    static var tagsForTest: [String: Data] {
        ["start": spendTag, "recover": recoverTag, "send": sendTag, "hurry": hurryTag, "cancel": cancelTag, "escape": escapeTag, "back": backTag,
         "safeSpend": safeSpendTag]
    }
    #endif
}
