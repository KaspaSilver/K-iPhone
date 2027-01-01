import Foundation
import P256K

/// Payments that went out and aren't in a block yet (owner, 2026-12-17: the least fee is always what a send starts with; one that
/// doesn't go through fast says so, and its fee can be raised). A node swaps a waiting payment for another that spends the same coins at a
/// higher rate (`SubmitTransactionReplacement`), so only one of the two can ever land: raising a fee never pays twice.
@MainActor
final class SlowSends: ObservableObject {
    static let shared = SlowSends()
    private init() {}

    struct Coin: Codable, Equatable {
        let txId: String
        let index: UInt32
        let sompi: UInt64
        let address: String
        /// nil: the Chatting Address.
        let spendingIndex: Int?
    }
    struct Out: Codable, Equatable {
        var sompi: UInt64
        let script: String
    }
    /// A chat's payment: its message follows the payment's id.
    struct Chat: Codable, Equatable {
        let contact: String
        let memo: String
        var tipPostId: String?
        /// Paid from another address than the chatting one, which tells the chat about it.
        var tells = false
    }

    struct Pending: Codable, Identifiable, Equatable {
        /// The first try's.
        let id: String
        /// Every try's, the newest last: any of them may be the one that lands.
        var txIds: [String]
        /// What each try pays, as `txIds`: less when the fee came out of it.
        var amounts: [UInt64] = []
        let owner: String
        let coins: [Coin]
        /// The payment first, then what's left over, if anything.
        var outputs: [Out]
        let payload: String
        let recipient: String
        /// The least the network takes for one this size.
        let least: UInt64
        let startedAt: Date
        var chat: Chat?
        /// The owner was told it's waiting.
        var isTold = false
        /// Something sent since spends what's left over from it: that would go with it.
        var isSpentOn = false
        /// The try the chat's row, the notice and a gift name now: nil, the newest. A raise whose answer was lost leaves it on the try before.
        var follows: String?
        /// What it pays can't change (a swap's deposit: the exchange was made for that amount), so a fee is only raised out of what's left over.
        var keepsAmount = false

        var shownId: String { follows ?? txIds.last ?? id }

        var sompi: UInt64 { outputs.first?.sompi ?? 0 }
        /// What one of its tries pays: less when that try's fee came out of it.
        func sompi(of txId: String) -> UInt64 {
            txIds.firstIndex(of: txId).flatMap { amounts.indices.contains($0) ? amounts[$0] : nil } ?? sompi
        }
        var fee: UInt64 {
            let paid = outputs.reduce(UInt64(0)) { $0.addingSaturated($1.sompi) }
            let spent = coins.reduce(UInt64(0)) { $0.addingSaturated($1.sompi) }
            return spent > paid ? spent - paid : 0
        }
        /// The larger of its two masses, which is what a node divides its fee by.
        func mass(_ outputs: [Out]) -> UInt64 {
            max(least / KaspaFeePolicy.minimumRelayFeePerGramSompi,
                KasiaTransactionBuilder.storageMass(inputAmounts: coins.map(\.sompi), outputAmounts: outputs.map(\.sompi)))
        }
        func rate(_ outputs: [Out], fee: UInt64) -> Double { Double(fee) / Double(max(mass(outputs), 1)) }

        /// The same payment at another fee: out of what's left over, or of the amount when nothing is. Nil when there isn't enough.
        func outputs(fee wanted: UInt64) -> [Out]? {
            guard wanted > fee else { return nil }
            let extra = wanted - fee
            var made = outputs
            let from = made.count > 1 ? 1 : 0
            // a payload (a chat payment's note, a tip) seals the amount: it can't change under it (audit 2026-12-20)
            guard from == 1 || (!keepsAmount && payload.isEmpty) else { return nil }
            guard made.indices.contains(from), made[from].sompi > extra else { return nil }
            made[from].sompi -= extra
            return KasiaTransactionBuilder.fitsStorageMass(inputAmounts: coins.map(\.sompi), outputAmounts: made.map(\.sompi)) ? made : nil
        }
        /// Nothing left over, and the amount can't pay the extra: a Max chat payment or tip (its note seals the amount).
        var amountIsFixed: Bool { outputs.count < 2 && (keepsAmount || !payload.isEmpty) }
        /// Whether a node would take it in the first one's place: its rate has to be higher.
        func replaces(at wanted: UInt64) -> Bool {
            guard let made = outputs(fee: wanted) else { return false }
            return rate(made, fee: wanted) > rate(outputs, fee: fee) * 1.01
        }
    }

