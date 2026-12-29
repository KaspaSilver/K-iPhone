import Combine
import Foundation
import UIKit

/// Swap (back 2026-11-23, the Wallet tab's Swap button): KAS for kUSDT natively through Trestly's
/// pool on Kaspa (`TrestlyTrade`, when kUSDT is the other coin), and KAS for coins on other networks
/// through ChangeNOW. Both open only after their third-party agreements (`SwapAgreementsView`).
///
/// ChangeNOW: KAS <-> another coin — combines the roles of Android's
/// SwapViewModel + SwapRepository into one observable service, matching this app's existing
/// pattern of a single `*.shared` service driving Views directly rather than a separate
/// repository layer. Neither side of a swap is something this app sends automatically: whichever
/// coin the user is giving up, they pay into the ChangeNOW deposit address themselves (shown as a
/// QR code), same as the "to" side already worked when that coin wasn't KAS.
@MainActor
final class SwapService: ObservableObject {
    static let shared = SwapService()

    /// The account (lowercased chatting address) whose history and agreements are loaded. Swap
    /// state follows the account (audit 2026-11-24 #5).
    private var account: String?
    private var accountObserver: AnyCancellable?

    @Published private(set) var history: [SwapTransaction] = []

    // True = KAS is what you're sending (the curated coin is what you receive); false = the
    // reverse. KAS is always one side of the pair, only which side flips. Defaults to false -
    // most people opening Swap are looking to acquire KAS, not sell it, so "You Send" starts on
    // the other coin and "You Get" starts on KAS.
    @Published var kasIsSendSide: Bool = false
    @Published var otherCoin: SwapCoin = .usdcPolygon
    /// The "You Send" amount. Typed by the user when `editedSide == .send`; otherwise filled in
    /// by the reverse quote for whatever they typed under "You Get".
    @Published var amountText: String = ""
    /// The "You Get" amount - the mirror of `amountText`: typed when `editedSide == .get`, else
    /// the direct quote's answer.
    @Published var receiveAmountText: String = ""

    /// Which amount the user last typed. The other one is a quote and gets overwritten by every
    /// estimate; the typed one is the input the swap is created from.
    enum AmountSide { case send, get }
    @Published private(set) var editedSide: AmountSide = .send
    /// Where ChangeNOW should deliver the "to" coin — only asked for when that coin isn't KAS
    /// (KAS always comes back to this wallet automatically).
    @Published var payoutAddressText: String = ""
    /// The payout's tag (XRP's destination tag) for a coin that may need one (`SwapCoin.needsMemo`);
    /// optional, sent as ChangeNOW's `extraId` (audit 2026-11-24 #1).
    @Published var payoutExtraIdText: String = ""

    /// Where swap-received KAS lands. Nil previews a never-used spending address (held for the
    /// swap, `freshPayoutIndex`, and revealed only when executeSwap uses it) - set to a specific
    /// index to reuse an existing address instead, e.g. one already received into from a prior swap.
    @Published private(set) var toAddressOverrideIndex: Int?
    /// Bought Kaspa lands on the Chatting Address (picked on the "where" step).
    @Published private(set) var toChatting = false
    @Published private(set) var toAddress: String = ""
    /// The fresh slot `toAddress` previews, held (`WalletManager.holdFreshRegularIndex`) so no
    /// other screen gives it out, and exactly the one the payout uses (audit 2026-11-29: the
    /// payout was worked out again at send time, so it could differ from what was shown).
    private var freshPayoutIndex: Int?
    /// A sale's address, picked on the order's From row (owner, 2026-12-04), by ChangeNOW exchange
    /// id: its deposit screen sends from it. A sale paid from another wallet has none, and K offers
    /// no send for it. Saved per account, so a deposit can still be paid from K after its screen
    /// was left, from the swap's details (audit 2026-12-10-4 L5).
    var sellSourceBySwapId: [String: TrestlyTarget] = [:] {
        didSet {
            guard !restoringSaleSources, let account else { return }
            let ids = Set(history.map(\.id))
            Self.storeSaleSources(sellSourceBySwapId.filter { ids.contains($0.key) }, account: account)
        }
    }
    private var restoringSaleSources = false
    /// Selling Kaspa for another network's coin: it comes from a wallet outside K (From > Another
    /// Wallet). Otherwise From is `kusdtFrom`, and nothing is picked while both are unset.
    @Published private(set) var saleFromAnotherWallet = false
    /// The most the From address can send in one transaction after the network fee: Max. nil while
    /// it isn't known.
    @Published private(set) var saleMaxSompi: UInt64?
    /// The address `kusdtFromKasSompi` was read for.
    private var kusdtFromKasAddress: String?

    /// A new swap screen (audit 2026-11-28 M5): no address picked for an earlier swap carries in.
    func resetPickedAddress() {
        kusdtFrom = nil
        saleFromAnotherWallet = false
        refreshKusdtBalances()
    }

    /// Kaspa sold through ChangeNOW (Swap > Other Cryptos), the one order with a From row.
    var isCoinSale: Bool { kasIsSendSide && !isKusdt }

    /// From is settled: an address of K's, or another wallet.
    var hasSaleSource: Bool { saleFromAnotherWallet || kusdtFrom != nil }

    /// From: one of K's addresses, or another wallet (nil).
    func setSaleSource(_ target: TrestlyTarget?) {
        clearSwapFailure()
        saleFromAnotherWallet = target == nil
        if target?.address != kusdtFrom?.address { saleMaxSompi = nil }
        kusdtFrom = target
        refreshKusdtBalances()
    }

    /// The From address can't send what's typed: more than its Max, or than it holds while Max
    /// isn't known.
    var saleIsShort: Bool {
        guard isCoinSale, !saleFromAnotherWallet, kusdtFrom != nil,
              let sompi = KaspaUnit.sompi(fromUserText: amountText),
              let most = saleMaxSompi ?? kusdtFromKasSompi else { return false }
        return sompi > most
    }

    /// Max for a sale: what one transaction can send from the address after its fee. Any address
    /// prices the same, so the sale's own stands in for ChangeNOW's deposit address, which isn't
    /// known until the exchange is made.
    private func readSaleMax(of target: TrestlyTarget) async -> UInt64? {
        if let index = target.spendingIndex {
            return try? await ChatService.shared.estimateMaxSpendingAddressAmount(index: index, toAddress: target.address).amountSompi
        }
        return try? await ChatService.shared.estimateMaxWithdrawalAmount(toAddress: target.address).amountSompi
    }

    /// Where ChangeNOW refunds a Kaspa sale: the address sold from when it's a regular one, else
    /// the Chatting Address (audit 2026-11-28 L6). None for other coins (paid from elsewhere).
    /// Only an address of the signed-in account (audit 2026-11-29): a pick carried over from
    /// another account is never a refund address; the Chatting Address stands in for it.
    private func saleRefundAddress(from: SwapCoin, source: TrestlyTarget?) -> String? {
        guard from == .kas else { return nil }
        if let target = source, let index = target.spendingIndex, !WalletManager.isQuantumIndex(index),
           WalletManager.shared.isOwnRegularAddress(target.address, spendingIndex: index) {
            return target.address
        }
        return WalletManager.shared.currentWallet?.publicAddress
    }

    enum EstimateStatus { case idle, loading, success, failed }
    struct EstimateUiState {
        var status: EstimateStatus = .idle
        /// Both sides of the quote once it succeeds - the typed one echoed back, the other one
        /// ChangeNOW's answer.
        var fromAmount: Double?
        var toAmount: Double?
        var errorMessage: String?
    }
    @Published private(set) var estimateState = EstimateUiState()

    enum CreateSwapStatus { case idle, creating, success, failed }
    /// The exchange ChangeNOW created, with the coins and amount it was made for: the deposit
    /// card is drawn from this, never from the coins picked now (audit 2026-11-24 #2).
    struct CreatedSwap: Equatable {
        let transaction: SwapTransaction
        let fromCoin: SwapCoin
        let toCoin: SwapCoin
    }
    struct CreateSwapUiState {
        var status: CreateSwapStatus = .idle
        var result: CreatedSwap?
        var errorMessage: String?
    }
    @Published private(set) var createSwapState = CreateSwapUiState()

    private var estimateTask: Task<Void, Never>?

    // MARK: kUSDT (Trestly)

    /// The address a kUSDT swap trades from: KAS leaves it and kUSDT lands on it (or the other way
    /// round). nil is the Chatting Address. Only plain (Schnorr) addresses: Trestly's code trades
    /// from nothing else.
    @Published var kusdtFrom: TrestlyTarget?
    /// The pool's quote for what was typed, in the received side's base units (sompi or kUSDT units).
    @Published private(set) var kusdtQuote: UInt64?
    /// The trade waiting for Approve or Decline, shown as `TrestlyApprovalSheet`.
    @Published var kusdtApproval: TrestlyApproval?
    /// A kUSDT trade approved and on its way to Trestly's pool: Swap covers the order with a
    /// "Sending…" screen until it answers (owner, 2026-11-30: a few seconds of nothing read as
    /// a tap that did nothing). Off again for a requote's second approval.
    @Published private(set) var kusdtExecuting = false {
        // the screen stays on while the trade runs: a lock can end it as "maybe sent" (audit 2026-12-10-5 M7)
        didSet { if kusdtExecuting != oldValue { holdScreenAwake(kusdtExecuting) } }
    }
    /// What the idle timer was before a trade held it off, restored after.
    private var idleTimerBefore: Bool?

    private func holdScreenAwake(_ on: Bool) {
        if on {
            if idleTimerBefore == nil { idleTimerBefore = UIApplication.shared.isIdleTimerDisabled }
            UIApplication.shared.isIdleTimerDisabled = true
        } else if let before = idleTimerBefore {
            UIApplication.shared.isIdleTimerDisabled = before
            idleTimerBefore = nil
        }
    }
    /// What that screen says is being traded ("10 kUSDT → 52.3 KAS"), taken at the approval.
    private(set) var kusdtExecutingSummary = ""
    /// The Swap screen's kUSDT trade now under way: its `TrestlyTrade.run` stops (declines) once
    /// this no longer matches, because Swap closed, the account changed or a newer trade started
    /// (audit 2026-12-01 M4).
    private var kusdtSession: UUID?
    /// The Swap screen's ChangeNOW exchange now being created, as `kusdtSession` is for kUSDT
    /// (audit 2026-12-01-3 W1): a create still in flight when Swap closes, the account changes or
    /// a newer swap starts only files its exchange into the history. It never touches the next
    /// swap's state, amounts or payout address.
    private var changeNowSession: UUID?
    /// "Swapped 10 KAS for 0.26 kUSDT", for the screen's toast; cleared once shown.
    @Published var notice: String?

    var isKusdt: Bool { otherCoin.isTrestly }

    // MARK: Available and Max (kUSDT swaps, 2026-11-24)

    /// The Swap From address's spendable KAS, for "Available" and Max on a kUSDT swap. nil until
    /// read (`refreshKusdtBalances`).
    @Published private(set) var kusdtFromKasSompi: UInt64?
    private var balanceTask: Task<Void, Never>?

    /// What a KAS-for-kUSDT buy keeps back, exactly as Trestly's pool works out its own max
    /// (`maxKasIn` in kusdt-wallet.js): the KAS locked in the new kUSDT coin (`tokenValue`, 1.5 KAS)
    /// and `FEE_KEEP` (0.3 KAS) for the network fee. Less, and the pool refuses a Max buy.
    static let feeKeptForBuy: UInt64 = 30_000_000
    static var kasKeptForBuy: UInt64 { WalletToken.kusdt.kasPerCoinSompi + feeKeptForBuy }

