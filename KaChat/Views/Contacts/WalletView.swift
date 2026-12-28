import SwiftUI
import UIKit

/// The Wallet tab: everything this account holds and what you can do with it. Kaspa's price chart up
/// top, then Assets (its screen lists Kaspa, opening Manage Addresses, and kUSDT, opening Manage kUSDT); then
/// Portfolio, Cold Storage, Your Usernames and Buy/Sell History as squares, two across. Send, Receive,
/// Request Payment, Swap and Buy rise out of the Transact pill at the bottom center.
struct WalletView: View {
    @EnvironmentObject private var walletManager: WalletManager
    @ObservedObject private var priceModel = KasPriceModel.shared
    /// The eye at the top right: what the account holds, hidden on this screen.
    @ObservedObject private var privacy = WalletPrivacy.shared
    /// Swap and Buy by App Store country (`transactItems`)
    @ObservedObject private var exchangeAvailability = ExchangeAvailability.shared

    /// Every revealed spending address together. Nil until it's known, which shows as a dash.
    @State private var spendingTotalSompi: UInt64?
    /// The pending coalesced refresh - see `scheduleRefresh`.
    @State private var refreshTask: Task<Void, Never>?
    @State private var appearRefreshedAt: Date?
    @State private var action: WalletAction?
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var toastStyle: ToastStyle = .success
    /// The Assets row, tapped: Kaspa and kUSDT (`WalletAssetsView`), pushed.
    @State private var showAssets = false
    /// The price card, tapped: the full Kaspa price chart, pushed.
    @State private var showPriceChart = false
    /// The Portfolio row, tapped: Portfolio, pushed.
    @State private var showPortfolio = false
    /// The Cold Storage row, tapped: its accounts, pushed.
    @State private var showColdStorage = false
    /// A token a notification named: Manage kUSDT (`TokenManageView`), pushed.
    @State private var openToken: WalletToken?
    /// Buy/Sell History (`SwapView(start: .history)`), full screen. An item, not a flag beside a
    /// separate start: a flag's cover read the start before it was set, so Swap History opened Swap.
    @State private var swapCover: SwapView.Start?
    /// This account has a trade in Buy/Sell History: its button shows only then (owner, 2026-12-25).
    @State private var hasTrades = !SwapService.shared.history.isEmpty
    /// Covenants, pushed from its square (owner, 2026-12-10) or a route to it (`Covenants.open`, `InsideTabRoute`).
    @State private var showCovenants = false
    /// Timed Vaults, pushed straight from the on-hold banner (owner, 2026-12-14).
    @State private var showVaults = false
    /// A reminder to check in, or that one left to them ended (`InheritanceRoute`).
    @State private var showInheritance = false
    /// Manage Addresses for Kaspa from a route (`ManageAddressesRoute`); Assets opens it too.
    @State private var showKaspaAddresses = false
    /// Buy's sheet (`BuyStartSheet`, owner 2026-12-01): the card purchases, going on in the sheet.
    @State private var showSwapChoice = false
    /// Swap's sheet (`SwapStartSheet`, owner 2026-12-01): kUSDT or Other Cryptos, going on in it.
    @State private var showSwapStart = false
    /// The pull's address sweep is still going (it runs on after the spinner ends).
    @State private var isScanningAddresses = false
    /// The cards above the squares, as last measured.
    @State private var topCardsHeight: CGFloat = 0
    /// Kaspa on hold to send from a Timed Vault: the Covenants square's red dot (owner, 2026-12-14).
    @ObservedObject private var vaults = WaitingPeriodManager.shared
    @ObservedObject private var inheritance = InheritanceManager.shared
    /// Claim Testnet Kaspa's faucet, full screen, and the chatting balance before it opened (to see the claim land).
    @State private var showFaucet = false
    @State private var faucetBalanceBefore: UInt64?
    /// The price card is drawn without its line (short of room), so `topCardsHeight` was measured without it.
    @State private var priceLineHidden = false
    /// .kachat names of this wallet in their grace period: the banner at the top.
    @ObservedObject private var expiredKachatNames = KachatExpiredNamesModel.shared

