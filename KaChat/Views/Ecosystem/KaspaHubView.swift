import SwiftUI

// Kaspa Hub, back since 2026-11-20 (KaChat is the all-in-one app again). The dock is fixed
// (owner, 2026-12-03: Kaspa Hub, Wallet, Chats, Posts, Profile); every other tab is a section on the
// Hub's page (`KaspaHubHomePage`, owner 2026-12-10), and opens there (audit 2026-12-10-5 L7).

/// What the dock holds and the order of Kaspa Hub's page, on this device.
@MainActor
final class DockLayout: ObservableObject {
    static let shared = DockLayout()

    private static let dockKey = "kachat_dock_tabs_v2"
    private static let hubKey = "kachat_hub_tabs_v2"

    /// The dock, in order: always Kaspa Hub, at most `AppTab.maxDockItems`.
    @Published private(set) var dock: [AppTab]
    /// Kaspa Hub's page, in order: every other tab.
    @Published private(set) var hub: [AppTab]
    /// Sections switched off in Settings > Appearance > Kaspa Hub (owner, 2026-11-28): left off
    /// the Hub's page and the hold menu. Never Posts: it can't be turned off (owner, 2026-12-03).
    @Published private(set) var hidden: Set<AppTab>

    /// The hidden sections, comma-separated raw values (a string, so `@AppStorage` can watch it).
    nonisolated static let hiddenKey = "kachat_hub_hidden_sections"
    /// The page's order as set in Settings > Appearance > Kaspa Hub (owner, 2026-11-28).
    /// Absent until someone reorders: alphabetical by the name shown, as before.
    private static let orderKey = "kachat_hub_order_v1"
    /// Every section this phone has had, so one an update adds is known as new.
    private static let knownKey = "kachat_hub_known_sections_v1"

    /// Whether a section is switched off, from anywhere (the push code, the poller).
    nonisolated static func isHidden(_ tab: AppTab) -> Bool {
        hiddenSet(from: UserDefaults.standard.string(forKey: hiddenKey) ?? "").contains(tab)
    }

    /// Posts is left out: it was switched off here before 2026-12-03, and is on for everyone since.
    nonisolated static func hiddenSet(from raw: String) -> Set<AppTab> {
        Set(raw.split(separator: ",").compactMap { AppTab(rawValue: String($0)) }).subtracting([.kaposts])
    }

    /// The sections the Hub's page shows. One: a Kaspa Hub tap opens it, no page. None: no Kaspa Hub.
    var visibleHub: [AppTab] {
        // Trestly's site only where Trestly may operate (App Review 3.1.5(iii), owner 2026-12-17)
        hub.filter { !hidden.contains($0) && Self.isOffered($0) }
    }

    /// Trestly's site only in some countries: elsewhere it isn't in Settings' list either, and alone it's no reason for a
    /// Kaspa Hub on the dock, which opened empty (audit 2026-12-29).
    static func isOffered(_ tab: AppTab) -> Bool {
        tab != .trestly || ExchangeAvailability.allows(.trestlySite)
    }

    private init() {
        // The dock is always `AppTab.defaultDock` (Customize Dock was removed on 2026-11-23); an
        // arrangement saved before keeps only its Hub order.
        let storedHub = (UserDefaults.standard.stringArray(forKey: Self.hubKey) ?? []).compactMap(AppTab.init(rawValue:))
        var hidden = Self.hiddenSet(from: UserDefaults.standard.string(forKey: Self.hiddenKey) ?? "")
        let (dock, normalizedHub) = Self.normalized(dock: AppTab.defaultDock, hub: storedHub)
        let hub = Self.ordered(normalizedHub)
        // A section new in an update lands in the Hub, except for someone who switched all but one section off: their
        // dock stays as they set it, and the new one waits, off, in Settings > Appearance > Kaspa Hub (audit 2026-12-07-2
        // L15). Someone who had every section off gets the new one on, and Kaspa Hub back on the dock with it: what's
        // saved can't tell them from someone who left only Covenants on in the build before (audit 2026-12-07-4 L19,
        // kept by the owner, 2026-12-08). Before the list of sections seen was kept, Covenants (2026-12-07) is the new one.
        let known = UserDefaults.standard.stringArray(forKey: Self.knownKey).map { Set($0.compactMap(AppTab.init(rawValue:))) }
            ?? Set(hub).subtracting([.covenants])
        let arrived = Set(hub).subtracting(known)
        // never down to no section at all: someone who left only the new one on (it was there a build early) keeps it,
        // and Kaspa Hub stays on the dock (audit 2026-12-07-3 L18)
        if !arrived.isEmpty, !hidden.isEmpty, hub.filter({ known.contains($0) && !hidden.contains($0) }).count <= 1,
           hub.contains(where: { !hidden.contains($0) && !arrived.contains($0) }) {
            hidden.formUnion(arrived)
            UserDefaults.standard.set(hidden.map(\.rawValue).sorted().joined(separator: ","), forKey: Self.hiddenKey)
        }
        if arrived.count > 0 || UserDefaults.standard.stringArray(forKey: Self.knownKey) == nil {
            UserDefaults.standard.set(hub.map(\.rawValue), forKey: Self.knownKey)
        }
        self.hidden = hidden
        self.hub = hub
        self.dock = Self.dock(dock, hub: hub, hidden: hidden)
        UserDefaults.standard.removeObject(forKey: Self.dockKey)
    }