    @Published private(set) var waiting: [Pending] = []
    /// Saved entries this build can't read, kept as they are (`SavedList`).
    private var unreadable: [Data] = []
    /// When each one was first not found by any node, and how many looks in a row since: one bad read is never "dropped" (audit 2026-12-17-2 H1).
    private var unknownSince: [String: (since: Date, looks: Int)] = [:]
    private var account: String?
    private var loop: Task<Void, Never>?
    /// The ones a screen is showing right now: no banner for those.
    private var onScreen: Set<String> = []
    /// The try that landed and what it paid, by the payment's id, while K runs: Sent says that one's (audit 2026-12-28).
    private var landedNow: [String: (txId: String, sompi: UInt64)] = [:]
    func landedTry(_ id: String) -> (txId: String, sompi: UInt64)? { landedNow[id] }
    func landedSompi(_ txId: String) -> UInt64? { landedNow.values.first { $0.txId == txId }?.sompi }

    static func key(_ owner: String) -> String { "kachat_slow_sends_v1_\(owner.lowercased())" }

    private func load() {
        let current = WalletManager.shared.currentWallet?.publicAddress
        guard current != account else { return }
        loop?.cancel()
        loop = nil
        onScreen = []
        account = current
        unknownSince = [:]
        let saved = current.flatMap { SavedList.load(Pending.self, key: Self.key($0)) }
        waiting = saved?.items ?? []
        unreadable = saved?.unreadable ?? []
    }
    private func save() {
        guard let account else { return }
        if waiting.isEmpty, unreadable.isEmpty { UserDefaults.standard.removeObject(forKey: Self.key(account)) } else {
            SavedList.save(waiting, keeping: unreadable, key: Self.key(account))
        }
    }
    /// What a view may read without loading (a body must not publish).
    func peek(_ txId: String) -> Pending? {
        guard account == WalletManager.shared.currentWallet?.publicAddress else { return nil }
        return waiting.first { $0.txIds.contains(txId.lowercased()) }
    }
    func reset() {
        loop?.cancel()
        loop = nil
        account = nil
        waiting = []
        unreadable = []
        unknownSince = [:]
        onScreen = []
    }

    func pending(_ txId: String) -> Pending? {
        load()
        return waiting.first { $0.txIds.contains(txId.lowercased()) }
    }

    // MARK: Watching

    /// Right after a send went out. `sources`: the spending index of each address it spends from, none for the chatting one.
    func watch(_ tx: KaspaRpcTransaction, txId: String, spent candidates: [UTXO], sources: [String: Int], owner: String, recipient: String, chat: Chat? = nil,
               keepsAmount: Bool = false) {
        load()
        guard owner == account, !waiting.contains(where: { $0.txIds.contains(txId.lowercased()) }) else { return }
        let byOutpoint = Dictionary(candidates.map { ("\($0.outpoint.transactionId.lowercased()):\($0.outpoint.index)", $0) }, uniquingKeysWith: { first, _ in first })
        let coins = tx.inputs.compactMap { input -> Coin? in
            guard let coin = byOutpoint["\(input.previousOutpoint.transactionId.lowercased()):\(input.previousOutpoint.index)"],
                  let address = KaspaAddress.address(fromScriptPublicKey: coin.scriptPublicKey, hrp: KachatNamesService.addressPrefix) else { return nil }
            return Coin(txId: coin.outpoint.transactionId, index: coin.outpoint.index, sompi: coin.amount, address: address,
                        spendingIndex: sources.first { $0.key.lowercased() == address.lowercased() }?.value)
        }
        // a plain one, all of it known: anything else isn't rebuilt here
        guard coins.count == tx.inputs.count, !tx.outputs.isEmpty, tx.outputs.count <= 2, tx.version == 0 else { return }
        waiting.append(Pending(id: txId.lowercased(), txIds: [txId.lowercased()], amounts: [tx.outputs[0].value], owner: owner, coins: coins,
                               outputs: tx.outputs.map { Out(sompi: $0.value, script: $0.scriptPublicKey.script.hexString) },
                               payload: tx.payload.hexString, recipient: recipient, least: KasiaTransactionBuilder.leastFee(of: tx), startedAt: Date(), chat: chat,
                               keepsAmount: keepsAmount))
        if waiting.count > 20 { waiting.removeFirst(waiting.count - 20) }
        save()
        start()
    }

