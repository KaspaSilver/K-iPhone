import SwiftUI
import AVFoundation
import CoreData
@preconcurrency import UserNotifications
import UIKit

@main
struct KaChatApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var walletManager = WalletManager.shared
    // Not observed here: the scene body never reads them, and as @StateObjects every publish
    // (ChatService's above all) re-ran it (smoothness audit T5). Views still get them below.
    private var contactsManager: ContactsManager { .shared }
    private var chatService: ChatService { .shared }
    @StateObject private var settingsViewModel = SettingsViewModel()
    private var pushManager: PushNotificationManager { .shared }
    private var groupChatService: GroupChatService { .shared }
    @State private var isProcessingOutboundShare = false
    @State private var lastActiveResyncAt: Date?
    @State private var hasCompletedFirstActiveTransition = false
    /// Whether the app reached `.background` since it was last active. Control Center, the
    /// notification shade and Face ID only pass through `.inactive`: nothing was stopped, so the
    /// foreground block (the group catch-up's 2N+1 reads, the App Group writes) doesn't run
    /// again (audit 2026-11-27 B3). True at launch, so the first activation runs it.
    @State private var backgroundedSinceActive = true
    @Environment(\.scenePhase) private var scenePhase

    /// Below this, becoming active again skips the heavier resync work (node pool reconnect
    /// sweep, catch-up sync) - only things that must run every single time
    /// regardless of how brief the background interval was (e.g. resuming a UTXO subscription
    /// that's unconditionally paused on every backgrounding) still do. Without this, quickly
    /// backgrounding and resuming (e.g. glancing at the app switcher for a second) re-fired this
    /// whole battery of MainActor-hopping tasks on every return, competing with the user's own
    /// taps for the MainActor's serial queue right as they started navigating - reading as
    /// laggy "surfing around" immediately after a quick resume.
    private let activeResyncDebounce: TimeInterval = 15

    init() {
        // First, so a crash anywhere after it is kept for Diagnostics.
        CrashCapture.start()
        // A Testnet/Mainnet switch chosen in Settings takes effect here, before any service
        // reads the settings, so the whole app starts on one network (IOS-002).
        PendingNetworkSwitch.applyAtLaunch()
        #if DEBUG
        MultisigSelfTest.runIfAsked()
        KaspaGiftSelfTest.runIfAsked()
        InviteSelfTest.runIfAsked()
        GiftRequestSelfTest.runIfAsked()
        WaitingPeriodSelfTest.runIfAsked()
        InheritanceSelfTest.runIfAsked()
        MultiSendSelfTest.runIfAsked()
        QuantumSafeSelfTest.runIfAsked()
        #endif
        // Warm up audio session and crypto on background thread to avoid first-interaction lag
        Task.detached(priority: .utility) {
            await Self.warmUp()
        }
        // K has no Nextcloud of its own since 5.6: a login left from before is revoked on its server, then forgotten.
        NextcloudRetirement.run()
        // People shown as their address are asked again for a .kachat name, once a minute.
        KachatNamesRegistry.shared.startUnnamedIdentitySweep()
        // The Appearance setting on every window from the first one on, not from the first
        // screen's onAppear (see `WindowAppearance`).
        WindowAppearance.install(AppSettings.load().appearance)
        // K's language's direction on every UIKit window from the first one on (audit 2026-12-10-3 M7)
        WindowAppearance.setLanguage(AppSettings.load().language)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(walletManager)
                .environmentObject(contactsManager)
                .environmentObject(chatService)
                .environmentObject(settingsViewModel)
                .environmentObject(pushManager)
                .environmentObject(groupChatService)
                .onAppear {
                    ChatService.shared.settingsViewModel = settingsViewModel
                    // the same handler for screens presented outside this view (`TopSheet`, `PanelQuestionLayer`) and
                    // for `openAnywhere`'s own schemes (audit 2026-12-10-7 Links)
                    KaChatLinkRouter.rootOpenURL = OpenURLAction { url in openURLInApp(url) }
                    KaChatLinkRouter.handleOwnLink = { url in handleIncomingURL(url) }
                    applyWindowAppearanceOverride()
                    if #available(iOS 16.0, macCatalyst 16.0, *) {
                        KaChatShortcutsProvider.updateAppShortcutParameters()
                    }
                }
                .onChange(of: walletManager.currentWallet?.publicAddress) { newValue in
                    guard newValue != nil else { return }
                    Task {
                        await processPendingOutboundShareIfNeeded()
                    }
                }
                .onOpenURL { url in
                    handleIncomingURL(url)
                }
                // Every `openURL` in K's views (a `Link`, a "View in Explorer"): K's own links and Kasshi open here,
                // never through iOS, where another app could claim `kachat:` (S-L3); the rest as before.
                .environment(\.openURL, OpenURLAction { url in openURLInApp(url) })
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    // Universal links (https://share.kdigitalfreedom.app/u/<address>) - same router.
                    if let url = activity.webpageURL {
                        handleIncomingURL(url)
                    }
                }
                // Settings > Appearance > Theme: System, Light or Dark (owner, 2026-12-10; K was dark only from
                // 2026-12-03). `WindowAppearance` puts the same on every UIKit window.
                .preferredColorScheme(settingsViewModel.settings.appearance.colorScheme)
                .onChange(of: settingsViewModel.settings.appearance) { _ in
                    applyWindowAppearanceOverride()
                }
                .environment(\.locale, settingsViewModel.settings.language.locale ?? .autoupdatingCurrent)
                // Arabic, Persian and Hebrew lay out right to left at once, not after a relaunch (audit 2026-12-10-3 M7)
                .environment(\.layoutDirection, settingsViewModel.settings.language.layoutDirection)
                .onChange(of: settingsViewModel.settings.language) { language in
                    WindowAppearance.setLanguage(language)
                }
        }
        .onChange(of: scenePhase) { newPhase in
            handleScenePhaseChange(to: newPhase)
        }
    }

    /// `.preferredColorScheme` only themes SwiftUI content — the UIKit layer underneath (the
    /// window background visible around sheet-presentation edges, the keyboard, share sheets,
    /// UIKit pickers) still follows the DEVICE appearance. Overriding the windows' interface style
    /// makes the whole window chrome match.
    private func applyWindowAppearanceOverride() {
        WindowAppearance.set(settingsViewModel.settings.appearance)
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                // The tab bar kept the OLD theme's colours after a switch until the app was
                // relaunched: UIKit caches its resolved appearance. Re-applying it forces the repaint.
                Self.refreshTabBars(in: window.rootViewController)
            }
        }
    }

    private static func refreshTabBars(in root: UIViewController?) {
        guard let root else { return }
        var queue: [UIViewController] = [root]
        while let controller = queue.popLast() {
            if let tabs = controller as? UITabBarController {
                // Copies of the bar's own appearances, put back: a repaint without changing its style (a default
                // background replaced the dock's look until the next sign-in, audit 2026-12-10-2 L14).
                let standard = tabs.tabBar.standardAppearance.copy()
                let scrollEdge = tabs.tabBar.scrollEdgeAppearance?.copy()
                tabs.tabBar.standardAppearance = standard
                tabs.tabBar.scrollEdgeAppearance = scrollEdge
                tabs.tabBar.setNeedsLayout()
                tabs.tabBar.layoutIfNeeded()
            }
            queue.append(contentsOf: controller.children)
            if let presented = controller.presentedViewController { queue.append(presented) }
        }
    }

    @MainActor
    private func handleScenePhaseChange(to newPhase: ScenePhase) {
        // No privacy cover in the App Switcher (owner's call, 2026-11-15): the app shows as it is.
        switch newPhase {
        case .background:
            backgroundedSinceActive = true
            // Persist any debounced message draft immediately so it survives termination.
            ChatService.shared.flushPendingDraftSave()
            // The icon and the extension's count leave in step: pushes add to that count from here
            // (audit 2026-11-27 L11).
            if WalletManager.shared.currentWallet != nil {
                AppTabBadge.applyIconCount(AppTabBadge.appIconCount, force: true)
            }
            // No indexer sweeping while backgrounded - the push / background fetch paths own that.
            ChatService.shared.stopForegroundContactSweep()
            ChatService.shared.stopActiveChatPollForBackground()
            GroupChatService.shared.stopLivePolling()
            ContactsManager.shared.stopProfileRescans()
            // KaPosts' in-app activity poller runs only while the app is active.
            KaPostsNotificationService.shared.stop()
            // A send on hold: a wake-up for when it can leave, and its reminder as the settings are now.
            if WalletManager.shared.currentWallet != nil {
                WaitingPeriodManager.shared.remindAll(again: true)
                BackgroundTaskManager.shared.scheduleBackgroundFetch()
            }
            // Sync contacts to shared container for notification extension
            SharedDataManager.syncContactsForExtension()
            SenderPictureSync.shared.syncNow()
            SharedDataManager.syncWalletAddressForExtension()
            SharedDataManager.syncNotificationSettingsForExtension()
            let pushMode = settingsViewModel.settings.notificationMode == .remotePush
            if pushMode {
                ChatService.shared.pauseUtxoSubscriptionForRemotePush()
            }
            // The node pool too (audit 2026-11-25 B3): discovery and probing pause, the block
            // stream is stopped on the wire, and in push mode the idle connections close. After
            // the UTXO pause above, so the primary it unsubscribed is one of the idle ones.
            // Called in line, not in a Task: it marks the phase before anything awaits and runs
            // its steps after the last phase change's, so a quick return to the foreground can't
            // be undone by a late background step (audit 2026-11-25 N2).
            NodePoolService.shared.enterBackground(pushMode: pushMode)
            // Flush any pending read status updates to the store before backgrounding
            appDelegate.beginBackgroundFlushIfNeeded()
            // And the messages themselves: a debounced save could otherwise die with the app.
            ChatService.shared.flushMessageStoreForBackground()
            // Flush a debounced chat-list snapshot write now too, rather than leaving it for a
            // 300ms timer that iOS could suspend the process before firing. Only when one is
            // pending, and off the main thread, inside the background task begun above (audit
            // 2026-12-01 L23).
            ChatService.shared.flushPendingChatListSnapshotForBackground()
            // the push extension's Message Requests lists, for the account signed in now (audit 2026-12-05 M6)
            ChatService.shared.shareChatRequestsWithExtension()
            // Checkpoint WAL when going to background to reduce file size
            MessageStore.shared.checkpointWAL()
            // Give the async saves above a moment to actually land before releasing the
            // background task, since iOS can suspend the process as soon as it ends.
            // Only this backgrounding's task: a quick back-and-forth begins a second one, which
            // the first one's timer must not end early (audit 2026-12-01 L28).
            let flushTask = appDelegate.currentBackgroundFlushTaskId
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                appDelegate.endBackgroundFlush(flushTask)
            }
        case .active:
            LaunchTrace.mark("scene active")
            let cameFromBackground = backgroundedSinceActive
            backgroundedSinceActive = false
            guard cameFromBackground else {
                // Back from `.inactive` only: every poll and stream kept running. Just what the
                // extensions may have left meanwhile.
                Task { await pushManager.processPendingMessages() }
                Task { await processPendingOutboundShareIfNeeded() }
                return
            }
            // Pushes changed the icon's number while the app was away: the next count is put
            // on it whatever this run put there before (`AppTabBadge.applyIconCount`).
            AppTabBadge.forgetAppliedIconCount()
            ChatService.shared.scheduleBadgeUpdate()
            // Mentions from rooms you haven't joined that came while K was away: into the bell.
            UNUserNotificationCenter.current().getDeliveredNotifications { notes in
                // the ones K keeps quiet have nothing to say: they go (audit 2026-12-26 M1)
                let isQuiet: (UNNotification) -> Bool = { ($0.request.content.userInfo["k_quiet"] as? Bool) == true }
                let quiet = notes.filter(isQuiet).map(\.request.identifier)
                if !quiet.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: quiet) }
                let rooms = notes.filter { !isQuiet($0) && $0.request.content.threadIdentifier.hasPrefix("broadcast:") }
                guard !rooms.isEmpty else { return }
                Task { @MainActor in
                    for note in rooms {
                        PublicChatService.shared.recordMentionPush(note.request.content, identifier: note.request.identifier)
                    }
                }
            }
            // Cancel background fetch when app becomes active (we'll poll normally)
            BackgroundTaskManager.shared.cancelBackgroundFetch()
            // The node pool's discovery and block stream, paused in the background (audit
            // 2026-11-25 B3); the subscription comes back through the usual reconnect path.
            // In line, as `enterBackground` above (audit 2026-11-25 N2).
            NodePoolService.shared.enterForeground()
            // Foreground 1:1 indexer sweep (defense-in-depth next to the utxosChanged push and the
            // app-active catch-up sync below). No-op when no wallet is loaded yet - startPolling()
            // starts it once the wallet/store are ready.
            ChatService.shared.startForegroundContactSweep()
            // And the 2s open-chat poll, if a conversation was open when we went to background.
            ChatService.shared.resumeActiveChatPollIfNeeded()
            // The .kachat registry, for name lookups and the market.
            Task { @MainActor in await KachatNamesRegistry.shared.refreshIfStale() }
            // .kachat registrations in flight (testnet only; no-op on mainnet) resume after a
            // relaunch: commit -> wait -> register continues by itself, and a claim still in
            // progress brings its half sheet back up once (`KachatRegistrationPresenter`), as in KaPay.
            KachatNamesActions.shared.resume()
            // Group traffic from the indexer while the app is open (block stream as fallback).
            GroupChatService.shared.startLivePolling()
            ContactsManager.shared.startProfileRescans()
            // KaPosts activity (likes, replies, quotes on your posts), while the app is active.
            KaPostsNotificationService.shared.start()

            // Keep the Share Extension's data sources fresh on activation too - previously
            // contacts synced only on .background, so a fresh install that had never
            // backgrounded showed an empty contact list in the share sheet.
            SharedDataManager.syncContactsForExtension()
            SharedDataManager.syncWalletAddressForExtension()

            let isFirstActiveTransition = !hasCompletedFirstActiveTransition
            hasCompletedFirstActiveTransition = true
            // On cold launch specifically, every cache (KNS avatars, message-preview parsing,
            // image decoding) is empty, node pool/catch-up sync all kick off at once,
            // and the user is most likely to immediately start navigating around (e.g. opening a
            // chat and coming right back out) - all of that is MainActor-bound work (every
            // service here is @MainActor), so it directly competes with the user's own taps and
            // the chat list's own first-render work for the main thread's attention, which showed
            // up as a real freeze/black-screen specifically right after launch, getting harder to
            // reproduce once things warmed up. This grace period doesn't skip any of the sync
            // work below, just lets the very first render settle before it starts contending for
            // the main thread.
            let coldStartGraceNanos: UInt64 = isFirstActiveTransition ? 2_000_000_000 : 0

            let shouldRunHeavyResync = lastActiveResyncAt.map {
                Date().timeIntervalSince($0) > activeResyncDebounce
            } ?? true
            if shouldRunHeavyResync {
                lastActiveResyncAt = Date()
                // A batch of gRPC connections can die silently while backgrounded/asleep (the OS
                // tears down sockets, and the stream-completion callback that would normally
                // self-reconnect can be suspended along with the rest of the app) - reconnect any
                // that are dead right now instead of waiting for the next request to lazily discover
                // and fix just that one endpoint.
                Task {
                    if coldStartGraceNanos > 0 {
                        try? await Task.sleep(nanoseconds: coldStartGraceNanos)
                    }
                    await NodePoolService.shared.reconnectStaleConnections()
                }
            }
            // Process any messages decrypted by notification extension
            Task {
                await pushManager.processPendingMessages()
            }
            Task {
                await processPendingOutboundShareIfNeeded()
            }
            // Sync messages that may have arrived while backgrounded
            if shouldRunHeavyResync {
                Task {
                    if coldStartGraceNanos > 0 {
                        try? await Task.sleep(nanoseconds: coldStartGraceNanos)
                    }
                    // Run catch-up sync with push-reliability gating.
                    await ChatService.shared.maybeRunCatchUpSync(trigger: .appActive)
                }
                // Own-address receive catch-up: diff spending balances against the
                // persisted baseline and notify for external receipts that landed while away
                // (internally debounced; first run only seeds the baseline).
                Task {
                    if coldStartGraceNanos > 0 {
                        try? await Task.sleep(nanoseconds: coldStartGraceNanos)
                    }
                    await AddressActivityNotifier.shared.runCatchUpIfNeeded()
                }
            }
            // Group catch-up (including "you were added to a group" control messages) runs on
            // EVERY foreground, NOT gated by the heavy-resync debounce above - otherwise a group
            // you were just added to on another device would not appear until the debounce window
            // elapsed and the app was re-activated. It is a cheap, cursor-based single round trip
            // that runs in its own task, so a newly-joined group appears within ~1 network hop.
            Task {
                await GroupChatService.shared.performCatchUpSync()
            }
            if settingsViewModel.settings.notificationMode == .remotePush {
                Task {
                    await ChatService.shared.resumeUtxoSubscriptionForRemotePush()
                }
                pushManager.refreshRegistrationIfNeeded()
            }
            SharedDataManager.syncWalletAddressForExtension()
            SharedDataManager.syncNotificationSettingsForExtension()
            SharedDataManager.syncGroupsForExtension()
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    /// The root `openURL`: Kasshi in K's browser, K's own links in-process, the web and email to iOS, nothing else
    /// (a profile's `shortcuts://` or `tel:` link stays inert, as `openAnywhere`; audit 2026-12-10-7 K1).
    private func openURLInApp(_ url: URL) -> OpenURLAction.Result {
        if KasshiRoute.open(url) { return .handled }
        let scheme = url.scheme?.lowercased() ?? ""
        // `kachat://share` is the share extension's alone, never content's (as `openAnywhere`)
        if url.host?.lowercased() == "share", scheme == "kachat" { return .discarded }
        if KaChatLinkRouter.ownSchemes.contains(scheme) || KaChatInternalLink.parse(url) != nil {
            handleIncomingURL(url)
            return .handled
        }
        guard KaChatLinkRouter.isSafeExternalLink(url) else {
            AppLog.log("[Links] refused to open a %@ link", url.scheme ?? "schemeless")
            return .discarded
        }
        return .systemAction
    }

    private func handleIncomingURL(_ url: URL) {
        // K's own Explorer (the K Explorer setting's links): the transaction or address there
        if let route = ExplorerDeepLink.route(from: url) {
            ExplorerDeepLink.open(route)
            return
        }
        // Every in-app target link - profiles and payment requests, in both their
        // `kachat://` and `https://share.kdigitalfreedom.app/...` forms - is parsed and validated in
        // ONE place (`KaChatInternalLink.parse`) and routed through ONE place
        // (`KaChatLinkRouter.open`), shared with the in-chat preview cards so a tapped card and
        // a tapped system link can never diverge.
        if let link = KaChatInternalLink.parse(url) {
            // KaPosts' Chat button: a profile link that asks for the chat (`?chat=1`) opens the
            // 1:1 chat itself rather than User Info. Older KaChat versions ignore the query and
            // show User Info, so KaPosts can send it to everyone.
            // Only for someone already known (a contact or a chat): `openChat` saves the contact
            // and the chat, and a saved contact skips Message Requests and Who Can Message You?
            // in the push extension, so a link from anywhere mustn't do that for a stranger.
            // A stranger's link opens User Info, where Open Chat is one tap (audit 2026-11-24 #20).
            if case .profile(let address) = link, KaChatLinkRouter.asksForChat(url),
               KaChatLinkRouter.isKnownChatPartner(address) {
                KaChatLinkRouter.openChat(address: address)
            } else {
                KaChatLinkRouter.open(link)
            }
            return
        }

        // KaPost's and KaPay's other links (their schemes are registered here since they retired,
        // 2026-11-21): a pre-written post opens the KaPosts composer, the market the .kachat tab's
        // Marketplace page.
        if let text = KaChatInternalLink.composeText(from: url) {
            KaPostsDeepLink.pendingComposeText = text
            NotificationCenter.default.post(name: .openKaPost, object: nil, userInfo: [:])
            return
        }
        if KaChatInternalLink.isMarketLink(url) {
            KachatDeepLink.pendingMarketplace = true
            NotificationCenter.default.post(name: .openKachatName, object: nil)
            return
        }

        // A KaPlay bot challenge (`kachatchess://bot/...`, registered here since KaPlay retired):
        // the game opens here, in the Games tab.
        if ChessBotLinks.challenge(from: url) != nil {
            ChessBotLinks.open(url)
            return
        }
        // An arcade score challenge (`kachatarcade://snake?score=...`, ARCADE.md): KaPlay opens the game.
        if ArcadeChallenge(url: url) != nil {
            ArcadeLinkRouter.open(url)
            return
        }

        guard url.scheme?.lowercased() == "kachat" else { return }

        guard url.host?.lowercased() == "share",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let shareId = components.queryItems?.first(where: { $0.name == "id" })?.value,
              !shareId.isEmpty else {
            return
        }

        Task {
            await processPendingOutboundShareIfNeeded()
        }
    }

    /// Drains the Share Extension's outbound queue. Auto-send shares (composed and confirmed in
    /// the extension's quick-reply popup) are delivered on-chain IMMEDIATELY, with no user
    /// interaction - the extension's confirmation screen already promised "sends the moment
    /// KaChat opens". Pre-fill shares ("Edit in KaChat instead") stage the content in the chat
    /// composer. Runs on every activation and on the kachat://share deep link, so the queue is
    /// processed whether or not the extension's best-effort app-open worked.
    @MainActor
    private func processPendingOutboundShareIfNeeded() async {
        guard !isProcessingOutboundShare else { return }
        guard walletManager.currentWallet != nil else { return }

        isProcessingOutboundShare = true
        defer { isProcessingOutboundShare = false }

        SharedDataManager.pruneOutboundShares()
        // Oldest first so multiple queued messages to the same contact arrive in the order the
        // user shared them. The deep-linked share id (if any) is just one of these; processing
        // the whole queue also covers shares from earlier failed app-open attempts.
        let shares = SharedDataManager.getOutboundShares().sorted { $0.createdAtMs < $1.createdAtMs }
        guard !shares.isEmpty else { return }
        // a wallet-only account has no chats: said, never taken for sent (audit 2026-12-16 WO-3)
        if WalletOnly.isOn {
            shares.forEach { SharedDataManager.removeOutboundShare(id: $0.id) }
            AccountKind.sayNotHere()
            return
        }

        // whoever is signed in now sends them: a switch mid-way leaves the rest (audit 2026-12-31-2 L)
        guard let owner = walletManager.currentWallet?.publicAddress else { return }
        for share in shares {
            guard walletManager.currentWallet?.publicAddress == owner else { return }
            let cleanedText = share.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard share.hasSendableContent else {
                SharedDataManager.removeOutboundShare(id: share.id)
                continue
            }
            // Made while another account was signed in (or signed out): sending it from this one
            // would message that account's contact from this address. It's dropped, not sent.
            if let madeBy = share.walletAddress, !WalletManager.isSameAccount(madeBy, owner) {
                AppLog.log("[Share] Dropped a share made under another account")
                SharedDataManager.removeOutboundShare(id: share.id)
                continue
            }

            let contact = contactsManager.getContact(byAddress: share.contactAddress)
                ?? contactsManager.getOrCreateContact(address: share.contactAddress)

            chatService.pendingChatNavigation = share.contactAddress

            if share.autoSend {
                // Land in the chat so the user watches the queued message send for real -
                // pending bubble, delivery state, the works.
                NotificationCenter.default.post(
                    name: .openChat,
                    object: nil,
                    userInfo: ["contactAddress": share.contactAddress]
                )
                // Off the queue before anything is sent: a kill after the submit but before the removal sent it
                // again on the next launch. The photo is read first, since removing the share deletes its file; a
                // failure stages what didn't go in the composer below (audit 2026-12-10-3 L6).
                let sharedImageData: Data? = share.image
                    .flatMap { SharedDataManager.outboundShareImageFileURL(for: $0) }
                    .flatMap { try? Data(contentsOf: $0) }
                SharedDataManager.removeOutboundShare(id: share.id)
                // one in its chat is there to retry, or may have gone: never staged as well, or it could go twice (audit 2026-12-31-2 L)
                var textShown = false
                var photoShown = false
                do {
                    if !cleanedText.isEmpty {
                        try await chatService.sendMessage(to: contact, content: cleanedText, owner: owner, onShown: { textShown = true })
                    }
                    if share.image != nil {
                        guard let sharedImageData else {
                            throw KasiaError.networkError("Could not locate shared image")
                        }
                        try await sendSharedImage(data: sharedImageData, to: contact, owner: owner, onShown: { photoShown = true })
                    }
                } catch {
                    AppLog.log("[Share] Auto-send failed for %@: %@",
                          String(share.contactAddress.suffix(10)),
                          error.localizedDescription)
                    guard walletManager.currentWallet?.publicAddress == owner else { return }
                    // Don't lose what didn't go: fall back to staging it in the chat's composer
                    // so the user can retry with one tap.
                    if !cleanedText.isEmpty && !textShown {
                        addToDraft(cleanedText, for: share.contactAddress)
                    }
                    if let imageData = sharedImageData, !photoShown {
                        chatService.stagePendingShareImage(imageData, for: share.contactAddress)
                    }
                    // The chat is already open from the post above, and only reads the composer
                    // pre-fill while handling this notification.
                    NotificationCenter.default.post(
                        name: .openChat,
                        object: nil,
                        userInfo: ["contactAddress": share.contactAddress]
                    )
                }
            } else {
                // Pre-fill path: land the user in the chat with the shared content staged in the
                // composer. Draft + image must be staged BEFORE posting .openChat - the notification
                // is delivered synchronously and ChatDetailView reads both while handling it.
                if !cleanedText.isEmpty {
                    addToDraft(cleanedText, for: share.contactAddress)
                }
                if let image = share.image,
                   let fileURL = SharedDataManager.outboundShareImageFileURL(for: image),
                   let imageData = try? Data(contentsOf: fileURL) {
                    chatService.stagePendingShareImage(imageData, for: share.contactAddress)
                }
                NotificationCenter.default.post(
                    name: .openChat,
                    object: nil,
                    userInfo: ["contactAddress": share.contactAddress]
                )
            }

            SharedDataManager.removeOutboundShare(id: share.id)
        }
    }

    /// Shared text goes after what's typed in the chat already, never in its place; an edit under way ends, or the shared text
    /// would go out as part of it (audit 2026-12-31-2 L).
    @MainActor
    private func addToDraft(_ text: String, for address: String) {
        var typed = chatService.draft(for: address)
        if chatService.editing(in: address) != nil {
            chatService.cancelEditing()
            typed = TextBeforeEdit.take(in: address)
        }
        typed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        chatService.setDraft(typed.isEmpty || typed == text ? text : typed + "\n" + text, for: address)
    }

    private func sendSharedImage(data imageData: Data, to contact: Contact, owner: String,
                                 onShown: @escaping @MainActor () -> Void) async throws {
        guard let uiImage = UIImage(data: imageData) else {
            throw KasiaError.networkError("Shared image could not be decoded")
        }

        // Sent straight from the share sheet, with no quality sheet to ask: Low (up to 0.1 KAS).
        let preparedImage = try await Task.detached(priority: .userInitiated) {
            try ImagePrep.prepareForTier(uiImage, tier: .low, forGroup: false)
        }.value
        try await chatService.sendImage(
            to: contact,
            imageData: preparedImage.data,
            fileName: preparedImage.fileName,
            mimeType: preparedImage.mimeType,
            owner: owner,
            onShown: onShown
        )
    }

    /// Pre-initialize heavy components to avoid lag on first user interaction
    private static func warmUp() async {
        // No audio category at launch (audit 2026-11-25 B8): `VoicePlaybackCoordinator` sets
        // `.playback` right before each play and every recorder `.playAndRecord` right before
        // recording, each handing the session back afterwards. A launch-time playAndRecord + HFP
        // category held the route for the whole session.

        // Warm up crypto library with dummy operation
        let dummyKey = Data(repeating: 0x01, count: 32)
        _ = try? KasiaCipher.encrypt("warmup", recipientPublicKey: dummyKey)
    }
}

