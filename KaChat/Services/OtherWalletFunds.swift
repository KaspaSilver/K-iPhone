import Combine
import Foundation
import P256K

// The Kaspa another wallet left on this seed's other addresses (KASPIUM_IMPORT_GAP.md, 2026-12-28). K opens one address of
// m/44'/111111'/0'/0; Kaspium and others spread one seed over many of them and put every send's change on
// m/44'/111111'/0'/1, which K never looked at, so an import showed part of the balance or none of it. K finds that Kaspa once
// and offers to move it in. It's never part of the account: nothing watches those addresses, and none is offered as the
// Chatting Address.

/// What a seed holds on addresses that aren't K's.
struct OtherWalletFunds: Codable, Equatable {
    enum Chain: String, Codable, CaseIterable {
        case receive, change
        /// KDX's older scheme: m/44'/972/0'/<chain>'/<i>'.
        case legacyReceive, legacyChange
        /// Kaspium's ECDSA wallets: the standard paths with the other kind of address. K can't sign for them, only say so.
        case ecdsaReceive, ecdsaChange

        var isECDSA: Bool { self == .ecdsaReceive || self == .ecdsaChange }
        var isChange: Bool { self == .change || self == .legacyChange || self == .ecdsaChange }
        var isLegacy: Bool { self == .legacyReceive || self == .legacyChange }
    }

    struct Place: Codable, Equatable {
        let chain: Chain
        let index: Int
        let address: String
        let sompi: UInt64
    }

    var places: [Place]
    /// The server that knows which addresses were used didn't answer, so there may be more than this: never taken for
    /// everything there is (audit 2026-12-28 M9). Not saved.
    var isPartial = false
    /// Nobody could say about the ECDSA addresses: ones found before stay (audit 2026-12-28). Not saved.
    var missedECDSA = false

    private enum CodingKeys: String, CodingKey { case places }

    /// Less than this isn't worth asking about: anyone can send a speck to an old address.
    static let leastSompi: UInt64 = 5_000_000

    static func sum(_ places: [Place]) -> UInt64 { places.reduce(UInt64(0)) { $0.addingSaturated($1.sompi) } }

    /// What K can move in; empty when it isn't worth it.
    var movable: [Place] {
        let found = places.filter { !$0.chain.isECDSA }
        return Self.sum(found) > Self.leastSompi ? found : []
    }
    /// What only the other wallet can move; empty when it isn't worth saying.
    var ecdsa: [Place] {
        let found = places.filter(\.chain.isECDSA)
        return Self.sum(found) > Self.leastSompi ? found : []
    }

    @MainActor func without(_ address: String?) -> OtherWalletFunds {
        guard let address else { return self }
        return OtherWalletFunds(places: places.filter { !WalletManager.isSameAccount($0.address, address) })
    }

    /// "90 KAS on 3 other addresses", in a sentence of the caller's: `one` for a single address, `many` with the count too.
    static func sentence(_ places: [Place], one: String, many: String) -> String {
        let amount = KaspaUnit.amount(sum(places))
        let text = places.count == 1
            ? String(format: AppLocalization.string(one), locale: AppLocalization.locale, amount)
            : String(format: AppLocalization.string(many), locale: AppLocalization.locale, amount, places.count)
        return text
    }
}

extension WalletManager {
    /// Kaspium stops after 30 unused addresses in a row, so nothing of its can sit past that.
    private static let otherWalletGap = 30
    /// However a server answers, a chain ends here.
    private static let otherWalletLimit = 1_000

    /// Each chain's parent node. Private keys: they live as long as one search or one move, then `wipe()`.
    private struct OtherWalletNodes {
        typealias Node = (key: Data, chainCode: Data)
        var nodes: [OtherWalletFunds.Chain: Node]

        mutating func wipe() {
            for chain in Array(nodes.keys) {
                nodes[chain]?.key.zeroOut()
                nodes[chain]?.chainCode.zeroOut()
            }
            nodes = [:]
        }
    }

