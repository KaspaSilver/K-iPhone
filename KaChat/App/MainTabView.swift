import SwiftUI
import Combine
import UIKit
import UserNotifications

struct MainTabView: View {
    @State private var selectedTab = WalletOnly.isOn ? AppTab.wallet.tag : AppTab.chats.tag
    /// A local Core Data store failed to open (see `CoreDataStoreLoader.reportFailure`).
    @State private var storeLoadFailure: String?

    private var storeLoadFailureShown: Binding<Bool> {
        Binding(get: { storeLoadFailure != nil }, set: { if !$0 { storeLoadFailure = nil } })
    }

    private static func storeFailureMessage(from note: Notification) -> String {
        let detail = note.userInfo?["message"] as? String ?? ""
        return AppLocalization.string("K couldn't open some of its data on this device. New messages won't be saved until it can. Restarting the app usually fixes this. If it keeps happening, export diagnostics from Settings and contact support.") + "\n\n\(detail)"
    }
    /// Debounces the off-chat-tab discovery pause/resume so rapid tab-flipping can't thrash it.
    @State private var tabWorkTask: Task<Void, Never>?
    @State private var showWelcomeGuide = false
    /// A Hub section opened (a link, Wallet's Your Usernames) while Kaspa Hub is off the dock
    /// (every section switched off): it shows full screen, closed with its X.
    @State private var sectionWithoutHub: AppTab?
    /// Not observed. This view only CALLS into these two (start/stop polling, onboarding holds,
    /// pending routes) and renders nothing from them, but as @EnvironmentObjects every chat
    /// sync step, fetch state, conversation update and balance write re-ran the root TabView -
    /// re-applying every tab item and badge - underneath whatever screen was open.
    private var chatService: ChatService { ChatService.shared }
    private var walletManager: WalletManager { WalletManager.shared }
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    /// The address a tapped "Received" notification opened (its history, in a sheet).
    @State private var ownAddressSheet: OwnAddressSheetTarget?
    // Not observed here: nothing in this view read it, so every bell entry redrew the root.
    // The dock's badges follow it through `DockBadgeSync` (audit 2026-11-24 #29).
    /// The dock's tabs: fixed (`AppTab.defaultDock`), Kaspa Hub leaving it only with every section off.
    @ObservedObject private var layout = DockLayout.shared
    /// The yellow dot on the dock's Profile icon while the account's backup is owed.
    @ObservedObject private var backupStatus = AccountBackupStatus.shared
    @Environment(\.colorScheme) private var colorScheme
    /// Your avatar for the Profile tab's icon (the person glyph until you have one).
    @ObservedObject private var dockAvatar = DockAvatar.shared

    /// The dock's TabView on its own, so `body` stays small enough for the type checker.
    private var dockTabView: some View {
        TabView(selection: tabSelection) {
            ForEach(layout.dock) { tab in
                AppTabContent(tab: tab)
                    .tabItem {
                        // one Label whose image varies (no structural if): conditional tab item
                        // content churns the tab bar's identity
                        Label {
                            Text(LocalizedStringKey(WalletOnly.isOn ? tab.walletOnlyDockLabel : tab.label))
                        } icon: {
                            if tab == .hub, let logo = KaspaDockIcon.image {
                                logo
                            } else if tab == .profile {
                                // your picture, with a yellow dot while the backup is owed
                                Image(uiImage: ProfileDockIcon.image(
                                    avatar: dockAvatar.image,
                                    avatarKey: dockAvatar.shownKey,
                                    backupOwed: backupStatus.isPending(WalletManager.shared.currentWallet?.publicAddress),
                                    selected: selectedTab == tab.tag,
                                    dark: colorScheme == .dark))
                            } else if tab == .settings {
                                // a wallet-only account's: where the backup is asked for, as Profile's
                                Image(uiImage: DockDotIcon.image(
                                    DockDotIcon.symbol("gearshape.fill", selected: selectedTab == tab.tag, dark: colorScheme == .dark),
                                    dot: backupStatus.isPending(WalletManager.shared.currentWallet?.publicAddress) ? .systemYellow : nil,
                                    dark: colorScheme == .dark, key: "settings-\(selectedTab == tab.tag)"))
                            } else {
                                Image(systemName: tab.icon)
                            }
                        }
                    }
                    // Wallet shows a dot for unread notifications, Chats its unread count, Kaspa
                    // Hub what the tabs inside it hold.
                    .badge(dockBadge(for: tab))
                    .tag(tab.tag)
            }
        }
        .tint(.accentColor)
        // a new arrangement gets a fresh tab bar, so every icon matches its tab
        .id(layout.dock)
    }