// MARK: - App Delegate for Notification and Background Task Handling
class AppDelegate: UIResponder, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private var backgroundFlushTaskId: UIBackgroundTaskIdentifier = .invalid

    /// Orientation policy per device: iPhone is hard-locked to portrait; iPad may rotate to any
    /// orientation. This is the authoritative runtime source for supported orientations (it
    /// overrides the Info.plist keys), so iPhone never rotates into landscape regardless of the
    /// device's rotation lock setting, while iPad follows the device as usual.
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .portrait
    }

    /// Requests a few extra seconds of background execution time so the debounced read-marker
    /// and snapshot writes triggered on backgrounding (both `context.perform`, not
    /// `performAndWait`, so they return before the save actually lands) get a chance to complete
    /// before iOS can suspend the process. Without this, backgrounding right after reading a chat
    /// can lose that write, resurrecting a stale "unread" position and wrong scroll anchor the
    /// next time the chat is opened.
    func beginBackgroundFlushIfNeeded() {
        endBackgroundFlushIfNeeded()
        backgroundFlushTaskId = UIApplication.shared.beginBackgroundTask(withName: "ReadStatusFlush") { [weak self] in
            self?.endBackgroundFlushIfNeeded()
        }
    }

    func endBackgroundFlushIfNeeded() {
        guard backgroundFlushTaskId != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundFlushTaskId)
        backgroundFlushTaskId = .invalid
    }

    /// The flush task running now (`.invalid` when none), for a delayed end that must end only
    /// the task it was scheduled for.
    var currentBackgroundFlushTaskId: UIBackgroundTaskIdentifier { backgroundFlushTaskId }

    /// Ends `taskId` if it is still the running flush task; a newer one is left alone (audit
    /// 2026-12-01 L28).
    func endBackgroundFlush(_ taskId: UIBackgroundTaskIdentifier) {
        guard taskId != .invalid, taskId == backgroundFlushTaskId else { return }
        endBackgroundFlushIfNeeded()
    }

    /// No third-party keyboards anywhere in the app, as in KaPost and KaPay: the 12 or 24 words,
    /// the passphrase and the NFC card PIN are typed on the system keyboard, so a keyboard with
    /// Full Access never sees them. They're offered the system's.
    func application(_ application: UIApplication, shouldAllowExtensionPointIdentifier extensionPointIdentifier: UIApplication.ExtensionPointIdentifier) -> Bool {
        extensionPointIdentifier != .keyboard
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        Task.detached(priority: .utility) { CacheManager.sweepStaleTempFiles() }
        Task.detached(priority: .utility) { RetiredFeatureCleanup.runOnce() }
        Task { await RetiredFeatureCleanup.runOnceV2() }
        RetiredFeatureCleanup.runOnceV3()
        RetiredFeatureCleanup.runOnceV4()
        RetiredFeatureCleanup.runOnceV5()
        // the keyboard's height from the first one shown, for the fee and Send KAS panels anywhere (audit 2026-12-08 L7)
        Task { @MainActor in KeyboardHeightMemory.start() }
        // Set notification delegate to handle foreground notifications
        UNUserNotificationCenter.current().delegate = self
        registerNotificationCategories()

        // Register background task handler
        BackgroundTaskManager.shared.registerBackgroundTasks()

        // The notification extension's copy of the notification switches is refreshed on every
        // launch, so an app update can never leave it stale or missing.
        SharedDataManager.syncNotificationSettingsForExtension()

        // Security hygiene: wipe the legacy plaintext shared-secret blob older releases left
        // in the App Group plist (see SharedDataManager.purgeLegacySharedSecretsIfPresent).
        SharedDataManager.purgeLegacySharedSecretsIfPresent()

        // No keyboard warm-up: it showed and hid the real keyboard at every launch, background
        // launches included (audit 2026-12-10-4 L7).

        return true
    }

    // MARK: - APNs Token Handling

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in
            PushNotificationManager.shared.didRegisterForRemoteNotifications(deviceToken: deviceToken)
        }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in
            PushNotificationManager.shared.didFailToRegisterForRemoteNotifications(error: error)
        }
    }