    /// The sections in the saved order (any not in it at the end, alphabetically), or alphabetical
    /// when none is saved.
    private static func ordered(_ hub: [AppTab]) -> [AppTab] {
        let alphabetical = hub.sorted {
            AppLocalization.string($0.label).localizedStandardCompare(AppLocalization.string($1.label)) == .orderedAscending
        }
        guard let saved = UserDefaults.standard.stringArray(forKey: orderKey) else { return alphabetical }
        let inOrder = saved.compactMap(AppTab.init(rawValue:)).filter { hub.contains($0) }
        return inOrder + alphabetical.filter { !inOrder.contains($0) }
    }

    /// Settings > Appearance > Kaspa Hub's Save: the page's new order.
    func setHubOrder(_ order: [AppTab]) {
        guard order != hub, Set(order) == Set(hub) else { return }
        hub = order
        UserDefaults.standard.set(order.map(\.rawValue), forKey: Self.orderKey)
    }

    /// Every section switched off: Kaspa Hub leaves the dock.
    /// A wallet-only account has its own three (owner, 2026-12-16).
    private static func dock(_ dock: [AppTab], hub: [AppTab], hidden: Set<AppTab>) -> [AppTab] {
        if WalletOnly.isOn { return AppTab.walletOnlyDock }
        return dock.filter { $0 != .hub || hub.contains { !hidden.contains($0) && isOffered($0) } }
    }

    /// Another kind of account signed in, or the App Store's country is known or changed: its dock.
    func accountKindChanged() {
        let newDock = Self.dock(AppTab.defaultDock, hub: hub, hidden: hidden)
        if newDock != dock { dock = newDock }
    }

    /// Settings > Appearance > Kaspa Hub's Save: every section's switch at once, so the dock
    /// changes only then (owner, 2026-11-28).
    func setHidden(_ updated: Set<AppTab>) {
        guard updated != hidden else { return }
        hidden = updated
        UserDefaults.standard.set(updated.map(\.rawValue).sorted().joined(separator: ","), forKey: Self.hiddenKey)
        let newDock = Self.dock(AppTab.defaultDock, hub: hub, hidden: updated)
        if newDock != dock { dock = newDock }
    }

    /// A stored arrangement made whole: Kaspa Hub in the dock, no tab twice, at most five in the
    /// dock, and every tab not in the dock in the Hub (a feature added in an update lands at the
    /// end of the Hub).
    private static func normalized(dock: [AppTab], hub: [AppTab]) -> ([AppTab], [AppTab]) {
        var seen = Set<AppTab>()
        var newDock = dock.filter { seen.insert($0).inserted }
        // A pinned tab missing from an older arrangement goes back where the default dock has it
        // (Profile before Settings), not onto the end.
        for pinned in AppTab.pinnedToDock where !newDock.contains(pinned) {
            newDock.insert(pinned, at: min(AppTab.defaultDock.firstIndex(of: pinned) ?? newDock.count, newDock.count))
        }
        while newDock.count > AppTab.maxDockItems,
              let drop = newDock.lastIndex(where: { !AppTab.pinnedToDock.contains($0) }) {
            newDock.remove(at: drop)
        }
        let inDock = Set(newDock)
        let elsewhere = inDock.union(AppTab.insideTabs.keys)
        var newHub = hub.filter { !elsewhere.contains($0) && seen.insert($0).inserted }
        for tab in AppTab.allCases where !elsewhere.contains(tab) && !newHub.contains(tab) { newHub.append(tab) }
        return (newDock, newHub)
    }
}

/// Which Hub section is open. Shared, so a notification tap for a feature that lives in the Hub
/// can open it there. Tapping the Kaspa Hub tab again goes back to the grid.
@MainActor
final class HubRouter: ObservableObject {
    static let shared = HubRouter()
    @Published private(set) var openSection: AppTab?
    /// Bumped when the remembered section is forgotten for being left too long: the Hub drops
    /// its kept-alive sections too, so the next one picked starts fresh.
    @Published private(set) var forgetCount = 0
    /// When you left the Hub's tab for another (nil while you're on it).
    private var leftAt: Date?
    /// How long Kaspa Hub remembers the section you left (owner, 2026-11-27): after a minute on
    /// other tabs, Kaspa Hub's first tap shows the Hub's page again (audit 2026-12-10-5 L7).
    static let rememberFor: TimeInterval = 60
    private init() {}

