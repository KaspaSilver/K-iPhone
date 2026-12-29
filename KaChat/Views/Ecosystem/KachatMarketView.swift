import SwiftUI
import UIKit

/// The ".kachat" wordmark as a template image, drawn tinted like any SF Symbol.
enum KachatTabIcon {
    private static var cache: [String: UIImage] = [:]

    /// A template image `side` points tall; the word is wider than it is tall. `fontScale` is the
    /// word's size as a share of `side` - the dock passes a smaller one, so the item is no wider
    /// than the tabs beside it.
    static func image(side: CGFloat, fontScale: CGFloat = 0.62) -> UIImage {
        let key = "\(Int(side.rounded()))-\(Int((fontScale * 100).rounded()))"
        if let cached = cache[key] { return cached }
        let font = UIFont.systemFont(ofSize: side * fontScale, weight: .heavy)
        let rounded = font.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: font.pointSize) } ?? font
        let text = NSAttributedString(string: ".kachat", attributes: [.font: rounded, .foregroundColor: UIColor.black])
        let measured = text.size()
        let width = max(measured.width, side)
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: width, height: side)).image { _ in
            text.draw(at: CGPoint(x: (width - measured.width) / 2, y: (side - measured.height) / 2))
        }
        let template = rendered.withRenderingMode(.alwaysTemplate)
        cache[key] = template
        return template
    }

    static func view(side: CGFloat) -> some View {
        Image(uiImage: image(side: side))
            .renderingMode(.template)
            .foregroundStyle(Color.accentColor)
    }
}

/// The .kachat tab: the marketplace for KaChat's own names - claim one, list it, buy one,
/// peer to peer and trustless (the name and the payment settle together on chain, no one holds
/// either in between).
///
/// On mainnet it is UI only: search answers "not live yet", listings and activity show
/// placeholder skeletons, and every action is disabled with "Coming soon". No invented names or
/// prices anywhere - the skeletons are redacted shapes, so nothing here can be mistaken for a
/// real listing.
///
/// On TESTNET (testnet-10, with the bundled registry manifest verified) it is live
/// (`KachatNamesLiveViews.swift`): search shows real availability and the price, Claim registers,
/// the pages read the registry (`KachatNamesRegistry`), and registrations in flight show their
/// progress.
///
/// The screen leads with what most people come for: the name search, right under the logo, with
/// Claim on a free name. Under it, any claims in progress, your names, then a short row of each page - Available, For sale, Expired - and the
/// latest activity, each with See All for the full page.
struct KachatMarketView: View {
    /// Names for sale, names in their grace period (counting down to release), expired names
    /// anyone may claim, and everything that happens in the registry.
    /// Your own names (and the offers you made) live in the Wallet tab's Your Domains.
    private enum Page: String, CaseIterable, Identifiable {
        case market, available, expired, activity

        var id: String { rawValue }

        var title: String {
            switch self {
            case .market: return "Marketplace"
            case .expired: return "Expired"
            case .available: return "Available"
            case .activity: return "Activity"
            }
        }
    }

