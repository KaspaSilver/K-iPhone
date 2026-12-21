import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins

/// Swap, from the Wallet tab's Swap button (back 2026-11-23): KAS for kUSDT through Trestly's pool
/// on Kaspa, KAS for coins on other networks through ChangeNOW (see SwapService). Opens on the two
/// third-party agreements (`SwapAgreementsView`) until both are accepted.
///
/// Buy and sell, step by step (owner, 2026-11-26: buy / sell words, not "swap"): the Wallet's Buy
/// button (`BuyKaspaSheet` on mainnet: crypto or debit card) asks what to pay with, its Sell button
/// what to get (`SwapCoinChoiceList`), then the order itself with an amount on either
/// side. A ChangeNOW order then shows its deposit (`SwapDepositScreen`: what to send, the QR and
/// address, waiting for payment, the transaction ID) until it finishes (`SwapCompleteScreen`, with
/// Add to Portfolio). A kUSDT order ends on a sent screen once Trestly's trade goes out.
struct SwapView: View {
    /// Where it opens: buying Kaspa (what to pay with), selling it (what to get), the history, or
    /// straight on the order (the debit card's kUSDT for KAS, set up before).
    /// `buyKusdt`: the Buy sheet's Buy kUSDT (owner, 2026-11-28), the same as Sell then kUSDT.
    /// `swapKusdt` / `swapOther`: the Wallet's Swap (owner, 2026-12-01), once its sheet asked
    /// kUSDT or Other Cryptos.
    enum Start: String, Identifiable { case buy, swapKusdt, swapOther, history, form; var id: String { rawValue } }
    var start: Start = .form
    /// Opened to fund the chatting address: bought Kaspa is set to land there to start with.
    var buyToChatting = false
    /// Never swiped away, even on its first screen: Swap opened partway through another flow
    /// (Buy Kaspa with Debit Card's Swap to Kaspa).
    var lockDismiss = false

    init(start: Start = .form, buyToChatting: Bool = false, lockDismiss: Bool = false) {
        self.start = start
        self.buyToChatting = buyToChatting
        self.lockDismiss = lockDismiss
        _swapMode = State(initialValue: start == .swapKusdt ? .kusdt : start == .swapOther ? .other : nil)
    }

    /// The screens after the first.
    enum Step: Hashable {
        /// Buying Kaspa: where it lands, before the amounts.
        case destination
        /// Buy kUSDT's address step, paying with Kaspa (owner, 2026-11-29).
        case buyKusdtFirst
        /// Buy kUSDT: pay with Kaspa or a debit card (owner, 2026-11-29).
        case buyKusdtHow
        case form
        case deposit(String)
        case complete(String)
        case kusdtDone(String)
    }
    @State private var path: [Step] = []
    /// Which Swap this is (owner, 2026-12-01): kUSDT through Trestly on one address, or another
    /// coin through ChangeNOW with a coin on either side. nil: the Buy Kaspa with Crypto flow.
    enum SwapMode { case kusdt, other }
    @State private var swapMode: SwapMode?
    /// Other Cryptos: the side whose coin is being picked.
    enum CoinSide: String, Identifiable { case pay, get; var id: String { rawValue } }
    @State private var coinPickerSide: CoinSide?
    /// Other Cryptos selling Kaspa: the From row's chooser is up.
    @State private var choosingSaleSource = false

    @ObservedObject private var swapService = SwapService.shared
    @EnvironmentObject private var walletManager: WalletManager
    @Environment(\.dismiss) private var dismiss

    @State private var selectedSwap: SwapTransaction?
    /// Add to Portfolio's sheet for a swap (`AddToPortfolioSheet`).
    @State private var portfolioCandidate: PortfolioCandidateTransaction?
    /// The address picked for an earlier swap is cleared once, as this one opens.
    @State private var pickResetDone = false
    /// Buy Kaspa with Crypto with one coin to pay with: its pair set once.
    @State private var singleCoinPrepared = false

    @State private var pendingPortfolioSwapId: String?
    /// Buy/Sell History's Select (owner, 2026-12-01): no trash per row; Select picks swaps (or
    /// all) and deletes them together.
    @State private var selectingHistory = false
    @State private var selectedSwapIds: Set<String> = []
    @State private var confirmDeleteSelected = false
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    /// Buy kUSDT > Pay with Debit Card: the card purchase, kUSDT only.
    @State private var kusdtCardBuy: BuyKaspaOpen?
    @FocusState private var focusedField: FocusField?

    private enum FocusField: Hashable {
        case amount
        case receiveAmount
        case payoutAddress
        case payoutExtraId
    }

    var body: some View {
        // the history is only a list: no agreement needed to read it
        let missing = neededAgreements.filter { !swapService.agreementAccepted($0) }
        if missing.isEmpty {
            swapScreen
        } else {
            SwapAgreementsView(providers: missing, onCancel: { dismiss() }, onAccept: { swapService.acceptAgreements(missing) })
        }
    }

    /// The providers this Swap can use here (owner, 2026-12-15): Trestly for kUSDT, ChangeNOW for other coins, each only
    /// where offered in this App Store country. The history needs none.
    private var neededAgreements: [SwapService.AgreementProvider] {
        let coins = SwapCoinChoiceList.everyCoin(includingKaspa: false)
        let pool = coins.contains(.kusdt)
        let changeNow = coins.contains { $0 != .kusdt }
        switch start {
        case .history: return []
        case .swapKusdt, .form: return pool ? [.trestly] : []
        case .swapOther: return changeNow ? [.changeNow] : []
        case .buy: return (changeNow ? [.changeNow] : []) + (pool ? [.trestly] : [])
        }
    }