#if targetEnvironment(macCatalyst)
    func applicationDidBecomeActive(_ application: UIApplication) {
        ensureMainWindow(application)
    }

    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }

        // Replace Close Window (Cmd+W) with Hide Window to keep the scene alive.
        // This avoids a full scene rebuild when the user clicks the dock icon.
        let hideCommand = UIKeyCommand(
            title: AppLocalization.string("Hide Window"),
            action: #selector(hideActiveWindow),
            input: "W",
            modifierFlags: .command
        )
        let menu = UIMenu(title: "", options: .displayInline, children: [hideCommand])
        builder.replace(menu: .close, with: menu)
    }

    @objc func hideActiveWindow() {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                window.isHidden = true
            }
        }
    }

    private func ensureMainWindow(_ application: UIApplication) {
        // First: try to unhide any hidden windows in connected scenes (instant)
        for scene in application.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            let hiddenWindows = windowScene.windows.filter { $0.isHidden }
            if !hiddenWindows.isEmpty {
                for window in hiddenWindows {
                    window.isHidden = false
                    window.makeKeyAndVisible()
                }
                return
            }
            // Scene is connected and has visible windows — nothing to do
            if !windowScene.windows.isEmpty { return }
        }

        // No connected scene with windows — reactivate an existing session
        // (faster than creating a brand new one with nil)
        UIApplication.shared.requestSceneSessionActivation(
            application.openSessions.first,
            userActivity: nil,
            options: nil,
            errorHandler: nil
        )
    }