    @State private var showHowItWorks = false
    @StateObject private var live = KachatHubModel()
    @State private var claimTarget: KachatClaimTarget?
    /// A name opened from a notification (`KachatDeepLink`).
    @State private var nameRoute: KachatNameRoute?
    /// The Marketplace page, opened by `kapay://market`.
    @State private var showMarketplace = false
    /// The stats button (top left): `KachatFeeStatsView`.
    @State private var showFeeStats = false
    /// An Available tile tapped outside its Claim button: the name opens.
    @State private var openName: KachatNames.NameInfo?
    @ObservedObject private var actions = KachatNamesActions.shared
    @Environment(\.hubSectionHidden) private var hubHidden
    /// The registry moved while the section was hidden in Kaspa Hub: reload when it shows.
    @State private var missedRevision = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    hero
                    KachatNameSearchCard(live: live) { claimTarget = $0 }
                    if live.isLive {
                        liveSections
                    }
                }
                .padding(.bottom, 28)
            }
            // A swipe down takes the search keyboard away (owner, 2026-12-09).
            .scrollDismissesKeyboard(.interactively)
            // Pull to refresh once it's up, and to try again when it couldn't be reached.
            .modifier(KachatRefreshable(enabled: live.isLive || live.ready == false) { await live.refresh() })
            // Only while the section shows: a kept, hidden section got `.task` (a status
            // request and a node call) on every Hub tab selection (audit 2026-11-24 #23).
            .onScreenPresence(appear: {
                Task {
                    await live.start()
                    if missedRevision {
                        missedRevision = false
                        await live.reload()
                    }
                }
            }, disappear: {})
            // hidden in Kaspa Hub (a route took the screen): its sheets go, or they stayed over the tab routed to (audit
            // 2026-12-07-4 L20). Only then: a cover or a push over the root fired disappear too, and How It Works closed
            // itself as it opened (audit 2026-12-08 M11). An unfinished claim comes back on its own.
            .onHubSectionLeft {
                showHowItWorks = false
                claimTarget = nil
            }
            .onReceive(KachatNamesRegistry.shared.$revision.dropFirst()) { _ in
                guard live.isLive else { return }
                // hidden: reload once it shows again, not now
                guard !hubHidden else { missedRevision = true; return }
                Task { await live.reload() }
            }
            .modifier(KachatNameRouteDestination(route: $nameRoute))
            .navigationDestination(isPresented: $showMarketplace) { pageScreen(.market) }
            .navigationDestination(isPresented: $showFeeStats) { KachatFeeStatsView() }
            .navigationDestination(isPresented: Binding(get: { openName != nil }, set: { if !$0 { openName = nil } })) {
                if let openName { KachatListingDetailView(info: openName) }
            }
            // A notification that opened this screen fresh (a cold start, or .kachat not the open
            // tab) leaves its name pending: open it once the screen is up. Pushing in
            // the same update as the stack's first appearance came up as a blank screen.
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    takePendingName()
                    takePendingMarketplace()
                }
            }
            // after the tab switch to this screen has landed: a push onto a stack that isn't on
            // screen yet came up blank
            .onReceive(NotificationCenter.default.publisher(for: .openKachatName)) { _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    takePendingName()
                    takePendingMarketplace()
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Usernames")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // what usernames have paid the network: 7 days, 30 days, all time
                ToolbarItem(placement: .navigationBarLeading) {
                    if live.isLive {
                        Button {
                            showFeeStats = true
                        } label: {
                            Image(systemName: "chart.bar.xaxis")
                        }
                        .accessibilityLabel(Text("Username Fees"))
                    }
                }
                ToolbarItem(placement: .principal) { BalanceToolbarLabel() }
                // names being claimed show on the screen itself (`claimsInFlight`)
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showHowItWorks = true
                    } label: {
                        Image(systemName: "questionmark.circle")
                    }
                    .accessibilityLabel(Text("How it works"))
                }
            }
            .fullScreenCover(isPresented: $showHowItWorks) {
                KachatHelpView(isLive: KachatLive.isEnabled && !live.upgrading) { showHowItWorks = false }
            }
        }
        // on the stack, so the Marketplace page it opens from can be pushed
        .sheet(item: $claimTarget) { target in
            KachatClaimSheet(target: target)
        }
    }

    // MARK: - The screen's sections

    /// Your names, without any that lapsed (they're no longer yours).
    private var ownNames: [KachatNames.NameInfo] {
        let grace = KachatNamesRegistry.shared.graceMs
        return live.mine.filter { $0.status(graceMs: grace) != .lapsed }
    }

    @ViewBuilder
    private var liveSections: some View {
        if !actions.openRegistrations.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                hubHeader("Claiming")
                ForEach(actions.openRegistrations) { KachatRegistrationCard(registration: $0) }
            }
        }
        if !ownNames.isEmpty {
            yourNames
        }
        if !live.loaded {
            ProgressView().padding(.vertical, 12)
        } else if let error = live.loadError {
            Text(verbatim: error)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        } else {
            if !live.lapsed.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    hubHeader("Available", seeAll: .available)
                    carousel {
                        ForEach(live.lapsed.prefix(12)) { n in
                            KachatLapsedTile(info: n, onOpen: { openName = n }, onClaim: { claimTarget = $0 })
                                .frame(width: Self.tileWidth)
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                hubHeader("For sale", seeAll: live.listings.isEmpty ? nil : .market)
                if live.listings.isEmpty {
                    KachatLiveEmpty(text: "No names are listed right now.")
                } else {
                    carousel {
                        ForEach(live.listings.prefix(12)) { KachatListingTile(info: $0).frame(width: Self.tileWidth) }
                    }
                }
            }
            if !live.grace.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    hubHeader("Expired", seeAll: .expired)
                    carousel {
                        ForEach(live.grace.prefix(12)) { KachatGraceTile(info: $0, model: live).frame(width: Self.tileWidth) }
                    }
                }
            }
            if !live.activity.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    hubHeader("Recent activity", seeAll: .activity)
                    let latest = Array(live.activity.prefix(4))
                    VStack(spacing: 0) {
                        ForEach(Array(latest.enumerated()), id: \.element.id) { index, e in
                            KachatEventRow(event: e, showName: true)
                            if index < latest.count - 1 { Divider().padding(.leading, 56) }
                        }
                    }
                    .kachatGlass()
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    private static let tileWidth: CGFloat = 158

    /// Your names in a row; each opens its page (renew, list, transfer, the profile).
    private var yourNames: some View {
        VStack(alignment: .leading, spacing: 10) {
            hubHeader("Your Names")
            carousel {
                ForEach(ownNames) { n in
                    NavigationLink { KachatListingDetailView(info: n) } label: {
                        KachatNameTile(name: n.name) {
                            if let badge = KachatLiveDomainsTab.badge(for: n, graceMs: KachatNamesRegistry.shared.graceMs) {
                                Text(verbatim: badge)
                                    .font(.caption2.weight(.bold))
                                    .foregroundColor(.orange)
                            }
                            if let line = KachatLiveDomainsTab.expiryLine(for: n, graceMs: KachatNamesRegistry.shared.graceMs) {
                                Text(verbatim: line)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                        }
                        .frame(width: Self.tileWidth)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// A section's title, with See All when it has a full page.
    private func hubHeader(_ title: LocalizedStringKey, seeAll page: Page? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.title3.weight(.bold))
            Spacer()
            if let page {
                NavigationLink { pageScreen(page) } label: {
                    Text("See All")
                        .font(.subheadline.weight(.semibold))
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private func carousel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) { content() }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
        }
    }

    private func pageScreen(_ page: Page) -> some View {
        ScrollView {
            VStack(spacing: 18) {
                pageContent(page)
            }
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .modifier(KachatRefreshable(enabled: live.isLive || live.ready == false) { await live.refresh() })
        .background(Color(.systemGroupedBackground))
        .navigationTitle(LocalizedStringKey(page.title))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) { KachatClaimsButton() }
        }
    }

    /// Live, or not launched here (mainnet): the same pages - empty on mainnet. The placeholder
    /// pages remain only for a testnet registry that is setting up.
    @ViewBuilder
    private func pageContent(_ page: Page) -> some View {
        if KachatLive.isEnabled, !live.isLive, !live.upgrading {
            // on its way, or unreachable (the header says why): never the placeholders (audit 2026-12-29 M2)
            if live.ready == nil {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 40)
            }
        } else if live.isLive || !KachatNamesService.isLaunched {
            switch page {
            case .market: KachatLiveMarketPage(model: live)
            case .expired: KachatLiveExpiredPage(model: live)
            case .available: KachatLiveAvailablePage(model: live)
            case .activity: KachatLiveActivityPage(model: live)
            }
        } else {
            switch page {
            case .market: marketPage
            case .expired: expiredPage
            case .available: availablePage
            case .activity: activityPage
            }
        }
    }

    private func takePendingMarketplace() {
        guard KachatDeepLink.pendingMarketplace else { return }
        KachatDeepLink.pendingMarketplace = false
        showMarketplace = true
    }

    /// Opens the name a tapped notification pointed at (testnet only, where names are live).
    /// One name screen at a time: the same name again leaves the open one as it is, and another
    /// name replaces it (closed first, then opened) instead of piling up on the stack.
    private func takePendingName() {
        guard let name = KachatDeepLink.pendingName, KachatLive.isEnabled else { return }
        KachatDeepLink.pendingName = nil
        let route = KachatNameRoute(name: name)
        guard let open = nameRoute else {
            nameRoute = route
            return
        }
        guard open != route else { return }
        nameRoute = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { nameRoute = route }
    }

    // MARK: - Hero

    private var hero: some View {
        VStack(spacing: 8) {
            // "Usernames", where the ".kachat" wordmark was (owner, 2026-11-26)
            Text("Usernames")
                .font(.system(size: 34, weight: .heavy, design: .rounded))
                .foregroundStyle(Color.accentColor)
            Text("Claim your name on Kaspa")
                .font(.subheadline)
                .foregroundColor(.secondary)
            if live.isLive {
                KachatTestnetBadge()
            } else if KachatLive.isEnabled, live.upgrading {
                // the bundled manifest is for the previous registry: a calm "setting up", no error
                HStack(spacing: 6) {
                    KachatTestnetBadge()
                    settingUpPill
                }
                Text("The .kachat registry is being upgraded. Names open here again once the new registry is live.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            } else if !KachatLive.isEnabled {
                comingSoonPill
            } else {
                KachatTestnetBadge()
                if live.ready == false, let error = live.setupError {
                    Text(verbatim: error)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
            }
        }
        .padding(.top, 8)
    }

    private var settingUpPill: some View {
        Label("Setting up", systemImage: "hammer")
            .font(.caption.weight(.bold))
            .foregroundColor(.accentColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
    }

    private var comingSoonPill: some View {
        Text("Coming soon")
            .font(.caption.weight(.bold))
            .foregroundColor(.accentColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
    }

    // MARK: - Marketplace

    private var marketPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader("For sale", detail: nil)
            KachatNameGrid {
                ForEach(0..<4, id: \.self) { _ in
                    NavigationLink { KachatListingDetailView() } label: { tilePlaceholder(footer: "000 \(KaspaUnit.symbol)") }
                        .buttonStyle(.plain)
                }
            }

            Button {} label: {
                Label("List a Name for Sale", systemImage: "tag")
                    .font(.subheadline.weight(.bold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.bordered)
            .disabled(true)
            .padding(.horizontal, 16)

            Text("Listings appear here once .kachat names launch.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity)
        }
        .padding(.top, 4)
    }

    private func sectionHeader(_ title: LocalizedStringKey, detail: LocalizedStringKey?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.headline)
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 16)
    }

    /// A name tile's shape, redacted: no invented name or price.
    private func tilePlaceholder(footer: String) -> some View {
        KachatNameTile(name: "somename") {
            Text(verbatim: footer)
                .font(.subheadline.weight(.semibold))
        }
        .redacted(reason: .placeholder)
    }

    // MARK: - Expired

    private var expiredPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader("Expired", detail: nil)
            KachatNameGrid {
                ForEach(0..<2, id: \.self) { _ in tilePlaceholder(footer: "00:00") }
            }
            Text("Names in their grace period appear here once .kachat names launch.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity)
        }
        .padding(.top, 4)
    }

    // MARK: - Available

    private var availablePage: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader("Available", detail: nil)
            KachatNameGrid {
                ForEach(0..<2, id: \.self) { _ in tilePlaceholder(footer: "000 \(KaspaUnit.symbol)") }
            }
            Text("Expired names appear here once .kachat names launch.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity)
        }
        .padding(.top, 4)
    }

    // MARK: - Activity

    private var activityPage: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("Recent activity", detail: "Every claim, renewal, listing, sale, offer, transfer and reclaim across the registry.")
            VStack(spacing: 0) {
                ForEach(0..<4, id: \.self) { index in
                    HStack(spacing: 12) {
                        Image(systemName: ["tag", "cart", "at", "arrow.left.arrow.right"][index])
                            .foregroundColor(.accentColor)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: "somename.kachat sold")  // redacted shape, never read
                                .font(.subheadline.weight(.semibold))
                            Text(verbatim: "2h ago")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .redacted(reason: .placeholder)
                        Spacer()
                        Text(verbatim: "000 \(KaspaUnit.symbol)")
                            .font(.subheadline)
                            .redacted(reason: .placeholder)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    if index < 3 { Divider().padding(.leading, 56) }
                }
            }
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
            .padding(.horizontal, 16)
            Text("Activity appears here once .kachat names launch.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity)
        }
        .padding(.top, 4)
    }

}

// MARK: - Listing

/// One listing in the .kachat marketplace: the name and its price, the three ways to act on it
/// - buy it at the listed price or make an offer - the offers already
/// on it, and its history.
///
/// With no `info` (a network where names haven't launched) the name, price, seller and offers are
/// redacted shapes and every final action is disabled. `sellerAddress` is where a real listing
/// hands in its seller.
struct KachatListingDetailView: View {
    var sellerAddress: String? = nil
    /// A real name: the live detail with its actions instead of the mockup.
    var info: KachatNames.NameInfo? = nil

    @State private var showBuy = false
    @State private var showOffer = false

    var body: some View {
        if let info, KachatLive.isEnabled {
            KachatLiveNameDetail(info: info)
        } else {
            mockup
        }
    }

    private var mockup: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                nameCard
                actionButtons
                sellerCard
                offersSection
                historySection
                notes
            }
            .padding(.vertical, 16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Listing")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showBuy) { KachatBuySheet() }
        .sheet(isPresented: $showOffer) { KachatOfferSheet() }
        .closesOnRoute { showBuy = false; showOffer = false } // (audit 2026-12-10-2 M6)
    }

    private var nameCard: some View {
        VStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.accentColor)
                .frame(height: 120)
                .overlay(
                    Text(verbatim: "name.kachat")
                        .font(.title2.weight(.heavy))
                        .foregroundColor(.black)
                        .redacted(reason: .placeholder)
                )
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Price")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(verbatim: "000 \(KaspaUnit.symbol)")
                        .font(.title3.weight(.bold))
                        .redacted(reason: .placeholder)
                }
                Spacer()
                Text(verbatim: "listed 1h ago")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .redacted(reason: .placeholder)
            }
            KachatComingSoonPill()
        }
        .padding(14)
        .background(KachatCardBackground())
        .padding(.horizontal, 16)
    }

    private var actionButtons: some View {
        HStack(spacing: 12) {
            Button { showBuy = true } label: {
                Label("Buy Now", systemImage: "cart")
                    .font(.subheadline.weight(.bold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)

            Button { showOffer = true } label: {
                Label("Make an Offer", systemImage: "hand.raised")
                    .font(.subheadline.weight(.bold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 16)
    }

    private var sellerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            KachatSectionHeader(title: "Seller", detail: nil)
            HStack(spacing: 12) {
                Circle()
                    .fill(Color.accentColor.opacity(0.25))
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: sellerAddress.map(KaspaAddress.shortAlias) ?? "kaspa:xxxx....xxxx")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .redacted(reason: sellerAddress == nil ? .placeholder : [])
                }
                Spacer(minLength: 8)
            }
            .padding(14)
            .background(KachatCardBackground())
            .padding(.horizontal, 16)
        }
    }

    private var offersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            KachatSectionHeader(title: "Offers", detail: "Open offers on this name, highest first. The seller can accept any of them.")
            VStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { index in
                    HStack(spacing: 12) {
                        Image(systemName: "hand.raised")
                            .foregroundColor(.accentColor)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: "kaspa:xxxx....xxxx")
                                .font(.subheadline.weight(.semibold))
                            Text(verbatim: "expires in 2d")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .redacted(reason: .placeholder)
                        Spacer()
                        Text(verbatim: "000 \(KaspaUnit.symbol)")
                            .font(.subheadline.weight(.semibold))
                            .redacted(reason: .placeholder)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    if index < 2 { Divider().padding(.leading, 50) }
                }
            }
            .background(KachatCardBackground())
            .padding(.horizontal, 16)
        }
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            KachatSectionHeader(title: "History", detail: nil)
            VStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { index in
                    HStack(spacing: 12) {
                        Image(systemName: ["tag", "arrow.left.arrow.right", "at.badge.plus"][index])
                            .foregroundColor(.accentColor)
                            .frame(width: 24)
                        Text(verbatim: "listed by kaspa:xxxx")
                            .font(.subheadline)
                            .redacted(reason: .placeholder)
                        Spacer()
                        Text(verbatim: "3d ago")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .redacted(reason: .placeholder)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    if index < 2 { Divider().padding(.leading, 50) }
                }
            }
            .background(KachatCardBackground())
            .padding(.horizontal, 16)
        }
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Buying pays the seller and moves the name to you in one transaction.", systemImage: "cart")
            Label(KaspaUnit.label(AppLocalization.string("An offer locks your KAS on chain until the seller accepts it, you withdraw it, or it expires.")), systemImage: "lock")
        }
        .font(.footnote)
        .foregroundColor(.secondary)
        .padding(.horizontal, 20)
    }
}