    var body: some View {
        dockTabView
        // (no Kaspa Hub menu: Kaspa Hub is its own page, and its hold is gone, owner 2026-12-10)
        // Profile held: the saved accounts, to slide into (owner, 2026-12-03)
        .overlay { AccountMenu() }
        // Kaspa on hold to send from a Timed Vault: drops in from the top over any tab, swiped up to go (owner, 2026-12-14)
        .overlay(alignment: .top) { VaultHoldDropBanner() }
        // (a section closed, Kasshi's X: Kaspa Hub's own page shows, owner 2026-12-10)
        // The dock badges, from whichever tab is showing. Its own modifier: inline, these pushed
        // the body past what the type checker can solve.
        .modifier(DockBadgeSync(selectedTab: selectedTab, dockTabs: layout.dock))
        // KaPosts and Public Chats links, pushes and the KaPosts dock copy (its own modifier, for
        // the type checker).
        .modifier(KaPostsRoutes(show: show, showRoute: { show($0, asTap: false) }, currentTab: { selectedTab }))
        .fullScreenCover(item: $sectionWithoutHub) { tab in
            NoHubSectionCover(tab: tab) { sectionWithoutHub = nil }
        }
        // a Kasshi link tapped in K: Kasshi on that page, its X back to where it was tapped (owner, 2026-12-10)
        .modifier(KasshiLinkRoutes(open: openKasshiLink, closeFromLink: closeKasshiFromLink))
        .modifier(ProfileHoldReinstall(selectedTab: selectedTab))
        // a toast any piece can show over the tabs (the balance's Chatting Address copy)
        .modifier(AppToastHost())
        // a .kachat registration in flight: its progress half sheet, back up after a relaunch
        // (as KaPay has it; `KachatNamesActions.resume` sets it on activation)
        .modifier(KachatRegistrationPresenter())
        // the tab on screen left the dock: Kaspa Hub, where it now lives
        .onChange(of: layout.dock) { dock in
            installHubTabInterceptor()
            if !dock.contains(where: { $0.tag == selectedTab }) {
                // Kaspa Hub left the dock (every section off): Chats
                let landing: AppTab = WalletOnly.isOn ? .wallet : .chats
                selectedTab = landing.tag
                KaPostsDockRouter.shared.selectedTab = landing
            }
        }
        .onAppear {
            _ = ExchangeAvailability.shared // reads the App Store country for Swap and Buy (App Review 3.1.5(iii))
            LaunchTrace.mark("main tabs on screen")
            // a new sign-in's tabs start on Chats, whatever tab the last account left from (audit 2026-12-03 M10)
            KaPostsDockRouter.shared.selectedTab = AppTab.allCases.first { $0.tag == selectedTab } ?? .chats
            installHubTabInterceptor()
            chatService.startPolling()
            // kUSDT is checked while the app is open, so a token that arrives is announced
            TokenWallet.shared.startPolling()
            // people's pictures, for their messages' notifications
            SenderPictureSync.shared.start()
            // Posts notifications for the account just signed in: a fresh launch or a launch
            // after Log Out never started them, since `start()` refuses while signed out (audit
            // 2026-12-01 M7). It refuses Posts off and no indexer itself, and does nothing when
            // already polling.
            KaPostsNotificationService.shared.start()
            // Discovery as the tab on screen wants it: a pause from the last sign-in's tab
            // (Profile, say) outlives the sign-out, and this sign-in opens on Chats (audit
            // 2026-12-01 L20).
            let landing = selectedTab
            Task { @MainActor in
                if Self.chatsOnScreen(tab: landing) {
                    await NodePoolService.shared.resumeDiscovery()
                } else {
                    await NodePoolService.shared.pauseDiscovery()
                }
            }
            // The rooms' stored messages, so the Public Chats badge counts before the list opens.
            PublicChatService.shared.primeChannelSummaries()
            preloadProfileResources()
            // A notification tapped from a cold start routed before this view existed - replay
            // its tab switch now that there's something to switch.
            consumePendingNotificationRoute()
            if walletManager.justCreatedNewWallet {
                walletManager.justCreatedNewWallet = false
                // Persisted BEFORE presenting: justCreatedNewWallet is in-memory only, so an
                // app kill mid-wizard would otherwise never bring the guide back - the pending
                // marker makes the next launch re-present it, for a create or an import alike.
                WelcomeGuideView.markOnboardingRunPending()
                showWelcomeGuide = true
                StarterTips.heldThisLaunch = true
            } else if WelcomeGuideView.isOnboardingRunPending {
                // Onboarding run interrupted: re-present the full guide from the top, still as
                // an unskippable onboarding run.
                showWelcomeGuide = true
                StarterTips.heldThisLaunch = true
            }
        }
        .onChange(of: showWelcomeGuide) { up in
            // a Received notification tapped during the guide (audit 2026-12-08-2 L26)
            if !up { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { takeOwnAddressRoute() } }
            if !up { askForNotificationsWhenWalletOnly() }
        }
        .task { askForNotificationsWhenWalletOnly() }
        .fullScreenCover(isPresented: $showWelcomeGuide) {
            WelcomeGuideView(
                onFinished: {
                    showWelcomeGuide = false
                    // Everything the account owns starts syncing now, in the background: no
                    // progress screen and no "You're all set" (owner, 2026-11-26). The app is
                    // usable at once and chats and history fill in as they sync.
                },
                // MainTabView only ever presents the guide for account onboarding (fresh
                // create/import or a kill/relaunch re-present) - Help replays live in
                // ContactsView, which leaves this false. Onboarding runs are fully unskippable.
                isOnboardingRun: true
            )
        }
        // The one thing here that reacts to the wallet: a switch of address. Subscribed to that
        // alone, rather than observing all of WalletManager for it. Uses the address the
        // publisher delivers: @Published emits before the property changes, so reading
        // `currentWallet` here would still see the previous wallet.
        .onReceive(
            WalletManager.shared.$currentWallet
                .map { $0?.publicAddress }
                .removeDuplicates()
                .dropFirst()
        ) { address in
            if let address { ProfileQRCodeCache.preload(address: address, completion: nil) }
        }
        // Each closes a post, profile or Search open over the tabs first, as `.openHubSection` does: the screen
        // asked for opened behind it and the tap seemed to do nothing (audit 2026-12-03 M8).
        .onReceive(NotificationCenter.default.publisher(for: .openChat)) { note in
            PendingTabRoute.pending = nil
            closePostsScreens()
            // a chat named: one already open is swapped or kept, never closed like a second tap on the dock
            // (a photo shared into it was lost; audit 2026-12-03 M9)
            // a profile link opens User Info over what's there, never as a tap that pops the open chat (audit 2026-12-08-6
            // L34)
            let isProfile = note.userInfo?["profile"] as? Bool ?? false
            show(.chats, asTap: note.userInfo?["contactAddress"] == nil && !isProfile)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openProfile)) { _ in
            // Spending-address receipts: Wallet, which shows the addresses and balances.
            PendingTabRoute.pending = nil
            closePostsScreens()
            show(.wallet)
        }
        // Its own modifier: added to this chain inline, it pushed the body past what the type
        // checker can solve in reasonable time.
        .modifier(OwnAddressSheetPresenter(target: $ownAddressSheet, onRequest: takeOwnAddressRoute))
        // A payment request tapped or pasted anywhere: Send Kaspa with it filled in.
        .modifier(PaymentRequestSheetPresenter(isHeld: showWelcomeGuide || WelcomeGuideView.isOnboardingRunPending))
        // A gift link, from anywhere: a new account's waits for its Welcome Guide.
        .modifier(KaspaGiftLinkPresenter(isHeld: showWelcomeGuide || WelcomeGuideView.isOnboardingRunPending))
        // Get a Username, then Find People to Talk To, when K opens (owner, 2026-12-10)
        .modifier(StarterTipsPresenter(isHeld: showWelcomeGuide || WelcomeGuideView.isOnboardingRunPending))
        // a .kachat name (Claim a Name, a name notification): the names tab, wherever it lives
        .onReceive(NotificationCenter.default.publisher(for: .openKachatName)) { _ in
            PendingTabRoute.pending = nil
            closePostsScreens()
            show(.kachatNames)
        }
        // a Kaspa Hub card's link (`.../hub/<slug>`): that section, wherever it lives
        .onReceive(NotificationCenter.default.publisher(for: .openHubSection)) { _ in
            guard let tab = PendingTabRoute.pending else { return }
            PendingTabRoute.pending = nil
            // A post or profile open over KaPost (where most card links are tapped) would sit on
            // top of the section, so the tap seemed to do nothing: they close first, as for a
            // room or a bot (audit 2026-11-25 L1).
            closePostsScreens()
            show(tab)
        }
        // a notification naming no post: Profile, whose bell opens the Notifications screen
        .onReceive(NotificationCenter.default.publisher(for: .openAllNotifications)) { _ in
            // the bell stays if it's up: it's where this goes (audit 2026-12-07 L16)
            closePostsScreens(keepingBell: true)
            showNotifications()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openGroup)) { _ in
            PendingTabRoute.pending = nil
            closePostsScreens()
            show(.chats, asTap: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .localStoreLoadFailed)) { note in
            storeLoadFailure = Self.storeFailureMessage(from: note)
        }
        .alert("Storage problem", isPresented: storeLoadFailureShown) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(storeLoadFailure ?? "")
        }
    }

    /// The unread COUNT on the tabs that own one, and nothing on the rest.
    ///
    /// A bare dot said only "something happened". The number is the difference between
    /// deciding to look now and deciding to look later, and the dock is where that decision
    /// gets made - a badge with a space in it was the dot, and the space was the whole design.
    private func dockBadge(for tab: AppTab) -> Text? {
        AppTabBadge.dockLabel(for: tab).map { Text(verbatim: $0) }
    }


    /// Kaspa Hub's dock tap answered before UIKit switches tabs, so nothing flashes. Installed
    /// once the tab bar exists (a moment after the tabs appear) and again whenever the dock is
    /// rebuilt; the binding's own Hub handling stays as the fallback.
    private func installHubTabInterceptor() {
        let interceptor = HubTabInterceptor.shared
        interceptor.hubIndex = { layout.dock.firstIndex(of: .hub) }
        interceptor.onHubTap = { _ = hubTapped() }
        // a wallet-only account holds Settings for its accounts
        interceptor.profileIndex = { layout.dock.firstIndex(of: .profile) ?? layout.dock.firstIndex(of: .settings) }
        for delay in [0.0, 0.3, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { interceptor.install() }
        }
    }

    /// Kaspa Hub tapped (the dock, or its copy over KaPost's screens). Kaspa Hub is its own page again (owner,
    /// 2026-12-10), so it's a tab like the others:
    /// - from another tab: Kaspa Hub, on the section you were in (as you left it, within a minute), else its page;
    /// - on Kaspa Hub in a section: back to the page, as a tab tapped again goes back to its top.
    /// One section switched on: it opens straight away. Returns true when the tab bar is on Kaspa Hub.
    @discardableResult
    private func hubTapped() -> Bool {
        // no tap on the dock buzzes, Kaspa Hub's included: its haptic was the old menu's (owner, 2026-12-10)
        // no section on: there's no Kaspa Hub to open (audit 2026-11-28 L4)
        guard !layout.visibleHub.isEmpty else { return false }
        if layout.visibleHub.count == 1, let only = layout.visibleHub.first {
            if selectedTab != AppTab.hub.tag || HubRouter.shared.openSection != only {
                openHubSection(only)
                return true
            }
            return false
        }
        if selectedTab != AppTab.hub.tag {
            HubRouter.shared.forgetIfStale()
            handleTabSelectionChange(AppTab.hub.tag)
            return true
        }
        // in a section: back to the page, unless it holds a send that can't be left (`TabSheets.canClose`)
        if HubRouter.shared.openSection != nil, TabSheets.canClose {
            HubRouter.shared.close()
        }
        return true
    }

    /// Posts' screens, and Profile's bell, Share and Edit Profile sheets (audit 2026-12-07 L16).
    private func closePostsScreens(keepingBell: Bool = false) {
        // a route out of Posts: a composer it closes drops what waited for it, whatever tab shows (audit 2026-12-08 L29)
        KaPostsDeepLink.routeOut(keepingBell: keepingBell)
    }

    private func show(_ tab: AppTab) { show(tab, asTap: true) }

    /// Once the Welcome Guide is done; Chats asks on a social account.
    private func askForNotificationsWhenWalletOnly() {
        guard WalletOnly.isOn, !showWelcomeGuide, !WelcomeGuideView.isOnboardingRunPending, !walletManager.justCreatedNewWallet else { return }
        NotificationPermissionPrompt.askIfNeeded(settingsViewModel)
    }

    /// Every notification: Profile, which opens its bell, or a wallet-only account's own tab.
    private func showNotifications() {
        guard WalletOnly.isOn else { return show(.profile) }
        NotificationsRoute.pending = false
        show(.notifications)
    }

    /// `KasshiRoute.open`: Kasshi as a Hub section (or full screen with Kaspa Hub off the dock), as a link, never a tap.
    private func openKasshiLink() {
        guard PendingTabRoute.pending == .kasshi else { return }
        PendingTabRoute.pending = nil
        // a post or profile over Posts would sit on top of Kasshi
        closePostsScreens()
        let onHub = selectedTab == AppTab.hub.tag
        let section = HubRouter.shared.openSection
        // a Kasshi page sending to another Kasshi page: where the X goes back to stays as the first link set it
        if !(onHub && section == .kasshi) {
            KasshiRoute.returnTab = onHub ? nil : selectedTab
            // tapped in a Hub section: Kasshi's X opens that section again, not the Hub's page (audit 2026-12-10-7 Links)
            KasshiRoute.returnSection = onHub ? section : nil
        }
        show(.kasshi, asTap: false)
    }

    /// Kasshi's X after a link opened it in Kaspa Hub: the section closes and the tab the link was tapped on shows.
    private func closeKasshiFromLink() {
        let section = KasshiRoute.returnSection
        KasshiRoute.returnSection = nil
        if KasshiRoute.returnTab == nil, let section, layout.visibleHub.contains(section) {
            HubRouter.shared.open(section)
            return
        }
        HubRouter.shared.close()
        guard let back = KasshiRoute.returnTab else { return }
        KasshiRoute.returnTab = nil
        if selectedTab == AppTab.hub.tag, layout.dock.contains(where: { $0.tag == back }) {
            handleTabSelectionChange(back, asTap: false)
        }
    }

    /// Puts `tab` on screen: its dock slot, or Kaspa Hub with it open there. `asTap`: on the tab already
    /// showing it does what tapping it again does (Chats closes back to its list).
    private func show(_ asked: AppTab, asTap: Bool) {
        // Trestly's site only where its terms let it operate, links included, as Kaspa Hub's own list (audit 2026-12-19)
        if asked == .trestly, !ExchangeAvailability.allows(.trestlySite) { return }
        var tab = asked
        if WalletOnly.isOn {
            guard let there = asked.onWalletOnly else {
                // a link or a notification to something social: said, and whatever social waited for it is dropped. Only that:
                // `PendingRoutes.clearForSignOut` also stopped the opened-gift follow and dropped payment requests, the Explorer,
                // vaults and Manage Addresses (audit 2026-12-17-2).
                KaPostsDeepLink.clearPending()
                ChatService.shared.pendingChatNavigation = nil
                ChatService.shared.pendingProfileAddress = nil
                GroupChatService.shared.pendingMessageRequestsOpen = false
                GroupChatService.shared.pendingGroupNavigation = nil
                GroupChatService.shared.pendingGroupListNavigation = false
                PublicChatService.shared.pendingPublicChatNavigation = nil
                PublicChatJumpRoute.pending = nil
                ArcadeLinkRouter.shared.challenge = nil
                ChessBotLinkRouter.shared.challenge = nil
                if PendingTabRoute.pending?.onWalletOnly == nil { PendingTabRoute.pending = nil }
                if asked == .kasshi { KasshiRoute.clearForSignOut() }
                AppToast.show(AppLocalization.string("This account is wallet only, so it can't open that."))
                return
            }
            tab = there
        }
        // Posts switched off: nothing opens it, a cold-start push or a link included, and a
        // target left waiting for it is dropped (audit 2026-11-28 M2)
        if tab == .kaposts, !KaPostsFeature.isEnabled {
            KaPostsDeepLink.clearPending()
            return
        }
        // a route (never a dock tap, which doesn't come here): what a tab left up over itself goes, so it never sits over the
        // screen routed to (audit 2026-12-08-3 M8, M9)
        NotificationCenter.default.post(name: .routeClosesTabSheets, object: nil)
        RouteTick.count &+= 1
        if let home = AppTab.insideTabs[tab], !layout.dock.contains(tab) {
            // inside Wallet or Chats (owner, 2026-12-02): that tab, with it pushed
            InsideTabRoute.pending = tab
            show(home)
            NotificationCenter.default.post(name: .openInsideTab, object: nil)
            return
        }
        if tab == .hub {
            // Kaspa Hub (the dock copy over KaPost's screens): as a dock tap, never a Hub screen
            hubTapped()
        } else if layout.dock.contains(tab) {
            // a section shown full screen with Kaspa Hub off the dock goes too (audit 2026-12-08-3 M9), never over a send
            // under way (audit 2026-12-08-5 L14)
            if TabSheets.canClose { sectionWithoutHub = nil }
            handleTabSelectionChange(tab.tag, asTap: asTap)
        } else {
            openHubSection(tab)
        }
    }

    /// A Hub section on screen as a Hub section: the Kaspa Hub tab, lit on the dock, with it open.
    /// Not as a tap on Kaspa Hub: from inside the Hub (KaPlay's Share to KaPost) that read as "Hub
    /// tapped again" and closed the section just opened.
    private func openHubSection(_ tab: AppTab) {
        if tab == .trestly, !ExchangeAvailability.allows(.trestlySite) { return }
        // a Hub pick is a move of the person's own: a link waiting a moment (the Explorer's) gives way (audit 2026-12-08-5
        // L16)
        RouteTick.count &+= 1
        // no Kaspa Hub on the dock (every section off): the section full screen instead
        guard layout.dock.contains(.hub) else {
            // another section up with a send under way: it's never torn down, this opens once it's over (audit
            // 2026-12-08-6 L32)
            if let shown = sectionWithoutHub, shown != tab, !TabSheets.canClose {
                TabSheets.whenFree("hubSection") { openHubSection(tab) }
                return
            }
            sectionWithoutHub = tab
            return
        }
        if selectedTab != AppTab.hub.tag {
            handleTabSelectionChange(AppTab.hub.tag)
        }
        HubRouter.shared.open(tab)
    }

    private var tabSelection: Binding<Int> {
        Binding(
            get: { selectedTab },
            set: { newValue in
                // Kaspa Hub tapped (only if `HubTabInterceptor` missed it): `hubTapped`
                if newValue == AppTab.hub.tag {
                    let stay = selectedTab
                    if !hubTapped() { keepTabBar(on: stay, after: newValue) }
                    return
                }
                handleTabSelectionChange(newValue)
            }
        )
    }

    /// The tab bar moves to a tapped tab before K answers, so a Kaspa Hub tap K turns down (`hubTapped` false: no
    /// section on) would leave the bar, and the screen, on the Hub's tab while K stayed on the one you were on. The bar
    /// is moved there and back, so it ends on your tab.
    private func keepTabBar(on tab: Int, after refused: Int) {
        guard refused != tab else { return }
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) { selectedTab = refused }
        DispatchQueue.main.async {
            withTransaction(quiet) { selectedTab = tab }
        }
    }

    private func handleTabSelectionChange(_ newValue: Int, asTap: Bool = true) {
        // a dock tap too (L16)
        RouteTick.count &+= 1
        // the clock for forgetting the Hub's section (`HubRouter.rememberFor`)
        if newValue == AppTab.hub.tag {
            HubRouter.shared.noteEntered()
        } else if selectedTab == AppTab.hub.tag {
            HubRouter.shared.noteLeft()
        }
        // A section the Hub doesn't keep alive (Kasshi, a website) isn't drawn while another tab
        // shows: its page kept running behind it (audit 2026-11-27 L17). Kaspa Hub still goes back
        // to it, opened fresh.
        HubRouter.shared.setHubOnScreen(newValue == AppTab.hub.tag)
        // Chats tapped again: back out of an open chat, or switch Private / Public Chats
        if asTap, newValue == selectedTab, newValue == AppTab.chats.tag {
            NotificationCenter.default.post(name: .chatsTabReselected, object: nil)
        }
        // Posts tapped again: the feed back to its top. From another tab it's as you left it.
        if asTap, newValue == selectedTab, newValue == AppTab.kaposts.tag {
            NotificationCenter.default.post(name: .kaPostsScrollFeedToTop, object: nil)
        }
        selectedTab = newValue
        KaPostsDockRouter.shared.selectedTab = AppTab.allCases.first { $0.tag == newValue } ?? .hub

        // Off-chat-tab power saving, DEBOUNCED so rapidly flipping tabs can't thrash start/stop
        // (which was restarting the initial sync and freezing the UI). Only the settled tab - after
        // a short quiet period - pauses or resumes the node pool's aggressive discovery/probe loops
        // and the fallback message-poll timer. The pool + UTXO subscription stay live, so sending,
        // on-demand balance/history and push keep working; only background scanning stops.
        tabWorkTask?.cancel()
        tabWorkTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { return }
            if Self.chatsOnScreen(tab: newValue) {
                await NodePoolService.shared.resumeDiscovery()
                chatService.startPolling()
            } else {
                await NodePoolService.shared.pauseDiscovery()
                chatService.stopPollingTimerOnly()
            }
        }
    }

    /// Chats wants live traffic: its dock slot (it's always on the dock, never a Kaspa Hub section).
    @MainActor private static func chatsOnScreen(tab: Int) -> Bool {
        // a wallet-only account's is Wallet: its balances have the same fallback when the live subscription is down (audit
        // 2026-12-16 WO-5)
        tab == (WalletOnly.isOn ? AppTab.wallet.tag : AppTab.chats.tag)
    }

    /// `chatsOnScreen` for the tab showing now, for screens outside this view (the in-app
    /// browser powering back up, audit 2026-12-01-2 L33). Read from `KaPostsDockRouter`, which
    /// every tab change here updates.
    @MainActor static var chatsOnScreenNow: Bool {
        chatsOnScreen(tab: KaPostsDockRouter.shared.selectedTab.tag)
    }

    // MARK: - Notification routing

    /// Cold-start replay of a notification tap's tab switch: the tap's NotificationCenter post
    /// is delivered before this view exists (the app is still on the loading/onboarding route),
    /// so its tab switch is lost while the pending target survives. The destination screens
    /// consume the target itself; this only puts the user on the tab that mounts them.
    /// Opens the address a tapped "Received" notification named, over whatever tab is showing.
    private func takeOwnAddressRoute() {
        // the Welcome Guide first: it waits for the guide, as payment and gift links do (audit 2026-12-08-2 L26)
        guard !showWelcomeGuide, !walletManager.justCreatedNewWallet, !WelcomeGuideView.isOnboardingRunPending,
              let address = OwnAddressRoute.pending else { return }
        OwnAddressRoute.pending = nil
        closePostsScreens()
        // once anything that was over the tabs has gone (as long as the payment and gift presenters wait)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            // a sheet up: over it, never lost under it (audit 2026-12-07-4 L20)
            if let top = TopSheet.current() {
                TopSheet.present(OwnAddressHistorySheet(address: address)
                    .environmentObject(ChatService.shared)
                    .environmentObject(settingsViewModel)
                    .environmentObject(WalletManager.shared)
                    .environmentObject(ContactsManager.shared), over: top)
            } else {
                ownAddressSheet = OwnAddressSheetTarget(address: address)
            }
        }
    }

    private func consumePendingNotificationRoute() {
        if OwnAddressRoute.pending != nil {
            takeOwnAddressRoute()
            return
        }
        if let tab = PendingTabRoute.pending {
            PendingTabRoute.pending = nil
            // a Kasshi link whose page is gone (over 30 s): nothing opens later out of nowhere (audit 2026-12-10-7 Links)
            if tab == .kasshi, KasshiRoute.peek() == nil { return }
            show(tab)
            return
        }
        // A KaPosts or room push or link from a cold start: KaPostsView and the Chats screen
        // consume what is pending once they mount.
        if KaPostsDeepLink.pendingPostTxId != nil
            || KaPostsDeepLink.pendingOpenScheduled || KaPostsDeepLink.pendingComposeText != nil
            || KaPostsDeepLink.pendingProfileAddress != nil {
            show(.kaposts)
            return
        }
        if PublicChatService.shared.pendingPublicChatNavigation != nil {
            show(.chats)
            return
        }
        // A bot challenge tapped before the tabs were up: GamesView takes it once it mounts.
        if ChessBotLinkRouter.shared.challenge != nil {
            show(.games)
            return
        }
        if NotificationsRoute.pending {
            showNotifications()
            return
        }
        if GroupChatService.shared.pendingGroupNavigation != nil ||
            GroupChatService.shared.pendingGroupListNavigation {
            show(.chats)
        } else if chatService.pendingChatNavigation != nil ||
            chatService.pendingProfileAddress != nil {
            show(.chats)
        }
    }

    private func preloadProfileResources() {
        guard let address = walletManager.currentWallet?.publicAddress else { return }
        ProfileQRCodeCache.preload(address: address, completion: nil)
    }

}