    /// What it pays can't change (a swap's deposit).
    func keepAmount(of txId: String) {
        load()
        guard let index = waiting.firstIndex(where: { $0.txIds.contains(txId.lowercased()) }) else { return }
        waiting[index].keepsAmount = true
        save()
    }

    /// Its id went to somebody else (a website): a replacement's they would never hear of.
    func forget(_ txId: String) {
        load()
        waiting.removeAll { $0.txIds.contains(txId.lowercased()) }
        save()
    }

    /// Coins something sent just spent, which may be what a waiting one leaves over.
    func noteSpent(_ outpoints: [UTXO.Outpoint]) {
        guard !waiting.isEmpty else { return }
        let parents = Set(outpoints.map { $0.transactionId.lowercased() })
        var changed = false
        for index in waiting.indices where !waiting[index].isSpentOn && !parents.isDisjoint(with: waiting[index].txIds) {
            waiting[index].isSpentOn = true
            changed = true
        }
        if changed { save() }
    }

    enum Landing: Equatable { case landed(String), waiting, unknown }

    /// Where it is, as far as a node can say. Waiting only when a node holds it.
    func look(_ pending: Pending) async -> Landing {
        let addresses = Set(pending.outputs.compactMap { out in
            Data(hexString: out.script).flatMap { KaspaAddress.address(fromScriptPublicKey: $0, hrp: KachatNamesService.addressPrefix) }
        })
        func landed() async -> String? {
            guard let coins = try? await ChatService.shared.nodeAnsweredUtxos(Array(addresses)) else { return nil }
            return coins.first { $0.blockDaaScore > 0 && pending.txIds.contains($0.outpoint.transactionId.lowercased()) }?.outpoint.transactionId.lowercased()
        }
        // a node holding it first: while it waits, no coin read (audit 2026-12-21 B3). A try a node still holds a moment after
        // another landed only delays the answer to the next look; a raise then is refused by the node, never paid twice.
        for txId in pending.txIds.reversed() {
            if let entry = await NodePoolService.shared.getMempoolEntry(txId: txId), !entry.isOrphan { return .waiting }
        }
        if let txId = await landed() { return .landed(txId) }
        // paid, and spent again already
        if Date().timeIntervalSince(pending.startedAt) > 30 {
            for txId in pending.txIds where await NodePoolService.isAcceptedViaREST(txId: txId, builtInOnly: true) { return .landed(txId) }
        }
        return .unknown
    }

