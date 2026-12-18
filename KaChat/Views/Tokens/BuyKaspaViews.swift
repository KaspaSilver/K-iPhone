import SwiftUI
import SafariServices

/// Buy Kaspa with Debit Card is the third choice of the Wallet tab's Buy/Sell sheet (owner,
/// 2026-11-26: the card on the Wallet tab is gone); its order's stage shows there under it.
enum DebitCardBuy {
    /// Trestly sells by card on mainnet only.
    /// Mainnet, and only where Stripe's onramp may be offered (`ExchangeAvailability`), or to follow an order already
    /// under way (owner, 2026-12-15).
    @MainActor static var isOffered: Bool {
        guard AppSettings.load().networkType == .mainnet else { return false }
        return ExchangeAvailability.allows(.cardBuy) || (shownOrder?.isFollowed ?? false)
    }

    /// A new order may be started: mainnet, where Stripe's onramp may be offered. A followed order alone only lets
    /// that order be picked up again (audit 2026-12-17-2: it made card buying offered in every storefront).
    @MainActor static var canStartNew: Bool {
        AppSettings.load().networkType == .mainnet && ExchangeAvailability.allows(.cardBuy)
    }

    /// Buy kUSDT with Debit Card is offered: a new order may be started, or a kUSDT order is still followed
    /// (what `kusdtOnlyResume()` picks up). Nothing is cleared here, so it's safe in a view's body.
    @MainActor static var offersKusdtCard: Bool {
        if canStartNew { return true }
        guard AppSettings.load().networkType == .mainnet, let buy = shownOrder, buy.isKusdtOnly else { return false }
        return buy.isFollowed
    }

    /// Buy Kaspa with Debit Card tapped: a paid order whose kUSDT arrived goes on to Buy Kaspa with
    /// that kUSDT (`openSwap(.form)`); one still on its way, or refunded, opens on its page; anything else
    /// starts a new order (`openPage`).
    /// An order bought as kUSDT only (Buy kUSDT with Debit Card) is never turned into a sale of
    /// that kUSDT here (audit 2026-12-01-2 L7): once it's over a new order starts; on its way, its
    /// page opens as the kUSDT purchase it is.
    @MainActor static func open(openSwap: (SwapView.Start) -> Void, openPage: (CardBuy?) -> Void) {
        if let buy = shownOrder {
            if buy.isKusdtOnly {
                if !buy.isFinished || buy.stage == .refunded {
                    openPage(buy)
                    return
                }
                CardBuyTracker.shared.clear()
                if canStartNew { openPage(nil) }
                return
            }
            // the swap is a kUSDT pool trade: only where the pool may be offered
            if buy.stage == .arrived, let units = buy.mintedUnits, ExchangeAvailability.allows(.kusdtPool) {
                SwapService.shared.prepareKusdtSell(from: buy.target, units: units)
                CardBuyTracker.shared.clear()
                openSwap(.form)
                return
            }
            // a refunded one too: its page is where the USDC is bridged again (audit 2026-11-27 M7)
            if !buy.isFinished || buy.stage == .refunded {
                openPage(buy)
                return
            }
            CardBuyTracker.shared.clear()
        }
        if canStartNew { openPage(nil) }
    }

    /// Buy kUSDT with Debit Card (owner, 2026-12-01): a kUSDT order still on its way, or
    /// refunded, opens on its page; one that's over is cleared and a new one starts (nil).
    /// A Buy Kaspa order is never picked up here, whatever its stage (audit 2026-12-01-3 W6): its
    /// page was the Buy Kaspa flow, so an order started again from it was recorded as Buy Kaspa
    /// though the person chose Buy kUSDT. Buy kUSDT starts its own order instead, and the Buy
    /// Kaspa one stays followed, reopening (or offering its swap) under Buy Kaspa with Debit
    /// Card (audit 2026-12-01-2 L7).
    @MainActor static func kusdtOnlyResume() -> CardBuy? {
        guard let buy = shownOrder, buy.isKusdtOnly else { return nil }
        if !buy.isFinished || buy.stage == .refunded { return buy }
        CardBuyTracker.shared.clear()
        return nil
    }