    /// The Swap From address's kUSDT, in units.
    var kusdtFromUnits: UInt64 {
        guard let address = kusdtTarget?.address.lowercased() else { return 0 }
        return TokenWallet.shared.holdings(of: .kusdt).filter { $0.address.lowercased() == address }
            .reduce(UInt64(0)) { $0.addingSaturated($1.units) } // never trapping on a server's amounts (audit 2026-12-10 L7)
    }

    /// The most "You Send" can be on a kUSDT swap: the address's kUSDT on a sell, its KAS less what
    /// a buy keeps back. nil when it isn't known (or this isn't a kUSDT swap).
    var kusdtMaxSend: UInt64? {
        guard isKusdt else { return nil }
        if kasIsSendSide {
            guard let kas = kusdtFromKasSompi else { return nil }
            return kas > Self.kasKeptForBuy ? kas - Self.kasKeptForBuy : 0
        }
        // unknown holdings are no Max at all, never 0 (audit 2026-12-10-5 L6)
        guard TokenWallet.shared.holdingsKnown else { return nil }
        return kusdtFromUnits
    }

    /// Reads the Swap From address's KAS (its plain coins; kUSDT coins live at the token's own
    /// script address, so they aren't counted), and for a sale through ChangeNOW its Max.
    func refreshKusdtBalances() {
        balanceTask?.cancel()
        if isCoinSale, kusdtFrom == nil {
            // From another wallet, or nothing picked yet: no balance of K's stands for it
            kusdtFromKasSompi = nil
            kusdtFromKasAddress = nil
            saleMaxSompi = nil
            return
        }
        // a Kaspa sale too (audit 2026-11-28 L5): what the picked address holds is checked
        guard isKusdt || kasIsSendSide, let address = kusdtTarget?.address else {
            kusdtFromKasSompi = nil
            kusdtFromKasAddress = nil
            return
        }
        // another address: the last one's balance never stands in for it (audit L2)
        if kusdtFromKasAddress != address { kusdtFromKasSompi = nil }
        kusdtFromKasAddress = address
        if let wallet = WalletManager.shared.currentWallet, wallet.publicAddress == address, let known = wallet.balanceSompi {
            kusdtFromKasSompi = known
        }
        balanceTask = Task { @MainActor [weak self] in
            // a node's answer: an empty one from the REST API alone isn't 0 (audit 2026-12-08-5 L28)
            guard let read = try? await NodePoolService.shared.getUtxosByAddressesSourced([address]),
                  !(read.fromRest && read.utxos.isEmpty),
                  !Task.isCancelled, let self, self.kusdtTarget?.address == address else { return }
            let utxos = read.utxos
            let held = utxos.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            self.kusdtFromKasSompi = held
            guard self.isCoinSale, let target = self.kusdtFrom else { return }
            let most = held == 0 ? 0 : await self.readSaleMax(of: target)
            guard !Task.isCancelled, self.kusdtFrom?.address == address else { return }
            self.saleMaxSompi = most
        }
    }

    /// Max: "You Send" becomes all that can go.
    func setMaxAmount() {
        guard let max = isCoinSale ? saleMaxSompi : kusdtMaxSend, max > 0 else { return }
        if kasIsSendSide {
            let whole = max / 100_000_000
            var frac = String(format: "%08llu", max % 100_000_000)
            while frac.hasSuffix("0") { frac.removeLast() }
            setAmountText(frac.isEmpty ? "\(whole)" : "\(whole).\(frac)")
        } else {
            setAmountText(TokenAmount.typed(max, token: .kusdt))
        }
    }

    /// The kUSDT swap's address, the Chatting Address unless another was picked.
    var kusdtTarget: TrestlyTarget? {
        if let kusdtFrom { return kusdtFrom }
        guard let chatting = WalletManager.shared.currentWallet?.publicAddress else { return nil }
        return TrestlyTarget(label: AppLocalization.string("Chatting Address"), address: chatting, spendingIndex: nil)
    }

    /// The typed "You Send" amount in base units: sompi when KAS is sent (a buy), kUSDT units when
    /// kUSDT is (a sell).
    private var kusdtAmountIn: UInt64? {
        let units = kasIsSendSide
            ? KaspaUnit.sompi(fromUserText: amountText)
            : TokenAmount.units(fromTyped: amountText, token: .kusdt)
        guard let units, units > 0 else { return nil }
        return units
    }

    /// 1% under the quote: the least the swap goes ahead for, if the pool moves before it lands.
    private static func minimumOut(_ quote: UInt64) -> UInt64 { quote - quote / 100 }