#Preview {
    MainTabView()
        .environmentObject(WalletManager.shared)
        .environmentObject(ContactsManager.shared)
        .environmentObject(ChatService.shared)
        .environmentObject(SettingsViewModel())
}


struct OwnAddressSheetTarget: Identifiable {
    let address: String
    var id: String { address }
}

/// One of your own addresses, opened from a tapped "Received" notification on its History tab:
/// the chatting address or a spending address, each on the same screen you'd reach it through
/// (Profile, Manage Addresses).
struct OwnAddressHistorySheet: View {
    let address: String
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var walletManager: WalletManager

    private enum Resolved {
        case chatting
        case spending(SpendingAddressEntry)
        /// One of your spending addresses whose balance couldn't be read: shown as 0 it said the
        /// address was empty and turned its Send off.
        case balanceUnavailable
        case unknown
    }

    @State private var resolved: Resolved?

    var body: some View {
        NavigationStack {
            Group {
                switch resolved {
                case nil:
                    ProgressView()
                case .chatting?:
                    ChattingAddressManageView(address: address, showsSendReceive: true)
                case .spending(let entry)?:
                    SpendingAddressTransactionHistoryView(entry: entry, showsSendReceive: true)
                case .balanceUnavailable?:
                    VStack(spacing: 12) {
                        Text("Couldn't load this address's balance.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Try Again") {
                            resolved = nil
                            Task { resolved = await resolve() }
                        }
                    }
                    .padding()
                case .unknown?:
                    Text("This address isn't in this wallet any more.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding()
                }
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task { resolved = await resolve() }
    }

    /// Which of your addresses it is, with its balance for the screen's header.
    private func resolve() async -> Resolved {
        let target = address.lowercased()
        if walletManager.currentWallet?.publicAddress.lowercased() == target { return .chatting }
        var spending = walletManager.spendingAddresses(inRange: 0..<(max(0, walletManager.maxSpendingAddressIndex) + 1))
        if walletManager.maxQuantumAddressIndex >= 0 {
            let base = WalletManager.quantumIndexBase
            spending.merge(walletManager.spendingAddresses(inRange: base..<(base + walletManager.maxQuantumAddressIndex + 1))) { a, _ in a }
        }
        if let match = spending.first(where: { $0.value.lowercased() == target }) {
            // A failed read says nothing about the balance: left unknown, never shown as 0.
            guard let utxos = try? await NodePoolService.shared.getUtxosByAddresses([address]) else {
                return .balanceUnavailable
            }
            let balance = utxos.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            return .spending(SpendingAddressEntry(
                index: match.key,
                address: match.value,
                balanceSompi: balance,
                isCurrent: match.key == walletManager.currentSpendingAddressIndex
            ))
        }
        return .unknown
    }
}

/// Presents a tapped "Received" notification's address (`OwnAddressHistorySheet`) over the tabs.
private struct OwnAddressSheetPresenter: ViewModifier {
    @Binding var target: OwnAddressSheetTarget?
    let onRequest: () -> Void
    @EnvironmentObject private var settingsViewModel: SettingsViewModel

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .openOwnAddress)) { _ in
                onRequest()
            }
            // another route: this sheet doesn't stay over what it opens (audit 2026-12-08-4 M7)
            .onReceive(NotificationCenter.default.publisher(for: .routeClosesTabSheets)) { _ in
                if TabSheets.canClose { target = nil }
            }
            .sheet(item: $target) { target in
                OwnAddressHistorySheet(address: target.address)
                    .environmentObject(ChatService.shared)
                    .environmentObject(settingsViewModel)
                    .environmentObject(WalletManager.shared)
                    .environmentObject(ContactsManager.shared)
            }
    }
}