    private var swapScreen: some View {
        NavigationStack(path: $path) {
            rootScreen
            .toolbar {
                // Done at the top right on every first screen (owner, 2026-12-01); Buy/Sell
                // History's Select at the top left
                if start == .history {
                    ToolbarItem(placement: .navigationBarLeading) {
                        if !swapService.history.isEmpty {
                            Button(selectingHistory ? "Cancel" : "Select") {
                                selectingHistory.toggle()
                                selectedSwapIds = []
                            }
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .navigationDestination(for: Step.self) { step in
                stepScreen(step)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("Done") { dismiss() }
                        }
                    }
            }
            .fullScreenCover(item: $kusdtCardBuy) { open in
                BuyKaspaView(resume: open.resume, kusdtOnly: true)
            }
            // A new Buy, Sell or Buy kUSDT starts with nothing picked (audit 2026-11-29 N2): an
            // earlier flow's pick (even a quantum or Chatting one) was ticked on Sell's first step
            // and kept on Buy's. Before the steps' own `.task` picks a default. Not `.form`: the
            // debit card's kUSDT sale is set up (`prepareKusdtSell`) before it opens.
            .onAppear {
                guard !pickResetDone else { return }
                pickResetDone = true
                switch start {
                case .buy: swapService.resetPickedAddress()
                case .swapKusdt:
                    // the address first, then Kaspa for kUSDT on it (flip for the other way)
                    preparePair(from: .kas, to: .kusdt)
                    swapService.resetPickedAddress()
                case .swapOther:
                    // a coin on either side, Kaspa bought to start with
                    let first = SwapCoinChoiceList.everyCoin(includingKaspa: false).first { $0 != .kusdt } ?? swapService.otherCoin
                    preparePair(from: first, to: .kas)
                    swapService.resetPickedAddress()
                case .history, .form: break
                }
            }
            // a kUSDT swap that went through: its own screen, from the swap itself
            .onChange(of: swapService.notice) { notice in
                guard let notice else { return }
                swapService.notice = nil
                if path.last == .form || (path.isEmpty && start == .form) {
                    path.append(.kusdtDone(notice))
                } else {
                    showToast(notice)
                }
            }
            // Other Cryptos: a coin for one side (Kaspa or any ChangeNOW coin; kUSDT is its own Swap)
            .sheet(item: $coinPickerSide) { side in
                NavigationStack {
                    SwapCoinChoiceList(
                        question: AppLocalization.string(side == .pay ? "What do you want to pay with?" : "What do you want to get?"),
                        coins: SwapCoinChoiceList.everyCoin(includingKaspa: true).filter { $0 != .kusdt }
                    ) { coin in
                        pickCoin(coin, for: side)
                        coinPickerSide = nil
                    }
                    .navigationTitle("Choose a Coin")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { coinPickerSide = nil }
                        }
                    }
                }
            }
            .sheet(isPresented: $choosingSaleSource) {
                SwapSaleSourceSheet { target in
                    swapService.setSaleSource(target)
                    choosingSaleSource = false
                }
            }
            .sheet(item: $swapService.kusdtApproval) { request in
                TrestlyApprovalSheet(request: request) { approved in
                    swapService.kusdtApproval = nil
                    request.respond(approved)
                }
                .onDisappear { request.respond(false) }
            }
            // a ChangeNOW exchange made: its deposit screen. A sale's source address is filed by
            // the service with the exchange, as it was when the exchange was asked for (audit
            // 2026-12-01-2 L8). A failure is said on the step that made it (`SwapFailureNote`,
            // M1): a toast on the root screen was under the pushed step.
            .onChange(of: swapService.createSwapState.status) { status in
                if status == .success, let created = swapService.createSwapState.result {
                    path.append(.deposit(created.transaction.id))
                } else if status == .failed {
                    Haptics.error()
                }
            }
            .sheet(item: $selectedSwap) { swap in
                SwapDetailView(swap: swap) {
                    selectedSwap = nil
                    addToPortfolio(swap)
                }
            }
            // The same two steps as Add to Portfolio from an address's history (owner,
            // 2026-12-01): which portfolio, then what's being recorded, to check and change.
            .sheet(item: $portfolioCandidate) { candidate in
                AddToPortfolioSheet(candidate: candidate) { portfolio in
                    if let swapId = pendingPortfolioSwapId { swapService.markAddedToPortfolio(swapId: swapId) }
                    pendingPortfolioSwapId = nil
                    showToast(String(format: AppLocalization.string("Added to %@"), portfolio.name))
                }
            }
        }
        // Buy/Sell History's Delete asks in the app's panel (2026-12-05; an action sheet before),
        // over the whole stack
        .panelQuestion(
            selectedSwapIds.count == 1
                ? AppLocalization.string("Delete this swap?")
                : String(format: AppLocalization.string("Delete %lld Swaps?"), locale: AppLocalization.locale, Int64(selectedSwapIds.count)),
            note: "This only removes it from your local history - it doesn't affect the actual exchange.",
            isPresented: $confirmDeleteSelected,
            choices: [
                .init(title: "Delete", icon: "trash", isDestructive: true) {
                    for id in selectedSwapIds { swapService.deleteSwap(id: id) }
                    selectedSwapIds = []
                    selectingHistory = false
                },
                .init(title: "Cancel", icon: "xmark")
            ]
        )
        // An approved kUSDT trade: "Sending…" over whichever step is showing until the pool
        // answers, then Order Sent (or the order again with the error) (owner, 2026-11-30).
        .overlay {
            if swapService.kusdtExecuting {
                SwapSendingOverlay(summary: swapService.kusdtExecutingSummary)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: swapService.kusdtExecuting)
        // On the stack itself, so it shows over whichever step is up (audit 2026-12-01-2 M1:
        // on the root screen it was under every pushed step)
        .toast(message: toastMessage)
        // Swap really closed (the stack itself went, not its root covered by a pushed step: audit
        // 2026-12-01-2 M2): a kUSDT approval still up or being fetched is declined and a trade
        // still being set up is let go, so a reopened Swap never shows the old Approve sheet or a
        // spinning button. Not when its own full-screen card purchase covers it.
        .onDisappear {
            if kusdtCardBuy == nil { swapService.swapScreenClosed() }
        }
        // No swipe down once past the first step, while an exchange is being made, or while a
        // kUSDT trade waits for its approval or is on its way (audit 2026-12-01-2 M3): Done
        // still closes it.
        .interactiveDismissDisabled(lockDismiss || !path.isEmpty || isBusy
                                    || swapService.kusdtExecuting || swapService.kusdtApproval != nil)
    }

    // MARK: - The steps

    @ViewBuilder
    private var rootScreen: some View {
        switch start {
        case .buy:
            let coins = SwapCoinChoiceList.everyCoin(includingKaspa: false)
            if coins.count == 1, let only = coins.first {
                // one coin to pay with here (by App Store country): no question, straight to where it lands
                SwapDestinationStep { path.append(.form) }
                    .onAppear {
                        guard !singleCoinPrepared else { return }
                        singleCoinPrepared = true
                        preparePair(from: only, to: .kas)
                    }
            } else {
                SwapCoinChoiceList(
                    question: AppLocalization.string("What do you want to pay with?"),
                    coins: coins
                ) { coin in
                    choosePair(from: coin, to: .kas)
                }
                .navigationTitle("Buy Kaspa")
                .navigationBarTitleDisplayMode(.inline)
            }
        case .swapKusdt:
            SwapSellFromStep(title: "Swap", kusdtSwap: true) { path.append(.form) }
        case .swapOther:
            formScreen
        case .history:
            swapHistoryPage
                // a kUSDT swap "Sending" an hour on that never landed is marked failed (audit 2026-12-10-5 L6)
                .task { await swapService.checkStuckTrestlySwaps() }
                .navigationTitle("Buy/Sell History")
                .navigationBarTitleDisplayMode(.inline)
        case .form:
            formScreen
        }
    }

    @ViewBuilder
    private func stepScreen(_ step: Step) -> some View {
        switch step {
        case .destination:
            if swapMode == .other {
                // Other Cryptos into Kaspa: where it lands, then the exchange is made
                SwapDestinationStep(title: "Swap", executes: true) { swapService.executeSwap() }
            } else {
                SwapDestinationStep { path.append(.form) }
            }
        case .buyKusdtFirst:
            buyKusdtWithKaspaStep
        case .buyKusdtHow:
            buyKusdtHowScreen
        case .form:
            formScreen
        case .deposit(let id):
            SwapDepositScreen(swapId: id, onCopied: { showToast($0) }) {
                // finished: the completion takes the deposit's place
                if let last = path.indices.last { path[last] = .complete(id) }
            }
            .navigationBarBackButtonHidden(true)
        case .complete(let id):
            SwapCompleteScreen(swapId: id, onAddToPortfolio: { swap in addToPortfolio(swap) }, onDone: { dismiss() })
                .navigationBarBackButtonHidden(true)
        case .kusdtDone(let message):
            SwapSentScreen(message: message, onDone: { dismiss() })
                .navigationBarBackButtonHidden(true)
        }
    }

    /// The order: Buy Kaspa with a coin or Sell Kaspa for one, an amount on either side.
    private var formScreen: some View {
        let title = swapMode != nil ? AppLocalization.string("Swap")
            : swapService.kasIsSendSide
            ? String(format: AppLocalization.string("Sell Kaspa for %@"), swapService.otherCoin.displayName)
            : String(format: AppLocalization.string("Buy Kaspa with %@"), swapService.otherCoin.displayName)
        return swapFormPage
            .navigationTitle(Text(verbatim: title))
            .navigationBarTitleDisplayMode(.inline)
            // a ChangeNOW quote is asked again on coming back to K and about every minute while
            // the order shows, so it never sits there old; a failed one too (audit 2026-12-10-5 M11)
            // on becoming active: the service asks only while K is active (audit 2026-12-10-6 R7)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                swapService.refreshQuoteIfStale()
            }
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 60_000_000_000)
                    guard !Task.isCancelled else { return }
                    swapService.refreshQuoteIfStale()
                }
            }
            // the coin's whole name, on two lines if it needs them (owner, 2026-11-29: "USDC
            // Coin (Polygon)" was cut to "USDC Co…")
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(verbatim: title)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
    }

    /// The pair picked on the coin screen: Kaspa is always one side (bought or sold), so which side
    /// it's on sets the direction and the other coin is the pair's.
    private func choosePair(from first: SwapCoin, to second: SwapCoin) {
        preparePair(from: first, to: second)
        let kasSends = first == .kas
        // buying Kaspa: where it lands is its own step (owner, 2026-11-26), for kUSDT too; selling
        // it: the address was picked first (owner, 2026-11-28)
        path.append(kasSends ? .form : .destination)
    }

    /// A coin picked for one side of Other Cryptos. Kaspa is always one side: picking it moves it
    /// to that side, and picking another coin there moves Kaspa to the other.
    private func pickCoin(_ coin: SwapCoin, for side: CoinSide) {
        let kasOnPickedSide = (side == .pay) == swapService.kasIsSendSide
        if coin == .kas {
            if !kasOnPickedSide { swapService.flipDirection() }
        } else {
            if kasOnPickedSide { swapService.flipDirection() }
            swapService.setOtherCoin(coin)
        }
    }

    /// The arrows between the two amounts: the other way round.
    private var flipButton: some View {
        Button {
            Haptics.impact(.light)
            focusedField = nil
            swapService.flipDirection()
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.scaled(size: 16, weight: .bold))
                .foregroundColor(.accentColor)
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color(.systemGray5)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Swap Direction"))
    }

    /// The pair set up, without moving on (Buy kUSDT starts on its address step).
    private func preparePair(from first: SwapCoin, to second: SwapCoin) {
        let kasSends = first == .kas
        if swapService.kasIsSendSide != kasSends { swapService.flipDirection() }
        swapService.setOtherCoin(kasSends ? second : first)
        swapService.setAmountText("")
        if !kasSends && buyToChatting { swapService.useChattingToAddress() } else { swapService.useFreshToAddress() }
    }

    /// Add to Portfolio, from the completion screen or a history entry: the portfolio chooser.
    private func addToPortfolio(_ swap: SwapTransaction) {
        guard let candidate = swapService.portfolioCandidate(for: swap) else {
            showToast("Couldn't read this swap's amounts")
            return
        }
        pendingPortfolioSwapId = swap.id
        // After the swap's details sheet has gone: a sheet can't open under one still closing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { portfolioCandidate = candidate }
    }

    // MARK: - Swap form

    private var isBusy: Bool {
        swapService.createSwapState.status == .creating
    }

    private var canSwap: Bool {
        swapService.estimateState.status == .success && !isBusy && !lacksKusdtToPay && hasPayoutAddress
            && (!asksSaleSource || (swapService.hasSaleSource && !swapService.saleIsShort))
    }

    /// Other Cryptos selling Kaspa: From is picked on the order itself (owner, 2026-12-04), so Swap
    /// goes straight on to the exchange.
    private var asksSaleSource: Bool { swapMode == .other && swapService.isCoinSale }

    /// From, under the Kaspa being paid: the address picked, or another wallet. A tap picks.
    private var saleSourceRow: some View {
        Button {
            Haptics.impact(.light)
            focusedField = nil
            choosingSaleSource = true
        } label: {
            HStack(spacing: 12) {
                Text("From")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer(minLength: 8)
                if swapService.saleFromAnotherWallet {
                    Text("Another Wallet")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                } else if let from = swapService.kusdtFrom {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(verbatim: from.label)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        Text(verbatim: "\(from.address.prefix(10))...\(from.address.suffix(6))")
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    Text("Choose an Address")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.accentColor)
                }
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.bold))
                    .foregroundColor(.secondary)
            }
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    /// What From means for this sale: the address can't cover it, or where a refund goes when the
    /// Kaspa comes from outside K.
    @ViewBuilder
    private var saleSourceNote: some View {
        if swapService.saleIsShort, let from = swapService.kusdtFrom {
            Text(verbatim: String(format: AppLocalization.string("The most %@ can send is %@, after the network fee."),
                                  from.label, KaspaUnit.amount(swapService.saleMaxSompi ?? swapService.kusdtFromKasSompi ?? 0)))
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
        } else if swapService.saleFromAnotherWallet {
            Text(accountWord("Swap gives you an address and QR code to pay from your other wallet. If ChangeNOW has to send the Kaspa back, it goes to your Chatting Address."))
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
        }
    }

    /// A sale for another coin needs where that coin goes before anything moves on (audit
    /// 2026-12-01-2 M1: the next step showed an empty "Receive … at" and then failed).
    private var hasPayoutAddress: Bool {
        !needsPayoutAddress || !swapService.payoutAddressText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Buying Kaspa with kUSDT from an address that holds none, once its balance is known: Buy
    /// Kaspa stays off, and Buy kUSDT is offered (owner, 2026-11-29).
    private var lacksKusdtToPay: Bool {
        swapService.isKusdt && !swapService.kasIsSendSide
            && TokenWallet.shared.holdingsKnown && swapService.kusdtFromUnits == 0
    }

    /// Buy kUSDT in place of this purchase; Back returns to what to pay with.
    private func buyKusdtInstead() {
        preparePair(from: .kas, to: .kusdt)
        path = [DebitCardBuy.offersKusdtCard ? .buyKusdtHow : .buyKusdtFirst]
    }

    /// Buy kUSDT with Kaspa: which address pays (and gets the kUSDT), then the order.
    private var buyKusdtWithKaspaStep: some View {
        SwapSellFromStep(title: "Buy kUSDT") { path.append(.form) }
            .onAppear { if !swapService.kasIsSendSide || !swapService.isKusdt { preparePair(from: .kas, to: .kusdt) } }
    }

    /// Buy kUSDT's first question (owner, 2026-11-29): with Kaspa, or with a debit card (which
    /// ends once the kUSDT arrives, no swap to Kaspa: Buy kUSDT is only for kUSDT).
    private var buyKusdtHowScreen: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SendStepQuestion(text: "How do you want to pay for kUSDT?")
                ActionSheetRow(
                    title: "Pay with Kaspa",
                    subtitle: "From one of your addresses. The kUSDT lands on that same address.",
                    systemImage: "bitcoinsign.circle",
                    customIcon: Image("KaspaLogo")
                ) {
                    path.append(.buyKusdtFirst)
                }
                ActionSheetRow(
                    title: "Pay with Debit Card",
                    subtitle: "Pay by card. The kUSDT lands on one of your addresses.",
                    systemImage: "creditcard"
                ) {
                    openKusdtCardBuy()
                }
            }
            .padding(16)
        }
        .navigationTitle("Buy kUSDT")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The card purchase as kUSDT only: an order still on its way (or refunded) opens on its
    /// page; one that's over is cleared and a new one starts.
    private func openKusdtCardBuy() {
        let resume = DebitCardBuy.kusdtOnlyResume()
        // a new order only where one may be started; else only the followed one
        guard resume != nil || DebitCardBuy.canStartNew else { return }
        kusdtCardBuy = BuyKaspaOpen(resume: resume)
    }

    private var noKusdtNote: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(TokenWallet.shared.lastError == nil
                 ? "You don't have any kUSDT. Buy kUSDT first, then use it to buy Kaspa."
                 : "K couldn't check your kUSDT balance. Try again in a moment, or buy kUSDT first.")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Haptics.impact(.light)
                focusedField = nil
                // Swap > kUSDT: the other way round on this address is buying kUSDT
                if swapMode == .kusdt { swapService.flipDirection() } else { buyKusdtInstead() }
            } label: {
                Text("Buy kUSDT")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .foregroundColor(.black)
                    .background(Capsule().fill(Color.accentColor))
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
    }

    private var needsPayoutAddress: Bool {
        swapService.toCoin.ticker != "kas" && !swapService.isKusdt
    }

    private var swapFormPage: some View {
        ScrollView {
            VStack(spacing: 12) {
                // Both cards take input. Type under "You Send" and "You Get" is quoted; type
                // under "You Get" and the reverse quote fills "You Send" with what that costs.
                swapAmountCard(
                    label: "You Pay",
                    coin: swapService.fromCoin,
                    amountText: swapService.amountText,
                    field: .amount,
                    isQuoting: swapService.editedSide == .get && swapService.estimateState.status == .loading,
                    onAmountChange: { swapService.setAmountText($0) },
                    // kUSDT swaps spend what K holds: Max, and the balance beside "You Send"
                    // (owner, 2026-11-24), and so does a sale from one of K's addresses (owner,
                    // 2026-12-04). Any other ChangeNOW coin is paid from elsewhere.
                    onMaxTap: ((asksSaleSource ? swapService.saleMaxSompi : swapService.kusdtMaxSend) ?? 0) > 0
                        ? { focusedField = nil; swapService.setMaxAmount() } : nil,
                    available: availableText,
                    onCoinTap: swapMode == .other ? { coinPickerSide = .pay } : nil,
                    showsSaleSource: asksSaleSource
                )
                .task(id: "\(swapService.isKusdt)|\(swapService.kusdtTarget?.address ?? "")|\(swapService.kasIsSendSide)") {
                    swapService.refreshKusdtBalances()
                }

                // Why Max on a buy is less than the balance (owner, 2026-11-24: "max does not
                // actually pull"): what stays behind, and what it's for.
                if asksSaleSource {
                    saleSourceNote
                } else if swapService.isKusdt, swapService.kasIsSendSide, let kas = swapService.kusdtFromKasSompi,
                   kas <= SwapService.kasKeptForBuy {
                    // the address can't cover what a buy keeps back: said plainly, in red (owner,
                    // 2026-11-28), not just a Max that isn't there
                    Text(verbatim: String(format: AppLocalization.string("%@ has %@. Buying kUSDT needs more than %@ on this address, so this purchase can't be done."),
                                          swapService.kusdtTarget?.label ?? AppLocalization.string("This address"),
                                          KaspaUnit.amount(kas),
                                          KaspaUnit.amount(SwapService.kasKeptForBuy)))
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                } else if lacksKusdtToPay {
                    noKusdtNote
                } else if swapService.isKusdt, swapService.kasIsSendSide {
                    Text(verbatim: String(format: AppLocalization.string("Max keeps %@ back: %@ goes inside your new kUSDT coin, and up to %@ pays the network fee."),
                                          KaspaUnit.amount(SwapService.kasKeptForBuy),
                                          KaspaUnit.amount(WalletToken.kusdt.kasPerCoinSompi),
                                          KaspaUnit.amount(SwapService.feeKeptForBuy)))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }

                if swapMode != nil {
                    flipButton
                        .frame(maxWidth: .infinity)
                }

                swapAmountCard(
                    label: "You Get",
                    coin: swapService.toCoin,
                    amountText: swapService.receiveAmountText,
                    field: .receiveAmount,
                    isQuoting: swapService.editedSide == .send && swapService.estimateState.status == .loading,
                    onAmountChange: { swapService.setReceiveAmountText($0) },
                    onMaxTap: nil,
                    // Trestly's pool quotes from what you send: "You Get" is its answer
                    editable: !swapService.isKusdt,
                    onCoinTap: swapMode == .other ? { coinPickerSide = .get } : nil
                )

                if needsPayoutAddress {
                    TextField("Receive \(swapService.toCoin.displayName) at", text: $swapService.payoutAddressText)
                        .font(.system(.body, design: .monospaced))
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .payoutAddress)
                        .padding(12)
                        .background(glassBackground(cornerRadius: 14))
                }

                // The payout's tag, for a coin whose exchange addresses need one: XRP's
                // destination tag (audit 2026-11-24 #1)
                if needsPayoutAddress && swapService.toCoin.needsMemo {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Destination tag (optional)", text: $swapService.payoutExtraIdText)
                            .font(.system(.body, design: .monospaced))
                            .keyboardType(swapService.toCoin == .xrp ? .numberPad : .asciiCapable)
                            .numericKeyboardDoneButton()
                            .autocapitalization(.none)
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .payoutExtraId)
                            .padding(12)
                            .background(glassBackground(cornerRadius: 14))
                        Text("Only if the receiving address needs one, as most exchanges do. Without it, the exchange can't credit your coins.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                rateCard

                // why the swap made here didn't go (audit 2026-12-01-2 M1); Other Cryptos into
                // Kaspa makes its exchange on the next step, which says it there
                if swapMode != .other || asksSaleSource {
                    SwapFailureNote()
                }

                swapButton

                if swapService.isKusdt {
                    Link("Powered by Trestly", destination: SwapAgreementsView.trestlyTermsURL)
                        .font(.caption)
                        .foregroundColor(.accentColor)
                        .underline()
                        .frame(maxWidth: .infinity)
                        .padding(.top, 4)
                } else {
                    Link("Powered by ChangeNOW", destination: URL(string: "https://changenow.io/terms-of-use/changenow-terms")!)
                        .font(.caption)
                        .foregroundColor(.accentColor)
                        .underline()
                        .frame(maxWidth: .infinity)
                        .padding(.top, 4)
                }
            }
            .padding(16)
            // what's sold, and from where, stays as asked while the exchange is being made
            .disabled(asksSaleSource && isBusy)
        }
        .scrollDismissesKeyboard(.immediately)
        // an earlier attempt's failure isn't this one's
        .onAppear { swapService.clearSwapFailure() }
    }

    /// Swap, under the amounts. A ChangeNOW swap goes on to its deposit screen; a kUSDT one asks
    /// for approval first.
    private var swapButton: some View {
        Button {
            focusedField = nil
            if swapMode == .other, !asksSaleSource {
                // where the Kaspa lands is asked next, then the exchange is made
                path.append(.destination)
            } else {
                swapService.executeSwap()
            }
        } label: {
            Group {
                if isBusy && (swapMode != .other || asksSaleSource) {
                    ProgressView().tint(.black)
                } else if swapMode != nil {
                    Text("Swap")
                        .fontWeight(.bold)
                } else {
                    Text(LocalizedStringKey(swapService.kasIsSendSide ? "Sell Kaspa" : "Buy Kaspa"))
                        .fontWeight(.bold)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .foregroundColor(canSwap ? .black : .secondary)
            .background(Capsule().fill(canSwap ? Color.accentColor : Color(.systemGray5)))
        }
        .buttonStyle(.plain)
        .disabled(!canSwap)
    }

    private var rateCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Rate")
                .font(.caption)
                .foregroundColor(.secondary)
            Text(rateText)
                .font(.caption)
                .foregroundColor(swapService.estimateState.status == .failed ? .red : .secondary)
            // a failed quote can be asked again (audit 2026-12-10-5 M11)
            if swapService.estimateState.status == .failed {
                Button {
                    Haptics.impact(.light)
                    swapService.retryQuote()
                } label: {
                    Text("Retry")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(glassBackground(cornerRadius: 14))
    }

    private var rateText: String {
        if swapService.estimateState.status == .success {
            // Both figures come from the quote itself, whichever side was typed.
            let fromAmount = swapService.estimateState.fromAmount ?? 0
            let toAmount = swapService.estimateState.toAmount ?? 0
            guard fromAmount > 0 else { return "\u{2014}" }
            let fromLabel = swapService.kasIsSendSide ? "KAS" : swapService.otherCoin.displayName
            let toLabel = swapService.kasIsSendSide ? swapService.otherCoin.displayName : "KAS"
            // trailing zeros trimmed, grouped and with the decimal point as this phone writes them
            // (audit 2026-12-01-2 L39: it was always eight places)
            return "1 \(fromLabel) \u{2248} \(swapAmountText(SwapService.formatQuotedAmount(toAmount / fromAmount))) \(toLabel)"
        } else if swapService.estimateState.status == .failed {
            return swapService.estimateState.errorMessage ?? AppLocalization.string("Unavailable")
        }
        return "\u{2014}"
    }

    // MARK: - Reusable pieces

    /// One amount card. `isQuoting` marks the card whose figure is being fetched for the
    /// other card's input - it shows a spinner where the number will land, instead of an
    /// empty field that reads as "nothing entered".
    private func swapAmountCard(
        label: String,
        coin: SwapCoin,
        amountText: String,
        field: FocusField,
        isQuoting: Bool,
        onAmountChange: @escaping (String) -> Void,
        onMaxTap: (() -> Void)?,
        available: String? = nil,
        editable: Bool = true,
        onCoinTap: (() -> Void)? = nil,
        showsSaleSource: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(LocalizedStringKey(label))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer(minLength: 8)
                if let available {
                    Text(verbatim: String(format: AppLocalization.string("Available: %@"), available))
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            HStack(spacing: 12) {
                if isQuoting {
                    ProgressView()
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    // Thousands grouped as you type (owner, 2026-11-26: "12,345.5"), as Send Kaspa's
                    // amount: the field shows `grouped`, and what's typed goes back plain.
                    TextField("0.00", text: Binding(
                        get: { KaspaAmountEntry.grouped(amountText) },
                        set: { onAmountChange(KaspaAmountEntry.ungrouped($0, previous: KaspaAmountEntry.grouped(amountText))) }
                    ))
                        .font(.title2.weight(.semibold))
                        .keyboardType(.decimalPad)
                        .numericKeyboardDoneButton()
                        .focused($focusedField, equals: field)
                        .disabled(!editable)
                        .frame(minWidth: 90)
                }
                if let onMaxTap {
                    Button("Max", action: onMaxTap)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.accentColor)
                }
                Group {
                    if let onCoinTap {
                        // Other Cryptos: the coin on either side is picked here (owner, 2026-12-01)
                        Button {
                            Haptics.impact(.light)
                            focusedField = nil
                            onCoinTap()
                        } label: {
                            HStack(spacing: 4) {
                                coinBadgeContent(coin)
                                Image(systemName: "chevron.down")
                                    .font(.caption.weight(.bold))
                                    .foregroundColor(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    } else {
                        coinBadge(coin)
                    }
                }
                // the coin's whole name: the amount field gives way first
                .layoutPriority(1)
            }
            if showsSaleSource {
                Divider()
                saleSourceRow
            }
        }
        .padding(16)
        .background(glassBackground(cornerRadius: 18))
    }

    /// The From address's balance of what's sent: KAS on a sale or a kUSDT buy, kUSDT on its sell.
    private var availableText: String? {
        if asksSaleSource { return swapService.kusdtFromKasSompi.map { KaspaUnit.amount($0) } }
        guard swapService.isKusdt else { return nil }
        if swapService.kasIsSendSide {
            return swapService.kusdtFromKasSompi.map { KaspaUnit.amount($0) }
        }
        // while the holdings aren't known, "--", never "0 kUSDT" (audit 2026-12-10-5 L6)
        guard TokenWallet.shared.holdingsKnown else { return "--" }
        return TokenAmount.amount(swapService.kusdtFromUnits, token: .kusdt)
    }

    /// The coin, fixed: it's picked on the coin screens before.
    private func coinBadge(_ coin: SwapCoin) -> some View {
        coinBadgeContent(coin)
    }

    private func coinBadgeContent(_ coin: SwapCoin) -> some View {
        HStack(spacing: 6) {
            swapCoinIcon(coin)
            // never cut: a long name ("USDC Coin (Polygon)") wraps to a second line
            Text(coin.displayName)
                .font(.subheadline.weight(.bold))
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(.systemGray5)))
    }

    // MARK: - Swap history page

    private var swapHistoryPage: some View {
        Group {
            if swapService.history.isEmpty {
                VStack {
                    Spacer()
                    Text("No swaps yet.")
                        .foregroundColor(.secondary)
                    Spacer()
                }
            } else {
                List {
                    ForEach(swapService.history) { swap in
                        HStack(spacing: 12) {
                            let isSelected = selectingHistory && selectedSwapIds.contains(swap.id)
                            if selectingHistory {
                                // the row's button says it to VoiceOver (audit 2026-12-01-2 L40)
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundColor(isSelected ? .accentColor : .secondary)
                                    .accessibilityHidden(true)
                                    .onTapGesture { toggleSelected(swap) }
                            }
                            Button {
                                if selectingHistory { toggleSelected(swap) } else { selectedSwap = swap }
                            } label: {
                                swapHistoryRow(swap)
                                    .padding(16)
                                    .background(glassBackground(cornerRadius: 18))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .padding(.vertical, 6)
                    }
                }
                .listStyle(.plain)
                // Select: Select All (or Deselect All) and Delete, along the bottom
                .safeAreaInset(edge: .bottom) {
                    if selectingHistory {
                        let allSelected = selectedSwapIds.count == swapService.history.count
                        HStack {
                            Button(allSelected ? "Deselect All" : "Select All") {
                                Haptics.impact(.light)
                                selectedSwapIds = allSelected ? [] : Set(swapService.history.map(\.id))
                            }
                            Spacer()
                            Button(role: .destructive) {
                                confirmDeleteSelected = true
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .disabled(selectedSwapIds.isEmpty)
                        }
                        .font(.body.weight(.semibold))
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                        .background(.regularMaterial)
                    }
                }
            }
        }
        // the last swap deleted: nothing left to select
        .onChange(of: swapService.history.isEmpty) { empty in
            if empty { selectingHistory = false; selectedSwapIds = [] }
        }
    }

    private func swapHistoryRow(_ swap: SwapTransaction) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "\(swapAmountText(swap.fromAmount)) \(SwapTransaction.displayTicker(swap.fromTicker)) \u{2192} \(swapAmountText(swap.toAmount)) \(SwapTransaction.displayTicker(swap.toTicker))")
                    .font(.subheadline.weight(.bold))
                HStack(spacing: 4) {
                    Text(swap.createdAt, style: .date)
                    // which service ran it: kUSDT swaps go through Trestly's pool on Kaspa
                    Text(verbatim: "· " + (swap.isTrestly ? "Trestly" : "ChangeNOW"))
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
            Spacer()
            statusBadge(swap.status)
        }
    }

    private func toggleSelected(_ swap: SwapTransaction) {
        Haptics.impact(.light)
        if selectedSwapIds.contains(swap.id) { selectedSwapIds.remove(swap.id) } else { selectedSwapIds.insert(swap.id) }
    }

    // MARK: - Helpers

    private func glassBackground(cornerRadius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(.regularMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(KPalette.hairline, lineWidth: 0.8)
            )
    }

    private func showToast(_ message: String) {
        let token = UUID()
        toastToken = token
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }

}

/// A saved swap amount ("12.50000000", "0.26") as people read it (audit 2026-12-01-2 L39): no
/// trailing zeros (up to eight places, as quotes are kept), grouped, with this phone's decimal
/// point. Text that isn't a plain number is shown as it is.
@MainActor
private func swapAmountText(_ text: String) -> String {
    let plain = text.trimmingCharacters(in: .whitespaces)
    guard !plain.isEmpty, plain.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
          let value = Double(plain), value.isFinite else { return text }
    // already short enough: as typed (a KAS amount keeps its exact sompi), only trimmed
    if let dot = plain.firstIndex(of: "."), plain.distance(from: dot, to: plain.endIndex) - 1 <= 8 {
        var trimmed = plain
        while trimmed.hasSuffix("0") { trimmed.removeLast() }
        if trimmed.hasSuffix(".") { trimmed.removeLast() }
        return KaspaAmountEntry.grouped(trimmed)
    }
    if !plain.contains(".") { return KaspaAmountEntry.grouped(plain) }
    return KaspaAmountEntry.grouped(SwapService.formatQuotedAmount(value))
}

/// "Finished"/"Failed"/etc. pill, matching the withdraw/consolidate history rows' orange/green/red
/// status coloring convention used elsewhere in this app.
private func statusBadge(_ status: String) -> some View {
    Text(swapStatusName(status))
        .font(.caption.weight(.bold))
        .foregroundColor(statusColor(status))
}

/// ChangeNOW's status, in the app's language (audit 2026-11-24 #35).
private func swapStatusName(_ status: String) -> String {
    switch status.lowercased() {
    case "new": return AppLocalization.string("New")
    case "waiting": return AppLocalization.string("Waiting")
    case "confirming": return AppLocalization.string("Confirming")
    case "exchanging": return AppLocalization.string("Exchanging")
    case "sending": return AppLocalization.string("Sending")
    case "finished": return AppLocalization.string("Finished")
    case "failed": return AppLocalization.string("Failed")
    case "refunded": return AppLocalization.string("Refunded")
    case "verifying": return AppLocalization.string("Verifying")
    case "expired": return AppLocalization.string("Expired")
    default: return status.capitalized
    }
}

/// ChangeNOW's deposit tag (XRP's destination tag), which the deposit must carry: shown large,
/// with Copy and why it's required, on the deposit card and in Swap History (audit 2026-11-24 #1).
private struct SwapDepositTagBox: View {
    let tag: String
    let onCopy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text("Destination Tag (Memo)")
                    .font(.caption.weight(.bold))
            }
            .foregroundColor(.orange)
            Text(verbatim: tag)
                .font(.system(.title3, design: .monospaced).weight(.bold))
                .foregroundColor(.primary)
                .textSelection(.enabled)
            Text("Required: send with this destination tag (memo), or the deposit can't be credited and may be lost.")
                .font(.caption.weight(.semibold))
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: onCopy) {
                Label("Copy Destination Tag", systemImage: "doc.on.doc")
                    .font(.caption.weight(.bold))
                    .foregroundColor(.accentColor)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.orange.opacity(0.14))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.orange.opacity(0.6), lineWidth: 1)
        )
    }
}