    private init() {
        account = Self.currentAccount
        history = Self.loadHistory(account: account)
        restoreSaleSources()
        unconfirmedDeposits = Self.loadUnconfirmedDeposits(account: account)
        refreshToAddress()
        // `$currentWallet` fires before the value is set, so the change is handled on the next
        // turn of the main queue, once the new account is in place.
        accountObserver = WalletManager.shared.$currentWallet
            .map { $0?.publicAddress.lowercased() }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.accountChanged() }
            }
    }

    private static var currentAccount: String? {
        WalletManager.shared.currentWallet?.publicAddress.lowercased()
    }

    /// Another account (or none): nothing of the last one's swap stays on screen or goes into
    /// the next one's requests - its history, picked addresses, typed payout, quote and created
    /// exchange (audit 2026-11-24 #5).
    private func accountChanged() {
        let now = Self.currentAccount
        guard now != account else { return }
        account = now
        history = Self.loadHistory(account: now)
        restoreSaleSources()
        unconfirmedDeposits = Self.loadUnconfirmedDeposits(account: now)
        estimateTask?.cancel()
        kusdtFrom = nil
        saleFromAnotherWallet = false
        saleMaxSompi = nil
        kusdtQuote = nil
        toAddressOverrideIndex = nil
        toChatting = false
        // the last account's passed-over slots say nothing about this one's (audit 2026-12-07-4 L15)
        payoutSlotsUsed = []
        payoutAddressText = ""
        payoutExtraIdText = ""
        amountText = ""
        receiveAmountText = ""
        editedSide = .send
        estimateState = EstimateUiState()
        // a kUSDT approval of the last account's is declined, never shown to this one (M4)
        endKusdtSession()
        changeNowSession = nil
        createSwapState = CreateSwapUiState()
        refreshToAddress()
        // `agreementsAccepted` is per account
        objectWillChange.send()
    }

    /// Buy/Sell went away (SwapView's onDisappear): a kUSDT trade waiting for its approval, or
    /// still being prepared, is declined, and a "creating" state goes back to idle, so the next
    /// open starts clean (audit 2026-12-01 M4). A trade already approved and sent to the pool
    /// runs on: its outcome still lands in the history and the bell.
    func swapScreenClosed() {
        endKusdtSession()
        // a ChangeNOW create still in flight only files its exchange (audit 2026-12-01-3 W1)
        changeNowSession = nil
        if createSwapState.status == .creating { createSwapState = CreateSwapUiState() }
    }

    /// Declines whatever kUSDT approval is up and stops the trade waiting on it.
    private func endKusdtSession() {
        kusdtSession = nil
        let pending = kusdtApproval
        kusdtApproval = nil
        pending?.respond(false)
    }

    // MARK: - Coin selection / direction

    var fromCoin: SwapCoin { kasIsSendSide ? .kas : otherCoin }
    var toCoin: SwapCoin { kasIsSendSide ? otherCoin : .kas }

    func flipDirection() {
        kasIsSendSide.toggle()
        clearCreatedSwap()
        clearQuotedAmount()
        rescheduleEstimate()
    }

    func setOtherCoin(_ coin: SwapCoin) {
        if coin != otherCoin {
            clearCreatedSwap()
            payoutExtraIdText = ""
            // an address typed for another network isn't one for this coin (audit 2026-12-01-2
            // L5: an Ethereum address stayed for USDT on BNB Smart Chain)
            if coin.network != otherCoin.network { payoutAddressText = "" }
        }
        otherCoin = coin
        // Trestly's pool quotes from what you send, so a typed "You Get" moves to "You Send"
        if coin.isTrestly, editedSide == .get {
            amountText = ""
            editedSide = .send
        }
        clearQuotedAmount()
        rescheduleEstimate()
    }

    /// Swap from another address (kUSDT): the quote is that address's to make again.
    func setKusdtFrom(_ target: TrestlyTarget?) {
        if target?.address != kusdtFrom?.address { clearSwapFailure() }
        kusdtFrom = target
        rescheduleEstimate()
    }

    /// Buy Kaspa's last step (`CardBuyTracker`): kUSDT for KAS, from the address the card's kUSDT
    /// landed on, "You Send" filled with what landed.
    func prepareKusdtSell(from target: TrestlyTarget, units: UInt64) {
        clearCreatedSwap()
        kasIsSendSide = false
        setOtherCoin(.kusdt)
        kusdtFrom = target
        setAmountText(TokenAmount.typed(units, token: .kusdt))
        refreshKusdtBalances()
    }

    /// The pair changed, so the quoted side's figure is for a different pair - blank it until
    /// the new quote lands; the typed side stays as the input.
    private func clearQuotedAmount() {
        switch editedSide {
        case .send: receiveAmountText = ""
        case .get: amountText = ""
        }
    }

    /// "You Send" typed: the "You Get" figure is now stale, so it clears until the quote lands.
    /// Cleaned as every amount field is: "1,5" becomes "1.5", never 15 (audit 2026-11-24 #3).
    func setAmountText(_ text: String) {
        clearSwapFailure()
        amountText = capped(KaspaUnit.sanitizeAmountInput(text), sendSide: true)
        editedSide = .send
        receiveAmountText = ""
        rescheduleEstimate()
    }

    /// The decimals a side's coin takes: kUSDT's 6 when that side is kUSDT, else KAS's 8 (which
    /// the cleaner already keeps to).
    private func decimalPlaces(sendSide: Bool) -> Int? {
        guard isKusdt else { return nil }
        // "You Send" is kUSDT on a sell (KAS is the receive side), "You Get" on a buy
        let kusdtSide = sendSide ? !kasIsSendSide : kasIsSendSide
        return kusdtSide ? WalletToken.kusdt.decimals : nil
    }

    /// A kUSDT amount keeps at most kUSDT's 6 decimals, typed or pasted: a 7th or 8th made the
    /// amount unreadable and the quote silently never came (audit 2026-12-01 L8).
    private func capped(_ text: String, sendSide: Bool) -> String {
        guard let places = decimalPlaces(sendSide: sendSide) else { return text }
        return Self.capDecimals(text, places)
    }

    static func capDecimals(_ text: String, _ places: Int) -> String {
        guard let dot = text.firstIndex(of: ".") else { return text }
        let fraction = text[text.index(after: dot)...]
        guard fraction.count > places else { return text }
        return String(text[...dot]) + String(fraction.prefix(places))
    }

    /// "You Get" typed: the reverse quote will fill "You Send" with what that costs.
    func setReceiveAmountText(_ text: String) {
        clearSwapFailure()
        receiveAmountText = capped(KaspaUnit.sanitizeAmountInput(text), sendSide: false)
        editedSide = .get
        amountText = ""
        rescheduleEstimate()
    }

    /// The amount the user typed, whichever card it was.
    private var editedAmountText: String {
        editedSide == .send ? amountText : receiveAmountText
    }

    /// A typed amount as a number, read the way the field cleans it ("1,5" is 1.5).
    private static func decimalValue(_ text: String) -> Double? {
        Double(KaspaUnit.sanitizeAmountInput(text))
    }

    /// Plain decimal text for a quoted amount: up to 8 places, trailing zeros trimmed, never
    /// scientific notation - it is shown in the card and, for a reverse quote, sent back to
    /// ChangeNOW as the `fromAmount` the exchange is created with.
    static func formatQuotedAmount(_ value: Double) -> String {
        var text = String(format: "%.8f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    // MARK: - To spending address selection

    func selectToSpendingAddress(index: Int) {
        toAddressOverrideIndex = index
        toChatting = false
        refreshToAddress()
    }

    /// Bought Kaspa lands on a fresh address (the default).
    func useFreshToAddress() {
        toAddressOverrideIndex = nil
        toChatting = false
        refreshToAddress()
    }

    /// Bought Kaspa lands on the Chatting Address.
    func useChattingToAddress() {
        toAddressOverrideIndex = nil
        toChatting = true
        refreshToAddress()
    }

    /// The legacy slot the payout will take: past the legacy chain and past every slot handed
    /// out elsewhere (the Receive QR's, a card buy's, waiting receive addresses), held for the
    /// swap so none of them gives it out meanwhile (audit 2026-11-29). The same slot while it's
    /// still unrevealed. A quantum primary's index never enters legacy arithmetic.
    private func heldFreshPayoutIndex() -> Int? {
        WalletManager.shared.holdFreshRegularIndex(for: .swapPayout, excluding: payoutSlotsUsed)
    }

    /// Fresh payout slots the chain says were used (another device, a restore whose Discover hadn't reached them): passed
    /// over (audit 2026-12-07-3 L16).
    private var payoutSlotsUsed = Set<Int>()

    /// The fresh payout checked on chain, as every quantum hand-out is: one with history is passed over.
    private func checkFreshPayout() {
        guard let index = freshPayoutIndex, !toAddress.isEmpty else { return }
        let address = toAddress
        // the account the slot is from, taken before the read (audit 2026-12-08-3 L11)
        let owner = WalletManager.shared.currentWallet?.publicAddress
        Task { @MainActor in
            guard await ChatService.shared.spendingAddressUsedState(address) == true,
                  WalletManager.shared.currentWallet?.publicAddress == owner,
                  freshPayoutIndex == index, payoutSlotsUsed.count < 20 else { return }
            await passOverUsedPayout(index, owner: owner)
            refreshToAddress()
        }
    }

    /// A fresh payout slot the chain says was used: never offered again, and covered by the chain (hidden, unless it
    /// holds Kaspa), so Generate and the next hold don't hand it out either (audit 2026-12-07-4 L15).
    private func passOverUsedPayout(_ index: Int, owner: String?) async {
        // `passOverUsedFreshSlot` refuses another account than `owner` (audit 2026-12-08-3 L11)
        payoutSlotsUsed.insert(index)
        await WalletManager.shared.passOverUsedFreshSlot(index, owner: owner)
    }

    func refreshToAddress() {
        if toChatting {
            freshPayoutIndex = nil
            toAddress = WalletManager.shared.currentWallet?.publicAddress ?? ""
            return
        }
        if let override = toAddressOverrideIndex {
            freshPayoutIndex = nil
            toAddress = WalletManager.shared.spendingAddress(at: override) ?? ""
            return
        }
        freshPayoutIndex = heldFreshPayoutIndex()
        toAddress = freshPayoutIndex.flatMap { WalletManager.shared.spendingAddress(at: $0) } ?? ""
        checkFreshPayout()
    }

    // MARK: - Live quote

    /// Debounced live quote — re-fires on every relevant field change rather than needing an
    /// explicit "Get Rate" tap.
    private func rescheduleEstimate() {
        estimateTask?.cancel()
        kusdtQuote = nil
        if isKusdt {
            rescheduleKusdtEstimate()
            return
        }
        guard let amount = Self.decimalValue(editedAmountText), amount > 0 else {
            estimateState = EstimateUiState()
            return
        }
        let from = fromCoin
        let to = toCoin
        let side = editedSide
        let amountStr = KaspaUnit.sanitizeAmountInput(editedAmountText)
        // The last quote was for another amount or pair: it stops counting now, not once the
        // debounce ends. Left "success" for 500 ms, Swap could ask ChangeNOW for an amount never
        // quoted (audit 2026-12-05, from K Desktop's port).
        estimateState = EstimateUiState(status: .loading)
        estimateTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            estimateState = EstimateUiState(status: .loading)
            do {
                // Direct quote answers "You Get" for a typed "You Send"; the reverse quote
                // answers "You Send" for a typed "You Get". Either way the quoted side's card
                // is filled from the response so both figures are ChangeNOW's, not ours.
                let response: ChangeNowEstimateResponse
                switch side {
                case .send:
                    response = try await ChangeNowAPIClient.shared.getEstimatedAmount(
                        fromCurrency: from.ticker,
                        fromNetwork: from.network,
                        toCurrency: to.ticker,
                        toNetwork: to.network,
                        fromAmount: amountStr
                    )
                case .get:
                    response = try await reverseQuote(from: from, to: to, target: amount)
                }
                guard !Task.isCancelled else { return }
                switch side {
                case .send: receiveAmountText = Self.formatQuotedAmount(response.toAmount)
                case .get: amountText = Self.formatQuotedAmount(response.fromAmount)
                }
                estimateState = EstimateUiState(
                    status: .success,
                    fromAmount: response.fromAmount,
                    toAmount: response.toAmount
                )
                estimateAt = Date()
            } catch {
                guard !Task.isCancelled else { return }
                estimateState = EstimateUiState(status: .failed, errorMessage: Self.changeNowMessage(error, from: from))
                // asked again by itself only for a passing failure, less often each time (R7)
                let key = "\(from.ticker)|\(from.network)|\(to.ticker)|\(to.network)|\(side)|\(amountStr)"
                failedQuoteAttempts = failedQuoteKey == key ? failedQuoteAttempts + 1 : 1
                failedQuoteKey = key
                failedQuoteAt = Date()
                failedQuoteRetries = Self.isPassingQuoteError(error)
            }
        }
    }

    /// The last failed ChangeNOW quote: whether it may be asked again by itself (a network, 5xx
    /// or rate-limit answer, never "amount too small", a pair it doesn't offer or a refused
    /// address), when, and how many times in a row for the same request (audit 2026-12-10-6 R7).
    private var failedQuoteRetries = false
    private var failedQuoteAt: Date?
    private var failedQuoteAttempts = 0
    private var failedQuoteKey: String?

    private static func isPassingQuoteError(_ error: Error) -> Bool {
        if error is URLError { return true }
        if case ChangeNowError.httpError(let status, let body)? = error as? ChangeNowError {
            let field = ChangeNowError.errorField(body) ?? ""
            return status == 408 || status == 429 || status >= 500
                || field.contains("rate_limit") || field.contains("too_many")
        }
        return false
    }

    /// 60 s, then 2 minutes, then every 5 minutes.
    private var failedQuoteBackoff: TimeInterval {
        switch failedQuoteAttempts {
        case ...1: return 60
        case 2: return 120
        default: return 300
        }
    }

    /// kUSDT: Trestly's `prepare` for what was typed (nothing signed), with no minimum, so the
    /// pool's own quote lands in "You Get". A paused pool or its circuit breaker says so instead.
    private func rescheduleKusdtEstimate() {
        // an amount typed for KAS (8 decimals) that is now kUSDT, after a flip or a coin change,
        // is cut to kUSDT's 6 rather than left with no quote (audit 2026-12-01 L8)
        let cut = capped(amountText, sendSide: true)
        if cut != amountText { amountText = cut }
        guard let amountIn = kusdtAmountIn, let target = kusdtTarget else {
            receiveAmountText = ""
            estimateState = EstimateUiState()
            return
        }
        let buying = kasIsSendSide
        // the last quote no longer counts (as above)
        estimateState = EstimateUiState(status: .loading)
        estimateTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            estimateState = EstimateUiState(status: .loading)
            // One quote in Trestly's page at a time: a call for an older amount (which the page
            // can't stop) is waited out and its answer dropped, never stacked up under typing
            // (audit 2026-12-10-5 L6)
            await takeKusdtQuoteSlot()
            // an older quote that timed out at 20 s may still run in the page: `KusdtCore.quote`
            // waits it out inside the new quote's own 20 s (audit 2026-12-10-6 R6, 2026-12-10-7)
            guard !Task.isCancelled else {
                releaseKusdtQuoteSlot()
                return
            }
            do {
                let prepared: [String: Any]
                do {
                    prepared = try await TrestlyTrade.prepare(
                        method: "kusdt_swap",
                        params: ["side": buying ? "buy" : "sell", "amountIn": String(amountIn), "minOut": "0"],
                        target: target
                    )
                    releaseKusdtQuoteSlot()
                } catch {
                    releaseKusdtQuoteSlot()
                    throw error
                }
                guard !Task.isCancelled else { return }
                guard let quote = TrestlyApproval.number(prepared["quote"]), quote > 0 else {
                    throw TrestlyProvider.ProviderError(code: TrestlyProvider.Code.failed, message: AppLocalization.string("The pool gives nothing for this amount."))
                }
                if prepared["paused"] as? Bool == true {
                    throw TrestlyProvider.ProviderError(code: TrestlyProvider.Code.failed, message: AppLocalization.string("Trestly's pool is paused right now, so swaps are stopped for the moment."))
                }
                if prepared["breaker"] is String {
                    throw TrestlyProvider.ProviderError(code: TrestlyProvider.Code.failed, message: AppLocalization.string("The pool's circuit breaker limits sells right now. Try a smaller amount, or again later."))
                }
                kusdtQuote = quote
                receiveAmountText = buying ? TokenAmount.typed(quote, token: .kusdt) : KaspaUnit.plain(quote)
                // the rate line works on whole coins
                let sentWhole = buying ? Double(amountIn) / 100_000_000 : Double(amountIn) / 1_000_000
                let gotWhole = buying ? Double(quote) / 1_000_000 : Double(quote) / 100_000_000
                estimateState = EstimateUiState(status: .success, fromAmount: sentWhole, toAmount: gotWhole)
            } catch {
                guard !Task.isCancelled else { return }
                receiveAmountText = ""
                estimateState = EstimateUiState(status: .failed, errorMessage: Self.message(error))
            }
        }
    }

    /// A kUSDT quote running in Trestly's page, and the quotes waiting for it (audit 2026-12-10-5 L6).
    private var kusdtQuoteRunning = false
    private var kusdtQuoteWaiters: [CheckedContinuation<Void, Never>] = []

    private func takeKusdtQuoteSlot() async {
        while kusdtQuoteRunning {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                kusdtQuoteWaiters.append(continuation)
            }
        }
        kusdtQuoteRunning = true
    }

    private func releaseKusdtQuoteSlot() {
        kusdtQuoteRunning = false
        let waiters = kusdtQuoteWaiters
        kusdtQuoteWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Trestly's own words for a refusal, else the error's.
    private static func message(_ error: Error) -> String {
        (error as? TrestlyProvider.ProviderError)?.message ?? UserFacingError.message(for: error)
    }

    /// ChangeNOW's refusal of too small an amount as a sentence with its minimum ("Send at least
    /// 8.59 KAS."), not its raw answer; anything else as it is.
    private static func changeNowMessage(_ error: Error, from: SwapCoin) -> String {
        if case ChangeNowError.httpError(_, let body)? = error as? ChangeNowError,
           let answer = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
           answer["error"] as? String == "deposit_too_small",
           let range = (answer["payload"] as? [String: Any])?["range"] as? [String: Any],
           let least = (range["minAmount"] as? NSNumber)?.doubleValue, least.isFinite, least > 0 {
            let amount = KaspaAmountEntry.grouped(formatQuotedAmount(least))
            return String(format: AppLocalization.string("Send at least %@."), "\(amount) \(from == .kas ? "KAS" : from.displayName)")
        }
        return UserFacingError.message(for: error)
    }

    /// When the shown ChangeNOW quote was answered (audit 2026-12-10-5 M11).
    private var estimateAt: Date?

    /// Retry on a failed quote: asks again for what's typed (audit 2026-12-10-5 M11).
    func retryQuote() {
        guard createSwapState.status != .creating, !kusdtExecuting, kusdtApproval == nil else { return }
        rescheduleEstimate()
    }

    /// A ChangeNOW quote older than `maxAge` (or one that failed) is asked again, while the order
    /// shows: on coming back to K and about every minute, so a rate never sits there old
    /// (audit 2026-12-10-5 M11). Not while an exchange is being made or once one was made, never
    /// while K isn't active, and a failed one only when it may pass, backing off (audit
    /// 2026-12-10-6 R7).
    func refreshQuoteIfStale(maxAge: TimeInterval = 60) {
        guard !isKusdt, createSwapState.status != .creating, createSwapState.status != .success,
              UIApplication.shared.applicationState == .active else { return }
        switch estimateState.status {
        case .failed:
            guard failedQuoteRetries,
                  Date().timeIntervalSince(failedQuoteAt ?? .distantPast) >= failedQuoteBackoff else { return }
            rescheduleEstimate()
        case .success:
            if let at = estimateAt, Date().timeIntervalSince(at) < maxAge { return }
            rescheduleEstimate()
        case .idle, .loading:
            return
        }
    }

    // MARK: - Reverse quote on the standard flow

    /// A standard-flow quote is a straight line in the send amount: `to = slope × from +
    /// intercept` (rate applied after the deposit fee, then the withdrawal fee off the top) -
    /// probes at 5, 50 and 500 USDC gave the same slope to seven figures. Two direct quotes
    /// pin the line for a pair; cached briefly so retyping the target costs one confirming
    /// quote, not three.
    private struct LinearQuote {
        let slope: Double
        let intercept: Double
        let minFrom: Double
        let fetchedAt: Date

        func from(forTarget target: Double) -> Double { (target - intercept) / slope }
        func to(forFrom from: Double) -> Double { slope * from + intercept }
    }
    private var linearQuoteCache: [String: LinearQuote] = [:]
    private static let linearQuoteTTL: TimeInterval = 60

    private func linearQuote(from: SwapCoin, to: SwapCoin) async throws -> LinearQuote {
        let key = "\(from.ticker)/\(from.network)>\(to.ticker)/\(to.network)"
        if let cached = linearQuoteCache[key], Date().timeIntervalSince(cached.fetchedAt) < Self.linearQuoteTTL {
            return cached
        }
        let client = ChangeNowAPIClient.shared
        let minFrom = try await client.getMinAmount(
            fromCurrency: from.ticker, fromNetwork: from.network,
            toCurrency: to.ticker, toNetwork: to.network
        )
        // Two probes well inside the accepted range, a decade apart so fee rounding cannot
        // tilt the slope.
        let lowFrom = minFrom * 2
        let highFrom = minFrom * 20
        async let low = client.getEstimatedAmount(
            fromCurrency: from.ticker, fromNetwork: from.network,
            toCurrency: to.ticker, toNetwork: to.network,
            fromAmount: Self.formatQuotedAmount(lowFrom)
        )
        async let high = client.getEstimatedAmount(
            fromCurrency: from.ticker, fromNetwork: from.network,
            toCurrency: to.ticker, toNetwork: to.network,
            fromAmount: Self.formatQuotedAmount(highFrom)
        )
        let (lowQuote, highQuote) = try await (low, high)
        let slope = (highQuote.toAmount - lowQuote.toAmount) / (highQuote.fromAmount - lowQuote.fromAmount)
        guard slope > 0, slope.isFinite else {
            throw KasiaError.apiError(AppLocalization.string("ChangeNOW returned an unusable rate for this pair."))
        }
        let model = LinearQuote(
            slope: slope,
            intercept: lowQuote.toAmount - slope * lowQuote.fromAmount,
            minFrom: minFrom,
            fetchedAt: Date()
        )
        linearQuoteCache[key] = model
        return model
    }

    /// What to send to receive `target`, on the standard flow: solve the pair's line for the
    /// send amount, then confirm it with a real direct quote at that amount - the response's
    /// `toAmount` is what ChangeNOW itself says lands, and that is the figure shown in the rate
    /// line. One refinement if the confirmation is off by more than 0.2% (a rate tick between
    /// the probes and now); the send amount is rounded up at the eighth place so the payout
    /// errs toward the target, not under it.
    private func reverseQuote(from: SwapCoin, to: SwapCoin, target: Double) async throws -> ChangeNowEstimateResponse {
        let model = try await linearQuote(from: from, to: to)
        var sendAmount = (model.from(forTarget: target) * 100_000_000).rounded(.up) / 100_000_000
        guard sendAmount >= model.minFrom else {
            let minTo = model.to(forFrom: model.minFrom)
            throw KasiaError.apiError(String(
                format: AppLocalization.string("The least you can get is about %@ %@."),
                Self.formatQuotedAmount(minTo), to.displayName
            ))
        }
        let client = ChangeNowAPIClient.shared
        var confirmed = try await client.getEstimatedAmount(
            fromCurrency: from.ticker, fromNetwork: from.network,
            toCurrency: to.ticker, toNetwork: to.network,
            fromAmount: Self.formatQuotedAmount(sendAmount)
        )
        if abs(confirmed.toAmount - target) / target > 0.002 {
            sendAmount += (target - confirmed.toAmount) / model.slope
            sendAmount = max(model.minFrom, (sendAmount * 100_000_000).rounded(.up) / 100_000_000)
            confirmed = try await client.getEstimatedAmount(
                fromCurrency: from.ticker, fromNetwork: from.network,
                toCurrency: to.ticker, toNetwork: to.network,
                fromAmount: Self.formatQuotedAmount(sendAmount)
            )
        }
        return confirmed
    }

    // MARK: - Execute swap

    func executeSwap() {
        if isKusdt {
            executeKusdtSwap()
            return
        }
        // ChangeNOW only on mainnet (audit 2026-12-10-5 M2): on testnet its payout or refund
        // would be a kaspatest: address, and real coins could be paid in. No exchange is made.
        guard AppSettings.activeNetwork == .mainnet else {
            createSwapState = CreateSwapUiState(
                status: .failed,
                errorMessage: AppLocalization.string("Swapping with other cryptos is only available on mainnet.")
            )
            return
        }
        // `amountText` is either what the user typed under "You Send" or the reverse quote's
        // answer for what they typed under "You Get" - the exchange is always created from
        // the send amount, so a "You Get" target rides on the standard flow: the deposit is
        // the quoted figure and the payout floats with the rate, as with any typed send.
        let amountStr = KaspaUnit.sanitizeAmountInput(amountText)
        guard let amount = Self.decimalValue(amountStr), amount > 0 else { return }
        // Only an amount ChangeNOW has just quoted (audit 2026-12-05, from K Desktop's port): the
        // exchange is checked against this quote's rate. A quote still coming leaves the tap
        // unanswered for the moment; a failed one says why on this step.
        switch estimateState.status {
        case .success: break
        case .failed:
            createSwapState = CreateSwapUiState(status: .failed, errorMessage: estimateState.errorMessage
                                                ?? AppLocalization.string("Unavailable"))
            return
        case .idle, .loading: return
        }
        guard let quotedFrom = estimateState.fromAmount, let quotedTo = estimateState.toAmount,
              quotedFrom > 0, quotedTo > 0, quotedFrom.isFinite, quotedTo.isFinite,
              abs(quotedFrom - amount) <= amount * 0.001 else {
            // not this amount's quote after all: a new one is asked for, and Swap waits for it
            rescheduleEstimate()
            return
        }
        let quotedRate = quotedTo / quotedFrom
        let from = fromCoin
        let to = toCoin
        let startedOn = account
        // A sale's address as it is now, when the exchange is asked for: its refund address and
        // the address Send KAS from K pays from, whatever is picked while ChangeNOW answers
        // (audit 2026-12-01-2 L8)
        let saleSource: TrestlyTarget? = from == .kas && !saleFromAnotherWallet ? kusdtFrom : nil
        // The most that address can send in one transaction (its Max), when known: the deposit
        // ChangeNOW asks for must fit it, or Send KAS from K would refuse (audit 2026-12-05)
        let saleMost: UInt64? = saleSource == nil ? nil : (saleMaxSompi ?? kusdtFromKasSompi)
        let refundAddress = saleRefundAddress(from: from, source: saleSource)
        // the payout's tag, for a coin that may need one (audit 2026-11-24 #1)
        let extraId: String? = {
            guard to.needsMemo else { return nil }
            let memo = payoutExtraIdText.trimmingCharacters(in: .whitespacesAndNewlines)
            return memo.isEmpty ? nil : memo
        }()
        if let extraId, !to.isValidMemo(extraId) {
            createSwapState = CreateSwapUiState(
                status: .failed,
                errorMessage: AppLocalization.string("This destination tag isn't valid. It's a whole number, with no letters or spaces.")
            )
            return
        }

        createSwapState = CreateSwapUiState(status: .creating)
        // this create's session: Swap closing, an account switch or a newer swap ends it (W1)
        let session = UUID()
        changeNowSession = session

        Task {
            // Swap closed before ChangeNOW was asked: nothing is created, nothing on screen touched
            guard changeNowSession == session else { return }
            let payoutAddress: String
            // Swapping into KAS lands in a fresh, never-used spending address by default (rather
            // than the active one, so exchange-received coins can't be chain-linked to everyday
            // spending out of this wallet) unless the user explicitly picked a different address
            // to reuse. Swapping out of KAS needs somewhere else to send the other coin, since
            // this wallet doesn't hold it.
            if to.ticker == "kas" {
                if toChatting {
                    payoutAddress = WalletManager.shared.currentWallet?.publicAddress ?? ""
                } else if let overrideIndex = toAddressOverrideIndex {
                    payoutAddress = WalletManager.shared.spendingAddress(at: overrideIndex) ?? ""
                } else {
                    // exactly the address previewed (audit 2026-11-29): its held slot, revealed
                    // now so it's watched; never one worked out again here
                    if freshPayoutIndex == nil { refreshToAddress() }
                    // checked on chain before it's used, never beside the swap: one tapped within seconds went out
                    // unchecked (audit 2026-12-07-4 L15); a used one is passed over and the step asks again
                    var passedUsed = false
                    let payoutOwner = WalletManager.shared.currentWallet?.publicAddress
                    if let freshIndex = freshPayoutIndex, !toAddress.isEmpty,
                       await ChatService.shared.spendingAddressUsedState(toAddress) == true {
                        await passOverUsedPayout(freshIndex, owner: payoutOwner)
                        passedUsed = true
                    }
                    // Swap closed meanwhile: nothing on screen touched
                    guard changeNowSession == session else { return }
                    guard !passedUsed,
                          let freshIndex = freshPayoutIndex, !toAddress.isEmpty,
                          let derived = WalletManager.shared.spendingAddress(at: freshIndex),
                          derived.lowercased() == toAddress.lowercased(),
                          WalletManager.shared.isOwnRegularAddress(derived, spendingIndex: freshIndex) else {
                        changeNowSession = nil
                        createSwapState = CreateSwapUiState(
                            status: .failed,
                            errorMessage: AppLocalization.string("K couldn't set up the address your Kaspa lands on. Nothing was sent. Try again.")
                        )
                        refreshToAddress()
                        return
                    }
                    // revealed as every fresh receive address is (Receive, kUSDT Receive, a card
                    // buy): watched, hidden while it waits for the Kaspa, and recorded as handed
                    // out, so Receive never gives it to someone else (audit 2026-12-01 L4)
                    await TokenWallet.shared.revealFreshReceiveAddress(freshIndex)
                    payoutAddress = derived
                }
            } else {
                payoutAddress = payoutAddressText.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            // the account changed while the address was found: it may be the other account's
            // (audit 2026-11-24 #5)
            guard startedOn == account else {
                if changeNowSession == session { changeNowSession = nil; createSwapState = CreateSwapUiState() }
                return
            }
            // Swap closed while the address was revealed: ChangeNOW isn't asked, and the state now
            // on screen belongs to whatever swap is open (audit 2026-12-01-3 W1)
            guard changeNowSession == session else { return }

            guard !payoutAddress.isEmpty else {
                changeNowSession = nil
                createSwapState = CreateSwapUiState(
                    status: .failed,
                    errorMessage: String(format: AppLocalization.string("Enter an address to receive the %@."), to.displayName)
                )
                return
            }

            // Every Kaspa address ChangeNOW gets is a mainnet kaspa: one (audit 2026-12-10-5 M2):
            // a kaspatest: payout or refund is refused, and no exchange is made.
            guard Self.changeNowKaspaAddressesAllowed(payout: payoutAddress, payoutIsKaspa: to.ticker == "kas",
                                                     refund: refundAddress) else {
                changeNowSession = nil
                createSwapState = CreateSwapUiState(
                    status: .failed,
                    errorMessage: AppLocalization.string("Swapping with other cryptos is only available on mainnet.")
                )
                return
            }

            do {
                let response = try await ChangeNowAPIClient.shared.createTransaction(
                    fromCurrency: from.ticker,
                    fromNetwork: from.network,
                    toCurrency: to.ticker,
                    toNetwork: to.network,
                    fromAmount: amountStr,
                    address: payoutAddress,
                    extraId: extraId,
                    refundAddress: refundAddress
                )
                guard let payinAddress = response.payinAddress?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !payinAddress.isEmpty else {
                    // a closed session's failure is said on no screen: no exchange to pay (W1)
                    guard changeNowSession == session else { return }
                    changeNowSession = nil
                    createSwapState = CreateSwapUiState(
                        status: .failed,
                        errorMessage: AppLocalization.string("ChangeNOW didn't return a deposit address.")
                    )
                    return
                }
                // ChangeNOW's answer must be the exchange asked for: its payout address, both
                // coins and the amount. Otherwise its deposit address isn't shown (audit 2026-11-24 #6).
                guard Self.answerMatches(response, from: from, to: to, amount: amount,
                                    payoutAddress: payoutAddress, extraId: extraId,
                                    refundAddress: refundAddress) else {
                    guard changeNowSession == session else { return }
                    changeNowSession = nil
                    createSwapState = CreateSwapUiState(
                        status: .failed,
                        errorMessage: AppLocalization.string("ChangeNOW's answer doesn't match this swap, so K didn't show its deposit address. Nothing was sent.")
                    )
                    return
                }
                // What the exchange says you get, against the quote shown (audit 2026-12-05): the
                // deposit's Review opens by itself, so ChangeNOW's own "You Get" is never read
                // before paying. More than 2% under the quote's rate is refused, and a new quote
                // is asked for, so Swap again goes at today's rate, shown.
                guard Self.rateHolds(response, amount: amount, quotedRate: quotedRate) else {
                    guard changeNowSession == session else { return }
                    changeNowSession = nil
                    createSwapState = CreateSwapUiState(
                        status: .failed,
                        errorMessage: AppLocalization.string("ChangeNOW's answer doesn't match this swap, so K didn't show its deposit address. Nothing was sent.")
                    )
                    if startedOn == account { rescheduleEstimate() }
                    return
                }
                let payinExtraId = response.payinExtraId?.trimmingCharacters(in: .whitespacesAndNewlines)
                // What ChangeNOW expects as the deposit (audit 2026-11-29): its own `fromAmount`,
                // which `answerMatches` allows within 1% of the one typed. The card, Copy Amount
                // and Send KAS from K all use this, never the typed figure.
                let depositAmount = Self.depositAmountText(answered: response.fromAmount, typed: amountStr,
                                                           typedValue: amount, coin: from)
                // Sold from one of K's addresses: the deposit ChangeNOW asks for (up to 1% over
                // what was typed, rounded up to the sompi) must fit that address's Max, else Send
                // KAS from K refuses it after the exchange is made (audit 2026-12-05).
                if let saleMost, let depositSompi = KaspaUnit.sompi(fromUserText: depositAmount), depositSompi > saleMost {
                    guard changeNowSession == session else { return }
                    changeNowSession = nil
                    let label = saleSource?.label ?? AppLocalization.string("Chatting Address")
                    createSwapState = CreateSwapUiState(
                        status: .failed,
                        errorMessage: String(format: AppLocalization.string("The most %@ can send is %@, after the network fee."),
                                             label, KaspaUnit.amount(saleMost))
                    )
                    return
                }

                let transaction = SwapTransaction(
                    id: response.id,
                    fromTicker: from.ticker,
                    fromNetwork: from.network,
                    toTicker: to.ticker,
                    toNetwork: to.network,
                    fromAmount: depositAmount,
                    toAmount: response.toAmount.map { Self.formatQuotedAmount($0) } ?? "",
                    payinAddress: payinAddress,
                    payoutAddress: payoutAddress,
                    status: response.status ?? "new",
                    createdAt: Date(),
                    kasSendTxId: nil,
                    payinExtraId: (payinExtraId?.isEmpty ?? true) ? nil : payinExtraId,
                    payoutExtraId: extraId
                )
                // filed under the account it was made on, even if that changed meanwhile
                guard startedOn == account else {
                    Self.appendToStoredHistory(transaction, account: startedOn)
                    if changeNowSession == session { changeNowSession = nil; createSwapState = CreateSwapUiState() }
                    return
                }
                history.insert(transaction, at: 0)
                saveHistory()
                // a sale: its Kaspa goes from the address it was asked from (Send KAS from K)
                if let saleSource { sellSourceBySwapId[transaction.id] = saleSource }
                // Swap closed (or a newer swap started) while ChangeNOW answered: the exchange is
                // in Buy/Sell History, where its deposit can still be paid, and the screen now
                // open keeps its own amounts, picked address and state (audit 2026-12-01-3 W1)
                guard changeNowSession == session else { return }
                changeNowSession = nil

                createSwapState = CreateSwapUiState(
                    status: .success,
                    result: CreatedSwap(transaction: transaction, fromCoin: from, toCoin: to)
                )
                amountText = ""
                receiveAmountText = ""
                editedSide = .send
                estimateState = EstimateUiState()
                toAddressOverrideIndex = nil
                toChatting = false
                refreshToAddress()
            } catch {
                guard changeNowSession == session else { return }
                changeNowSession = nil
                guard startedOn == account else {
                    createSwapState = CreateSwapUiState()
                    return
                }
                createSwapState = CreateSwapUiState(status: .failed, errorMessage: Self.changeNowMessage(error, from: from))
            }
        }
    }

    /// ChangeNOW is mainnet only (audit 2026-12-10-5 M2): a Kaspa payout and any refund must be a
    /// valid mainnet `kaspa:` address, on a mainnet app.
    static func changeNowKaspaAddressesAllowed(payout: String, payoutIsKaspa: Bool, refund: String?) -> Bool {
        guard AppSettings.activeNetwork == .mainnet else { return false }
        func isMainnetKaspa(_ address: String) -> Bool {
            let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return trimmed.hasPrefix("kaspa:") && KaspaAddress.isValid(trimmed)
        }
        if payoutIsKaspa, !isMainnetKaspa(payout) { return false }
        if let refund, !isMainnetKaspa(refund) { return false }
        return true
    }

    /// The deposit amount to store and show: ChangeNOW's answer when it gave one that differs from
    /// what was typed (at KAS's 8 places, more for other coins), else the typed text as typed.
    private static func depositAmountText(answered: Double?, typed: String, typedValue: Double, coin: SwapCoin) -> String {
        guard let answered, answered.isFinite, answered > 0 else { return typed }
        if answered == typedValue { return typed }
        // KAS: rounded UP to the sompi, so a deposit is never a sompi short of what ChangeNOW
        // expects (K Desktop, 2026-11-29)
        if coin.ticker == "kas" {
            let sompi = (answered * 100_000_000).rounded(.up)
            guard sompi.isFinite, sompi > 0, sompi < 1e18 else { return typed }
            var text = String(format: "%.8f", sompi / 100_000_000)
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
            return text
        }
        var text = String(format: "%.12f", answered)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    /// Whether ChangeNOW created the exchange K asked for (audit 2026-11-24 #6): the same payout
    /// address (letter case aside: some networks write addresses either way), the same coins on
    /// the same networks where it names them, a send amount within 1% of the one asked, and the
    /// payout tag if it echoes one. The payout address must be in the answer. A refund address
    /// it echoes must be the one K sent (audit 2026-12-05): a refund elsewhere is Kaspa lost.
    private static func answerMatches(_ response: ChangeNowTransactionResponse, from: SwapCoin, to: SwapCoin,
                                 amount: Double, payoutAddress: String, extraId: String?,
                                 refundAddress: String?) -> Bool {
        func same(_ answered: String?, _ asked: String) -> Bool {
            guard let answered = answered?.trimmingCharacters(in: .whitespacesAndNewlines), !answered.isEmpty else { return true }
            return answered.caseInsensitiveCompare(asked) == .orderedSame
        }
        guard let payout = response.payoutAddress?.trimmingCharacters(in: .whitespacesAndNewlines),
              payout.caseInsensitiveCompare(payoutAddress) == .orderedSame else { return false }
        guard same(response.fromCurrency, from.ticker), same(response.toCurrency, to.ticker),
              same(response.fromNetwork, from.network), same(response.toNetwork, to.network) else { return false }
        if let sent = response.fromAmount, !(abs(sent - amount) <= amount * 0.01) { return false }
        if let extraId, let echoed = response.payoutExtraId, !echoed.isEmpty, echoed != extraId { return false }
        if let refundAddress,
           let echoed = response.refundAddress?.trimmingCharacters(in: .whitespacesAndNewlines), !echoed.isEmpty,
           echoed.caseInsensitiveCompare(refundAddress) != .orderedSame { return false }
        return true
    }

    /// The created exchange gives at least 98% of the quote's rate for what it takes, when it
    /// names what you get (audit 2026-12-05). Rates, not amounts: ChangeNOW's send amount may
    /// differ from the one typed by up to 1%.
    private static func rateHolds(_ response: ChangeNowTransactionResponse, amount: Double, quotedRate: Double) -> Bool {
        // no figure (or a zero, which no real exchange gives) names nothing to check
        guard let got = response.toAmount, got > 0 else { return true }
        let sent = response.fromAmount ?? amount
        guard got.isFinite, sent.isFinite, sent > 0, quotedRate.isFinite, quotedRate > 0 else { return false }
        return got / sent >= quotedRate * 0.98
    }

    /// The last attempt's failure, said on the step that made it (`SwapFailureNote`), goes once
    /// something is changed or the step shows again: it was about that attempt (audit
    /// 2026-12-01-2 M1).
    func clearSwapFailure() {
        guard createSwapState.status == .failed else { return }
        createSwapState = CreateSwapUiState()
    }

    /// The created exchange's deposit card goes once the coin, direction or account changes: it
    /// belongs to the exchange made, not to the coins picked now (audit 2026-11-24 #2).
    private func clearCreatedSwap() {
        guard createSwapState.status != .creating else { return }
        createSwapState = CreateSwapUiState()
    }

    /// kUSDT: Trestly's code prepares the swap with a minimum 1% under the quote, K shows it in
    /// `TrestlyApprovalSheet`, and only on Approve signs with the address's key and sends
    /// (`TrestlyTrade.run`, the same path Trestly's site uses).
    private func executeKusdtSwap() {
        guard let amountIn = kusdtAmountIn, let quote = kusdtQuote, let target = kusdtTarget else { return }
        let buying = kasIsSendSide
        createSwapState = CreateSwapUiState(status: .creating)
        let paying = "\(amountText) \(buying ? "KAS" : "kUSDT")"
        kusdtExecutingSummary = receiveAmountText.isEmpty ? paying
            : "\(paying) → \(receiveAmountText) \(buying ? "kUSDT" : "KAS")"
        let summary = kusdtExecutingSummary
        let startedOn = account
        // this trade's session: Swap closing, an account switch or a newer trade ends it (M4)
        let session = UUID()
        kusdtSession = session
        Task {
            // a newer trade's "Sending…" cover is that trade's to lift
            defer { if kusdtSession == nil || kusdtSession == session { kusdtExecuting = false } }
            do {
                let done = try await TrestlyTrade.run(
                    method: "kusdt_swap",
                    params: ["side": buying ? "buy" : "sell", "amountIn": String(amountIn),
                             "minOut": String(Self.minimumOut(quote))],
                    target: target,
                    native: true,
                    ask: { request in
                        self.kusdtExecuting = false
                        let approved = await self.askKusdt(request, session: session)
                        self.kusdtExecuting = approved && self.kusdtSession == session
                        return approved
                    },
                    isClosed: { self.kusdtSession != session }
                )
                Haptics.success()
                let text = TrestlyTrade.recordSwap(done, target: target) ?? AppLocalization.string("Swap sent")
                // Swap closed or another trade started meanwhile: the trade is filed (history,
                // bell), and this screen's state is left to whoever owns it now
                guard kusdtSession == session else { return }
                kusdtSession = nil
                notice = text
                createSwapState = CreateSwapUiState()
                amountText = ""
                receiveAmountText = ""
                kusdtQuote = nil
                estimateState = EstimateUiState()
            } catch let error as TrestlyProvider.ProviderError where error.code == TrestlyProvider.Code.rejected {
                guard kusdtSession == session else { return }
                kusdtSession = nil
                createSwapState = CreateSwapUiState()
            } catch {
                // A trade that may have gone out goes in the bell too, whether or not Swap is still
                // open (audit 2026-12-01-2 M3: swiped away during "Sending…", nothing said so), and
                // in the bell of the account it started on, even after a switch (2026-12-01-3 W4)
                if let failure = error as? TrestlyProvider.ProviderError, failure.maybeSent {
                    TrestlyTrade.recordMaybeSent(failure, summary: summary, account: startedOn)
                }
                guard kusdtSession == session else { return }
                kusdtSession = nil
                createSwapState = CreateSwapUiState(status: .failed, errorMessage: Self.message(error))
            }
        }
    }

    /// Shows the approval and waits for Approve or Decline (closing the sheet declines). A trade
    /// whose Swap has closed (or that a newer one replaced) is declined at once, never shown
    /// (audit 2026-12-01 M4).
    private func askKusdt(_ request: TrestlyApproval, session: UUID) async -> Bool {
        guard kusdtSession == session else { return false }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            request.answer = { approved in continuation.resume(returning: approved) }
            // an older approval still up is answered first, so its continuation never hangs
            let older = kusdtApproval
            kusdtApproval = request
            if let older, older !== request { older.respond(false) }
        }
    }

    /// A kUSDT swap through Trestly's pool, into Buy/Sell History (owner, 2026-11-27). Amounts as
    /// people type them ("10", "0.26"); "finished" once the network accepted it, "sending" while
    /// it may still land (Refresh Status checks the network, not ChangeNOW).
    func recordKusdtSwap(txid: String, bought: Bool, amountIn: UInt64, amountOut: UInt64,
                         address: String, confirmed: Bool, forAccount: String? = nil,
                         spent: [String] = []) {
        let owner = (forAccount ?? account)?.lowercased()
        guard let owner else { return }
        let kas = KaspaUnit.plain(bought ? amountIn : amountOut)
        let kusdt = TokenAmount.typed(bought ? amountOut : amountIn, token: .kusdt)
        let swap = SwapTransaction(
            id: txid,
            fromTicker: bought ? "kas" : "kusdt", fromNetwork: "kaspa",
            toTicker: bought ? "kusdt" : "kas", toNetwork: "kaspa",
            fromAmount: bought ? kas : kusdt, toAmount: bought ? kusdt : kas,
            payinAddress: address, payoutAddress: address,
            status: confirmed ? "finished" : "sending",
            createdAt: Date(),
            kasSendTxId: txid,
            provider: SwapTransaction.trestly
        )
        // Accounts switched while the trade ran: it goes into the history of the account that
        // made it, never the one now signed in (audit 2026-11-27 L3).
        guard owner == account else {
            var stored = Self.loadStoredHistory(account: owner)
            guard !stored.contains(where: { $0.id == txid }) else { return }
            stored.insert(swap, at: 0)
            Self.storeHistory(stored, account: owner)
            // its coins, so "failed" is only ever proven (audit 2026-12-10-6 MO1)
            if !confirmed { Self.noteTrestlyInputs(spent, txid: txid, owner: owner, history: stored) }
            return
        }
        guard !history.contains(where: { $0.id == txid }) else { return }
        history.insert(swap, at: 0)
        saveHistory()
        if !confirmed { Self.noteTrestlyInputs(spent, txid: txid, owner: owner, history: history) }
    }

    /// Awaitable variant for the detail screen's Refresh button: returns the fresh status on
    /// success (history is updated + published either way) so the UI can give real feedback.
    /// A kUSDT swap asks the network whether its transaction was accepted.
    func refreshSwapStatusAsync(id: String) async -> String? {
        if let swap = history.first(where: { $0.id == id }), swap.isTrestly {
            guard await KachatNamesRegistry.isAccepted(txId: id) else {
                // an hour on and the network doesn't have it, its coins all still there: not sent
                // (audit 2026-12-10-5 L6; 2026-12-10-6 MO1)
                if swap.status.lowercased() == "sending", Date().timeIntervalSince(swap.createdAt) > 3600,
                   await trestlyOutcome(swap) == .notAccepted,
                   let index = history.firstIndex(where: { $0.id == id }), history[index].status.lowercased() == "sending" {
                    history[index].status = "failed"
                    saveHistory()
                    return "failed"
                }
                return history.first(where: { $0.id == id })?.status ?? swap.status
            }
            if let index = history.firstIndex(where: { $0.id == id }) {
                history[index].status = "finished"
                saveHistory()
            }
            return "finished"
        }
        guard let response = try? await ChangeNowAPIClient.shared.getTransactionStatus(id: id),
              let status = response.status else { return nil }
        // only a change is written: each write republished the history and re-saved all of it,
        // every 10 s on the deposit screen (audit 2026-11-27 L18)
        if let index = history.firstIndex(where: { $0.id == id }) {
            var swap = history[index]
            swap.status = status
            // a finished swap keeps what really moved, not the quote (audit 2026-12-01-3 W5)
            if status.lowercased() == "finished" {
                if let from = response.amountFrom?.value, from > 0 { swap.fromAmount = Self.amountText(from) }
                if let to = response.amountTo?.value, to > 0 { swap.toAmount = Self.amountText(to) }
            }
            if swap != history[index] {
                history[index] = swap
                saveHistory()
            }
        }
        return status
    }

    /// A ChangeNOW amount as the history stores it: plain digits, no grouping or exponent.
    private static func amountText(_ value: Double) -> String {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.numberStyle = .decimal
        f.usesGroupingSeparator = false
        f.maximumFractionDigits = 8
        f.minimumFractionDigits = 0
        return f.string(from: NSNumber(value: value)) ?? String(value)
    }

    /// A deposit's fee was raised (`SlowSends`), from its screen or its banner: the swap names the try that counts.
    func sendReplaced(old: String, new: String) {
        guard let index = history.firstIndex(where: { $0.kasSendTxId?.lowercased() == old.lowercased() }) else { return }
        history[index].kasSendTxId = new.lowercased()
        saveHistory()
    }

    /// K sent the deposit for this swap ("Send KAS from K"): kept on the swap, so the screen stops
    /// offering a second payment (audit 2026-11-27 M1).
    func recordDepositSent(swapId: String, txId: String) {
        guard let index = history.firstIndex(where: { $0.id == swapId }) else { return }
        history[index].kasSendTxId = txId
        saveHistory()
        if unconfirmedDeposits[swapId] != nil {
            unconfirmedDeposits[swapId] = nil
            saveUnconfirmedDeposits()
        }
    }

    // MARK: Deposits whose outcome is unknown (audit 2026-12-10-5 L6)

    /// A deposit K sent that got no answer: recorded as sent (so it's never paid twice at a tap),
    /// but shown "Not confirmed" until the network or ChangeNOW says it arrived. The send is
    /// offered again only once a node still lists every coin it spent as unspent: a deposit that
    /// landed but the REST API hasn't listed yet looks "not accepted" there (audit 2026-12-10-6 MO1).
    struct UnconfirmedDeposit: Codable, Equatable {
        let txId: String
        let sentAt: Date
        /// The coins the deposit spent ("txid:index"), read from a node's mempool copy of it, and
        /// the address they're on. Nil (entries saved before MO1, or a copy never seen): the send
        /// is never offered again by itself.
        var spent: [String]? = nil
        var address: String? = nil
    }
    @Published private(set) var unconfirmedDeposits: [String: UnconfirmedDeposit] = [:]

    func recordDepositOutcomeUnknown(swapId: String, txId: String) {
        guard let index = history.firstIndex(where: { $0.id == swapId }) else { return }
        history[index].kasSendTxId = txId
        saveHistory()
        unconfirmedDeposits[swapId] = UnconfirmedDeposit(txId: txId, sentAt: Date(),
                                                         address: sellSourceBySwapId[swapId]?.address)
        saveUnconfirmedDeposits()
        // its inputs, while a node still holds it (audit 2026-12-10-6 MO1)
        Task { @MainActor [weak self] in await self?.captureDepositInputs(swapId: swapId) }
    }

    /// Reads the deposit's inputs from a node's mempool copy, once, while one still holds it.
    private func captureDepositInputs(swapId: String) async {
        guard let entry = unconfirmedDeposits[swapId], entry.spent == nil, let startedOn = account else { return }
        guard let copy = await NodePoolService.shared.getMempoolEntry(txId: entry.txId), !copy.inputs.isEmpty else { return }
        guard account == startedOn, var current = unconfirmedDeposits[swapId], current.txId == entry.txId,
              current.spent == nil else { return }
        current.spent = copy.inputs.map { "\($0.txId.lowercased()):\($0.index)" }
        unconfirmedDeposits[swapId] = current
        saveUnconfirmedDeposits()
    }

    /// How long a deposit with no answer waits before "not accepted" may count: long enough that a
    /// transaction still on its way would have shown.
    private static let unconfirmedDepositGrace: TimeInterval = 10 * 60

    /// Checks a "Not confirmed" deposit, from the deposit screen's status loop: accepted (or seen by
    /// ChangeNOW) clears the mark; known not accepted after the grace period, with every coin it
    /// spent still unspent on a node, offers the send again.
    func checkUnconfirmedDeposit(swapId: String) async {
        guard let first = unconfirmedDeposits[swapId], let startedOn = account else { return }
        if let swap = history.first(where: { $0.id == swapId }),
           !["new", "waiting"].contains(swap.status.lowercased()) {
            clearUnconfirmedDeposit(swapId, txId: first.txId, account: startedOn)
            return
        }
        if first.spent == nil { await captureDepositInputs(swapId: swapId) }
        guard account == startedOn, let entry = unconfirmedDeposits[swapId], entry.txId == first.txId else { return }
        let outcome = await Self.provenOutcome(txId: entry.txId, spent: entry.spent, address: entry.address)
        guard account == startedOn, unconfirmedDeposits[swapId] == entry else { return }
        switch outcome {
        case .accepted:
            clearUnconfirmedDeposit(swapId, txId: entry.txId, account: startedOn)
        case .notAccepted where Date().timeIntervalSince(entry.sentAt) >= Self.unconfirmedDepositGrace:
            // known not to have landed (its coins are all still there): the send is offered again
            if let index = history.firstIndex(where: { $0.id == swapId }), history[index].kasSendTxId == entry.txId,
               ["new", "waiting"].contains(history[index].status.lowercased()) {
                history[index].kasSendTxId = nil
                saveHistory()
            }
            unconfirmedDeposits[swapId] = nil
            saveUnconfirmedDeposits()
        default:
            break
        }
    }

    private func clearUnconfirmedDeposit(_ swapId: String, txId: String, account startedOn: String) {
        guard account == startedOn, unconfirmedDeposits[swapId]?.txId == txId else { return }
        unconfirmedDeposits[swapId] = nil
        saveUnconfirmedDeposits()
    }

    private static func unconfirmedDepositsKey(account: String) -> String {
        "kachat_swap_unconfirmed_deposits_\(account)"
    }

    private static func loadUnconfirmedDeposits(account: String?) -> [String: UnconfirmedDeposit] {
        guard let account, let data = UserDefaults.standard.data(forKey: unconfirmedDepositsKey(account: account)),
              let decoded = try? JSONDecoder().decode([String: UnconfirmedDeposit].self, from: data) else { return [:] }
        return decoded
    }

    private func saveUnconfirmedDeposits() {
        guard let account else { return }
        let key = Self.unconfirmedDepositsKey(account: account)
        let ids = Set(history.map(\.id))
        let kept = unconfirmedDeposits.filter { ids.contains($0.key) }
        if kept.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(kept) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// What the network says of a transaction: accepted, known not accepted (the REST API doesn't
    /// have it or says not accepted, and no node's mempool holds it), or unknown (no answer).
    /// "Not accepted" here alone never decides a resend: see `provenOutcome`.
    enum TransactionOutcome { case accepted, notAccepted, unknown }

    static func transactionOutcome(txId: String) async -> TransactionOutcome {
        let base = AppSettings.load().kaspaRestAPIURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "\(base.hasSuffix("/") ? String(base.dropLast()) : base)/transactions/\(txId)?inputs=false&outputs=false&resolve_previous_outpoints=no"),
              let (data, response) = try? await URLSession.shared.data(from: url),
              let http = response as? HTTPURLResponse else { return .unknown }
        switch http.statusCode {
        case 200:
            guard let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .unknown }
            if (answer["is_accepted"] as? Bool) == true { return .accepted }
        case 404:
            break
        default:
            return .unknown
        }
        // not accepted per the REST API: only "not accepted" if no node still holds it
        if await NodePoolService.shared.getMempoolEntry(txId: txId) != nil { return .unknown }
        return .notAccepted
    }

    /// `transactionOutcome`, where "not accepted" also needs a node (never the REST API alone) to
    /// list every coin the transaction spent as still unspent: a transaction that landed spent them
    /// all. Unknown coins or a REST-only read stay unknown (audit 2026-12-10-6 MO1).
    static func provenOutcome(txId: String, spent: [String]?, address: String?) async -> TransactionOutcome {
        let outcome = await transactionOutcome(txId: txId)
        guard outcome == .notAccepted else { return outcome }
        guard let spent, !spent.isEmpty, let address, !address.isEmpty else { return .unknown }
        return await nodeListsUnspent(spent, at: address) == true ? .notAccepted : .unknown
    }

    /// Whether a node lists every one of `outpoints` ("txid:index") at `address` as unspent. Nil
    /// when only the REST API answered or nothing did.
    static func nodeListsUnspent(_ outpoints: [String], at address: String) async -> Bool? {
        guard !outpoints.isEmpty,
              let read = try? await NodePoolService.shared.getUtxosByAddressesSourced([address]),
              !read.fromRest else { return nil }
        let listed = Set(read.utxos.map { "\($0.outpoint.transactionId.lowercased()):\($0.outpoint.index)" })
        return outpoints.allSatisfy { listed.contains($0.lowercased()) }
    }

    // MARK: kUSDT trades still "Sending" (audit 2026-12-10-6 MO1)

    /// The coins a kUSDT trade spent ("txid:index"), kept while it's "Sending", so it's only marked
    /// failed when a node still lists them all unspent. By trade txid.
    private static func trestlyInputsKey(account: String) -> String {
        "kachat_swap_trestly_inputs_\(account)"
    }

    private static func loadTrestlyInputs(account: String) -> [String: [String]] {
        guard let data = UserDefaults.standard.data(forKey: trestlyInputsKey(account: account)),
              let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [:] }
        return decoded
    }

    private static func storeTrestlyInputs(_ inputs: [String: [String]], account: String) {
        let key = trestlyInputsKey(account: account)
        if inputs.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(inputs) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// Notes a "Sending" trade's inputs for `owner`, keeping only trades still "Sending" there.
    private static func noteTrestlyInputs(_ spent: [String], txid: String, owner: String, history: [SwapTransaction]) {
        let sending = Set(history.filter { $0.isTrestly && $0.status.lowercased() == "sending" }.map(\.id))
        var inputs = loadTrestlyInputs(account: owner).filter { sending.contains($0.key) }
        if !spent.isEmpty, sending.contains(txid) { inputs[txid] = spent.map { $0.lowercased() } }
        storeTrestlyInputs(inputs, account: owner)
    }

    /// A kUSDT trade's outcome, "not accepted" only when proven by its coins. Its inputs include the pool's and the
    /// token's covenant coins, which are never at the trading address, so `provenOutcome`'s "every coin listed there"
    /// was never true and a failed trade stayed "Sending" forever (audit 2026-12-17-2). Only the address's own coins
    /// can be checked: a trade that landed spent every input, so one of them a node (never the REST API alone) still
    /// lists unspent at the address proves it didn't. Nothing listed, or no node answer, stays unknown.
    private func trestlyOutcome(_ swap: SwapTransaction) async -> TransactionOutcome {
        guard let account else { return .unknown }
        let outcome = await Self.transactionOutcome(txId: swap.id)
        guard outcome == .notAccepted else { return outcome }
        let address = swap.payinAddress
        guard let spent = Self.loadTrestlyInputs(account: account)[swap.id], !spent.isEmpty, !address.isEmpty,
              let read = try? await NodePoolService.shared.getUtxosByAddressesSourced([address]),
              !read.fromRest else { return .unknown }
        let listed = Set(read.utxos.map { "\($0.outpoint.transactionId.lowercased()):\($0.outpoint.index)" })
        guard spent.contains(where: { listed.contains($0.lowercased()) }) else {
            trestlyUnspentSince[swap.id] = nil
            return .unknown
        }
        // a trade still waiting in a mempool looks the same: said on two looks ten minutes apart (audit 2026-12-17-2)
        guard let first = trestlyUnspentSince[swap.id] else { trestlyUnspentSince[swap.id] = Date(); return .unknown }
        return Date().timeIntervalSince(first) >= 600 ? .notAccepted : .unknown
    }
    private static var trestlyUnspentSinceStore: [String: Date] = [:]
    private var trestlyUnspentSince: [String: Date] {
        get { Self.trestlyUnspentSinceStore }
        set { Self.trestlyUnspentSinceStore = newValue }
    }

    /// A kUSDT swap still "Sending" an hour on whose transaction the network doesn't have: marked
    /// failed, never "Sending" forever (audit 2026-12-10-5 L6), but only once a node still lists
    /// every coin it spent; a trade with no coins noted stays "Sending" (audit 2026-12-10-6 MO1).
    /// Run when Buy/Sell History shows.
    func checkStuckTrestlySwaps() async {
        guard let startedOn = account else { return }
        let stuck = history.filter {
            $0.isTrestly && $0.status.lowercased() == "sending" && Date().timeIntervalSince($0.createdAt) > 3600
        }
        for swap in stuck.prefix(5) {
            let outcome = await trestlyOutcome(swap)
            guard account == startedOn, let index = history.firstIndex(where: { $0.id == swap.id }),
                  history[index].status.lowercased() == "sending" else { continue }
            switch outcome {
            case .accepted: history[index].status = "finished"
            case .notAccepted: history[index].status = "failed"
            case .unknown: continue
            }
            saveHistory()
        }
    }

    /// A ChangeNOW status after which nothing more happens.
    static func isEndStatus(_ status: String) -> Bool {
        ["finished", "failed", "refunded", "expired"].contains(status.lowercased())
    }

    func deleteSwap(id: String) {
        history.removeAll { $0.id == id }
        saveHistory()
    }

    // MARK: - Add to Portfolio

    struct PortfolioPrefill {
        let type: PortfolioTransactionType
        let amountKas: Double
        let fiatValue: Double
        /// The currency `fiatValue` is in: US dollars for a dollar stablecoin, nil when the other
        /// coin isn't money (BTC, ETH...), whose amount is no price at all: the entry is then
        /// added unpriced and Portfolio's backfill prices it by date (audit 2026-11-29).
        let currency: AppCurrency?
        let timestamp: Date
        let notes: String
    }

    /// Tickers whose amount is a US dollar figure: kUSDT and ChangeNOW's USDT / USDC on any network.
    private static func isDollarTicker(_ ticker: String) -> Bool {
        let t = ticker.lowercased()
        return t == "kusdt" || t == "dai" || t.hasPrefix("usdt") || t.hasPrefix("usdc")
    }

    /// What a finished swap adds to the Portfolio ledger, the starting values of Add to
    /// Portfolio's details step (`portfolioCandidate`).
    func portfolioPrefill(for swap: SwapTransaction) -> PortfolioPrefill? {
        let isKasReceived = swap.toTicker == "kas"
        guard let amountKas = Double(isKasReceived ? swap.toAmount : swap.fromAmount),
              let otherAmount = Double(isKasReceived ? swap.fromAmount : swap.toAmount) else {
            return nil
        }
        let isDollar = Self.isDollarTicker(isKasReceived ? swap.fromTicker : swap.toTicker)
        return PortfolioPrefill(
            type: isKasReceived ? .buy : .sell,
            amountKas: amountKas,
            fiatValue: isDollar ? otherAmount : 0,
            currency: isDollar ? .usDollar : nil,
            timestamp: swap.createdAt,
            notes: swap.isTrestly ? "kUSDT swap (Trestly) \(swap.id)" : "ChangeNOW swap \(swap.id)"
        )
    }

    /// The swap as Add to Portfolio's two steps take it (owner, 2026-12-01): which portfolio, then
    /// the details to check over, as a transaction from an address's history.
    func portfolioCandidate(for swap: SwapTransaction) -> PortfolioCandidateTransaction? {
        guard let prefill = portfolioPrefill(for: swap), prefill.amountKas > 0 else { return nil }
        let isKasReceived = swap.toTicker == "kas"
        // Your own address on the Kaspa side: where bought Kaspa landed, or (Trestly) the address
        // that traded. A ChangeNOW sale's pay-in address is ChangeNOW's, so none.
        let address = isKasReceived ? swap.payoutAddress : (swap.isTrestly ? swap.payinAddress : "")
        return PortfolioCandidateTransaction(
            swapId: swap.id,
            shownId: swap.id,
            address: address,
            amountKas: prefill.amountKas,
            type: prefill.type,
            timestamp: prefill.timestamp,
            pricePerKas: prefill.currency == nil ? nil : prefill.fiatValue / prefill.amountKas,
            priceCurrency: prefill.currency,
            notes: prefill.notes,
            otherKeys: Self.kaspaTxIds(of: swap)
        )
    }

    /// The swap's own Kaspa transactions, under which it may also be in a portfolio (added from
    /// that address's history, as a plain transaction): a Trestly trade's id is its Kaspa txid,
    /// and a ChangeNOW sale K paid has its deposit's (audit 2026-12-01-2 M11).
    static func kaspaTxIds(of swap: SwapTransaction) -> [String] {
        var ids: [String] = []
        if swap.isTrestly { ids.append(swap.id) }
        if let sent = swap.kasSendTxId, !sent.isEmpty, !ids.contains(sent) { ids.append(sent) }
        return ids
    }

    /// Whether a portfolio holds this swap: under its swap key (`changenow:<id>`) or one of its
    /// Kaspa transactions (M11).
    static func isInPortfolio(_ swap: SwapTransaction, keys: Set<String>) -> Bool {
        keys.contains(PortfolioViewModel.swapSourceTxId(swap.id)) || kaspaTxIds(of: swap).contains { keys.contains($0) }
    }

    /// The other keys a Kaspa transaction may be in a portfolio under: the swap it was part of,
    /// added from Buy/Sell History (a Trestly trade with this txid, or a ChangeNOW sale whose
    /// deposit K paid with it) (M11). Read from the signed-in account's saved history.
    static func portfolioKeys(forKaspaTxId txId: String) -> [String] {
        guard !txId.isEmpty else { return [] }
        var keys = [PortfolioViewModel.swapSourceTxId(txId)]
        for swap in decodedStoredHistory(account: currentAccount)
        where swap.id != txId && swap.kasSendTxId == txId {
            keys.append(PortfolioViewModel.swapSourceTxId(swap.id))
        }
        return keys
    }

    /// The Kaspa transactions of the signed-in account's swaps that `keys` (one portfolio's
    /// `sourceTxId`s) already hold as a swap, added from Buy/Sell History: Import Address leaves
    /// these out, so a swap isn't counted twice (audit 2026-12-01-3 W2). The reverse of
    /// `portfolioKeys(forKaspaTxId:)`, worked out once for a whole import.
    static func kaspaTxIdsHeldAsSwaps(keys: Set<String>) -> Set<String> {
        guard !keys.isEmpty else { return [] }
        var ids = Set<String>()
        for swap in decodedStoredHistory(account: currentAccount) where isInPortfolio(swap, keys: keys) {
            ids.formUnion(kaspaTxIds(of: swap))
        }
        return ids
    }

    /// The swaps some portfolio of this account holds right now, as `swapSourceTxId` keys, read
    /// from the saved ledger (not `PortfolioViewModel`, whose start fetches prices). Buy/Sell
    /// History's Add to Portfolio turns back on once its entry is deleted (owner, 2026-12-01).
    static func swapKeysInPortfolios() -> Set<String> {
        guard let address = WalletManager.shared.currentWallet?.publicAddress
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !address.isEmpty,
              let defaultPortfolioId = PortfolioManager.shared.portfolios.first?.id else { return [] }
        // the store's in-memory copy, its set worked out once per change (audit 2026-12-10 M12)
        return PortfolioLedgerStore.sourceTxIds(walletAddress: address, defaultPortfolioId: defaultPortfolioId)
    }

    /// Moves on every Add to Portfolio of a swap: the screens showing "Added to Portfolio" read
    /// the ledger again (M11).
    @Published private(set) var portfolioRevision = 0

    /// Ticks the history entry once Add to Portfolio saved it.
    func markAddedToPortfolio(swapId: String) {
        portfolioRevision += 1
        guard let index = history.firstIndex(where: { $0.id == swapId }) else { return }
        history[index].addedToPortfolio = true
        saveHistory()
    }


    // MARK: - Agreements

    /// Swap opens only once both third-party agreements are accepted (`SwapAgreementsView`):
    /// ChangeNOW for coins on other networks, Trestly for kUSDT. Kept per account (its chatting
    /// address) on this device; a new version of the text (`agreementsVersion`) asks again.
    nonisolated static let agreementsVersion = 1

    private static func agreementsStorageKey(version: Int = SwapService.agreementsVersion, account: String) -> String {
        "kachat_swap_agreements_v\(version)_\(account)"
    }

    private static var agreementsKey: String? {
        currentAccount.map { agreementsStorageKey(account: $0) }
    }

    /// Each provider's agreement on its own (owner, 2026-12-15): only the ones offered in this App Store country are
    /// asked for (`ExchangeAvailability`). The key above, from before, means both were accepted.
    enum AgreementProvider: String, CaseIterable {
        case changeNow = "changenow"
        case trestly
    }

    private static func agreementKey(_ provider: AgreementProvider, version: Int = SwapService.agreementsVersion, account: String) -> String {
        "kachat_swap_agreements_v\(version)_\(provider.rawValue)_\(account)"
    }

    func agreementAccepted(_ provider: AgreementProvider) -> Bool {
        guard let account = Self.currentAccount, let both = Self.agreementsKey else { return false }
        return UserDefaults.standard.bool(forKey: both)
            || UserDefaults.standard.bool(forKey: Self.agreementKey(provider, account: account))
    }

    func acceptAgreements(_ providers: [AgreementProvider]) {
        guard let account = Self.currentAccount else { return }
        for provider in providers {
            UserDefaults.standard.set(true, forKey: Self.agreementKey(provider, account: account))
        }
        objectWillChange.send()
    }

    // MARK: - History persistence

    /// Kept per account (its lowercased chatting address) since 2026-11-24 (audit #5); before,
    /// one list for every account on the phone.
    private static let legacyHistoryKey = "kachat_swap_history"

    private static func historyKey(account: String) -> String {
        "kachat_swap_history_\(account)"
    }

    #if DEBUG
    /// Debug builds launched with `KACHAT_FAKE_KUSDT_SWAP=1`: a sample kUSDT swap shown in Buy/Sell
    /// History (never saved), to check its row and detail without spending. Never in a release.
    private static func debugKusdtSwap(account: String?) -> SwapTransaction? {
        guard ProcessInfo.processInfo.environment["KACHAT_FAKE_KUSDT_SWAP"] == "1",
              let account else { return nil }
        return SwapTransaction(id: String(repeating: "ab", count: 32), fromTicker: "kas", fromNetwork: "kaspa",
                               toTicker: "kusdt", toNetwork: "kaspa", fromAmount: "100", toAmount: "2.61",
                               payinAddress: account, payoutAddress: account, status: "finished",
                               createdAt: Date(), kasSendTxId: nil, provider: SwapTransaction.trestly)
    }
    #endif

    private static func loadHistory(account: String?) -> [SwapTransaction] {
        #if DEBUG
        if let fake = debugKusdtSwap(account: account) { return [fake] + loadStoredHistory(account: account) }
        #endif
        return loadStoredHistory(account: account)
    }

    private static func loadStoredHistory(account: String?) -> [SwapTransaction] {
        guard let account else { return [] }
        let defaults = UserDefaults.standard
        // The one list from before goes, once, to the account open when Swap first loads: an
        // exchange still waiting for its deposit must not lose its address.
        if let legacy = defaults.data(forKey: legacyHistoryKey) {
            if defaults.data(forKey: historyKey(account: account)) == nil {
                defaults.set(legacy, forKey: historyKey(account: account))
            }
            defaults.removeObject(forKey: legacyHistoryKey)
        }
        return decodedStoredHistory(account: account).sorted { $0.createdAt > $1.createdAt }
    }

    /// The account's saved list as it is, with no legacy migration (that's the service's start).
    /// Entry by entry: one swap this build can't read no longer empties the list (audit 2026-12-10-3 M1).
    private static func decodedStoredHistory(account: String?) -> [SwapTransaction] {
        guard let account else { return [] }
        return SavedList.load(SwapTransaction.self, key: historyKey(account: account))?.items ?? []
    }

    /// The count older builds kept beside the list and read for the Wallet card: written again on
    /// every save so a downgrade shows the right number (audit 2026-12-10-5 L2), removed with the account.
    private static func historyCountKey(account: String) -> String {
        "kachat_swap_history_count_\(account)"
    }

    /// An account's list saved. Entries saved before that this build can't read are written back as they were, read
    /// again from what's saved so no caller has to carry them (audit 2026-12-10-3 M1).
    private static func storeHistory(_ list: [SwapTransaction], account: String) {
        let key = historyKey(account: account)
        let unreadable = SavedList.load(SwapTransaction.self, key: key)?.unreadable ?? []
        if SavedList.save(list, keeping: unreadable, key: key) {
            UserDefaults.standard.set(list.count + unreadable.count, forKey: historyCountKey(account: account))
        }
    }

    private func saveHistory() {
        history.sort { $0.createdAt > $1.createdAt }
        var stored = history
        #if DEBUG
        // the sample kUSDT swap (`debugKusdtSwap`) is shown, never saved
        if let fake = Self.debugKusdtSwap(account: account) { stored.removeAll { $0.id == fake.id } }
        #endif
        guard let account else { return }
        Self.storeHistory(stored, account: account)
    }

    /// An exchange created for an account that is no longer the open one: into its stored list.
    private static func appendToStoredHistory(_ transaction: SwapTransaction, account: String?) {
        guard let account else { return }
        var list = loadStoredHistory(account: account)
        list.insert(transaction, at: 0)
        list.sort { $0.createdAt > $1.createdAt }
        storeHistory(list, account: account)
    }

    /// A sale's From address as saved (audit 2026-12-10-4 L5).
    private struct StoredSaleSource: Codable {
        let label: String
        let address: String
        let spendingIndex: Int?
    }

    private static func saleSourcesKey(account: String) -> String {
        "kachat_swap_sale_sources_\(account)"
    }

    private static func storeSaleSources(_ sources: [String: TrestlyTarget], account: String) {
        let stored = sources.mapValues { StoredSaleSource(label: $0.label, address: $0.address, spendingIndex: $0.spendingIndex) }
        if stored.isEmpty {
            UserDefaults.standard.removeObject(forKey: saleSourcesKey(account: account))
        } else if let data = try? JSONEncoder().encode(stored) {
            UserDefaults.standard.set(data, forKey: saleSourcesKey(account: account))
        }
    }

    /// The open account's saved sale sources, only for swaps still in its history.
    private func restoreSaleSources() {
        restoringSaleSources = true
        defer { restoringSaleSources = false }
        guard let account,
              let data = UserDefaults.standard.data(forKey: Self.saleSourcesKey(account: account)),
              let stored = try? JSONDecoder().decode([String: StoredSaleSource].self, from: data) else {
            sellSourceBySwapId = [:]
            return
        }
        let ids = Set(history.map(\.id))
        var sources: [String: TrestlyTarget] = [:]
        for (id, source) in stored where ids.contains(id) {
            sources[id] = TrestlyTarget(label: source.label, address: source.address, spendingIndex: source.spendingIndex)
        }
        sellSourceBySwapId = sources
    }

    /// The account is being removed (`WalletManager.removeLocalData`): its swap history and its
    /// accepted agreements, every version (audit 2026-11-24 #5).
    static func removeAllData(forWalletAddress address: String) {
        let account = address.lowercased()
        UserDefaults.standard.removeObject(forKey: saleSourcesKey(account: account))
        UserDefaults.standard.removeObject(forKey: historyKey(account: account))
        UserDefaults.standard.removeObject(forKey: historyKey(account: account) + "_unreadable")
        UserDefaults.standard.removeObject(forKey: historyCountKey(account: account))
        UserDefaults.standard.removeObject(forKey: unconfirmedDepositsKey(account: account))
        UserDefaults.standard.removeObject(forKey: trestlyInputsKey(account: account))
        for version in 1...agreementsVersion {
            UserDefaults.standard.removeObject(forKey: agreementsStorageKey(version: version, account: account))
            for provider in AgreementProvider.allCases {
                UserDefaults.standard.removeObject(forKey: agreementKey(provider, version: version, account: account))
            }
        }
    }
}