/// KaPosts and Public Chats routes (from KaPost's dock, 2026-11-21): a post, profile or
/// notification opens the KaPosts tab, a room the Public Chats tab, a bot challenge Games,
/// wherever they live; and a
/// tab tapped on the dock copy over KaPosts' full-screen screens (`KaPostsDockCopy`) is shown
/// as a tap on the real dock.
private struct KaPostsRoutes: ViewModifier {
    /// As a tap on the dock would.
    let show: (AppTab) -> Void
    /// A link or a notification: what's open on that tab stays.
    let showRoute: (AppTab) -> Void
    let currentTab: () -> Int

    /// Over another tab (your own post on Profile), a post open there closes first; over Posts itself its
    /// view decides, so a link inside a thread still opens on top of it (audit 2026-12-03 M8).
    private func openPosts() {
        if currentTab() != AppTab.kaposts.tag { NotificationCenter.default.post(name: .kaPostsCloseCovers, object: nil) }
        showRoute(.kaposts)
    }

    func body(content: Content) -> some View {
        content
            // Posts switched off (Settings > Appearance > Kaspa Hub): its links don't open,
            // and the target they left in `KaPostsDeepLink` is dropped, or it opened the next
            // time Posts showed (audit 2026-11-29)
            .onReceive(NotificationCenter.default.publisher(for: .openKaPost)) { _ in
                guard KaPostsFeature.isEnabled else {
                    KaPostsDeepLink.clearPending()
                    // said, as for every other link to what it doesn't have (audit 2026-12-17 R6)
                    if WalletOnly.isOn { KaChatLinkRouter.refuseOnWalletOnly() }
                    return
                }
                openPosts()
            }
            .onReceive(NotificationCenter.default.publisher(for: .openKaPostsProfile)) { _ in
                guard KaPostsFeature.isEnabled else {
                    KaPostsDeepLink.clearPending()
                    // said, as for every other link to what it doesn't have (audit 2026-12-17 R6)
                    if WalletOnly.isOn { KaChatLinkRouter.refuseOnWalletOnly() }
                    return
                }
                openPosts()
            }
            .onReceive(NotificationCenter.default.publisher(for: .openPublicChat)) { _ in
                // A thread or profile open over KaPosts would sit on top of the room: they close
                // first, as for a tap on the dock copy.
                NotificationCenter.default.post(name: .kaPostsCloseCovers, object: nil)
                showRoute(.chats)
            }
            .onReceive(NotificationCenter.default.publisher(for: .kaPostsSelectDockTab)) { note in
                guard let tab = note.object as? AppTab else { return }
                if tab == .kaposts, !KaPostsFeature.isEnabled { KaPostsDeepLink.clearPending(); return }
                // Posts or Profile tapped on the dock copy over their own screens: those have closed, and
                // what was under them stays where it was
                if tab.tag == currentTab(), tab == .kaposts || tab == .profile { return }
                show(tab)
            }
            // A bot challenge from a post's card (`ChessBotLinks.open`): the Games tab, which opens
            // the bot (`ChessBotLinkRouter`). Covers over KaPosts close first, as for a room.
            .onReceive(NotificationCenter.default.publisher(for: .openGames)) { _ in
                NotificationCenter.default.post(name: .kaPostsCloseCovers, object: nil)
                show(.games)
            }
    }
}