    private func otherWalletNodes(_ words: SeedPhrase) -> OtherWalletNodes? {
        guard var seed = BIP39.shared.mnemonicToSeed(words.phrase, passphrase: words.passphrase ?? "") else { return nil }
        defer { seed.zeroOut() }
        let hardened: UInt32 = 0x80000000
        let purpose = deriveChildKey(from: deriveMasterKey(from: seed), index: 44 | hardened)
        let standard = deriveChildKey(from: deriveChildKey(from: purpose, index: 111111 | hardened), index: 0 | hardened)
        // 972 isn't hardened, its chains and indexes are (as `identityBaseNode`)
        let legacy = deriveChildKey(from: deriveChildKey(from: purpose, index: 972), index: 0 | hardened)
        let receive = deriveChildKey(from: standard, index: 0)
        let change = deriveChildKey(from: standard, index: 1)
        return OtherWalletNodes(nodes: [
            .receive: receive, .change: change, .ecdsaReceive: receive, .ecdsaChange: change,
            .legacyReceive: deriveChildKey(from: legacy, index: 0 | hardened),
            .legacyChange: deriveChildKey(from: legacy, index: 1 | hardened),
        ])
    }

    private func otherWalletKey(_ chain: OtherWalletFunds.Chain, _ index: Int, _ nodes: OtherWalletNodes) -> Data? {
        guard let node = nodes.nodes[chain], (0..<Self.otherWalletLimit).contains(index) else { return nil }
        return deriveChildKey(from: node, index: chain.isLegacy ? UInt32(index) | 0x80000000 : UInt32(index)).key
    }

    private func otherWalletAddress(_ chain: OtherWalletFunds.Chain, _ index: Int, _ nodes: OtherWalletNodes) -> String? {
        guard var key = otherWalletKey(chain, index, nodes) else { return nil }
        defer { key.zeroOut() }
        let publicKey = chain.isECDSA
            ? (try? P256K.Signing.PrivateKey(dataRepresentation: key))?.publicKey.dataRepresentation
            : try? deriveSchnorrPublicKey(from: key)
        guard let publicKey, publicKey.count == (chain.isECDSA ? 33 : 32) else { return nil }
        return KaspaAddress.fromPublicKey(publicKey, network: AppSettings.activeNetwork).address
    }

    /// Which of these were ever used: any the REST API's history knows, and any a node shows coins on. nil when nobody says;
    /// not `isWhole` when only a node did, which can't see one that's empty now.
    private static func otherWalletUsed(_ addresses: [String], owner: String?) async -> (used: Set<String>, isWhole: Bool)? {
        guard !addresses.isEmpty else { return ([], true) }
        // both, side by side: the server's history can have holes where a node shows the coins (seen on testnet 2026-12-28)
        async let history = AddressActivityService.everUsed(addresses, owner: owner)
        async let coins = try? await NodePoolService.shared.getUtxosByAddressesSourced(addresses)
        let (activity, read) = await (history, coins)
        var used = activity?.used ?? []
        if let read, !(read.fromRest && read.utxos.isEmpty) {
            used.formUnion(UTXOsByAddress.group(read.utxos, asked: addresses).filter { !$0.value.isEmpty }.keys)
        } else if activity == nil {
            return nil
        }
        return (used, activity != nil)
    }