    /// The order to show: only one that was paid (one never paid is dropped once Buy Kaspa closes,
    /// and never shows, even before that check runs). A refused one shows too.
    @MainActor static var shownOrder: CardBuy? {
        guard let buy = CardBuyTracker.shared.buy, buy.paidSeen == true || buy.stage == .rejected else { return nil }
        return buy
    }
}

/// What a purchase's stage reads as, in the Buy/Sell sheet and over the page.
enum BuyKaspaStatus {
    /// `kusdtOnly`: bought as kUSDT (Buy kUSDT > Debit Card), so arriving is the end, no swap.
    static func line(_ buy: CardBuy, kusdtOnly: Bool = false) -> String {
        switch buy.stage {
        case .waitingPayment:
            return AppLocalization.string("Waiting for your payment")
        case .paid:
            return AppLocalization.string("Paid. Your USDC is on its way.")
        case .bridging:
            return AppLocalization.string("Bridging to Kaspa as kUSDT, usually about 20 minutes")
        case .arrived:
            let amount = buy.mintedUnits.map { TokenAmount.amount($0, token: .kusdt) } ?? WalletToken.kusdt.symbol
            if kusdtOnly { return String(format: AppLocalization.string("%@ arrived on your address."), amount) }
            return String(format: AppLocalization.string("%@ arrived. Swap it for Kaspa."), amount)
        case .signAgain:
            return AppLocalization.string("Open to sign the bridge again")
        case .rejected:
            return AppLocalization.string("Stripe refused this purchase. Nothing was taken.")
        case .refunded:
            return AppLocalization.string("The bridge couldn't run, so the USDC was returned. Open to bridge it again.")
        case .expired:
            return AppLocalization.string("Not paid. Nothing was taken.")
        }
    }
}

/// The flow, full screen from the Wallet tab: the address step, the page, then Swap.
struct BuyKaspaView: View {
    /// Buy kUSDT > Debit Card (owner, 2026-11-29): only kUSDT is bought, so the flow ends when
    /// it arrives, with Done instead of Swap to Kaspa.
    var kusdtOnly = false
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var tracker = CardBuyTracker.shared

    private enum Step: Equatable {
        case address
        case page(TrestlyTarget, session: String?)
        case swap
    }

    @State private var step: Step
    /// Fresh Address first (owner, 2026-11-26: "so kUSDT lands in a fresh address"), or Choose an
    /// Address: any regular address of the account, the Chatting Address too (owner, 2026-11-28).
    @State private var useFresh = true
    /// The address picked under Choose an Address.
    @State private var picked: TrestlyTarget?
    /// The next unused regular address (`TokenWallet.freshReceiveAddress`), revealed on Continue.
    @State private var fresh: FreshAddress?
    /// K's Ethereum address for this account; nil when its words aren't on this phone.
    @State private var ethereumAddress: String?
    @State private var checkedWords = false
    /// The address picked isn't this account's (audit 2026-11-29): said under the list, never used.
    @State private var targetRefused = false

    /// Opened to fund the chatting address (a chat's "Fund your chatting address" card): Choose an
    /// Address with the Chatting Address picked to start with.
    init(resume: CardBuy?, preferChatting: Bool = false, kusdtOnly: Bool = false) {
        // an order picked up again is what it was made as (audit 2026-12-01-2 L7); an order saved
        // before that was kept is taken as asked
        self.kusdtOnly = resume?.kusdtOnly ?? kusdtOnly
        _useFresh = State(initialValue: !preferChatting)
        if preferChatting, let chatting = WalletManager.shared.currentWallet?.publicAddress {
            _picked = State(initialValue: TrestlyTarget(label: AppLocalization.string("Chatting Address"),
                                                        address: chatting, spendingIndex: nil))
        }
        _step = State(initialValue: resume.map { .page($0.target, session: $0.session) } ?? .address)
    }