/// Keeps the dock badges in step (`AppTabBadge.syncDockBadges`): Profile's dot when the bell's
/// feed changes (new messages sync them from `ChatService.updateAppBadge`), the tab changes, and on appear - set after the render that
/// triggered it, so it lands on the bar SwiftUI just updated.
private struct DockBadgeSync: ViewModifier {
    @ObservedObject private var notifCenter = GlobalNotificationCenter.shared
    let selectedTab: Int
    let dockTabs: [AppTab]

    func body(content: Content) -> some View {
        content
            .onReceive(notifCenter.objectWillChange) { _ in sync() }
            // KaPosts' unseen activity and the rooms' unread count
            .onReceive(KaPostsNotificationCenter.shared.$unseenCount) { _ in sync() }
            .onReceive(PublicChatUnreadBadge.shared.$count) { _ in sync() }
            // Wallet's dot: your usernames in grace (owner, 2026-11-27), loaded here so it shows
            // from any tab - on appear (each sign-in rebuilds the tabs), on every registry change,
            // and when the app comes back.
            .onReceive(KachatExpiredNamesModel.shared.$expired) { _ in sync() }
            // Kaspa on hold to send from a Timed Vault (owner, 2026-12-14)
            .onReceive(WaitingPeriodManager.shared.$holds) { _ in sync() }
            .onReceive(InheritanceManager.shared.$held) { _ in sync() }
            .onReceive(InheritanceManager.shared.$leftHeld) { _ in sync() }
            .onReceive(KachatNamesRegistry.shared.$revision.removeDuplicates()) { _ in loadExpiredNames() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                loadExpiredNames()
            }
            .onChange(of: selectedTab) { _ in sync() }
            .onChange(of: dockTabs) { _ in sync() }
            .onAppear {
                // this account's holds, read from the phone, so the dot shows before anything else loads them
                WaitingPeriodManager.shared.load()
                sync()
                loadExpiredNames()
            }
    }

