import SwiftUI
import UIKit

/// The Wallet tab: everything this account holds and what you can do with it. Kaspa's price chart up
/// top, then the Kaspa row (opening Manage Addresses); then
/// Portfolio, Cold Storage, Your Usernames and Buy/Sell History as squares, two across. Send, Receive,
/// Request Payment, Swap and Buy rise out of the Transact pill at the bottom center.
struct WalletView: View {
    @EnvironmentObject private var walletManager: WalletManager
    @ObservedObject private var backupStatus = AccountBackupStatus.shared
    @ObservedObject private var priceModel = KasPriceModel.shared

    /// Every revealed spending address together. Nil until it's known, which shows as a dash.
    @State private var spendingTotalSompi: UInt64?
    /// The pending coalesced refresh - see `scheduleRefresh`.
    @State private var refreshTask: Task<Void, Never>?
    @State private var appearRefreshedAt: Date?
    @State private var action: WalletAction?
    @State private var showBackupHygiene = false
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var toastStyle: ToastStyle = .success
    /// The Kaspa row, tapped: Manage Addresses, pushed.
    @State private var showManageAddresses = false
    /// The price card, tapped: the full Kaspa price chart, pushed.
    @State private var showPriceChart = false
    /// The Portfolio row, tapped: Portfolio, pushed.
    @State private var showPortfolio = false
    /// The Cold Storage row, tapped: its accounts, pushed.
    @State private var showColdStorage = false
    /// The Gifts square, tapped: every gift given, pushed.
    @State private var showGifts = false
    /// A request's notification, tapped: Gift Requests, pushed.
    @State private var showGiftRequests = false
    /// Buy/Sell History (`SwapView(start: .history)`), full screen. An item, not a flag beside a
    /// separate start: a flag's cover read the start before it was set, so Swap History opened Swap.
    @State private var swapCover: SwapView.Start?
    /// Buy: Buy Kaspa with Crypto (ChangeNOW), in a sheet.
    @State private var showBuy = false
    /// Swap: Kaspa with other cryptos (ChangeNOW), in a sheet.
    @State private var showSwap = false
    /// The pull's address sweep is still going (it runs on after the spinner ends).
    @State private var isScanningAddresses = false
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
                ScrollView {
                    if let wallet = walletManager.currentWallet {
                        content(wallet)
                    }
                }
                .refreshable { await scanAndRefresh() }
            }
            .background(Color(UIColor.systemBackground).ignoresSafeArea())
            .overlay { if walletManager.currentWallet != nil { actionsMenu } }
            .navigationTitle("Wallet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    balanceToolbarView
                }
            }
            .toast(message: toastMessage, style: toastStyle)
            .sheet(item: $action) { action in
                switch action {
                case .send:
                    // "What are you sending?" first: Kaspa or a gift
                    SendAssetChooser(kaspaTotal: totalSompi(walletManager.currentWallet))
                case .receiveChoice:
                    receiveChoiceSheet
                case .request:
                    CreatePaymentRequestView()
                }
            }
            .sheet(isPresented: $showBackupHygiene) {
                BackupHygieneView()
            }
            .navigationDestination(isPresented: $showManageAddresses) {
                ManageAddressesView()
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
            .navigationDestination(isPresented: $showGifts) {
                KaspaGiftsView()
            }
            .navigationDestination(isPresented: $showGiftRequests) {
                GiftRequestsView()
            }
            .onReceive(NotificationCenter.default.publisher(for: .openGiftRequests)) { _ in takeGiftRequestRoute() }
            .onReceive(NotificationCenter.default.publisher(for: .openGifts)) { _ in takeGiftsRoute() }
            // a link to Portfolio or Cold Storage (`InsideTabRoute`)
            .onReceive(NotificationCenter.default.publisher(for: .openInsideTab)) { _ in takeInsideRoute() }
            .fullScreenCover(item: $swapCover) { start in
                SwapView(start: start)
            }
            // Buy and Swap: ChangeNOW, each in a full-height sheet. Closed, an exchange still being
            // made only files itself (audit 2026-12-01-2 M2)
            .sheet(isPresented: $showBuy, onDismiss: { SwapService.shared.swapScreenClosed() }) {
                SwapView(start: .buy)
            }
            .sheet(isPresented: $showSwap, onDismiss: { SwapService.shared.swapScreenClosed() }) {
                SwapView(start: .swap)
            }
            .onAppear {
                takeInsideRoute()
                takeGiftRequestRoute()
                takeGiftsRoute()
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

    private func content(_ wallet: Wallet) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            // one of your .kachat names expired and is in grace: renew it in time (at the top of
            // the Wallet tab, as KaPay has it)
            if !expiredKachatNames.visible.isEmpty {
                KachatExpiredNamesBanner(model: expiredKachatNames)
            }
            // Kaspa's price (owner, 2026-12-02)
            WalletPriceCard { showPriceChart = true }
            // Kaspa, everything held: opens Manage Addresses
            WalletAssetsRow(kaspaSompi: totalSompi(wallet)) { showManageAddresses = true }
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
            if backupStatus.isHygieneDue(wallet.publicAddress) {
                BackupHygieneCard { showBackupHygiene = true }
            }
            // Testnet only: free TN10 coins for the chatting address, from the official faucet.
            if AppSettings.load().networkType == .testnet {
                TestnetFaucetClaimButton(address: wallet.publicAddress)
            }
            squares
            // No Notifications card: they are behind Profile's bell since 2026-11-21, with KaPost's.
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        // room to scroll the last card clear of the action button
        .padding(.bottom, 88)
    }

    // MARK: - Balance

    /// The chatting balance, as the other tabs show it; at 0, the fund button.
    private var balanceToolbarView: some View {
        FundOrBalance(balanceSompi: walletManager.currentWallet?.balanceSompi) { chattingBalance }
    }

    private var chattingBalance: some View {
        let sompi = walletManager.currentWallet?.balanceSompi
        return HStack(spacing: 6) {
            Image("KaspaLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 15, height: 15)
            Text(verbatim: sompi.map(KaspaUnit.amount) ?? "-- \(KaspaUnit.symbol)")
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

    /// Whatever was pushed here makes room for what a route opens (audit 2026-12-05-2 L9: every flag, so two
    /// destinations are never on at once). True when something was.
    private func clearPushed() -> Bool {
        let was = showManageAddresses || showPortfolio || showColdStorage || showPriceChart || showGifts || showGiftRequests
        showManageAddresses = false
        showPriceChart = false
        showPortfolio = false
        showColdStorage = false
        showGifts = false
        showGiftRequests = false
        return was
    }

    /// Kaspa Gifts from a gift or invite opened (its notification or bell row).
    private func takeGiftsRoute() {
        guard GiftsRoute.pending else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard GiftsRoute.pending else { return }
            GiftsRoute.pending = false
            guard !clearPushed() else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { showGifts = true }
                return
            }
            showGifts = true
        }
    }

    /// Gift Requests from a request's notification, the same way.
    private func takeGiftRequestRoute() {
        guard GiftRequestRoute.pending else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard GiftRequestRoute.pending else { return }
            GiftRequestRoute.pending = false
            let wasPushed = clearPushed()
            guard !wasPushed else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { showGiftRequests = true }
                return
            }
            showGiftRequests = true
        }
    }

    /// Portfolio or Cold Storage from a link, the same way; whatever else was pushed here makes room.
    private func takeInsideRoute() {
        guard let asked = InsideTabRoute.pending, asked.home == .wallet else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard let tab = InsideTabRoute.pending, tab.home == .wallet else { return }
            InsideTabRoute.pending = nil
            showManageAddresses = false
            showPriceChart = false
            showGifts = false
            showGiftRequests = false
            showPortfolio = tab == .portfolio
            showColdStorage = tab == .coldStorage
        }
    }

    // MARK: - Actions

    /// Send, Receive, Request Payment, Swap and Buy, out of one pill, Transact, at the bottom center (owner, 2026-12-02;
    /// a row of four round buttons under the balance before). Swap and Buy are ChangeNOW's: Kaspa
    /// with another coin either way round, and Buy Kaspa with Crypto.
    private var actionsMenu: some View {
        FloatingActionMenu(
            icon: "arrow.up.arrow.down",
            label: "Actions",
            width: 264,
            pillTitle: "Transact",
            items: [
                .init(title: "Send", icon: "arrow.up") { action = .send },
                .init(title: "Receive", icon: "arrow.down") { action = .receiveChoice },
                .init(title: "Request Payment", icon: "doc.text") { action = .request },
                .init(title: "Swap", icon: "arrow.left.arrow.right") { showSwap = true },
                .init(title: "Buy", icon: "cart") { showBuy = true },
            ]
        )
    }

    /// Receive (owner, 2026-12-01): a full-height sheet showing the QR at once, a fresh address
    /// first, with Fresh Address and Chatting Address buttons to switch.
    private var receiveChoiceSheet: some View {
        ReceiveSwitcherSheet()
    }

    /// Portfolio, Cold Storage, Your Usernames and Buy/Sell History as squares, two across: two rows, the same height
    /// three across took with Covenants (owner, 2026-12-07: Covenants moved to Kaspa Hub, and four fill the width
    /// evenly). Portfolio and Cold Storage left Kaspa Hub for here.
    private var squares: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 2), spacing: 10) {
            square("Portfolio", systemImage: AppTab.portfolio.icon, tint: WalletSquare.Tint.portfolio,
                   detail: AnyView(WalletPortfolioValueText())) {
                showPortfolio = true
            }
            square("Cold Storage", systemImage: AppTab.coldStorage.icon, tint: WalletSquare.Tint.coldStorage,
                   detail: AnyView(ColdStorageCountText())) {
                showColdStorage = true
            }
            // moved here from Profile (owner's call, 2026-11-19), as KaPay's Wallet tab has it
            YourDomainsCard(onToast: { message, style in showToast(message, style: style) })
            square("Buy/Sell History", systemImage: "clock.arrow.circlepath", tint: WalletSquare.Tint.history,
                   detail: AnyView(SwapHistoryCountText())) {
                swapCover = .history
            }
        }
    }

    private func square(_ title: LocalizedStringKey, systemImage: String, tint: Color, detail: AnyView,
                        perform: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            perform()
        } label: {
            WalletSquare(title: title, systemImage: systemImage, detail: detail, tint: tint)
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
    /// time. The balances are read first and the spinner ends there; then Discover (the spending
    /// chain swept for balances and domains, any found put on Manage Addresses) runs, shown under
    /// the Kaspa row, and the balances are read again when it finishes.
    private func scanAndRefresh() async {
        Task { await PortfolioViewModel.shared.refreshPriceAsync() }
        await refresh(force: true)
        guard !isScanningAddresses else { return }
        withAnimation { isScanningAddresses = true }
        let account = walletManager.currentWallet?.publicAddress
        Task { @MainActor in
            _ = await walletManager.discoverSpendingAddresses()
            if walletManager.currentWallet?.publicAddress == account { await refresh(force: true) }
            withAnimation { isScanningAddresses = false }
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
        if let utxos = try? await NodePoolService.shared.getUtxosByAddresses(all),
           walletManager.currentWallet?.publicAddress == account {
            spendingTotalSompi = utxos.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        }
    }

    private func warmReceiveAddress() async {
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
                .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
}

/// Wallet's Kaspa row (owner, 2026-12-02; Assets with kUSDT beside it until Trestly closed): the
/// Kaspa logo, everything held and what it's worth. A tap opens Manage Addresses.
private struct WalletAssetsRow: View {
    let kaspaSompi: UInt64?
    let onOpen: () -> Void
    @ObservedObject private var priceModel = KasPriceModel.shared

    var body: some View {
        Button {
            Haptics.impact(.light)
            onOpen()
        } label: {
            // the amount on a line of its own, the width of the card: a long balance beside the name and "Tap to Manage
            // Addresses" cut both short (owner, 2026-12-07)
            HStack(spacing: 14) {
                Image("KaspaLogo").resizable().scaledToFit().frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Kaspa")
                            .font(.headline)
                            .foregroundColor(.primary)
                        Spacer(minLength: 8)
                        if let worth {
                            Text(verbatim: worth)
                                .font(.subheadline.monospacedDigit())
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Text(verbatim: kaspaSompi.map(KaspaUnit.groupedAmount) ?? "--")
                        .font(.title3.weight(.semibold).monospacedDigit())
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                    // what a tap leads to (owner, 2026-12-06)
                    Text("Tap to Manage Addresses")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(walletCard())
    }

    /// What it's worth in your currency. Nothing on testnet or with no price.
    private var worth: String? {
        kaspaValue(kaspaSompi, priceModel).map { formatFiatAmount($0, currency: priceModel.currentCurrency) }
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

    enum Tint {
        static let portfolio = Color.accentColor
        static let coldStorage = Color.accentColor
        static let usernames = Color.accentColor
        static let history = Color.accentColor
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 22, style: .continuous) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: systemImage)
                    .font(.scaled(size: 16, weight: .bold))
                    .foregroundColor(.black)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(LinearGradient(colors: [tint, tint.opacity(0.72)],
                                                             startPoint: .topLeading, endPoint: .bottomTrailing)))
                    .shadow(color: tint.opacity(0.55), radius: 8, x: 0, y: 3)
                Spacer(minLength: 0)
                if let badge {
                    badge
                } else {
                    Image(systemName: "arrow.up.right")
                        .font(.caption.weight(.bold))
                        .foregroundColor(tint.opacity(0.85))
                        .accessibilityHidden(true)
                }
            }
            Spacer(minLength: 10)
            // its line is kept with nothing to say, so the squares stay level
            ZStack(alignment: .leading) {
                Text(verbatim: " ").accessibilityHidden(true)
                detail.minimumScaleFactor(0.5)
            }
            .font(.title3.weight(.bold).monospacedDigit())
            .foregroundColor(.primary)
            .lineLimit(1)
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 124, maxHeight: .infinity, alignment: .leading)
        .background(
            ZStack(alignment: .bottomTrailing) {
                shape.fill(Color(white: 0.08))
                shape.fill(LinearGradient(colors: [tint.opacity(0.30), tint.opacity(0.04)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
                // the icon again, big and faint in the corner
                Image(systemName: systemImage)
                    .font(.system(size: 84, weight: .bold))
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

/// How many swaps Buy/Sell History holds, on its square (owner, 2026-12-01). Read from
/// what's saved (`SwapService.savedHistoryCount`), not the service, which would hold a fresh payout
/// address just to show a number; again on every history change and account switch.
private struct SwapHistoryCountText: View {
    @EnvironmentObject private var walletManager: WalletManager
    @State private var count = 0

    var body: some View {
        Text(verbatim: "\(count)")
            .task(id: walletManager.currentWallet?.publicAddress) { count = SwapService.savedHistoryCount() }
            .onReceive(NotificationCenter.default.publisher(for: SwapService.historyDidChange)) { _ in
                count = SwapService.savedHistoryCount()
            }
    }
}

/// Receive, from the Wallet tab (owner, 2026-12-01): the QR right away instead of a choice first.
/// A fresh address shows first; two buttons switch between Fresh Address (left) and the Chatting
/// Address (right). Done at the bottom, as Send's first step has Cancel.
///
/// The fresh address is worked out once for the sheet (audit 2026-12-01-2 D5: switching the
/// buttons rebuilt the page and asked again), from the one the Wallet tab warmed (the Receive
/// pointer, reused while unpaid). It's revealed (watched for payments, kept off Manage Addresses
/// until something lands) only once it's really handed out: on screen for a moment, or copied
/// (L9: every open revealed one, even to show the Chatting Address). An account whose spending
/// keys can't be derived here (no words on this phone) shows only the Chatting Address, without
/// the two buttons (D1: Fresh Address could only say it was unlocking).
private struct ReceiveSwitcherSheet: View {
    private enum Page: Hashable { case chatting, fresh }
    @EnvironmentObject private var walletManager: WalletManager
    @Environment(\.dismiss) private var dismiss
    @State private var page: Page = .fresh
    /// nil until checked as the sheet opens.
    @State private var keysAvailable: Bool?
    @State private var freshAddress: String?
    @State private var resolving = true
    @State private var revealed = false
    /// Receive Kaspa Gift, tapped: the camera takes the sheet over.
    @State private var receivesGift = false

    /// How long the fresh address is on screen before it counts as handed out.
    private static let revealAfterNanoseconds: UInt64 = 1_000_000_000

    private var offersFresh: Bool { keysAvailable != false }

    var body: some View {
        ZStack {
            if receivesGift {
                KaspaGiftReceiveView().transition(.move(edge: .trailing))
            } else {
                addresses.transition(.move(edge: .leading))
            }
        }
    }

    private var addresses: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Receive"))
            // two buttons, Fresh Address on the left (owner, 2026-12-01), as Send's From step
            if offersFresh {
                HStack(spacing: 10) {
                    SelectablePill(title: "Fresh Address", selected: page == .fresh) { page = .fresh }
                    SelectablePill(title: "Chatting Address", selected: page == .chatting) { page = .chatting }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
            }
            Group {
                if page == .fresh && offersFresh {
                    freshPage
                } else if let wallet = walletManager.currentWallet {
                    ChattingAddressQRView(address: wallet.publicAddress, balanceSompi: wallet.balanceSompi)
                }
            }
            .id(page)
            .transition(.opacity)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // one screen, no scrolling where it fits (owner, 2026-12-01): the QR shrinks to fit
            .environment(\.receiveFitsScreen, true)
        }
        .animation(.easeInOut(duration: 0.2), value: page)
        .background(QRScreenStyle.background.ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                Button {
                    Haptics.impact(.light)
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { receivesGift = true }
                } label: {
                    Label("Receive Kaspa Gift", systemImage: "gift.fill")
                        .font(.headline)
                        .foregroundColor(.accentColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                }
                .buttonStyle(.plain)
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
        .onAppear(perform: checkKeys)
        .task { await resolveFresh() }
        // handed out once it has been on screen a moment; leaving it sooner reveals nothing
        .task(id: "\(page == .fresh)|\(freshAddress ?? "")") {
            guard page == .fresh, offersFresh, freshAddress != nil, !revealed else { return }
            try? await Task.sleep(nanoseconds: Self.revealAfterNanoseconds)
            guard !Task.isCancelled, page == .fresh else { return }
            await revealFresh()
        }
    }

    /// The shared receive screen: a fresh quantum-protected address.
    @ViewBuilder
    private var freshPage: some View {
        if let freshAddress {
            AddressReceiveView(
                title: AppLocalization.string("Receive Kaspa"),
                address: freshAddress,
                addressLabel: walletManager.ownAddressLabel(for: freshAddress),
                privacyNote: ReceiveNotes.freshAddress,
                notes: [
                    ReceiveNotes.kaspaOnly,
                    ReceiveNotes.quantumAddress,
                    ReceiveNote(kind: .info, text: AppLocalization.string("It lands in this account and shows in your spending total. Use it for everything except .kachat names.")),
                ],
                // copied: handed out now
                onHandedOut: { Task { await revealFresh() } },
                icon: { KaspaLogoIcon() }
            )
        } else if resolving {
            ProgressView("Preparing a fresh address")
                .font(.subheadline)
                .padding()
        } else {
            Text("Spending address is unlocking — go back and try again.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .padding()
        }
    }

    /// Whether this account's spending addresses can be worked out here: the warmed address says
    /// so at once, else one derivation (cached after the first).
    private func checkKeys() {
        guard keysAvailable == nil else { return }
        let account = walletManager.currentWallet?.publicAddress
        let available = ReceiveAddressWarmCache.address(for: account) != nil || walletManager.spendingAddress(at: 0) != nil
        keysAvailable = available
        if !available { page = .chatting }
    }

    /// The fresh address, once for the sheet: the warmed one at once, then confirmed without
    /// revealing anything. It changes only if the warmed one went stale (a QR must not change
    /// under a pointed camera for any lesser reason).
    private func resolveFresh() async {
        guard freshAddress == nil, keysAvailable != false else { resolving = false; return }
        let account = walletManager.currentWallet?.publicAddress
        if let warmed = ReceiveAddressWarmCache.address(for: account) {
            freshAddress = warmed
            resolving = false
        }
        let resolved = await walletManager.freshReceiveAddress(revealing: false)
        guard walletManager.currentWallet?.publicAddress == account else { return }
        if let resolved {
            if resolved != freshAddress { freshAddress = resolved }
            ReceiveAddressWarmCache.store(resolved, for: account)
        } else if freshAddress == nil {
            // nothing can be derived: only the Chatting Address (D1)
            keysAvailable = false
            page = .chatting
        }
        resolving = false
    }

    /// Reveals the fresh address shown, once: watched for payments, off Manage Addresses until
    /// something lands (`freshReceiveAddress(revealing:)`, the same rules as before).
    private func revealFresh() async {
        guard !revealed, freshAddress != nil else { return }
        revealed = true
        let account = walletManager.currentWallet?.publicAddress
        let resolved = await walletManager.freshReceiveAddress(revealing: true)
        guard walletManager.currentWallet?.publicAddress == account, let resolved else { return }
        if resolved != freshAddress { freshAddress = resolved }
        ReceiveAddressWarmCache.store(resolved, for: account)
    }
}