/// Buy at the listed price: what you pay, then one confirmation. Opens full height with Cancel
/// top left, the same as the offer sheet. Disabled until names launch.
struct KachatBuySheet: View {
    /// A real listing: the live purchase instead of the mockup.
    var info: KachatNames.NameInfo? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let info, KachatLive.isEnabled {
            KachatLiveBuySheet(info: info)
        } else {
            mockup
        }
    }

    private var mockup: some View {
        NavigationStack {
            Form {
                Section {
                    summaryRow("Name", value: "name.kachat")
                    summaryRow("Price", value: "000 \(KaspaUnit.symbol)")
                    summaryRow("Network fee", value: "0.0000 \(KaspaUnit.symbol)")
                    summaryRow("Total", value: "000 \(KaspaUnit.symbol)", bold: true)
                } footer: {
                    Text("The payment reaches the seller and the name reaches you in the same transaction - both happen, or neither does.")
                }

                Section {
                    Button {} label: {
                        Text("Confirm Purchase")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(true)
                } footer: {
                    Text("Buying opens when .kachat names launch.")
                }
            }
            .navigationTitle("Buy Name")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func summaryRow(_ title: LocalizedStringKey, value: String, bold: Bool = false) -> some View {
        HStack {
            Text(title).fontWeight(bold ? .semibold : .regular)
            Spacer()
            Text(verbatim: value)
                .fontWeight(bold ? .semibold : .regular)
                .redacted(reason: .placeholder)
        }
    }
}

/// Make an offer: an amount, how long it stands, and what happens to the KAS meanwhile. The
/// amount and expiry can be set so the form can be tried; sending is disabled until names launch.
struct KachatOfferSheet: View {
    /// A real name: the live offer instead of the mockup.
    var info: KachatNames.NameInfo? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var amount = ""
    @State private var expiry: Expiry = .threeDays

    private enum Expiry: String, CaseIterable, Hashable {
        // up to 7 days, the app's cap on offers (KachatNamesActions.maxOfferDays)
        case oneDay, threeDays, sevenDays

        /// The localization key.
        var key: String {
            switch self {
            case .oneDay: return "1 Day"
            case .threeDays: return "3 Days"
            case .sevenDays: return "7 Days"
            }
        }
    }

    var body: some View {
        if let info, KachatLive.isEnabled {
            KachatLiveOfferSheet(name: info.name, info: info)
        } else {
            mockup
        }
    }

    private var mockup: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("Name")
                        Spacer()
                        Text(verbatim: "name.kachat").redacted(reason: .placeholder)
                    }
                    HStack {
                        Text("Listed at")
                        Spacer()
                        Text(verbatim: "000 \(KaspaUnit.symbol)").redacted(reason: .placeholder)
                    }
                }

                Section {
                    HStack {
                        TextField("0", text: $amount.groupedAmount)
                            .keyboardType(.decimalPad)
                            .font(.title3.weight(.semibold))
                        Text(verbatim: KaspaUnit.symbol)
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Your offer")
                } footer: {
                    KaspaUnit.text("Your KAS stays locked on chain until the owner accepts or declines, you withdraw the offer, or it expires - then anyone can send it back to you.")
                }

                Section {
                    // the cycle button: time frames are never a row of pills (owner, 2026-12-08; audit 2026-12-08-4 L29)
                    HStack {
                        Spacer()
                        CycleCapsuleButton(options: Expiry.allCases, selection: $expiry, title: { $0.key },
                                           hint: "Switches the time period")
                        Spacer()
                    }
                } header: {
                    Text("Expires after")
                }

                Section {
                    Button {} label: {
                        Text("Send Offer")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(true)
                } footer: {
                    Text("Offers open when .kachat names launch.")
                }
            }
            .navigationTitle("Make an Offer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Shared pieces

private struct KachatRefreshable: ViewModifier {
    let enabled: Bool
    let action: () async -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.refreshable { await action() }
        } else {
            content
        }
    }
}

private struct KachatSectionHeader: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline)
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 16)
    }
}