    private func loadExpiredNames() {
        Task { await KachatExpiredNamesModel.shared.load() }
    }

    /// A sync is already queued: the triggers above often fire together (a room read moves the
    /// rooms' count and the bell at once), and one pass covers them all.
    private static var syncQueued = false

    private func sync() {
        guard !Self.syncQueued else { return }
        Self.syncQueued = true
        DispatchQueue.main.async {
            Self.syncQueued = false
            // One walk of the view tree for the tab bar items (`updateAppBadge` walked it again).
            // The dock as it is when this runs (`dockTabs` is `DockLayout.shared.dock`), since one
            // pass may stand for a call made before the dock changed.
            AppTabBadge.syncDockBadges(dockTabs: DockLayout.shared.dock)
            // The app icon too, as `ChatService.updateAppBadge` counts it (KaPosts' and the rooms'
            // counts change without a chat sync), and only when the number changed: a tab switch
            // changes nothing (audit #35), compared with what this run last put on the icon.
            AppTabBadge.applyIconCount(AppTabBadge.appIconCount)
        }
    }
}

// MARK: - Kaspa Hub's tap and Profile's hold, caught before UIKit selects the tab

/// Kaspa Hub's dock tap goes through `onHubTap` (`hubTapped`: back to the section you were in, or the Hub's page) from
/// UIKit's `shouldSelect` (both the iOS 18 `UITab` form and the older one), which keeps UIKit on the tab you're on, so
/// nothing flashes. Profile held brings up the saved accounts (`AccountMenu`). Kaspa Hub has no hold since its page came
/// back (owner, 2026-12-10).
/// Every other delegate call goes on to SwiftUI's own delegate untouched.
@MainActor
final class HubTabInterceptor: NSObject, UITabBarControllerDelegate, UIGestureRecognizerDelegate {
    static let shared = HubTabInterceptor()

