import SwiftUI

// Kaspa Hub, back since 2026-11-20 (KaChat is the all-in-one app again). The dock is fixed
// (owner, 2026-12-03: Kaspa Hub, Wallet, Chats, Posts, Profile); every other tab is a section of the
// Hub's menu, and opens there.

/// What the dock holds and the order of Kaspa Hub's grid, on this device.
@MainActor
final class DockLayout: ObservableObject {
    static let shared = DockLayout()

    private static let dockKey = "kachat_dock_tabs_v2"
    private static let hubKey = "kachat_hub_tabs_v2"

    /// The dock, in order: always Kaspa Hub, at most `AppTab.maxDockItems`.
    @Published private(set) var dock: [AppTab]
    /// Kaspa Hub's grid, in order: every other tab.
    @Published private(set) var hub: [AppTab]
    /// Sections switched off in Settings > Appearance > Kaspa Hub (owner, 2026-11-28): left out
    /// of the menu. Never Posts: it can't be turned off (owner, 2026-12-03).
    @Published private(set) var hidden: Set<AppTab>

    /// The hidden sections, comma-separated raw values (a string, so `@AppStorage` can watch it).
    nonisolated static let hiddenKey = "kachat_hub_hidden_sections"
    /// The menu's order as set in Settings > Appearance > Kaspa Hub (owner, 2026-11-28).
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

    /// The sections the menu lists. One: a Kaspa Hub tap opens it, no menu. None: no Kaspa Hub.
    var visibleHub: [AppTab] { hub.filter { !hidden.contains($0) } }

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

    /// Settings > Appearance > Kaspa Hub's Save: the menu's new order.
    func setHubOrder(_ order: [AppTab]) {
        guard order != hub, Set(order) == Set(hub) else { return }
        hub = order
        UserDefaults.standard.set(order.map(\.rawValue), forKey: Self.orderKey)
    }

    /// Every section switched off: Kaspa Hub leaves the dock.
    private static func dock(_ dock: [AppTab], hub: [AppTab], hidden: Set<AppTab>) -> [AppTab] {
        dock.filter { $0 != .hub || hub.contains { !hidden.contains($0) } }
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
    /// other tabs, Kaspa Hub's first tap is the menu again.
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
        HubMenuState.shared.isPresented = false
        openSection = nil
        leftAt = nil
        forgetCount &+= 1
    }

    /// The section was left more than `rememberFor` ago.
    var isStale: Bool {
        guard openSection != nil, let leftAt else { return false }
        return Date().timeIntervalSince(leftAt) > Self.rememberFor
    }