    var body: some View {
        ZStack {
            switch step {
            case .address:
                addressStep
                    .transition(.asymmetric(insertion: .move(edge: .leading), removal: .move(edge: .leading)))
            case .page(let target, let session):
                if let ethereumAddress {
                    CardBuyBrowserView(target: target, session: session, ethereumAddress: ethereumAddress,
                                       onClose: { dismiss() }, onSwap: kusdtOnly ? nil : { swap($0) })
                        .transition(.move(edge: .trailing))
                } else if checkedWords {
                    noWords
                } else {
                    ProgressView()
                }
            case .swap:
                // partway through the purchase: never swiped away (M3)
                SwapView(lockDismiss: true)
                    .transition(.move(edge: .trailing))
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        // Past the address step the page is Stripe's checkout, 3-D Secure or the permit: a pull
        // down at the page's top must not drag the sheet away (audit 2026-12-01-2 M3). Close is
        // the page's X.
        .interactiveDismissDisabled(step != .address)
        .onAppear {
            tracker.screenOpen = true
            if !checkedWords {
                ethereumAddress = EthereumAccount.address()
                checkedWords = true
            }
            if fresh == nil, case .address = step, let next = TokenWallet.shared.freshReceiveAddress(for: .cardBuy) {
                fresh = FreshAddress(index: next.index, address: next.address)
            }
        }
        // found used on chain while shown: the next one instead, while the address step still shows (audit 2026-12-08-2 L13)
        .onReceive(NotificationCenter.default.publisher(for: .freshSlotPassedOver)) { note in
            guard case .address = step,
                  note.userInfo?["purpose"] as? String == WalletManager.FreshSlotPurpose.cardBuy.rawValue,
                  note.userInfo?["index"] as? Int == fresh?.index,
                  let next = TokenWallet.shared.freshReceiveAddress(for: .cardBuy) else { return }
            fresh = FreshAddress(index: next.index, address: next.address)
        }
        .onDisappear {
            tracker.screenOpen = false
            // Shown but never taken to Trestly's page: other screens may give it out. Once the page
            // had it, it stays held for this run (an order may still be paid; audit 2026-11-29).
            if case .address = step { TokenWallet.shared.releaseFreshReceiveAddress(for: .cardBuy) }
        }
    }

    private func swap(_ buy: CardBuy) {
        guard let units = buy.mintedUnits, ExchangeAvailability.allows(.kusdtPool) else { return }
        SwapService.shared.prepareKusdtSell(from: buy.target, units: units)
        tracker.clear()
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { step = .swap }
    }

    private struct FreshAddress {
        let index: Int
        let address: String
    }

    private var canContinue: Bool {
        ethereumAddress != nil && (useFresh ? fresh != nil : picked != nil)
    }

    private var addressStep: some View {
        SendStepScreen(title: kusdtOnly ? Text("Buy kUSDT") : Text("Buy Kaspa"), onCancel: { dismiss() },
                       continueTitle: "Continue", canContinue: canContinue) {
            let target: TrestlyTarget
            if useFresh {
                guard let fresh else { return }
                target = TrestlyTarget(label: String(format: AppLocalization.string("Address #%lld"),
                                                     WalletManager.addressNumber(forIndex: fresh.index)),
                                       address: fresh.address, spendingIndex: fresh.index)
                // not revealed yet: only once the page makes an order to it (`CardBuyTracker.follow`
                // records it as handed out, audit 2026-12-01 L5), so opening Buy Kaspa and leaving
                // doesn't use up an address
            } else {
                guard let picked else { return }
                target = picked
            }
            // only an address of the signed-in account: kUSDT bought by card lands where this
            // says, so one carried over from another account (or a stale pick) is refused
            guard WalletManager.shared.isOwnRegularAddress(target.address, spendingIndex: target.spendingIndex) else {
                targetRefused = true
                Haptics.error()
                return
            }
            targetRefused = false
            TokenWallet.shared.noteReceiveAddressShown(target.address)
            withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { step = .page(target, session: nil) }
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SendStepQuestion(text: "Where should your kUSDT land?")
                    HStack(spacing: 10) {
                        SelectablePill(title: "Fresh Address", selected: useFresh) {
                            useFresh = true
                        }
                        SelectablePill(title: "Choose an Address", selected: !useFresh) {
                            useFresh = false
                        }
                    }
                    if useFresh {
                        addressCard(title: fresh.map {
                            String(format: AppLocalization.string("Address #%lld"), WalletManager.addressNumber(forIndex: $0.index))
                        } ?? AppLocalization.string("Fresh Address"), address: fresh?.address,
                                    note: accountWord("A new address that has never been used, so this purchase stays apart from your username and chats."))
                    } else {
                        // regular addresses only (kUSDT can't be on a quantum one)
                        OwnAddressList(selected: picked?.address, excludeQuantum: true) { source in
                            switch source {
                            case .chatting:
                                if let chatting = WalletManager.shared.currentWallet?.publicAddress {
                                    picked = TrestlyTarget(label: AppLocalization.string("Chatting Address"),
                                                           address: chatting, spendingIndex: nil)
                                }
                            case .spending(let index, let address, let label):
                                picked = TrestlyTarget(label: label, address: address, spendingIndex: index)
                            }
                        }
                    }
                    if targetRefused {
                        Text("This address isn't one of this account's addresses, so K won't buy to it. Pick another address.")
                            .font(.footnote)
                            .foregroundColor(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if checkedWords && ethereumAddress == nil {
                        Text("K needs this account's recovery words on this phone to buy with a card.")
                            .font(.footnote)
                            .foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Stripe sells to buyers in the US and the EU. The card fee and network fees show on the next page, before you pay.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
        }
    }

    private func addressCard(title: String, address: String?, note: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title)
                .font(.subheadline.weight(.semibold))
            if let address {
                Text(verbatim: "\(address.prefix(14))...\(address.suffix(6))")
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(note)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 16))
    }

    private var noWords: some View {
        VStack(spacing: 16) {
            Text("K needs this account's recovery words on this phone to buy with a card.")
                .multilineTextAlignment(.center)
            Button("Done") { dismiss() }
                .font(.headline)
        }
        .padding(24)
    }
}

/// Trestly's buy page inside K: Close, the site, which address the kUSDT lands on, the page with
/// K's Kaspa side (`TrestlyProvider`, for that address) and Ethereum side
/// (`CardBuyEthereumProvider`), and once the order is paid, where it is, with Swap to Kaspa when
/// the kUSDT is in.
struct CardBuyBrowserView: View {
    let target: TrestlyTarget
    let session: String?
    let onClose: () -> Void
    /// nil when only kUSDT is bought: the arrived order ends with Done.
    let onSwap: ((CardBuy) -> Void)?
    @StateObject private var provider: TrestlyProvider
    @StateObject private var ethereum: CardBuyEthereumProvider
    @ObservedObject private var tracker = CardBuyTracker.shared
    @State private var isLoading = true
    @StateObject private var reloader = WebPageReloader()

    init(target: TrestlyTarget, session: String?, ethereumAddress: String,
         onClose: @escaping () -> Void, onSwap: ((CardBuy) -> Void)?) {
        self.target = target
        self.session = session
        self.onClose = onClose
        self.onSwap = onSwap
        let site = TrestlyBrowserView.siteURL
        _provider = StateObject(wrappedValue: TrestlyProvider(target: target, siteURL: site))
        // the order it makes is kept as kUSDT-only when there's no Swap to Kaspa (L7)
        _ethereum = StateObject(wrappedValue: CardBuyEthereumProvider(target: target, siteURL: site, address: ethereumAddress,
                                                                      kusdtOnly: onSwap == nil))
    }

    /// `/buy`, or an order already on its way (`/buy?session=`), which the page shows as it goes.
    private var url: URL {
        let buy = TrestlyBrowserView.siteURL.appendingPathComponent("buy")
        guard let session, var components = URLComponents(url: buy, resolvingAgainstBaseURL: false) else { return buy }
        components.queryItems = [URLQueryItem(name: "session", value: session)]
        return components.url ?? buy
    }

    /// The order this page made, once it's paid (before that the page itself is the whole story).
    private var followed: CardBuy? {
        guard let buy = tracker.buy, buy.address == target.address, buy.paidSeen == true else { return nil }
        return buy
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundColor(.accentColor)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(.regularMaterial))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Close"))
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                    Text(verbatim: TrestlyBrowserView.siteURL.host ?? "trestly.io")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundColor(.secondary)
                Spacer(minLength: 0)
                WebPageRefreshButton(isLoading: isLoading, size: 40, tint: .accentColor) { reloader.reload() }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(.bar)

            HStack(spacing: 8) {
                Image("KaspaLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 14, height: 14)
                Text(verbatim: String(format: AppLocalization.string("kUSDT lands on: %@"), target.label))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Text(verbatim: "\(target.address.prefix(14))...\(target.address.suffix(6))")
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.accentColor.opacity(0.12))

            TrestlyWebView(url: url, provider: provider, ethereum: ethereum, reloader: reloader, isLoading: $isLoading)
                // the web view moves its own page for the keyboard; SwiftUI shrinking it as well made
                // the page jump on every tap in Stripe's card and code fields, so Paste, AutoFill and
                // a texted code couldn't land (owner, 2026-11-26)
                .ignoresSafeArea(.keyboard, edges: .bottom)
        }
        .background(Color(.systemBackground))
        .safeAreaInset(edge: .bottom) {
            if let buy = followed {
                statusBar(buy)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let page = ethereum.lastStripePage, ethereum.stripePage == nil {
                stripePageBar(page)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.9), value: followed?.stage)
        .animation(.spring(response: 0.4, dampingFraction: 0.9), value: ethereum.lastStripePage?.id)
        // Apple Pay (owner, 2026-12-02): the order's own Stripe page in Apple's Safari view, which
        // runs none of K's scripts; the buy page under it follows the order and moves on once paid.
        .fullScreenCover(item: $ethereum.stripePage) { page in
            StripePaymentSafariView(url: page.url) { ethereum.stripePage = nil }
                .ignoresSafeArea()
        }
        .onChange(of: followed?.id) { paid in
            // paid: nothing left to do on Stripe's page
            if paid != nil {
                ethereum.stripePage = nil
                ethereum.lastStripePage = nil
            }
        }
        .toast(message: provider.banner)
        .sheet(item: $ethereum.pending) { request in
            CardBuySignSheet(request: request) { approved in
                ethereum.pending = nil
                request.respond(approved)
            }
            .onDisappear { request.respond(false) }
        }
        .sheet(item: $provider.approval) { request in
            TrestlyApprovalSheet(request: request) { approved in
                provider.approval = nil
                request.respond(approved)
            }
            .onDisappear { request.respond(false) }
        }
        .onDisappear {
            provider.close()
            ethereum.close()
        }
    }

    /// Back from Stripe's page before the order was paid: open it again (Apple Pay is only there).
    private func stripePageBar(_ page: StripePaymentPage) -> some View {
        Button {
            Haptics.impact(.light)
            ethereum.stripePage = page
        } label: {
            Label("Open Stripe's Payment Page", systemImage: "creditcard")
                .font(.headline)
                .foregroundColor(.black)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(Capsule().fill(Color.accentColor))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func statusBar(_ buy: CardBuy) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if buy.stage == .arrived {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                } else if !buy.isFinished {
                    ProgressView().controlSize(.small)
                }
                Text(verbatim: BuyKaspaStatus.line(buy, kusdtOnly: onSwap == nil || !ExchangeAvailability.allows(.kusdtPool)))
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            if buy.stage == .arrived, onSwap == nil || !ExchangeAvailability.allows(.kusdtPool) {
                Button {
                    Haptics.impact(.light)
                    CardBuyTracker.shared.clear()
                    onClose()
                } label: {
                    Text("Done")
                        .font(.headline)
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Capsule().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
            } else if buy.stage == .arrived, let onSwap, ExchangeAvailability.allows(.kusdtPool) {
                Button {
                    Haptics.impact(.light)
                    onSwap(buy)
                } label: {
                    Label("Swap to Kaspa", systemImage: "arrow.left.arrow.right")
                        .font(.headline)
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Capsule().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
            } else if !buy.isFinished {
                Text("You can close this. K keeps following your order on the Wallet tab.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .background(.bar)
    }
}

/// The one Ethereum signature Buy Kaspa asks for: the USDC permit that lets Trestly's bridge move
/// the USDC to Kaspa. Shown only once `PermitRequest.parse` has checked it.
struct CardBuySignSheet: View {
    let request: PermitRequest
    let onAnswer: (Bool) -> Void
    /// Approve wakes a moment after the sheet appears, so a tap meant for the page behind can't
    /// land on it (as `TrestlyApprovalSheet`; audit 2026-12-01 L7).
    @State private var armed = false

    var body: some View {
        SendStepScreen(title: Text("Approve the Bridge"), onCancel: { onAnswer(false) },
                       continueTitle: "Approve", canContinue: armed) {
            guard armed else { return }
            onAnswer(true)
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "signature")
                            .font(.title3.weight(.semibold))
                            .foregroundColor(.accentColor)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(Color.accentColor.opacity(0.15)))
                        Text("One signature lets Trestly's bridge take up to this much USDC from K's Ethereum address and deposit it to Kaspa as kUSDT. No ETH is needed, and no Kaspa leaves your wallet.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(sendKaspaGlass(cornerRadius: 16))

                    VStack(spacing: 0) {
                        row("Up to") { Text(verbatim: request.amountText).font(.subheadline.monospacedDigit().weight(.semibold)) }
                        Divider()
                        row("kUSDT lands on") {
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(verbatim: request.target.label)
                                    .font(.subheadline.weight(.semibold))
                                Text(verbatim: "\(request.target.address.prefix(14))...\(request.target.address.suffix(6))")
                                    .font(.caption.monospaced())
                                    .foregroundColor(.secondary)
                            }
                        }
                        Divider()
                        row("Ends") {
                            Text(request.deadline, style: .time)
                                .font(.subheadline)
                        }
                        Divider()
                        // the whole deposit address, never cut (audit 2026-11-26): K can't check it
                        // itself (Trestly's factory names it from fee caps the permit doesn't carry)
                        row("Bridge") {
                            Text(verbatim: request.spender.wrappingAnywhere)
                                .font(.caption.monospaced())
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 14)
                    .background(sendKaspaGlass(cornerRadius: 16))

                    Text("K's Ethereum address comes from this account's words, as any Ethereum wallet would make it.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
        }
        .interactiveDismissDisabled(false)
        .task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            armed = true
        }
    }

    private func row<Value: View>(_ title: LocalizedStringKey, @ViewBuilder value: () -> Value) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.subheadline)
                .foregroundColor(.secondary)
            Spacer(minLength: 12)
            value()
        }
        .padding(.vertical, 12)
    }
}

/// Stripe's hosted page for a card order, in `SFSafariViewController` (owner, 2026-12-02): Apple
/// Pay works there, never in a web view K injects scripts into.
struct StripePaymentSafariView: UIViewControllerRepresentable {
    let url: URL
    let onDone: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let configuration = SFSafariViewController.Configuration()
        configuration.entersReaderIfAvailable = false
        configuration.barCollapsingEnabled = false
        let controller = SFSafariViewController(url: url, configuration: configuration)
        controller.dismissButtonStyle = .done
        controller.preferredControlTintColor = UIColor(Color.accentColor)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}

    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let onDone: () -> Void
        init(onDone: @escaping () -> Void) { self.onDone = onDone }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { onDone() }
    }
}