    /// Until it's in a block, ten seconds at most: `.waiting` only when a node still has it waiting at the end.
    func landing(of txId: String, within seconds: Double = 10) async -> Landing {
        guard let found = pending(txId) else { return .unknown }
        onScreen.insert(found.id)
        let end = Date().addingTimeInterval(seconds)
        var last = Landing.unknown
        while Date() < end {
            guard let now = pending(txId) else { break }
            last = await look(now)
            if case .landed(let landed) = last {
                done(now.id, landed)
                return last
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        // nothing is shown about it: it's watched here
        if last != .waiting { onScreen.remove(found.id) }
        return last
    }
    /// A screen about it is up: no banner over that.
    func hold(_ id: String) { onScreen.insert(id) }
    /// The screen that showed it is gone: it's watched here again. They know it's waiting, so it's a quiet row in the bell; a
    /// chat-only account has no bell, so it's told (audit 2026-12-31-2 L).
    func leave(_ id: String) {
        guard onScreen.remove(id) != nil, let index = waiting.firstIndex(where: { $0.id == id }), !waiting[index].isTold else { return }
        tell(index, rings: ChatOnly.isOn)
    }
    func leaveAll() { Array(onScreen).forEach(leave) }
    private func tell(_ index: Int, rings: Bool) {
        waiting[index].isTold = true
        save()
        let item = waiting[index]
        let title = AppLocalization.string("Your Payment Is Still Waiting")
        let body = AppLocalization.string("Tap to raise its fee.") + " " + Self.summary(item)
        GlobalNotificationCenter.shared.record(id: "slow-send-\(item.id)", source: .wallet, title: title, body: body,
                                               timestamp: Int64(Date().timeIntervalSince1970 * 1000), targetId: Self.bellTarget + item.id)
        if rings { InAppBanner.post(txId: "slow-\(item.id)", title: title, body: body, threadIdentifier: "slow-sends", sound: true) }
    }

    private func done(_ id: String, _ landed: String) {
        guard let item = waiting.first(where: { $0.id == id }) else { return }
        landedNow[id] = (landed, item.sompi(of: landed))
        // an earlier try got there before the last one reached every node: what the others left over never exists
        ChatService.shared.dropOfferedChange(of: item.txIds.filter { $0 != landed })
        if item.shownId != landed { follow(item, from: item.shownId, to: landed) }
        unknownSince[id] = nil
        waiting.removeAll { $0.id == id }
        save()
        GlobalNotificationCenter.shared.remove(id: "slow-send-\(id)")
        if item.isTold, !onScreen.contains(id) {
            InAppBanner.post(txId: "\(id)-through", title: AppLocalization.string("Your Payment Went Through"), body: Self.summary(item), threadIdentifier: "slow-sends", sound: false)
        }
        onScreen.remove(id)
    }

    /// What names this payment by its id goes with the try that counts.
    private func follow(_ item: Pending, from old: String, to new: String) {
        let amount = item.sompi(of:)
        if let chat = item.chat { ChatService.shared.movePaymentRow(from: old, to: new, chat: chat, was: amount(old), sompi: amount(new), owner: item.owner) }
        KaspaGiftManager.shared.sendReplaced(old: old, new: new, sompi: amount(new))
        // a gift request's Gifted names the try that counts (audit 2026-12-21 L-Gifts)
        GiftRequestManager.shared.sendReplaced(old: old, new: new, sompi: amount(new))
        SwapService.shared.sendReplaced(old: old, new: new)
        AddressActivityNotifier.shared.markOwnTransaction(new)
    }

    static func summary(_ item: Pending) -> String {
        String(format: AppLocalization.string("%1$@ to %2$@"), "\(KaspaUnit.plain(item.sompi)) \(KaspaUnit.symbol)", name(item.recipient))
    }
    static func knownName(_ address: String) -> String? {
        if KaspaGiftManager.shared.given.contains(where: { $0.address == address }) { return AppLocalization.string("Kaspa Gift") }
        return WalletManager.shared.ownAddressLabel(for: address)
    }
    static func name(_ address: String) -> String {
        knownName(address)
            ?? ContactsManager.shared.getContact(byAddress: address).map { ContactsManager.shared.displayName(for: $0) }
            ?? "\(address.prefix(12))…\(address.suffix(6))"
    }

    /// On opening K too: what was left waiting.
    func run() {
        load()
        start()
    }

    private func start() {
        guard loop == nil, !waiting.isEmpty else { return }
        loop = Task { [weak self] in
            var round = 0
            while !Task.isCancelled {
                // quick at first, then with everything else that asks the network
                if round < 6 { try? await Task.sleep(nanoseconds: 5_000_000_000) } else { await ForegroundBeat.sleepUntilNextBeat(offset: 4) }
                round += 1
                guard let self, !Task.isCancelled else { return }
                await AppActiveGate.untilActive()
                await self.lookAll()
                if self.waiting.isEmpty { break }
            }
            if !Task.isCancelled { self?.loop = nil }
        }
    }

    private func lookAll() async {
        for item in waiting where !onScreen.contains(item.id) {
            let owner = account
            let now = await look(item)
            guard owner == account, owner != nil, let kept = waiting.first(where: { $0.id == item.id }) else { return }
            let age = Date().timeIntervalSince(item.startedAt)
            if case .landed(let landed) = now { done(item.id, landed); continue }
            if now == .waiting {
                // its coins stay out of every pick for as long as it waits
                ChatService.shared.reserveSpentOutpoints(item.coins.map { .init(transactionId: $0.txId, index: $0.index) })
            }
            if now == .unknown {
                let seen = unknownSince[item.id] ?? (Date(), 0)
                unknownSince[item.id] = (seen.since, seen.looks + 1)
                // longer than its coins stay held back, and over several looks: a node's bad answer, or one node evicting it, isn't "dropped"
                if age > 3_600, Date().timeIntervalSince(seen.since) > 900, seen.looks + 1 >= 4 {
                    await dropped(item)
                    continue
                }
            } else {
                unknownSince[item.id] = nil
            }
            guard now == .waiting, !kept.isTold, age > 25, !onScreen.contains(item.id) else { continue }
            if let index = waiting.firstIndex(where: { $0.id == item.id }) { tell(index, rings: true) }
        }
    }
    /// No node holds it any more: they drop one that waited a day. Its coins still there, nothing was paid, and that's said.
    private func dropped(_ item: Pending) async {
        let owner = account
        guard let there = try? await ChatService.shared.nodeAnsweredUtxos(Array(Set(item.coins.map(\.address)))), owner == account else { return }
        let unspent = Set(there.map { "\($0.outpoint.transactionId.lowercased()):\($0.outpoint.index)" })
        waiting.removeAll { $0.id == item.id }
        save()
        GlobalNotificationCenter.shared.remove(id: "slow-send-\(item.id)")
        unknownSince[item.id] = nil
        guard item.coins.allSatisfy({ unspent.contains("\($0.txId.lowercased()):\($0.index)") }) else { return }
        // sent again, it spends these same coins first, so both can't land: no longer held back, and marked to lead the next pick
        let outpoints = item.coins.map { UTXO.Outpoint(transactionId: $0.txId, index: $0.index) }
        ChatService.shared.releaseSpentOutpoints(outpoints, owner: item.owner)
        ChatService.shared.markUnknownOutcome(outpoints, owner: item.owner)
        // its row in the chat goes, as a lost try's does: no try can land now, and a notice read back never files it again
        // (audit 2026-12-21 M7)
        // never for a try the built-in REST API says was accepted: a node behind can't make that permanent (audit 2026-12-21 review)
        var accepted = false
        for txId in item.txIds where await NodePoolService.isAcceptedViaREST(txId: txId, builtInOnly: true) { accepted = true; break }
        if item.chat != nil, !accepted, owner == account {
            let chats = ChatService.shared
            for txId in item.txIds {
                chats.noteLostPaymentTry(txId, wallet: item.owner)
                chats.dropUnsentNotice(txId)
                // in the person's chat, or Your Address for a tip; from the store too when it isn't loaded
                if let row = chats.conversations.lazy.compactMap({ conversation in conversation.messages.first { message in
                    message.txId.lowercased() == txId && message.messageType == .payment && message.isOutgoing } }).first {
                    chats.removeMessage(txId: row.txId)
                    chats.messageStore.deleteMessage(txId: row.txId)
                } else {
                    chats.messageStore.deleteMessage(txId: txId)
                }
            }
            chats.saveMessages()
            // a gift it paid for a request: that request waits again
            GiftRequestManager.shared.sendDropped(item.txIds)
        }
        let title = AppLocalization.string("Your Payment Didn't Go Through")
        let body = Self.summary(item) + ". " + AppLocalization.string("It waited too long, so the network dropped it. The Kaspa is still on your address.")
        GlobalNotificationCenter.shared.record(id: "slow-send-dropped-\(item.id)", source: .wallet, title: title, body: body,
                                               timestamp: Int64(Date().timeIntervalSince1970 * 1000), targetId: nil)
        InAppBanner.post(txId: "\(item.id)-dropped", title: title, body: body, threadIdentifier: "slow-sends", sound: true)
    }
    static let bellTarget = "route:slow-send:"

    // MARK: Its fee

    struct Quote: Equatable {
        /// What gets it in within seconds at what the network asks now.
        let suggested: UInt64
        /// The least a node takes in its place.
        let least: UInt64
        /// How long what it pays now may take; nil when nobody can say.
        let seconds: Double?
        /// The most it can pay: what's left over, or the amount, has to cover it.
        let most: UInt64
    }

    func quote(_ item: Pending) async -> Quote? {
        let manager = WaitingPeriodManager.shared
        let rate = await manager.networkRate(within: 10)
        let seconds = await manager.networkWait(atRate: item.rate(item.outputs, fee: item.fee))
        // the smallest that a node takes instead, then the market's
        var least = item.fee + item.fee / 5 + 1
        var tries = 0
        while !item.replaces(at: least), tries < 30 { least += least / 5 + 1; tries += 1 }
        guard item.replaces(at: least) else { return nil }
        let market = WaitingPeriod.priced(item.least, feeRate: rate, storage: item.mass(item.outputs), moving: .max, cap: MessageFeeLimit.maxSompi)
        var most = least
        var step = max(item.sompi, item.outputs.last?.sompi ?? 0)
        // the largest that still fits, halving towards it
        while step > 1_000 {
            if item.replaces(at: most.addingSaturated(step)) { most = most.addingSaturated(step) } else { step /= 2 }
        }
        return Quote(suggested: min(max(least, market, item.fee.addingSaturated(item.fee)), most), least: least, seconds: seconds, most: most)
    }

    enum Failure: LocalizedError {
        case landed, tooLow, dependedOn, notEnough, amountFixed, gone
        var errorDescription: String? {
            switch self {
            case .landed: return AppLocalization.string("It just went through, so its fee stays as it was.")
            case .tooLow: return AppLocalization.string("The network needs a higher fee than that to take it instead.")
            case .dependedOn: return AppLocalization.string("Something you sent after it uses what's left over from it, so its fee can't be raised any more.")
            case .notEnough: return AppLocalization.string("There isn't enough left on this address to raise the fee that much.")
            case .amountFixed: return AppLocalization.string("This payment carries a note, so its amount can't change, and nothing is left over to raise the fee from.")
            case .gone: return AppLocalization.string("This payment isn't waiting any more.")
            }
        }
    }

    /// The same payment, same coins, at `fee`. Returns its new id.
    func raise(_ id: String, to fee: UInt64) async throws -> String {
        guard let before = pending(id), let owner = account, owner == before.owner else { throw Failure.gone }
        if case .landed(let landed) = await look(before) { done(before.id, landed); throw Failure.landed }
        // as it is now, not before the look: something sent meanwhile may spend its change (`isSpentOn`). From here to the
        // replacement's submit nothing waits.
        guard owner == account, let item = pending(id) else { throw Failure.gone }
        // where it goes is checked again: an Inheritance Vault's day may have passed since (audit 2026-12-17-2)
        if let refused = InheritanceManager.shared.refusal(item.recipient) { throw refused }
        guard let outputs = item.outputs(fee: fee) else { throw item.amountIsFixed ? Failure.amountFixed : Failure.notEnough }
        guard item.replaces(at: fee) else { throw Failure.tooLow }
        let old = item.shownId
        // a message since then spends its change: that one would go with it
        guard !item.isSpentOn else { throw Failure.dependedOn }
        let transaction = try build(item, outputs: outputs)
        let txId = KasiaTransactionBuilder.computeTransactionId(transaction).lowercased()
        // kept before it goes: whichever of them lands is known
        update(item.id) { $0.txIds.append(txId); $0.amounts.append(outputs[0].sompi); $0.outputs = outputs; $0.follows = old }
        // its leftover reads as K's own on the push too, as the first try's did
        OwnChangeLedger.carry(from: item.txIds, to: txId)
        // nothing sent meanwhile may build on what the try it replaces left over (audit 2026-12-17-2 M3)
        let offered = ChatService.shared.withdrawOfferedChange(of: old)
        do {
            try await NodePoolService.shared.replaceTransaction(transaction)
        } catch let unknown as SendOutcomeUnknownError {
            // nobody can say which try counts yet: the row stays where it is, and nothing is offered from either, until one lands (`done`)
            AppLog.log("[SlowSends] %@: the raise's answer was lost (%@)", String(old.prefix(12)), String(unknown.txId.prefix(12)))
            return txId
        } catch {
            // its id stays known: a node that didn't answer may have taken it, and it spends the same coins, so it can only be one of them
            update(item.id) { $0.outputs = item.outputs; $0.follows = item.follows ?? old }
            ChatService.shared.restoreOfferedChange(offered)
            if case .landed(let landed) = await look(pending(id) ?? item) { done(item.id, landed); throw Failure.landed }
            let text = error.localizedDescription.lowercased()
            if text.contains("in the mempool") || text.contains("fee") { throw Failure.tooLow }
            throw error
        }
        guard owner == account else { return txId }
        AppLog.log("[SlowSends] %@ replaced by %@", String(old.prefix(12)), String(txId.prefix(12)))
        update(item.id) { $0.follows = nil }
        ChatService.shared.sendReplaced(old: old, new: txId, transaction: transaction, hadOffered: !offered.isEmpty)
        if let now = pending(txId) { follow(now, from: old, to: txId) }
        return txId
    }

    private func update(_ id: String, _ change: (inout Pending) -> Void) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        change(&waiting[index])
        save()
    }

    private func build(_ item: Pending, outputs: [Out]) throws -> KaspaRpcTransaction {
        let wallet = WalletManager.shared
        var signers: [String: (privateKey: Data, redeemScript: Data?)] = [:]
        for coin in item.coins where signers[coin.address] == nil {
            guard let index = coin.spendingIndex else {
                guard let key = wallet.getPrivateKey(), coin.address.lowercased() == item.owner.lowercased() else { throw Failure.gone }
                signers[coin.address] = (key, nil)
                continue
            }
            guard wallet.spendingAddress(at: index)?.lowercased() == coin.address.lowercased(), let key = wallet.spendingPrivateKey(at: index) else { throw Failure.gone }
            let redeem = WalletManager.isQuantumIndex(index) ? wallet.quantumRedeemScript(at: index) : nil
            guard !WalletManager.isQuantumIndex(index) || redeem != nil else { throw Failure.gone }
            signers[coin.address] = (key, redeem)
        }
        return try KasiaTransactionBuilder.rebuild(coins: item.coins, outputs: outputs.map { (value: $0.sompi, script: Data(hexString: $0.script) ?? Data()) },
                                                   payload: Data(hexString: item.payload) ?? Data(), signers: signers)
    }
}

extension OwnChangeLedger {
    /// A raised payment's new try pays its leftover where the first did: what was noted for the first is noted for it too.
    static func carry(from oldIds: [String], to new: String) {
        guard let defaults = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier),
              var ledger = defaults.dictionary(forKey: key) as? [String: Double] else { return }
        let prefixes = oldIds.map { $0.lowercased() + "|" }
        let now = Date().timeIntervalSince1970
        var added = false
        for entry in ledger.keys {
            guard let prefix = prefixes.first(where: { entry.hasPrefix($0) }) else { continue }
            ledger["\(new.lowercased())|\(entry.dropFirst(prefix.count))"] = now
            added = true
        }
        if added { defaults.set(ledger, forKey: key) }
    }
}