private func statusColor(_ status: String) -> Color {
    switch status {
    case "finished": return .green
    case "failed", "refunded": return .red
    default: return .orange
    }
}

/// Full detail for one past swap — its deposit QR again, live-ish status, the ChangeNOW exchange
/// id, and a link to track it on changenow.io.
private struct SwapDetailView: View {
    let initialSwap: SwapTransaction
    let onAddToPortfolio: () -> Void

    init(swap: SwapTransaction, onAddToPortfolio: @escaping () -> Void) {
        self.initialSwap = swap
        self.onAddToPortfolio = onAddToPortfolio
    }

    /// A portfolio holds this swap now (`SwapService.swapKeysInPortfolios`, read as the sheet
    /// shows): its entry deleted in Portfolio, it can be added again.
    @State private var inPortfolio = false

    @ObservedObject private var swapService = SwapService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var isRefreshingStatus = false
    /// Send KAS from K for a sale whose deposit wasn't paid before its screen was left (audit 2026-12-10-4 L5).
    @State private var showSendKas = false

    /// The LIVE history entry - the sheet used to render the captured value, so Refresh
    /// updated storage but the visible status never changed.
    private var swap: SwapTransaction {
        swapService.history.first { $0.id == initialSwap.id } ?? initialSwap
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "\(swapAmountText(swap.fromAmount)) \(SwapTransaction.displayTicker(swap.fromTicker)) \u{2192} \(swapAmountText(swap.toAmount)) \(SwapTransaction.displayTicker(swap.toTicker))")
                            .font(.headline)
                        Text(swap.createdAt, style: .date)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    if !swap.isTrestly {
                    HStack {
                        Spacer()
                        SwapQRCodeView(text: swap.payinAddress, side: 180)
                            .padding(12)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            // an edge, so the white card shows on a white page in Light (audit 2026-12-10-6 UI)
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(KPalette.hairline, lineWidth: 1))
                        Spacer()
                    }
                    }
                }

                // A finished swap's Add to Portfolio, big and first under the swap (owner,
                // 2026-12-01: easy to see)
                if swap.status == "finished" {
                    Section {
                        Button {
                            Haptics.impact(.light)
                            onAddToPortfolio()
                        } label: {
                            Label(LocalizedStringKey(inPortfolio ? "Added to Portfolio" : "Add to Portfolio"),
                                  systemImage: inPortfolio ? "checkmark" : "chart.pie.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .frame(height: 50)
                                .foregroundColor(inPortfolio ? .secondary : .black)
                                .background(Capsule().fill(inPortfolio ? Color(.systemGray5) : Color.accentColor))
                        }
                        .buttonStyle(.plain)
                        .disabled(inPortfolio)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                }

                // a sale from one of K's addresses still waiting for its deposit: paid from here too
                // (audit 2026-12-10-4 L5)
                if !swap.isTrestly, SwapDepositSendSheet.canSend(swap) {
                    Section {
                        Button {
                            Haptics.impact(.light)
                            showSendKas = true
                        } label: {
                            Label("Send KAS from K", systemImage: "arrow.up.circle.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .frame(height: 50)
                                .foregroundColor(.black)
                                .background(Capsule().fill(Color.accentColor))
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                }

                if swap.isTrestly {
                    trestlySections
                } else {
                changeNowSections
                }
            }
            .sheet(isPresented: $showSendKas) { SwapDepositSendSheet(swap: swap) }
            // under the swap's key or its Kaspa transaction's (added from an address's history:
            // audit 2026-12-01-2 M11), read again once Add to Portfolio saved
            .onAppear {
                inPortfolio = SwapService.isInPortfolio(swap, keys: SwapService.swapKeysInPortfolios())
            }
            .onChange(of: swapService.portfolioRevision) { _ in
                inPortfolio = SwapService.isInPortfolio(swap, keys: SwapService.swapKeysInPortfolios())
            }
            .toast(message: toastMessage)
            .navigationTitle("Swap Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    /// A kUSDT swap through Trestly's pool on Kaspa (owner, 2026-11-27): the address it traded
    /// from, its status, and its Kaspa transaction. No deposit address or exchange id: nothing
    /// was sent to a third party.
    @ViewBuilder
    private var trestlySections: some View {
        Section("Swapped Through") {
            Text("Trestly's kUSDT pool on Kaspa")
        }
        Section("Address") {
            Button {
                UIPasteboard.general.string = swap.payoutAddress
                Haptics.success()
                showToast(swap.payoutAddress.addressCopiedToastText)
            } label: {
                Text(verbatim: swap.payoutAddress.wrappingAnywhere)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.primary)
            }
        }
        statusSection
        Section("Transaction ID") {
            Button {
                UIPasteboard.general.string = swap.id
                Haptics.success()
                showToast(AppLocalization.string("Transaction ID copied"))
            } label: {
                Text(verbatim: swap.id)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.primary)
            }
        }
        Section {
            refreshButton(failure: "Couldn't reach the network - try again")
            if let url = AppSettings.load().kaspaExplorer.txURL(for: swap.id) {
                Button("View in Explorer") { KaChatLinkRouter.openAnywhere(url) }
                    .foregroundColor(.accentColor)
            }
        }
    }

    private var statusSection: some View {
        Section("Status") {
            HStack {
                Text(swapStatusName(swap.status))
                    .fontWeight(.bold)
                    .foregroundColor(statusColor(swap.status))
                Spacer()
            }
        }
    }

    private func refreshButton(failure: String) -> some View {
        Button {
            guard !isRefreshingStatus else { return }
            isRefreshingStatus = true
            Task {
                let status = await SwapService.shared.refreshSwapStatusAsync(id: swap.id)
                isRefreshingStatus = false
                showToast(status.map { String(format: AppLocalization.string("Status: %@"), swapStatusName($0)) }
                          ?? AppLocalization.string(failure))
            }
        } label: {
            HStack {
                Text("Refresh Status")
                    .foregroundColor(.accentColor)
                Spacer()
                if isRefreshingStatus {
                    ProgressView()
                        .scaleEffect(0.85)
                }
            }
        }
    }

    @ViewBuilder
    private var changeNowSections: some View {
                Section("Deposit Address") {
                    Button {
                        UIPasteboard.general.string = swap.payinAddress
                        Haptics.success()
                        showToast(swap.payinAddress.addressCopiedToastText)
                    } label: {
                        Text(verbatim: swap.payinAddress.wrappingAnywhere)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.primary)
                    }
                }

                if let tag = swap.payinExtraId, !tag.isEmpty {
                    Section {
                        SwapDepositTagBox(tag: tag) {
                            UIPasteboard.general.string = tag
                            Haptics.success()
                            showToast("Destination tag copied")
                        }
                        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                    }
                }

                Section("Payout Address") {
                    Button {
                        UIPasteboard.general.string = swap.payoutAddress
                        Haptics.success()
                        showToast(swap.payoutAddress.addressCopiedToastText)
                    } label: {
                        Text(verbatim: swap.payoutAddress.wrappingAnywhere)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.primary)
                    }
                    if let payoutTag = swap.payoutExtraId, !payoutTag.isEmpty {
                        Text("Destination Tag: \(payoutTag)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                statusSection

                Section("ChangeNOW Exchange ID") {
                    Button {
                        UIPasteboard.general.string = swap.id
                        Haptics.success()
                        showToast("Exchange ID copied")
                    } label: {
                        Text(verbatim: swap.id)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.primary)
                    }
                }

                Section {
                    refreshButton(failure: "Couldn't reach ChangeNOW - try again")
                    if let url = URL(string: "https://changenow.io/exchange/txs/\(swap.id)") {
                        Link("View on ChangeNOW", destination: url)
                            .foregroundColor(.accentColor)
                    }
                }
    }

    private func showToast(_ message: String) {
        let token = UUID()
        toastToken = token
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }
}

/// Ticker -> `Assets.xcassets` imageset name for coins with real brand art (sourced from the
/// Tangem wallet app's bundled network logos, via its own remote icon CDN -
/// `s3.eu-central-1.amazonaws.com/tangem.api/coins/large/{coingecko-id}.png`). Tickers not listed
/// here have no available art and fall back to the plain ticker-text circle.
private let swapCoinLogoAssetNames: [String: String] = [
    "btc": "CoinBtc",
    "eth": "CoinEth",
    "sol": "CoinSol",
    "xrp": "CoinXrp",
    "bnb": "CoinBnb",
    "trx": "CoinTrx",
    "hype": "CoinHype",
    "doge": "CoinDoge",
    "ltc": "CoinLtc",
    "ada": "CoinAda",
    "bch": "CoinBch",
    "etc": "CoinEtc",
    "usdc": "CoinUsdc",
    "usdt": "CoinUsdt",
    "zec": "CoinZec",
    "xmr": "CoinXmr"
]

/// KAS and the tickers in `swapCoinLogoAssetNames` get their real brand marks; everything else
/// falls back to its ticker in a plain colored circle. Top-level (not a method on `SwapView`) so
/// `SwapCoinPickerView`'s rows can share it too.
@ViewBuilder
func swapCoinIcon(_ coin: SwapCoin, size: CGFloat = 20) -> some View {
    if coin.isTrestly {
        TokenIcon(token: .kusdt, size: size)
    } else if coin.ticker == "kas" {
        Image("KaspaLogo")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
    } else if let assetName = swapCoinLogoAssetNames[coin.ticker] {
        Image(assetName)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .clipShape(Circle())
    } else {
        Text(coin.ticker.uppercased())
            .font(.scaled(size: size * 0.4, weight: .bold))
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .frame(width: size, height: size)
            .background(Circle().fill(Color.accentColor.opacity(0.3)))
    }
}

// MARK: - The agreements before Swap

/// Shown before Swap opens, until both are accepted (per account, `SwapService.acceptAgreements`):
/// ChangeNOW's for coins on other networks and Trestly's for kUSDT, each a third party K doesn't
/// run, each with its terms and its own checkbox (owner's call, 2026-11-23: two agreements, one box
/// each). Continue unlocks when both are checked.
struct SwapAgreementsView: View {
    /// Only the providers offered here and not yet agreed to (owner, 2026-12-15).
    var providers: [SwapService.AgreementProvider] = SwapService.AgreementProvider.allCases
    let onCancel: () -> Void
    let onAccept: () -> Void

    @State private var changeNowChecked = false
    @State private var trestlyChecked = false

    static let changeNowTermsURL = URL(string: "https://changenow.io/terms-of-use")!

    /// `/terms` on the Trestly site set in Settings > Advanced (trestly.io on mainnet).
    static var trestlyTermsURL: URL {
        let site = URL(string: AppSettings.load().trestlySiteURL) ?? URL(string: "https://trestly.io")!
        var parts = URLComponents()
        parts.scheme = site.scheme ?? "https"
        parts.host = site.host ?? "trestly.io"
        parts.port = site.port
        parts.path = "/terms"
        return parts.url ?? URL(string: "https://trestly.io/terms")!
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(providers.count > 1
                         ? "Swap uses two services K doesn't run. Read and agree to both before you continue."
                         : "Swap uses a service K doesn't run. Read and agree before you continue.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if providers.contains(.changeNow) {
                    agreementCard(
                        title: "ChangeNOW",
                        subtitle: "Coins on other networks",
                        icon: AnyView(Image(systemName: "arrow.left.arrow.right.circle.fill")
                            .font(.system(size: 30))
                            .foregroundColor(.accentColor)),
                        text: "Swaps between Kaspa and coins on other networks (Bitcoin, Ethereum, USDC, USDT and others) are made by ChangeNOW, a third-party exchange. K only asks ChangeNOW for a quote and a deposit address and shows the swap's status; ChangeNOW does the exchange and sends the coins. K isn't responsible for failed, delayed or lost swaps. If one doesn't go through, contact ChangeNOW's support.",
                        termsTitle: "Read ChangeNOW's Terms of Use",
                        termsURL: Self.changeNowTermsURL,
                        checkboxText: "I understand ChangeNOW is a third party, not K, and I agree to ChangeNOW's Terms of Use.",
                        checked: $changeNowChecked
                    )
                    }

                    if providers.contains(.trestly) {
                    agreementCard(
                        title: "Trestly",
                        subtitle: "kUSDT on Kaspa",
                        icon: AnyView(TokenIcon(token: .kusdt, size: 30)),
                        text: "Swaps between KAS and kUSDT go through Trestly's pool on Kaspa. Trestly is a third party: it issues kUSDT and runs the pool, not K. Trestly's own code prices each swap and builds its transaction; K shows it to you, signs it with your address's key only after you approve, and sends it. Prices move, and the pool can be paused or limit sells. K isn't responsible for the pool, the token or a swap's outcome.",
                        termsTitle: "Read Trestly's Terms of Service",
                        termsURL: Self.trestlyTermsURL,
                        checkboxText: "I understand Trestly is a third party, not K, and I agree to Trestly's Terms of Service.",
                        checked: $trestlyChecked
                    )
                    }
                }
                .padding(20)
            }
            .navigationTitle("Before You Swap")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
            .safeAreaInset(edge: .bottom) {
                let ready = (changeNowChecked || !providers.contains(.changeNow)) && (trestlyChecked || !providers.contains(.trestly))
                Button {
                    Haptics.success()
                    onAccept()
                } label: {
                    Text("Continue")
                        .font(.headline)
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 56)
                        .background(Capsule().fill(Color.accentColor.opacity(ready ? 1 : 0.4)))
                }
                .buttonStyle(.plain)
                .disabled(!ready)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
    }

    private func agreementCard(title: String, subtitle: LocalizedStringKey, icon: AnyView, text: LocalizedStringKey,
                               termsTitle: LocalizedStringKey, termsURL: URL, checkboxText: LocalizedStringKey,
                               checked: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                icon
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.headline)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            Text(text)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Link(destination: termsURL) {
                Label(termsTitle, systemImage: "doc.text")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.accentColor)
            }
            Button {
                Haptics.selection()
                checked.wrappedValue.toggle()
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: checked.wrappedValue ? "checkmark.square.fill" : "square")
                        .font(.title3)
                        .foregroundColor(checked.wrappedValue ? .accentColor : .secondary)
                    Text(checkboxText)
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(checked.wrappedValue ? .isSelected : [])
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 20))
    }
}

