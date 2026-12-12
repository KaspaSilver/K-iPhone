import SwiftUI
import Combine

/// Which dock tab is selected, shared by the real dock (`MainTabView`, which keeps it in step)
/// and the copy drawn over full-screen KaPosts screens (`KaPostsDockCopy`).
@MainActor
final class KaPostsDockRouter: ObservableObject {
    static let shared = KaPostsDockRouter()
    /// The dock slot showing; Kaspa Hub's open section is `HubRouter.openSection`.
    @Published var selectedTab: AppTab = .chats

    /// Whether KaPosts is on screen.
    private(set) lazy var kaPostsOnScreen: AnyPublisher<Bool, Never> =
        $selectedTab.combineLatest(HubRouter.shared.$openSection)
            .map { tab, section in tab == .kaposts || (tab == .hub && section == .kaposts) }
            .removeDuplicates()
            .eraseToAnyPublisher()

    /// A tab tapped on the dock copy: `MainTabView` puts it on screen, as a tap on the real dock.
    func select(_ tab: AppTab) {
        NotificationCenter.default.post(name: .kaPostsSelectDockTab, object: tab)
    }
}

extension Notification.Name {
    /// A tab tapped on the dock copy (`KaPostsDockRouter.select`); the object is the `AppTab`.
    static let kaPostsSelectDockTab = Notification.Name("kaPostsSelectDockTab")
    /// A tap on the dock copy: every KaPosts full-screen screen closes at once, without the
    /// slide, so the tab underneath is what shows.
    static let kaPostsCloseCovers = Notification.Name("kaPostsCloseCovers")
    /// The KaPosts tab tapped again on a dock: the feed jumps to its top.
    static let kaPostsScrollFeedToTop = Notification.Name("kaPostsScrollFeedToTop")
}

/// The dock, drawn again on top of KaPosts' full-screen screens (threads, profiles, the menu's
/// screens, Post Activity). Those are full-screen covers, which iOS draws over the real dock;
/// this copy keeps the dock in reach on every screen.
///
/// It is not part of the screen: the slide driver (`KaPostsSlideDriverView`) puts it in the
/// cover's presentation container, above the sliding screen, so it stays still while screens
/// slide in and out under it, the way the real dock does. Tapping a tab closes every cover and
/// selects that tab (the one you are on just closes them, like tapping the current tab).
/// Hidden while the keyboard is up.
struct KaPostsDockCopy: View {
    @ObservedObject private var router = KaPostsDockRouter.shared
    @ObservedObject private var layout = DockLayout.shared
    @ObservedObject private var backupStatus = AccountBackupStatus.shared
    @ObservedObject private var notifCenter = KaPostsNotificationCenter.shared
    @ObservedObject private var globalNotifCenter = GlobalNotificationCenter.shared
    /// The Chats and Wallet badges' numbers as last drawn. Their services aren't observed here (they publish far more
    /// than the badges change), so a change to them sets this, which redraws the copy (audit 2026-12-10 L5).
    @State private var counts = BadgeCounts()
    /// Profile was just held: the tap its release would make is skipped.
    @State private var heldProfile = false

    private struct BadgeCounts: Equatable {
        var chats = 0
        var wallet = 0
    }

    /// Anything that can move the Chats or Wallet badge, a moment after it settles.
    @MainActor private static let countChanges: AnyPublisher<Void, Never> = Publishers.Merge3(
        ChatService.shared.$conversations.map { _ in () },
        GroupChatService.shared.objectWillChange.map { _ in () },
        KachatExpiredNamesModel.shared.$expired.map { _ in () }
    )
    .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
    .eraseToAnyPublisher()

    /// The capsule's height, matching the system dock.
    static let height: CGFloat = 62

    var body: some View {
        DockCopyItemsLayout {
            ForEach(layout.dock) { tab in
                item(tab)
            }
        }
        .padding(4)
        .frame(height: Self.height)
        .background(dockBackground)
        .onAppear { refreshCounts() }
        .onReceive(Self.countChanges) { _ in refreshCounts() }
    }

    private func refreshCounts() {
        let now = BadgeCounts(chats: AppTabBadge.unreadCount(for: .chats), wallet: AppTabBadge.unreadCount(for: .wallet))
        if now != counts { counts = now }
    }