    func open(_ tab: AppTab) {
        guard tab != .hub else { return }
        openSection = tab
        // Opened while another tab shows (a link, a push): its clock starts now, so it can still be
        // forgotten; going to the Hub clears it (audit 2026-11-27 L15).
        leftAt = hubOnScreen ? nil : Date()
    }

    func close() {
        guard openSection != nil else { return }
        openSection = nil
    }

    /// The Hub's tab was left for another; `entered` when it's back on screen.
    func noteLeft() { if openSection != nil, leftAt == nil { leftAt = Date() } }
    func noteEntered() { leftAt = nil }

    /// The Kaspa Hub tab is the one showing. Sections not kept alive are drawn only then.
    @Published private(set) var hubOnScreen = false
    func setHubOnScreen(_ shown: Bool) { if hubOnScreen != shown { hubOnScreen = shown } }

    /// A sign-out: nothing of the last account's Hub is kept (audit 2026-11-27 L15).
    func reset() {
        openSection = nil
        leftAt = nil
        forgetCount &+= 1
    }

    /// The section was left more than `rememberFor` ago.
    var isStale: Bool {
        guard openSection != nil, let leftAt else { return false }
        return Date().timeIntervalSince(leftAt) > Self.rememberFor
    }

    /// Forgets a stale section: Kaspa Hub reverts to nothing, and its next tap shows the Hub's page.
    @discardableResult
    func forgetIfStale() -> Bool {
        guard isStale else { return false }
        openSection = nil
        leftAt = nil
        forgetCount &+= 1
        return true
    }
}

/// A tab's screen, the same whether it sits in the dock or opens from Kaspa Hub.
struct AppTabContent: View {
    let tab: AppTab
    /// Closes the section where it isn't a Hub section: the full-screen cover shown while Kaspa
    /// Hub is off the dock (`MainTabView.sectionWithoutHub`). Kasshi's own X calls it; with none,
    /// the X closes the Hub section (audit 2026-12-01-2 L34: in the cover it did nothing).
    var onClose: (() -> Void)? = nil

    var body: some View {
        switch tab {
        case .chats:
            // Bare ChatListView, no wrappers - a permanent compositing wrapper on the app's main
            // screen was the 4.0 "lag everywhere" regression.
            // Public rooms sit in this list (since 2026-11-21); their service is given here rather
            // than observed at the app's root.
            ChatListView()
                .environmentObject(PublicChatService.shared)
        case .wallet:
            WalletView()
        case .profile:
            // your KaPosts profile (owner's call, 2026-11-21): posts, replies, followers, with Edit
            // Profile, Share Profile and Log Out under the header
            KaPostsView(rootMode: .myProfile)
                .environmentObject(PublicChatService.shared)
        case .hub:
            KaspaHubView()
        case .settings:
            // on a wallet-only account's dock; behind Profile's gear otherwise
            SettingsView()
        case .addressBook:
            // on a wallet-only account's dock; inside Chats otherwise
            AddressBookView()
        case .notifications:
            // the same: Profile's bell otherwise
            AllNotificationsView(inDock: true)
        case .portfolio, .coldStorage, .covenants:
            // inside a dock tab (`AppTab.insideTabs`): `show` sends them home, and they're neither in the dock nor in
            // Kaspa Hub, so they never come here (audit 2026-12-10-2 L16)
            EmptyView()
        case .kachatNames:
            KachatMarketView()
        // Given the rooms' service here rather than observed at the app's root, which would
        // re-render every tab for each room message.
        case .kaposts:
            KaPostsPageView()
                .environmentObject(PublicChatService.shared)
        // Chess (from KaPlay): the arena's moves go through the rooms' service, given here too.
        case .games:
            GamesView()
                .environmentObject(PublicChatService.shared)
        case .explorer:
            ExplorerView()
        case .kasshi:
            // kasshi.io in the in-app browser, its X back to the grid. Just the site: no dock
            // (owner, 2026-11-26). The node and chats keep running (`powersDown: false`) so a
            // payment Kasshi asks for goes straight out and chats are current on the way back.
            // It asks first which address signs you in (owner, 2026-11-27), then Kasshi's own
            // connect and sign-in go through with no more sheets (`signInFirst`).
            // A Kasshi link tapped in K opens it on that page (`KasshiRoute`, owner 2026-12-10).
            KasshiSection(onClose: onClose)
                .toolbar(.hidden, for: .tabBar)
        case .trestly:
            TrestlySection()
        case .apps:
            NavigationStack {
                // ProfileAppsView sets its own title; only the shared header items are added.
                ProfileAppsView()
                    .toolbar {
                        ToolbarItem(placement: .principal) {
                            BalanceToolbarLabel()
                        }
                    }
            }
        }
    }
}