    /// Looks along every chain another wallet could have used, each until 30 addresses in a row were never used. Leaves out the
    /// accounts on this phone: their Kaspa is theirs. nil when it couldn't be checked, which is never "nothing".
    func findOtherWalletFunds(_ words: SeedPhrase) async -> OtherWalletFunds? {
        guard var nodes = otherWalletNodes(words) else { return nil }
        defer { nodes.wipe() }
        let network = AppSettings.activeNetwork
        // none yet during an import; the look right after it remembers for the account
        let owner = currentWallet?.publicAddress

        struct Walk { var next = 0; var lastUsed = -1; var isOver = false }
        var walks = Dictionary(uniqueKeysWithValues: OtherWalletFunds.Chain.allCases.map { ($0, Walk()) })
        var used: [(chain: OtherWalletFunds.Chain, index: Int, address: String)] = []
        var isPartial = false
        var missedECDSA = false

        while walks.values.contains(where: { !$0.isOver }) {
            var window: [(chain: OtherWalletFunds.Chain, index: Int, address: String)] = []
            for chain in OtherWalletFunds.Chain.allCases {
                guard let walk = walks[chain], !walk.isOver else { continue }
                // K's own import looks 100 deep on the receive chain, whatever the gaps
                let first = chain == .receive ? WalletSourceFamily.kaspaStandard.importSearchDepth.upperBound : Self.otherWalletGap
                let end = min(Self.otherWalletLimit, max(first, walk.lastUsed + 1 + Self.otherWalletGap))
                guard walk.next < end else {
                    walks[chain]?.isOver = true
                    continue
                }
                for index in walk.next..<end {
                    guard let address = otherWalletAddress(chain, index, nodes) else { return nil }
                    window.append((chain, index, address))
                }
                walks[chain]?.next = end
                await Task.yield()
                if Task.isCancelled { return nil }
            }
            guard !window.isEmpty else { break }

            // apart: a server that doesn't know ECDSA addresses mustn't lose the rest
            let plainOnes = window.filter { !$0.chain.isECDSA }.map(\.address)
            let ecdsaOnes = window.filter(\.chain.isECDSA).map(\.address)
            async let plainUsed = Self.otherWalletUsed(plainOnes, owner: owner)
            async let ecdsaUsed = Self.otherWalletUsed(ecdsaOnes, owner: owner)
            let (plain, ecdsa) = await (plainUsed, ecdsaUsed)
            guard let plain, AppSettings.activeNetwork == network, !Task.isCancelled else { return nil }
            if !plain.isWhole || ecdsa?.isWhole == false { isPartial = true }
            if ecdsa == nil, !ecdsaOnes.isEmpty { missedECDSA = true }
            if ecdsa == nil { for chain in OtherWalletFunds.Chain.allCases where chain.isECDSA { walks[chain]?.isOver = true } }
            for one in window where (one.chain.isECDSA ? ecdsa?.used ?? [] : plain.used).contains(one.address) {
                used.append(one)
                // each chain's window is in order: the last one seen is the highest
                walks[one.chain]?.lastUsed = one.index
            }
        }

        used.removeAll { one in
            savedAccounts.contains { Self.isSameAccount($0.publicAddress, one.address) }
                || currentWallet.map { Self.isSameAccount($0.publicAddress, one.address) } == true
        }
        guard !used.isEmpty else { return isPartial ? nil : OtherWalletFunds(places: [], missedECDSA: missedECDSA) }
        let addresses = used.map(\.address)
        guard let read = try? await NodePoolService.shared.getUtxosByAddressesSourced(addresses),
              !(read.fromRest && read.utxos.isEmpty), AppSettings.activeNetwork == network else { return nil }
        // a coin a covenant holds (kUSDT, a username) isn't Kaspa to move
        let coins = UTXOsByAddress.group(read.utxos.filter { $0.covenantId == nil }, asked: addresses)
        let places: [OtherWalletFunds.Place] = used.compactMap { one in
            let sompi = (coins[one.address] ?? []).reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            return sompi > 0 ? .init(chain: one.chain, index: one.index, address: one.address, sompi: sompi) : nil
        }
        if isPartial, places.isEmpty { return nil }
        return OtherWalletFunds(places: places, isPartial: isPartial, missedECDSA: missedECDSA)
    }

    enum OtherWalletFailure: LocalizedError {
        case signedOut, nothingToMove, noAddress, changed

        var errorDescription: String? {
            switch self {
            case .signedOut: return AppLocalization.string("The account changed, so nothing was sent.")
            case .nothingToMove: return AppLocalization.string("There's no Kaspa left to move on those addresses.")
            case .noAddress: return AppLocalization.string("Couldn't get a fresh address. Try again in a moment.")
            case .changed: return AppLocalization.string("The Kaspa on those addresses changed. Nothing was sent. Try again to see what's there now.")
            }
        }
    }