#endif

    // Show notifications even when app is in foreground
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let userInfo = notification.request.content.userInfo
        let answer = completionHandler
        Task { @MainActor in
            // Kaspa received shows as K's own banner, its sound as before (owner, 2026-12-25)
            let completionHandler: (UNNotificationPresentationOptions) -> Void = { options in
                let isOurs = options.contains(.banner) && ReceivedBanner.shared.takesOver(notification)
                answer(isOurs ? options.subtracting(.banner) : options)
            }
            let sender = userInfo["sender"] as? String
            let ourAddress = WalletManager.shared.currentWallet?.publicAddress
            let activeAddress = ChatService.shared.activeConversationAddress
            let threadId = notification.request.content.threadIdentifier
            let settings = AppSettings.load()
            // A Received KAS push the app sees is remembered, so the catch-up never posts a second
            // "Received" for its tx once it has left Notification Center (audit 2026-11-24
            // notifications). The indexer now sends it with mutable-content, so the extension
            // records it too; this covers one that came without.
            let isAddressActivityPush = (userInfo["type"] as? String) == "address_activity"
            if isAddressActivityPush, let txId = userInfo["tx_id"] as? String {
                InAppBanner.notePushArrived(txId)
            }
            // A room or group push reached the phone: that kind's push works (audit 2026-11-29,
            // `PushKindReliability`; pushes that came while K was away are in the extension's
            // ledger, which the passes check).
            let pushKind = userInfo["type"] as? String
            if threadId.hasPrefix("broadcast:") {
                // a room push's collapse id is its message's txid
                PushKindReliability.rooms.notePush(txId: InAppBanner.txId(of: notification))
            } else if threadId.hasPrefix("group:") || pushKind == "group_message" {
                PushKindReliability.groups.notePush(txId: userInfo["tx_id"] as? String)
            }
            // Notifications off in K: nothing shows, whatever the kind. Rooms and KaPost didn't
            // check it at all, and the server can still send until the registration update lands.
            // The app's own banners already checked their settings before posting (audit
            // 2026-11-24 notifications).
            guard settings.notificationsEnabled else {
                completionHandler([])
                return
            }
            // A Received KAS push for an address that no longer notifies (its switch, its Cold
            // Storage account's, or Address Activity turned off since the registration): the
            // push service can still send until the update lands (audit 2026-11-24 notifications).
            if isAddressActivityPush {
                let address = (userInfo["address"] as? String)?.lowercased() ?? ""
                let watched = Set(AddressActivityNotifier.shared.pushWatchOnlyAddresses().map { $0.lowercased() })
                guard watched.contains(address) else {
                    completionHandler([])
                    return
                }
            }
            // KaPosts and Public Chats (back since 2026-11-21, as in KaPost).
            // one the extension keeps quiet: nothing of it shows while K is open (audit 2026-12-26 M1)
            let isQuiet = (userInfo["k_quiet"] as? Bool) == true
            if threadId.hasPrefix("kaposts") || threadId.hasPrefix("broadcast:") {
                // A room push while open: the message lands in the room and the Chats list
                // first, then the banner (at most 4 s later), never the other way round.
                if threadId.hasPrefix("broadcast:"),
                   UIApplication.shared.applicationState == .active,
                   let room = KaChatInternalLink.normalizeAndValidateChannel(String(threadId.dropFirst("broadcast:".count))) {
                    await PublicChatService.shared.fetchBeforePushBanner(
                        channel: room,
                        // a room push's collapse id is its message's txid (no `tx_id` key)
                        txId: InAppBanner.txId(of: notification)
                    )
                }
                if isQuiet {
                    if threadId == "kaposts" { KaPostsNotificationService.shared.pollSoon() }
                    completionHandler([])
                    return
                }
                completionHandler(Self.kaPostsOrRoomPresentation(notification, settings: settings))
                return
            }
            let contactAddress = sender ?? (!threadId.isEmpty ? threadId : nil)
            let contact = contactAddress.flatMap { ContactsManager.shared.getContact(byAddress: $0) }
            let isActiveConversation = activeAddress != nil &&
                (activeAddress == sender || (!threadId.isEmpty && activeAddress == threadId))
            // Group push's threadIdentifier is "group:<groupId>" (see NotificationService.swift's
            // handleGroupPush) - mirrors the 1:1 check above using GroupChatService's own
            // currently-open-group tracking (GroupChatDetailView's .task/.onDisappear), which
            // already existed for the read-state auto-mark but was never consulted here.
            let isActiveGroup = threadId.hasPrefix("group:") &&
                GroupChatService.shared.activeGroupId == String(threadId.dropFirst("group:".count))
            // The remote push is the only banner source: the app posts none of its own for the
            // messages, group traffic, rooms and KaPost activity it discovers itself (the same
            // message used to arrive as two differently-worded banners). Discovery still runs;
            // rooms the push server does not index, and anything the push service misses,
            // notify nothing - on purpose. The one rule here is about the reader: no banner for
            // the chat they are looking at.

            // Message Requests: the extension already decided (one "New message request", then
            // silence; nothing from a blocked address) - a push it emptied must not surface as a
            // blank banner, and a pending request's or blocked sender's message never rings.
            let content = notification.request.content
            let emptiedByExtension = isQuiet || (content.title.isEmpty && content.body.isEmpty)
            // A group push the notification extension never reworded (it timed out, or didn't
            // run) still has the server's raw text: the sender's address and "New group message",
            // even for a member accepting an invite, which isn't a message at all. While K is
            // open it banners the group messages it reads itself (`postInAppBanner`), so the raw
            // push is never shown (2026-11-24).
            let pushType = userInfo["type"] as? String
            let rawGroupPush = (pushType == "group_message" || pushType == "group_control")
                && !content.threadIdentifier.hasPrefix("group:")
                && content.threadIdentifier != "message_requests"
                && content.threadIdentifier != "group_requests"
                && UIApplication.shared.applicationState == .active
            if rawGroupPush {
                // never shown, so it never came: the message's own banner still does (audit 2026-12-28 M11)
                InAppBanner.forgetPushArrival([InAppBanner.txId(of: notification), notification.request.identifier])
                completionHandler([])
                return
            }
            // a group's push goes by the group's switches: its sender's private chat (a request, silenced) says nothing of it
            // (audit 2026-12-28 M11)
            let isGroupPush = content.threadIdentifier.hasPrefix("group:")
            let fromRequestOrBlocked = isGroupPush ? false : contactAddress.map { address in
                ChatService.shared.isChatBlocked(address)
                    || ChatService.shared.conversations.contains { $0.contact.address == address && ChatService.shared.isMessageRequest($0) }
            } ?? false
            if emptiedByExtension || (fromRequestOrBlocked && content.threadIdentifier != "message_requests" && content.threadIdentifier != "group_requests") {
                // a gift request the extension kept quiet, unable to check it: K opens its note, and says so itself when it's
                // real (owner, 2026-12-30)
                if isQuiet, threadId == GiftRequestManager.threadId {
                    InAppBanner.forgetPushArrival([InAppBanner.txId(of: notification), notification.request.identifier])
                }
                completionHandler([])
            } else if sender == ourAddress || ((isActiveConversation || isActiveGroup) && UIApplication.shared.applicationState == .active) {
                completionHandler([])
            } else if !settings.shouldDeliverIncomingNotification(for: isGroupPush ? nil : contact) {
                completionHandler([])
            } else if (userInfo["kachat_quiet_voice_part"] as? Bool) == true {
                // A later part of a long voice note: its first part already announced it.
                completionHandler([.list])
            } else if !InAppBanner.isOwn(notification), !InAppBanner.claim(InAppBanner.txId(of: notification)) {
                // The app already bannered this message while open (`InAppBanner`).
                completionHandler([.list])
            } else {
                var options: UNNotificationPresentationOptions = [.banner, .badge]
                if settings.shouldPlayIncomingNotificationSound(for: isGroupPush ? nil : contact) {
                    options.insert(.sound)
                } else if settings.incomingNotificationVibrationEnabled {
                    Haptics.impact(.light)
                }
                completionHandler(options)
            }
        }

        Task {
            _ = await PushNotificationManager.shared.handleRemoteNotification(userInfo)
        }
    }

    // MARK: KaPosts and Public Chats pushes (from KaPost, 2026-11-21)

    /// How a KaPosts or room push shows while the app is open: the per-kind switches, nothing
    /// while KaPosts' Notifications screen or that room is on screen, nothing from someone
    /// muted or blocked, and a long voice note's later parts listed quietly.
    @MainActor
    private static func kaPostsOrRoomPresentation(_ notification: UNNotification, settings: AppSettings) -> UNNotificationPresentationOptions {
        let userInfo = notification.request.content.userInfo
        let threadId = notification.request.content.threadIdentifier
        let body = notification.request.content.body
        var options: UNNotificationPresentationOptions = [.banner, .badge]
        if settings.incomingNotificationSoundEnabled {
            options.insert(.sound)
        }
        if threadId == "kaposts" {
            // The bell's count comes from the poll, which runs every 5 minutes with push on.
            KaPostsNotificationService.shared.pollSoon()
            // a tip's push is named by its payment: read into Your Address now
            if KaPostsBannerLedger.kind(pushKind: userInfo["kaposts_kind"] as? String, body: body) == "tip" {
                ChatService.shared.followReceivedTip(txId: notification.request.identifier)
            }
            // Nothing from someone you blocked or muted, as in the in-app count, when the push
            // names who acted (`actor_pubkey`).
            let actorHidden = (userInfo["actor_pubkey"] as? String)
                .flatMap { KaPostsAPIClient.kaspaAddress(fromPubkey: $0) }
                .map { KaPostsModerationStore.shared.isHidden($0) } ?? false
            if actorHidden
                || !kaPostsPushAllowed(userInfo: userInfo, body: body, settings: settings)
                || (UIApplication.shared.applicationState == .active
                    && KaPostsNotificationService.shared.isNotificationsScreenVisible) {
                return []
            }
            // One banner per action: a push whose action the in-app banner already showed is
            // held back (and claims it when it comes first). The app's own banners pass.
            if !notification.request.identifier.hasPrefix(KaPostsBannerLedger.localIdentifierPrefix) {
                let key = KaPostsBannerLedger.key(
                    actorPubkey: userInfo["actor_pubkey"] as? String,
                    postId: userInfo["postId"] as? String,
                    kind: KaPostsBannerLedger.kind(pushKind: userInfo["kaposts_kind"] as? String, body: body)
                )
                if !KaPostsBannerLedger.claim(key) { return [] }
                // a tip's payment push is the same notice, under the same id (audit 2026-12-16 T3)
                if (userInfo["kaposts_kind"] as? String) == "tip", !InAppBanner.claim(notification.request.identifier) { return [] }
            }
        } else if threadId.hasPrefix("broadcast:") {
            // No banner for the room you are reading.
            let channel = String(threadId.dropFirst("broadcast:".count))
            if UIApplication.shared.applicationState == .active,
               PublicChatService.shared.isViewing(channel: channel) {
                return []
            }
            // Nothing for a room that was deleted, muted or switched off: the push service
            // can still send for it until the registration update lands. Except a push that @'s
            // you (`mention: true`, INDEXER_HANDOFF.md 2026-11-24): the indexer sends those
            // whatever the bell, as the extension shows them (audit 2026-11-24 notifications).
            // someone blocked, or hidden in this room: not by @'ing you either (audit 2026-12-04 M13)
            if let sender = userInfo["sender"] as? String, PublicChatService.shared.isHidden(sender, inRoom: channel) { return [] }
            guard let room = KaChatInternalLink.normalizeAndValidateChannel(channel),
                  PublicChatService.shared.wantsRoomPush(channel: room)
                    || (isTrue(userInfo["mention"])
                        && !PublicChatService.serviceChannels.contains(PublicChatChannelName.normalize(room))) else {
                return []
            }
            if !InAppBanner.isOwn(notification) {
                PublicChatService.shared.recordMentionPush(notification.request.content, identifier: notification.request.identifier)
            }
            // The app already bannered this message while open (`InAppBanner`).
            if !InAppBanner.isOwn(notification), !InAppBanner.claim(InAppBanner.txId(of: notification)) {
                return [.list]
            }
            // A long voice note's later parts: listed, no banner or sound.
            if RoomVoicePushBursts.isLaterPart(
                threadId: threadId,
                sender: MessageNotification.senderName(of: notification.request.content),
                body: body,
                identifier: notification.request.identifier,
                isMedia: (notification.request.content.userInfo["k_media_preview"] as? Bool) == true
            ) {
                return [.list]
            }
        }
        if !options.contains(.sound), settings.incomingNotificationVibrationEnabled {
            Haptics.impact(.light)
        }
        return options
    }

    /// A push flag as the server may send it: a bool, a number or "true" / "1" (the extension's
    /// `isTrue`).
    private static func isTrue(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.intValue != 0 }
        if let text = value as? String { return text.lowercased() == "true" || text == "1" }
        return false
    }

    /// Which KaPosts pushes the reader still wants shown, by the Settings switches.
    ///
    /// `kaposts_kind` is the field the server should send; failing that the body is matched
    /// against the exact English phrases PUSH_EXTENSIONS.md §3 specifies - server-generated and
    /// unlocalized, so a fixed set. An unrecognised push is shown rather than swallowed.
    static func kaPostsPushAllowed(userInfo: [AnyHashable: Any], body: String, settings: AppSettings) -> Bool {
        let key: String
        if let explicit = userInfo["kaposts_kind"] as? String {
            switch explicit {
            case "vote_up": key = "likes"
            case "vote_down": key = "dislikes"
            case "reply": key = "comments"
            case "quote", "repost": key = "reposts"
            case "follow": key = "follows"
            case "mention": key = "mentions"
            default: return true
            }
        } else {
            let lowered = body.lowercased()
            if lowered.contains("disliked your") { key = "dislikes" }
            else if lowered.contains("liked your") { key = "likes" }
            else if lowered.contains("replied to your") { key = "comments" }
            else if lowered.contains("quoted your") || lowered.contains("reposted your") { key = "reposts" }
            else if lowered.contains("followed you") { key = "follows" }
            else if lowered.contains("mentioned you") { key = "mentions" }
            else { return true }
        }
        switch key {
        case "likes": return settings.kaPostsNotifyLikes
        case "dislikes": return settings.kaPostsNotifyDislikes
        case "comments": return settings.kaPostsNotifyComments
        case "reposts": return settings.kaPostsNotifyReposts
        case "follows": return settings.kaPostsNotifyFollows
        case "mentions": return settings.kaPostsNotifyMentions
        default: return true
        }
    }

    /// A reply or quote push opens the reply or quote itself - the same target the in-app banners
    /// use. The push's `postId` is the post it was made ON (PUSH_EXTENSIONS.md), and opening that
    /// left you on your own post waiting for the indexer to list the new reply. The action's txid
    /// is the push's `apns-collapse-id`, which iOS gives us as the request identifier; the thread
    /// opens on its parent with the reply already in it (`openResolvedPost`).
    static func kaPostsPushOpensAction(userInfo: [AnyHashable: Any], body: String) -> Bool {
        if let explicit = userInfo["kaposts_kind"] as? String {
            return explicit == "reply" || explicit == "quote"
        }
        let lowered = body.lowercased()
        return lowered.contains("replied to your") || lowered.contains("quoted your")
    }

    private static func isTxId(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy(\.isHexDigit)
    }

    /// A tapped room push opens the room while it is in the list. One deleted since (or never joined
    /// here) is asked about, never joined back by a tap alone. On a cold start the account's rooms are
    /// still loading, so this waits for them (up to 10 s) before deciding.
    @MainActor
    private static func openRoomFromPush(_ channel: String, attemptsLeft: Int = 20) {
        let service = PublicChatService.shared
        guard service.isStoreReady else {
            guard attemptsLeft > 0 else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                openRoomFromPush(channel, attemptsLeft: attemptsLeft - 1)
            }
            return
        }
        guard service.channels.contains(where: { $0.channelName == channel }) else {
            // an @mention in a room that isn't in the list: asked first, as its row in the bell does (audit 2026-12-28: a tap did
            // nothing). Never one of the machinery rooms.
            guard !PublicChatService.isReservedRoom(channel) else { return }
            KaChatLinkRouter.askToJoinRoom(channel)
            return
        }
        // Pending for a cold start, and the room's newest rows asked for right away: the
        // announced message is not in the store yet.
        service.pendingPublicChatNavigation = channel
        NotificationCenter.default.post(name: .openPublicChat, object: nil, userInfo: ["channel": channel])
        Task { @MainActor in
            await service.refreshFromIndexerNow(channel: channel)
        }
    }

    // MARK: Quick reply (iPhone notification actions + Apple Watch)

    /// Category attached to every actionable message notification (1:1 and group, local and
    /// push). The text-input action gives iPhone its inline quick-reply field and Apple Watch
    /// its Reply button with dictation/scribble - no watch app needed, mirrored notifications
    /// inherit the actions automatically.
    static let messageCategoryId = "KACHAT_MESSAGE"
    static let replyActionId = "KACHAT_REPLY"

    private func registerNotificationCategories() {
        let reply = UNTextInputNotificationAction(
            identifier: Self.replyActionId,
            title: AppLocalization.string("Reply"),
            // A reply sends from the owner's address and pays its fee: the phone must be
            // unlocked first. An unlocked Apple Watch on the wrist still replies directly.
            options: [.authenticationRequired],
            textInputButtonTitle: AppLocalization.string("Send"),
            textInputPlaceholder: AppLocalization.string("Message")
        )
        let category = UNNotificationCategory(
            identifier: Self.messageCategoryId,
            actions: [reply],
            intentIdentifiers: [],
            options: []
        )
        UNUserNotificationCenter.current().setNotificationCategories([category])
    }

    private enum QuickReplyError: Error {
        case noWallet
        case unknownTarget
    }

    /// Sends a quick-reply without any UI: iOS launches the app into the background for the
    /// action, so grab background time, make sure the wallet is loaded (keychain material is
    /// AfterFirstUnlock, so this works from the lock screen), and route by thread id. On any
    /// failure, post a notification so the reply isn't silently lost.
    private func handleQuickReply(
        text: String,
        /// The account the notification was shown under: another one signed in now sends nothing (audit 2026-12-08-4 L36).
        shownFor: String? = nil,
        threadIdentifier: String,
        completionHandler: @escaping () -> Void
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completionHandler()
            return
        }
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "kachat.quickreply") {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
                bgTask = .invalid
            }
        }
        Task { @MainActor in
            defer {
                completionHandler()
                if bgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTask)
                    bgTask = .invalid
                }
            }
            do {
                if WalletManager.shared.currentWallet == nil {
                    await WalletManager.shared.loadWallet()
                }
                guard WalletManager.shared.currentWallet != nil else { throw QuickReplyError.noWallet }
                // shown for another account: not sent from this one, and the person is told (L36, H2)
                if let shownFor, shownFor != WalletManager.shared.currentWallet?.publicAddress.lowercased() {
                    throw QuickReplyError.unknownTarget
                }
                if threadIdentifier.hasPrefix("group:") {
                    let groupId = String(threadIdentifier.dropFirst("group:".count))
                    guard !groupId.isEmpty else { throw QuickReplyError.unknownTarget }
                    try await GroupChatService.shared.sendGroupMessage(trimmed, to: groupId)
                } else if !threadIdentifier.isEmpty,
                          let contact = ContactsManager.shared.getContact(byAddress: threadIdentifier) {
                    _ = ChatService.shared.getOrCreateConversation(for: contact)
                    try await ChatService.shared.sendMessage(to: contact, content: trimmed)
                } else {
                    throw QuickReplyError.unknownTarget
                }
            } catch {
                AppLog.log("%@", "[QuickReply] Send failed: \(error.localizedDescription)")
                postQuickReplyFailureNotification(threadIdentifier: threadIdentifier)
            }
        }
    }

    private func postQuickReplyFailureNotification(threadIdentifier: String) {
        let content = UNMutableNotificationContent()
        content.title = AppLocalization.string("Reply not sent")
        content.body = AppLocalization.string("Your reply couldn't be sent. Open K to try again.")
        content.sound = .default
        content.threadIdentifier = threadIdentifier
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "quickreply-fail-\(UUID().uuidString)", content: NotificationPrivacy.inApp(content), trigger: nil)
        )
    }

    // Handle notification tap
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task {
            _ = await PushNotificationManager.shared.handleRemoteNotification(
                response.notification.request.content.userInfo
            )
        }
        // One K keeps quiet names nothing, so it opens nothing but K (audit 2026-12-26 M1).
        if (response.notification.request.content.userInfo["k_quiet"] as? Bool) == true {
            completionHandler()
            return
        }
        // The threadIdentifier contains the contact address, or "group:<groupId>" for a group
        // chat notification.
        let threadIdentifier = response.notification.request.content.threadIdentifier
        if threadIdentifier.hasPrefix("broadcast:") {
            let note = response.notification
            Task { @MainActor in
                PublicChatService.shared.recordMentionPush(note.request.content, identifier: note.request.identifier)
            }
        }

        // The scheduled-post reminder (local fallback): into KaPosts, which sends what is due
        // and shows the Scheduled screen.
        if threadIdentifier == "kaposts-scheduled" {
            KaPostsDeepLink.pendingOpenScheduled = true
            NotificationCenter.default.post(name: .openKaPost, object: nil, userInfo: [:])
            completionHandler()
            return
        }

        // KaPosts push (thread-id "kaposts"): straight to the post when the payload names one,
        // else the Notifications screen (from KaPost).
        if threadIdentifier == "kaposts" {
            let userInfo = response.notification.request.content.userInfo
            let body = response.notification.request.content.body
            let actionId = response.notification.request.identifier
            // a tip on an account with no Posts: the chat it's filed in, its own (audit 2026-12-31-2 L)
            if (userInfo["kaposts_kind"] as? String) == "tip", ChatOnly.isOn || WalletManager.shared.currentWallet == nil {
                let postId = (userInfo["postId"] as? String).flatMap { Self.isTxId($0) ? $0.lowercased() : nil }
                Task { @MainActor in
                    // a cold start: the account loads first, as only it says which kind it is
                    for _ in 0..<240 where WalletManager.shared.currentWallet == nil {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                    guard let own = WalletManager.shared.currentWallet?.publicAddress else { return }
                    if ChatOnly.isOn {
                        ChatService.shared.pendingChatNavigation = own
                        NotificationCenter.default.post(name: .openChat, object: nil, userInfo: ["contactAddress": own])
                    } else if let postId {
                        KaPostsDeepLink.pendingPostTxId = postId
                        NotificationCenter.default.post(name: .openKaPost, object: nil, userInfo: [:])
                    } else {
                        NotificationsRoute.pending = true
                        NotificationCenter.default.post(name: .openAllNotifications, object: nil)
                    }
                }
                completionHandler()
                return
            }
            if Self.kaPostsPushOpensAction(userInfo: userInfo, body: body), Self.isTxId(actionId) {
                // A reply or a quote: open it, not the post it was made on.
                KaPostsDeepLink.pendingPostTxId = actionId.lowercased()
            } else if let postId = userInfo["postId"] as? String, Self.isTxId(postId) {
                // Only a transaction id: the payload is the push service's word, not ours.
                KaPostsDeepLink.pendingPostTxId = postId.lowercased()
            } else {
                // naming no post: the Notifications screen, behind Profile's bell
                NotificationsRoute.pending = true
                NotificationCenter.default.post(name: .openAllNotifications, object: nil)
                completionHandler()
                return
            }
            NotificationCenter.default.post(name: .openKaPost, object: nil, userInfo: [:])
            completionHandler()
            return
        }

        // A room push: the room, while it is in the list.
        if threadIdentifier.hasPrefix("broadcast:") {
            // Through the same gate as a room link's name, before it can open anything.
            if let channel = KaChatInternalLink.normalizeAndValidateChannel(
                String(threadIdentifier.dropFirst("broadcast:".count))
            ) {
                Task { @MainActor in Self.openRoomFromPush(channel) }
            }
            completionHandler()
            return
        }

        // A gift or invite of yours was opened, or a gift came home: the opener's chat, or Wallet > Covenants > Kaspa
        // Gifts (audit 2026-12-05-2 M2: it fell through to the 1:1 branch below as a chat with "gifts").
        if threadIdentifier == "gifts" {
            // a gift or invite someone opened: their chat, where Accept or Reject is (owner, 2026-12-07); its row's id is
            // the opening's transaction. Read the gifts first so the row is there; anything else (a gift come back): Kaspa
            // Gifts
            let info = response.notification.request.content.userInfo
            let txId = ((info["tx_id"] as? String) ?? response.notification.request.identifier).lowercased()
            Task { @MainActor in
                // the opener's chat once its row is in, a gift come home straight to Kaspa Gifts (audit 2026-12-07-2 M1,
                // 2026-12-07-3 M1)
                await GiftLinkWatch.openGiftNotification(info, fallbackTxId: txId)
            }
            completionHandler()
            return
        }

        // Someone asked for a gift: a request is a chat now (audit 2026-12-07 L11), so the pot is read and the asker's
        // chat opens (the push's sealed note names them), else Chats.
        if threadIdentifier == GiftRequestManager.threadId {
            let userInfo = response.notification.request.content.userInfo
            let payload = userInfo["payload"] as? String
            let pot = (userInfo["address"] as? String)?.lowercased()
            let txId = userInfo["tx_id"] as? String
            Task { @MainActor in
                // a cold start: the account loads first, its tabs settle, then the key is read (audit 2026-12-08-6 L29)
                var waited = false
                for _ in 0..<240 where WalletManager.shared.currentWallet == nil {
                    waited = true
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                guard let account = WalletManager.shared.currentWallet?.publicAddress else {
                    NotificationCenter.default.post(name: .openChat, object: nil)
                    return
                }
                if waited { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                let here = GiftLinkWatch.Place.now
                let asker: String? = {
                    if let asker = userInfo["k_asker"] as? String { return asker }
                    guard let payload, let pot, let key = WalletManager.shared.getPrivateKey() else { return nil }
                    // a version 2 pot's note is a box to this account's quantum-safe key
                    let quantumSafe = QuantumSafeAccount.keys().map {
                        QuantumSafeReader.Context(account: $0.account, keys: $0, privateKey: key, counterpart: nil)
                    }
                    return GiftRequestNote.open(payloadHex: payload, privateKey: key, pot: pot, quantumSafe: quantumSafe)?.a.lowercased()
                }()
                // the pot now, and again until the REST API lists the request (it often does seconds after the push),
                // up to 25 seconds here; people's histories keep their 10-minute rule (audit 2026-12-08-4 L10)
                await GiftRequestManager.shared.waitForRequest(txId: txId, upTo: 25)
                // somewhere else by now, or another account: left where they are (L29)
                guard WalletManager.shared.currentWallet?.publicAddress == account, GiftLinkWatch.Place.now == here else { return }
                if let asker, ChatService.shared.conversations.contains(where: { $0.contact.address.lowercased() == asker }) {
                    KaChatLinkRouter.openChat(address: asker)
                } else {
                    NotificationCenter.default.post(name: .openChat, object: nil)
                }
            }
            completionHandler()
            return
        }

        // A send on hold that can leave, or one nobody started here: Wallet > Covenants (pending first, so a
        // cold start opens it once the tabs mount).
        // an inheritance vault about to end, or one that can be claimed
        if threadIdentifier == "slow-sends" {
            let tapped = (response.notification.request.content.userInfo["tx_id"] as? String) ?? response.notification.request.identifier
            SlowSends.openTapped(tapped)
            completionHandler()
            return
        }
        if threadIdentifier == InheritanceManager.threadId {
            InheritanceRoute.open()
            completionHandler()
            return
        }
        if threadIdentifier == WaitingPeriodManager.threadId {
            // the vaults themselves: a chat-only account has no Covenants, and on a cold start its kind isn't known yet
            VaultsRoute.open()
            completionHandler()
            return
        }

        // A .kachat name event (an offer, a sale, a renewal reminder: the push's `name_event` or
        // a local reminder on thread "kachat-names"): the .kachat section, wherever it lives.
        // `PendingTabRoute` covers the cold start.
        if threadIdentifier == "kachat-names"
            || (response.notification.request.content.userInfo["type"] as? String) == "name_event" {
            PendingTabRoute.pending = .kachatNames
            NotificationCenter.default.post(name: .openKachatName, object: nil)
            completionHandler()
            return
        }

        // A Received KAS push (`address_activity`, thread "funds:<address>"): that address's
        // history, as the app's own notice opens it; a Cold Storage address opens Wallet.
        if threadIdentifier.hasPrefix("funds:")
            || (response.notification.request.content.userInfo["type"] as? String) == "address_activity" {
            let address = (response.notification.request.content.userInfo["address"] as? String)
                ?? String(threadIdentifier.dropFirst("funds:".count))
            // The tapped push leaves Notification Center: remembered, so the catch-up that runs
            // as K opens doesn't announce the same tx again (audit 2026-11-24 notifications).
            if let txId = response.notification.request.content.userInfo["tx_id"] as? String {
                InAppBanner.notePushArrived(txId)
            }
            Task { @MainActor in
                // a cold start: the account and its Cold Storage list load first, or a Cold Storage address read as one
                // that isn't in the wallet (audit 2026-12-08-6 L30)
                var waited = false
                for _ in 0..<240 where WalletManager.shared.currentWallet == nil {
                    waited = true
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                if waited { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                if AddressActivityNotifier.shared.opensHistory(for: address) {
                    OwnAddressRoute.pending = address
                    NotificationCenter.default.post(name: .openOwnAddress, object: nil)
                } else {
                    PendingTabRoute.pending = .wallet
                    NotificationCenter.default.post(name: .openProfile, object: nil)
                }
            }
            completionHandler()
            return
        }

        // Own-address activity (a spending address received Kaspa) notification tapped: these
        // are wallet events, not chats - the thread id must never fall through to the
        // contact-address branch below (it would stage a bogus pendingChatNavigation). A receipt
        // lands on Wallet, which shows the addresses and balances. `PendingTabRoute`
        // covers the cold start, where the post below has no observer yet.
        // A "Received kUSDT" notification: that token's Manage screen, on the Wallet tab.
        // `TokenRoute` and `PendingTabRoute` cover the cold start, where the posts have no
        // observer yet.
        if threadIdentifier == TokenWallet.notificationThread {
            let token = response.notification.request.content.userInfo["token"] as? String
            Task { @MainActor in
                TokenRoute.pending = token ?? WalletToken.kusdt.id
                PendingTabRoute.pending = .wallet
                NotificationCenter.default.post(name: .openProfile, object: nil)
                NotificationCenter.default.post(name: .openToken, object: nil)
            }
            completionHandler()
            return
        }

        if threadIdentifier == AddressActivityNotifier.notificationThreadIdentifier {
            if let address = response.notification.request.content.userInfo["address"] as? String, !address.isEmpty {
                // One address got the Kaspa: open that address's history (chatting or spending -
                // MainTabView works out which).
                OwnAddressRoute.pending = address
                NotificationCenter.default.post(name: .openOwnAddress, object: nil)
            } else {
                PendingTabRoute.pending = .wallet
                NotificationCenter.default.post(name: .openProfile, object: nil)
            }
            completionHandler()
            return
        }

        // Quick reply: send straight from the notification (long-press on iPhone, Reply on
        // Apple Watch) without opening the app UI.
        if response.actionIdentifier == Self.replyActionId,
           let textResponse = response as? UNTextInputNotificationResponse {
            handleQuickReply(
                text: textResponse.userText,
                // checked once the account is loaded (a reply sent with K not running loads it first; audit 2026-12-08-5 H2)
                shownFor: response.notification.request.content.userInfo["k_account"] as? String,
                threadIdentifier: threadIdentifier,
                completionHandler: completionHandler
            )
            return
        }
        if threadIdentifier.hasPrefix("group:") {
            let groupId = String(threadIdentifier.dropFirst("group:".count))
            if !groupId.isEmpty {
                // Store pending navigation for cold start scenario
                Task { @MainActor in
                    GroupChatService.shared.pendingGroupNavigation = groupId
                }

                // Also post notification for already-running views
                NotificationCenter.default.post(
                    name: .openGroup,
                    object: nil,
                    userInfo: ["groupId": groupId]
                )
            }
        } else if threadIdentifier == "group_requests" || threadIdentifier == "message_requests" {
            // An invite, or a first message from someone new: both are answered in Message
            // Requests, on Chats. Neither is a contact address, so the last branch can't take them.
            // the flags first, then the route: Chats' route closer sees Message Requests is what's opening and leaves it,
            // never closing it to be asked back mid-dismissal (audit 2026-12-08-5 M9)
            Task { @MainActor in
                GroupChatService.shared.pendingGroupListNavigation = true
                GroupChatService.shared.pendingMessageRequestsOpen = true
                NotificationCenter.default.post(name: .openGroup, object: nil, userInfo: [:])
            }
        } else if threadIdentifier == "group" {
            // Undecryptable group push: NotificationService's `deliverGroupFallback` can only
            // tag it with the bare "group" thread id (it never learned WHICH group), so there's
            // no room to open. Land on the chat list - the branch below would otherwise treat
            // "group" as a contact address and go nowhere at all.
            Task { @MainActor in
                GroupChatService.shared.pendingGroupListNavigation = true
            }
            NotificationCenter.default.post(name: .openGroup, object: nil, userInfo: [:])
        } else if !threadIdentifier.isEmpty {
            let contactAddress = threadIdentifier
            // Store pending navigation for cold start scenario
            Task { @MainActor in
                ChatService.shared.pendingChatNavigation = contactAddress
            }

            // Also post notification for already-running views
            NotificationCenter.default.post(
                name: .openChat,
                object: nil,
                userInfo: ["contactAddress": contactAddress]
            )
        } else {
            // No thread id at all - a server push that predates (or drops) the thread-id
            // contract. Nothing to route by, so land on the main Chats screen rather than
            // leaving the user wherever the app happened to be.
            NotificationCenter.default.post(name: .openChat, object: nil, userInfo: [:])
        }
        completionHandler()
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        // iOS gives a push's wake about 30 s and cuts the app's background launches when it overstays: the work races a
        // 25 s deadline inside a background task, the completion is called exactly once, and a push the deadline beat is
        // queued for `processPendingMessages` (audit 2026-12-10-3 M13).
        let wake = PushWakeCompletion(completionHandler, userInfo: userInfo)
        wake.beginBackgroundTask()
        let deadline = Task { @MainActor in
            try? await Task.sleep(nanoseconds: PushWakeCompletion.deadlineNanoseconds)
            guard !Task.isCancelled, !wake.isDone else { return }
            wake.queueForLater(because: "Wake deadline reached")
            wake.finish(.failed)
        }
        Task { @MainActor in
            let handled = await PushNotificationManager.shared.handleRemoteNotification(userInfo)
            deadline.cancel()
            wake.finish(handled ? .newData : .noData)
        }
    }
}

/// A push wake's completion and background task, each finished exactly once, whichever of the work, the deadline or
/// iOS's expiration comes first (audit 2026-12-10-3 M13).
@MainActor
private final class PushWakeCompletion {
    static let deadlineNanoseconds: UInt64 = 25_000_000_000

    private var completion: ((UIBackgroundFetchResult) -> Void)?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private let userInfo: [AnyHashable: Any]

    /// The push kinds `processPendingMessages` knows how to finish: 1:1 messages and payments, and groups (a catch-up)
    /// (audit 2026-12-10-5 L7: every kind with a tx_id was queued as a 1:1 message).
    private static let queueableTypes: Set<String> = ["contextual", "payment", "group_message", "group_control"]

    init(_ completion: @escaping (UIBackgroundFetchResult) -> Void, userInfo: [AnyHashable: Any]) {
        self.completion = completion
        self.userInfo = userInfo
    }

    var isDone: Bool { completion == nil }

    func beginBackgroundTask() {
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "kachat.pushwake") {
            // iOS calls this on the main thread. Its time ran out first: the push is owed too (L7)
            MainActor.assumeIsolated {
                if !self.isDone { self.queueForLater(because: "Wake time expired") }
                self.finish(.failed)
            }
        }
    }

    /// Queues the push for the next `processPendingMessages`, as `handleRemoteNotificationOnce` would have filed it:
    /// only the kinds that queue knows, only from this network, never this account's own sends (audit 2026-12-10-5 L7).
    func queueForLater(because reason: String) {
        guard let txId = userInfo["tx_id"] as? String, !txId.isEmpty,
              let sender = userInfo["sender"] as? String,
              let type = userInfo["type"] as? String,
              Self.queueableTypes.contains(type),
              NetworkType.isOnActiveNetwork(sender),
              sender != WalletManager.shared.currentWallet?.publicAddress else { return }
        AppLog.log("[Push] %@, queued for later: %@", reason, txId)
        SharedDataManager.addPendingMessage(txId: txId, sender: sender, type: type)
    }

    func finish(_ result: UIBackgroundFetchResult) {
        if let completion {
            self.completion = nil
            completion(result)
        }
        if backgroundTask != .invalid {
            let task = backgroundTask
            backgroundTask = .invalid
            UIApplication.shared.endBackgroundTask(task)
        }
    }
}

/// Cold-start handoff for a notification tap whose whole destination IS a dock tab (wallet
/// receipts). The `.openProfile` post those taps make is delivered synchronously to whoever is
/// listening RIGHT THEN - on a cold start that is nobody, since the app is still on the
/// loading/onboarding route and `MainTabView` hasn't mounted. It consumes this on mount instead
/// (`consumePendingNotificationRoute`); the destinations that carry their own pending state
/// (chat, group) don't need it.
enum PendingTabRoute {
    static var pending: AppTab?
}

/// The token a tapped "Received" token notification opens (`TokenManageView`), for the Wallet tab
/// to take. Survives a cold start, where the post has no observer yet.
enum TokenRoute {
    static var pending: String?
}

/// Kaspa Gifts asked for (a gift or invite opened): Wallet > Covenants > Kaspa Gifts, opened once Covenants shows
/// (audit 2026-12-07-2 L14: it was pushed on Wallet, which no longer links to it).
enum GiftsRoute {
    static var pending = false

    @MainActor
    static func open() {
        pending = true
        Covenants.open()
        NotificationCenter.default.post(name: .openGifts, object: nil)
    }
}

/// The top of whatever is presented over the app's window, nil when nothing is: a route's sheet goes over it, since
/// SwiftUI shows no second sheet and the route was lost (audit 2026-12-07-4 L20, as gift links do).
enum TopSheet {
    @MainActor
    static func current() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first(where: { !$0.isHidden && $0.windowLevel == .normal })
        guard let root = window?.rootViewController else { return nil }
        var top = root
        // one still coming up can't present yet; its presenter is busy too, so `present` waits for it (audit 2026-12-08-2 M9)
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top === root ? nil : top
    }

    /// Presented as a real SwiftUI sheet from a clear layer over the top one, so the content's `dismiss`,
    /// `.interactiveDismissDisabled` and sizing work as in any sheet (audit 2026-12-08 L30: a bare hosting controller
    /// might not honor them, and a send could be swiped away).
    @MainActor
    static func present<Content: View>(_ content: Content, over top: UIViewController, tries: Int = 0) {
        // a controller mid-transition refuses to present, leaving nothing up; wait for it, then take whatever is on top
        // by then (audit 2026-12-08-2 M9)
        if top.isBeingPresented || top.isBeingDismissed || top.presentedViewController != nil || top.view.window == nil {
            guard tries < 10 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                guard let next = current() ?? top.view.window?.rootViewController ?? Optional(top) else { return }
                present(content, over: next, tries: tries + 1)
            }
            return
        }
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        host.view.backgroundColor = .clear
        host.modalPresentationStyle = .overFullScreen
        // K's language, as every window-level host (audit 2026-12-08-3 L25)
        host.rootView = AnyView(TopSheetLauncher(content: content.preferredColorScheme(AppSettings.load().appearance.colorScheme)
            .environment(\.locale, AppLocalization.locale)
            .environment(\.layoutDirection, AppSettings.load().language.layoutDirection)
            // K's own links stay in K here too: this host doesn't inherit the root's (audit 2026-12-10-7 Links)
            .environment(\.openURL, KaChatLinkRouter.rootOpenURL)) { [weak host] in
            host?.dismiss(animated: false)
        })
        top.present(host, animated: false)
        // the clear layer takes every touch: if its sheet never came up, it goes (audit 2026-12-08-2 M9)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak host] in
            guard let host, host.presentingViewController != nil, !host.isBeingDismissed,
                  host.presentedViewController == nil else { return }
            host.dismiss(animated: false)
        }
    }
}