/// Trestly's own website (owner, 2026-12-17): K offers no exchange of its own any more (App Review 3.1.5(iii)), only
/// this. One of your addresses is connected to the site (`TrestlyConnectSheet`), and every trade it asks for is
/// approved in K first (`TrestlyApprovalSheet`).
private struct TrestlySection: View {
    @State private var connecting = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Spacer()
                Image(systemName: AppTab.trestly.icon)
                    .font(.system(size: 54, weight: .regular))
                    .foregroundColor(.accentColor)
                Text(verbatim: "Trestly")
                    .font(.title2.weight(.bold))
                Text("Trestly's own website, for kUSDT on Kaspa. Pick which of your addresses to connect: the site sees only that one, and K asks you before anything is sent from it.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 28)
                Spacer()
                Button {
                    Haptics.impact(.light)
                    connecting = true
                } label: {
                    Text("Open Trestly")
                        .font(.headline)
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 56)
                        .background(Capsule().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .toolbar {
                ToolbarItem(placement: .principal) { BalanceToolbarLabel() }
            }
            .navigationBarTitleDisplayMode(.inline)
        }
        .sheet(isPresented: $connecting) { TrestlyConnectSheet(token: .kusdt) }
        .closesOnRoute { connecting = false }
    }
}

/// Kasshi in K's browser: its home page, or the page a Kasshi link tapped in K asked for (`KasshiRoute`, owner
/// 2026-12-10). A link while it's open loads there, signed in as it is; another of Kasshi's hosts opens it fresh.
private struct KasshiSection: View {
    /// The no-Hub cover's close (`MainTabView.sectionWithoutHub`); nil in Kaspa Hub.
    let onClose: (() -> Void)?
    @State private var url: URL
    /// Opened from a link: its X goes back to the tab the link was tapped on, not Kaspa Hub's page.
    @State private var fromLink: Bool
    /// Bumped for a link to another of Kasshi's hosts: the browser keeps to the host it opened on.
    @State private var generation = 0
    /// The page the browser opened on (its coordinator's site): a link loads in place only on that site (audit
    /// 2026-12-10-7 Links: it was checked against the last link).
    @State private var startURL: URL
    /// Bumped for every link loaded in place, so the same link tapped again loads again.
    @State private var loadTick = 0

    init(onClose: (() -> Void)?) {
        self.onClose = onClose
        let waiting = KasshiRoute.peek()
        _url = State(initialValue: waiting ?? KasshiRoute.home)
        _startURL = State(initialValue: waiting ?? KasshiRoute.home)
        _fromLink = State(initialValue: waiting != nil)
    }

    var body: some View {
        // K's own sign-in first only on kasshi.io itself: another subdomain's own connect raises the usual Connect sheet
        // (audit 2026-12-10-7 Links)
        InAppBrowserScreen(url: url, powersDown: false,
                           signInFirst: KaChatSiteWallet.signInHosts.contains(startURL.host?.lowercased() ?? ""),
                           loadTick: loadTick) {
            if let onClose {
                onClose()
            } else if fromLink {
                KasshiRoute.closeFromLink()
            } else {
                HubRouter.shared.close()
            }
        }
        .id(generation)
        // taken here, so Kaspa Hub's own card later opens the home page
        .onAppear { _ = KasshiRoute.take() }
        .onReceive(NotificationCenter.default.publisher(for: .openKasshiLink)) { _ in
            guard let next = KasshiRoute.take() else { return }
            fromLink = true
            if KasshiRoute.sameSite(startURL, next) {
                loadTick &+= 1
            } else {
                generation &+= 1
                startURL = next
            }
            url = next
        }
    }
}

/// The Kaspa Hub tab: a grid of everything that isn't in the dock, and the section picked from it.
struct KaspaHubView: View {
    @ObservedObject private var layout = DockLayout.shared
    @ObservedObject private var router = HubRouter.shared

    /// Sections opened since the Hub came up that stay alive (hidden) once left, so coming back
    /// shows them exactly as they were: KaPost's feed, scroll position and pushed screens, as from
    /// a dock slot (audit 2026-11-21 #28). In the order they were first opened.
    @State private var keptSections: [AppTab] = []

    /// The sections kept alive when left. Each was checked for what it does while on screen: the
    /// chess screens watch the arena through `onScreenPresence`, which counts a hidden section as
    /// gone. The others (Chats, Wallet, Contacts, Settings, Kaspa Websites) still close when left:
    /// an open chat or room marks itself read and polls until its onDisappear, which a hidden
    /// section never gets, and a web page would keep playing.
    /// Covenants was kept too until it moved to a Wallet square (2026-12-10); it's no Hub section now (audit 2026-12-10 M4).
    private static let keptAlive: Set<AppTab> = [
        .games, .kachatNames, .explorer,
    ]