    @ViewBuilder
    private var dockBackground: some View {
        if #available(iOS 26.0, *) {
            Color.clear.glassEffect(.regular, in: Capsule())
        } else {
            Capsule()
                .fill(.regularMaterial)
                .overlay(Capsule().stroke(KPalette.hairline, lineWidth: 0.6))
                .shadow(color: .black.opacity(0.18), radius: 10, x: 0, y: 4)
        }
    }

    private func item(_ tab: AppTab) -> some View {
        let selected = router.selectedTab == tab
        let badgeText = badgeText(for: tab)
        return Button {
            if heldProfile {
                heldProfile = false
                return
            }
            Haptics.selection()
            NotificationCenter.default.post(name: .kaPostsCloseCovers, object: nil)
            router.select(tab)
        } label: {
            VStack(spacing: 3) {
                tabIcon(tab)
                    .frame(height: 24)
                    .overlay(alignment: .topTrailing) {
                        if let badgeText {
                            Text(badgeText)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 5)
                                .frame(minWidth: 18, minHeight: 18)
                                .background(Capsule().fill(Color.red))
                                .offset(x: 10, y: -6)
                        }
                    }
                // the real dock's label weight: semibold read heavier than it (2026-11-26)
                Text(LocalizedStringKey(tab.label))
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundColor(selected ? .accentColor : .primary)
            .padding(.horizontal, DockCopyItemsLayout.itemPadding)
            .frame(maxHeight: .infinity)
            .background {
                if selected {
                    Capsule().fill(Color.primary.opacity(0.1))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // Profile held here brings up the saved accounts too, as on the real dock: this copy is what shows over
        // Posts' screens, and holding it did nothing (owner, 2026-12-12). The screens close first, since the
        // accounts menu is drawn over the tabs under them; then a tap on an account switches.
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.3).onEnded { _ in
            // a sheet that can't be swiped away keeps the screens up, and the menu would open hidden under them
            guard tab == .profile, !WalletManager.shared.isSwitchingAccount, TabSheets.canClose else { return }
            heldProfile = true
            // a finger slid off before lifting never taps: the skip doesn't wait for a tap that won't come
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { heldProfile = false }
            Haptics.impact(.light)
            NotificationCenter.default.post(name: .kaPostsCloseCovers, object: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { AccountMenuState.shared.isPresented = true }
            }
        })
        .accessibilityLabel(Text(LocalizedStringKey(tab.label)))
        .accessibilityValue(accessibilityBadge(for: tab))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    /// Kaspa Hub's logo as the real dock draws it, the other tabs' symbols.
    @ViewBuilder
    private func tabIcon(_ tab: AppTab) -> some View {
        if tab == .hub, let logo = KaspaDockIcon.image {
            logo
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 24, height: 24)
        } else {
            Image(systemName: tab.icon)
                .symbolVariant(.fill)
                .font(.system(size: 22, weight: .medium))
                // Profile carries the backup dot, as on the real dock
                .overlay(alignment: .topTrailing) {
                    if tab == .profile, backupStatus.isPending(WalletManager.shared.currentWallet?.publicAddress) {
                        dot(.yellow).offset(x: 4, y: -3)
                    }
                }
        }
    }

    private func dot(_ color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: 9, height: 9)
            .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 1.5))
    }

    /// The real dock's badges (`AppTabBadge`); an empty label is its dot.
    private func badgeText(for tab: AppTab) -> String? {
        _ = counts  // read, so a change to the counts redraws the badges
        return AppTabBadge.dockLabel(for: tab)
    }

    private func accessibilityBadge(for tab: AppTab) -> Text {
        let count = AppTabBadge.unreadCount(for: tab)
        return count > 0 ? Text("\(count) unread") : Text("")
    }
}

/// The real dock's spacing (iOS 26's tab bar): a tab whose label needs more than an equal share
/// (Kaspa Hub) gets what it needs, and the others split the rest evenly. Equal fifths put the
/// copy's icons a few points off the real ones, so the dock seemed to shift (owner, 2026-11-26).
struct DockCopyItemsLayout: Layout {
    static let itemPadding: CGFloat = 15

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let height = proposal.height ?? subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: proposal.width ?? widths(total: nil, subviews).reduce(0, +), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (subview, width) in zip(subviews, widths(total: bounds.width, subviews)) {
            subview.place(
                at: CGPoint(x: x, y: bounds.minY),
                proposal: ProposedViewSize(width: width, height: bounds.height)
            )
            x += width
        }
    }

    private func widths(total: CGFloat?, _ subviews: Subviews) -> [CGFloat] {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified).width }
        guard let total, !subviews.isEmpty else { return ideal }
        var widths = Array(repeating: total / CGFloat(subviews.count), count: subviews.count)
        // give the wide ones what they need, then share what is left among the rest
        var fixed = Set<Int>()
        while true {
            let flexible = widths.indices.filter { !fixed.contains($0) }
            guard !flexible.isEmpty else { break }
            let left = total - fixed.reduce(0) { $0 + widths[$1] }
            let share = left / CGFloat(flexible.count)
            let grow = flexible.filter { ideal[$0] > share }
            if grow.isEmpty {
                for i in flexible { widths[i] = share }
                break
            }
            for i in grow { widths[i] = min(ideal[i], total * 0.4); fixed.insert(i) }
        }
        return widths
    }
}

/// The fade behind the dock copy over KaPosts' full-screen screens: the screen's background
/// rises from the bottom edge to a little above the dock, so text scrolling under it softens out
/// instead of running through the icons.
struct KaPostsDockFade: View {
    /// How far above the dock's top the fade starts.
    static let rise: CGFloat = 26

    var body: some View {
        LinearGradient(
            stops: [
                .init(color: Color(.systemBackground).opacity(0), location: 0),
                .init(color: Color(.systemBackground).opacity(0.8), location: 0.45),
                .init(color: Color(.systemBackground).opacity(0.94), location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}
