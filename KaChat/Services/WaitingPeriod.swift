import CryptoKit
import Foundation
import P256K

// Covenants' first rule (owner, 2026-12-04): Kaspa that can't be sent straight away. A send is put on hold first, for
// as long as the rule says, and can be cancelled until it leaves. The network holds the rule
// (contracts/waiting_period.sil and waiting_period_hold.sil), whoever has the key: K only starts sends, pushes them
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
        HKDF<CryptoKit.SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), info: Data(info.utf8), outputByteCount: count)
            .withUnsafeBytes { Data($0) }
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
            if redeem.count == GiftRequestPot.head.count + 32 + GiftRequestPot.tail.count, redeem.starts(with: GiftRequestPot.head),
               redeem.suffix(GiftRequestPot.tail.count) == GiftRequestPot.tail {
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

/// One rule's contract: its script, its address, and what it puts a send in.
struct WaitingPeriod: Equatable {
    /// Seconds. What's offered: the words bring a rule back because there are only these. Add to them; never change or
    /// drop one.
    static let choices: [Int] = [600, 3600, 43_200, 86_400, 259_200, 604_800]
    /// How many rules one wait's chain has, one for every spend. Never changed: every address depends on it.
    static let chainLength = 1_000
    /// Kaspa counts ten a second.
    static let scorePerSecond: UInt64 = 10
    /// As many coins as one spend can use, and the most it can pay the network, as the contracts have them.
    static let maxCoins = 8
    static let maxFeeSompi: UInt64 = 10_000_000
    /// The least that can be sent, or left behind: a smaller coin costs too much to keep on the network.
    static let minimumSompi: UInt64 = 20_000_000
    /// The least put under one: enough to send some and leave some.
    static let minimumDepositSompi: UInt64 = 50_000_000

    let wait: Int
    /// Its place in the chain.
    let index: Int
    /// X-only, shown by the first spend.
    let owner: Data
    /// Of the key that cancels this rule's sends: only its hash is ever shown before it's used.
    let cancelHash: Data
    /// The script of the rule after this one, where everything that isn't sent goes.
    let next: Data

    var waitScore: UInt64 { UInt64(wait) * Self.scorePerSecond }

    private static let spendTag = Data([0xbb, 0xdd, 0x09, 0x4a])
    private static let sendTag = Data([0x15, 0x1a, 0x4c, 0x95])
    private static let cancelTag = Data([0x76, 0x68, 0x51, 0x1c])
    static let payloadPrefix = "kmr:1:hold:"
    /// After the last rule there is none: nothing can be spent to this.
    static let nowhere = Data(repeating: 0, count: 35)

    static func spendKey(root: Data, wait: Int, index: Int) -> Data { CovenantKeys.derive(root, "waiting:\(wait):\(index):spend", 32) }
    static func cancelKey(root: Data, wait: Int, index: Int) -> Data { CovenantKeys.derive(root, "waiting:\(wait):\(index):cancel", 32) }

    private static func publicKey(_ key: Data) -> Data? { (try? P256K.Schnorr.PrivateKey(dataRepresentation: key)).map { Data($0.xonly.bytes) } }

    /// The chain of one wait, from its last rule back: each has the script of the one after it.
    static func chain(root: Data, wait: Int, length: Int = chainLength) -> [WaitingPeriod] {
        var rules: [WaitingPeriod] = []
        var next = nowhere
        for index in (0..<length).reversed() {
            guard let owner = publicKey(spendKey(root: root, wait: wait, index: index)),
                  let cancel = publicKey(cancelKey(root: root, wait: wait, index: index)) else { return [] }
            let rule = WaitingPeriod(wait: wait, index: index, owner: owner, cancelHash: KachatNames.blake2b256(cancel), next: next)
            rules.append(rule)
            next = rule.lockingScript
        }
        return rules.reversed()
    }

    // MARK: The scripts, as silverc makes them (`WaitingPeriodSelfTest`)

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

    private static func pushed(_ data: Data) -> Data {
        data.count <= 75 ? Data([UInt8(data.count)]) + data : Data([0x4c, UInt8(data.count)]) + data
    }

    /// A script as the contracts see it on an output: its version first.
    private static func versioned(_ script: Data) -> Data { Data([0, 0]) + script }

    private enum Piece {
        static let headStart = hex("7604") + sendTag + hex("876375")
        static let headEnd = hex("7600050000000001a569b1b3519c69b4519c6900c3aa20")
        static let tailStart = hex("876900c200be048096980094a26951677604") + cancelTag + hex("876375788201209d75768201419d7578aa20")
        static let tailMiddle = hex("8769765279ac69b3519c69b4519c6900c325")
        static let tailEnd = hex("876900c200be048096980094a269757551676a6868")
        static let ruleStart = hex("7604") + spendTag + hex("876375788201209d75768201419d757620")
        static let ruleHold = hex("ac69")
        static let rulePay = hex("52797e")
        static let ruleFirst = hex("7e00c3765279aa02000001aa7e01207e7c7e01877e877825")
        static let ruleSecond = hex("879b6900c2b452a169b4529c6351c325")
        static let ruleEnd = hex("87697651c293776800b358a16900b3787853799458a169")
            + hex(String(repeating: "7652799f6376547978be93557a75785193537a757b75727b68", count: maxCoins))
            + hex("54795479048096980094a26975757575757575757551676a68")
    }

    /// OnHold's script around who it's for.
    var holdHead: Data { Self.joined([Piece.headStart, Self.pushed(number: waitScore), Piece.headEnd]) }
    var holdTail: Data { Self.joined([Piece.tailStart, cancelHash, Piece.tailMiddle, Self.versioned(next), Piece.tailEnd]) }

    var redeem: Data {
        Self.joined([
            Piece.ruleStart, owner, Piece.ruleHold, Self.pushed(holdHead), Piece.rulePay, Self.pushed(holdTail),
            Piece.ruleFirst, Self.versioned(next), Piece.ruleSecond, Self.versioned(next), Piece.ruleEnd,
        ])
    }

    var lockingScript: Data { KachatNames.Codec.p2shScript(redeem) }
    var address: String? { KachatNamesService.p2shAddress(script: lockingScript) }

    private static func recipientHash(_ script: Data) -> Data { KachatNames.blake2b256(versioned(script)) }

    /// What a send for this address waits in.
    func hold(for recipient: Data) -> (redeem: Data, lockingScript: Data) {
        let redeem = Self.joined([holdHead, Self.recipientHash(recipient), holdTail])
        return (redeem, KachatNames.Codec.p2shScript(redeem))
    }

    func holdAddress(for recipientAddress: String) -> String? {
        KaspaAddress.scriptPublicKey(from: recipientAddress).flatMap { KachatNamesService.p2shAddress(script: hold(for: $0).lockingScript) }
    }

    // MARK: Spending

    enum Failure: LocalizedError {
        case tooSmall
        case leavesTooLittle
        case notEnough
        case tooManyCoins(UInt64)

        var errorDescription: String? {
            let minimum = "\(KaspaUnit.plain(WaitingPeriod.minimumSompi)) \(KaspaUnit.symbol)"
            switch self {
            case .tooSmall: return String(format: AppLocalization.string("Send at least %@."), minimum)
            case .leavesTooLittle: return String(format: AppLocalization.string("Leave at least %@, or send everything."), minimum)
            case .notEnough: return AppLocalization.string("This is more than this rule holds.")
            case .tooManyCoins(let most):
                return String(format: AppLocalization.string("One send can carry %@ from here. Send the rest after it."), "\(KaspaUnit.plain(most)) \(KaspaUnit.symbol)")
            }
        }
    }

    /// The largest first, as many as one spend can use.
    static func usable(_ coins: [UTXO]) -> [UTXO] { Array(coins.sorted { $0.amount > $1.amount }.prefix(maxCoins)) }

    private func spend(_ coins: [UTXO], recipientHash: Data, payload: Data, root: Data, outputs: @escaping (UInt64) -> [(value: UInt64, script: Data)]?) throws -> KaspaRpcTransaction {
        try KasiaTransactionBuilder.buildContractSpend(
            coins: coins, redeem: redeem, lockingScript: lockingScript, arguments: Self.pushed(recipientHash), tag: Self.spendTag, sigOps: 1,
            lockTime: 0, sequence: 0, payload: payload, privateKey: Self.spendKey(root: root, wait: wait, index: index), outputs: outputs
        )
    }

    /// Puts `amount` on hold for `recipientAddress`; the rest goes to the next rule. Nil sends everything one
    /// transaction can carry.
    func start(amount: UInt64?, to recipientAddress: String, coins all: [UTXO], root: Data) throws -> KaspaRpcTransaction {
        guard let recipient = KaspaAddress.scriptPublicKey(from: recipientAddress) else { throw KasiaError.invalidAddress }
        let hold = hold(for: recipient).lockingScript
        let hash = Self.recipientHash(recipient)
        let payload = Data((Self.payloadPrefix + recipientAddress.lowercased()).utf8)
        // every coin that fits, even when fewer would do: this spend shows the key, so nothing should stay behind it
        let coins = Self.usable(all)
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        guard let amount else { return try spend(coins, recipientHash: hash, payload: payload, root: root) { $0 < total ? [(total - $0, hold)] : nil } }
        guard all.reduce(UInt64(0), { $0.addingSaturated($1.amount) }) > amount else { throw Failure.notEnough }
        guard total > amount else { throw Failure.tooManyCoins(total) }
        guard next != Self.nowhere else { throw Failure.leavesTooLittle }
        // the fee is worked out on what's left before it
        guard total - amount >= Self.minimumSompi.addingSaturated(Self.maxFeeSompi / 2) else {
            let whole = try spend(coins, recipientHash: hash, payload: payload, root: root) { $0 < total ? [(total - $0, hold)] : nil }
            // a hundredth of a Kaspa more or less than everything is everything, however little that is
            guard whole.outputs[0].value >= amount, whole.outputs[0].value - amount < min(1_000_000, max(1, amount / 10)) else {
                throw amount < Self.minimumSompi ? Failure.tooSmall : Failure.leavesTooLittle
            }
            return whole
        }
        guard amount >= Self.minimumSompi else { throw Failure.tooSmall }
        return try spend(coins, recipientHash: hash, payload: payload, root: root) { fee in
            total > amount.addingSaturated(fee) ? [(amount, hold), (total - amount - fee, next)] : nil
        }
    }

    /// Everything to the next rule, with no wait: for Kaspa on an address whose key has been shown.
    func move(_ all: [UTXO], root: Data) throws -> KaspaRpcTransaction {
        guard next != Self.nowhere else { throw Failure.notEnough }
        let coins = Self.usable(all)
        let total = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        return try spend(coins, recipientHash: Data(repeating: 0, count: 32), payload: Data(), root: root) { $0 < total ? [(total - $0, next)] : nil }
    }

    /// Past its wait: to whoever it's for. Nobody's signature is needed.
    func send(_ coin: UTXO, to recipientAddress: String) throws -> KaspaRpcTransaction {
        guard let recipient = KaspaAddress.scriptPublicKey(from: recipientAddress) else { throw KasiaError.invalidAddress }
        let hold = hold(for: recipient)
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: [coin], redeem: hold.redeem, lockingScript: hold.lockingScript, arguments: Data(), tag: Self.sendTag, sigOps: 1,
            lockTime: 0, sequence: waitScore, payload: Data(), privateKey: nil
        ) { $0 < coin.amount ? [(coin.amount - $0, recipient)] : nil }
    }

    /// To the next rule, at any time until it has left.
    func cancel(_ coin: UTXO, for recipientAddress: String, root: Data) throws -> KaspaRpcTransaction {
        guard let recipient = KaspaAddress.scriptPublicKey(from: recipientAddress) else { throw KasiaError.invalidAddress }
        let hold = hold(for: recipient)
        let key = Self.cancelKey(root: root, wait: wait, index: index)
        guard let shown = Self.publicKey(key) else { throw KasiaError.invalidAddress }
        return try KasiaTransactionBuilder.buildContractSpend(
            coins: [coin], redeem: hold.redeem, lockingScript: hold.lockingScript, arguments: Self.pushed(shown), tag: Self.cancelTag, sigOps: 1,
            lockTime: 0, sequence: 0, payload: Data(), privateKey: key
        ) { $0 < coin.amount ? [(coin.amount - $0, next)] : nil }
    }

    /// What a spend of one of these scripts did, by its tag; nil when it isn't one of them.
    static func move(redeem: Data, tag: Data, payloadHex: String) -> ExplorerTxKind? {
        if tag == spendTag, redeem.starts(with: Piece.ruleStart), redeem.suffix(Piece.ruleEnd.count) == Piece.ruleEnd {
            return payloadHex.lowercased().hasPrefix(Data(payloadPrefix.utf8).hexString) ? .waitingHeld : .waitingAdded
        }
        guard tag == sendTag || tag == cancelTag, redeem.starts(with: Piece.headStart), redeem.suffix(Piece.tailEnd.count) == Piece.tailEnd else { return nil }
        return tag == sendTag ? .waitingSent : .waitingCancelled
    }

    #if DEBUG
    static var tagsForTest: (spend: Data, send: Data, cancel: Data) { (spendTag, sendTag, cancelTag) }
    #endif
}