    /// The section on screen, if it's still one of the Hub's.
    private var openSection: AppTab? {
        guard let open = router.openSection, layout.hub.contains(open) else { return nil }
        return open
    }

    /// The kept sections to draw. The one being opened is in the list from its first frame,
    /// before `keep` stores it, so its identity (and state) never changes between the two.
    private var aliveSections: [AppTab] {
        guard let open = openSection, Self.keptAlive.contains(open), !keptSections.contains(open) else {
            return keptSections
        }
        return keptSections + [open]
    }

    var body: some View {
        let open = openSection
        ZStack {
            // Kaspa Hub is its own page again (owner, 2026-12-10): a card per section, as Wallet's squares look. The
            // dock's Kaspa Hub has no hold any more (owner, same day).
            if open == nil {
                KaspaHubHomePage()
            }
            // Each section owns the whole screen with its own navigation bar, exactly as it looks
            // from its own dock slot; a hidden one's bar is hidden with it. Not animated: a
            // cross-fade dimmed the bar's balance.
            ForEach(aliveSections) { tab in
                AppTabContent(tab: tab)
                    .hubLayerHidden(tab != open)
                    .environment(\.hubSectionHidden, tab != open)
            }
            // not kept alive: drawn only while the Hub tab shows (audit 2026-11-27 L17)
            if let open, !Self.keptAlive.contains(open), router.hubOnScreen {
                AppTabContent(tab: open)
            }
        }
        .onAppear { keep(router.openSection) }
        .onChange(of: router.openSection) { section in keep(section) }
        // a section moved into the dock meanwhile must not stay open (or kept) here too
        .onChange(of: layout.hub) { hub in
            if let open = router.openSection, !hub.contains(open) { router.close() }
            keptSections.removeAll { !hub.contains($0) }
        }
        // a section switched off in Settings (audit 2026-11-28 M1): closed, and its kept copy goes
        .onChange(of: layout.hidden) { hidden in
            if let open = router.openSection, hidden.contains(open) { router.close() }
            keptSections.removeAll { hidden.contains($0) }
        }
        // Left over a minute: the section was forgotten (`HubRouter.forgetIfStale`), and the
        // kept ones go with it, so nothing comes back as it was left.
        .onChange(of: router.forgetCount) { _ in
            keptSections.removeAll { $0 != router.openSection }
        }
        // Short of memory: the hidden sections go; they load again when next opened.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            keptSections.removeAll { $0 != router.openSection }
        }
    }

    private func keep(_ section: AppTab?) {
        guard let section, Self.keptAlive.contains(section), layout.hub.contains(section),
              !keptSections.contains(section) else { return }
        keptSections.append(section)
    }
}

/// A tab's icon at a size, as the Hub draws it. Kaspa Hub is the Kaspa logo; Usernames is its
/// "@" symbol like every other tab (owner, 2026-11-26: no longer the ".kachat" wordmark).
struct AppTabIcon: View {
    let tab: AppTab
    let size: CGFloat

    var body: some View {
        if tab == .hub {
            Image("KaspaLogo")
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
        } else {
            Image(systemName: tab.icon)
                .font(.scaled(size: size, weight: .medium))
                .foregroundStyle(Color.accentColor)
        }
    }
}

/// Kaspa Hub's dock icon: the Kaspa logo as a tab bar template, so the bar tints it selected or
/// not like the symbols beside it. The tab bar draws a template by its alpha alone, and the logo's
/// white K is opaque, so the K is cut out of the disc (white pixels made clear) or it would be a
/// plain circle. Made once at the dock's 24-point size: the bar ignores SwiftUI frames.
enum KaspaDockIcon {
    static let image: Image? = {
        guard let source = UIImage(named: "KaspaLogo") else { return nil }
        let side: CGFloat = 24
        let scale: CGFloat = 3
        let pixels = Int(side * scale)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                      bytesPerRow: pixels * 4, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let cgSource = source.cgImage else { return nil }
        let fit = min(CGFloat(pixels) / max(source.size.width, 1), CGFloat(pixels) / max(source.size.height, 1))
        let w = source.size.width * fit, h = source.size.height * fit
        context.draw(cgSource, in: CGRect(x: (CGFloat(pixels) - w) / 2, y: (CGFloat(pixels) - h) / 2, width: w, height: h))
        guard let data = context.data else { return nil }
        let buffer = data.bindMemory(to: UInt8.self, capacity: pixels * pixels * 4)
        for i in 0..<(pixels * pixels) {
            let r = buffer[i * 4], g = buffer[i * 4 + 1], b = buffer[i * 4 + 2], a = buffer[i * 4 + 3]
            guard a > 0 else { continue }
            // un-premultiplied lightness of the darkest channel: the teal stays, the white K goes
            let lightest = Double(min(r, g, b)) / Double(a)
            let cut = min(max((lightest - 0.75) / 0.2, 0), 1)
            let keep = 1 - cut
            buffer[i * 4] = UInt8(Double(r) * keep)
            buffer[i * 4 + 1] = UInt8(Double(g) * keep)
            buffer[i * 4 + 2] = UInt8(Double(b) * keep)
            buffer[i * 4 + 3] = UInt8(Double(a) * keep)
        }
        guard let cut = context.makeImage() else { return nil }
        let image = UIImage(cgImage: cut, scale: scale, orientation: .up)
        return Image(uiImage: image.withRenderingMode(.alwaysTemplate))
    }()
}