    private enum WalletAction: String, Identifiable {
        /// `receiveChoice`: Receive's sheet, the QR at once with Chatting Address and Fresh Address
        /// a switch apart (owner, 2026-12-01).
        case send, receiveChoice, request
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                PinnedListHeader(title: "Wallet")
                // one screen, no scrolling (owner, 2026-12-14): the squares take what the cards above leave, above
                // Transact. Still a scroll view, so pulling down scans, and so it scrolls only where nothing could fit.
                GeometryReader { viewport in
                    ScrollView {
                        if let wallet = walletManager.currentWallet {
                            content(wallet, viewportHeight: viewport.size.height)
                        }
                    }
                    .refreshable { await scanAndRefresh() }
                }
            }
            .background(Color(UIColor.systemBackground).ignoresSafeArea())
            .overlay { if walletManager.currentWallet != nil { actionsMenu } }
            .navigationTitle("Wallet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    // with no button at the left, one line of the fund button is too wide to stay in the middle beside the
                    // eye: it wraps to two there, as on Chats
                    balanceToolbarView
                        .frame(maxWidth: hasTrades ? nil : 230)
                }
                // Buy/Sell History, at the top left (owner, 2026-12-10; a square before, which is Covenants now), only
                // with a trade in it (owner, 2026-12-25)
                if hasTrades {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button {
                            Haptics.impact(.light)
                            swapCover = .history
                        } label: {
                            Image(systemName: "clock.arrow.circlepath")
                        }
                        .accessibilityLabel(Text("Buy/Sell History"))
                    }
                }
                // hides every amount on this screen but Kaspa's price (owner, 2026-12-09)
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Haptics.impact(.light)
                        withAnimation(.easeInOut(duration: 0.15)) { privacy.valuesHidden.toggle() }
                    } label: {
                        Image(systemName: privacy.valuesHidden ? "eye.slash" : "eye")
                    }
                    .accessibilityLabel(privacy.valuesHidden ? "Show amounts" : "Hide amounts")
                }
            }
            // the list alone, not the whole service, which publishes on every keystroke of an order
            .onReceive(SwapService.shared.$history) { hasTrades = !$0.isEmpty }
            .toast(message: toastMessage, style: toastStyle)
            .sheet(item: $action) { action in
                switch action {
                case .send:
                    // "What are you sending?" first: Kaspa or a token
                    SendAssetChooser(kaspaTotal: totalSompi(walletManager.currentWallet))
                case .receiveChoice:
                    receiveChoiceSheet
                case .request:
                    CreatePaymentRequestView()
                }
            }
            .fullScreenCover(isPresented: $showFaucet, onDismiss: {
                guard let address = walletManager.currentWallet?.publicAddress else { return }
                let before = faucetBalanceBefore
                Task {
                    if await TestnetFaucet.checkForClaim(address: address, balanceBefore: before) {
                        showToast(AppLocalization.string("Testnet Kaspa received."))
                    }
                }
            }) {
                InAppBrowserScreen(url: TestnetFaucet.faucetURL, notice: TestnetFaucet.notice) { showFaucet = false }
            }
            .navigationDestination(isPresented: $showAssets) {
                WalletAssetsView(kaspaSompi: totalSompi(walletManager.currentWallet)) { await refresh(force: true) }
            }
            .navigationDestination(isPresented: $showPriceChart) {
                KasPriceChartScreen(viewModel: .shared)
            }
            .navigationDestination(isPresented: $showPortfolio) {
                PortfolioView(embedded: true)
            }
            .navigationDestination(isPresented: $showColdStorage) {
                ColdStorageListView()
            }
            .navigationDestination(isPresented: $showCovenants) {
                MoneyRulesView()
            }
            .navigationDestination(isPresented: $showInheritance) {
                InheritanceView()
            }
            .navigationDestination(isPresented: $showVaults) {
                WaitingPeriodsView()
            }
            .navigationDestination(isPresented: $showKaspaAddresses) {
                ManageAddressesView()
            }
            .navigationDestination(isPresented: Binding(get: { openToken != nil }, set: { if !$0 { openToken = nil } })) {
                if let openToken { TokenManageView(token: openToken) }
            }
            // a tapped "Received kUSDT" notification (`TokenRoute`): its Manage screen
            .onReceive(NotificationCenter.default.publisher(for: .openToken)) { _ in takeTokenRoute() }
            // a link to Portfolio or Cold Storage (`InsideTabRoute`)
            .onReceive(NotificationCenter.default.publisher(for: .openInsideTab)) { _ in
                takeInsideRoute()
                takeVaultsRoute()
                takeInheritanceRoute()
                takeManageAddressesRoute()
            }
            // a route elsewhere: Wallet's sheets don't stay over the screen it opens (audit 2026-12-08-3 M8)
            .onReceive(NotificationCenter.default.publisher(for: .routeClosesTabSheets)) { _ in
                guard TabSheets.canClose else { return }
                action = nil
                showSwapChoice = false
                showSwapStart = false
                swapCover = nil
            }
            .fullScreenCover(item: $swapCover) { start in
                SwapView(start: start)
            }
            // Buy and Swap: a full-height sheet whose choice goes on in the same sheet, as Send's
            // (owner, 2026-12-01)
            .sheet(isPresented: $showSwapChoice) {
                BuyStartSheet()
            }
            .sheet(isPresented: $showSwapStart) {
                SwapStartSheet()
            }
            // keeps a debit card order followed (it was the Wallet card's job)
            .task(id: walletManager.currentWallet?.publicAddress) {
                CardBuyTracker.shared.ensurePolling()
            }
            .onAppear {
                takeTokenRoute()
                takeInsideRoute()
                takeVaultsRoute()
                takeInheritanceRoute()
                takeManageAddressesRoute()
                priceModel.refreshIfStale()
                // Decided before the tap, so Receive opens on a code rather than a spinner.
                Task { await warmReceiveAddress() }
                // The network part at most every 30 s: switching tabs back and forth would start
                // these requests each time. Arriving funds still refresh at once, below.
                if let at = appearRefreshedAt, Date().timeIntervalSince(at) < 30 { return }
                appearRefreshedAt = Date()
                Task { await refresh(force: false) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .ownAddressUtxoActivity)) { _ in
                scheduleRefresh()
            }
            .onReceive(NotificationCenter.default.publisher(for: .ownAddressActivity)) { _ in
                scheduleRefresh()
            }
            .onChange(of: walletManager.currentWallet?.publicAddress) { _ in
                // The total belongs to the account it was read for: a dash until the new one's lands.
                spendingTotalSompi = nil
                scheduleRefresh()
            }
        }
    }

    /// Transact's room at the bottom: the pill (56) on its 16 of padding, and a little air.
    private static let transactClearance: CGFloat = 84
    /// The squares' two rows at their smallest (compact, name and value side by side).
    private static let squaresMinHeight: CGFloat = 2 * 46 + 10

    private func content(_ wallet: Wallet, viewportHeight: CGFloat) -> some View {
        // the price card's line goes when the squares couldn't keep their full size with it, worked out against the cards as
        // they'd be with it, so it doesn't flip back and forth
        let lineShown = topCardsHeight == 0 || !priceLineHidden
        let roomWithLine = viewportHeight - topCardsHeight - 16 - 8 - Self.transactClearance - (lineShown ? 0 : TrendCard.lineHeight)
        let showsLine = roomWithLine >= 2 * WalletSquare.fullMinHeight + 10
        let squaresHeight = max(Self.squaresMinHeight, roomWithLine + (showsLine ? 0 : TrendCard.lineHeight))
        return VStack(alignment: .leading, spacing: 16) {
            topCards(wallet, showsPriceLine: showsLine)
                                // read straight from the layout: a preference here kept an early, taller reading (2026-12-14)
                .background(GeometryReader { g in
                    Color.clear
                        .onAppear { topCardsHeight = g.size.height }
                        .onChange(of: g.size.height) { topCardsHeight = $0 }
                })
            squares(height: squaresHeight)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, Self.transactClearance)
    }

    /// Everything above the squares, measured so the squares fill the rest.
    private func topCards(_ wallet: Wallet, showsPriceLine: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            // one of your .kachat names expired and is in grace: renew it in time (at the top of
            // the Wallet tab, as KaPay has it)
            if !expiredKachatNames.visible.isEmpty {
                KachatExpiredNamesBanner(model: expiredKachatNames)
            }
            // Kaspa's price (owner, 2026-12-02)
            WalletPriceCard(showsLine: showsPriceLine) { showPriceChart = true }
                .onAppear { priceLineHidden = !showsPriceLine }
                .onChange(of: showsPriceLine) { priceLineHidden = !$0 }
            // one row for everything held (owner, 2026-12-02; a row per asset here before)
            WalletAssetsRow(kaspaSompi: totalSompi(wallet)) { showAssets = true }
            if isScanningAddresses {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Scanning your addresses for balances…")
                }
                .font(.footnote)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity)
                .transition(.opacity)
            }
            // No Notifications card: they are behind Profile's bell since 2026-11-21, with KaPost's.
        }
    }

    // MARK: - Balance

    /// The chatting balance, as the other tabs show it; at 0, the fund button.
    private var balanceToolbarView: some View {
        FundOrBalance(balanceSompi: walletManager.currentWallet?.balanceSompi, isMasked: privacy.valuesHidden) { chattingBalance }
    }

    private var chattingBalance: some View {
        let sompi = walletManager.currentWallet?.balanceSompi
        return HStack(spacing: 6) {
            Image("KaspaLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 15, height: 15)
            Text(verbatim: privacy.valuesHidden ? PortfolioFormat.masked
                 : sompi.map(KaspaUnit.amount) ?? "-- \(KaspaUnit.symbol)")
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .foregroundColor(.secondary)
        }
    }

    /// Both parts or a dash: a total missing one of them would read as the whole balance.
    private func totalSompi(_ wallet: Wallet?) -> UInt64? {
        guard let chatting = wallet?.balanceSompi, let spendingTotalSompi else { return nil }
        return chatting + spendingTotalSompi
    }

    /// Opens the token a notification named, once the tab is on screen (a push onto a stack
    /// that isn't showing yet came up blank).
    private func takeTokenRoute() {
        guard TokenRoute.pending != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard let id = TokenRoute.pending else { return }
            guard roomFor("token", { takeTokenRoute() }) else { return }
            TokenRoute.pending = nil
            // whatever else was pushed here makes room (audit 2026-12-03 L9)
            let wasPushed = clearPushed()
            let token = TokenWallet.shared.tokens.first(where: { $0.id == id }) ?? .kusdt
            guard !wasPushed else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { openToken = token }
                return
            }
            openToken = token
        }
    }

    /// Whatever was pushed here makes room for what a route opens (audit 2026-12-05-2 L9: every flag, so two
    /// destinations are never on at once). True when something was.
    private func clearPushed() -> Bool {
        let was = showAssets || showPortfolio || showColdStorage || showPriceChart || openToken != nil || showKaspaAddresses || showInheritance
            || showVaults || showCovenants
        showKaspaAddresses = false
        showVaults = false
        showCovenants = false
        showAssets = false
        showPriceChart = false
        showPortfolio = false
        showColdStorage = false
        showInheritance = false
        openToken = nil
        return was
    }

    /// Portfolio or Cold Storage from a link, the same way; whatever else was pushed here makes room.
    /// The on-hold banner, tapped (`VaultsRoute`): Timed Vaults, whatever else was pushed here making room.
    private func takeVaultsRoute() {
        guard VaultsRoute.pending else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard VaultsRoute.pending else { return }
            guard roomFor("takeVaultsRoute", { takeVaultsRoute() }) else { return }
            VaultsRoute.pending = false
            guard !showVaults else { return }
            showAssets = false
            showPriceChart = false
            openToken = nil
            showPortfolio = false
            showColdStorage = false
            showCovenants = false
            showKaspaAddresses = false
            showInheritance = false
            showVaults = true
        }
    }

    /// Inheritance, whatever else was pushed here making room.
    private func takeInheritanceRoute() {
        guard InheritanceRoute.pending else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard InheritanceRoute.pending else { return }
            guard roomFor("takeInheritanceRoute", { takeInheritanceRoute() }) else { return }
            InheritanceRoute.pending = false
            guard !showInheritance else { return }
            let wasPushed = clearPushed() || showVaults || showCovenants
            showVaults = false
            showCovenants = false
            DispatchQueue.main.asyncAfter(deadline: .now() + (wasPushed ? 0.5 : 0)) { showInheritance = true }
        }
    }

    /// Manage Addresses for Kaspa, whatever else was pushed here making room.
    private func takeManageAddressesRoute() {
        guard ManageAddressesRoute.pending else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard ManageAddressesRoute.pending else { return }
            guard roomFor("takeManageAddressesRoute", { takeManageAddressesRoute() }) else { return }
            ManageAddressesRoute.pending = false
            guard !showKaspaAddresses else { return }
            let wasPushed = clearPushed() || showVaults || showCovenants
            showVaults = false
            showCovenants = false
            // a pop and a push at once can be dropped: the push a moment after
            DispatchQueue.main.asyncAfter(deadline: .now() + (wasPushed ? 0.5 : 0)) { showKaspaAddresses = true }
        }
    }

    private func takeInsideRoute() {
        guard let asked = InsideTabRoute.pending, asked.home == .wallet else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard let tab = InsideTabRoute.pending, tab.home == .wallet else { return }
            guard roomFor("inside", { takeInsideRoute() }) else { return }
            InsideTabRoute.pending = nil
            let isUp = (tab == .portfolio && showPortfolio) || (tab == .coldStorage && showColdStorage) || (tab == .covenants && showCovenants)
            guard !isUp else { return }
            // one at a time: a pop and a push in the same moment can both be dropped, and two screens could stay pushed
            // (audit 2026-12-16 N7)
            let wasPushed = clearPushed()
            DispatchQueue.main.asyncAfter(deadline: .now() + (wasPushed ? 0.5 : 0)) {
                showPortfolio = tab == .portfolio
                showColdStorage = tab == .coldStorage
                showCovenants = tab == .covenants
            }
        }
    }

    /// Whether what's pushed here may go. Not while a sheet on it can't be closed (a vault being paid for): the route runs once it can.
    private func roomFor(_ key: String, _ again: @escaping @MainActor () -> Void) -> Bool {
        guard !TabSheets.canClose else { return true }
        TabSheets.whenFree("wallet.\(key)", again)
        return false
    }

    // MARK: - Actions

    /// Send, Receive, Request Payment, Swap and Buy, out of one pill, Transact, at the bottom center (owner, 2026-12-02;
    /// a row of four round buttons under the balance before). Swap is kUSDT or other cryptos, either
    /// way round; Buy is by debit card, Kaspa or kUSDT (owner, 2026-12-01).
    private var actionsMenu: some View {
        FloatingActionMenu(
            icon: "arrow.up.arrow.down",
            label: "Actions",
            width: 264,
            pillTitle: "Transact",
            items: transactItems
        )
    }

    /// Swap and Buy only where a provider may be offered, by App Store country (owner, 2026-12-15; App Review
    /// 3.1.5(iii)). Testnet keeps Buy, which says card buying is mainnet only.
    private var transactItems: [FloatingActionMenu.Item] {
        _ = exchangeAvailability.country
        var items: [FloatingActionMenu.Item] = [
            .init(title: "Send", icon: "arrow.up") { action = .send },
            .init(title: "Receive", icon: "arrow.down") { action = .receiveChoice },
            .init(title: "Request Payment", icon: "doc.text") { action = .request },
        ]
        if ExchangeAvailability.allows(.kusdtPool) || (AppSettings.activeNetwork == .mainnet && ExchangeAvailability.allows(.changeNow)) {
            items.append(.init(title: "Swap", icon: "arrow.left.arrow.right") { showSwapStart = true })
        }
        if DebitCardBuy.isOffered {
            items.append(.init(title: "Buy with Debit Card", icon: "creditcard") { showSwapChoice = true })
        }
        return items + faucetItems
    }

    /// Testnet only: free TN10 coins for the chatting address, from the faucet (owner, 2026-12-14: in Transact, a card on
    /// Wallet before). Off for a day after a claim, saying when it's back.
    private var faucetItems: [FloatingActionMenu.Item] {
        guard AppSettings.activeNetwork == .testnet, let address = walletManager.currentWallet?.publicAddress else { return [] }
        let until = TestnetFaucet.unlockDate(for: address)
        return [.init(title: "Claim Testnet Kaspa",
                      hint: until.map { TestnetFaucet.lockedNote(until: $0) } ?? "",
                      icon: "drop.fill", startsGroup: true,
                      showsHint: until != nil, isDisabled: until != nil) {
            TestnetFaucet.prepare(address: address)
            faucetBalanceBefore = walletManager.currentWallet?.balanceSompi
            showFaucet = true
        }]
    }

    /// Receive (owner, 2026-12-12): a full-height sheet asking what you want to receive (Kaspa on a fresh
    /// quantum-resistant address, kUSDT on a fresh regular one), then its QR.
    private var receiveChoiceSheet: some View {
        ReceiveSwitcherSheet()
    }

    /// Portfolio, Cold Storage, Your Usernames and Covenants as squares, two across (owner, 2026-12-10: Covenants back from
    /// Kaspa Hub in Buy/Sell History's place, which is an icon at the top left now). Portfolio and Cold Storage left
    /// Kaspa Hub for here.
    /// `height`: the two rows and the gap between, filled (owner, 2026-12-14: Wallet is one screen). Rows too short for
    /// a square's two lines draw them compact, on one line.
    private func squares(height: CGFloat) -> some View {
        let rowHeight = max(0, (height - 10) / 2)
        return VStack(spacing: 10) {
            HStack(spacing: 10) {
                square("Portfolio", systemImage: AppTab.portfolio.icon, tint: WalletSquare.Tint.portfolio,
                       detail: AnyView(WalletPortfolioValueText())) {
                    showPortfolio = true
                }
                square("Cold Storage", systemImage: AppTab.coldStorage.icon, tint: WalletSquare.Tint.coldStorage,
                       detail: AnyView(ColdStorageCountText())) {
                    showColdStorage = true
                }
            }
            .frame(height: rowHeight)
            HStack(spacing: 10) {
                // moved here from Profile (owner's call, 2026-11-19), as KaPay's Wallet tab has it
                YourDomainsCard(onToast: { message, style in showToast(message, style: style) })
                // what's held under covenants: gifts not yet opened, and any waiting period
                square("Covenants", systemImage: AppTab.covenants.icon, tint: WalletSquare.Tint.history,
                       detail: AnyView(CovenantsHeldText()), dot: !vaults.waiting.isEmpty || inheritance.readyCount > 0) {
                    showCovenants = true
                }
            }
            .frame(height: rowHeight)
        }
        .environment(\.walletSquareCompact, rowHeight < WalletSquare.fullMinHeight)
    }

    private func square(_ title: LocalizedStringKey, systemImage: String, tint: Color, detail: AnyView, dot: Bool = false,
                        perform: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            perform()
        } label: {
            WalletSquare(title: title, systemImage: systemImage, detail: detail, tint: tint, dot: dot)
        }
        .buttonStyle(WalletSquarePressStyle())
    }

    // MARK: - Loading

    /// Coalesces the bursts `.ownAddressUtxoActivity` arrives in.
    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            await refresh(force: true)
        }
    }

    /// Pull to refresh (owner's call, 2026-11-20): every address scanned for what it holds, every
    /// time. The balances are read first and the spinner ends there; then Kaspa's Discover (the
    /// spending chain swept for balances and domains, any found put on Manage Addresses) and
    /// kUSDT's (the addresses on the list, and only for an account with kUSDT history: audit
    /// 2026-12-10-6, privacy) run side by side, shown under the Assets row, and the balances
    /// are read again when they finish.
    private func scanAndRefresh() async {
        Task { await PortfolioViewModel.shared.refreshPriceAsync() }
        await refresh(force: true)
        guard !isScanningAddresses else { return }
        withAnimation { isScanningAddresses = true }
        let account = walletManager.currentWallet?.publicAddress
        Task { @MainActor in
            async let kaspa = walletManager.discoverSpendingAddresses()
            async let tokens: Void = discoverTokens()
            async let others = OtherWalletFinder.shared.look(asks: true)
            _ = await (kaspa, tokens, others)
            if walletManager.currentWallet?.publicAddress == account { await refresh(force: true) }
            withAnimation { isScanningAddresses = false }
        }
    }

    private func discoverTokens() async {
        for token in TokenWallet.shared.tokens {
            _ = await TokenWallet.shared.discoverHoldings(of: token) { _, _ in }
        }
    }

    private func refresh(force: Bool) async {
        _ = try? await walletManager.refreshBalance(force: force)
        await loadSpendingTotal()
    }

    private func loadSpendingTotal() async {
        // A read that finishes after an account switch belongs to the old account: dropped.
        let account = walletManager.currentWallet?.publicAddress
        // The whole set, in ONE call - a per-address loop would be dozens of requests on a wallet
        // that has been used, and the node takes the list.
        let all = walletManager.allSpendingAddresses()
        // No list means the addresses couldn't be worked out, not that they hold nothing: a dash.
        guard !all.isEmpty else {
            spendingTotalSompi = nil
            return
        }
        // A failure leaves the previous total in place: a few seconds stale reads better than a
        // figure that vanishes because one request timed out.
        if let read = try? await NodePoolService.shared.getUtxosByAddressesSourced(all),
           walletManager.currentWallet?.publicAddress == account {
            // an empty answer from the REST API alone is unknown ("--"), never part of the sum as 0 (audit 2026-12-08-5 L28)
            spendingTotalSompi = read.fromRest && read.utxos.isEmpty ? nil : read.utxos.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            TotalKaspa.shared.noteOthers(spendingTotalSompi, account: account)
        }
    }

    private func warmReceiveAddress() async {
        // Receive > Kaspa's quantum-resistant one too, so it opens at once (owner, 2026-12-12)
        _ = await walletManager.freshQuantumReceiveSlot()
        guard let address = await walletManager.freshReceiveAddress() else { return }
        ReceiveAddressWarmCache.store(address, for: walletManager.currentWallet?.publicAddress)
        ProfileQRCodeCache.preload(address: address, completion: nil)
    }

    private func showToast(_ message: String, style: ToastStyle = .success) {
        let token = UUID()
        toastToken = token
        toastStyle = style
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

/// What Buy Kaspa with Debit Card opens with: an order still on its way, or a new one.
struct BuyKaspaOpen: Identifiable {
    let id = UUID()
    let resume: CardBuy?
}

/// What Kaspa is worth in your currency. Testnet coins aren't worth anything.
@MainActor
private func kaspaValue(_ sompi: UInt64?, _ priceModel: KasPriceModel) -> Double? {
    guard let sompi, AppSettings.load().networkType == .mainnet,
          let price = priceModel.currentPriceUsd, price > 0 else { return nil }
    return Double(sompi) / 100_000_000.0 * price
}

private func walletCard() -> some View {
    RoundedRectangle(cornerRadius: 18, style: .continuous)
        .fill(.regularMaterial)
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(KPalette.hairline, lineWidth: 0.8)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
}

/// Wallet's one Assets row (owner, 2026-12-02): the Kaspa and kUSDT logos together, and what
/// everything is worth. Its own view, so kUSDT's updates redraw only it, not the whole tab.
private struct WalletAssetsRow: View {
    let kaspaSompi: UInt64?
    let onOpen: () -> Void
    @ObservedObject private var tokens = TokenWallet.shared
    @ObservedObject private var priceModel = KasPriceModel.shared
    @ObservedObject private var privacy = WalletPrivacy.shared

    var body: some View {
        Button {
            Haptics.impact(.light)
            onOpen()
        } label: {
            HStack(spacing: 14) {
                HStack(spacing: -12) {
                    Image("KaspaLogo").resizable().scaledToFit().frame(width: 36, height: 36)
                        .zIndex(1)
                    ForEach(tokens.tokens) { token in
                        TokenIcon(token: token, size: 36)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Assets")
                        .font(.headline)
                        .foregroundColor(.primary)
                    // what a tap leads to (owner, 2026-12-06)
                    Text("Tap to Manage Addresses")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 8)
                if let worth {
                    Text(verbatim: privacy.valuesHidden ? PortfolioFormat.masked : worth)
                        .font(.headline.monospacedDigit())
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                Image(systemName: "chevron.forward")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(walletCard())
        .task { await tokens.refreshIfStale() }
    }

    /// One figure in US dollars; in another currency the dollars stay beside Kaspa's value, never
    /// added to it. Nothing on testnet or with no price; a dash while a balance is unknown.
    private var worth: String? {
        guard AppSettings.load().networkType == .mainnet, let price = priceModel.currentPriceUsd, price > 0 else { return nil }
        guard let kaspa = kaspaValue(kaspaSompi, priceModel) else { return "--" }
        var dollars = 0.0
        var dollarTexts: [String] = []
        for token in tokens.tokens where token.isDollarStable {
            guard let units = tokens.balance(of: token) else { return "--" }
            guard units > 0 else { continue }
            dollars += Double(units) / pow(10, Double(token.decimals))
            if let text = TokenAmount.dollars(units, token: token) { dollarTexts.append(text) }
        }
        let currency = priceModel.currentCurrency
        if currency == .usDollar { return formatFiatAmount(kaspa + dollars, currency: currency) }
        return ([formatFiatAmount(kaspa, currency: currency)] + dollarTexts).joined(separator: " + ")
    }
}

/// Assets (owner, 2026-12-02): what the account holds, a row each. Kaspa with its total (chatting and
/// spending) opens Manage Addresses; kUSDT opens Manage kUSDT.
private struct WalletAssetsView: View {
    let kaspaSompi: UInt64?
    let onRefresh: () async -> Void
    @ObservedObject private var priceModel = KasPriceModel.shared
    @State private var showManageAddresses = false
    @State private var openToken: WalletToken?

    var body: some View {
        VStack(spacing: 0) {
            PinnedListHeader(title: "Assets")
            ScrollView {
                VStack(spacing: 0) {
                    WalletBalanceRow(
                        icon: AnyView(Image("KaspaLogo").resizable().scaledToFit().frame(width: 36, height: 36)),
                        name: AppLocalization.string("Kaspa"),
                        amount: kaspaSompi.map(KaspaUnit.groupedAmount) ?? "--",
                        value: kaspaValue(kaspaSompi, priceModel).map { formatFiatAmount($0, currency: priceModel.currentCurrency) }
                    ) {
                        showManageAddresses = true
                    }
                    WalletTokenRows { openToken = $0 }
                }
                .background(walletCard())
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .refreshable {
                await onRefresh()
                await TokenWallet.shared.refresh()
            }
        }
        .background(Color(UIColor.systemBackground).ignoresSafeArea())
        .navigationTitle("Assets")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { BalanceToolbarLabel() }
        }
        .navigationDestination(isPresented: $showManageAddresses) {
            ManageAddressesView()
        }
        .navigationDestination(isPresented: Binding(get: { openToken != nil }, set: { if !$0 { openToken = nil } })) {
            if let openToken { TokenManageView(token: openToken) }
        }
    }
}

/// One row of Assets: the asset's logo and name, its
/// total and what it's worth, and a tap to its screen.
private struct WalletBalanceRow: View {
    let icon: AnyView
    let name: String
    let amount: String
    let value: String?
    let perform: () -> Void

    var body: some View {
        Button {
            Haptics.impact(.light)
            perform()
        } label: {
            HStack(spacing: 14) {
                icon
                Text(verbatim: name)
                    .font(.headline)
                    .foregroundColor(.primary)
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(verbatim: amount)
                        .font(.headline.monospacedDigit())
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    if let value {
                        Text(verbatim: value)
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                }
                Image(systemName: "chevron.forward")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Assets' token rows (kUSDT), each opening the token's screen.
private struct WalletTokenRows: View {
    let onOpen: (WalletToken) -> Void
    @ObservedObject private var tokens = TokenWallet.shared

    var body: some View {
        ForEach(tokens.tokens) { token in
            Divider().padding(.leading, 66)
            let units = tokens.balance(of: token)
            WalletBalanceRow(
                icon: AnyView(TokenIcon(token: token, size: 36)),
                name: token.symbol,
                amount: units.map { TokenAmount.amount($0, token: token) } ?? "--",
                value: units.flatMap { TokenAmount.dollars($0, token: token) }
            ) {
                onOpen(token)
            }
        }
        .task { await tokens.refreshIfStale() }
    }
}

/// Wallet's eye (owner, 2026-12-09): hides what the account holds on the Wallet screen (the top bar's
/// balance, Assets' worth, Portfolio's value), never Kaspa's price. Kept across launches.
@MainActor
final class WalletPrivacy: ObservableObject {
    static let shared = WalletPrivacy()
    private static let key = "kachat_wallet_values_hidden"
    @Published var valuesHidden = UserDefaults.standard.bool(forKey: WalletPrivacy.key) {
        didSet { UserDefaults.standard.set(valuesHidden, forKey: Self.key) }
    }
}

/// One of Wallet's squares: the icon at the top, the name at the bottom and a figure under it (what
/// it's worth, or how many it holds). `badge` sits at the top right.
struct WalletSquare: View {
    let title: LocalizedStringKey
    let systemImage: String
    let detail: AnyView
    var badge: AnyView? = nil
    /// The square's color (owner, 2026-12-07: "looks nicer and pops more"; then all K's green, `WalletSquare.Tint`).
    var tint: Color = .accentColor
    /// A red dot on its icon, as the dock's Wallet has: where to go next (Covenants, while Kaspa is on hold to send).
    var dot = false

    enum Tint {
        static let portfolio = Color.accentColor
        static let coldStorage = Color.accentColor
        static let usernames = Color.accentColor
        static let history = Color.accentColor
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 22, style: .continuous) }
    /// Rows shorter than this draw the square compact (`walletSquareCompact`).
    static let fullMinHeight: CGFloat = 100
    @Environment(\.walletSquareCompact) private var compact

    var body: some View {
        Group {
            if compact { compactBody } else { fullBody }
        }
        .background(
            ZStack(alignment: .bottomTrailing) {
                shape.fill(KPalette.cardBase)
                shape.fill(LinearGradient(colors: [tint.opacity(0.30), tint.opacity(0.04)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
                // the icon again, big and faint in the corner
                Image(systemName: systemImage)
                    .font(.system(size: compact ? 56 : 84, weight: .bold))
                    .foregroundColor(tint.opacity(0.10))
                    .rotationEffect(.degrees(-12))
                    .offset(x: 18, y: 18)
                    .accessibilityHidden(true)
            }
            .clipShape(shape)
        )
        .overlay(
            shape.strokeBorder(LinearGradient(colors: [tint.opacity(0.6), tint.opacity(0.08)],
                                              startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
        )
        .shadow(color: tint.opacity(0.14), radius: 12, x: 0, y: 6)
        .contentShape(shape)
    }

    private var icon: some View {
        Image(systemName: systemImage)
            .font(.scaled(size: 16, weight: .bold))
            .foregroundColor(.black)
            .frame(width: 36, height: 36)
            .background(Circle().fill(LinearGradient(colors: [tint, tint.opacity(0.72)],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing)))
            .shadow(color: tint.opacity(0.55), radius: 8, x: 0, y: 3)
            .overlay(alignment: .topTrailing) { if dot { RedDot().offset(x: 3, y: -3) } }
    }

    /// Short rows (a small phone, banners above): the icon, then the name over the value; shorter still, all on one line.
    private var compactBody: some View {
        ViewThatFits(in: .vertical) {
            twoLineBody
            oneLineBody
        }
    }

    private var oneLineBody: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: systemImage)
                .font(.scaled(size: 13, weight: .bold))
                .foregroundColor(.black)
                .frame(width: 28, height: 28)
                .background(Circle().fill(LinearGradient(colors: [tint, tint.opacity(0.72)],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing)))
                .overlay(alignment: .topTrailing) { if dot { RedDot().offset(x: 3, y: -3) } }
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundColor(.primary)
                .lineLimit(2)
                .minimumScaleFactor(0.75)
            Spacer(minLength: 4)
            // the value whole, the name giving way
            detail
                .font(.subheadline.weight(.bold).monospacedDigit())
                .foregroundColor(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            if let badge { badge }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var twoLineBody: some View {
        HStack(alignment: .center, spacing: 10) {
            icon
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                HStack(spacing: 6) {
                    ZStack(alignment: .leading) {
                        Text(verbatim: " ").accessibilityHidden(true)
                        detail.minimumScaleFactor(0.5)
                    }
                    .font(.headline.weight(.bold).monospacedDigit())
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    if let badge { badge }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        // its own room, so a row shorter than this takes the one-line form instead (`ViewThatFits`)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var fullBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 6) {
                icon
                // its name beside the icon, white and bold, as Kaspa Price and Assets are (owner, 2026-12-08)
                Text(title)
                    .font(.headline)
                    .foregroundColor(.primary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 36, alignment: .leading)
                    .padding(.leading, 4)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.bold))
                    .foregroundColor(tint.opacity(0.85))
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 10)
            // its line is kept with nothing to say, so the squares stay level
            // a badge ("1 Expired") beside the value, never beside the name, which it left no room (audit 2026-12-08-3 L29)
            HStack(alignment: .center, spacing: 6) {
                ZStack(alignment: .leading) {
                    Text(verbatim: " ").accessibilityHidden(true)
                    detail.minimumScaleFactor(0.5)
                }
                .font(.title3.weight(.bold).monospacedDigit())
                .foregroundColor(.primary)
                .lineLimit(1)
                if let badge {
                    Spacer(minLength: 0)
                    badge
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

/// Wallet's squares drawn on one line (rows too short for two), set by `WalletView.squares(height:)`.
private struct WalletSquareCompactKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var walletSquareCompact: Bool {
        get { self[WalletSquareCompactKey.self] }
        set { self[WalletSquareCompactKey.self] = newValue }
    }
}


/// A Wallet square pressed: it sinks a little, then springs back.
struct WalletSquarePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .brightness(configuration.isPressed ? -0.04 : 0)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// How many Cold Storage accounts are watched, multisig wallets too.
private struct ColdStorageCountText: View {
    @EnvironmentObject private var walletManager: WalletManager
    @ObservedObject private var manager = ColdStorageManager.shared
    @ObservedObject private var multisig = MultisigManager.shared

    var body: some View {
        Text(verbatim: "\(manager.accounts.count + (MultisigManager.isAvailable ? multisig.wallets.count : 0))")
            .task(id: walletManager.currentWallet?.publicAddress) { manager.ensureTiedToSignedInAccount() }
    }
}

/// The Kaspa held under covenants, on Wallet's Covenants square: gifts not yet opened and any waiting period. Hidden with
/// the eye, as every amount on Wallet is.
private struct CovenantsHeldText: View {
    @ObservedObject private var gifts = KaspaGiftManager.shared
    @ObservedObject private var waiting = WaitingPeriodManager.shared
    @ObservedObject private var inheritance = InheritanceManager.shared
    @ObservedObject private var privacy = WalletPrivacy.shared

    var body: some View {
        let (held, overflow) = gifts.lockedSompi.addingReportingOverflow(waiting.totalSompi.addingSaturated(inheritance.totalSompi))
        Text(verbatim: privacy.valuesHidden ? PortfolioFormat.masked : "\(KaspaUnit.plain(overflow ? UInt64.max : held)) \(KaspaUnit.symbol)")
            .monospacedDigit()
            .lineLimit(1)
    }
}

/// Receive (owner, 2026-12-12): "What do you want to receive?" first, then that address's QR, with Back to the choice
/// (the Chatting Address isn't offered: it's only for an account with no spending keys here):
/// - Kaspa: a fresh quantum-resistant address (`freshQuantumReceiveSlot`, handed out as shown by `handOutQuantumReceive`), Kaspa only;
/// - kUSDT: a fresh regular address (`freshReceiveAddress`), which takes Kaspa too;
/// - Kaspa Gift: the camera, or paste a gift's link (`KaspaGiftReceiveView`).
/// (The Fresh Address / Chatting Address pills of 2026-12-01 are gone.)
///
/// A fresh address is worked out once per page (audit 2026-12-01-2 D5) and revealed (watched for payments, kept off
/// Manage Addresses until something lands) only once it's really handed out: on screen for a moment, or copied (L9). An
/// account whose spending keys can't be derived here (no words on this phone) goes straight to the Chatting Address,
/// with no choice (D1).
private struct ReceiveSwitcherSheet: View {
    enum Page: Hashable { case chatting, kaspa, kusdt }
    @EnvironmentObject private var walletManager: WalletManager
    @Environment(\.dismiss) private var dismiss
    /// nil: the choice.
    @State private var page: Page?
    /// nil until checked as the sheet opens.
    @State private var keysAvailable: Bool?
    /// Receive Kaspa Gift, tapped: the camera takes the sheet over.
    @State private var receivesGift = false
    /// Kaspa, tapped: which address it goes to, the Chatting Address or a fresh quantum-resistant one (owner, 2026-12-14).
    @State private var choosingKaspaAddress = false
    /// Which way the next change slides.
    @State private var forward = true
    /// The Kaspa page's address, worked out while the choice shows, so its page slides in complete.
    @State private var readySlot: (index: Int, address: String)?

    var body: some View {
        ZStack {
            if receivesGift {
                KaspaGiftReceiveView().movesAsOne().transition(slide)
            } else if let page {
                addresses(page).movesAsOne().transition(slide)
            } else if choosingKaspaAddress {
                kaspaAddressChoice.movesAsOne().transition(slide)
            } else {
                choice.movesAsOne().transition(slide)
                    .task { await prepare() }
            }
        }
        .onAppear(perform: checkKeys)
    }

    private var slide: AnyTransition {
        .asymmetric(insertion: .move(edge: forward ? .trailing : .leading), removal: .move(edge: forward ? .leading : .trailing))
    }

    /// As Send's steps: the leaving screen is drawn with the new direction before it slides out.
    private func go(forward: Bool, _ change: @escaping () -> Void) {
        self.forward = forward
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { change() }
        }
    }

    /// The addresses and their QR codes, ready before any is asked for: one landing while its page slid in made the page
    /// come together in pieces (owner, 2026-12-16). Nothing is handed out by this.
    private func prepare() async {
        let account = walletManager.currentWallet?.publicAddress
        await ReceiveQRCache.prepare(account)
        await ReceiveQRCache.prepare(ReceiveAddressWarmCache.address(for: account))
        let slot = await walletManager.freshQuantumReceiveSlot()
        guard !Task.isCancelled, walletManager.currentWallet?.publicAddress == account else { return }
        await ReceiveQRCache.prepare(slot?.address)
        readySlot = slot
    }

    private var choice: some View {
        StepChoiceSheet(title: "Receive", question: "What do you want to receive?") {
            ActionSheetRow(
                title: "Kaspa",
                subtitle: WalletOnly.word("Your Chatting Address, or a fresh quantum-resistant address."),
                systemImage: "lock.shield",
                customIcon: Image("KaspaLogo")
            ) {
                // a wallet-only account has no Chatting Address to choose
                if WalletOnly.isOn { return pick(.kaspa) }
                Haptics.selection()
                go(forward: true) { choosingKaspaAddress = true }
            }
            ActionSheetRow(
                title: "kUSDT",
                subtitle: "A fresh regular address, for kUSDT and Kaspa.",
                systemImage: "dollarsign.circle",
                customIcon: BuyKaspaSheet.kusdtLogo
            ) { pick(.kusdt) }
            // a gift someone sent: the camera, or paste its link (owner, 2026-12-12)
            ActionSheetRow(
                title: "Kaspa Gift",
                subtitle: "Scan the gift's QR code, or paste its link",
                systemImage: "gift.fill"
            ) {
                Haptics.selection()
                go(forward: true) { receivesGift = true }
            }
        }
    }

    /// Receive > Kaspa: the Chatting Address or a fresh quantum-resistant address, then its QR (owner, 2026-12-14).
    private var kaspaAddressChoice: some View {
        StepChoiceSheet(title: "Receive", question: "Where should your Kaspa land?", onBack: {
            go(forward: false) { choosingKaspaAddress = false }
        }) {
            ActionSheetRow(
                title: "Chatting Address",
                subtitle: "The address you chat from. It's the same every time.",
                systemImage: "bubble.left.and.bubble.right.fill"
            ) { pick(.chatting) }
            ActionSheetRow(
                title: "Fresh Quantum-Resistant Address",
                subtitle: "A new address each time, for Kaspa only.",
                systemImage: "lock.shield"
            ) { pick(.kaspa) }
        }
    }

    private func pick(_ next: Page) {
        Haptics.selection()
        go(forward: true) { page = next }
    }

    private func addresses(_ page: Page) -> some View {
        VStack(spacing: 0) {
            // no Back when there's nothing to choose (no spending keys here)
            SendStepHeader(titleText: Text("Receive"), onBack: keysAvailable == false ? nil : {
                // worked out again: the one just shown may have been paid meanwhile (audit 2026-12-16 WO-8)
                readySlot = nil
                Task { await prepare() }
                go(forward: false) { self.page = nil }
            })
            Group {
                switch page {
                case .chatting:
                    if let wallet = walletManager.currentWallet {
                        ChattingAddressQRView(address: wallet.publicAddress, balanceSompi: wallet.balanceSompi)
                    }
                case .kaspa: FreshReceivePage(quantum: true, ready: readySlot)
                case .kusdt: FreshReceivePage(quantum: false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // one screen, no scrolling where it fits (owner, 2026-12-01): the QR shrinks to fit
            .environment(\.receiveFitsScreen, true)
        }
        .background(QRScreenStyle.background.ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            // Receive Kaspa Gift is one of the choices now (owner, 2026-12-12), not a button here
            VStack(spacing: 10) {
                Button { dismiss() } label: {
                    Text("Done")
                        .font(.headline)
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 56)
                        .background(Capsule().fill(.regularMaterial))
                        .overlay(Capsule().stroke(Color.accentColor.opacity(0.35), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(QRScreenStyle.background.ignoresSafeArea())
        }
    }

    /// Whether this account's spending addresses can be worked out here: the warmed address says
    /// so at once, else one derivation (cached after the first). Without them, only the Chatting Address.
    private func checkKeys() {
        guard keysAvailable == nil else { return }
        let account = walletManager.currentWallet?.publicAddress
        let available = ReceiveAddressWarmCache.address(for: account) != nil || walletManager.spendingAddress(at: 0) != nil
        keysAvailable = available
        if !available { page = .chatting }
    }
}

/// Receive's Kaspa page (a fresh quantum-resistant address) or kUSDT page (a fresh regular one), each worked out once
/// while it shows, and handed out after a moment on screen or a copy.
private struct FreshReceivePage: View {
    let quantum: Bool
    @EnvironmentObject private var walletManager: WalletManager
    @State private var address: String?
    /// The Kaspa page's slot: the one shown is the one handed out (`handOutQuantumReceive`).
    @State private var quantumSlot: (index: Int, address: String)?
    @State private var resolving: Bool
    @State private var checked = false
    @State private var revealed = false

    /// `ready`: the Kaspa page's address when it's already worked out, on screen from the first frame. The kUSDT page has
    /// the one the Wallet tab warmed.
    init(quantum: Bool, ready: (index: Int, address: String)? = nil) {
        self.quantum = quantum
        let known = quantum ? ready?.address : ReceiveAddressWarmCache.address(for: WalletManager.shared.currentWallet?.publicAddress)
        _quantumSlot = State(initialValue: quantum ? ready : nil)
        _address = State(initialValue: known)
        _resolving = State(initialValue: known == nil)
    }

    /// How long the fresh address is on screen before it counts as handed out.
    private static let revealAfterNanoseconds: UInt64 = 1_000_000_000

    var body: some View {
        Group {
            if let address {
                AddressReceiveView(
                    title: AppLocalization.string(quantum ? "Receive Kaspa" : "Receive kUSDT"),
                    address: address,
                    addressLabel: walletManager.ownAddressLabel(for: address),
                    privacyNote: ReceiveNotes.freshAddress,
                    notes: quantum
                        ? [ReceiveNotes.quantumAddress, ReceiveNotes.kaspaOnly]
                        : [
                            ReceiveNotes.kaspaAndKusdt,
                            ReceiveNote(kind: .info, text: AppLocalization.string("It lands in this account and shows in your spending total. Use it for everything except .kachat names.")),
                        ],
                    // copied: handed out now
                    onHandedOut: { Task { await reveal() } },
                    icon: { KaspaLogoIcon() }
                )
            } else if resolving {
                ProgressView("Preparing a fresh address")
                    .font(.subheadline)
                    .padding()
            } else {
                // the Kaspa page's check couldn't be answered; the kUSDT page has no keys to work one out
                VStack(spacing: 12) {
                    Text(quantum ? "Couldn't prepare the next address. Try again." : "Spending address is unlocking — go back and try again.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    if quantum {
                        Button("Try Again") {
                            resolving = true
                            Task { await resolve() }
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                }
                .padding()
            }
        }
        .task { await resolve() }
        // handed out once it has been on screen a moment; leaving it sooner reveals nothing
        .task(id: address ?? "") {
            guard address != nil, !revealed else { return }
            try? await Task.sleep(nanoseconds: Self.revealAfterNanoseconds)
            guard !Task.isCancelled else { return }
            await reveal()
        }
    }

    /// The address, once for the page, nothing revealed. The regular one starts from the one the Wallet tab warmed;
    /// it changes only if that went stale (a QR must not change under a pointed camera for any lesser reason).
    private func resolve() async {
        // the warmed regular one is still checked, once
        guard address == nil || (!quantum && !checked) else { resolving = false; return }
        checked = true
        let account = walletManager.currentWallet?.publicAddress
        if quantum {
            let resolved = await walletManager.freshQuantumReceiveSlot()
            guard walletManager.currentWallet?.publicAddress == account else { return }
            quantumSlot = resolved
            address = resolved?.address
            resolving = false
            return
        }
        if let warmed = ReceiveAddressWarmCache.address(for: account) {
            address = warmed
            resolving = false
        }
        let resolved = await walletManager.freshReceiveAddress(revealing: false)
        guard walletManager.currentWallet?.publicAddress == account else { return }
        if let resolved {
            if resolved != address { address = resolved }
            ReceiveAddressWarmCache.store(resolved, for: account)
        }
        resolving = false
    }

    /// Reveals the address shown, once: watched for payments, off Manage Addresses until something lands.
    private func reveal() async {
        guard !revealed, address != nil else { return }
        revealed = true
        let account = walletManager.currentWallet?.publicAddress
        let resolved: String?
        if quantum {
            guard let quantumSlot else { revealed = false; return }
            switch await walletManager.handOutQuantumReceive(quantumSlot) {
            case .handedOut(let handed): resolved = handed
            case .shownLost:
                // taken or used meanwhile, and no other could be checked: off the screen, never left to be scanned
                guard walletManager.currentWallet?.publicAddress == account else { return }
                self.quantumSlot = nil
                address = nil
                revealed = false
                return
            case .notNow: resolved = nil
            }
        } else {
            resolved = await walletManager.freshReceiveAddress(revealing: true)
        }
        guard walletManager.currentWallet?.publicAddress == account else { return }
        // not handed out: tried again on the next copy
        guard let resolved else { revealed = false; return }
        if resolved != address { address = resolved }
        if !quantum { ReceiveAddressWarmCache.store(resolved, for: account) }
    }
}

/// Swap, from the Wallet tab (owner, 2026-12-01): "What do you want to swap?", then the chosen swap
/// slides in within the same sheet, as Send's steps do (`SendAssetChooser`).
private struct SwapStartSheet: View {
    @State private var start: SwapView.Start?

    /// One swap offered here (by App Store country): it opens straight, with no question (owner, 2026-12-15).
    init() {
        var offered: [SwapView.Start] = []
        if ExchangeAvailability.allows(.kusdtPool) { offered.append(.swapKusdt) }
        if AppSettings.activeNetwork == .mainnet, ExchangeAvailability.allows(.changeNow) { offered.append(.swapOther) }
        _start = State(initialValue: offered.count == 1 ? offered[0] : nil)
    }

    var body: some View {
        ZStack {
            if let start {
                SwapView(start: start)
                    .transition(.move(edge: .trailing))
            } else {
                StepChoiceSheet(title: "Swap", question: "What do you want to swap?") {
                    // each only where its provider may be offered, by App Store country (owner, 2026-12-15)
                    if ExchangeAvailability.allows(.kusdtPool) {
                        ActionSheetRow(
                            title: "Kaspa with kUSDT",
                            subtitle: "Swap between Kaspa and kUSDT, right on one of your addresses.",
                            systemImage: "dollarsign.circle",
                            customIcon: BuyKaspaSheet.kusdtLogo
                        ) { pick(.swapKusdt) }
                    }
                    // ChangeNOW is mainnet only: on testnet its payout and refund would be kaspatest:
                    // addresses, and real coins could be paid in (audit 2026-12-10-5 M2)
                    if AppSettings.activeNetwork == .mainnet, ExchangeAvailability.allows(.changeNow) {
                        ActionSheetRow(
                            title: "Kaspa with Other Cryptos",
                            subtitle: "Swap between Kaspa and Bitcoin, Ethereum, USDT and more.",
                            systemImage: "bitcoinsign.circle",
                            customIcon: Image("KaspaLogo")
                        ) { pick(.swapOther) }
                    }
                }
                .transition(.move(edge: .leading))
            }
        }
        // the sheet closed: Swap's trade still waiting is let go (audit 2026-12-01-2 M2)
        .onDisappear { if start != nil { SwapService.shared.swapScreenClosed() } }
    }

    private func pick(_ next: SwapView.Start) {
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { start = next }
    }
}

/// Buy, from the Wallet tab (owner, 2026-12-01): "What do you want to buy?", then the card purchase
/// slides in within the same sheet. A paid order whose kUSDT arrived goes on to Buy Kaspa with it.
private struct BuyStartSheet: View {
    private enum Next {
        case kaspa(CardBuy?)
        case kusdt(CardBuy?)
        case swap(SwapView.Start)
    }
    @State private var next: Next?

    var body: some View {
        ZStack {
            switch next {
            case .kaspa(let resume):
                BuyKaspaView(resume: resume)
                    .transition(.move(edge: .trailing))
            case .kusdt(let resume):
                BuyKaspaView(resume: resume, kusdtOnly: true)
                    .transition(.move(edge: .trailing))
            case .swap(let start):
                SwapView(start: start)
                    .transition(.move(edge: .trailing))
            case .none:
                StepChoiceSheet(title: "Buy", question: "What do you want to buy?") {
                    BuyKaspaSheet(
                        showsTitle: false,
                        onDebitCard: DebitCardBuy.isOffered ? {
                            DebitCardBuy.open(openSwap: { go(.swap($0)) }, openPage: { go(.kaspa($0)) })
                        } : nil,
                        onKusdtCard: DebitCardBuy.offersKusdtCard ? {
                            // a new order only where one may be started; else only the followed one
                            let resume = DebitCardBuy.kusdtOnlyResume()
                            if resume != nil || DebitCardBuy.canStartNew { go(.kusdt(resume)) }
                        } : nil
                    )
                }
                .transition(.move(edge: .leading))
            }
        }
        // the sheet closed: a Swap opened in it lets its waiting trade go (audit 2026-12-01-2 M2)
        .onDisappear { if case .some(.swap) = next { SwapService.shared.swapScreenClosed() } }
    }

    private func go(_ step: Next) {
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { next = step }
    }
}

/// While Kaspa is on hold to send from a Timed Vault (owner, 2026-12-14): a banner drops in from the top, as iOS's own do,
/// over whatever tab is up, when K opens or a new hold starts. Swiped up it goes until K next opens; tapped, it opens Timed
/// Vaults. The dock's Wallet dot stays the whole time (`AppTabBadge`). On MainTabView.
struct VaultHoldDropBanner: View {
    @ObservedObject private var manager = WaitingPeriodManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Down on screen.
    @State private var shown = false
    /// The holds it was swiped away for: a new one brings it back.
    @State private var dismissedFor: Set<String> = []
    @State private var drag: CGFloat = 0
    @State private var showTask: Task<Void, Never>?

    private var waitingIds: Set<String> { Set(manager.waiting.map(\.txId)) }

    var body: some View {
        ZStack(alignment: .top) {
            if shown, !manager.isListShown, let first = manager.waiting.first {
                card(first: first, total: manager.waiting.reduce(UInt64(0)) { $0.addingReportingOverflow($1.sompi).partialValue })
                    .offset(y: min(drag * 0.25, 12) + min(0, drag))
                    // the swipe first: as a button's, a swipe up landed as a tap and opened Timed Vaults
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 4)
                            .onChanged { drag = $0.translation.height }
                            .onEnded { value in
                                if value.translation.height < -30 || value.predictedEndTranslation.height < -80 {
                                    dismiss()
                                } else {
                                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { drag = 0 }
                                }
                            }
                    )
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.45, dampingFraction: 0.82), value: shown)
        .onAppear {
            WaitingPeriodManager.shared.load()
            scheduleShow()
        }
        // seen there: it doesn't drop in again on the way out
        .onChange(of: manager.isListShown) { isShown in
            if isShown || shown { dismiss() }
        }
        // a new hold, or the last one gone
        .onChange(of: waitingIds) { ids in
            if manager.isListShown { dismissedFor = ids }
            if ids.isEmpty { shown = false } else { scheduleShow() }
        }
        // K opened again: swiped away until now, it comes back while anything is still on hold
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            dismissedFor = []
            scheduleShow()
        }
    }

    private func scheduleShow() {
        let ids = waitingIds
        guard !ids.isEmpty, !ids.isSubset(of: dismissedFor), !shown else { return }
        showTask?.cancel()
        // a moment after the screen settles, as a notification arrives
        showTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled, !waitingIds.isEmpty, !waitingIds.isSubset(of: dismissedFor) else { return }
            drag = 0
            shown = true
            Haptics.impact(.light)
        }
    }

    private func dismiss() {
        dismissedFor = waitingIds
        shown = false
        drag = 0
    }

    private var holdTitle: some View {
        Text("Kaspa Is on Hold to Send")
            .font(.subheadline.weight(.semibold))
            .foregroundColor(.primary)
    }

    private func holdTime(_ first: WaitingPeriodManager.Hold) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            Text(verbatim: first.leavesAt <= context.date
                 ? AppLocalization.string(first.letsThroughBySelf ? "Ready to leave the next time K is open." : first.wasStartedHere ? "Its wait is over, so it can leave at any moment." : "Not started on this phone")
                 // one waiting: when it sends; several: the soonest (owner, 2026-12-15: "Next leaves" read oddly)
                 : String(format: AppLocalization.string(waitingIds.count > 1 ? "Next one sends %@." : "Sends %@."),
                          Self.relative(first.leavesAt, now: context.date)))
                .font(.caption2.weight(.medium))
                .foregroundColor(.orange)
        }
    }

    private func card(first: WaitingPeriodManager.Hold, total: UInt64) -> some View {
        Group {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "hourglass")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(.black)
                    .frame(width: 38, height: 38)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange))
                VStack(alignment: .leading, spacing: 2) {
                    // beside each other when both fit, else one under the other, never cut off (2026-12-17)
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline) {
                            holdTitle.lineLimit(1)
                            Spacer(minLength: 6)
                            holdTime(first).lineLimit(1)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            holdTitle
                            holdTime(first)
                        }
                    }
                    Text(verbatim: String(format: AppLocalization.string("%@ waiting to leave your Timed Vault. Tap to see it or cancel it."),
                                          WaitingPeriodText.amount(total)))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(.regularMaterial))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(KPalette.hairline, lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 18, x: 0, y: 8)
            .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .onTapGesture {
            dismiss()
            VaultsRoute.open()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .accessibilityHint(Text("Swipe up to dismiss"))
    }

    /// "in 2 hours", in K's language.
    private static func relative(_ date: Date, now: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = AppLocalization.locale
        f.unitsStyle = .full
        return f.localizedString(for: date, relativeTo: now)
    }
}

/// The red dot the dock uses for "something waits here", drawn on a card's icon (Covenants, Timed Vaults: Kaspa on hold to
/// send, owner 2026-12-14).
struct RedDot: View {
    var body: some View {
        Circle()
            .fill(Color.red)
            .frame(width: 13, height: 13)
            .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
            .accessibilityHidden(true)
    }
}