    /// Which of the dock's tabs is Kaspa Hub's, by position.
    var hubIndex: () -> Int? = { nil }
    var onHubTap: () -> Void = {}
    /// Profile's place on the dock: held, it brings up the saved accounts (`AccountMenu`).
    var profileIndex: () -> Int? = { nil }

    private weak var original: UITabBarControllerDelegate?
    private weak var installedOn: UITabBarController?
    private var profileHold: DockHoldRecognizer?

    /// A sign-out: the closures holding the last session's tab view go (audit 2026-11-27 L22);
    /// the next session's tabs install their own.
    func reset() {
        hubIndex = { nil }
        onHubTap = {}
        profileIndex = { nil }
        AccountMenuState.shared.isPresented = false
    }

    /// Puts the interceptor on the dock's tab bar controller, once it exists. Safe to call again.
    func install() {
        guard let tabs = Self.findTabBarController() else { return }
        if tabs.delegate !== self {
            original = tabs.delegate
            tabs.delegate = self
        }
        if installedOn !== tabs || profileHold?.view !== tabs.tabBar {
            if let old = profileHold { old.view?.removeGestureRecognizer(old) }
            let profileHold = DockHoldRecognizer(target: self, action: #selector(heldProfile(_:)))
            profileHold.delegate = self
            profileHold.cancelsTouchesInView = true
            profileHold.delaysTouchesBegan = true
            tabs.tabBar.addGestureRecognizer(profileHold)
            self.profileHold = profileHold
        }
        installedOn = tabs
    }

    // MARK: The touch layer

    @objc private func heldProfile(_ hold: DockHoldRecognizer) {
        let point = hold.location(in: nil)
        let menu = AccountMenuState.shared
        switch hold.state {
        case .began:
            guard !WalletManager.shared.isSwitchingAccount else { return }
            Haptics.impact(.light)
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { menu.isPresented = true }
            menu.slide(to: point)
        case .changed: menu.slide(to: point)
        case .ended: menu.release(at: point, movedAway: hold.distance > 40)
        case .cancelled: menu.slide(to: nil)
        default: break
        }
    }

    /// Profile's button as last found, with the bar's size then: while the glass moves (a tab just tapped) its two copies
    /// of the buttons can sit apart and none is found, and the hold did nothing (owner, 2026-12-12).
    private var lastProfileFrame: (frame: CGRect, barSize: CGSize, index: Int, direction: UIUserInterfaceLayoutDirection)?

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === profileHold, let bar = installedOn?.tabBar, let index = profileIndex() else { return false }
        let frame: CGRect
        if let found = itemFrame(at: index, in: bar) {
            frame = found
            lastProfileFrame = (found, bar.bounds.size, index, bar.effectiveUserInterfaceLayoutDirection)
        } else if let last = lastProfileFrame, last.barSize == bar.bounds.size, last.index == index,
                  last.direction == bar.effectiveUserInterfaceLayoutDirection {
            frame = last.frame
        } else {
            return false
        }
        return frame.contains(touch.location(in: bar))
    }