private struct KachatCardBackground: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color(.secondarySystemGroupedBackground))
    }
}

private struct KachatComingSoonPill: View {
    var body: some View {
        Text("Coming soon")
            .font(.caption.weight(.bold))
            .foregroundColor(.accentColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
    }
}

// MARK: - An address's .kachat names

/// The Domains tab of an address screen (the chatting address, a spending address, a KasSigner
/// address): the .kachat names that address holds (the only name service since 2026-11-23).
struct AddressDomainsTab: View {
    let address: String

    var body: some View {
        KachatAddressDomainsList(address: address)
    }
}

struct KachatAddressDomainsList: View {
    /// The address whose names to show. On testnet (live registry) the list is that address's
    /// own .kachat names; nil, or mainnet, shows the "coming" note.
    var address: String? = nil

    var body: some View {
        if let address, KachatNamesService.isEnabled {
            KachatAddressLiveNamesList(address: address)
        } else {
            comingNote
        }
    }

    private var comingNote: some View {
        List {
            VStack(spacing: 10) {
                Image(systemName: "at")
                            .font(.system(size: 34, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                Text("No usernames on this address")
                    .font(.headline)
                Text("Names this address claims or buys show here once .kachat names launch.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
            .listRowBackground(Color.clear)
        }
        .listStyle(.insetGrouped)
    }
}

/// One address's .kachat names on testnet - Manage Addresses (spending), the chatting address and
/// KasSigner each show their own address's names in its .kachat tab. Same cards and detail screen
/// as Your Domains > .kachat. Names on an address this wallet can't sign for (a KasSigner address)
/// open read-only: their actions need that address's key.
struct KachatAddressLiveNamesList: View {
    let address: String
    @ObservedObject private var registry = KachatNamesRegistry.shared
    @ObservedObject private var service = KachatNamesService.shared
    @State private var names: [KachatNames.NameInfo] = []
    @State private var loaded = false
    @State private var loadFailed = false

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 16) {
                if !loaded {
                    ProgressView().padding(.vertical, 24)
                } else if loadFailed {
                    Text("Couldn't load this address's usernames. Pull down to try again.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.vertical, 40)
                } else if service.registryUpgrading || names.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "at")
                            .font(.system(size: 34, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                        Text("No usernames on this address")
                            .font(.headline)
                        Text("Usernames this address owns show here.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                } else {
                    ForEach(names) { n in
                        NavigationLink {
                            KachatListingDetailView(info: n)
                        } label: {
                            DomainNameCardView(title: n.display, badge: KachatLiveDomainsTab.badge(for: n, graceMs: registry.graceMs),
                                               badgeIsWarning: n.status(graceMs: registry.graceMs) == .grace)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding()
        }
        .refreshable { await registry.refresh() }
        .task(id: "\(address)|\(registry.revision)") { await load() }
    }

    private func load() async {
        guard let key = KachatNamesRegistry.keyOf(address) else { loaded = true; return }
        if registry.refreshedAt == nil { await registry.refresh() }
        // an expired name past grace isn't theirs any more: it's available to anyone
        // a failed read keeps what's on screen: it isn't "holds no names"
        do {
            names = try await registry.heldNames(owner: key)
            loadFailed = false
        } catch {
            loadFailed = names.isEmpty
        }
        loaded = true
    }
}

/// The .kachat screen's search, first under the logo: type a name, and whether it's free (Claim)
/// or taken (it opens).
private struct KachatNameSearchCard: View {
    @ObservedObject var live: KachatHubModel
    let onClaim: (KachatClaimTarget) -> Void
    @State private var searchText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.body.weight(.semibold))
                    .foregroundColor(.accentColor)
                TextField("Type the name you want", text: $searchText)
                    .font(.title3)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done) // it searches as you type: the key only closes the keyboard
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Clear"))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.accentColor.opacity(0.6), lineWidth: 1.2))

            let typed = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if typed.isEmpty {
                EmptyView()
            } else if live.isLive {
                KachatLiveSearchResult(model: live, typed: typed) { onClaim($0) }
            } else {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: KachatNameLabel.display(typed))
                            .font(.headline)
                            .lineLimit(1)
                        // still connecting isn't "not open" (audit 2026-12-29 M2)
                        Group {
                            if KachatLive.isEnabled, live.ready == nil {
                                Text("Checking…")
                            } else if KachatLive.isEnabled, !live.upgrading, let error = live.setupError {
                                Text(verbatim: error)
                            } else {
                                Text("Registration isn't open yet.")
                            }
                        }
                        .font(.caption)
                        .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("Claim") {}
                        .buttonStyle(.borderedProminent)
                        .disabled(true)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
            }
        }
        .padding(.horizontal, 16)
    }
}