    /// Everything on those addresses to a fresh quantum-protected address of this account, in as many transactions as it takes.
    /// Looked for again each time: the other wallet may have moved it since. Signed here, so no key outlives this.
    func planOtherWalletMove() async throws -> VaultPlan {
        guard let owner = currentWallet?.publicAddress, let words = try getSeedPhrase() else { throw OtherWalletFailure.signedOut }
        func sameOwner() throws { guard currentWallet?.publicAddress == owner else { throw OtherWalletFailure.signedOut } }

        guard let found = await findOtherWalletFunds(words) else { throw KasiaError.networkError(ChatService.noNodeAnsweredMessage) }
        try sameOwner()
        OtherWalletFinder.shared.note(found, for: owner)
        let places = found.movable
        guard !places.isEmpty else { throw OtherWalletFailure.nothingToMove }

        let chat = ChatService.shared
        let addresses = places.map(\.address)
        let read = UTXOsByAddress.filled(try await chat.nodeAnsweredUtxos(addresses), asked: addresses)
        let score = await chat.resolveVirtualDaaScore(nil, utxos: read)
        let rate = await WaitingPeriodManager.shared.networkRate()
        try sameOwner()
        let spendable = KasiaTransactionBuilder.spendableForBuild(chat.unreservedUtxos(ChatService.ripened(read, virtualDaaScore: score)), virtualDaaScore: score)
        // a coin that costs more to spend than it holds stays (an input weighs about 1,118 grams)
        let coinCost = UInt64(1_200 * max(rate, Double(KaspaFeePolicy.minimumRelayFeePerGramSompi)))
        let grouped = UTXOsByAddress.group(spendable.filter { $0.amount > coinCost }, asked: addresses)
        // the largest first, so whatever can't pay for a transaction of its own is the smallest of them
        let coins = grouped.flatMap { address, held in held.map { (address: address, coin: $0) } }
            .sorted { ($0.coin.amount, $0.coin.outpoint.transactionId, $0.coin.outpoint.index) > ($1.coin.amount, $1.coin.outpoint.transactionId, $1.coin.outpoint.index) }
        guard !coins.isEmpty else { throw OtherWalletFailure.nothingToMove }

        guard let home = await freshSelfSendAddress(), let homeScript = KaspaAddress.scriptPublicKey(from: home) else { throw OtherWalletFailure.noAddress }
        try sameOwner()

        guard var nodes = otherWalletNodes(words) else { throw OtherWalletFailure.signedOut }
        defer { nodes.wipe() }
        var signers: [String: (privateKey: Data, redeemScript: Data?)] = [:]
        defer { for address in Array(signers.keys) { signers[address]?.privateKey.zeroOut() } }
        for place in places where grouped[place.address] != nil {
            guard let key = otherWalletKey(place.chain, place.index, nodes) else { throw OtherWalletFailure.nothingToMove }
            signers[place.address] = (key, nil)
        }

        var plan = VaultPlan(headline: "You're moving", note: "", to: .init(name: AppLocalization.string("Fresh Quantum-Resistant Address"), address: home,
                                                                           icon: "shield.fill"))
        plan.groups = [AppLocalization.string("Move to This Account")]
        var leaving: [String: UInt64] = [:]
        var outpoints = Set<String>()
        func name(_ coin: UTXO) -> String { "\(coin.outpoint.transactionId.lowercased()):\(coin.outpoint.index)" }
        for start in stride(from: 0, to: coins.count, by: KasiaTransactionBuilder.maxInputsPerTransaction) {
            let batch = coins[start..<min(start + KasiaTransactionBuilder.maxInputsPerTransaction, coins.count)]
            let sources = Dictionary(grouping: batch, by: \.address)
                .map { MultiSendSource(address: $0.key, isQuantum: false, isChatting: false, coins: $0.value.map(\.coin)) }
            func send(extra: UInt64) throws -> MultiSendPlan {
                try KasiaTransactionBuilder.planMultiSend(sources: sources, amount: nil, recipientScriptPubKey: homeScript, extraFeeSompi: extra)
            }
            // too little to pay its own way: it stays, and so does all that's smaller
            guard let least = try? send(extra: 0) else { break }
            let paid = least.estimate.networkFee
            let priced = WaitingPeriod.priced(paid, feeRate: rate, moving: least.amount.addingSaturated(paid))
            let sent = priced > paid ? (try? send(extra: priced - paid)) ?? least : least
            let transaction = try KasiaTransactionBuilder.buildMultiSendTx(sent, to: home, changeAddress: nil, signers: signers)
            plan.add(transaction, fee: sent.estimate.networkFee)
            for coin in sent.coins {
                outpoints.insert(name(coin.utxo))
                leaving[coin.address] = (leaving[coin.address] ?? 0).addingSaturated(coin.utxo.amount)
            }
            plan.steps.append(.init(group: 0) { [weak self] in
                guard self?.currentWallet?.publicAddress == owner else { throw OtherWalletFailure.signedOut }
                let txId = KasiaTransactionBuilder.computeTransactionId(transaction).lowercased()
                // the account's own Kaspa coming in: neither K's Received check nor the push announces it
                AddressActivityNotifier.shared.markOwnTransaction(txId)
                QuietReceives.note(txId)
                do {
                    _ = try await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false, escalateOrphan: false)
                } catch {
                    guard ChatService.shared.acceptedTransactionId(from: error) != nil else { throw error }
                }
                return txId
            })
        }
        guard !plan.steps.isEmpty else { throw OtherWalletFailure.nothingToMove }