/// The app's panel question (`panelQuestion`) asked from outside SwiftUI (a link handled in the app delegate): a clear
/// layer over the top screen shows it and goes once it's answered or refused (audit 2026-12-10-4 L6). Cancel goes last.
enum PanelQuestionLayer {
    @MainActor
    static func present(title: String, note: String, choices: [FloatingActionMenu.Item], over top: UIViewController,
                        tries: Int = 0) {
        // a controller mid-transition refuses to present; wait for it, as `TopSheet` does
        if top.isBeingPresented || top.isBeingDismissed || top.presentedViewController != nil || top.view.window == nil {
            guard tries < 10 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                guard let next = TopSheet.current() ?? top.view.window?.rootViewController ?? Optional(top) else { return }
                present(title: title, note: note, choices: choices, over: next, tries: tries + 1)
            }
            return
        }
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        host.view.backgroundColor = .clear
        host.modalPresentationStyle = .overFullScreen
        host.rootView = AnyView(PanelQuestionLauncher(title: title, note: note, choices: choices) { [weak host] in
            host?.dismiss(animated: false)
        }
        .preferredColorScheme(AppSettings.load().appearance.colorScheme)
        .environment(\.locale, AppLocalization.locale)
        .environment(\.layoutDirection, AppSettings.load().language.layoutDirection)
        // the root's link handling, which this host doesn't inherit (audit 2026-12-10-7 Links)
        .environment(\.openURL, KaChatLinkRouter.rootOpenURL))
        top.present(host, animated: false)
    }
}

private struct PanelQuestionLauncher: View {
    let title: String
    let note: String
    let choices: [FloatingActionMenu.Item]
    let onGone: () -> Void
    @State private var shown = false

    var body: some View {
        Color.clear
            .ignoresSafeArea()
            .panelQuestion(title, note: note, isPresented: $shown, choices: choices)
            // a runloop after the layer is up, so the panel animates in
            .onAppear { DispatchQueue.main.async { shown = true } }
            // answered, or refused because another panel is up: the layer goes
            .onChange(of: shown) { up in if !up { onGone() } }
    }
}

/// The clear layer `TopSheet` presents: it shows its content as a sheet at once and goes when the sheet does.
private struct TopSheetLauncher<Content: View>: View {
    let content: Content
    let onGone: () -> Void
    @State private var shown = false

    var body: some View {
        Color.clear
            .ignoresSafeArea()
            // a runloop after the layer is up, so the sheet's presentation never lands mid-transition (audit 2026-12-08-2 M9)
            .onAppear { DispatchQueue.main.async { shown = true } }
            .sheet(isPresented: $shown, onDismiss: onGone) { content }
    }
}

/// Chats' Invites asked for (an invite opened, when the opener's chat isn't there): Kaspa Gifts lists no invites (audit
/// 2026-12-07-4 L4). `InviteChatsButton` opens it once Chats shows.
enum InvitesRoute {
    static var pending = false
    private static var opening = 0

    @MainActor
    static func open() {
        pending = true
        opening &+= 1
        let this = opening
        // not taken soon (the Invite button isn't there): it never opens by itself later (audit 2026-12-08 L19). Only this
        // open's own wait, and none while no account is signed in, where it waits for the sign-in (audit 2026-12-08-2 L19).
        if WalletManager.shared.currentWallet != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                guard opening == this, WalletManager.shared.currentWallet != nil else { return }
                pending = false
            }
        }
        PendingTabRoute.pending = .chats
        NotificationCenter.default.post(name: .openHubSection, object: nil)
        NotificationCenter.default.post(name: .openInvites, object: nil)
    }
}

/// Wallet > Covenants, from a notification or a bell row (`route:covenants`).
enum Covenants {
    static let bellTarget = "route:covenants"

