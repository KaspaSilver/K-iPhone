import SwiftUI
import UIKit

/// The Wallet tab: everything this account holds and what you can do with it. The balance list up
/// top (a row per asset: Kaspa opens Manage Addresses, kUSDT Manage kUSDT); Send, Receive, Swap and
/// Buy under it; then Request Payment, Your Usernames and Buy/Sell History as cards in the list.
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
    /// The balance list's Kaspa row, tapped: Manage Addresses, pushed.
    @State private var showManageAddresses = false
    /// A token's row of the balance list, tapped: Manage kUSDT (`TokenManageView`), pushed.
    @State private var openToken: WalletToken?
    /// Buy/Sell History (`SwapView(start: .history)`), full screen. An item, not a flag beside a
    /// separate start: a flag's cover read the start before it was set, so Swap History opened Swap.
    @State private var swapCover: SwapView.Start?
    /// Buy's sheet (`BuyStartSheet`, owner 2026-12-01): the card purchases, going on in the sheet.
    @State private var showSwapChoice = false
    /// Swap's sheet (`SwapStartSheet`, owner 2026-12-01): kUSDT or Other Cryptos, going on in it.
    @State private var showSwapStart = false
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
                    // "What are you sending?" first: Kaspa or a token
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
            .navigationDestination(isPresented: Binding(get: { openToken != nil }, set: { if !$0 { openToken = nil } })) {
                if let openToken { TokenManageView(token: openToken) }
            }
            // a tapped "Received kUSDT" notification (`TokenRoute`): its Manage screen
            .onReceive(NotificationCenter.default.publisher(for: .openToken)) { _ in takeTokenRoute() }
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
            balanceList(wallet)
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
            actionsRow
            if backupStatus.isHygieneDue(wallet.publicAddress) {
                BackupHygieneCard { showBackupHygiene = true }
            }
            // Testnet only: free TN10 coins for the chatting address, from the official faucet.
            if AppSettings.load().networkType == .testnet {
                TestnetFaucetClaimButton(address: wallet.publicAddress)
            }
            // the Chatting Address card is gone (owner, 2026-11-28): Receive offers it
            // Request moved off the button row into the list (owner, 2026-11-26)
            listCard("Request Payment", systemImage: "doc.text") { action = .request }
            // moved here from Profile (owner's call, 2026-11-19), as KaPay's Wallet tab has it
            YourDomainsCard(onToast: { message, style in showToast(message, style: style) })
            listCard("Buy/Sell History", systemImage: "clock.arrow.circlepath", showsSwapCount: true) { swapCover = .history }
            // No Notifications card: they are behind Profile's bell since 2026-11-21, with KaPost's.
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 16)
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

    /// What the account holds, one row per asset (owner, 2026-11-28: a list, so kUSDT is easy to
    /// find, in place of cards swiped between): Kaspa with its total (chatting and spending),
    /// opening Manage Addresses, then each token with its total, opening its screen.
    private func balanceList(_ wallet: Wallet) -> some View {
        let total = totalSompi(wallet)
        return VStack(spacing: 0) {
            WalletBalanceRow(
                icon: AnyView(Image("KaspaLogo").resizable().scaledToFit().frame(width: 36, height: 36)),
                name: AppLocalization.string("Kaspa"),
                amount: total.map(KaspaUnit.groupedAmount) ?? "--",
                value: fiatText(total)
            ) {
                showManageAddresses = true
            }
            // its own view, so kUSDT's updates redraw only these rows, not the whole tab
            WalletTokenRows { openToken = $0 }
        }
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
                )
                .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
        )
    }

    /// Opens the token a notification named, once the tab is on screen (a push onto a stack
    /// that isn't showing yet came up blank).
    private func takeTokenRoute() {
        guard TokenRoute.pending != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard let id = TokenRoute.pending else { return }
            TokenRoute.pending = nil
            openToken = TokenWallet.shared.tokens.first(where: { $0.id == id }) ?? .kusdt
        }
    }

    /// What the total is worth in your currency. Testnet coins aren't worth anything. Two
    /// decimals, as Manage Addresses' cards (`AddressBalanceCard`) show it (release audit).
    private func fiatText(_ sompi: UInt64?) -> String? {
        guard let sompi, AppSettings.load().networkType == .mainnet,
              let price = priceModel.currentPriceUsd, price > 0 else { return nil }
        return formatFiatAmount(Double(sompi) / 100_000_000.0 * price, currency: priceModel.currentCurrency)
    }

    // MARK: - Actions

    private var actionsRow: some View {
        HStack(alignment: .top, spacing: 12) {
            actionButton(title: "Send", icon: "arrow.up") { action = .send }
            actionButton(title: "Receive", icon: "arrow.down") { action = .receiveChoice }
            // Swap (kUSDT or other cryptos, either way round), then Buy on its right (by debit
            // card: Kaspa or kUSDT) (owner, 2026-12-01; they replaced Buy and Sell)
            actionButton(title: "Swap", icon: "arrow.left.arrow.right") { showSwapStart = true }
            actionButton(title: "Buy", icon: "plus") { showSwapChoice = true }
        }
    }

    /// Receive (owner, 2026-12-01): a full-height sheet showing the QR at once, a fresh address
    /// first, with Fresh Address and Chatting Address buttons to switch.
    private var receiveChoiceSheet: some View {
        ReceiveSwitcherSheet()
    }

    private func actionButton(title: LocalizedStringKey, icon: String, perform: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            perform()
        } label: {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.scaled(size: 22, weight: .semibold))
                    .foregroundColor(.black)
                    .frame(width: 60, height: 60)
                    .background(Circle().fill(Color.accentColor))
                Text(title)
                    .font(.subheadline)
                    .foregroundColor(.primary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// A row of the list under the buttons (Request Payment, Buy/Sell History).
    /// `showsSwapCount`: Buy/Sell History's card shows how many swaps it holds (owner, 2026-12-01),
    /// as Your Usernames shows its names.
    private func listCard(_ title: LocalizedStringKey, systemImage: String, showsSwapCount: Bool = false,
                          perform: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            perform()
        } label: {
            HStack {
                Label(title, systemImage: systemImage)
                    .foregroundColor(.primary)
                Spacer()
                if showsSwapCount { SwapHistoryCountText() }
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
                )
                .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
        )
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
    /// kUSDT's (every address through 20 past the last) run side by side, shown under the balance
    /// card, and the balances are read again when they finish.
    private func scanAndRefresh() async {
        await refresh(force: true)
        guard !isScanningAddresses else { return }
        withAnimation { isScanningAddresses = true }
        let account = walletManager.currentWallet?.publicAddress
        Task { @MainActor in
            async let kaspa = walletManager.discoverSpendingAddresses()
            async let tokens: Void = discoverTokens()
            _ = await (kaspa, tokens)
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
        if let utxos = try? await NodePoolService.shared.getUtxosByAddresses(all),
           walletManager.currentWallet?.publicAddress == account {
            spendingTotalSompi = utxos.reduce(UInt64(0)) { $0 + $1.amount }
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

/// What Buy Kaspa with Debit Card opens with: an order still on its way, or a new one.
struct BuyKaspaOpen: Identifiable {
    let id = UUID()
    let resume: CardBuy?
}

/// One row of the Wallet tab's balance list (owner, 2026-11-28): the asset's logo and name, its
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
                Image(systemName: "chevron.right")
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

/// The balance list's token rows (kUSDT), each opening the token's screen.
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

/// How many swaps Buy/Sell History holds, beside its card's chevron (owner, 2026-12-01). Read from
/// what's saved (`SwapService.savedHistoryCount`), not the service, which would hold a fresh payout
/// address just to show a number; again on every history change and account switch.
private struct SwapHistoryCountText: View {
    @EnvironmentObject private var walletManager: WalletManager
    @State private var count = 0

    var body: some View {
        Text(verbatim: "\(count)")
            .foregroundColor(.secondary)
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

    /// How long the fresh address is on screen before it counts as handed out.
    private static let revealAfterNanoseconds: UInt64 = 1_000_000_000

    private var offersFresh: Bool { keysAvailable != false }

    var body: some View {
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

    /// The shared receive screen: a fresh REGULAR address, which takes
    /// kUSDT as well as Kaspa.
    @ViewBuilder
    private var freshPage: some View {
        if let freshAddress {
            AddressReceiveView(
                title: AppLocalization.string("Receive Kaspa"),
                address: freshAddress,
                addressLabel: walletManager.ownAddressLabel(for: freshAddress),
                privacyNote: ReceiveNotes.freshAddress,
                notes: [
                    ReceiveNotes.kaspaAndKusdt,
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

/// Swap, from the Wallet tab (owner, 2026-12-01): "What do you want to swap?", then the chosen swap
/// slides in within the same sheet, as Send's steps do (`SendAssetChooser`).
private struct SwapStartSheet: View {
    @State private var start: SwapView.Start?

    var body: some View {
        ZStack {
            if let start {
                SwapView(start: start)
                    .transition(.move(edge: .trailing))
            } else {
                StepChoiceSheet(title: "Swap", question: "What do you want to swap?") {
                    ActionSheetRow(
                        title: "Kaspa with kUSDT",
                        subtitle: "Swap between Kaspa and kUSDT, right on one of your addresses.",
                        systemImage: "dollarsign.circle",
                        customIcon: BuyKaspaSheet.kusdtLogo
                    ) { pick(.swapKusdt) }
                    ActionSheetRow(
                        title: "Kaspa with Other Cryptos",
                        subtitle: "Swap between Kaspa and Bitcoin, Ethereum, USDT and more.",
                        systemImage: "bitcoinsign.circle",
                        customIcon: Image("KaspaLogo")
                    ) { pick(.swapOther) }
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
                        onKusdtCard: DebitCardBuy.isOffered ? { go(.kusdt(DebitCardBuy.kusdtOnlyResume())) } : nil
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