    /// Forgets a stale section: Kaspa Hub reverts to nothing, and its next tap opens the menu.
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
        case .addressBook:
            AddressBookView()
        case .wallet:
            WalletView()
        case .profile:
            // your KaPosts profile (owner's call, 2026-11-21): posts, replies, followers, with Edit
            // Profile, Share Profile and Log Out under the header
            KaPostsView(rootMode: .myProfile)
                .environmentObject(PublicChatService.shared)
        case .settings:
            SettingsView()
        case .hub:
            KaspaHubView()
        case .portfolio:
            PortfolioView()
        case .coldStorage:
            NavigationStack { ColdStorageListView() }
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
            InAppBrowserScreen(url: URL(string: "https://kasshi.io")!, powersDown: false, signInFirst: true) {
                if let onClose { onClose() } else { HubRouter.shared.close() }
            }
            .toolbar(.hidden, for: .tabBar)
        case .covenants:
            NavigationStack { MoneyRulesView() }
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
    /// Covenants too (audit 2026-12-07-2 L13): a gift's QR right after sending, or a send in its steps, would go with
    /// it when a banner switched tabs; its screens read only while they show (`hubSectionHidden`).
    private static let keptAlive: Set<AppTab> = [
        .games, .kachatNames, .explorer, .covenants,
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
            // Kaspa Hub is its own page again (owner, 2026-12-10): a card per section, as Wallet's squares look. Held,
            // Kaspa Hub on the dock still brings up the menu to slide into (`KaspaHubMenu`).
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
                .foregroundColor(.white)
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

// MARK: - Kaspa Hub as a menu (owner, 2026-11-26)

/// Kaspa Hub's menu (owner, 2026-11-26: "like when you click the + in iMessage"): a glass panel
/// that rises from the dock's left side, about as wide as the first three dock icons and at most
/// half the screen tall, with every section in a scrollable list. A tap anywhere else closes it;
/// a section picked opens as a Hub section, the dock in view with Kaspa Hub lit.
/// Whether Kaspa Hub's menu is up. Its own object, observed only by the menu: as `MainTabView`
/// state, every open and close re-ran the whole dock (every tab item and icon) inside the spring,
/// and the dock's glass could twitch (smoothness audit T2).
@MainActor
final class HubMenuState: ObservableObject {
    static let shared = HubMenuState()
    @Published var isPresented = false {
        didSet { if !isPresented, highlighted != nil { highlighted = nil } }
    }
    /// The section under a finger holding Kaspa Hub and sliding (owner, 2026-12-02).
    @Published private(set) var highlighted: AppTab?
    /// The section that finger was let go on: the menu opens it and clears this.
    @Published var released: AppTab?
    /// The panel's place in the window, and each row's in the panel, for that finger.
    var panelFrame: CGRect = .zero
    var rowFrames: [AppTab: CGRect] = [:]

    func slide(to point: CGPoint?) {
        let under = point.flatMap { section(at: $0) }
        guard under != highlighted else { return }
        if under != nil { Haptics.selection() }
        highlighted = under
    }

    /// Let go on a section: opened. Away from them all the menu closes; on Kaspa Hub it stays, to be tapped.
    func release(at point: CGPoint, movedAway: Bool) {
        let picked = section(at: point)
        highlighted = nil
        if let picked {
            released = picked
        } else if movedAway {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { isPresented = false }
        }
    }

    private func section(at point: CGPoint) -> AppTab? {
        guard isPresented, panelFrame.insetBy(dx: -24, dy: 0).contains(point) else { return nil }
        let y = point.y - panelFrame.minY
        return rowFrames.first { y >= $0.value.minY - 1 && y <= $0.value.maxY + 1 }?.key
    }
}

private struct HubMenuRowFrames: PreferenceKey {
    static let defaultValue: [AppTab: CGRect] = [:]
    static func reduce(value: inout [AppTab: CGRect], nextValue: () -> [AppTab: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

struct KaspaHubMenu: View {
    @ObservedObject private var menu = HubMenuState.shared
    let onPick: (AppTab) -> Void
    @ObservedObject private var layout = DockLayout.shared

    /// From the bottom of the safe area to just above the dock.
    private static let dockClearance: CGFloat = 72

    var body: some View {
        // Always in the tree, shown by scale and opacity, not inserted with a transition: a
        // view coming in with a transition took no taps until its spring settled, so a section
        // picked while the menu was still rising was lost (release audit T2). Hit testing
        // follows `isPresented` at once.
        let shown = menu.isPresented
        GeometryReader { geo in
            ZStack(alignment: .bottomLeading) {
                // a tap outside, the dock included, closes it
                // `contentShape`: while it fades in the colour is almost clear and took no taps, so
                // a tap in the first moments went through to the screen beneath (it opened a chat).
                Color.black.opacity(shown ? 0.35 : 0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { close() }
                    .allowsHitTesting(shown)
                panel(maxHeight: geo.size.height * 0.5)
                    .frame(width: min(geo.size.width * 0.64, 300))
                    .padding(.leading, 16)
                    .padding(.bottom, Self.dockClearance)
                    .scaleEffect(shown ? 1 : 0.4, anchor: .bottomLeading)
                    .opacity(shown ? 1 : 0)
                    .allowsHitTesting(shown)
                    .accessibilityHidden(!shown)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            // where the panel rests when open, for a finger sliding from the dock
            .onAppear { notePanel(geo) }
            .onChange(of: geo.frame(in: .global)) { _ in notePanel(geo) }
            .onChange(of: menuContentHeight) { _ in notePanel(geo) }
            .onChange(of: menu.isPresented) { _ in notePanel(geo) }
        }
        .onChange(of: menu.released) { tab in
            guard let tab else { return }
            menu.released = nil
            pick(tab)
        }
    }

    private func notePanel(_ geo: GeometryProxy) {
        let area = geo.frame(in: .global)
        let height = panelHeight(max: geo.size.height * 0.5)
        menu.panelFrame = CGRect(x: area.minX + 16, y: area.maxY - Self.dockClearance - height,
                                 width: min(geo.size.width * 0.64, 300), height: height)
    }

    /// Its rows' measured height (larger text and 6+ rows were cut by the old 48 pt estimate; audit
    /// 2026-11-29), at most half the screen, scrolling past that.
    private func panelHeight(max limit: CGFloat) -> CGFloat {
        min(menuContentHeight > 0 ? menuContentHeight : CGFloat(layout.visibleHub.count) * 50 + 16, limit)
    }

    private func pick(_ tab: AppTab) {
        Haptics.impact(.light)
        // A quick fade, and the section opens once it's gone: building a section
        // (Posts, the Explorer, a web view) during the close stalled it.
        if #available(iOS 17.0, *) {
            withAnimation(.easeOut(duration: 0.15), completionCriteria: .logicallyComplete) {
                menu.isPresented = false
            } completion: {
                onPick(tab)
            }
        } else {
            withAnimation(.easeOut(duration: 0.15)) { menu.isPresented = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { onPick(tab) }
        }
    }

    private func close() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { menu.isPresented = false }
    }

    /// The sections switched on, in the order set in Settings > Appearance > Kaspa Hub
    /// (owner, 2026-11-28; alphabetical until reordered, `DockLayout.ordered`).
    private var alphabeticalTabs: [AppTab] {
        layout.visibleHub
    }

    /// The rows' measured height (`HubMenuHeightKey`).
    @State private var menuContentHeight: CGFloat = 0

    private func panel(maxHeight: CGFloat) -> some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(spacing: 2) {
                ForEach(alphabeticalTabs) { tab in
                    Button {
                        pick(tab)
                    } label: {
                        HStack(spacing: 12) {
                            AppTabIcon(tab: tab, size: 18)
                                .frame(width: 34, height: 34)
                                .background(Circle().fill(Color.accentColor.opacity(0.18)))
                            Text(LocalizedStringKey(tab.label))
                                .font(.body.weight(.medium))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if let label = AppTabBadge.dockLabel(for: tab) {
                                Text(verbatim: label)
                                    .font(.scaled(size: 11, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, label.isEmpty ? 0 : 5)
                                    .frame(minWidth: label.isEmpty ? 10 : 18, minHeight: label.isEmpty ? 10 : 18)
                                    .background(Capsule().fill(Color.red))
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(Color.accentColor.opacity(menu.highlighted == tab ? 0.22 : 0))
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(GeometryReader { row in
                        Color.clear.preference(key: HubMenuRowFrames.self, value: [tab: row.frame(in: .named("hubMenuPanel"))])
                    })
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
            .background(GeometryReader { geo in
                Color.clear.preference(key: HubMenuHeightKey.self, value: geo.size.height)
            })
        }
        .onPreferenceChange(HubMenuHeightKey.self) { height in
            if height > 0, abs(height - menuContentHeight) > 0.5 { menuContentHeight = height }
        }
        // kept between opens now, so each open starts at the top, as a new list did
        .onChange(of: menu.isPresented) { presented in
            if presented, let first = alphabeticalTabs.first { proxy.scrollTo(first.id, anchor: .top) }
        }
        }
        .frame(height: panelHeight(max: maxHeight))
        .coordinateSpace(name: "hubMenuPanel")
        .onPreferenceChange(HubMenuRowFrames.self) { menu.rowFrames = $0 }
        .background(menuGlass)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: Color.black.opacity(0.25), radius: 18, x: 0, y: 8)
    }

    /// The action buttons' panel (`FloatingActionPanel`), not the system's glass (owner, 2026-12-02).
    private var menuGlass: some View {
        RoundedRectangle(cornerRadius: 24, style: .continuous)
            .fill(.regularMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
            )
    }
}


/// Settings > Appearance > Kaspa Hub (owner, 2026-11-28): a switch per section, in the menu's
/// order. Off, it leaves the menu; one left on, Kaspa Hub opens it with no menu; none, Kaspa Hub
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

    var body: some View {
        Form {
            Section {
                ForEach(sections) { tab in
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
                    var order = sections
                    order.move(fromOffsets: from, toOffset: to)
                    draftOrder = order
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

/// The Kaspa Hub menu's rows, measured, so the panel is exactly as tall as them.
private struct HubMenuHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - The Hub page

/// Kaspa Hub's own page (owner, 2026-12-10): every section switched on, in the order set in Settings > Appearance >
/// Kaspa Hub, each a card in Wallet's square style (`HubSquare`). A tap opens the section; Kaspa Hub tapped again comes
/// back here. The slider at the top right is that Settings page.
struct KaspaHubHomePage: View {
    @ObservedObject private var layout = DockLayout.shared
    @State private var showSettings = false

    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                PinnedListHeader(title: "Kaspa Hub")
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(layout.visibleHub) { tab in
                            Button {
                                Haptics.impact(.light)
                                HubRouter.shared.open(tab)
                            } label: {
                                HubSquare(tab: tab)
                            }
                            .buttonStyle(WalletSquarePressStyle())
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
        }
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
                if let label = AppTabBadge.dockLabel(for: tab) {
                    Text(verbatim: label)
                        .font(.scaled(size: 11, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, label.isEmpty ? 0 : 5)
                        .frame(minWidth: label.isEmpty ? 10 : 18, minHeight: label.isEmpty ? 10 : 18)
                        .background(Capsule().fill(Color.red))
                } else {
                    Image(systemName: "arrow.up.right")
                        .font(.caption.weight(.bold))
                        .foregroundColor(tint.opacity(0.85))
                        .accessibilityHidden(true)
                }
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