    @MainActor
    static func open() {
        PendingTabRoute.pending = .covenants
        NotificationCenter.default.post(name: .openHubSection, object: nil)
    }
}

/// A screen that lives inside a dock tab (`AppTab.insideTabs`), asked for from outside it (a link):
/// the tab opens it once it shows.
enum InsideTabRoute {
    static var pending: AppTab?
}

/// Wallet > Timed Vaults, straight there (the on-hold banner, owner 2026-12-14): Wallet comes up, then pushes it.
/// A button elsewhere (Back Up Your Vault, when no address holds enough) straight to Manage Addresses for Kaspa, on
/// Wallet (owner, 2026-12-15).
enum ManageAddressesRoute {
    static var pending = false

    @MainActor
    static func open() {
        pending = true
        PendingTabRoute.pending = .wallet
        NotificationCenter.default.post(name: .openHubSection, object: nil)
        NotificationCenter.default.post(name: .openInsideTab, object: nil)
    }
}

enum VaultsRoute {
    static var pending = false

    @MainActor
    static func open() {
        pending = true
        PendingTabRoute.pending = .wallet
        NotificationCenter.default.post(name: .openHubSection, object: nil)
        NotificationCenter.default.post(name: .openInsideTab, object: nil)
    }
}

extension View {
    /// A route elsewhere (a notification, a link) closes this screen's sheets, so none stays over what it opens: any screen
    /// a tab pushes, not only the tab's own (audit 2026-12-08-4 M7). Never while a sheet can't be swiped away.
    func closesOnRoute(_ close: @escaping () -> Void) -> some View {
        onReceive(NotificationCenter.default.publisher(for: .routeClosesTabSheets)) { _ in
            if TabSheets.canClose { close() }
        }
    }
}

/// Counts routes (`MainTabView.show`): a route that waits a moment before going checks that no other went meanwhile
/// (audit 2026-12-08-4 L35).
enum RouteTick {
    @MainActor static var count = 0
}

/// Whether a route may close what's up: never a sheet that can't be swiped away (a send under way, the backup steps), as
/// `ExplorerDeepLink` (audit 2026-12-08-3 M8).
enum TabSheets {
    @MainActor
    static var canClose: Bool {
        // the window in front, as `TopSheet.current()` finds it; none found closes nothing (audit 2026-12-08-4 L34)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first(where: { !$0.isHidden && $0.windowLevel == .normal })
        guard let root = window?.rootViewController else { return false }
        var presented = root.presentedViewController
        var locked = 0
        while let sheet = presented {
            if sheet.isModalInPresentation { locked += 1 }
            presented = sheet.presentedViewController
        }
        // a send sheet that can't be swiped away but isn't sending (its first steps) counts as closable: a route closes it,
        // only a send under way stays (audit 2026-12-08-5 M2)
        return locked <= IdleSendSheets.count
    }

    @MainActor private static var waits: [String: Task<Void, Never>] = [:]

    /// A route that found a send under way runs once it's over, unless the person went elsewhere meanwhile (another route
    /// or tab); at most 15 minutes. A newer wait under the same key replaces the older (audit 2026-12-08-6 M9, M10).
    @MainActor static func whenFree(_ key: String, _ run: @escaping @MainActor () -> Void) {
        let tick = RouteTick.count
        waits[key]?.cancel()
        waits[key] = Task { @MainActor in
            for _ in 0..<2_250 {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if Task.isCancelled || RouteTick.count != tick { return }
                if canClose {
                    waits[key] = nil
                    run()
                    return
                }
            }
        }
    }
}

/// Send sheets up that can't be swiped away but aren't sending (`.idleSendSheet(busy:)`): `TabSheets.canClose` lets a
/// route close those (audit 2026-12-08-5 M2).
enum IdleSendSheets {
    @MainActor private static var ids = Set<UUID>()
    @MainActor static var count: Int { ids.count }
    @MainActor static func set(_ id: UUID, idle: Bool) {
        if idle { ids.insert(id) } else { ids.remove(id) }
    }
}

private struct IdleSendSheet: ViewModifier {
    let busy: Bool
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { IdleSendSheets.set(id, idle: !busy) }
            .onChange(of: busy) { IdleSendSheets.set(id, idle: !$0) }
            .onDisappear { IdleSendSheets.set(id, idle: false) }
    }
}

extension View {
    /// A sheet that can't be swiped away, but that a route may close while `busy` is false.
    func idleSendSheet(busy: Bool) -> some View { modifier(IdleSendSheet(busy: busy)) }
}

/// Routes a notification or link left waiting for a screen belong to the account that was signed
/// in: Log Out, an account switch and Delete Account drop them, or the next account opened them
/// (audit 2026-12-06 L23). Gift or invite links, which wait for a sign-in on purpose, stay; a Hub section or payment
/// request staged under the account leaving goes, while one tapped after the sign-out still waits for the next
/// (audit 2026-12-07-4 L21).
enum PendingRoutes {
    @MainActor
    static func clearForSignOut() {
        KaPostsDeepLink.clearPending()
        NotificationsRoute.pending = false
        GiftsRoute.pending = false
        InvitesRoute.pending = false
        InheritanceRoute.pending = false
        VaultsRoute.pending = false
        ManageAddressesRoute.pending = false
        InsideTabRoute.pending = nil
        GiftLinkWatch.stopFollowing()
        PaymentRequestRouter.shared.pending = nil
        TokenRoute.pending = nil
        PendingTabRoute.pending = nil
        OwnAddressRoute.pending = nil
        // the Explorer page, Message Requests and an arcade challenge left waiting (audit 2026-12-08-3 L27)
        ExplorerDeepLink.clearForSignOut()
        KasshiRoute.clearForSignOut()
        GroupChatService.shared.pendingMessageRequestsOpen = false
        ArcadeLinkRouter.shared.challenge = nil
        PublicChatJumpRoute.pending = nil
        // a chat, group, room, profile, name or bot game staged and not yet opened (audit 2026-12-07-2 L16)
        ChatService.shared.pendingChatNavigation = nil
        ChatService.shared.pendingProfileAddress = nil
        GroupChatService.shared.pendingGroupNavigation = nil
        GroupChatService.shared.pendingGroupListNavigation = false
        PublicChatService.shared.pendingPublicChatNavigation = nil
        KachatDeepLink.pendingName = nil
        KachatDeepLink.pendingMarketplace = false
        ChessBotLinkRouter.shared.challenge = nil
    }
}

/// Public Chats and KaPosts left the app on 2026-10-24 (`runOnce`), then the wallet features
/// (`runOnceV2`). What Public Chats and KaPosts kept on this phone - each
/// account's public room history (its own SQLite file) and the KaPosts drafts, follows, mutes and
/// read markers in UserDefaults - is deleted once, so nothing of them lingers on disk.
enum RetiredFeatureCleanup {
    private static let doneKey = "kachat_retired_features_cleaned_v1"

    /// Once deleted what Public Chats and KaPosts kept on the phone (they left on 2026-10-24).
    /// Since 2026-11-21 KaChat is the all-in-one app again and both are coming back, so it deletes
    /// nothing: their settings and each account's public room store (`KaChatBroadcasts-*.sqlite`,
    /// possibly already open by then) are theirs to use. It only marks itself done.
    static func runOnce() {
        UserDefaults.standard.set(true, forKey: doneKey)
    }

    private static let doneKeyV2 = "kachat_retired_features_cleaned_v2"
    /// Once deleted the data of Portfolio, Cold Storage, Swap, the .kachat market and the old
    /// customizable dock (they left on 2026-10-24). Since 2026-11-21 KaChat is the all-in-one app
    /// again and those features are back, so it deletes only what stays retired: the old Home
    /// Screen widget's snapshot. Swap is back too (2026-11-23), so its `kachat_swap_*` history and
    /// agreements are kept (audit 2026-11-24). (The old dock keys were `kachat_dock_*`, which the
    /// new `DockLayout` keys would also match, so they're left alone too.)
    private static let defaultsPrefixesV2: [String] = []

    static func runOnceV2() async {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKeyV2) else { return }
        for key in defaults.dictionaryRepresentation().keys where defaultsPrefixesV2.contains(where: { key.hasPrefix($0) }) {
            defaults.removeObject(forKey: key)
        }
        UserDefaults(suiteName: SharedDataManager.appGroupIdentifier)?.removeObject(forKey: "kachat_portfolio_widget_store")
        defaults.set(true, forKey: doneKeyV2)
    }

    private static let doneKeyV3 = "kachat_retired_features_cleaned_v3"

    /// Simple Mode left on 2026-10-24: its Keychain password record, its attempt counters and the
    /// onboarding's "Who will use KaChat?" marker go once.
    static func runOnceV3() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKeyV3) else { return }
        try? KeychainService.shared.deleteChildModePasswordRecord()
        for key in ["kachat_simple_mode_failed_attempts", "kachat_simple_mode_locked_until", "kachat_user_type_choice_state"] {
            defaults.removeObject(forKey: key)
        }
        defaults.set(true, forKey: doneKeyV3)
    }

    private static let doneKeyV4 = "kachat_retired_features_cleaned_v4"

    /// Voice and video calls left on 2026-11-11: the per-contact list of who could call, shared
    /// with the extensions, the handled call ids and each account's Nextcloud Talk check go once.
    /// The call-ringing push token is dropped by `PushNotificationManager` on load.
    static func runOnceV4() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKeyV4) else { return }
        UserDefaults(suiteName: SharedDataManager.appGroupIdentifier)?.removeObject(forKey: "call_contacts")
        for key in defaults.dictionaryRepresentation().keys
        where key == "kachat_calls_handled_ids" || key.hasPrefix("kachat_nextcloud_talk_calls") {
            defaults.removeObject(forKey: key)
        }
        defaults.set(true, forKey: doneKeyV4)
    }

    private static let doneKeyV5 = "kachat_retired_features_cleaned_v5"

    /// Coin labels Cold Storage kept (`kachat_cold_storage_utxo_labels_`) move once into the store
    /// Rename UTXO writes and Coin Control reads (`WalletManager.spendingUtxoLabelsKey`). Same
    /// format, a JSON `"txId:index"` -> name map per address; a name given since wins.
    static func runOnceV5() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKeyV5) else { return }
        let prefix = "kachat_cold_storage_utxo_labels_"
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(prefix) {
            let target = WalletManager.spendingUtxoLabelsKey(for: String(key.dropFirst(prefix.count)))
            if let data = value as? Data,
               let old = try? JSONDecoder().decode([String: String].self, from: data) {
                var merged = defaults.data(forKey: target)
                    .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
                merged.merge(old.filter { !$0.value.isEmpty }) { current, _ in current }
                guard let encoded = try? JSONEncoder().encode(merged) else { continue }
                defaults.set(encoded, forKey: target)
            }
            defaults.removeObject(forKey: key)
        }
        defaults.set(true, forKey: doneKeyV5)
    }
}

/// The own address a tapped "Received" notification points at, for MainTabView to open (its
/// History tab). Survives a cold start, where the post below has no observer yet.
enum OwnAddressRoute {
    static var pending: String?
}

/// A Kasshi link tapped anywhere in K (a chat, a post) opens Kasshi in K's own browser on that page, asking first which
/// address signs in, so the person's wallet works there (owner, 2026-12-10). Never Safari. `KasshiSection`
/// (KaspaHubView.swift) takes the page; `MainTabView` puts Kasshi on screen and takes its X back to the tab the link
/// was tapped on.
@MainActor
enum KasshiRoute {
    static let home = URL(string: "https://kasshi.io")!

    /// The page a link asked for, until Kasshi takes it. Old after 30 s, so a route that never opened doesn't show up
    /// later in Kaspa Hub's own Kasshi.
    private static var pending: (url: URL, at: Date)?
    /// The tab the last link was tapped on (nil: Kaspa Hub itself). Set by `MainTabView`.
    static var returnTab: Int?
    /// The Hub section the last link was tapped in (on Kaspa Hub): Kasshi's X opens it again, not the Hub's page
    /// (audit 2026-12-10-7 Links). Set by `MainTabView`.
    static var returnSection: AppTab?

    /// The https page for a link to a site K's wallet bridge serves (`KaChatSiteWallet.isAllowed`: kasshi.io and its
    /// subdomains, never "kasshi.io.evil.com"); nil for anything else. No user or password, no other port. An http
    /// link (what a text detector makes of "kasshi.io/...") goes over https.
    static func pageURL(for url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !host.isEmpty,
              KaChatSiteWallet.isAllowed(host: host) else { return nil }
        if let port = url.port, port != (scheme == "https" ? 443 : 80) { return nil }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = "https"
        components.host = host
        components.port = nil
        return components.url
    }

    /// Opens Kasshi on the link's page; false when it isn't a Kasshi link.
    @discardableResult
    static func open(_ url: URL) -> Bool {
        // a chat-only account has no Kaspa Hub: the site opens in the phone's browser, as any other link
        guard !ChatOnly.isOn, let page = pageURL(for: url) else { return false }
        // nothing staged with no account signed in: it would open later, out of nowhere (audit 2026-12-10-7 Links)
        guard WalletManager.shared.currentWallet != nil else {
            AppLog.log("[Links] a Kasshi link with no account ready: not opened")
            return true
        }
        // a sheet that can't be closed (a send under way): Kasshi opens once it's over, never behind it (audit 2026-12-10-7
        // Links, as other routes)
        if keyRoot()?.presentedViewController != nil, !TabSheets.canClose {
            TabSheets.whenFree("kasshiLink") { _ = open(page) }
            return true
        }
        pending = (page, Date())
        // another route in the meantime wins (as `ExplorerDeepLink.open`)
        let tick = RouteTick.count
        let go = {
            guard RouteTick.count == tick else {
                pending = nil
                return
            }
            // a cold start (no tabs yet) opens Kasshi once they're up
            PendingTabRoute.pending = .kasshi
            NotificationCenter.default.post(name: .openKasshiLink, object: nil)
        }
        // Tapped in a sheet or over Posts (User Info, a post): those close first, or Kasshi opened behind them. Posts'
        // screens close their own way (a composer keeps its text). A sheet that can't be swiped away stays.
        guard keyRoot()?.presentedViewController != nil else {
            go()
            return true
        }
        KaPostsDeepLink.routeOut()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { dismissThenGo(go, tries: 0) }
        return true
    }

    private static func keyRoot() -> UIViewController? {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.rootViewController
    }

    /// Closes what's still up, then opens; waits out a dismissal already running, whose completion would be lost.
    private static func dismissThenGo(_ go: @escaping () -> Void, tries: Int) {
        let root = keyRoot()
        if let dismissing = root?.presentedViewController, dismissing.isBeingDismissed, tries < 8 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { dismissThenGo(go, tries: tries + 1) }
            return
        }
        if let root, root.presentedViewController != nil, TabSheets.canClose {
            root.dismiss(animated: true) { go() }
        } else {
            go()
        }
    }

    /// The waiting page, left in place.
    static func peek() -> URL? {
        guard let pending, Date().timeIntervalSince(pending.at) < 30 else { return nil }
        return pending.url
    }

    /// The waiting page, taken.
    static func take() -> URL? {
        defer { pending = nil }
        return peek()
    }

    /// Kasshi's X after a link opened it: back to where the link was tapped.
    static func closeFromLink() {
        NotificationCenter.default.post(name: .closeKasshiLink, object: nil)
    }

    /// Both on one of Kasshi's hosts the browser keeps to (its host or a subdomain, "www." aside).
    static func sameSite(_ a: URL, _ b: URL) -> Bool {
        guard var first = a.host?.lowercased(), let second = b.host?.lowercased() else { return false }
        if first.hasPrefix("www.") { first = String(first.dropFirst(4)) }
        return second == first || second.hasSuffix("." + first)
    }

    /// Log Out or a switch: nothing waits for the next account.
    static func clearForSignOut() {
        pending = nil
        returnTab = nil
        returnSection = nil
    }
}