// MARK: - Sections kept alive in Kaspa Hub

private struct HubSectionHiddenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True inside a Kaspa Hub section that is kept alive but hidden (another section or the grid
    /// is showing). Such a section gets no onDisappear, so anything that should run only while it
    /// shows reads this, usually through `onScreenPresence`.
    var hubSectionHidden: Bool {
        get { self[HubSectionHiddenKey.self] }
        set { self[HubSectionHiddenKey.self] = newValue }
    }
}

extension View {
    /// A Kaspa Hub layer that is kept but not showing: invisible, untouchable and silent to
    /// VoiceOver. Its navigation bar and toolbar are hidden with it.
    fileprivate func hubLayerHidden(_ hidden: Bool) -> some View {
        opacity(hidden ? 0 : 1)
            .allowsHitTesting(!hidden)
            .accessibilityHidden(hidden)
    }

    /// `onAppear` / `onDisappear` that also count a kept-alive, hidden Kaspa Hub section as gone:
    /// `appear` runs when the view is on screen and its section shows, `disappear` when either
    /// stops. Always in pairs, never twice in a row.
    func onScreenPresence(appear: @escaping () -> Void, disappear: @escaping () -> Void) -> some View {
        modifier(OnScreenPresence(appear: appear, disappear: disappear))
    }

    /// A kept Hub section's screen went out of view: another section opened, or a route went to a dock tab. Never a
    /// cover or a push over it, which disappear also reported (audit 2026-12-08 M11, 2026-12-08-2 M4, M5). Close sheets
    /// here, so they don't stay over the screen a route opened.
    func onHubSectionLeft(_ action: @escaping () -> Void) -> some View {
        modifier(OnHubSectionLeft(action: action))
    }
}

private struct OnHubSectionLeft: ViewModifier {
    let action: () -> Void
    @Environment(\.hubSectionHidden) private var hidden
    @State private var away = Away()

    /// Whether the section is still left, read when a send that held the close is over.
    private final class Away {
        var hidden = false
        var offScreen = false
        var waiting: Task<Void, Never>?
        var isAway: Bool { hidden || offScreen }
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: hidden) { now in
                away.hidden = now
                if now { closeWhenFree() }
            }
            .onReceive(HubRouter.shared.$hubOnScreen.removeDuplicates().dropFirst()) { onScreen in
                away.offScreen = !onScreen
                if !onScreen { closeWhenFree() }
            }
    }

    /// Never a sheet that can't be swiped away (a gift, claim or Waiting Period send under way): its sheets close once
    /// it's over, if the section is still left (audit 2026-12-08-6 M7).
    private func closeWhenFree() {
        if TabSheets.canClose { return action() }
        let away = away
        let action = action
        away.waiting?.cancel()
        away.waiting = Task { @MainActor in
            for _ in 0..<2_250 {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if Task.isCancelled || !away.isAway { return }
                if TabSheets.canClose {
                    action()
                    return
                }
            }
        }
    }
}

private struct OnScreenPresence: ViewModifier {
    let appear: () -> Void
    let disappear: () -> Void
    @Environment(\.hubSectionHidden) private var hidden

    /// A box, so the appear / disappear callbacks see each other's writes at once.
    private final class Box {
        var inHierarchy = false
        var active = false
    }
    @State private var state = Box()

    func body(content: Content) -> some View {
        content
            .onAppear {
                state.inHierarchy = true
                update(hidden: hidden)
            }
            .onDisappear {
                state.inHierarchy = false
                update(hidden: hidden)
            }
            .onChange(of: hidden) { newValue in update(hidden: newValue) }
    }

    private func update(hidden: Bool) {
        let shouldBeActive = state.inHierarchy && !hidden
        guard shouldBeActive != state.active else { return }
        state.active = shouldBeActive
        if shouldBeActive { appear() } else { disappear() }
    }
}