    /// The bar's own recognizers (the iOS 26 glass among them) wait for this one, so a touch it
    /// takes never reaches them.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === profileHold, other !== profileHold, let bar = installedOn?.tabBar,
              let view = other.view else { return false }
        return view.isDescendant(of: bar)
    }

    /// A tab's button on the bar: the bar's buttons, left to right, one per tab. Nil (and so nothing
    /// caught) when they can't be told apart.
    private func itemFrame(at index: Int?, in bar: UITabBar) -> CGRect? {
        guard let index, let count = bar.items?.count, count > 0 else { return nil }
        var buttons: [UIView] = []
        var queue: [UIView] = [bar]
        while let view = queue.popLast() {
            if view !== bar, view is UIControl, !view.isHidden, view.alpha > 0.01,
               view.bounds.width > 1, view.bounds.height > 1 {
                buttons.append(view)
                continue
            }
            queue.append(contentsOf: view.subviews)
        }
        // iOS 26 draws each button twice (the dock and the glass's copy over it): one per place
        var frames: [CGRect] = []
        for frame in buttons.map({ $0.convert($0.bounds, to: bar) }).sorted(by: { $0.midX < $1.midX }) {
            if let last = frames.last, abs(last.midX - frame.midX) < 8 {
                frames[frames.count - 1] = last.union(frame)
            } else {
                frames.append(frame)
            }
        }
        guard frames.count == count, index < count else { return nil }
        let layoutIndex = bar.effectiveUserInterfaceLayoutDirection == .rightToLeft ? count - 1 - index : index
        return frames[layoutIndex]
    }

    // MARK: The selection layer

    @available(iOS 18.0, *)
    func tabBarController(_ tabBarController: UITabBarController, shouldSelectTab tab: UITab) -> Bool {
        if let hub = hubIndex(), tabBarController.tabs.firstIndex(where: { $0 === tab }) == hub {
            onHubTap()
            return false
        }
        if let original, original.responds(to: #selector(UITabBarControllerDelegate.tabBarController(_:shouldSelectTab:))) {
            return original.tabBarController?(tabBarController, shouldSelectTab: tab) ?? true
        }
        if let controller = tab.viewController {
            return original?.tabBarController?(tabBarController, shouldSelect: controller) ?? true
        }
        return true
    }

    func tabBarController(_ tabBarController: UITabBarController,
                          shouldSelect viewController: UIViewController) -> Bool {
        if let hub = hubIndex(),
           let index = tabBarController.viewControllers?.firstIndex(of: viewController),
           index == hub {
            onHubTap()
            return false
        }
        return original?.tabBarController?(tabBarController, shouldSelect: viewController) ?? true
    }

    // Everything else goes to SwiftUI's delegate as before.
    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (original?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let original, original.responds(to: aSelector) { return original }
        return super.forwardingTarget(for: aSelector)
    }

    private static func findTabBarController() -> UITabBarController? {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                var queue: [UIViewController] = window.rootViewController.map { [$0] } ?? []
                while let controller = queue.popLast() {
                    if let tabs = controller as? UITabBarController { return tabs }
                    queue.append(contentsOf: controller.children)
                }
            }
        }
        return nil
    }
}

/// Profile held, or pressed and slid up: begins after a moment, or as soon as the finger heads for the
/// menu, then follows it. Lifted before that it fails, and the touch is a tap; slid sideways it fails
/// too, and the bar has its own drag.
final class DockHoldRecognizer: UIGestureRecognizer {
    private static let delay: TimeInterval = 0.22
    private var start: CGPoint = .zero
    private var timer: Timer?
    /// How far the finger is from where it went down.
    private(set) var distance: CGFloat = 0

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard numberOfTouches == 1, timer == nil, state == .possible, let touch = touches.first else {
            if state == .possible { state = .failed }
            return
        }
        start = touch.location(in: nil)
        distance = 0
        let timer = Timer(timeInterval: Self.delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.state == .possible else { return }
                self.state = .began
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let touch = touches.first else { return }
        let point = touch.location(in: nil)
        let dx = point.x - start.x, dy = point.y - start.y
        distance = hypot(dx, dy)
        switch state {
        case .possible:
            guard distance > 10 else { return }
            state = dy < 0 && abs(dy) > abs(dx) ? .began : .failed
        case .began, .changed: state = .changed
        default: break
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        state = state == .began || state == .changed ? .ended : .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        state = state == .began || state == .changed ? .cancelled : .failed
    }

    override func reset() {
        super.reset()
        timer?.invalidate()
        timer = nil
    }
}

/// Profile's hold put back on the dock whenever K comes back or the tab changes: iOS can rebuild the tab bar (back
/// from the background, a cover closing) after the few looks made when the tabs first appear, and the hold was gone
/// until the next sign-in (owner, 2026-12-12). `install` does nothing when it's already there.
private struct ProfileHoldReinstall: ViewModifier {
    let selectedTab: Int

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                HubTabInterceptor.shared.install()
            }
            .onChange(of: selectedTab) { _ in
                DispatchQueue.main.async { HubTabInterceptor.shared.install() }
            }
    }
}

/// `KasshiRoute`'s two notifications, in their own modifier for the type checker.
private struct KasshiLinkRoutes: ViewModifier {
    let open: () -> Void
    let closeFromLink: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .openKasshiLink)) { _ in open() }
            .onReceive(NotificationCenter.default.publisher(for: .closeKasshiLink)) { _ in closeFromLink() }
    }
}

/// A Hub section shown full screen while Kaspa Hub is off the dock (`sectionWithoutHub`).
/// Close sits in its own strip at the bottom, which the section's safe area makes room for, so a
/// step screen's Continue is laid out above it, never under it: floated over the top-right
/// corner, it covered each section's own button there (Usernames' How it works, Portfolio, Cold
/// Storage, the Explorer; audit 2026-12-01 L16). The strip steps aside while the keyboard is up,
/// so it doesn't ride the keyboard between a field and its Continue, and Kasshi has none: its own
/// X closes the cover (audit 2026-12-01-2 L34).
private struct NoHubSectionCover: View {
    let tab: AppTab
    let onClose: () -> Void
    @State private var keyboardUp = false

    init(tab: AppTab, onClose: @escaping () -> Void) {
        self.tab = tab
        self.onClose = onClose
    }

    private var showsCloseStrip: Bool { tab != .kasshi && !keyboardUp }

    var body: some View {
        AppTabContent(tab: tab, onClose: onClose)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if showsCloseStrip {
                    Button {
                        Haptics.impact(.light)
                        onClose()
                    } label: {
                        Label("Close", systemImage: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 18)
                            .frame(height: 40)
                            .background(Capsule().fill(.regularMaterial))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 6)
                    .padding(.bottom, 4)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                keyboardUp = true
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                keyboardUp = false
            }
    }
}