extension Notification.Name {
    /// `KasshiRoute.open`: Kasshi on screen with the page, or the open Kasshi loads it.
    static let openKasshiLink = Notification.Name("openKasshiLink")
    /// `KasshiRoute.closeFromLink`: Kasshi closes back to the tab the link was tapped on.
    static let closeKasshiLink = Notification.Name("closeKasshiLink")
}

/// The single place an already-validated `KaChatInternalLink` becomes navigation. Used by the
/// system URL router (`KaChatApp.handleIncomingURL`, for links tapped outside the app) AND by
/// the in-chat preview cards (`KaChatInternalLinkCardView`), so a link opens the same screen
/// whichever way the user reached it - and never bounces out to Safari for an in-app target.
enum KaChatLinkRouter {
    /// K's own schemes, registered here (KaPost's, KaPay's and KaPlay's since they retired).
    static let ownSchemes: Set<String> = ["kachat", "kaposts", "kapay", "kachatwallet", "kachatchess", "kachatarcade"]

    /// The root view's `openURL` (`KaChatApp.openURLInApp`), set once it's up. A hosting controller presented outside
    /// the root view (`TopSheet`, `PanelQuestionLayer`) doesn't inherit it and applies this one (audit 2026-12-10-7
    /// Links). Until then: the web and email to iOS, nothing else.
    static var rootOpenURL = OpenURLAction { url in KaChatLinkRouter.isSafeExternalLink(url) ? .systemAction : .discarded }

    /// The root's `handleIncomingURL`, set with `rootOpenURL`: K's own other schemes (a bot or arcade challenge, a
    /// pre-written post, the market) open the way a system link does.
    static var handleOwnLink: ((URL) -> Void)?

    /// Any URL a user taps inside the app: one of K's links (`KaChatInternalLink`) goes straight to its profile or payment request; everything else leaves the
    /// app as usual. The one call every "Open" button should make.
    @MainActor
    static func openAnywhere(_ url: URL, fromChat: Bool = false) {
        if let link = KaChatInternalLink.parse(url) {
            open(link, fromChat: fromChat)
            return
        }
        // Kasshi opens in K, signed in with the address picked (owner, 2026-12-10)
        if KasshiRoute.open(url) { return }
        // K Explorer's own links open here, never through iOS, where another app could claim `kachat:` (S-L3)
        if let route = ExplorerDeepLink.route(from: url) {
            ExplorerDeepLink.open(route)
            return
        }
        // K's own other schemes, as the root handler takes them (a bot or arcade challenge, a pre-written post, the
        // market), never `kachat://share`, which only the share extension sends (audit 2026-12-10-7 Links)
        if let scheme = url.scheme?.lowercased(), ownSchemes.contains(scheme), let handleOwnLink,
           !(scheme == "kachat" && url.host?.lowercased() == "share") {
            handleOwnLink(url)
            return
        }
        guard isSafeExternalLink(url) else {
            AppLog.log("[Links] refused to open a %@ link from content", url.scheme ?? "schemeless")
            return
        }
        UIApplication.shared.open(url)
    }

    /// Links that other people's content (messages, posts, KNS profiles) may open outside the
    /// app: the web and email. Anything else - `shortcuts://run-shortcut`, another wallet's
    /// deep link, `itms-services://`, `tel:` - stays inert, since the text detectors happily
    /// link every scheme and one tap would run it.
    static func isSafeExternalLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        // "https://share.kdigitalfreedom.app:...@evil.com" goes to evil.com: no honest link names a user
        if scheme == "http" || scheme == "https" { return url.user == nil && url.password == nil }
        return scheme == "mailto"
    }

    @MainActor
    static func open(_ link: KaChatInternalLink, fromChat: Bool = false) {
        // a wallet-only account opens what's about money, a chat-only one what's about people and gifts, and each says so for the
        // rest (signed out, the link waits as ever)
        if !AccountKind.isWhole, WalletManager.shared.currentWallet != nil {
            switch link {
            case .kaPost: return AccountKind.sayNotHere()
            case .profile, .publicChatRoom, .giftAsk:
                if WalletOnly.isOn { return AccountKind.sayNotHere() }
            case .hubSection(let tab) where tab.onThisAccount == nil: return AccountKind.sayNotHere()
            default: break
            }
        }
        switch link {
        case .profile(let address):
            openProfile(address: address)
        case .paymentRequest(let request):
            openPaymentRequest(request, fromChat: fromChat)
        case .kaPost(let txId):
            // KaPosts is back in KaChat (2026-11-21): the post opens in the feed.
            guard !txId.isEmpty else { return }
            KaPostsDeepLink.pendingPostTxId = txId
            NotificationCenter.default.post(name: .openKaPost, object: nil, userInfo: ["txId": txId])
        case .publicChatRoom(let channel):
            openPublicChatRoom(channel: channel)
        case .hubSection(let tab):
            // Pending first, so a cold start (no MainTabView yet) opens it once the tabs mount.
            PendingTabRoute.pending = tab
            NotificationCenter.default.post(name: .openHubSection, object: nil)
        case .gift(let link):
            KaspaGiftLinkRouter.shared.pending = .gift(link)
        case .invite(let link):
            KaspaGiftLinkRouter.shared.pending = .invite(link)
        case .giftAsk(let link):
            KaspaGiftLinkRouter.shared.pending = .ask(link)
        }
    }

    /// A payment request, from a chat or anywhere else, is paid right here (since 2026-11-21: KaPay
    /// is retired): Send Kaspa with it filled in. Your own shows it (amount, memo, the address it
    /// pays into) with its link to copy or share again (`PaymentRequestSheetPresenter`, in
    /// `MainTabView`).
    @MainActor
    static func openPaymentRequest(_ request: PaymentRequest, fromChat: Bool = false) {
        PaymentRequestRouter.shared.pending = request
    }

    /// A profile link carrying `chat=1` (KaPosts' Chat button).
    static func asksForChat(_ url: URL) -> Bool {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.contains { $0.name.lowercased() == "chat" && $0.value == "1" } ?? false
    }

    /// A saved contact or someone with a conversation here: a `?chat=1` link may open their chat
    /// straight away (audit 2026-11-24 #20).
    @MainActor
    static func isKnownChatPartner(_ address: String) -> Bool {
        let normalized = address.lowercased()
        if ContactsManager.shared.contacts.contains(where: { $0.address.lowercased() == normalized }) { return true }
        return ChatService.shared.conversations.contains { $0.contact.address.lowercased() == normalized }
    }

    /// Opens (or starts) the 1:1 chat with `address` - the route the Addresses screen's Chat
    /// takes. Your own address has no chat with itself, so it shows your User Info instead.
    @MainActor
    static func openChat(address: String) {
        guard !WalletOnly.isOn else { return AccountKind.sayNotHere() }
        let normalized = address.lowercased()
        guard KaspaAddress.isValidOnActiveNetwork(normalized) else { return }
        guard normalized != WalletManager.shared.currentWallet?.publicAddress.lowercased() else {
            openProfile(address: normalized)
            return
        }
        let contact = ContactsManager.shared.getOrCreateContact(address: normalized)
        _ = ChatService.shared.getOrCreateConversation(for: contact)
        // Pending first, for a cold start where the chat list isn't up to hear the post yet.
        ChatService.shared.pendingChatNavigation = contact.address
        NotificationCenter.default.post(name: .openChat, object: nil, userInfo: ["contactAddress": contact.address])
    }

    /// Someone's profile link - yours included - opens their User Info, from which Open Chat is
    /// one tap (see `ChatListView.openPendingProfile`).
    @MainActor
    private static func openProfile(address: String) {
        let normalized = address.lowercased()
        guard KaspaAddress.isValid(normalized) else { return }
        // a bot's link (its Share, owner 2026-12-10) opens its chat: a bot has no profile to see first, and starting it
        // adds it to Chats
        if let bot = KaChatBot.bot(for: normalized), let contact = bot.startChat() {
            ChatService.shared.pendingChatNavigation = contact.address
            NotificationCenter.default.post(name: .openChat, object: nil, userInfo: ["contactAddress": contact.address])
            return
        }
        // User Info, for anyone - yourself included (your own link shows your own card: name,
        // avatar, KNS profile, address, Share). The same screen a chat header or a group roster
        // opens, with Open Chat on it for anyone else, and their name and
        // avatar to check who the link is for before writing to them.
        let chatService = ChatService.shared
        let known = ContactsManager.shared.contacts.first { $0.address.lowercased() == normalized }?.address
            ?? chatService.conversations.first { $0.contact.address.lowercased() == normalized }?.contact.address
        chatService.pendingProfileAddress = known ?? normalized
        // marked a profile: Chats comes forward, the open chat stays under User Info (audit 2026-12-08-6 L34)
        NotificationCenter.default.post(name: .openChat, object: nil, userInfo: ["profile": true])
    }

    // MARK: Public Chats rooms (from KaPost, 2026-11-21)

    @MainActor
    private static func openPublicChatRoom(channel: String, attemptsLeft: Int = 20, owner: String? = nil) {
        // Re-validated here, the last gate before a name from a pasted link can create a row.
        guard let normalized = KaChatInternalLink.normalizeAndValidateChannel(channel) else { return }
        // for the account it was tapped under: never asked over the sign-in screen or in the next account (audit
        // 2026-12-08-3 L27)
        let current = WalletManager.shared.currentWallet?.publicAddress
        guard let current, owner == nil || owner == current else { return }
        let service = PublicChatService.shared
        // A room already on the list needs nothing. Anything else joins the user's list first,
        // once they say so: any app or post can hand over a link, and the name is whatever it
        // likes. Default rooms too since 2026-11-26 (owner): no room is in the list unasked.
        // On a cold start `channels` is empty until the account's store opens, so a room already
        // joined would be offered again: wait for the store (up to 10 s, as `openRoomFromPush`).
        if !service.isStoreReady {
            guard attemptsLeft > 0 else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                openPublicChatRoom(channel: normalized, attemptsLeft: attemptsLeft - 1, owner: current)
            }
            return
        }
        let listed = service.channels.contains { $0.channelName == normalized }
        guard listed else {
            confirmJoin(normalized) {
                // The store may have opened while the alert was up.
                if !PublicChatService.shared.channels.contains(where: { $0.channelName == normalized }) {
                    PublicChatService.shared.joinChannel(normalized)
                }
                navigateToPublicChatRoom(normalized)
            }
            return
        }
        navigateToPublicChatRoom(normalized)
    }

    @MainActor
    private static func navigateToPublicChatRoom(_ normalized: String) {
        PublicChatService.shared.pendingPublicChatNavigation = normalized
        NotificationCenter.default.post(name: .openPublicChat, object: nil, userInfo: ["channel": normalized])
    }

    /// A room handed to the Chats list that isn't in it (an old @mention in Profile's bell for a room
    /// since left): asked first, as a link is (owner, 2026-11-26: no room is added unasked).
    @MainActor
    static func askToJoinRoom(_ normalized: String) {
        confirmJoin(normalized, message: AppLocalization.string("This room isn't in your Public Chats. Add it?")) {
            if !PublicChatService.shared.channels.contains(where: { $0.channelName == normalized }) {
                PublicChatService.shared.joinChannel(normalized)
            }
            navigateToPublicChatRoom(normalized)
        }
    }

    /// Asks before a link adds a room. Waits a few seconds for a window on a cold start.
    @MainActor
    private static func confirmJoin(_ normalized: String, message askMessage: String? = nil, attemptsLeft: Int = 10,
                                    onJoin: @escaping @MainActor () -> Void) {
        guard let presenter = topViewController() else {
            guard attemptsLeft > 0 else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                confirmJoin(normalized, message: askMessage, attemptsLeft: attemptsLeft - 1, onJoin: onJoin)
            }
            return
        }
        let title = String(format: AppLocalization.string("Join #%@?"), normalized)
        var message = askMessage ?? AppLocalization.string("A link wants to add this room to your Public Chats.")
        if hasMixedScripts(normalized) {
            message += "\n\n" + AppLocalization.string("This name mixes letters from different alphabets, so it may be imitating another room.")
        }
        // the app's panel, never a system alert (audit 2026-12-10-4 L6)
        PanelQuestionLayer.present(title: title, note: message, choices: [
            // once the panel's layer has gone, so the room opens with nothing over it
            .init(title: "Join", icon: "plus", action: {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    onJoin()
                }
            }),
            .init(title: "Cancel", icon: "xmark"),
        ], over: presenter)
    }

    @MainActor
    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
        let window = scene?.windows.first(where: \.isKeyWindow)
            ?? scene?.windows.first { !$0.isHidden && $0.windowLevel == .normal }
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    /// Letters from more than one of the alphabets that share look-alike shapes, the way a
    /// Cyrillic "а" passes for a Latin "a" in a well-known room's name.
    private static func hasMixedScripts(_ name: String) -> Bool {
        var seen = Set<String>()
        for scalar in name.unicodeScalars where scalar.properties.isAlphabetic {
            switch scalar.value {
            case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F: seen.insert("latin")
            case 0x370...0x3FF, 0x1F00...0x1FFF: seen.insert("greek")
            case 0x400...0x52F, 0x2DE0...0x2DFF, 0xA640...0xA69F: seen.insert("cyrillic")
            case 0x530...0x58F: seen.insert("armenian")
            case 0x13A0...0x13FF, 0xAB70...0xABBF: seen.insert("cherokee")
            default: break
            }
        }
        return seen.count > 1
    }
}

/// Cold-start handoff for KaPosts links and notification taps - the notification alone is lost
/// if KaPostsView isn't mounted yet.
enum KaPostsDeepLink {
    static var pendingPostTxId: String?
    /// A route out of Posts just closed its screens (`MainTabView.closePostsScreens`): a composer closing now was closed
    /// by it (audit 2026-12-08 L29).
    static var routedOut = false
    private static var routeOutCount = 0

    /// Closes Posts' screens for a route out of them: a composer closing in the next moments drops what waited for it.
    /// Only the last route's own wait clears the mark (audit 2026-12-08-2 L27).
    @MainActor
    static func routeOut(keepingBell: Bool = false) {
        routedOut = true
        routeOutCount &+= 1
        let this = routeOutCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if routeOutCount == this { routedOut = false } }
        NotificationCenter.default.post(name: .kaPostsCloseCovers, object: nil,
                                        userInfo: [KaPostsView.closeCoversKeepsBell: keepingBell])
    }
    /// The scheduled-post reminder tapped - open the Scheduled screen on mount.
    static var pendingOpenScheduled = false
    /// Someone's KaPosts profile, asked for from another tab (a Public Chats member, a link).
    static var pendingProfileAddress: String?
    /// A pre-written post from another app, for the new-post composer.
    static var pendingComposeText: String?

    /// Posts switched off: nothing waits to open when it's turned back on.
    static func clearPending() {
        pendingPostTxId = nil
        pendingOpenScheduled = false
        pendingProfileAddress = nil
        pendingComposeText = nil
    }

    /// Someone's KaPost profile, from anywhere (an @mention, a room member, the bell). Your own
    /// opens the dock's Profile tab instead (owner, 2026-11-25), not a visitor's copy in Kaspa Hub.
    @MainActor
    static func openProfile(address: String) {
        if let me = WalletManager.shared.currentWallet?.publicAddress,
           me.lowercased() == address.lowercased() {
            NotificationCenter.default.post(name: .kaPostsCloseCovers, object: nil)
            NotificationCenter.default.post(name: .kaPostsSelectDockTab, object: AppTab.profile)
            return
        }
        // no Posts on a chat-only account: their User Info
        if ChatOnly.isOn { return KaChatLinkRouter.open(.profile(address: address)) }
        pendingProfileAddress = address
        NotificationCenter.default.post(name: .openKaPostsProfile, object: nil)
    }
}