        plan.from = Self.otherWalletParties(places.filter { leaving[$0.address] != nil }, leaving: leaving)
        var notes: [String] = []
        if leaving.count > 1 { notes.append(AppLocalization.string("Moving it ties these addresses to each other on chain, where anyone can see it.")) }
        let moved = leaving.values.reduce(UInt64(0)) { $0.addingSaturated($1) }
        let all = OtherWalletFunds.sum(places)
        if all > moved {
            notes.append(String(format: AppLocalization.string("%@ stays where it is: it costs more to move than it's worth, or can't be spent yet."),
                                locale: AppLocalization.locale, KaspaUnit.amount(all - moved)))
        }
        plan.note = notes.joined(separator: "\n\n")
        plan.recheck = { [weak self] in
            guard self?.currentWallet?.publicAddress == owner else { throw OtherWalletFailure.signedOut }
            let now = Set(try await chat.nodeAnsweredUtxos(addresses).map(name))
            guard self?.currentWallet?.publicAddress == owner else { throw OtherWalletFailure.signedOut }
            guard outpoints.isSubset(of: now) else { throw OtherWalletFailure.changed }
        }
        plan.afterFirst = { [weak self] in self?.usedSelfSendAddress(home) }
        plan.onEnd = { [weak self] allSent in
            guard self?.currentWallet?.publicAddress == owner else { return nil }
            if allSent {
                // what was found before and isn't in this move stays on the card
                let moved = Set(places.map(\.address))
                let known = OtherWalletFinder.shared.found?.places ?? found.places
                OtherWalletFinder.shared.note(OtherWalletFunds(places: known.filter { !moved.contains($0.address) }), for: owner)
            }
            NotificationCenter.default.post(name: .ownAddressActivity, object: nil)
            return AppLocalization.string("It shows in Manage Addresses once it lands.")
        }
        return plan
    }

    /// The Review's From rows: each address with what leaves it, a long list's tail as one row.
    private static func otherWalletParties(_ places: [OtherWalletFunds.Place], leaving: [String: UInt64]) -> [VaultPlan.Party] {
        let most = 12
        let shown = places.count > most ? Array(places.prefix(most - 1)) : places
        var rows = shown.map { place in
            VaultPlan.Party(name: String(format: AppLocalization.string(place.chain.isChange ? "Change Address #%lld" : "Receive Address #%lld"),
                                         locale: AppLocalization.locale, Int64(place.index)),
                            address: place.address, icon: "wallet.pass.fill", detail: KaspaUnit.amount(leaving[place.address] ?? 0))
        }
        let rest = places.dropFirst(shown.count)
        if !rest.isEmpty {
            rows.append(.init(name: String(format: AppLocalization.string("%lld more addresses"), locale: AppLocalization.locale, Int64(rest.count)),
                              address: nil, icon: "ellipsis",
                              detail: KaspaUnit.amount(rest.reduce(UInt64(0)) { $0.addingSaturated(leaving[$1.address] ?? 0) })))
        }
        return rows
    }
}