// MARK: - Swap step by step (owner, 2026-11-26)

/// The Wallet tab's Buy button, a half sheet (owner, 2026-11-26): Buy Kaspa with Crypto or with
/// Debit Card (mainnet only; its order's stage under it, as the Wallet card it replaced showed).
/// Sell has its own button and goes straight in; the history is a card on the Wallet tab.
struct BuyKaspaSheet: View {
    /// kUSDT's logo (`TokenIcon`, drawn in code) as an image for the row, made once.
    @MainActor static let kusdtLogo: Image? = {
        let renderer = ImageRenderer(content: TokenIcon(token: .kusdt, size: 26))
        renderer.scale = UIScreen.main.scale
        return renderer.uiImage.map { Image(uiImage: $0) }
    }()

    /// Its own title ("Buy Kaspa") and side margins; off inside a `StepChoiceSheet` (the Wallet's
    /// Buy), which has both.
    var showsTitle = true
    /// Buy Kaspa with Crypto: the funding cards only. The Wallet's Buy is cards alone (owner,
    /// 2026-12-01); crypto moved to its Swap.
    var onCrypto: (() -> Void)? = nil
    /// nil where card buying isn't offered (testnet)
    let onDebitCard: (() -> Void)?
    /// The Wallet tab's Buy kUSDT with Debit Card (owner, 2026-12-01); nil elsewhere.
    var onKusdtCard: (() -> Void)? = nil
    /// Tap To Fund Your Chatting Address (owner, 2026-11-28): the Chatting Address's QR, to be
    /// paid by someone or to copy it.
    var onReceive: (() -> Void)? = nil
    @ObservedObject private var tracker = CardBuyTracker.shared