extension Notification.Name {
    static let openChat = Notification.Name("openChat")
    /// A wallet receipt was tapped: the Wallet tab.
    static let openProfile = Notification.Name("openProfile")
    /// Wallet > Covenants > Kaspa Gifts (`GiftsRoute`).
    static let openGifts = Notification.Name("openGifts")
    static let openInvites = Notification.Name("openInvites")
    /// A fresh address a screen shows was found used on chain and passed over (`purpose`, `index`): the screen asks again
    /// (audit 2026-12-08-2 L13).
    static let freshSlotPassedOver = Notification.Name("freshSlotPassedOver")
    /// A route is putting a tab on screen: a tab's own sheets close, unless one can't be swiped away (a send under way)
    /// (audit 2026-12-08-3 M8).
    static let routeClosesTabSheets = Notification.Name("routeClosesTabSheets")
    /// A "Received" notification for one of your addresses was tapped: `OwnAddressRoute.pending`.
    static let openOwnAddress = Notification.Name("openOwnAddress")
    /// A token's Manage screen (a "Received kUSDT" notification): `TokenRoute.pending` names it.
    static let openToken = Notification.Name("openToken")
    /// A screen inside a dock tab (`InsideTabRoute`).
    static let openInsideTab = Notification.Name("openInsideTab")
    static let openGroup = Notification.Name("openGroup")
    /// A KaPosts post or notification: the KaPosts tab (`KaPostsDeepLink` says what to open).
    static let openKaPost = Notification.Name("openKaPost")
    /// Someone's KaPosts profile: `KaPostsDeepLink.pendingProfileAddress`.
    static let openKaPostsProfile = Notification.Name("openKaPostsProfile")
    /// A Public Chats room: `PublicChatService.pendingPublicChatNavigation`.
    static let openPublicChat = Notification.Name("openBroadcast")
}

/// KaChat's burst rule for parts of a long voice note or a multi-part photo, for room pushes (KaChat CLAUDE.md, "Parts
/// arrive as bare txIds"). The indexer pushes every part of a long voice note as its own
/// "Voice message", and the extension can't read a room push's part tag. So a voice
/// push from the same sender in the same room within 60 seconds of the last one is a later part:
/// it is listed without a banner, sound or badge, and the quiet entry before it is removed,
/// leaving the first banner and one quiet entry per note. Two separate voice messages from one
/// sender within a minute ring once; the room still shows both.
///
/// Banners the app posts itself while it is open (owner, 2026-11-22, after a TestFlight build
/// showed none in the app: "same should happen for messages I get in one-on-one chats, public
/// chats or group chats"). The app finds a new 1:1, group or room message on its own, through its
/// subscription, sweeps and polls, and banners it at once, so nothing waits on the push service.
/// One banner per message: the app's banner is skipped when that message's push is already in
/// Notification Center, and a push arriving after the app's banner is held back in `willPresent`
/// (`claim`). Only while the app is active; in the background and when closed, pushes alone.
@MainActor
enum InAppBanner {
    /// Marks the app's own banners, so `willPresent` lets them through.
    static let userInfoKey = "kachat_in_app_banner"
    /// A message older than this when the app finds it gets no banner: it's catch-up, not news.
    static let maxAgeMs: Int64 = 3 * 60 * 1000
    private static let window: TimeInterval = 15 * 60
    private static var claimed: [String: Date] = [:]

    /// True the first time a message (its txid) is claimed in the window.
    static func claim(_ txId: String) -> Bool {
        let key = txId.lowercased()
        guard !key.isEmpty else { return true }
        let now = Date()
        claimed = claimed.filter { now.timeIntervalSince($0.value) < window }
        guard claimed[key] == nil else { return false }
        claimed[key] = now
        return true
    }

    /// Whether a message with this block time (ms; 0 = not in a block yet) is recent enough.
    static func isRecent(blockTimeMs: Int64) -> Bool {
        guard blockTimeMs > 0 else { return true }
        return Int64(Date().timeIntervalSince1970 * 1000) - blockTimeMs <= maxAgeMs
    }

    /// Whether a push for this key already reached the phone (the notification extension's
    /// `recordPushArrival` ledger in the App Group): its txid, a room push's collapse id, or
    /// `kaposts:` + `KaPostsBannerLedger.key`. Covers the push you tapped to open the app, which
    /// is gone from Notification Center by the time the app looks there.
    nonisolated static func pushArrived(_ key: String) -> Bool {
        let lowered = key.lowercased()
        guard !lowered.isEmpty,
              let ledger = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier)?
                .dictionary(forKey: "push_arrivals_v1") as? [String: Double],
              let at = ledger[lowered] else { return false }
        return Date().timeIntervalSince1970 - at < 30 * 60
    }

    /// Records a push the app itself saw (`willPresent`, or a tap) in the same ledger, for a push
    /// the extension never saw: `address_activity` once came without mutable-content (the indexer
    /// sends it now), so nothing recorded it, and once it left Notification Center the catch-up
    /// posted a second "Received" for the same tx (audit 2026-11-24 notifications). Same window
    /// and cap as the extension's `recordPushArrival`.
    nonisolated static func notePushArrived(_ key: String) {
        let lowered = key.lowercased()
        guard !lowered.isEmpty,
              let defaults = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier) else { return }
        let now = Date().timeIntervalSince1970
        var ledger = (defaults.dictionary(forKey: "push_arrivals_v1") as? [String: Double]) ?? [:]
        ledger = ledger.filter { now - $0.value < 30 * 60 }
        ledger[lowered] = now
        if ledger.count > 500 {
            let keep = ledger.sorted { $0.value > $1.value }.prefix(500)
            ledger = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        defaults.set(ledger, forKey: "push_arrivals_v1")
    }

    /// Takes a push back out of the ledger: it was dropped unshown.
    nonisolated static func forgetPushArrival(_ keys: [String]) {
        guard let defaults = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier),
              var ledger = defaults.dictionary(forKey: "push_arrivals_v1") as? [String: Double] else { return }
        let before = ledger.count
        for key in keys { ledger[key.lowercased()] = nil }
        if ledger.count != before { defaults.set(ledger, forKey: "push_arrivals_v1") }
    }

    /// Whether a local push banner is a message's own.
    static func isOwn(_ notification: UNNotification) -> Bool {
        (notification.request.content.userInfo[userInfoKey] as? Bool) == true
    }

    /// The txid a push names: `tx_id` for chats and groups, else the request's id (a room push's
    /// `apns-collapse-id` is the message's txid).
    static func txId(of notification: UNNotification) -> String {
        (notification.request.content.userInfo["tx_id"] as? String) ?? notification.request.identifier
    }

    /// Posts the banner now, once per txid, only while the app is active, and not when the
    /// message's push is already showing. `sender`: whose picture it shows, as its push does.
    static func post(
        txId: String,
        title: String,
        subtitle: String? = nil,
        body: String,
        threadIdentifier: String,
        categoryIdentifier: String? = nil,
        sender: String? = nil,
        /// Who asked for a gift: a tap opens their chat.
        asker: String? = nil,
        sound: Bool,
        /// Kaspa received, in full words: K's own banner shows it (`ReceivedBanner`).
        received: String? = nil
    ) {
        guard UIApplication.shared.applicationState == .active, !txId.isEmpty else { return }
        guard !pushArrived(txId), claim(txId) else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        if let subtitle, !subtitle.isEmpty { content.subtitle = subtitle }
        content.body = body
        content.threadIdentifier = threadIdentifier
        if let categoryIdentifier { content.categoryIdentifier = categoryIdentifier }
        content.sound = sound ? .default : nil
        // whose banner it is, as the push extension stamps its own: a quick reply from it never goes from another account
        // (audit 2026-12-08-6 L28)
        let account = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        var info: [AnyHashable: Any] = [userInfoKey: true, "tx_id": txId]
        if let account { info["k_account"] = account }
        if let asker { info["k_asker"] = asker.lowercased() }
        if let received { info[ReceivedBanner.textKey] = received }
        content.userInfo = info
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { delivered in
            let lowered = txId.lowercased()
            let alreadyShown = delivered.contains { note in
                note.request.identifier.lowercased() == lowered
                    || (note.request.content.userInfo["tx_id"] as? String)?.lowercased() == lowered
            }
            guard !alreadyShown else { return }
            Task { @MainActor in
                // posted late, after a Log Out or switch: never shown for the account now signed in (L28)
                guard WalletManager.shared.currentWallet?.publicAddress.lowercased() == account else { return }
                // Show in Notifications (owner, 2026-12-19): as the push extension does it
                var shown: UNNotificationContent = NotificationPrivacy.inApp(content, hasSender: sender != nil)
                if let sender, NotificationPrivacy.showsSender {
                    shown = MessageNotification.dressed(
                        shown, sender: sender, isInPlace: !content.subtitle.isEmpty,
                        picture: await SenderPictureSync.shared.picture(of: sender)
                    )
                }
                do {
                    try await center.add(UNNotificationRequest(identifier: txId, content: shown, trigger: nil))
                } catch {
                    AppLog.log("[InAppBanner] Failed: %@", error.localizedDescription)
                }
            }
        }
    }
}

/// This only runs while KaChat is open (`willPresent`). With the app in the background or
/// closed, iOS shows every part's push as it arrives.
@MainActor
enum RoomVoicePushBursts {
    /// Parts go out one after another, a few seconds apart.
    private static let window: TimeInterval = 60
    /// The indexer's previews for a media envelope: "Voice message" for any file or audio today
    /// (a photo too), "Photo" once it tells photos apart (kachat-indexer
    /// docs/ROOM_VOICE_PART_PUSHES.md). Multi-part photos (`mediaPart`) burst the same way.
    private static let mediaPreviewKeys = ["Voice message", "Photo"]

    /// The previews as the indexer sends them and as the extension rewrote them into K's language (audit 2026-12-10-3
    /// L12: a non-English body never matched, so each part of a long voice note banner'd).
    private static var mediaPreviews: Set<String> {
        var previews = Set(mediaPreviewKeys)
        for key in mediaPreviewKeys {
            previews.insert(AppLocalization.string(key))
            previews.insert(Bundle.main.localizedString(forKey: key, value: nil, table: nil))
        }
        return previews
    }

    private struct Burst {
        var lastPush: Date
        /// The quiet notification the last later part left, to remove when the next arrives.
        var quietId: String?
    }

    private static var bursts: [String: Burst] = [:]

    /// True when this room push is a later part of a voice burst that already rang. Records
    /// the push either way.
    /// `isMedia`: the extension saw a voice or photo preview before Show in Notifications hid the text.
    static func isLaterPart(threadId: String, sender: String, body: String, identifier: String, isMedia: Bool = false) -> Bool {
        guard threadId.hasPrefix("broadcast:"),
              isMedia || mediaPreviews.contains(body.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        let now = Date()
        bursts = bursts.filter { now.timeIntervalSince($0.value.lastPush) < window }
        let owner = "\(threadId)|\(sender.lowercased())"
        guard let earlier = bursts[owner] else {
            bursts[owner] = Burst(lastPush: now, quietId: nil)
            return false
        }
        if let quietId = earlier.quietId {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [quietId])
        }
        bursts[owner] = Burst(lastPush: now, quietId: identifier)
        return true
    }
}

/// The Appearance setting (System / Light / Dark) on every UIKit window, all the time.
///
/// iOS draws the App Switcher card from a snapshot it takes when K leaves the screen, and again
/// whenever it wakes K in the background or the phone's own Light/Dark Mode flips. When that
/// happened while a window had no override, SwiftUI's `.preferredColorScheme` and UIKit disagreed
/// and the card came out half Light, half Dark (2026-11-23). So the override is set as each window
/// shows, and again on every scene change.
@MainActor
enum WindowAppearance {
    private static var style: UIUserInterfaceStyle = .unspecified
    private static var observers: [NSObjectProtocol] = []

    /// Called once at launch with the saved setting.
    static func install(_ appearance: AppAppearance) {
        style = uiStyle(for: appearance)
        guard observers.isEmpty else { return }
        let names: [Notification.Name] = [
            UIWindow.didBecomeVisibleNotification,
            UIWindow.didBecomeKeyNotification,
            UIScene.willEnterForegroundNotification,
            UIScene.didActivateNotification,
            UIScene.willDeactivateNotification,
            UIScene.didEnterBackgroundNotification,
        ]
        observers = names.map { name in
            // applied right away (not in a Task), so the override is in place before iOS takes the
            // snapshot that follows going to the background
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { applyToAllWindows() }
            }
        }
        applyToAllWindows()
    }

    /// A change in Settings > Appearance.
    static func set(_ appearance: AppAppearance) {
        style = uiStyle(for: appearance)
        applyToAllWindows()
    }

    /// The layout direction of K's language on UIKit (bars, sheets, system controls): SwiftUI gets it from
    /// `\.layoutDirection` at the root, UIKit from each window, its root view and new views (audit 2026-12-10-3 M7).
    /// System leaves the device's own direction.
    private static var semantic: UISemanticContentAttribute = .unspecified

    static func setLanguage(_ language: AppLanguage) {
        let next: UISemanticContentAttribute = language == .system
            ? .unspecified
            : (language.isRTL ? .forceRightToLeft : .forceLeftToRight)
        let changed = next != semantic
        semantic = next
        if changed || next != .unspecified { UIView.appearance().semanticContentAttribute = next }
        applyToAllWindows()
    }

    private static func applyLayoutDirection(to window: UIWindow) {
        if window.semanticContentAttribute != semantic { window.semanticContentAttribute = semantic }
        if let rootView = window.rootViewController?.view, rootView.semanticContentAttribute != semantic {
            rootView.semanticContentAttribute = semantic
        }
        if #available(iOS 17.0, *) {
            // An override that isn't set raises an exception when it's read, so `contains` always comes first: with a
            // language picked, K closed at every launch on iOS 17 and later (5.6, 2026-12-29).
            let isSet = window.traitOverrides.contains(UITraitLayoutDirection.self)
            let direction: UITraitEnvironmentLayoutDirection
            switch semantic {
            case .forceRightToLeft: direction = .rightToLeft
            case .forceLeftToRight: direction = .leftToRight
            default:
                if isSet { window.traitOverrides.remove(UITraitLayoutDirection.self) }
                return
            }
            if !isSet || window.traitOverrides.layoutDirection != direction { window.traitOverrides.layoutDirection = direction }
        }
    }

    private static func applyToAllWindows() {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                if window.overrideUserInterfaceStyle != style { window.overrideUserInterfaceStyle = style }
                applyLayoutDirection(to: window)
                // A sheet already up keeps the style it was shown with: a Theme picked inside one (the sign-in screen's
                // App Settings) left it in the old theme until it closed. Every presented sheet gets it too.
                var presented = window.rootViewController?.presentedViewController
                while let controller = presented {
                    if controller.overrideUserInterfaceStyle != style { controller.overrideUserInterfaceStyle = style }
                    presented = controller.presentedViewController
                }
            }
        }
    }

    private static func uiStyle(for appearance: AppAppearance) -> UIUserInterfaceStyle {
        switch appearance {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }
}

extension NotificationPrivacy {
    /// A notification K posts itself, as Settings > Notifications > Show in Notifications allows (the app's strings).
    static func inApp(_ content: UNNotificationContent, hasSender: Bool = false) -> UNNotificationContent {
        applied(content, hasSender: hasSender, newMessage: AppLocalization.string("New message"),
                newNotification: AppLocalization.string("New notification"))
    }
}