extension Notification.Name {
    /// Opens a .kachat name's screen (from a notification or a link; KaPay's).
    static let openKachatName = Notification.Name("openKachatName")
    /// Opens a Kaspa Hub card's section (a `.../hub/<slug>` link); the tab is
    /// `PendingTabRoute.pending`, which also covers a cold start.
    static let openHubSection = Notification.Name("openHubSection")
}

/// A Kaspa Hub card's link (`.../hub/<slug>`) drawn in a KaPost and its composer, in
/// KaPost's own card style (as `KaPostPaymentRequestCard`): the card's icon, "Kaspa Hub", its name
/// and what it holds, and Open, which opens that section in K. Held, it lifts with the app's panel
/// (Copy Link, Open), as a held message (`messageActions`; a half sheet of tiles before). Chats draw
/// the same link as their internal link card (`KaChatInternalLinkCardView`).
struct KaspaHubLinkCard: View {
    let tab: AppTab
    /// False for the composer's preview: drawn the same, but nothing opens or copies, so a tap
    /// there can't leave the post being written (audit 2026-11-25 L1). Not only hit testing:
    /// VoiceOver could still activate a button.
    var interactive: Bool = true

    var body: some View {
        if interactive {
            // A tap opens it; a hold lifts it with its panel (the hold wins over the tap, as on a
            // message's link card).
            card
                .onTapGesture { open() }
                .messageActions(cornerRadius: 16) { holdActions }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(Text("Opens it in K."))
                .accessibilityAction { open() }
                .accessibilityAction(named: Text("Copy Link")) { copyLink() }
        } else {
            card
                .accessibilityElement(children: .combine)
        }
    }

    private func open() {
        Haptics.impact(.light)
        KaChatLinkRouter.open(.hubSection(tab))
    }

    private func copyLink() {
        guard let url = KaChatInternalLink.hubSectionShareURL(for: tab) else { return }
        UIPasteboard.general.string = url.absoluteString
        Haptics.success()
    }

    /// The held card's panel.
    private var holdActions: [MessageAction] {
        [
            MessageAction(title: "Copy Link", subtitle: "A link that opens this card in K.", systemImage: "link") { copyLink() },
            MessageAction(title: "Open", subtitle: "Opens this card.", systemImage: "arrow.up.forward.app") { open() },
        ]
    }

    private var card: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.accentColor.opacity(0.18))
                AppTabIcon(tab: tab, size: 22)
            }
            .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(tab.homeName))
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.accentColor)
                    .textCase(.uppercase)
                Text(LocalizedStringKey(tab.label))
                    .font(.headline)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(LocalizedStringKey(tab.hubBlurb))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 8)
            Text("Open")
                .font(.subheadline.weight(.bold))
                // text on the accent is black: it reads in Light and Dark
                .foregroundColor(.black)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.accentColor))
                .fixedSize()
        }
        .padding(14)
        // the composer's preview has its remove button in the top right corner
        .padding(.trailing, interactive ? 0 : 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.accentColor.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color.accentColor.opacity(0.35), lineWidth: 1)
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// Settings > Appearance > Kaspa Hub (owner, 2026-11-28): a switch per section, in the page's
/// order. Off, it leaves the Hub's page; one left on, Kaspa Hub opens it with no page; none, Kaspa Hub
/// leaves the dock.
struct KaspaHubSettingsView: View {
    @ObservedObject private var layout = DockLayout.shared
    @Environment(\.dismiss) private var dismiss
    /// The switches as edited here: nothing changes (the dock included) until Save (owner,
    /// 2026-11-28); Back leaves without saving.
    @State private var draftHidden: Set<AppTab>?
    /// The order as dragged here, saved with Save too.
    @State private var draftOrder: [AppTab]?

    private var sections: [AppTab] { draftOrder ?? layout.hub }
    private var shownSections: [AppTab] { sections.filter(DockLayout.isOffered) }

    var body: some View {
        Form {
            Section {
                ForEach(shownSections) { tab in
                    HStack(spacing: 12) {
                    // hold and drag to reorder (owner, 2026-11-28)
                    Image(systemName: "line.3.horizontal")
                        .foregroundColor(.secondary)
                        .accessibilityHidden(true)
                    Toggle(isOn: Binding(
                        get: { !(draftHidden ?? layout.hidden).contains(tab) },
                        set: { on in
                            var draft = draftHidden ?? layout.hidden
                            if on { draft.remove(tab) } else { draft.insert(tab) }
                            draftHidden = draft
                        }
                    )) {
                        Label {
                            Text(LocalizedStringKey(tab.label))
                        } icon: {
                            Image(systemName: tab.icon)
                                .foregroundColor(.accentColor)
                        }
                    }
                    }
                }
                .onMove { from, to in
                    var order = shownSections
                    order.move(fromOffsets: from, toOffset: to)
                    // one not offered here keeps a place, at the end: the saved order has every section
                    draftOrder = order + sections.filter { !order.contains($0) }
                }
            } header: {
                Text("Hold and drag to reorder.")
            } footer: {
                Text("With one section on, Kaspa Hub opens it straight away. With none, Kaspa Hub leaves the dock.")
            }
        }
        .navigationTitle("Kaspa Hub")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    save()
                }
                .fontWeight(.semibold)
            }
        }
    }

    private func save() {
        if let draftOrder { layout.setHubOrder(draftOrder) }
        if let draftHidden { layout.setHidden(draftHidden) }
        Haptics.success()
        dismiss()
    }
}