/// What was found for the account signed in, kept on the phone so Manage Addresses shows it until it's moved, and whether to ask
/// about it: once after an import, again only when there's more.
@MainActor
final class OtherWalletFinder: ObservableObject {
    static let shared = OtherWalletFinder()

    @Published private(set) var found: OtherWalletFunds?
    /// The question is wanted (`OtherWalletPresenter`).
    @Published private(set) var shouldAsk = false

    private var account: String?
    private var running: (owner: String, task: Task<OtherWalletFunds?, Never>)?
    private var cancellable: AnyCancellable?

    // removed with the account: `removeSpendingData` takes every kachat_spending_ key of it
    private static func foundKey(_ owner: String) -> String { "kachat_spending_otherWallet_\(owner)" }
    private static func owedKey(_ owner: String) -> String { "kachat_spending_otherWalletOwed_\(owner)" }

    private init() {
        cancellable = WalletManager.shared.$currentWallet.map { $0?.publicAddress }.removeDuplicates()
            .sink { [weak self] owner in MainActor.assumeIsolated { self?.changed(to: owner) } }
    }

    private func changed(to owner: String?) {
        account = owner
        shouldAsk = false
        found = owner.flatMap { UserDefaults.standard.data(forKey: Self.foundKey($0)) }.flatMap { try? JSONDecoder().decode(OtherWalletFunds.self, from: $0) }
    }

    func note(_ funds: OtherWalletFunds, for owner: String) {
        guard account == owner else { return }
        var funds = funds
        if funds.isPartial || funds.missedECDSA {
            // only part of the answer: what an earlier look found stays
            let seen = Set(funds.places.map(\.address))
            let whole = !funds.isPartial
            funds.places += (found?.places ?? []).filter { !seen.contains($0.address) && (!whole || $0.chain.isECDSA) }
            funds.isPartial = false
            funds.missedECDSA = false
        }
        if funds.places.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.foundKey(owner))
        } else if let data = try? JSONEncoder().encode(funds) {
            UserDefaults.standard.set(data, forKey: Self.foundKey(owner))
        }
        let new = funds.places.isEmpty ? nil : funds
        if found != new { found = new }
        if new == nil { shouldAsk = false }
    }

    /// Words were just imported: looked through now, or the next time K opens when this doesn't get through.
    func imported(_ owner: String) {
        UserDefaults.standard.set(true, forKey: Self.owedKey(owner))
        Task { await look(asks: true) }
    }

    /// Owed, not looked for now: a chat-only account has nowhere to move it.
    func owe(_ owner: String) { UserDefaults.standard.set(true, forKey: Self.owedKey(owner)) }

    func resumeOwedLook() {
        guard !ChatOnly.isOn, let account, UserDefaults.standard.bool(forKey: Self.owedKey(account)) else { return }
        Task { await look(asks: true) }
    }

    /// False when it couldn't be checked. `asks`: the question comes up for as long as there's anything there, on every pull down
    /// of Wallet, Not Now or not (owner, 2026-12-28).
    @discardableResult
    func look(asks: Bool) async -> Bool {
        guard let owner = account, owner == WalletManager.shared.currentWallet?.publicAddress else { return false }
        let task: Task<OtherWalletFunds?, Never>
        if let running, running.owner == owner {
            task = running.task
        } else {
            task = Task { [weak self] in
                guard let words = try? WalletManager.shared.getSeedPhrase(),
                      let funds = await WalletManager.shared.findOtherWalletFunds(words),
                      let self, self.account == owner else { return nil }
                self.note(funds, for: owner)
                return funds
            }
            running = (owner, task)
        }
        let went = await task.value
        if running?.task == task { running = nil }
        guard let went, account == owner else { return false }
        if asks {
            // part of an answer is still owed the rest
            if !went.isPartial { UserDefaults.standard.removeObject(forKey: Self.owedKey(owner)) }
            if let found, !found.movable.isEmpty || !found.ecdsa.isEmpty { shouldAsk = true }
        }
        return true
    }

    /// The question was answered: not again until the next look that asks.
    func asked() { shouldAsk = false }
}