    /// The order's stage, under the row of its own kind only (audit 2026-12-01-2 L7): a kUSDT-only
    /// order under Buy kUSDT with Debit Card, a Buy Kaspa one under Buy Kaspa with Debit Card.
    private var debitSubtitle: String {
        _ = tracker.buy
        if let buy = DebitCardBuy.shownOrder, !buy.isKusdtOnly { return BuyKaspaStatus.line(buy) }
        return AppLocalization.string("Pay by card. It lands as kUSDT, then you buy Kaspa with it.")
    }

    private var kusdtCardSubtitle: String {
        _ = tracker.buy
        if let buy = DebitCardBuy.shownOrder, buy.isKusdtOnly { return BuyKaspaStatus.line(buy, kusdtOnly: true) }
        return AppLocalization.string("Pay by card. The kUSDT lands on one of your addresses.")
    }

    private var offersNothing: Bool {
        onCrypto == nil && onDebitCard == nil && onKusdtCard == nil && onReceive == nil
    }

    var body: some View {
        VStack(spacing: 12) {
            if showsTitle {
                Text("Buy Kaspa")
                    .font(.headline)
                    .padding(.top, 20)
                    .padding(.bottom, 4)
            }
            // the Kaspa logo, not Bitcoin's (owner, 2026-11-28): it's Kaspa you're buying
            if let onCrypto {
                ActionSheetRow(
                    title: "Buy Kaspa with Crypto",
                    subtitle: "Pay with another coin, like kUSDT or Bitcoin.",
                    systemImage: "bitcoinsign.circle",
                    customIcon: Image("KaspaLogo")
                ) { onCrypto() }
            }
            if let onDebitCard {
                ActionSheetRow(
                    title: "Buy Kaspa with Debit Card",
                    subtitle: debitSubtitle,
                    systemImage: "creditcard",
                    customIcon: onCrypto == nil ? Image("KaspaLogo") : nil
                ) { onDebitCard() }
            }
            if let onKusdtCard {
                ActionSheetRow(
                    title: "Buy kUSDT with Debit Card",
                    subtitle: kusdtCardSubtitle,
                    systemImage: "dollarsign.circle",
                    customIcon: Self.kusdtLogo
                ) { onKusdtCard() }
            }
            if let onReceive {
                ActionSheetRow(
                    title: "Receive Kaspa",
                    subtitle: WalletOnly.word("Show your Chatting Address's QR code to be paid, or copy the address."),
                    systemImage: "qrcode"
                ) { onReceive() }
            }
            if offersNothing {
                Text(AppSettings.activeNetwork == .mainnet
                     ? "Buying isn't offered in your App Store country."
                     : "Buying with a debit card is only available on mainnet.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, showsTitle ? 20 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// A screen of coins to pick from: what to pay with (Buy) or what to get (Sell): kUSDT, then USD
/// Coin and Tether folded by network, then the rest. Search once the
/// list is long.
struct SwapCoinChoiceList: View {
    let question: String
    let coins: [SwapCoin]
    /// Under the question: why a coin isn't offered (Sell, from the Chatting Address: no kUSDT).
    var footnote: String? = nil
    let onPick: (SwapCoin) -> Void

    @State private var searchText = ""
    @State private var expanded: Set<String> = []

    /// Tickers on several networks, folded into one row that opens in place.
    private static let groupNames: [String: String] = ["usdc": "USD Coin", "usdt": "Tether"]

    /// Every coin K swaps, in the list's order.
    static func everyCoin(includingKaspa: Bool) -> [SwapCoin] {
        var list: [SwapCoin] = includingKaspa ? [.kas] : []
        // each only where its provider may be offered, by App Store country (owner, 2026-12-15)
        if ExchangeAvailability.allows(.kusdtPool) { list.append(.kusdt) }
        // ChangeNOW's coins are mainnet only (audit 2026-12-10-5 M2)
        guard AppSettings.activeNetwork == .mainnet, ExchangeAvailability.allows(.changeNow) else { return list }
        for ticker in ["usdc", "usdt"] {
            list += SwapCoin.curated.filter { $0.ticker == ticker }
        }
        list += SwapCoin.curated.filter { groupNames[$0.ticker] == nil }
        return list
    }

    private enum Row: Identifiable {
        case coin(SwapCoin)
        case group(String)
        case network(SwapCoin)

        var id: String {
            switch self {
            case .coin(let coin): return "c-\(coin.ticker)-\(coin.network)"
            case .group(let ticker): return "g-\(ticker)"
            case .network(let coin): return "n-\(coin.ticker)-\(coin.network)"
            }
        }
    }

    private var rows: [Row] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        if !query.isEmpty {
            return coins
                .filter { $0.displayName.lowercased().contains(query) || $0.ticker.contains(query) }
                .map { .coin($0) }
        }
        var out: [Row] = []
        var seen: Set<String> = []
        for coin in coins {
            let siblings = coins.filter { $0.ticker == coin.ticker }
            if Self.groupNames[coin.ticker] != nil, siblings.count > 1 {
                guard !seen.contains(coin.ticker) else { continue }
                seen.insert(coin.ticker)
                out.append(.group(coin.ticker))
                if expanded.contains(coin.ticker) {
                    out += siblings.map { .network($0) }
                }
            } else {
                out.append(.coin(coin))
            }
        }
        return out
    }

    private static func symbol(_ coin: SwapCoin) -> String {
        coin.isTrestly ? "kUSDT" : coin.ticker.uppercased()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: question)
                    .font(.title2.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 6)
                if let footnote {
                    Text(verbatim: footnote)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 4)
                }
                if coins.count > 6 {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(.secondary)
                        TextField("Search coins", text: $searchText)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    .padding(12)
                    .background(glassBackground(cornerRadius: 14))
                    .padding(.bottom, 4)
                }
                ForEach(rows) { row in
                    switch row {
                    case .coin(let coin):
                        coinRow(coin, indent: false)
                    case .network(let coin):
                        coinRow(coin, indent: true)
                    case .group(let ticker):
                        groupRow(ticker)
                    }
                }
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.immediately)
    }

    private func coinRow(_ coin: SwapCoin, indent: Bool) -> some View {
        Button {
            Haptics.impact(.light)
            onPick(coin)
        } label: {
            HStack(spacing: 12) {
                swapCoinIcon(coin, size: indent ? 26 : 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: coin.displayName)
                        .font(indent ? .subheadline.weight(.semibold) : .headline)
                        .foregroundColor(.primary)
                    Text(verbatim: Self.symbol(coin))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
            }
            .padding(14)
            .background(glassBackground(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, indent ? 24 : 0)
    }

    private func groupRow(_ ticker: String) -> some View {
        let networks = coins.filter { $0.ticker == ticker }
        let isOpen = expanded.contains(ticker)
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                if isOpen { expanded.remove(ticker) } else { expanded.insert(ticker) }
            }
        } label: {
            HStack(spacing: 12) {
                if let first = networks.first {
                    swapCoinIcon(first, size: 34)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: Self.groupNames[ticker] ?? ticker.uppercased())
                        .font(.headline)
                        .foregroundColor(.primary)
                    Text(verbatim: String(format: AppLocalization.string("%@ on %d networks"), ticker.uppercased(), networks.count))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
            }
            .padding(14)
            .background(glassBackground(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A coin of a saved swap, by its ticker and network, with its name.
private func swapCoinFor(ticker: String, network: String) -> SwapCoin {
    ([SwapCoin.kas, .kusdt] + SwapCoin.curated).first { $0.ticker == ticker && $0.network == network }
        ?? SwapCoin(ticker: ticker, network: network, displayName: ticker.uppercased())
}

private func swapQRImage(_ string: String) -> UIImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.setValue(Data(string.utf8), forKey: "inputMessage")
    guard let output = filter.outputImage else { return nil }
    let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
    guard let cgImage = ByteModeQRCode.ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
    return UIImage(cgImage: cgImage)
}

/// Deposit QRs already made, by their text. NSCache is safe from any thread.
private let swapQRCache = NSCache<NSString, UIImage>()

/// A swap's deposit QR, made once off the main thread (as `AddressReceiveView` does), not in
/// `body` during the deposit screen's push and on every SwapService publish (smoothness audit L6).
private struct SwapQRCodeView: View {
    let text: String
    let side: CGFloat
    @State private var image: UIImage?

    init(text: String, side: CGFloat) {
        self.text = text
        self.side = side
        _image = State(initialValue: swapQRCache.object(forKey: text as NSString))
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                Color.clear
            }
        }
        .frame(width: side, height: side)
        .task(id: text) {
            if let cached = swapQRCache.object(forKey: text as NSString) {
                image = cached
                return
            }
            let string = text
            let made = await Task.detached(priority: .userInitiated) { swapQRImage(string) }.value
            guard !Task.isCancelled, string == text else { return }
            if let made { swapQRCache.setObject(made, forKey: string as NSString) }
            image = made
        }
    }
}

/// Send KAS from K for a sale's deposit, from the address it was sold from: the deposit screen's, and the swap's
/// details' once that screen was left (audit 2026-12-10-4 L5).
private struct SwapDepositSendSheet: View {
    let swap: SwapTransaction
    @ObservedObject private var swapService = SwapService.shared

    /// Kaspa sold from one of K's addresses, not paid yet.
    @MainActor
    static func canSend(_ swap: SwapTransaction) -> Bool {
        // No ChangeNOW where K offers none (audit 2026-12-20 M3): an old unpaid sale isn't payable from K.
        ExchangeAvailability.allows(.changeNow)
            && swap.fromTicker == "kas" && swap.kasSendTxId == nil && SwapService.shared.sellSourceBySwapId[swap.id] != nil
            && ["new", "waiting"].contains(swap.status.lowercased())
            && KaspaUnit.sompi(fromUserText: swap.fromAmount) != nil
    }

    var body: some View {
        if let wallet = WalletManager.shared.currentWallet,
           let from = swapService.sellSourceBySwapId[swap.id],
           let sompi = KaspaUnit.sompi(fromUserText: swap.fromAmount) {
            WithdrawKaspaView(
                fromAddress: wallet.publicAddress,
                availableBalanceSompi: nil,
                prefillName: "ChangeNOW",
                paymentRequest: PaymentRequest(address: swap.payinAddress, amountSompi: sompi, memo: "",
                                               toChattingAddress: false, creator: nil, signature: nil),
                isSwapDeposit: true,
                lockedSource: from.spendingIndex.map { .spending(index: $0, address: from.address, label: from.label) } ?? .chatting,
                onSent: { txId in swapService.recordDepositSent(swapId: swap.id, txId: txId) },
                // no answer: "Not confirmed", never "Sent from K" (audit 2026-12-10-5 L6)
                onOutcomeUnknown: { txId in swapService.recordDepositOutcomeUnknown(swapId: swap.id, txId: txId) }
            )
            .environmentObject(ContactsManager.shared)
        }
    }
}

/// A ChangeNOW swap's deposit: what to send and where (QR and address, the tag if the coin needs
/// one), waiting for payment, and the transaction ID. Checks ChangeNOW every 10 s while it shows,
/// and moves on to the completion screen once the swap finishes. Drawn from the exchange made,
/// never from the coins picked now (audit 2026-11-24 #2).
private struct SwapDepositScreen: View {
    let swapId: String
    let onCopied: (String) -> Void
    let onFinished: () -> Void

    @ObservedObject private var swapService = SwapService.shared
    @State private var showSendKas = false
    /// Its Review opened by itself once: closed, it's the button's to open again.
    @State private var offeredSend = false
    /// ChangeNOW reads that failed in a row, and the last one that answered: after three, the
    /// screen says it couldn't reach ChangeNOW (audit 2026-12-10-5 M11).
    @State private var failedPolls = 0
    @State private var lastChecked: Date?
    /// Retry restarts the status loop at once.
    @State private var pollToken = UUID()

    private var swap: SwapTransaction? { swapService.history.first { $0.id == swapId } }

    var body: some View {
        Group {
            if let swap {
                content(swap)
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Send Payment")
        .navigationBarTitleDisplayMode(.inline)
        // On the screen, not on its button: the button goes once the send is recorded, and its
        // sheet went with it before Sent (or Not confirmed) could be read
        .sheet(isPresented: $showSendKas) {
            if let swap { SwapDepositSendSheet(swap: swap) }
        }
        // Sold from one of K's addresses: straight on to the swipe that sends it (owner,
        // 2026-12-04), once this screen has slid in
        .task {
            guard !offeredSend, swapService.sellSourceBySwapId[swapId] != nil else { return }
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, !offeredSend, let swap, canSendFromK(swap) else { return }
            offeredSend = true
            showSendKas = true
        }
        .task(id: "\(swapId)|\(pollToken)") {
            while !Task.isCancelled {
                // only while K is in front: in the background (or under Control Center) the
                // screen sits still and asks again on the next turn (audit 2026-12-01 L27)
                if UIApplication.shared.applicationState == .active {
                    let status = await swapService.refreshSwapStatusAsync(id: swapId)
                    guard !Task.isCancelled else { return }
                    // a deposit with no answer is checked against the network (audit 2026-12-10-5 L6)
                    await swapService.checkUnconfirmedDeposit(swapId: swapId)
                    guard !Task.isCancelled else { return }
                    if let status {
                        failedPolls = 0
                        lastChecked = Date()
                        if status.lowercased() == "finished" {
                            Haptics.success()
                            onFinished()
                            return
                        }
                        // failed, refunded or expired: nothing more will happen, so stop asking
                        // (audit 2026-11-27 L18)
                        if SwapService.isEndStatus(status) { return }
                    } else {
                        failedPolls += 1
                    }
                }
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
    }

    /// Kaspa sold from one of K's addresses, not paid yet.
    private func canSendFromK(_ swap: SwapTransaction) -> Bool { SwapDepositSendSheet.canSend(swap) }

    private func content(_ swap: SwapTransaction) -> some View {
        let from = swapCoinFor(ticker: swap.fromTicker, network: swap.fromNetwork)
        let to = swapCoinFor(ticker: swap.toTicker, network: swap.toNetwork)
        return ScrollView {
            VStack(spacing: 16) {
                VStack(spacing: 6) {
                    Text(verbatim: String(format: AppLocalization.string("Send %@ %@"),
                                          KaspaAmountEntry.grouped(swap.fromAmount), from.displayName))
                        .font(.title2.weight(.bold))
                        .multilineTextAlignment(.center)
                    Text(verbatim: to == .kas
                         ? AppLocalization.string("to buy Kaspa")
                         : String(format: AppLocalization.string("to sell it for %@"), to.displayName))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .padding(.top, 8)

                statusCard(swap, to: to)

                // ChangeNOW didn't answer three times in a row: said, with Retry and its own page
                // (audit 2026-12-10-5 M11)
                if failedPolls >= 3 {
                    unreachableCard(swap)
                }

                SwapQRCodeView(text: swap.payinAddress, side: 200)
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white))
                    // an edge, so the white card shows on a white page in Light (audit 2026-12-10-6 UI)
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(KPalette.hairline, lineWidth: 1))

                VStack(alignment: .leading, spacing: 8) {
                    Text("Deposit Address")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(verbatim: swap.payinAddress.wrappingAnywhere)
                        .font(.system(.footnote, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                    copyButton("Copy Address") {
                        UIPasteboard.general.string = swap.payinAddress
                        onCopied(swap.payinAddress.addressCopiedToastText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(glassBackground(cornerRadius: 18))

                VStack(alignment: .leading, spacing: 8) {
                    Text("Amount to Send")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(verbatim: "\(KaspaAmountEntry.grouped(swap.fromAmount)) \(from.displayName)")
                        .font(.title3.weight(.bold))
                    copyButton("Copy Amount") {
                        UIPasteboard.general.string = swap.fromAmount
                        onCopied(AppLocalization.string("Amount copied"))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(glassBackground(cornerRadius: 18))

                if let tag = swap.payinExtraId, !tag.isEmpty {
                    SwapDepositTagBox(tag: tag) {
                        UIPasteboard.general.string = tag
                        Haptics.success()
                        onCopied(AppLocalization.string("Destination tag copied"))
                    }
                }

                // Kaspa in: K pays it, the address and amount filled in. Once K has sent it, or
                // ChangeNOW has seen a deposit, the button is gone: a second tap paid it twice
                // (audit 2026-11-27 M1). Paid from another wallet, there's no button at all.
                if from == .kas, let sent = swap.kasSendTxId {
                    // a send that got no answer reads Not confirmed until it's seen (audit 2026-12-10-5 L6)
                    let unconfirmed = swapService.unconfirmedDeposits[swap.id]?.txId == sent
                    VStack(alignment: .leading, spacing: 6) {
                        if unconfirmed {
                            Label("Not confirmed", systemImage: "exclamationmark.triangle.fill")
                                .font(.headline)
                                .foregroundColor(.orange)
                            Text("Not confirmed yet. It may still go through.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Label("Sent from K", systemImage: "checkmark.circle.fill")
                                .font(.headline)
                                .foregroundColor(.green)
                        }
                        Text(verbatim: sent)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(glassBackground(cornerRadius: 18))
                } else if canSendFromK(swap) {
                    Button {
                        showSendKas = true
                    } label: {
                        Label("Send KAS from K", systemImage: "arrow.up.circle.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .foregroundColor(.black)
                            .background(Capsule().fill(Color.accentColor))
                    }
                    .buttonStyle(.plain)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Transaction ID")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(verbatim: swap.id)
                        .font(.system(.footnote, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        copyButton("Copy ID") {
                            UIPasteboard.general.string = swap.id
                            onCopied(AppLocalization.string("Exchange ID copied"))
                        }
                        Spacer()
                        if let url = URL(string: "https://changenow.io/exchange/txs/\(swap.id)") {
                            Link("View on ChangeNOW", destination: url)
                                .font(.caption.weight(.bold))
                                .foregroundColor(.accentColor)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(glassBackground(cornerRadius: 18))

                if !swap.toAmount.isEmpty {
                    Text(verbatim: String(format: AppLocalization.string("You get about %@ %@, sent to %@."),
                                          KaspaAmountEntry.grouped(swap.toAmount), to.displayName,
                                          "\(swap.payoutAddress.prefix(12))...\(swap.payoutAddress.suffix(6))"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
        }
    }

    private func copyButton(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.success()
            action()
        } label: {
            Label(title, systemImage: "doc.on.doc")
                .font(.caption.weight(.bold))
                .foregroundColor(.accentColor)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().fill(Color.accentColor.opacity(0.15)))
        }
        .buttonStyle(.plain)
    }

    /// ChangeNOW couldn't be reached: when it last answered, Retry, and its own page.
    private func unreachableCard(_ swap: SwapTransaction) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.title3)
                    .foregroundColor(.orange)
                Text(verbatim: unreachableText)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button {
                    Haptics.impact(.light)
                    failedPolls = 0
                    pollToken = UUID()
                } label: {
                    Text("Retry")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                }
                .buttonStyle(.plain)
                Spacer()
                if let url = URL(string: "https://changenow.io/exchange/txs/\(swap.id)") {
                    Link("View on ChangeNOW", destination: url)
                        .font(.caption.weight(.bold))
                        .foregroundColor(.accentColor)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(glassBackground(cornerRadius: 18))
    }

    private var unreachableText: String {
        guard let lastChecked else { return AppLocalization.string("Couldn't reach ChangeNOW - try again") }
        let formatter = DateFormatter()
        formatter.locale = AppLocalization.locale
        formatter.dateStyle = Calendar.current.isDateInToday(lastChecked) ? .none : .medium
        formatter.timeStyle = .short
        return String(format: AppLocalization.string("Couldn't reach ChangeNOW. Last checked %@."), formatter.string(from: lastChecked))
    }

    /// Where the swap is: waiting for payment until ChangeNOW sees it, then each step.
    private func statusCard(_ swap: SwapTransaction, to: SwapCoin) -> some View {
        let status = swap.status.lowercased()
        let problem = ["failed", "refunded", "expired", "verifying"].contains(status)
        let title: String
        let detail: String
        switch status {
        case "confirming":
            title = AppLocalization.string("Payment received")
            detail = AppLocalization.string("Waiting for it to confirm.")
        case "exchanging":
            title = AppLocalization.string("Exchanging")
            detail = AppLocalization.string("ChangeNOW is converting your coins.")
        case "sending":
            title = String(format: AppLocalization.string("Sending your %@"), to.displayName)
            detail = AppLocalization.string("Almost done.")
        case "failed":
            title = swapStatusName(status)
            detail = AppLocalization.string("ChangeNOW couldn't finish this order. Check it on ChangeNOW.")
        case "refunded":
            title = swapStatusName(status)
            detail = AppLocalization.string("ChangeNOW sent the coins back.")
        case "expired":
            title = swapStatusName(status)
            detail = AppLocalization.string("Nothing arrived in time. Start a new order.")
        case "verifying":
            title = swapStatusName(status)
            detail = AppLocalization.string("ChangeNOW is checking this order.")
        default:
            title = AppLocalization.string("Waiting for payment")
            detail = AppLocalization.string("Send the amount above. This screen updates by itself.")
        }
        return HStack(spacing: 12) {
            if problem {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundColor(.orange)
            } else {
                ProgressView()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.headline)
                Text(verbatim: detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(glassBackground(cornerRadius: 18))
    }
}

/// A ChangeNOW order that finished: Purchase Complete or Sale Complete, what went in and what came
/// out, Add to Portfolio, and Done.
private struct SwapCompleteScreen: View {
    let swapId: String
    let onAddToPortfolio: (SwapTransaction) -> Void
    let onDone: () -> Void

    @ObservedObject private var swapService = SwapService.shared
    /// A portfolio holds this swap now, from the saved ledger (audit 2026-12-01-2 M11: the
    /// one-time `addedToPortfolio` flag never turned back on once its entry was deleted).
    @State private var inPortfolio = false

    private func readPortfolio() {
        guard let swap = swapService.history.first(where: { $0.id == swapId }) else { inPortfolio = false; return }
        inPortfolio = SwapService.isInPortfolio(swap, keys: SwapService.swapKeysInPortfolios())
    }

    var body: some View {
        let swap = swapService.history.first { $0.id == swapId }
        let added = inPortfolio
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 72))
                .foregroundColor(.green)
            Text(LocalizedStringKey(swap?.toTicker == "kas" ? "Purchase Complete" : "Sale Complete"))
                .font(.title.weight(.bold))
            if let swap {
                let from = swapCoinFor(ticker: swap.fromTicker, network: swap.fromNetwork)
                let to = swapCoinFor(ticker: swap.toTicker, network: swap.toNetwork)
                VStack(spacing: 6) {
                    Text(verbatim: String(format: AppLocalization.string("You paid %@ %@"),
                                          KaspaAmountEntry.grouped(swap.fromAmount), from.displayName))
                    if !swap.toAmount.isEmpty {
                        Text(verbatim: String(format: AppLocalization.string("You got about %@ %@"),
                                              KaspaAmountEntry.grouped(swap.toAmount), to.displayName))
                    }
                }
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            }
            Spacer()
            if let swap {
                Button {
                    onAddToPortfolio(swap)
                } label: {
                    Label(LocalizedStringKey(added ? "Added to Portfolio" : "Add to Portfolio"),
                          systemImage: added ? "checkmark" : "chart.pie.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .foregroundColor(added ? .secondary : .black)
                        .background(Capsule().fill(added ? Color(.systemGray5) : Color.accentColor))
                }
                .buttonStyle(.plain)
                .disabled(added)
            }
            Button {
                onDone()
            } label: {
                Text("Done")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .foregroundColor(.primary)
                    .background(glassBackground(cornerRadius: 25))
            }
            .buttonStyle(.plain)
        }
        .padding(20)
        .navigationTitle(Text(LocalizedStringKey(swap?.toTicker == "kas" ? "Purchase Complete" : "Sale Complete")))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { readPortfolio() }
        .onChange(of: swapService.portfolioRevision) { _ in readPortfolio() }
    }
}

/// An approved kUSDT trade on its way to Trestly's pool: the send screen's BlockDAG and
/// "Sending…", covering the order so nothing can be tapped twice. Seconds long; the DAG runs only
/// while it shows.
private struct SwapSendingOverlay: View {
    let summary: String

    var body: some View {
        VStack(spacing: 0) {
            BlockDAGAnimationView(highlight: true, minimumInterval: 1.0 / 60)
                .frame(height: 200)
                .padding(.top, 60)
            VStack(spacing: 8) {
                Text("Sending…")
                    .font(.largeTitle.weight(.bold))
                if !summary.isEmpty {
                    Text(verbatim: summary)
                        .font(.title3.weight(.semibold))
                        .foregroundColor(.accentColor)
                        .multilineTextAlignment(.center)
                }
                // it can take up to four minutes (audit 2026-12-10-5 M7)
                Text("Trestly's pool is taking your trade. Keep K open; this can take a minute or two.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                ProgressView()
                    .padding(.top, 16)
            }
            .padding(.horizontal, 32)
            .padding(.top, 24)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground).ignoresSafeArea())
        // nothing under it takes a tap, VoiceOver included
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isModal)
    }
}

/// Why the swap or exchange asked for on this step didn't go: under the step's own button, in red
/// (audit 2026-12-01-2 M1: a toast on the root screen was hidden under the pushed step). Nothing
/// when the last attempt didn't fail.
private struct SwapFailureNote: View {
    @ObservedObject private var swapService = SwapService.shared

    var body: some View {
        if swapService.createSwapState.status == .failed {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text(verbatim: swapService.createSwapState.errorMessage ?? AppLocalization.string("Swap failed"))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundColor(.red)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .transition(.opacity)
        }
    }
}

/// A kUSDT swap Trestly's pool took: what it says, and Done.
private struct SwapSentScreen: View {
    let message: String
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 72))
                .foregroundColor(.green)
            Text("Order Sent")
                .font(.title.weight(.bold))
            Text(verbatim: message)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
            Button {
                onDone()
            } label: {
                Text("Done")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .foregroundColor(.black)
                    .background(Capsule().fill(Color.accentColor))
            }
            .buttonStyle(.plain)
        }
        .padding(20)
        .navigationTitle("Order Sent")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Other Cryptos selling Kaspa: where it comes from (owner, 2026-12-04), from the order's From row.
/// Another Wallet first, then every one of K's addresses holding Kaspa, quantum ones too.
private struct SwapSaleSourceSheet: View {
    /// The address picked; nil for another wallet.
    let onPick: (TrestlyTarget?) -> Void
    @ObservedObject private var swapService = SwapService.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SendStepQuestion(text: "Where are you selling from?")
                    ActionSheetRow(
                        title: "Another Wallet",
                        subtitle: "The Kaspa is in a wallet outside K. You pay an address and QR code from there.",
                        systemImage: swapService.saleFromAnotherWallet ? "checkmark.circle.fill" : "wallet.pass"
                    ) {
                        Haptics.impact(.light)
                        onPick(nil)
                    }
                    OwnAddressList(selected: swapService.kusdtFrom?.address, onlyFunded: true) { source in
                        guard let address = source.address else { return }
                        switch source {
                        case .chatting:
                            onPick(TrestlyTarget(label: AppLocalization.string("Chatting Address"), address: address, spendingIndex: nil))
                        case .spending(let index, _, let label):
                            onPick(TrestlyTarget(label: label, address: address, spendingIndex: index))
                        }
                    }
                }
                .padding(16)
            }
            .navigationTitle("From")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

/// Buying kUSDT, or swapping on one address: which address the Kaspa goes from, before the order
/// (owner, 2026-11-28). The kUSDT lands on that same address. The regular ones, the Chatting
/// Address last (kUSDT is never on a quantum one).
private struct SwapSellFromStep: View {
    let title: LocalizedStringKey
    /// Swap > kUSDT (owner, 2026-12-01): the same regular addresses, asked as the address the
    /// swap is made on, either way round.
    var kusdtSwap = false
    let onContinue: () -> Void
    @ObservedObject private var swapService = SwapService.shared
    @ObservedObject private var tokens = TokenWallet.shared
    @EnvironmentObject private var walletManager: WalletManager
    /// The saved list at once, then the node's (owner, 2026-11-28: every address with a balance
    /// is there the moment the step shows).
    @State private var entries: [SpendingAddressEntry] = [] {
        didSet { spentQuantum = Set(entries.filter { $0.isQuantum && $0.balanceSompi > 0 && walletManager.isQuantumAddressSpentLocally($0.address) }.map(\.address)) }
    }
    /// Funded quantum addresses whose key a spend revealed, worked out once per list (audit
    /// 2026-11-28 L12: a UserDefaults read per row on every redraw).
    @State private var spentQuantum: Set<String> = []
    @State private var loading = true
    /// Set only by a tap on a row in this step. An automatic pick is saved in `kusdtFrom` too, so
    /// that alone can't tell them apart: the Chatting Address picked while the saved list was
    /// empty stayed the default once the live list brought an address that can pay (K Desktop's
    /// audit, 2026-11-29).
    @State private var pickedByPerson = false

    private struct Choice: Identifiable {
        let target: TrestlyTarget
        /// Unknown is nil, shown "--", never 0 (audit 2026-12-08-6 L20).
        let kasSompi: UInt64?
        /// A quantum address's tag.
        let quantum: QuantumProtection?
        /// Listed but not pickable: a quantum address when buying kUSDT (it can't be held there).
        var blocked = false
        var id: String { target.address }
    }

    private var choices: [Choice] {
        let held = tokens.holdings(of: .kusdt)
        func units(_ address: String) -> UInt64 { held.first(where: { $0.address == address })?.units ?? 0 }
        var list: [Choice] = []
        // The Chatting Address: after the other regular addresses (allowed if the person picks it, owner 2026-11-28, but not where to look first). Then
        // every other regular address holding Kaspa or kUSDT, hidden ones too
        let chatting: Choice? = walletManager.currentWallet.map { wallet in
            Choice(target: TrestlyTarget(label: AppLocalization.string("Chatting Address"), address: wallet.publicAddress,
                                         spendingIndex: nil, units: held.first(where: \.isChatting)?.units ?? 0),
                   kasSompi: wallet.balanceSompi, quantum: nil)
        }
        for entry in entries where !entry.isQuantum && (entry.balanceSompi > 0 || units(entry.address) > 0 || entry.balanceUnknown == true) {
            list.append(Choice(
                target: TrestlyTarget(label: entry.displayLabel, address: entry.address, spendingIndex: entry.index,
                                      units: units(entry.address)),
                kasSompi: entry.balanceUnknown == true ? nil : entry.balanceSompi, quantum: nil))
        }
        if let chatting { list.append(chatting) }
        // then the quantum ones holding Kaspa, so nothing with a balance is missing
        for entry in entries where entry.isQuantum && entry.balanceSompi > 0 {
            let spent = spentQuantum.contains(entry.address)
            list.append(Choice(
                target: TrestlyTarget(label: entry.displayLabel, address: entry.address, spendingIndex: entry.index, units: 0),
                kasSompi: entry.balanceSompi, quantum: spent ? .revealedWithFunds : .protected, blocked: true))
        }
        return list
    }

    /// A pick that can go on: one of the listed addresses, not a blocked (quantum) one.
    private func hasValidPick(in choices: [Choice]) -> Bool {
        guard let target = swapService.kusdtTarget else { return false }
        return choices.contains { $0.target.address == target.address && !$0.blocked }
    }

    /// Nothing picked yet, or a pick no longer listed: the first address that can buy (more than
    /// what a buy keeps back), else the first usable one. For Buy kUSDT that's another address
    /// before the Chatting Address (listed last); the Chatting Address only once tapped here or
    /// when nothing else can pay. Until a tap, each new list picks again.
    private func pickDefaultIfNeeded() {
        let choices = choices
        if pickedByPerson, hasValidPick(in: choices) { return }
        let usable = choices.filter { !$0.blocked }
        if let pick = usable.first(where: { ($0.kasSompi ?? 0) > SwapService.kasKeptForBuy }) ?? usable.first {
            swapService.setKusdtFrom(pick.target)
        }
    }

    var body: some View {
        let choices = choices
        let canContinue = hasValidPick(in: choices)
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if kusdtSwap {
                    SendStepQuestion(text: "Which address do you want to swap with?")
                } else {
                    SendStepQuestion(text: "Which address pays for the kUSDT?")
                }
                Text(kusdtSwap
                     ? "Your Kaspa and kUSDT both come from and land on this address."
                     : "Your Kaspa is sent from this address, and your kUSDT lands on that same address.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(choices) { choice in
                    choiceRow(choice)
                }
                if loading {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                }
            }
            .padding(16)
        }
        .task {
            let saved = walletManager.cachedSpendingAddressList()
            if entries.isEmpty, !saved.isEmpty { entries = saved }
            pickDefaultIfNeeded()
            // only the addresses that matter, not every revealed one (audit 2026-11-28 M6)
            async let refresh: Void = tokens.refreshIfStale()
            let fresh = await walletManager.recentSpendingAddressList()
            if fresh != entries { entries = fresh }
            loading = false
            pickDefaultIfNeeded()
            await refresh
        }
        .safeAreaInset(edge: .bottom) {
            Button {
                Haptics.impact(.light)
                onContinue()
            } label: {
                Text("Continue")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .foregroundColor(canContinue ? .black : .secondary)
                    .background(Capsule().fill(canContinue ? Color.accentColor : Color(.systemGray5)))
            }
            .buttonStyle(.plain)
            .disabled(!canContinue)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func choiceRow(_ choice: Choice) -> some View {
        let blocked = choice.blocked
        let isPicked = !blocked && choice.target.address == swapService.kusdtTarget?.address
        return Button {
            Haptics.impact(.light)
            pickedByPerson = true
            swapService.setKusdtFrom(choice.target)
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                // the address dimmed when it can't be picked; the reason below stays full strength
                HStack(spacing: 12) {
                    Image(systemName: blocked ? "lock.fill" : (isPicked ? "checkmark.circle.fill" : "circle"))
                        .font(.title3)
                        .foregroundColor(isPicked ? .accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: choice.target.label)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                        if let quantum = choice.quantum {
                            QuantumProtectionTag(state: quantum)
                        }
                        Text(verbatim: "\(choice.target.address.prefix(10))...\(choice.target.address.suffix(6))")
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                    }
                    Spacer(minLength: 8)
                    // the balances, large on the right (owner, 2026-11-28): what's there to sell
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(verbatim: choice.kasSompi.map { "\(KaspaUnit.plain($0)) \(KaspaUnit.symbol)" } ?? "--")
                            .font(.headline.monospacedDigit())
                            .foregroundColor((choice.kasSompi ?? 0) > 0 ? .primary : .secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        if choice.quantum == nil {
                            Text(verbatim: TokenAmount.amount(choice.target.units, token: .kusdt))
                                .font(.subheadline.monospacedDigit())
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                    }
                    .layoutPriority(1)
                }
                .opacity(blocked ? 0.55 : 1)
                if blocked {
                    BlockedAddressNote(text: AppLocalization.string("kUSDT can't be held on a quantum-protected address, so it can't pay for kUSDT."))
                } else if let kas = choice.kasSompi, kas <= SwapService.kasKeptForBuy {
                    // too little Kaspa to buy kUSDT here (it keeps 1.8 KAS back): red, before it's picked
                    Text(verbatim: String(format: AppLocalization.string("Needs more than %@ to buy kUSDT."),
                                          KaspaUnit.amount(SwapService.kasKeptForBuy)))
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(glassBackground(cornerRadius: 18))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(isPicked ? Color.accentColor : .clear, lineWidth: 1.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(blocked)
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }
}

/// Buying Kaspa, its own step before the amounts (owner, 2026-11-26): "Where should your Kaspa
/// land?" Through ChangeNOW: a fresh address (the default, as Buy Kaspa with Debit Card has it: an
/// exchange's coins stay apart from the username and chats) or one picked from the account's
/// addresses (`OwnAddressList`, the Chatting Address too). With kUSDT: one of the addresses
/// holding kUSDT, since Trestly's trade pays from an address and lands its Kaspa on the same one.
private struct SwapDestinationStep: View {
    var title: LocalizedStringKey = "Buy Kaspa"
    /// The step's button makes the exchange (Swap > Other Cryptos into Kaspa, owner 2026-12-01):
    /// "Swap", with a spinner while it's being made.
    var executes = false
    let onContinue: () -> Void
    @ObservedObject private var swapService = SwapService.shared
    @ObservedObject private var tokens = TokenWallet.shared
    @State private var choosing = false
    /// The address picked under Choose an Address.
    @State private var picked: String?

    /// kUSDT never blocks here (owner, 2026-11-29): the order's Buy Kaspa button does, with Buy
    /// kUSDT offered there.
    private var canContinue: Bool { swapService.isKusdt || !choosing || picked != nil }

    private var pickedKusdtUnits: UInt64 {
        guard let address = swapService.kusdtTarget?.address else { return 0 }
        return kusdtChoices.first { $0.address == address }?.units ?? 0
    }

    /// The picked address holds no kUSDT but another does: the one holding most.
    private func pickHoldingAddressIfNeeded() {
        guard swapService.isKusdt, pickedKusdtUnits == 0,
              let best = kusdtChoices.filter({ $0.units > 0 }).max(by: { $0.units < $1.units }) else { return }
        swapService.setKusdtFrom(best.spendingIndex == nil ? nil : best)
    }

    /// kUSDT: the Chatting Address and every address holding kUSDT, most first after it.
    private var kusdtChoices: [TrestlyTarget] {
        let held = tokens.holdings(of: .kusdt)
        var list: [TrestlyTarget] = []
        if let chatting = WalletManager.shared.currentWallet?.publicAddress {
            list.append(TrestlyTarget(label: AppLocalization.string("Chatting Address"), address: chatting, spendingIndex: nil,
                                      units: held.first(where: \.isChatting)?.units ?? 0))
        }
        for holding in held.filter({ !$0.isChatting && $0.units > 0 }).sorted(by: { $0.units > $1.units }) {
            list.append(TrestlyTarget(holding: holding))
        }
        return list
    }

    private var kusdtStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("kUSDT is paid from one address, and your Kaspa lands on that same address.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(kusdtChoices) { choice in
                let isPicked = choice.address == swapService.kusdtTarget?.address
                Button {
                    Haptics.impact(.light)
                    swapService.setKusdtFrom(choice.spendingIndex == nil ? nil : choice)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundColor(isPicked ? .accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: choice.label)
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.primary)
                            Text(verbatim: "\(choice.address.prefix(14))...\(choice.address.suffix(8))")
                                .font(.caption.monospaced())
                                .foregroundColor(.secondary)
                            Text(verbatim: TokenAmount.amount(choice.units, token: .kusdt))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(glassBackground(cornerRadius: 18))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(isPicked ? Color.accentColor : .clear, lineWidth: 1.5)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SendStepQuestion(text: "Where should your Kaspa land?")
                if swapService.isKusdt {
                    kusdtStep
                } else {
                HStack(spacing: 10) {
                    SelectablePill(title: "Fresh Address", selected: !choosing) {
                        choosing = false
                        picked = nil
                        swapService.useFreshToAddress()
                    }
                    SelectablePill(title: "Choose an Address", selected: choosing) {
                        choosing = true
                    }
                    Spacer(minLength: 0)
                }
                if choosing {
                    // regular addresses only: ChangeNOW isn't known to pay a quantum (P2SH) one (audit 2026-12-07-2 L22)
                    OwnAddressList(selected: picked, excludeQuantum: true) { source in
                        switch source {
                        case .chatting:
                            swapService.useChattingToAddress()
                        case .spending(let index, _, _):
                            swapService.selectToSpendingAddress(index: index)
                        }
                        picked = swapService.toAddress
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(accountWord("A new address that has never been used, so this purchase stays apart from your username and chats."))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !swapService.toAddress.isEmpty {
                            Text(verbatim: swapService.toAddress.wrappingAnywhere)
                                .font(.system(.footnote, design: .monospaced))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(glassBackground(cornerRadius: 18))
                }
                }
            }
            .padding(16)
            // where it lands stays as asked while the exchange is being made
            .disabled(executes && swapService.createSwapState.status == .creating)
        }
        // The pick as the service has it (audit 2026-12-01-2 L4): opened to fund the chatting
        // address, or back on this step after choosing an address before, it's Choose an Address
        // with that address picked, never Fresh Address shown while the swap pays another
        .onAppear {
            if executes { swapService.clearSwapFailure() }
            if !swapService.isKusdt, swapService.toChatting || swapService.toAddressOverrideIndex != nil {
                choosing = true
                picked = swapService.toAddress
            }
            // an address picked on another step (Sell's, possibly quantum) that this list doesn't
            // offer never carries into the trade (audit 2026-11-28 M5)
            if swapService.isKusdt, let target = swapService.kusdtTarget,
               !kusdtChoices.contains(where: { $0.address == target.address }) {
                swapService.resetPickedAddress()
            }
        }
        .task(id: swapService.isKusdt) {
            guard swapService.isKusdt else { return }
            await tokens.refreshIfStale(everyAddress: true)
            pickHoldingAddressIfNeeded()
        }
        .safeAreaInset(edge: .bottom) {
            let busy = executes && swapService.createSwapState.status == .creating
            VStack(spacing: 8) {
                // why the exchange made here didn't go (audit 2026-12-01-2 M1)
                if executes {
                    SwapFailureNote()
                }
                Button {
                    Haptics.impact(.light)
                    onContinue()
                } label: {
                    Group {
                        if busy {
                            ProgressView().tint(.black)
                        } else {
                            Text(LocalizedStringKey(executes ? "Swap" : "Continue"))
                        }
                    }
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .foregroundColor(canContinue ? .black : .secondary)
                        .background(Capsule().fill(canContinue ? Color.accentColor : Color(.systemGray5)))
                }
                .buttonStyle(.plain)
                .disabled(!canContinue || busy)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Buy Kaspa from anywhere (the Wallet tab's Buy, a chat's "Fund your chatting address" card): the
/// half sheet of Buy Kaspa with Crypto or with Debit Card on mainnet, straight to crypto elsewhere,
/// and the screens each opens. `toChatting`: bought Kaspa is set to land on the Chatting Address.
struct BuyKaspaFlow: ViewModifier {
    @Binding var isPresented: Bool
    var toChatting = false
    /// The sheet also offers Receive Kaspa (the fund button).
    var offersReceive = false
    @State private var showSheet = false
    @State private var showChattingQR = false
    @State private var afterSheet: (() -> Void)?
    @State private var swapCover: SwapView.Start?
    @State private var buyKaspaCover: BuyKaspaOpen?

    /// Anything of the flow on screen, or about to be (a sheet choice waiting to open its screen).
    private var isOpen: Bool {
        showSheet || afterSheet != nil || swapCover != nil || buyKaspaCover != nil || showChattingQR
    }

    private func syncPresence() {
        BuyKaspaFlowPresence.shared.isOpen = isOpen
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented) { open in
                guard open else { return }
                isPresented = false
                // off mainnet there's no crypto buy (ChangeNOW): the sheet says buying is mainnet
                // only, never straight to the coin list (audit 2026-12-10-5 M2)
                if DebitCardBuy.isOffered || offersReceive || AppSettings.activeNetwork != .mainnet || !Self.offersCrypto {
                    showSheet = true
                } else {
                    swapCover = .buy
                }
                syncPresence()
            }
            .onChange(of: showSheet) { _ in syncPresence() }
            .onChange(of: swapCover?.id) { _ in syncPresence() }
            .onChange(of: buyKaspaCover?.id) { _ in syncPresence() }
            .onDisappear { if isOpen { BuyKaspaFlowPresence.shared.isOpen = false } }
            .sheet(isPresented: $showSheet, onDismiss: {
                let next = afterSheet
                afterSheet = nil
                next?()
                syncPresence()
            }) {
                BuyKaspaSheet(
                    // mainnet only: ChangeNOW's payout and refund on testnet would be kaspatest:
                    // addresses (audit 2026-12-10-5 M2)
                    onCrypto: Self.offersCrypto ? { choose { swapCover = .buy } } : nil,
                    onDebitCard: DebitCardBuy.isOffered ? {
                        choose {
                            DebitCardBuy.open(openSwap: { swapCover = $0 },
                                              openPage: { buyKaspaCover = BuyKaspaOpen(resume: $0) })
                        }
                    } : nil,
                    onReceive: offersReceive ? { choose { showChattingQR = true } } : nil
                )
                .fittedSheetDetents(270)
                .presentationDragIndicator(.visible)
            }
            // Swap closed: anything of its trade still waiting is let go (audit 2026-12-01-2 M2)
            .fullScreenCover(item: $swapCover, onDismiss: { SwapService.shared.swapScreenClosed() }) { start in
                SwapView(start: start, buyToChatting: toChatting)
            }
            .fullScreenCover(item: $buyKaspaCover) { open in
                BuyKaspaView(resume: open.resume, preferChatting: toChatting)
            }
            .onChange(of: showChattingQR) { _ in syncPresence() }
            .sheet(isPresented: $showChattingQR) {
                NavigationStack {
                    if let wallet = WalletManager.shared.currentWallet {
                        ChattingAddressQRView(address: wallet.publicAddress, balanceSompi: wallet.balanceSompi)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("Done") { showChattingQR = false }
                                }
                            }
                    }
                }
            }
    }

    private func choose(_ next: @escaping () -> Void) {
        afterSheet = next
        showSheet = false
    }

    /// Buy Kaspa with Crypto: mainnet, with a coin to pay with in this App Store country (kUSDT or ChangeNOW's).
    @MainActor static var offersCrypto: Bool {
        AppSettings.activeNetwork == .mainnet && !SwapCoinChoiceList.everyCoin(includingKaspa: false).isEmpty
    }

    /// Anything to buy Kaspa with here: a funding card's Buy Kaspa shows only then (testnet keeps it, to say why).
    @MainActor static var offersBuying: Bool {
        AppSettings.activeNetwork != .mainnet || DebitCardBuy.isOffered || offersCrypto
    }
}

/// A funding card's Buy Kaspa flow is on screen. The card's hosts (the chat composers, the "not
/// enough funds" sheet) keep the card while it is: the card goes the moment the account is funded,
/// and the flow's screens (deposit, Purchase Complete, Add to Portfolio) would close with it.
@MainActor
final class BuyKaspaFlowPresence: ObservableObject {
    static let shared = BuyKaspaFlowPresence()
    @Published var isOpen = false
}

extension View {
    func buyKaspaFlow(isPresented: Binding<Bool>, toChatting: Bool = false, offersReceive: Bool = false) -> some View {
        modifier(BuyKaspaFlow(isPresented: isPresented, toChatting: toChatting, offersReceive: offersReceive))
    }
}