// MARK: - The Hub page

/// Kaspa Hub's own page (owner, 2026-12-10): every section switched on, in the order set in Settings > Appearance >
/// Kaspa Hub, each a card in Wallet's square style (`HubSquare`). A tap opens the section; Kaspa Hub tapped again comes
/// back here. The slider at the top right is that Settings page.
struct KaspaHubHomePage: View {
    @ObservedObject private var layout = DockLayout.shared
    @State private var showSettings = false
    @State private var toastMessage: String?

    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                PinnedListHeader(title: "Kaspa Hub")
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(layout.visibleHub) { tab in
                            // a tap opens it; held, it lifts with Share and Open (owner, 2026-12-10), the link it copies
                            // drawn as this card's own card in chats and posts
                            HubSquare(tab: tab)
                                .onTapGesture { open(tab) }
                                .messageActions(cornerRadius: 22) { holdActions(for: tab) }
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction { open(tab) }
                                .accessibilityAction(named: Text("Share")) { share(tab) }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                }
            }
            .background(Color(UIColor.systemBackground).ignoresSafeArea())
            .navigationTitle("Kaspa Hub")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { BalanceToolbarLabel() }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .accessibilityLabel(Text("Kaspa Hub"))
                }
            }
            .sheet(isPresented: $showSettings) {
                NavigationStack { KaspaHubSettingsView() }
            }
            .closesOnRoute { showSettings = false } // (audit 2026-12-10-2 M6)
            .toast(message: toastMessage)
        }
    }

    private func open(_ tab: AppTab) {
        Haptics.impact(.light)
        HubRouter.shared.open(tab)
    }

    /// The card's link alone, as a bot's Share (owner, 2026-12-10).
    private func share(_ tab: AppTab) {
        guard let url = KaChatInternalLink.hubSectionShareURL(for: tab) else { return }
        UIPasteboard.general.string = url.absoluteString
        Haptics.success()
        toastMessage = AppLocalization.string("Copied to clipboard")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if toastMessage == AppLocalization.string("Copied to clipboard") { toastMessage = nil }
        }
    }

    private func holdActions(for tab: AppTab) -> [MessageAction] {
        [
            MessageAction(title: "Share", subtitle: "A link that opens this card in K.", systemImage: "square.and.arrow.up") { share(tab) },
            MessageAction(title: "Open", subtitle: "Opens this card.", systemImage: "arrow.up.forward.app") { open(tab) },
        ]
    }
}

/// A Hub section's card: Wallet's square (`WalletSquare`), its icon in a glowing circle with the name beside it, what
/// the section holds under them, the icon faint in the corner, K's green wash and edge. Its badge, if any, top right.
struct HubSquare: View {
    let tab: AppTab
    private let tint = Color.accentColor

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 22, style: .continuous) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: tab.icon)
                    .font(.scaled(size: 16, weight: .bold))
                    .foregroundColor(.black)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(LinearGradient(colors: [tint, tint.opacity(0.72)],
                                                             startPoint: .topLeading, endPoint: .bottomTrailing)))
                    .shadow(color: tint.opacity(0.55), radius: 8, x: 0, y: 3)
                // one line, shrinking to fit: two broke "Usernames" as "User-names"
                Text(LocalizedStringKey(tab.label))
                    .font(.headline)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(minHeight: 36, alignment: .leading)
                    .padding(.leading, 4)
                Spacer(minLength: 0)
                // no badge: a Hub section never holds one (audit 2026-12-10-2 L16)
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.bold))
                    .foregroundColor(tint.opacity(0.85))
                    .accessibilityHidden(true)
            }
            Text(LocalizedStringKey(tab.hubBlurb))
                .font(.subheadline)
                .foregroundColor(.secondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 140, maxHeight: .infinity, alignment: .topLeading)
        .background(
            ZStack(alignment: .bottomTrailing) {
                shape.fill(KPalette.cardBase)
                shape.fill(LinearGradient(colors: [tint.opacity(0.30), tint.opacity(0.04)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
                // the icon again, big and faint in the corner
                Image(systemName: tab.icon)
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
        .accessibilityElement(children: .combine)
    }
}

