import Foundation
import Combine
import UserNotifications
import UIKit
import DeviceCheck
import CryptoKit
import Security
import P256K

/// Manages push notification registration and indexer communication
@MainActor
final class PushNotificationManager: ObservableObject {
    static let shared = PushNotificationManager()

    // MARK: - Published State

    @Published private(set) var isRegistered = false
    @Published private(set) var permissionStatus: UNAuthorizationStatus = .notDetermined
    @Published private(set) var lastError: String?

    // MARK: - Private State

    private let tokenDefaultsKey = "push_device_token"
    private let registeredDefaultsKey = "push_registered"
    /// Base URL of the service the device last successfully registered with - lets a push-URL
    /// change unregister from the OLD service (both kept pushing = duplicate notifications).
    private let registeredBaseURLDefaultsKey = "push_registered_base_url"
    /// APNs environment ("development"/"production") the device last successfully registered
    /// with. A token minted for one environment is rejected by the other (`BadDeviceToken`), so
    /// installing a TestFlight build over an Xcode build must force a FULL re-registration
    /// rather than reusing the stale server record.
    private let registeredApnsEnvironmentDefaultsKey = "push_registered_apns_environment"
    /// App build the device last successfully registered from. A new build gets one FULL
    /// registration (POST) instead of trusting the persisted "registered" flag - installing a
    /// beta over the previous one left users with no pushes until they toggled notifications
    /// off and on, which is exactly the unregister + register this now does by itself.
    private let registeredBuildDefaultsKey = "push_registered_build"
    private let legacyKasiaUnregisterDoneKey = "push_legacy_kasia_unregister_done"
    private let deviceAuthCounterDefaultsKey = "push_device_auth_counter"

    private var deviceToken: String?
    private var pendingRegistration = false
    private var registrationInFlight = false
    /// Woken when the registration in flight ends (`waitForRegistrationToSettle`).
    private var registrationSettledWaiters: [CheckedContinuation<Void, Never>] = []
    /// Bumped by every `unregister()` (Log Out, an account switch, push off): a registration
    /// begun before it belongs to what was left and is never applied (audit 2026-12-06 M10).
    private var accountEpoch = 0
    private var lastDeviceTokenHandledAt: Date?
    private var registrationContinuation: CheckedContinuation<Void, Error>?
    private var registrationTimeoutTask: Task<Void, Never>?
    private var recentlyHandledPushes: [String: Date] = [:]
    private var retryTasks: [String: Task<Void, Never>] = [:]
    /// Which scheduling owns each `retryTasks` entry, so a finished task never clears a newer one.
    private var retryTaskTokens: [String: UUID] = [:]
    private var updateWatchedInFlight = false
    /// A watched-set PUT on the network, and who waits for it: an unregister goes after it, so its DELETE can't land first and the
    /// PUT bring the account left back (audit 2026-12-21 L-Push).
    private var watchedPutInFlight = false
    private var watchedPutWaiters: [CheckedContinuation<Void, Never>] = []
    private var updateWatchedPending = false
    private var updateWatchedTask: Task<Void, Never>?
    /// How long sign-out waits on the push service (see `unregister`).
    nonisolated static let unregisterWaitNs: UInt64 = 6_000_000_000
    /// Switching accounts waits less: the next registration waits for the unregister anyway.
    nonisolated static let switchWaitNs: UInt64 = 1_500_000_000
    /// The most of each kind the push service takes (kasia-indexer push.rs). It refuses a registration over any
    /// of them, so nothing would be pushed at all: K sends the most recent instead (audit 2026-12-03 M14).
    private static let maxWatched = 256
    /// After a refused or failed registration, not again before this: every chat change asked again.
    private var registrationRetryAfter: Date?
    private var registrationFailures = 0
    /// The push service and network the backoff was earned on: a different one (fixed in Connection Settings, or the
    /// network switched) is tried at once (audit 2026-12-07-4 L23).
    private var registrationBackoffTarget: String?

    private static var currentPushTarget: String {
        let settings = AppSettings.load()
        return "\(settings.networkType)|\(settings.pushIndexerURL)"
    }

    /// The backoff holds: refused before, by this same service on this network, and not long enough ago.
    private var registrationHeldBack: Bool {
        guard let registrationRetryAfter, registrationRetryAfter > Date(), registrationContinuation == nil else { return false }
        guard registrationBackoffTarget == Self.currentPushTarget else {
            registrationFailures = 0
            self.registrationRetryAfter = nil
            registrationBackoffTarget = nil
            return false
        }
        return true
    }
    /// The one unregister in progress. Log Out waits at most `unregisterWaitNs` for it, but it
    /// runs to the end, and a registration waits for it first: a DELETE that landed after the
    /// next account registered would wipe that account's registration.
    private var unregisterTask: Task<Void, Never>?
    /// Bumped by every successful registration; an older unregister's result then changes nothing.
    private var registrationGeneration = 0
    /// Set while an unregister the service hasn't confirmed is owed, so it's sent again later
    /// (`retryPendingUnregisterIfNeeded`) until it goes through or a registration replaces it.
    private let pendingUnregisterDefaultsKey = "push_pending_unregister"
    /// A pending push older than this is dropped unfetched (see `processPendingMessages`).
    private static let pendingMessageMaxAgeMs: Int64 = 3 * 24 * 60 * 60 * 1000
    private var lastWatchedUpdateAt: Date?
    private var lastWatchedUpdateSuccessAt: Date?
    private var lastWatchedSignature: String?
    private var inFlightWatchedSignature: String?
    // Backoff retry for failed watched-set updates - without it, a dropped update left the
    // indexer's group watch-list stale until an unrelated later trigger (the "some members
    // never get notified for some senders" bug).
    private var watchedUpdateRetryTask: Task<Void, Never>?
    private var watchedUpdateRetryAttempt = 0
    private var walletBindingConflictFingerprint: String?
    private var walletBindingConflictUntil: Date?
    private var lastWalletBindingConflictLogAt: Date?
    private let updateWatchedDebounce: TimeInterval = 1.0
    private let updateWatchedSuccessCooldown: TimeInterval = 10.0
    private let walletBindingConflictCooldown: TimeInterval = 15 * 60
    private let walletBindingConflictLogCooldown: TimeInterval = 60
    private var settingsObserver: NSObjectProtocol?
    private var conversationsCancellable: AnyCancellable?
    private var declinedContactsCancellable: AnyCancellable?
    private var groupsCancellable: AnyCancellable?
    private var groupMutedMembersCancellable: AnyCancellable?
    private var groupSilentCancellable: AnyCancellable?
    /// KaPost Block and Mute: re-sent to the push service and written for the notification
    /// extension whenever they change (audit 2026-11-21, #16).
    private var kaPostsModerationCancellable: AnyCancellable?
    /// App Group key: the x-only keys (64 hex) of everyone this account blocked or muted on
    /// KaPost. The notification extension blanks a KaPost push whose `actor_pubkey` is one of them.
    static let sharedKaPostsHiddenActorsKey = "shared_kaposts_hidden_actors"

    // MARK: - Constants

    private let registrationEndpoint = "/v1/push/register"
    private let updateEndpoint = "/v1/push/update"
    private let unregisterEndpoint = "/v1/push/unregister"
    private let challengeEndpoint = "/v1/push/challenge"
    private let pushAuthDomain = "kchat-push-auth:v1"
    private let pushDeviceAuthDomain = "kchat-push-device-auth:v1"
    private let pushDeviceAuthScheme = "device_key_v1"

    // MARK: - Initialization

    private init() {
        loadPersistedState()
        observeSettingsChanges()
        observeConversationVisibilityChanges()
        Task {
            await checkPermissionStatus()
        }
        // next turn: the moderation store reads the wallet as it's made
        Task { @MainActor [weak self] in self?.observeKaPostsModeration() }
    }

    /// Block and Mute on KaPost reach the push service (`kaposts_blocked_pubkeys`) and the
    /// notification extension (App Group), so neither rings the lock screen while K is in the
    /// background (audit 2026-11-21, #16).
    private func observeKaPostsModeration() {
        let store = KaPostsModerationStore.shared
        kaPostsModerationCancellable = store.$muted.combineLatest(store.$blocked)
            .map { muted, blocked in muted.union(blocked) }
            .removeDuplicates()
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.syncKaPostsHiddenActorsForExtension()
                Task { await self.updateWatchedAddresses() }
            }
    }

    /// Everyone this account blocked or muted on KaPost, as KaPost pubkeys (66-hex compressed;
    /// the push service compares the x-only part). Empty without a KaPost identity.
    private func collectKaPostsHiddenPubkeys() -> [String] {
        let store = KaPostsModerationStore.shared
        let hidden = Set(store.blocked.union(store.muted).map { $0.lowercased() })
        return hidden.sorted().compactMap { address in
            guard let parsed = KaspaAddress(address: address), parsed.type == .pubKey, parsed.payload.count == 32 else { return nil }
            return "02" + parsed.payload.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// Writes the blocked and muted KaPost keys (x-only) where the notification extension reads
    /// them. Cleared (an empty list) while signed out.
    func syncKaPostsHiddenActorsForExtension() {
        let xonly = collectKaPostsHiddenPubkeys().map { String($0.dropFirst(2)) }
        UserDefaults(suiteName: SharedDataManager.appGroupIdentifier)?.set(xonly, forKey: Self.sharedKaPostsHiddenActorsKey)
    }

    deinit {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
        conversationsCancellable?.cancel()
        declinedContactsCancellable?.cancel()
        groupsCancellable?.cancel()
        groupMutedMembersCancellable?.cancel()
        groupSilentCancellable?.cancel()
    }

    // MARK: - Public API

    /// Request permission, register with APNs, and wait for indexer registration.
    func requestPermissionAndRegisterAndWaitForIndexer() async throws {
        let center = UNUserNotificationCenter.current()

        let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])

        await MainActor.run {
            permissionStatus = granted ? .authorized : .denied
        }

        guard granted else {
            throw PushError.permissionDenied
        }

        guard registrationContinuation == nil else {
            throw PushError.registrationInProgress
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            registrationContinuation = continuation
            pendingRegistration = true

            registrationTimeoutTask?.cancel()
            registrationTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                // cancelled by a finished registration: never a timeout (audit 2026-12-10 L8)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self?.completeRegistration(with: PushError.registrationTimedOut)
                }
            }

            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    /// False when this network has no usable push service address (testnet until its indexer
    /// is published). Every push-service call is skipped then: a blank base would otherwise
    /// produce path-only requests that iOS rejects as "unsupported URL".
    private var hasPushService: Bool {
        KasiaAPIClient.isUsableBaseURL(AppSettings.load().pushIndexerURL)
    }

    /// Reads the permission first: it's only otherwise set at launch and by Settings, so a
    /// prompt answered elsewhere (Chats asks on a fresh install) would count only after a relaunch.
    func refreshRegistrationIfNeeded() {
        Task { await checkPermissionStatus() }
    }

    /// For code outside this class that asked iOS for notification permission: call it once the
    /// prompt is answered, so registration starts now rather than at the next app-active.
    func permissionPromptFinished() {
        Task { await checkPermissionStatus() }
    }

    private func applyRegistrationRefresh() {
        retryPendingUnregisterIfNeeded()
        let settings = AppSettings.load()
        guard settings.notificationMode == .remotePush else { return }
        // No push service on this network (testnet has none yet). The service this device
        // registered with on the other network would keep pushing that network's messages
        // here, so tell it to stop, and stay unregistered.
        if !hasPushService {
            Task { await leavePushServiceOfOtherNetworkIfNeeded() }
            return
        }
        guard permissionStatus == .authorized || permissionStatus == .provisional else { return }
        guard registrationContinuation == nil else { return }

        if deviceToken == nil {
            pendingRegistration = true
            UIApplication.shared.registerForRemoteNotifications()
            return
        }

        // Ask iOS for the current token on every refresh too (Apple's advice: once per launch).
        // A saved token can be stale - reissued with a reinstall or an environment switch - and
        // `didRegisterForRemoteNotifications` re-registers in full when the answer differs.
        UIApplication.shared.registerForRemoteNotifications()

        if shouldDeferRegistrationForWalletBindingConflict() {
            return
        }

        if isRegistered {
            Task {
                await updateWatchedAddresses()
            }
            return
        }

        guard hasAnythingToWatch(watchedAddresses: collectWatchedAddresses(), watchedGroupIds: []) else { return }
        // the backoff holds here too: a refused registration was sent again on every activation and every settings save
        // (Android's audit 2026-12-07, 16)
        if registrationHeldBack { return }

        Task {
            do {
                try await registerWithIndexer()
            } catch {
                backOffRegistration(after: error)
                lastError = error.localizedDescription
                AppLog.log("[Push] Refresh registration failed: %@", error.localizedDescription)
                if registrationContinuation != nil {
                    completeRegistration(with: error)
                }
            }
        }
    }

    /// Force re-registration with the indexer when push reliability appears degraded.
    func forceReregister(reason: String) async {
        let settings = AppSettings.load()
        guard settings.notificationMode == .remotePush else { return }
        guard permissionStatus == .authorized || permissionStatus == .provisional else {
            AppLog.log("[Push] Skipping forced re-registration - permission not granted")
            return
        }
        guard registrationContinuation == nil else {
            AppLog.log("[Push] Skipping forced re-registration - explicit registration flow in progress")
            return
        }

        if deviceToken == nil {
            pendingRegistration = true
            UIApplication.shared.registerForRemoteNotifications()
            AppLog.log("[Push] Forced re-registration requested (%@), refreshing APNs token", reason)
            return
        }

        if shouldDeferRegistrationForWalletBindingConflict() {
            return
        }

        do {
            try await registerWithIndexer()
            AppLog.log("[Push] Forced re-registration succeeded (%@)", reason)
        } catch {
            lastError = error.localizedDescription
            AppLog.log("[Push] Forced re-registration failed (%@): %@",
                  reason,
                  error.localizedDescription)
        }
    }

    /// Called from AppDelegate when APNs token received
    func didRegisterForRemoteNotifications(deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02.2hhx", $0) }.joined()
        let previousToken = self.deviceToken
        if token == self.deviceToken,
           let last = lastDeviceTokenHandledAt,
           Date().timeIntervalSince(last) < 5 {
            return
        }
        lastDeviceTokenHandledAt = Date()
        self.deviceToken = token
        if previousToken != token {
            clearWalletBindingConflictCooldown()
        }
        persistDeviceToken(token)

        AppLog.log("[Push] Received APNs token: %@...%@",
              String(token.prefix(8)), String(token.suffix(8)))

        // APNs handed out a DIFFERENT token while the service still holds the old one (a
        // reinstall or an update can reissue it). Nothing else re-registers in that state -
        // the persisted "registered" flag steered every later refresh into a PUT for the old
        // token - so every push went to a token this device no longer has. Full register now.
        if let previousToken, previousToken != token, isRegistered, !pendingRegistration {
            AppLog.log("[Push] APNs token changed - re-registering with the new token")
            isRegistered = false
            persistRegistrationStatus(false)
            guard !registrationInFlight else { return }
            Task {
                do {
                    try await registerWithIndexer()
                } catch {
                    lastError = error.localizedDescription
                    AppLog.log("[Push] Re-registration after token change failed: %@", error.localizedDescription)
                }
            }
            return
        }

        // If we were waiting for registration, complete it
        if pendingRegistration {
            pendingRegistration = false
            if registrationInFlight {
                Task {
                    await self.waitForInFlightRegistrationIfNeeded()
                }
                return
            }
            Task {
                do {
                    try await registerWithIndexer()
                    await MainActor.run {
                        self.completeRegistration()
                    }
                } catch {
                    AppLog.log("[Push] Failed to register with indexer: %@", error.localizedDescription)
                    lastError = error.localizedDescription
                    await MainActor.run {
                        self.completeRegistration(with: error)
                    }
                }
            }
        }
    }

    /// Called from AppDelegate when APNs registration fails
    func didFailToRegisterForRemoteNotifications(error: Error) {
        AppLog.log("[Push] APNs registration failed: %@", error.localizedDescription)
        pendingRegistration = false
        lastError = error.localizedDescription
        completeRegistration(with: error)
    }

    /// Register device with indexer, including watched addresses
    func registerWithIndexer() async throws {
        // Whose registration this is, before the first await: an account switch or Log Out while
        // it runs makes it stale (audit 2026-12-06 M10).
        let owner = WalletManager.shared.currentWallet?.publicAddress
        let epoch = accountEpoch
        var isStale: Bool { accountEpoch != epoch || WalletManager.shared.currentWallet?.publicAddress != owner }
        guard hasPushService else {
            await leavePushServiceOfOtherNetworkIfNeeded()
            throw PushError.noPushService
        }
        await unregisterFromSupersededServiceIfNeeded()
        // An unregister still running (Log Out a moment ago) goes first, so its DELETE can't
        // land after this registration and wipe it.
        if let pendingUnregister = unregisterTask {
            await pendingUnregister.value
        }
        guard let token = deviceToken else {
            throw PushError.noDeviceToken
        }
        guard !registrationInFlight else {
            return
        }
        // The account changed while this waited: the new one's sign-in registers it.
        guard !isStale else { return }
        registrationInFlight = true
        defer {
            registrationInFlight = false
            let waiters = registrationSettledWaiters
            registrationSettledWaiters = []
            waiters.forEach { $0.resume() }
        }

        let settings = AppSettings.load()
        let watchedAddresses = collectWatchedAddresses()
        // nil = transient keychain failure loading a group bag; register with what we have (the
        // retry-capable watched-update path heals the group list afterwards).
        let watchedGroupIds = collectWatchedGroupIds() ?? []
        let aliases = collectAliases(forWatchedAddresses: watchedAddresses)
        let primaryAddress = collectPrimaryAddress()

        // Group ids alone are a valid registration - requiring a non-empty 1:1 list meant a user
        // with groups but no push-eligible 1:1 chats never registered for group pushes at all.
        // Received KAS and .kachat pushes need no chat at all (audit 2026-11-24 notifications:
        // an account with no chats never registered, so they could never be turned on): the
        // service takes any of chats, groups, watch-only addresses or the primary address.
        guard hasAnythingToWatch(watchedAddresses: watchedAddresses, watchedGroupIds: watchedGroupIds) else {
            throw PushError.noWatchedAddresses
        }

        for attempt in 0..<2 {
            let (statusCode, reason) = try await submitRegistrationRequest(
                settings: settings,
                token: token,
                watchedAddresses: watchedAddresses,
                watchedGroupIds: watchedGroupIds,
                aliases: aliases,
                primaryAddress: primaryAddress
            )
            if isStale {
                // The account this was for has gone (Log Out, a switch): nothing of its answer is
                // kept, and the account now signed in registers itself, since its own call may
                // have been skipped while this was in flight (audit 2026-12-06 M10).
                AppLog.log("[Push] Registration answered (status %d) after the account changed; not applied", statusCode)
                registerAgainForCurrentAccount()
                return
            }
            if statusCode == 200 {
                applySuccessfulRegistration(
                    watchedAddresses: watchedAddresses,
                    watchedGroupIds: watchedGroupIds,
                    aliases: aliases,
                    primaryAddress: primaryAddress
                )
                return
            }
            if isWalletBindingConflict(statusCode: statusCode, reason: reason), attempt == 0 {
                let recovered = await attemptWalletBindingRecoveryUnregister(
                    token: token,
                    watchedAddresses: watchedAddresses,
                    aliases: aliases
                )
                if recovered {
                    continue
                }
            }
            if isWalletBindingConflict(statusCode: statusCode, reason: reason) {
                activateWalletBindingConflictCooldown(reason: reason)
            }
            throw PushError.registrationFailed(statusCode: statusCode, reason: reason)
        }
    }

    /// After a stale registration: register the account signed in now, once this one has ended.
    private func registerAgainForCurrentAccount() {
        guard WalletManager.shared.currentWallet != nil, deviceToken != nil,
              AppSettings.load().notificationMode == .remotePush else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.waitForRegistrationToSettle()
            do {
                try await self.registerWithIndexer()
            } catch {
                self.lastError = error.localizedDescription
                AppLog.log("[Push] Registration for the new account failed: %@", error.localizedDescription)
            }
        }
    }

    /// Returns once no registration is in flight.
    private func endWatchedPut() {
        guard watchedPutInFlight else { return }
        watchedPutInFlight = false
        let waiters = watchedPutWaiters
        watchedPutWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func waitForWatchedPutToSettle() async {
        while watchedPutInFlight {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                watchedPutWaiters.append(continuation)
            }
        }
    }

    private func waitForRegistrationToSettle() async {
        while registrationInFlight {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                registrationSettledWaiters.append(continuation)
            }
        }
    }

    private func submitRegistrationRequest(
        settings: AppSettings,
        token: String,
        watchedAddresses: [String],
        watchedGroupIds: [String],
        aliases: [String],
        primaryAddress: String?
    ) async throws -> (Int, String?) {
        guard let url = URL(string: "\(settings.pushIndexerURL)\(registrationEndpoint)") else {
            AppLog.log("[Push] Invalid push service URL: %@", settings.pushIndexerURL)
            throw PushError.invalidResponse
        }
        let auth = try await buildPushAuth(
            method: "POST",
            path: registrationEndpoint,
            deviceToken: token,
            watchedAddresses: watchedAddresses,
            watchedGroupIds: groupIdsToSend(watchedGroupIds),
            primaryAddress: primaryAddress,
            aliases: aliases
        )

        #if targetEnvironment(macCatalyst)
        let platform = "macos"
        #else
        let platform = "ios"
        #endif

        let kinds = AppSettings.load()
        // Posts switched off: every Posts kind off too, not only the key left out (audit 2026-11-28 M3)
        let postsOn = KaPostsFeature.isEnabled
        let request = PushRegistrationRequest(
            deviceToken: token,
            platform: platform,
            watchedAddresses: watchedAddresses,
            watchedGroupIds: groupIdsToSend(watchedGroupIds),
            // Public Chats and KaPosts (back since 2026-11-21): the rooms whose bell is on, and
            // this account's KaPosts key with its per-kind switches, as KaPost registers them.
            watchedPublicChatChannels: collectWatchedPublicChatChannels(),
            hiddenPublicChatSenders: collectHiddenPublicChatSenders(),
            kapostsPubkey: collectKaPostsPubkey(),
            kapostsNotifyLikes: (postsOn && kinds.kaPostsNotifyLikes),
            kapostsNotifyDislikes: (postsOn && kinds.kaPostsNotifyDislikes),
            kapostsNotifyComments: (postsOn && kinds.kaPostsNotifyComments),
            kapostsNotifyReposts: (postsOn && kinds.kaPostsNotifyReposts),
            kapostsNotifyFollows: (postsOn && kinds.kaPostsNotifyFollows),
            kapostsNotifyMentions: (postsOn && kinds.kaPostsNotifyMentions),
            notifySound: kinds.incomingNotificationSoundEnabled,
            kapostsWatchAuthors: collectKaPostsWatchAuthors(),
            kapostsBlockedPubkeys: collectKaPostsPubkey() == nil ? [] : collectKaPostsHiddenPubkeys(),
            primaryAddress: primaryAddress,
            aliases: aliases,
            apnsEnvironment: ApnsEnvironment.current.rawValue,
            app: Self.appMarker,
            watchOnlyAddresses: collectWatchOnlyAddresses(),
            giftAddresses: collectGiftAddresses(),
            giftRequestPots: collectGiftRequestPots(),
            vaultAddresses: collectVaultAddresses(),
            auth: auth
        )

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONEncoder().encode(request)
        urlRequest.timeoutInterval = 30

        let (responseData, response) = try await URLSession.shared.data(for: urlRequest)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PushError.invalidResponse
        }
        let reason = parseIndexerError(from: responseData)
        return (httpResponse.statusCode, reason)
    }

    private func applySuccessfulRegistration(
        watchedAddresses: [String],
        watchedGroupIds: [String],
        aliases: [String],
        primaryAddress: String?
    ) {
        isRegistered = true
        lastError = nil
        registrationFailures = 0
        registrationRetryAfter = nil
        persistRegistrationStatus(true)
        // This registration replaced anything an earlier unregister still owed the service.
        registrationGeneration += 1
        UserDefaults.standard.removeObject(forKey: pendingUnregisterDefaultsKey)
        UserDefaults.standard.set(AppSettings.load().pushIndexerURL, forKey: registeredBaseURLDefaultsKey)
        UserDefaults.standard.set(ApnsEnvironment.current.rawValue, forKey: registeredApnsEnvironmentDefaultsKey)
        UserDefaults.standard.set(Self.currentBuildIdentifier, forKey: registeredBuildDefaultsKey)
        clearWalletBindingConflictCooldown()
        lastWatchedSignature = buildWatchedSignature(
            watchedAddresses: watchedAddresses,
            watchedGroupIds: watchedGroupIds,
            aliases: aliases,
            primaryAddress: primaryAddress
        )
        lastWatchedUpdateSuccessAt = Date()
        inFlightWatchedSignature = nil

        SharedDataManager.syncContactsForExtension()

        AppLog.log("[Push] Registered with indexer, watching %d addresses", watchedAddresses.count)
        if registrationContinuation != nil {
            completeRegistration()
        }
    }

    private func attemptWalletBindingRecoveryUnregister(
        token: String,
        watchedAddresses: [String],
        aliases: [String]
    ) async -> Bool {
        let settings = AppSettings.load()
        guard hasPushService,
              let url = URL(string: "\(settings.pushIndexerURL)\(unregisterEndpoint)") else {
            return false
        }

        let auth: PushAuthRequest?
        do {
            auth = try await buildPushAuth(
                method: "DELETE",
                path: unregisterEndpoint,
                deviceToken: token,
                // exactly what the service's unregister checks: no addresses, no group line, no primary, no aliases
                // (`authenticate_unregister_request`, the legacy form). Signed with these, the wallet binding never matched
                // (audit 2026-12-17-2).
                watchedAddresses: [],
                watchedGroupIds: nil,
                primaryAddress: nil,
                aliases: []
            )
        } catch {
            AppLog.log("[Push] Recovery unregister auth build failed: %@", error.localizedDescription)
            return false
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "DELETE"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try? JSONEncoder().encode(
            PushUnregisterRequest(deviceToken: token, auth: auth)
        )
        urlRequest.timeoutInterval = 30

        do {
            let (responseData, response) = try await URLSession.shared.data(for: urlRequest)
            guard let httpResponse = response as? HTTPURLResponse else {
                return false
            }
            if httpResponse.statusCode == 200 {
                isRegistered = false
                persistRegistrationStatus(false)
                AppLog.log("[Push] Recovery unregister succeeded, retrying register")
                return true
            }
            let reason = parseIndexerError(from: responseData) ?? "unknown"
            AppLog.log("[Push] Recovery unregister failed: status=%d reason=%@", httpResponse.statusCode, reason)
            return false
        } catch {
            AppLog.log("[Push] Recovery unregister error: %@", error.localizedDescription)
            return false
        }
    }

    private func waitForInFlightRegistrationIfNeeded() async {
        // Another registration attempt is already in-flight. Wait for it to settle so the
        // explicit "register and wait" path doesn't falsely time out.
        for _ in 0..<120 {
            if !registrationInFlight {
                break
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard registrationContinuation != nil else { return }
        if registrationInFlight {
            return
        }
        if isRegistered {
            completeRegistration()
            return
        }
        if let lastError {
            completeRegistration(with: PushError.authFailed(reason: lastError))
        }
    }

    private func completeRegistration(with error: Error? = nil) {
        pendingRegistration = false
        registrationTimeoutTask?.cancel()
        registrationTimeoutTask = nil

        guard let continuation = registrationContinuation else { return }
        registrationContinuation = nil

        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    /// Only the push service refusing counts toward the backoff: no token, no service, a timeout or no network says
    /// nothing about the next try, which then waited up to ~16 minutes (audit 2026-12-07-2 L17).
    private func backOffRegistration(after error: Error) {
        switch error as? PushError {
        case .registrationFailed, .authFailed, .invalidResponse, .updateFailed:
            let target = Self.currentPushTarget
            if registrationBackoffTarget != target { registrationFailures = 0 }
            registrationBackoffTarget = target
            registrationFailures += 1
            registrationRetryAfter = Date().addingTimeInterval(min(1800, 30 * pow(2, Double(min(registrationFailures, 6) - 1))))
        default:
            break
        }
    }

    /// Update watched addresses (call when contacts change)
    func updateWatchedAddresses() async {
        guard deviceToken != nil else { return }
        guard hasPushService else { return }

        if !isRegistered {
            guard hasAnythingToWatch(watchedAddresses: collectWatchedAddresses(), watchedGroupIds: []) else { return }
            if shouldDeferRegistrationForWalletBindingConflict() {
                return
            }
            if registrationHeldBack { return }
            do {
                try await registerWithIndexer()
            } catch {
                backOffRegistration(after: error)
                lastError = error.localizedDescription
                AppLog.log("[Push] Failed to register with indexer while updating watched addresses: %@",
                      error.localizedDescription)
                if registrationContinuation != nil {
                    completeRegistration(with: error)
                }
            }
            return
        }

        // The signature of what's pending is built once, when the pending update drains, not on
        // every trigger of a burst (audit 2026-12-10 L8).
        if updateWatchedInFlight || updateWatchedTask != nil {
            updateWatchedPending = true
            return
        }

        let now = Date()
        if let last = lastWatchedUpdateAt,
           now.timeIntervalSince(last) < updateWatchedDebounce {
            updateWatchedPending = true
            if updateWatchedTask == nil {
                let delay = updateWatchedDebounce - now.timeIntervalSince(last)
                updateWatchedTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    // cancelled by a direct update: that one runs instead, and this mustn't clear
                    // a newer debounce task (audit 2026-12-10 L8)
                    guard !Task.isCancelled else { return }
                    await self?.runWatchedUpdate(fromDebounceTask: true)
                }
            }
            return
        }
        let signature = buildWatchedSignature()
        if let lastSig = lastWatchedSignature,
           signature == lastSig,
           let lastSuccess = lastWatchedUpdateSuccessAt,
           now.timeIntervalSince(lastSuccess) < updateWatchedSuccessCooldown {
            return
        }

        lastWatchedUpdateAt = now
        await runWatchedUpdate()
    }

    private func runWatchedUpdate(fromDebounceTask: Bool = false) async {
        // Whose update this is, before the first await, as `registerWithIndexer` (audit 2026-12-21 L-Push): an answer that comes
        // after Log Out or a switch changes nothing.
        let owner = WalletManager.shared.currentWallet?.publicAddress
        let epoch = accountEpoch
        var isStale: Bool { accountEpoch != epoch || WalletManager.shared.currentWallet?.publicAddress != owner }
        // CRITICAL: when running INSIDE the debounce task, do NOT cancel it - cancelling the very
        // task this code executes in poisons the subsequent URLSession call (it throws .cancelled),
        // which silently dropped every debounced update. Roster changes emit in bursts, so group
        // watch-list updates were routinely lost this way (members missing pushes per-sender).
        if fromDebounceTask {
            updateWatchedTask = nil
        } else {
            updateWatchedTask?.cancel()
            updateWatchedTask = nil
        }
        // After the task is cleared: left set while unregistered, it would swallow every later update.
        guard let token = deviceToken, isRegistered else {
            updateWatchedPending = false
            return
        }
        if updateWatchedInFlight {
            updateWatchedPending = true
            return
        }
        updateWatchedInFlight = true
        defer {
            updateWatchedInFlight = false
        }

        let settings = AppSettings.load()
        let watchedAddresses = collectWatchedAddresses()
        // nil = a group bag failed to load (transient keychain hiccup). Abort + retry rather than
        // submit a truncated list - the indexer treats the update as a full replace, so a partial
        // list silently DELETES the missing groups' subscriptions server-side.
        guard let watchedGroupIds = collectWatchedGroupIds() else {
            AppLog.log("[Push] Group bag read failed - skipping watched update to avoid truncating server list; will retry")
            inFlightWatchedSignature = nil
            scheduleWatchedUpdateRetry()
            return
        }
        let aliases = collectAliases(forWatchedAddresses: watchedAddresses)
        let primaryAddress = collectPrimaryAddress()
        // Only unregister when there is NOTHING left to watch. Group ids alone are a valid
        // registration - unregistering whenever the 1:1 list was empty killed ALL group pushes for
        // users with groups but no push-eligible 1:1 chats.
        if !hasAnythingToWatch(watchedAddresses: watchedAddresses, watchedGroupIds: watchedGroupIds) {
            AppLog.log("[Push] No eligible chats for push, unregistering device from indexer")
            // through the shared task, so a registration right after waits for it
            await startUnregisterTask().value
            lastWatchedSignature = ""
            lastWatchedUpdateSuccessAt = Date()
            inFlightWatchedSignature = nil
            updateWatchedPending = false
            return
        }
        let signature = buildWatchedSignature(
            watchedAddresses: watchedAddresses,
            watchedGroupIds: watchedGroupIds,
            aliases: aliases,
            primaryAddress: primaryAddress
        )
        inFlightWatchedSignature = signature

        let auth: PushAuthRequest
        do {
            auth = try await buildPushAuth(
                method: "PUT",
                path: updateEndpoint,
                deviceToken: token,
                watchedAddresses: watchedAddresses,
                watchedGroupIds: groupIdsToSend(watchedGroupIds),
                primaryAddress: primaryAddress,
                aliases: aliases
            )
        } catch {
            lastError = error.localizedDescription
            AppLog.log("[Push] Failed to build auth for watched update: %@", error.localizedDescription)
            inFlightWatchedSignature = nil
            scheduleWatchedUpdateRetry()
            return
        }
        guard !isStale else {
            inFlightWatchedSignature = nil
            return
        }

        let kinds = AppSettings.load()
        // Posts switched off: every Posts kind off too, not only the key left out (audit 2026-11-28 M3)
        let postsOn = KaPostsFeature.isEnabled
        let request = PushUpdateRequest(
            deviceToken: token,
            watchedAddresses: watchedAddresses,
            watchedGroupIds: groupIdsToSend(watchedGroupIds),
            // Public Chats and KaPosts (back since 2026-11-21): the rooms whose bell is on, and
            // this account's KaPosts key with its per-kind switches, as KaPost registers them.
            watchedPublicChatChannels: collectWatchedPublicChatChannels(),
            hiddenPublicChatSenders: collectHiddenPublicChatSenders(),
            kapostsPubkey: collectKaPostsPubkey(),
            kapostsNotifyLikes: (postsOn && kinds.kaPostsNotifyLikes),
            kapostsNotifyDislikes: (postsOn && kinds.kaPostsNotifyDislikes),
            kapostsNotifyComments: (postsOn && kinds.kaPostsNotifyComments),
            kapostsNotifyReposts: (postsOn && kinds.kaPostsNotifyReposts),
            kapostsNotifyFollows: (postsOn && kinds.kaPostsNotifyFollows),
            kapostsNotifyMentions: (postsOn && kinds.kaPostsNotifyMentions),
            notifySound: kinds.incomingNotificationSoundEnabled,
            kapostsWatchAuthors: collectKaPostsWatchAuthors(),
            kapostsBlockedPubkeys: collectKaPostsPubkey() == nil ? [] : collectKaPostsHiddenPubkeys(),
            primaryAddress: primaryAddress,
            aliases: aliases,
            apnsEnvironment: ApnsEnvironment.current.rawValue,
            app: Self.appMarker,
            watchOnlyAddresses: collectWatchOnlyAddresses(),
            giftAddresses: collectGiftAddresses(),
            giftRequestPots: collectGiftRequestPots(),
            vaultAddresses: collectVaultAddresses(),
            auth: auth
        )

        guard let url = URL(string: "\(settings.pushIndexerURL)\(updateEndpoint)") else {
            AppLog.log("[Push] Invalid push service URL: %@", settings.pushIndexerURL)
            inFlightWatchedSignature = nil
            return
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "PUT"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try? JSONEncoder().encode(request)
        urlRequest.timeoutInterval = 30

        watchedPutInFlight = true
        defer { endWatchedPut() }
        do {
            let (responseData, response) = try await URLSession.shared.data(for: urlRequest)
            endWatchedPut()
            guard !isStale else {
                AppLog.log("[Push] Watched update answered after the account changed: not applied")
                inFlightWatchedSignature = nil
                // what the new account asked for meanwhile still goes (audit 2026-12-21 review)
                await drainWatchedPending()
                return
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                AppLog.log("[Push] Failed to update watched addresses: invalid response")
                inFlightWatchedSignature = nil
                scheduleWatchedUpdateRetry()
                return
            }
            guard httpResponse.statusCode == 200 else {
                let reason = parseIndexerError(from: responseData) ?? "unknown"
                if isWalletBindingConflict(statusCode: httpResponse.statusCode, reason: reason) {
                    let recovered = await attemptWalletBindingRecoveryUnregister(
                        token: token,
                        watchedAddresses: watchedAddresses,
                        aliases: aliases
                    )
                    if recovered {
                        do {
                            try await registerWithIndexer()
                        } catch {
                            lastError = error.localizedDescription
                        }
                        return
                    }
                    activateWalletBindingConflictCooldown(reason: reason)
                    return
                }
                if httpResponse.statusCode == 404 {
                    // The service does not know this device any more - a PUT can never fix
                    // that, and retrying it on a backoff only kept the pushes dead. Register
                    // from scratch.
                    AppLog.log("[Push] Watched update answered 404 - device unknown to the service, re-registering")
                    inFlightWatchedSignature = nil
                    isRegistered = false
                    persistRegistrationStatus(false)
                    do {
                        try await registerWithIndexer()
                    } catch {
                        lastError = error.localizedDescription
                        AppLog.log("[Push] Re-registration after 404 failed: %@", error.localizedDescription)
                    }
                    return
                }
                AppLog.log("[Push] Failed to update watched addresses: status=%d reason=%@", httpResponse.statusCode, reason)
                inFlightWatchedSignature = nil
                scheduleWatchedUpdateRetry()
                return
            }

            // Sync contacts to shared container
            SharedDataManager.syncContactsForExtension()

            lastWatchedSignature = signature
            lastWatchedUpdateSuccessAt = Date()
            // Success - reset the failure backoff.
            watchedUpdateRetryAttempt = 0
            watchedUpdateRetryTask?.cancel()
            watchedUpdateRetryTask = nil
            AppLog.log("[Push] Updated watched addresses: %d (+%d group ids)", watchedAddresses.count, watchedGroupIds.count)
        } catch {
            endWatchedPut()
            AppLog.log("[Push] Error updating addresses: %@", error.localizedDescription)
            inFlightWatchedSignature = nil
            guard !isStale else {
                await drainWatchedPending()
                return
            }
            scheduleWatchedUpdateRetry()
        }

        await drainWatchedPending()
    }

    /// An update asked for while one was on its way goes now, built for whoever is signed in.
    private func drainWatchedPending() async {
        if updateWatchedPending {
            updateWatchedPending = false
            lastWatchedUpdateAt = Date()
            let nextSignature = buildWatchedSignature()
            if nextSignature != lastWatchedSignature,
               nextSignature != inFlightWatchedSignature {
                // the one that asks is over: still marked as on its way, this only put itself off again, and the change was never
                // sent (audit 2027-01-01)
                updateWatchedInFlight = false
                await runWatchedUpdate()
            }
        }
    }

    /// Backoff retry (5s / 30s / 2min, then doubling to 30 minutes) for a failed watched-set
    /// update. Previously a failed update was never retried - the drain block only re-runs on a
    /// DIFFERENT pending signature - so one network hiccup left the indexer's watch list stale
    /// until an unrelated trigger. A service that keeps refusing is no longer asked every
    /// 2 minutes forever (audit 2026-12-10 L8).
    private func scheduleWatchedUpdateRetry() {
        updateWatchedPending = false
        watchedUpdateRetryTask?.cancel()
        let delays: [TimeInterval] = [5, 30, 120, 240, 480, 960, 1800]
        let delay = delays[min(watchedUpdateRetryAttempt, delays.count - 1)]
        watchedUpdateRetryAttempt += 1
        AppLog.log("[Push] Scheduling watched-update retry #%d in %.0fs", watchedUpdateRetryAttempt, delay)
        watchedUpdateRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.runWatchedUpdate()
        }
    }

    private func buildWatchedSignature(
        watchedAddresses: [String]? = nil,
        watchedGroupIds: [String]? = nil,
        aliases: [String]? = nil,
        primaryAddress: String? = nil
    ) -> String {
        let addrs = (watchedAddresses ?? collectWatchedAddresses()).sorted()
        let groupIds = (watchedGroupIds ?? collectWatchedGroupIds() ?? []).sorted()
        let aliasList = (aliases ?? collectAliases(forWatchedAddresses: addrs)).sorted()
        let primary = primaryAddress ?? collectPrimaryAddress() ?? ""
        let apnsEnvironment = ApnsEnvironment.current.rawValue
        // The silenced groups are part of what the service holds for this device, so a change
        // is a change worth an update even when the forced re-registration behind the switch
        // could not run (permission, wallet-binding cooldown). So are the rooms and KaPosts'
        // key, switches and watched authors.
        let silentGroups = GroupChatService.shared.groupSilentNotifications.sorted().joined(separator: "+")
        let publicChatChannels = collectWatchedPublicChatChannels()
        let hiddenPublicChat = collectHiddenPublicChatSenders()
            .sorted { $0.key < $1.key }
            .map { "\($0.key):\($0.value.joined(separator: "+"))" }
        let kapostsKey = collectKaPostsPubkey() ?? ""
        let watchAuthors = collectKaPostsWatchAuthors().sorted().joined(separator: "+")
        let hiddenAuthors = collectKaPostsHiddenPubkeys().joined(separator: "+")
        let kinds = AppSettings.load()
        // Posts switched off: every Posts kind off too, not only the key left out (audit 2026-11-28 M3)
        let postsOn = KaPostsFeature.isEnabled
        let kaPostsKinds = [(postsOn && kinds.kaPostsNotifyLikes), (postsOn && kinds.kaPostsNotifyDislikes), (postsOn && kinds.kaPostsNotifyComments), (postsOn && kinds.kaPostsNotifyReposts), (postsOn && kinds.kaPostsNotifyFollows),
                            (postsOn && kinds.kaPostsNotifyMentions), kinds.incomingNotificationSoundEnabled]
            .map { $0 ? "1" : "0" }.joined()
        // The K marker and the Received KAS addresses too: a build that starts sending them
        // updates the registration once, and a new spending address is watched at once.
        let watchOnly = collectWatchOnlyAddresses().joined(separator: "+")
        let gifts = collectGiftAddresses().joined(separator: "+")
        let pots = collectGiftRequestPots().joined(separator: "+")
        let vaults = collectVaultAddresses().joined(separator: "+")
        return (addrs + ["|"] + groupIds + ["|"] + aliasList + ["|", primary] + ["|", apnsEnvironment] + ["|", silentGroups]
                + ["|"] + publicChatChannels + ["|"] + hiddenPublicChat + ["|", kapostsKey, kaPostsKinds, watchAuthors, hiddenAuthors]
                + ["|", Self.appMarker, watchOnly] + ["|", gifts] + ["|", pots] + ["|", vaults]).joined(separator: ",")
    }

    /// Whether there's anything for the push service to send this device: chats, groups, the
    /// Received KAS addresses or the primary address (.kachat name events). The service refuses a
    /// registration only when all four are empty (kasia-indexer push.rs "nothing to watch").
    private func hasAnythingToWatch(watchedAddresses: [String], watchedGroupIds: [String]) -> Bool {
        !watchedAddresses.isEmpty || !watchedGroupIds.isEmpty
            || !collectWatchOnlyAddresses().isEmpty || collectPrimaryAddress() != nil || !collectGiftAddresses().isEmpty
            || !collectGiftRequestPots().isEmpty || !collectVaultAddresses().isEmpty
    }

    /// The registration's `app` field: K takes every kind of push (docs/K_ALL_IN_ONE_PUSH.md).
    static let appMarker = "k"

    /// The gift and invite links waiting to be opened (`gift_addresses`), the newest 100.
    private func collectGiftAddresses() -> [String] {
        Array(GiftLinkWatch.waitingNewestFirst().prefix(100))
    }

    /// This account's gift request pot, once it has held Kaspa (`gift_request_pots`): a `gift_request` push for each
    /// request while K is closed (kachat-indexer docs/GIFT_REQUEST_PUSH.md).
    private func collectGiftRequestPots() -> [String] {
        WalletOnly.isOn ? [] : GiftRequestManager.registeredPots()
    }

    /// The vault addresses a withdrawal would be spent from (`vault_addresses`).
    private func collectVaultAddresses() -> [String] {
        WaitingPeriodManager.shared.pushAddresses()
    }

    /// The addresses whose Received KAS pushes this device wants (`watch_only_addresses`).
    private func collectWatchOnlyAddresses() -> [String] {
        AddressActivityNotifier.shared.pushWatchOnlyAddresses().sorted()
    }

    /// Indexer-tracked public chat rooms whose bell is on - the push service sends room pushes
    /// for these while the app is closed. Bell off = room left out = no push (from KaPost).
    private func collectWatchedPublicChatChannels() -> [String] {
        PublicChatService.shared.channels
            .filter { PublicChatService.isIndexerTracked($0.channelName) && $0.notifyEnabled }
            .map(\.channelName)
            .sorted()
    }

    /// Per-room hidden senders for the watched rooms - the push service must not send pushes
    /// from these senders to this device. Global hides apply to every watched room.
    private func collectHiddenPublicChatSenders() -> [String: [String]] {
        let hidden = PublicChatService.shared.hiddenSendersByChannel()
        var result: [String: [String]] = [:]
        // every room with someone hidden, not only those whose bell is on: a message that @'s you is pushed whatever the bell
        for channel in Set(collectWatchedPublicChatChannels()).union(hidden.perChannel.keys) {
            let combined = hidden.global.union(hidden.perChannel[channel] ?? [])
            if !combined.isEmpty {
                result[channel] = combined.sorted()
            }
        }
        return result
    }

    /// The account's KaPosts identity - the push service sends "actions on your content" pushes
    /// for it while the app is closed. Nil when no wallet is loaded.
    private func collectKaPostsPubkey() -> String? {
        // Posts switched off: no KaPost key, so the service sends no KaPost pushes
        guard KaPostsFeature.isEnabled else { return nil }
        return try? KaPostsAPIClient.shared.requesterPubkey()
    }

    /// The authors this account asked to hear about when they post (KaPosts' bell). Empty
    /// without a KaPosts identity.
    private func collectKaPostsWatchAuthors() -> [String] {
        guard collectKaPostsPubkey() != nil else { return [] }
        return KaPostsWatchStore.shared.watchedPubkeys
    }

    /// Unregister device (call on logout/wallet delete)
    /// The push URL changed (e.g. the kasia.wtf -> kachat.duckdns.org -> indexer.kachat.app
    /// default migrations) but
    /// the OLD service still has this device registered and keeps pushing - the source of
    /// duplicated notifications. One best-effort DELETE against the old base before
    /// registering with the new one; unsigned (legacy backends accept it), single attempt.
    private func unregisterFromSupersededServiceIfNeeded() async {
        guard let token = deviceToken else { return }
        let currentBase = AppSettings.load().pushIndexerURL
        var storedOldBase = UserDefaults.standard.string(forKey: registeredBaseURLDefaultsKey)
        // Devices that migrated BEFORE base-URL tracking existed (the kasia.wtf ->
        // kachat.duckdns.org default flip) have no stored value - sweep the known legacy
        // host once so it stops double-pushing.
        if storedOldBase == nil,
           !UserDefaults.standard.bool(forKey: legacyKasiaUnregisterDoneKey),
           UserDefaults.standard.bool(forKey: registeredDefaultsKey) {
            storedOldBase = "https://indexer.kasia.wtf"
        }
        UserDefaults.standard.set(true, forKey: legacyKasiaUnregisterDoneKey)
        guard let oldBase = storedOldBase,
              !oldBase.isEmpty,
              oldBase != currentBase,
              let url = URL(string: "\(oldBase)\(unregisterEndpoint)") else { return }
        // Clear first - one attempt per supersession, a dead old host must not retry forever.
        UserDefaults.standard.removeObject(forKey: registeredBaseURLDefaultsKey)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "DELETE"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try? JSONEncoder().encode(PushUnregisterRequest(deviceToken: token, auth: nil))
        urlRequest.timeoutInterval = 20
        _ = try? await URLSession.shared.data(for: urlRequest)
        AppLog.log("[Push] Sent unregister to superseded push service: %@", oldBase)
    }

    /// On a network with no push service: one DELETE to the service the device last registered
    /// with (unsigned - the signed form binds the address of the network being left, and this
    /// one is the other encoding), then the device counts as unregistered. Messages that still
    /// arrive from it are dropped by the network check in the extension and the app.
    private func leavePushServiceOfOtherNetworkIfNeeded() async {
        let defaults = UserDefaults.standard
        let registeredBase = defaults.string(forKey: registeredBaseURLDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if isRegistered || defaults.bool(forKey: registeredDefaultsKey) {
            isRegistered = false
            persistRegistrationStatus(false)
        }
        guard !registeredBase.isEmpty else { return }
        defaults.removeObject(forKey: registeredBaseURLDefaultsKey)
        guard let token = deviceToken,
              let url = URL(string: "\(registeredBase)\(unregisterEndpoint)") else { return }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "DELETE"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try? JSONEncoder().encode(PushUnregisterRequest(deviceToken: token, auth: nil))
        urlRequest.timeoutInterval = 20
        _ = try? await URLSession.shared.data(for: urlRequest)
        AppLog.log("[Push] No push service on this network; sent unregister to %@", registeredBase)
    }

    /// Unregister for callers the user is waiting on (Log Out, Delete, turning push off). It can
    /// take over a minute on a hung server and nothing on screen says so, so the caller waits a
    /// few seconds at most. The request itself runs on to the end, the next registration waits
    /// for it, and one that fails is sent again on a later refresh (`pendingUnregisterDefaultsKey`).
    func unregister(waitNs: UInt64 = PushNotificationManager.unregisterWaitNs) async {
        guard deviceToken != nil else { return }
        // Not registered as far as this device is concerned from now on: the next sign-in
        // registers in full (replacing whatever the service still holds) instead of updating.
        UserDefaults.standard.set(true, forKey: pendingUnregisterDefaultsKey)
        // a registration still in flight belongs to the account being left (audit 2026-12-06 M10)
        accountEpoch += 1
        isRegistered = false
        // the account left takes its backoff with it (audit 2026-12-07-2 L17)
        registrationFailures = 0
        registrationRetryAfter = nil
        persistRegistrationStatus(false)
        let task = startUnregisterTask()
        // Wait a few seconds at most; the unregister itself is never cancelled. Not a task group: that one
        // returns only when both have ended, so the limit never held (audit 2026-12-03 M13).
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var isDone = false
            func finish() {
                guard !isDone else { return }
                isDone = true
                continuation.resume()
            }
            Task { @MainActor in
                await task.value
                finish()
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: waitNs)
                finish()
            }
        }
    }

    /// The shared unregister: a second call while one runs gets the same task.
    @discardableResult
    private func startUnregisterTask() -> Task<Void, Never> {
        if let running = unregisterTask { return running }
        let generation = registrationGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            // A registration in flight goes first, so this DELETE lands after its POST, and the
            // next account's registration (which waits for this task) isn't skipped as in flight
            // (audit 2026-12-06 M10).
            await self.waitForRegistrationToSettle()
            await self.waitForWatchedPutToSettle()
            await self.performUnregister(generation: generation)
            self.unregisterTask = nil
        }
        unregisterTask = task
        return task
    }

    /// An unregister the service never confirmed (no network at Log Out, a server error): sent
    /// again on the next refresh, while nothing newer is registered.
    private func retryPendingUnregisterIfNeeded() {
        guard UserDefaults.standard.bool(forKey: pendingUnregisterDefaultsKey) else { return }
        guard deviceToken != nil, !isRegistered, !registrationInFlight, unregisterTask == nil else { return }
        AppLog.log("[Push] Retrying an unregister the service never confirmed")
        startUnregisterTask()
    }

    private func performUnregister(generation: Int) async {
        // A registration since this unregister began replaced it on the service: nothing to do.
        var superseded: Bool { registrationGeneration != generation }
        guard let token = deviceToken else { return }
        guard hasPushService else {
            await leavePushServiceOfOtherNetworkIfNeeded()
            // No push service on this network: nothing left to retry here.
            if !superseded { UserDefaults.standard.removeObject(forKey: pendingUnregisterDefaultsKey) }
            return
        }

        let settings = AppSettings.load()

        guard let url = URL(string: "\(settings.pushIndexerURL)\(unregisterEndpoint)") else {
            AppLog.log("[Push] Invalid push service URL: %@", settings.pushIndexerURL)
            return
        }

        do {
            let auth: PushAuthRequest?
            do {
                auth = try await buildPushAuth(
                    method: "DELETE",
                    path: unregisterEndpoint,
                    deviceToken: token,
                    watchedAddresses: [],
                    // no group line: the service checks an unregister in the legacy form (`authenticate_unregister_request`;
                    // audit 2026-12-17-2)
                    watchedGroupIds: nil,
                    primaryAddress: nil,
                    aliases: []
                )
            } catch {
                // Best-effort fallback for mixed/legacy backend mode.
                AppLog.log("[Push] Failed to build auth for unregister, trying unsigned request: %@", error.localizedDescription)
                auth = nil
            }

            var urlRequest = URLRequest(url: url)
            urlRequest.httpMethod = "DELETE"
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.httpBody = try JSONEncoder().encode(
                PushUnregisterRequest(deviceToken: token, auth: auth)
            )
            urlRequest.timeoutInterval = 30

            let (responseData, response) = try await URLSession.shared.data(for: urlRequest)
            guard let httpResponse = response as? HTTPURLResponse else {
                AppLog.log("[Push] Error unregistering: invalid response")
                return
            }
            if httpResponse.statusCode == 200 {
                UserDefaults.standard.removeObject(forKey: pendingUnregisterDefaultsKey)
                guard !superseded else { return }
                isRegistered = false
                persistRegistrationStatus(false)
                lastError = nil
                clearWalletBindingConflictCooldown()
                AppLog.log("[Push] Unregistered from indexer")
                return
            }

            let reason = parseIndexerError(from: responseData) ?? "unknown"
            if isWalletBindingConflict(statusCode: httpResponse.statusCode, reason: reason) {
                activateWalletBindingConflictCooldown(reason: reason)
            }
            if (400...499).contains(httpResponse.statusCode) {
                // Local token/state is stale or invalid for this backend: nothing to retry.
                UserDefaults.standard.removeObject(forKey: pendingUnregisterDefaultsKey)
                if !superseded {
                    isRegistered = false
                    persistRegistrationStatus(false)
                }
            }
            AppLog.log("[Push] Failed to unregister: status=%d reason=%@", httpResponse.statusCode, reason)
        } catch {
            // The marker stays set: retried on the next refresh.
            AppLog.log("[Push] Error unregistering: %@", error.localizedDescription)
        }
    }

    /// Process pending messages stored by notification extension
    /// One pass at a time: it runs on every return to the app, and a call during a pass asks for
    /// exactly one more after it, as `runGroupCatchUp` does (audit 2026-12-10-2 L10).
    func processPendingMessages() async {
        if pendingPassInFlight {
            pendingPassNeedsRerun = true
            return
        }
        pendingPassInFlight = true
        repeat {
            pendingPassNeedsRerun = false
            await processPendingMessagesPass()
        } while pendingPassNeedsRerun
        pendingPassInFlight = false
    }

    private var pendingPassInFlight = false
    private var pendingPassNeedsRerun = false

    private func processPendingMessagesPass() async {
        // No account loaded yet (a cold launch, before first unlock): everything waits for the
        // next pass. Checked first, so neither the legacy stored messages nor the queue is read
        // into nobody's chats (audit 2026-12-01-2 L23). Log Out, an account switch and Delete
        // Account clear the queue (`WalletManager.logout`, `clearAllSharedData`).
        guard let signedIn = WalletManager.shared.currentWallet?.publicAddress else { return }

        // Decrypted messages an older notification extension stored in plain text (it no longer
        // does - IOS-051): processed once, then only those entries removed (IOS-052).
        let storedMessages = SharedDataManager.getStoredMessages()
        if !storedMessages.isEmpty {
            AppLog.log("[Push] Processing %d messages from extension", storedMessages.count)

            var processedStored = Set<String>()
            for msg in storedMessages {
                // An account switch during an earlier await: the rest stay stored, never added to
                // the new account's chats (audit 2026-12-01-3 N7).
                guard WalletManager.shared.currentWallet?.publicAddress == signedIn else {
                    SharedDataManager.removeStoredMessages(txIds: processedStored)
                    return
                }
                if let txId = msg["txId"] as? String { processedStored.insert(txId) }
                // Add to ChatService if not already present
                if let txId = msg["txId"] as? String,
                   let sender = msg["sender"] as? String,
                   let content = msg["content"] as? String,
                   let timestamp = msg["timestamp"] as? Int64 {
                    ChatService.shared.recordRemotePushDelivery(
                        txId: txId,
                        sender: sender,
                        messageType: "contextual"
                    )
                    await ChatService.shared.addMessageFromPush(
                        txId: txId,
                        sender: sender,
                        content: content,
                        timestamp: timestamp,
                        owner: signedIn
                    )
                }
            }

            SharedDataManager.removeStoredMessages(txIds: Set(storedMessages.compactMap { $0["txId"] as? String }))
        }

        // Get pending messages that need fetching (large payloads, and every 1:1 message the
        // extension decrypted for its banner)
        let pendingMessages = SharedDataManager.getPendingMessages()
        if !pendingMessages.isEmpty {
            AppLog.log("[Push] Fetching %d pending messages", pendingMessages.count)

            // Group pushes (`NotificationService.handleGroupPush`) always add a pending entry
            // with `sender: "group"` regardless of whether the NSE already decrypted and showed
            // it, since there's no single-txId REST fetch for a group message the way 1:1 has
            // `fetchMessageByTxId`. Routing them through that 1:1-only call below with a literal
            // "group" sender always silently fails - the message never lands in the group
            // thread even though its notification banner showed correctly. Group catch-up sync
            // (cursor-based, already run separately every app-active) is the real mechanism that
            // persists these, so just make sure it runs and drop these from the retry queue
            // rather than repeatedly failing the same bogus 1:1 fetch.
            let hasGroupPending = pendingMessages.contains { $0.type == "group_message" || $0.type == "group_control" }
            if hasGroupPending {
                await GroupChatService.shared.performCatchUpSync()
            }
            // the catch-up awaited: still the account the queue is processed for (N7)
            guard WalletManager.shared.currentWallet?.publicAddress == signedIn else { return }

            // Each id comes off the queue on its own, as it's dealt with: the extension can add
            // ids during this long loop, and writing the queue back whole would erase them.
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            var toFetch: [SharedPendingMessage] = []
            for pending in pendingMessages {
                // Queued for another account (audit 2026-12-01 L10): never fetched into this
                // one's chats. That account catches up with its own sync when it signs in.
                if !pending.belongs(to: signedIn) {
                    AppLog.log("[Push] Dropping pending message queued for another account: %@", pending.txId)
                    SharedDataManager.removePendingMessage(txId: pending.txId)
                    continue
                }
                if pending.type == "group_message" || pending.type == "group_control" {
                    SharedDataManager.removePendingMessage(txId: pending.txId)
                    continue
                }
                // Still failing after this long it never will; any real message came with a sync.
                if nowMs - pending.timestamp > Self.pendingMessageMaxAgeMs {
                    AppLog.log("[Push] Dropping expired pending message: %@", pending.txId)
                    SharedDataManager.removePendingMessage(txId: pending.txId)
                    continue
                }
                toFetch.append(pending)
            }

            // A few at once: one at a time, each 1:1 fetch's 1.5 s and 3 s steps made a full
            // queue take minutes (audit 2026-12-10 M15).
            await withTaskGroup(of: Void.self) { group in
                var next = 0
                var running = 0
                while next < toFetch.count || running > 0 {
                    while running < Self.pendingFetchConcurrency, next < toFetch.count {
                        // Every fetch awaits: an account switch meanwhile stops the pass, and
                        // what's left stays queued, never fetched into the new account's chats
                        // (audit 2026-12-01-3 N7).
                        guard WalletManager.shared.currentWallet?.publicAddress == signedIn else {
                            AppLog.log("[Push] Account changed while processing pending messages; leaving the rest queued")
                            next = toFetch.count
                            break
                        }
                        let pending = toFetch[next]
                        next += 1
                        running += 1
                        group.addTask { @MainActor in
                            await Self.fetchPending(pending, signedIn: signedIn)
                        }
                    }
                    guard running > 0 else { break }
                    _ = await group.next()
                    running -= 1
                }
            }
        }
    }

    /// Pending fetches run at once (`processPendingMessages`).
    private static let pendingFetchConcurrency = 3

    /// One queued push's fetch; removed from the queue once it's in.
    private static func fetchPending(_ pending: SharedPendingMessage, signedIn: String) async {
        // the account changed while this waited its turn: it stays queued (N7)
        guard WalletManager.shared.currentWallet?.publicAddress == signedIn else { return }
        ChatService.shared.recordRemotePushDelivery(
            txId: pending.txId,
            sender: pending.sender,
            messageType: pending.type
        )
        let fetched: Bool
        if pending.type == "payment" {
            fetched = await ChatService.shared.fetchPaymentByTxId(
                pending.txId,
                sender: pending.sender,
                amount: nil,
                timestamp: pending.timestamp
            )
        } else {
            fetched = await ChatService.shared.fetchMessageByTxId(pending.txId, sender: pending.sender)
        }
        if fetched {
            SharedDataManager.removePendingMessage(txId: pending.txId)
        } else if pending.type == "payment" {
            // K opened before the payment could be read anywhere: again in a few seconds, not at the next opening
            shared.scheduleRetryFetchIfActive(txId: pending.txId, sender: pending.sender, type: pending.type, timestamp: pending.timestamp)
        }
    }

    /// Handle an incoming remote push payload and update chats immediately.
    /// Serializes group catch-up syncs triggered by pushes: only one runs at a time, and if more
    /// group pushes arrive while one is in flight, exactly one more sync runs afterward (so the later
    /// messages are still fetched) instead of stacking N overlapping full syncs.
    private var groupCatchUpInFlight = false
    private var groupCatchUpNeedsRerun = false

    /// One catch-up at a time; a request during one queues exactly one more.
    /// `waitsForReruns: false` awaits only the first pass and lets the queued ones finish on their own: a push's wake
    /// handler has a deadline and mustn't sit through every rerun (audit 2026-12-10-3 M13).
    func runGroupCatchUp(waitsForReruns: Bool = true) async {
        if groupCatchUpInFlight {
            groupCatchUpNeedsRerun = true
            return
        }
        groupCatchUpInFlight = true
        groupCatchUpNeedsRerun = false
        await GroupChatService.shared.performCatchUpSync()
        if waitsForReruns {
            await finishGroupCatchUpReruns()
        } else if groupCatchUpNeedsRerun {
            Task { @MainActor in await self.finishGroupCatchUpReruns() }
        } else {
            groupCatchUpInFlight = false
        }
    }

    /// The reruns asked for during a catch-up, then the catch-up is free again.
    private func finishGroupCatchUpReruns() async {
        while groupCatchUpNeedsRerun {
            groupCatchUpNeedsRerun = false
            await GroupChatService.shared.performCatchUpSync()
        }
        groupCatchUpInFlight = false
    }

    /// Pushes being handled right now, by txId: `willPresent`, the wake handler and a tap can all hand K the same push
    /// at once, and a second call waits for the first's answer instead of doing the work again (audit 2026-12-10-3 L7).
    private var pushesInFlight: [String: Task<Bool, Never>] = [:]

    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async -> Bool {
        guard let txId = userInfo["tx_id"] as? String, !txId.isEmpty else {
            return await handleRemoteNotificationOnce(userInfo)
        }
        if let running = pushesInFlight[txId] {
            AppLog.log("[Push] Same push already being handled, waiting for it: %@", txId)
            return await running.value
        }
        let task = Task { @MainActor in await self.handleRemoteNotificationOnce(userInfo) }
        pushesInFlight[txId] = task
        let handled = await task.value
        if pushesInFlight[txId] == task { pushesInFlight[txId] = nil }
        return handled
    }

    private func handleRemoteNotificationOnce(_ userInfo: [AnyHashable: Any]) async -> Bool {
        let settings = AppSettings.load()
        guard settings.notificationMode == .remotePush else { return false }

        // a gift or invite this account gave was opened: K reads what became of it now, not on the next opening
        if (userInfo["type"] as? String) == "gift_opened" {
            Task { @MainActor in GiftLinkWatch.followOpened() }
            return true
        }
        // Kaspa left a vault's address: read now, for the bell and its card
        if (userInfo["type"] as? String) == "vault_spent" {
            await WaitingPeriodManager.shared.run()
            return true
        }
        // someone asked this account for a gift: the list reads it now
        if (userInfo["type"] as? String) == "gift_request" {
            // the pot now, and again until the REST API lists it (`follow`); people's histories keep their 10-minute
            // rule (audit 2026-12-08-4 L10)
            let txId = userInfo["tx_id"] as? String
            Task { @MainActor in await GiftRequestManager.shared.follow(txId: txId) }
            return true
        }

        guard let txId = userInfo["tx_id"] as? String,
              let sender = userInfo["sender"] as? String,
              let messageType = userInfo["type"] as? String else {
            return false
        }
        // the other network's, through a push service this phone registered with there: one key is one account on both,
        // so it would decrypt and file here (audit 2026-12-05 L18), as the extension already refuses
        guard NetworkType.isOnActiveNetwork(sender) else { return false }

        ChatService.shared.recordRemotePushDelivery(
            txId: txId,
            sender: sender,
            messageType: messageType
        )

        pruneRecentlyHandledPushes()
        if let lastHandled = recentlyHandledPushes[txId], Date().timeIntervalSince(lastHandled) < 60 {
            AppLog.log("[Push] Remote push already handled recently: %@", txId)
            return true
        }

        let timestamp = extractTimestamp(userInfo: userInfo)
        let payload = userInfo["payload"] as? String
        let amount = extractAmount(userInfo: userInfo)

        if messageType == "payment" {
            if let ourAddress = WalletManager.shared.currentWallet?.publicAddress,
               sender == ourAddress,
               await ChatService.shared.hasLocalMessage(txId: txId) {
                AppLog.log("[Push] Outgoing payment already in local messages: %@", txId)
                return true
            }

            if await ChatService.shared.addPaymentFromPush(
                txId: txId,
                sender: sender,
                amount: amount,
                payload: payload,
                timestamp: timestamp
            ) {
                AppLog.log("[Push] Remote payment handled: %@", txId)
                recentlyHandledPushes[txId] = Date()
                if let task = retryTasks.removeValue(forKey: txId) {
                    task.cancel()
                }
                SharedDataManager.removePendingMessage(txId: txId)
                return true
            }

            AppLog.log("[Push] Remote payment handled via fetch: %@", txId)
            let fetched = await ChatService.shared.fetchPaymentByTxId(
                txId,
                sender: sender,
                amount: amount,
                timestamp: timestamp
            )
            if !fetched {
                SharedDataManager.addPendingMessage(txId: txId, sender: sender, type: messageType)
                AppLog.log("[Push] Remote payment fetch failed, queued for retry: %@", txId)
                scheduleRetryFetchIfActive(txId: txId, sender: sender, type: messageType)
                return false
            }
            recentlyHandledPushes[txId] = Date()
            if let task = retryTasks.removeValue(forKey: txId) {
                task.cancel()
            }
            SharedDataManager.removePendingMessage(txId: txId)
            return true
        }

        if let ourAddress = WalletManager.shared.currentWallet?.publicAddress,
           sender == ourAddress {
            if await ChatService.shared.hasLocalMessage(txId: txId) {
                AppLog.log("[Push] Outgoing push already in local messages: %@", txId)
                return true
            }
            return await ChatService.shared.addOutgoingMessageFromPush(
                txId: txId,
                sender: sender,
                payload: payload,
                timestamp: timestamp
            )
        }

        if messageType == "group_message" || messageType == "group_control" {
            // A group push has no single-txId REST fetch - the 1:1 `fetchMessageByTxId` below always
            // fails for a group txId, so the message would sit unloaded (and un-badged) until the next
            // app-active catch-up. Run the cursor-based group catch-up now so the message lands in the
            // thread promptly and drives the unread/badge count. Coalesced so a burst of group pushes
            // doesn't stack overlapping full syncs.
            AppLog.log("[Push] Group push -> catch-up sync: %@", txId)
            // one pass, not every queued rerun (audit 2026-12-10-3 M13)
            await runGroupCatchUp(waitsForReruns: false)
            recentlyHandledPushes[txId] = Date()
            if let task = retryTasks.removeValue(forKey: txId) { task.cancel() }
            SharedDataManager.removePendingMessage(txId: txId)
            return true
        }

        if messageType == "contextual" {
            if let payload {
                AppLog.log("[Push] Remote push payload len=%d tx=%@", payload.count, txId)
                if let content = decryptContextualPayload(payload, sender: sender, txId: txId) {
                    AppLog.log("[Push] Remote push handled via decrypt: %@", txId)
                    recentlyHandledPushes[txId] = Date()
                    if let task = retryTasks.removeValue(forKey: txId) {
                        task.cancel()
                    }
                    SharedDataManager.removePendingMessage(txId: txId)
                    await ChatService.shared.addMessageFromPush(
                        txId: txId,
                        sender: sender,
                        content: content,
                        timestamp: timestamp
                    )
                    return true
                }
            } else {
                AppLog.log("[Push] Remote push missing payload: %@", txId)
            }
        }

        AppLog.log("[Push] Remote push handled via fetch: %@", txId)
        let fetched = await ChatService.shared.fetchMessageByTxId(txId, sender: sender)
        if !fetched {
            SharedDataManager.addPendingMessage(txId: txId, sender: sender, type: messageType)
            AppLog.log("[Push] Remote push fetch failed, queued for retry: %@", txId)
            scheduleRetryFetchIfActive(txId: txId, sender: sender, type: messageType)
            return false
        }
        recentlyHandledPushes[txId] = Date()
        if let task = retryTasks.removeValue(forKey: txId) {
            task.cancel()
        }
        SharedDataManager.removePendingMessage(txId: txId)
        return true
    }

    // MARK: - Private Helpers

    private func loadPersistedState() {
        // Try Keychain first, then migrate from UserDefaults if needed
        if let keychainToken = loadTokenFromKeychain() {
            deviceToken = keychainToken
        } else {
            // Migration: check UserDefaults for legacy token
            let defaults = UserDefaults.standard
            if let legacyToken = defaults.string(forKey: tokenDefaultsKey) {
                deviceToken = legacyToken
                saveTokenToKeychain(legacyToken)
                defaults.removeObject(forKey: tokenDefaultsKey)
            }
        }
        // Calls left the app (2026-11-11): the call-ringing token an older build kept goes.
        deleteRetiredCallTokenFromKeychain()
        let storedRegistered = UserDefaults.standard.bool(forKey: registeredDefaultsKey)
        isRegistered = storedRegistered && deviceToken != nil

        // A device that crossed APNs environments (developer installs a TestFlight build over an
        // Xcode build, or vice versa) holds a server record pinned to the OLD environment and a
        // token the old endpoint will reject. `refreshRegistrationIfNeeded()` would only PUT an
        // update in that state; invalidate the cached status so it performs a FULL re-register.
        let storedEnvironment = UserDefaults.standard.string(forKey: registeredApnsEnvironmentDefaultsKey)
        if isRegistered,
           let storedEnvironment,
           storedEnvironment != ApnsEnvironment.current.rawValue {
            AppLog.log("[Push] APNs environment changed (%@ -> %@) - forcing re-registration",
                       storedEnvironment,
                       ApnsEnvironment.current.rawValue)
            isRegistered = false
            persistRegistrationStatus(false)
            // The saved token belongs to the OTHER environment - it lives in the Keychain, which
            // survives installing an Xcode build over TestFlight (or back). Registering it again
            // labelled with the new environment sent every push to the wrong APNs host with a
            // token that host rejects. Drop it, so the next refresh asks iOS for this build's
            // token and registers that.
            deviceToken = nil
        }

        // Same on a new build. The "registered" flag survives an app update, but whether the
        // service still holds a working record for this device does not always (a token
        // reissued with the install, a server that dropped the row); a beta that stopped
        // pinging until notifications were toggled off and on was this. One full register per
        // build is cheap insurance.
        let storedBuild = UserDefaults.standard.string(forKey: registeredBuildDefaultsKey)
        if isRegistered, storedBuild != Self.currentBuildIdentifier {
            AppLog.log("[Push] App build changed (%@ -> %@) - forcing re-registration",
                       storedBuild ?? "none", Self.currentBuildIdentifier)
            isRegistered = false
            persistRegistrationStatus(false)
        }
    }

    /// "version (build)" of the running app, the unit a beta install changes.
    private static var currentBuildIdentifier: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    private func persistDeviceToken(_ token: String) {
        saveTokenToKeychain(token)
    }

    // MARK: - Keychain Helpers (Push Token)

    private static let keychainService = "com.kachat.app"
    private static let keychainAccount = "push_device_token"
    /// Only deleted: where older builds kept the token that rang this device for calls.
    private static let retiredCallTokenKeychainAccount = "push_voip_token"
    private static let deviceAuthKeychainAccount = "push_device_auth_private_key"

    private func saveTokenToKeychain(_ token: String) {
        guard let data = token.data(using: .utf8) else { return }
        Self.upsertKeychainItem(account: Self.keychainAccount, data: data)
    }

    /// Update in place, add only when there's none: deleting first left a moment with no item, and
    /// a failed add left none at all (audit 2026-12-10-4 L2). As `KeychainService.upsertDeviceOnly`.
    @discardableResult
    private static func upsertKeychainItem(account: String, data: Data) -> OSStatus {
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse!
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(match as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = match
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        return status
    }

    private func loadTokenFromKeychain() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func deleteRetiredCallTokenFromKeychain() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.retiredCallTokenKeychainAccount
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func saveDeviceAuthPrivateKeyToKeychain(_ keyData: Data) {
        Self.upsertKeychainItem(account: Self.deviceAuthKeychainAccount, data: keyData)
    }

    private func loadDeviceAuthPrivateKeyFromKeychain() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.deviceAuthKeychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return data
    }

    private func nextDeviceAuthCounter() -> UInt64 {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: deviceAuthCounterDefaultsKey) as? NSNumber
        let next = previous?.uint64Value ?? 0
        let advanced = next &+ 1
        defaults.set(NSNumber(value: advanced), forKey: deviceAuthCounterDefaultsKey)
        return advanced
    }

    private func persistRegistrationStatus(_ isRegistered: Bool) {
        let defaults = UserDefaults.standard
        defaults.set(isRegistered, forKey: registeredDefaultsKey)
    }

    private func checkPermissionStatus() async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if permissionStatus != settings.authorizationStatus {
            permissionStatus = settings.authorizationStatus
        }
        applyRegistrationRefresh()
    }

    private func observeSettingsChanges() {
        settingsObserver = NotificationCenter.default.addObserver(
            forName: .settingsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshRegistrationIfNeeded()
            }
        }
    }

    private func observeConversationVisibilityChanges() {
        // Every message changes the chats, and the list is worked out from all of them: not on each one, right as it's sent or
        // comes in, but at most every 2 seconds and once nothing moves in the chat.
        conversationsCancellable = ChatService.shared.$conversations
            .map { _ in () }
            .throttle(for: .seconds(2), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in
                guard let self else { return }
                let settings = AppSettings.load()
                guard settings.notificationMode == .remotePush else { return }
                Task {
                    await SendFlight.shared.rest()
                    await self.updateWatchedAddresses()
                }
            }

        declinedContactsCancellable = ChatService.shared.$declinedContacts
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let settings = AppSettings.load()
                guard settings.notificationMode == .remotePush else { return }
                Task { await self.updateWatchedAddresses() }
            }

        groupsCancellable = GroupChatService.shared.$groups
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let settings = AppSettings.load()
                guard settings.notificationMode == .remotePush else { return }
                Task { await self.updateWatchedAddresses() }
            }

        // Muting/unmuting a member doesn't change `$groups` itself, so it needs its own
        // subscription to actually refresh which blinded ids get watched (see
        // `collectWatchedGroupIds`'s muted-member exclusion).
        groupMutedMembersCancellable = GroupChatService.shared.$groupMutedMembers
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let settings = AppSettings.load()
                guard settings.notificationMode == .remotePush else { return }
                Task { await self.updateWatchedAddresses() }
            }

        // Silencing a group takes it OFF the server's watch list (see `collectWatchedGroupIds`),
        // so the toggle has to reach the service the moment it flips.
        groupSilentCancellable = GroupChatService.shared.$groupSilentNotifications
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let settings = AppSettings.load()
                guard settings.notificationMode == .remotePush else { return }
                Task { await self.updateWatchedAddresses() }
            }
    }

    private func collectWatchedAddresses() -> [String] {
        guard !WalletOnly.isOn else { return [] }
        let settings = AppSettings.load()
        let eligible = ChatService.shared.pushEligibleConversationAddresses(settings: settings)
        guard eligible.count > Self.maxWatched else { return eligible }
        let latest = Dictionary(ChatService.shared.conversations.map { ($0.contact.address.lowercased(), $0.lastMessage?.timestamp ?? .distantPast) },
                                uniquingKeysWith: max)
        return Array(eligible.sorted {
            let a = latest[$0] ?? .distantPast, b = latest[$1] ?? .distantPast
            return a == b ? $0 < $1 : a > b
        }.prefix(Self.maxWatched))
    }

    /// `blinded_group_id` is per-sender, not per-group, so for each local group we watch every
    /// OTHER member's blinded id (never our own - we don't need a push for messages we sent).
    /// Returns nil when ANY group's bag fails to load (transient keychain/SE hiccup): the indexer
    /// treats an update as a full replace, so silently `continue`-ing (the old behavior) submitted
    /// a truncated list that DELETED the failed group's subscriptions server-side - that group then
    /// received no pushes at all until an unrelated successful update.
    private func collectWatchedGroupIds() -> [String]? {
        guard !WalletOnly.isOn else { return [] }
        let myAddress = WalletManager.shared.currentWallet?.publicAddress
        var ids = Set<String>()
        let messages = GroupChatService.shared.groupMessages
        // latest activity first: what doesn't fit is the quietest groups', which the app still reads itself
        let groups = GroupChatService.shared.groups.sorted {
            let a = messages[$0.id]?.last?.timestamp ?? $0.createdAt, b = messages[$1.id]?.last?.timestamp ?? $1.createdAt
            return a == b ? $0.id < $1.id : a > b
        }
        for group in groups {
            // A silenced group is not watched at all: no push is ever sent for it, so the
            // silence holds whether or not the notification extension gets to run (an
            // undecryptable or payload-less push used to fall back to a generic "New group
            // message" banner with no way to know which group it was for). Messages still
            // arrive through the block scan and catch-up, as they do for muted members.
            guard !GroupChatService.shared.silentNotifications(for: group.id) else { continue }
            // taken out by its admin: nothing sent there can be read here (audit 2026-12-28 M10)
            guard !GroupChatService.shared.isRemoved(from: group.id) else { continue }
            let loadedBag: GroupBag?
            do {
                loadedBag = try KeychainService.shared.loadGroupBag(groupId: group.id)
            } catch {
                AppLog.log("[Push] Failed to load group bag for %@ - aborting group-id collection", group.id)
                return nil
            }
            // Keys that are really gone are no reason to hold back every other change: this group
            // goes without pushes until catch-up restores them, then the list is sent again.
            guard let bag = loadedBag, let blindingKey = Data(hexString: bag.blindingKey) else {
                AppLog.log("[Push] No group bag for %@ - leaving it out of the watched list", group.id)
                continue
            }
            // Hidden members too (audit 2026-11-24 notifications): someone whose messages you
            // stopped seeing has no business ringing your phone with them.
            let mutedAddresses = GroupChatService.shared.quietMemberAddresses(for: group.id)
            for member in group.members {
                // A muted member's messages still show up in the thread (block-scan/catch-up
                // aren't gated on this at all) - simply not watching their blinded id means the
                // indexer never pushes a notification for them specifically, which is exactly
                // "mute": still visible, just silent.
                guard member.address != myAddress, !mutedAddresses.contains(member.address),
                      let memberPubKey = Data(hexString: member.xOnlyPubKeyHex) else { continue }
                let blindedGroupId = GroupCipher.deriveBlindedGroupId(blindingKey: blindingKey, memberXOnlyPubKey: memberPubKey)
                if ids.count < Self.maxWatched { ids.insert(blindedGroupId.hexString) }
            }
        }
        return Array(ids)
    }

    private func collectAliases(forWatchedAddresses watchedAddresses: [String]? = nil) -> [String] {
        let addresses = Set((watchedAddresses ?? collectWatchedAddresses()).map { $0.lowercased() })
        func normalized(_ aliases: [String]) -> Set<String> {
            Set(aliases.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        }
        let all = normalized(ChatService.shared.knownIncomingAliases(forAddresses: addresses))
        guard all.count > Self.maxWatched else { return Array(all) }
        // the most recent chats', whole chats only
        let order = ChatService.shared.conversations
            .filter { addresses.contains($0.contact.address.lowercased()) }
            .sorted { ($0.lastMessage?.timestamp ?? .distantPast) > ($1.lastMessage?.timestamp ?? .distantPast) }
        var kept = Set<String>()
        for conversation in order {
            let more = kept.union(normalized(ChatService.shared.knownIncomingAliases(forAddresses: [conversation.contact.address])))
            if more.count > Self.maxWatched { break }
            kept = more
        }
        return Array(kept)
    }

    /// None for a wallet-only account: strangers' messages are pushed to it.
    private func collectPrimaryAddress() -> String? {
        WalletOnly.isOn ? nil : WalletManager.shared.currentWallet?.publicAddress
    }

    /// The service takes group ids, even none, only with the account's own address as `primary_address`, and a wallet-only account sends
    /// none (strangers' messages are pushed to it): with both in, every registration of one was refused and it got no pushes at all
    /// (audit 2026-12-17 R1). Left out, the service reads the request, and its signature, as the form without groups.
    private func groupIdsToSend(_ ids: [String]) -> [String]? { WalletOnly.isOn ? nil : ids }

    private func buildPushAuth(
        method: String,
        path: String,
        deviceToken: String,
        watchedAddresses: [String],
        /// Nil for a wallet-only account (`groupIdsToSend`).
        watchedGroupIds: [String]?,
        primaryAddress: String?,
        aliases: [String]
    ) async throws -> PushAuthRequest {
        guard let wallet = WalletManager.shared.currentWallet else {
            throw PushError.authFailed(reason: "No active wallet")
        }

        guard let privateKey = try KeychainService.shared.loadPrivateKey() else {
            throw PushError.authFailed(reason: "Wallet private key is missing")
        }

        let settings = AppSettings.load()
        let challenge = try await fetchPushChallenge(baseURL: settings.pushIndexerURL)

        let walletPubkey = wallet.publicKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard walletPubkey.count == 64, isHexString(walletPubkey) else {
            throw PushError.authFailed(reason: "Wallet public key must be 32-byte hex")
        }

        guard let walletAddress = canonicalAddressForAuth(wallet.publicAddress, network: settings.networkType) else {
            throw PushError.authFailed(reason: "Wallet address is invalid")
        }

        let normalizedDeviceToken = try normalizeDeviceTokenForAuth(deviceToken)
        let normalizedPrimaryAddress = canonicalAddressForAuth(primaryAddress, network: settings.networkType) ?? ""
        let localTimestampMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let timestampMs = min(
            max(localTimestampMs, challenge.issuedAtMs),
            challenge.expiresAtMs
        )

        let preimage = buildAuthPreimage(
            nonce: challenge.nonce,
            method: method,
            path: path,
            deviceToken: normalizedDeviceToken,
            watchedAddresses: watchedAddresses,
            watchedGroupIds: watchedGroupIds,
            primaryAddress: normalizedPrimaryAddress,
            aliases: aliases,
            walletPubkey: walletPubkey,
            walletAddress: walletAddress,
            timestampMs: timestampMs,
            expiresAtMs: challenge.expiresAtMs
        )

        var signingMaterial = privateKey
        defer { signingMaterial.zeroOut() }
        let signingKey = try P256K.Schnorr.PrivateKey(dataRepresentation: signingMaterial)

        let digest = Data(CryptoKit.SHA256.hash(data: Data(preimage.utf8)))
        var message = [UInt8](digest)
        defer {
            for index in message.indices {
                message[index] = 0
            }
        }
        let signature = try signingKey.signature(message: &message, auxiliaryRand: nil)
        let deviceAuth = try buildDeviceAuthProof(
            nonce: challenge.nonce,
            method: method,
            path: path,
            normalizedDeviceToken: normalizedDeviceToken,
            timestampMs: timestampMs,
            expiresAtMs: challenge.expiresAtMs
        )
        let deviceCheckToken = await generateDeviceCheckToken()

        return PushAuthRequest(
            walletPubkey: walletPubkey,
            walletAddress: walletAddress,
            nonce: challenge.nonce,
            timestampMs: timestampMs,
            expiresAtMs: challenge.expiresAtMs,
            signature: Data(signature.bytes).hexString,
            devicecheckToken: deviceCheckToken,
            deviceAuth: PushDeviceAuthRequest(
                scheme: deviceAuth.scheme,
                keyId: deviceAuth.keyId,
                pubkey: deviceAuth.pubkey,
                counter: deviceAuth.counter,
                signature: deviceAuth.signature
            )
        )
    }

    private func fetchPushChallenge(baseURL: String) async throws -> PushChallengeResponse {
        guard let url = URL(string: "\(baseURL)\(challengeEndpoint)") else {
            AppLog.log("[Push] Invalid push service URL: %@", baseURL)
            throw PushError.invalidResponse
        }
        for attempt in 0..<3 {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 15

            do {
                let (responseData, response) = try await URLSession.shared.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw PushError.invalidResponse
                }

                guard httpResponse.statusCode == 200 else {
                    let reason = parseIndexerError(from: responseData) ?? "unknown"
                    throw PushError.authFailed(
                        reason: "Challenge failed (status: \(httpResponse.statusCode)): \(reason)"
                    )
                }

                do {
                    return try JSONDecoder().decode(PushChallengeResponse.self, from: responseData)
                } catch {
                    throw PushError.authFailed(reason: "Invalid challenge response")
                }
            } catch let urlError as URLError where isTransientChallengeNetworkError(urlError) && attempt < 2 {
                let delayNs = UInt64((attempt + 1) * 300_000_000)
                try? await Task.sleep(nanoseconds: delayNs)
                continue
            }
        }
        throw PushError.authFailed(reason: "Failed to fetch challenge")
    }

    private func isTransientChallengeNetworkError(_ error: URLError) -> Bool {
        switch error.code {
        case .networkConnectionLost, .notConnectedToInternet, .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    private func buildAuthPreimage(
        nonce: String,
        method: String,
        path: String,
        deviceToken: String,
        watchedAddresses: [String],
        watchedGroupIds: [String]?,
        primaryAddress: String,
        aliases: [String],
        walletPubkey: String,
        walletAddress: String,
        timestampMs: UInt64,
        expiresAtMs: UInt64
    ) -> String {
        let watchedHash = sha256Hex(canonicalizeWatchedAddressesForAuth(watchedAddresses).joined(separator: "\n"))
        let watchedGroupIdsHash = watchedGroupIds.map { sha256Hex(canonicalizeWatchedGroupIdsForAuth($0).joined(separator: "\n")) }
        let aliasesHash = sha256Hex(canonicalizeAliasesForAuth(aliases).joined(separator: "\n"))
        let deviceTokenHash = sha256Hex(deviceToken)

        let lines: [String] = [
            "domain=\(pushAuthDomain)",
            "nonce=\(nonce.trimmingCharacters(in: .whitespacesAndNewlines))",
            "method=\(method)",
            "path=\(path)",
            "device_token_hash=\(deviceTokenHash)",
            "watched_addresses_hash=\(watchedHash)"
        ] + (watchedGroupIdsHash.map { ["watched_group_ids_hash=\($0)"] } ?? []) + [
            "primary_address=\(primaryAddress)",
            "aliases_hash=\(aliasesHash)",
            "wallet_pubkey=\(walletPubkey)",
            "wallet_address=\(walletAddress)",
            "timestamp_ms=\(timestampMs)",
            "expires_at_ms=\(expiresAtMs)"
        ]
        return lines.joined(separator: "\n")
    }

    private struct DeviceKeyMaterial {
        let privateKey: P256.Signing.PrivateKey
        let publicKeyData: Data
        let keyId: String
    }

    private struct DeviceAuthProof {
        let scheme: String
        let keyId: String
        let pubkey: String
        let counter: UInt64
        let signature: String
    }

    private func loadOrCreateDeviceKeyMaterial() throws -> DeviceKeyMaterial {
        if let keyData = loadDeviceAuthPrivateKeyFromKeychain(),
           let privateKey = try? P256.Signing.PrivateKey(rawRepresentation: keyData) {
            let publicKeyData = privateKey.publicKey.x963Representation
            let keyId = Data(CryptoKit.SHA256.hash(data: publicKeyData)).hexString
            return DeviceKeyMaterial(privateKey: privateKey, publicKeyData: publicKeyData, keyId: keyId)
        }

        let privateKey = P256.Signing.PrivateKey()
        let keyData = privateKey.rawRepresentation
        saveDeviceAuthPrivateKeyToKeychain(keyData)
        let publicKeyData = privateKey.publicKey.x963Representation
        let keyId = Data(CryptoKit.SHA256.hash(data: publicKeyData)).hexString
        return DeviceKeyMaterial(privateKey: privateKey, publicKeyData: publicKeyData, keyId: keyId)
    }

    private func buildDeviceAuthPreimage(
        nonce: String,
        method: String,
        path: String,
        deviceToken: String,
        keyId: String,
        counter: UInt64,
        timestampMs: UInt64,
        expiresAtMs: UInt64
    ) -> String {
        let deviceTokenHash = sha256Hex(deviceToken)
        return [
            "domain=\(pushDeviceAuthDomain)",
            "nonce=\(nonce.trimmingCharacters(in: .whitespacesAndNewlines))",
            "method=\(method)",
            "path=\(path)",
            "device_token_hash=\(deviceTokenHash)",
            "key_id=\(keyId)",
            "counter=\(counter)",
            "timestamp_ms=\(timestampMs)",
            "expires_at_ms=\(expiresAtMs)"
        ].joined(separator: "\n")
    }

    private func buildDeviceAuthProof(
        nonce: String,
        method: String,
        path: String,
        normalizedDeviceToken: String,
        timestampMs: UInt64,
        expiresAtMs: UInt64
    ) throws -> DeviceAuthProof {
        let material = try loadOrCreateDeviceKeyMaterial()
        let counter = nextDeviceAuthCounter()
        let preimage = buildDeviceAuthPreimage(
            nonce: nonce,
            method: method,
            path: path,
            deviceToken: normalizedDeviceToken,
            keyId: material.keyId,
            counter: counter,
            timestampMs: timestampMs,
            expiresAtMs: expiresAtMs
        )
        let signature = try material.privateKey.signature(for: Data(preimage.utf8))
        return DeviceAuthProof(
            scheme: pushDeviceAuthScheme,
            keyId: material.keyId,
            pubkey: material.publicKeyData.base64EncodedString(),
            counter: counter,
            signature: signature.derRepresentation.base64EncodedString()
        )
    }

    private func generateDeviceCheckToken() async -> String? {
        #if targetEnvironment(simulator)
        return nil
        #else
        guard DCDevice.current.isSupported else {
            return nil
        }
        do {
            return try await DCDevice.current.generateToken().base64EncodedString()
        } catch {
            return nil
        }
        #endif
    }

    private func normalizeDeviceTokenForAuth(_ token: String) throws -> String {
        let cleaned = token.filter { $0.isHexDigit }.lowercased()
        if cleaned.count < 64 || cleaned.count > 512 || cleaned.count % 2 != 0 {
            throw PushError.authFailed(reason: "Invalid device token length")
        }
        return cleaned
    }

    private func canonicalizeWatchedAddressesForAuth(_ addresses: [String]) -> [String] {
        var set = Set<String>()
        for address in addresses {
            let normalized = address
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if !normalized.isEmpty {
                set.insert(normalized)
            }
        }
        return set.sorted()
    }

    private func canonicalizeWatchedGroupIdsForAuth(_ groupIds: [String]) -> [String] {
        var set = Set<String>()
        for groupId in groupIds {
            let normalized = groupId
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if !normalized.isEmpty {
                set.insert(normalized)
            }
        }
        return set.sorted()
    }

    private func canonicalizeAliasesForAuth(_ aliases: [String]) -> [String] {
        var set = Set<String>()
        for alias in aliases {
            let normalized = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            if !normalized.isEmpty {
                set.insert(normalized)
            }
        }
        return set.sorted()
    }

    private func canonicalAddressForAuth(_ address: String?, network: NetworkType) -> String? {
        guard var normalized = address?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty else {
            return nil
        }

        if !normalized.contains(":") {
            let prefix = network == .mainnet ? "kaspa" : "kaspatest"
            normalized = "\(prefix):\(normalized)"
        }

        normalized = normalized.lowercased()
        guard let parsed = KaspaAddress(address: normalized) else {
            return nil
        }
        return parsed.address
    }

    private func sha256Hex(_ value: String) -> String {
        Data(CryptoKit.SHA256.hash(data: Data(value.utf8))).hexString
    }

    private func isHexString(_ value: String) -> Bool {
        let charset = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        return !value.isEmpty && value.unicodeScalars.allSatisfy { charset.contains($0) }
    }

    private func isWalletBindingConflict(statusCode: Int, reason: String?) -> Bool {
        guard statusCode == 401, let reason else { return false }
        return reason.lowercased().contains("bound to another wallet")
    }

    private func currentWalletBindingFingerprint() -> String? {
        guard let token = deviceToken else { return nil }
        guard let walletPubkey = WalletManager.shared.currentWallet?.publicKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !walletPubkey.isEmpty else {
            return nil
        }
        return "\(token)|\(walletPubkey)"
    }

    private func shouldDeferRegistrationForWalletBindingConflict() -> Bool {
        guard let blockedFingerprint = walletBindingConflictFingerprint,
              let blockedUntil = walletBindingConflictUntil else {
            return false
        }
        guard let currentFingerprint = currentWalletBindingFingerprint(),
              currentFingerprint == blockedFingerprint else {
            clearWalletBindingConflictCooldown()
            return false
        }
        let now = Date()
        if now >= blockedUntil {
            clearWalletBindingConflictCooldown()
            return false
        }
        if let lastLog = lastWalletBindingConflictLogAt,
           now.timeIntervalSince(lastLog) < walletBindingConflictLogCooldown {
            return true
        }
        let remainingSeconds = Int(ceil(blockedUntil.timeIntervalSince(now)))
        AppLog.log("[Push] Skipping push registration for %ds due to wallet binding conflict", max(1, remainingSeconds))
        lastWalletBindingConflictLogAt = now
        return true
    }

    private func activateWalletBindingConflictCooldown(reason: String?) {
        guard let fingerprint = currentWalletBindingFingerprint() else { return }
        walletBindingConflictFingerprint = fingerprint
        walletBindingConflictUntil = Date().addingTimeInterval(walletBindingConflictCooldown)
        isRegistered = false
        persistRegistrationStatus(false)

        let now = Date()
        if let lastLog = lastWalletBindingConflictLogAt,
           now.timeIntervalSince(lastLog) < walletBindingConflictLogCooldown {
            return
        }
        lastWalletBindingConflictLogAt = now
        let normalizedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalizedReason, !normalizedReason.isEmpty {
            AppLog.log("[Push] Token-wallet binding conflict: %@. Deferring retries for %.0f seconds.",
                  normalizedReason,
                  walletBindingConflictCooldown)
        } else {
            AppLog.log("[Push] Token-wallet binding conflict. Deferring retries for %.0f seconds.",
                  walletBindingConflictCooldown)
        }
    }

    private func clearWalletBindingConflictCooldown() {
        walletBindingConflictFingerprint = nil
        walletBindingConflictUntil = nil
        lastWalletBindingConflictLogAt = nil
    }

    private func parseIndexerError(from data: Data) -> String? {
        if let decoded = try? JSONDecoder().decode(PushIndexerErrorResponse.self, from: data) {
            let message = decoded.error.trimmingCharacters(in: .whitespacesAndNewlines)
            return message.isEmpty ? nil : message
        }
        if let fallback = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !fallback.isEmpty {
            return fallback
        }
        return nil
    }

    private func decryptContextualPayload(_ payload: String, sender: String? = nil, txId: String? = nil) -> String? {
        guard let privateKey = try? KeychainService.shared.loadPrivateKey() else {
            AppLog.log("[Push] Decrypt failed: missing private key")
            return nil
        }
        quantumSafe = ChatService.shared.quantumSafeContext(privateKey: privateKey,
                                                           counterpart: sender.flatMap { ChatService.shared.quantumSafeCounterpart($0) })
        quantumSafeTxId = txId
        defer { quantumSafe = nil; quantumSafeTxId = nil }

        // A first-contact `dm` message reads as `comm` (ContextualPayloadFormat).
        if let payloadString = decodePayloadString(from: payload).map(ContextualPayloadFormat.normalized),
           (payloadString.hasPrefix("kchat:1:comm:") || payloadString.hasPrefix("ciph_msg:1:comm:")) {
            let parts = payloadString.split(separator: ":", maxSplits: 4, omittingEmptySubsequences: false)
            guard parts.count >= 5 else { return nil }
            let base64String = String(parts[4])
            guard let encryptedData = Data(base64Encoded: base64String) else { return nil }
            return decryptEncryptedBytes(encryptedData, privateKey: privateKey)
        }

        if let encryptedData = Data(base64Encoded: payload) {
            if let decrypted = decryptEncryptedBytes(encryptedData, privateKey: privateKey) {
                return decrypted
            }

            if let utf8 = String(data: encryptedData, encoding: .utf8) {
                if let hexData = Data(hexString: utf8) {
                    return decryptEncryptedBytes(hexData, privateKey: privateKey)
                }
                if let payloadString = decodePayloadString(from: utf8).map(ContextualPayloadFormat.normalized),
                   (payloadString.hasPrefix("kchat:1:comm:") || payloadString.hasPrefix("ciph_msg:1:comm:")) {
                    let parts = payloadString.split(separator: ":", maxSplits: 4, omittingEmptySubsequences: false)
                    if parts.count >= 5,
                       let nestedEncrypted = Data(base64Encoded: String(parts[4])) {
                        return decryptEncryptedBytes(nestedEncrypted, privateKey: privateKey)
                    }
                }
            }
        }

        if let encryptedData = Data(hexString: payload) {
            return decryptEncryptedBytes(encryptedData, privateKey: privateKey)
        }

        return nil
    }

    private func decodePayloadString(from payload: String) -> String? {
        if let payloadData = Data(hexString: payload),
           let payloadString = String(data: payloadData, encoding: .utf8) {
            return payloadString
        }
        if payload.hasPrefix("kchat:") || payload.hasPrefix("ciph_msg:") {
            return payload
        }
        return nil
    }

    /// The quantum-safe reader's keys while `decryptContextualPayload` runs.
    private var quantumSafe: QuantumSafeReader.Context?
    /// The push's transaction while `decryptContextualPayload` runs: a quantum-safe one opened here goes in the ledger, as the
    /// sync's opens do (audit 2026-12-21 L-Push).
    private var quantumSafeTxId: String?

    private func decryptEncryptedBytes(_ encryptedData: Data, privateKey: Data) -> String? {
        if QuantumSafeCipher.kind(of: encryptedData) != nil,
           let text = ChatService.openSealed(encryptedData, privateKey: privateKey, quantumSafe: quantumSafe) {
            if let quantumSafeTxId { QuantumSafeLedger.shared.note(quantumSafeTxId) }
            return text
        }
        guard let encrypted = KasiaCipher.EncryptedMessage(fromBytes: encryptedData) else {
            AppLog.log("[Push] Decrypt failed: invalid encrypted message len=%d", encryptedData.count)
            return nil
        }
        do {
            return try KasiaCipher.decrypt(encrypted, privateKey: privateKey)
        } catch {
            AppLog.log("[Push] Decrypt failed: %@", error.localizedDescription)
            return nil
        }
    }

    private func extractTimestamp(userInfo: [AnyHashable: Any]) -> Int64 {
        if let timestamp = userInfo["timestamp"] as? Int64 {
            return timestamp
        }
        if let timestamp = userInfo["timestamp"] as? NSNumber {
            return timestamp.int64Value
        }
        return Int64(Date().timeIntervalSince1970 * 1000)
    }

    private func extractAmount(userInfo: [AnyHashable: Any]) -> UInt64? {
        if let amount = userInfo["amount"] as? UInt64 {
            return amount
        }
        // a negative amount is no amount (UInt64(_:) would trap; uint64Value would wrap)
        if let amount = userInfo["amount"] as? Int {
            return amount >= 0 ? UInt64(amount) : nil
        }
        if let amount = userInfo["amount"] as? NSNumber {
            return amount.doubleValue >= 0 ? amount.uint64Value : nil
        }
        if let amount = userInfo["amount"] as? String, let value = UInt64(amount) {
            return value
        }
        return nil
    }

    private func pruneRecentlyHandledPushes() {
        let cutoff = Date().addingTimeInterval(-120)
        recentlyHandledPushes = recentlyHandledPushes.filter { $0.value >= cutoff }
    }

    private func scheduleRetryFetchIfActive(txId: String, sender: String, type: String?, timestamp: Int64? = nil) {
        guard UIApplication.shared.applicationState == .active else { return }
        if retryTasks[txId] != nil {
            return
        }

        let token = UUID()
        retryTaskTokens[txId] = token
        retryTasks[txId] = Task { [weak self] in
            let delays: [UInt64] = [5, 15, 30]
            for seconds in delays {
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                // cancelled (the message came another way): no more fetches (audit 2026-12-10 L8)
                guard !Task.isCancelled else { break }
                let fetched: Bool
                if type == "payment" {
                    fetched = await ChatService.shared.fetchPaymentByTxId(
                        txId,
                        sender: sender,
                        amount: nil,
                        timestamp: timestamp ?? Int64(Date().timeIntervalSince1970 * 1000)
                    )
                } else {
                    fetched = await ChatService.shared.fetchMessageByTxId(txId, sender: sender)
                }
                if fetched {
                    SharedDataManager.removePendingMessage(txId: txId)
                    await MainActor.run {
                        self?.recentlyHandledPushes[txId] = Date()
                    }
                    break
                }
            }
            await MainActor.run {
                // only this task's own entry: a newer retry for the same id stays (L8)
                guard let self, self.retryTaskTokens[txId] == token else { return }
                self.retryTasks[txId] = nil
                self.retryTaskTokens[txId] = nil
            }
        }
    }
}

// MARK: - APNs Environment

/// Which APNs endpoint the device token issued to THIS build belongs to.
///
/// APNs tokens are environment-scoped. A build installed from Xcode gets a *sandbox* token
/// (`api.sandbox.push.apple.com`); TestFlight and App Store builds get a *production* token
/// (`api.push.apple.com`). Sending a token to the wrong endpoint fails silently per device -
/// Apple answers `BadDeviceToken` and nothing is delivered - which is exactly how TestFlight
/// installs ended up receiving no pushes at all while a dev build on the same phone worked.
/// A single global server setting cannot serve both populations, so the app reports its own
/// environment at registration and the server routes per device.
enum ApnsEnvironment: String {
    case development
    case production

    /// Resolved once per process - the answer cannot change without a reinstall.
    static let current: ApnsEnvironment = resolve()

    private static func resolve() -> ApnsEnvironment {
        switch apsEnvironmentEntitlement() {
        case "development": return .development
        case "production": return .production
        default:
            // No embedded profile (or an unexpected value): fall back to the build config.
            #if DEBUG
            return .development
            #else
            return .production
            #endif
        }
    }

    /// Reads `aps-environment` out of the embedded provisioning profile - the accurate runtime
    /// signal for how this binary was signed. (`SecTaskCopyValueForEntitlement` is not public
    /// API on iOS, so the profile is the only supported way to read our own entitlements.)
    ///
    /// `embedded.mobileprovision` is a CMS blob with the profile plist stored as plain XML
    /// inside it, so the plist is sliced out between the XML prologue and the final `</plist>`.
    private static func apsEnvironmentEntitlement() -> String? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), options: [.backwards]),
              start.lowerBound < end.upperBound else {
            return nil
        }
        let plistData = Data(data[start.lowerBound..<end.upperBound])
        guard let plist = try? PropertyListSerialization.propertyList(
                from: plistData,
                options: [],
                format: nil
              ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let apsEnvironment = entitlements["aps-environment"] as? String else {
            return nil
        }
        return apsEnvironment
    }
}

// MARK: - Request Models

struct PushRegistrationRequest: Codable {
    let deviceToken: String
    let platform: String
    let watchedAddresses: [String]
    let watchedGroupIds: [String]?
    let watchedPublicChatChannels: [String]
    let hiddenPublicChatSenders: [String: [String]]
    /// The Public Chats and KaPosts fields below: the rooms whose bell is on and the account's
    /// KaPosts key and per-kind switches (empty from 2026-10-24 until they came back, 2026-11-21).
    let kapostsPubkey: String?
    let kapostsNotifyLikes: Bool
    let kapostsNotifyDislikes: Bool
    let kapostsNotifyComments: Bool
    let kapostsNotifyReposts: Bool
    let kapostsNotifyFollows: Bool
    /// "mentioned you" (Settings > Notifications > Mentions; audit 2026-11-24 notifications).
    let kapostsNotifyMentions: Bool
    /// Settings > Notifications > Play sound: false makes every push from the service silent
    /// (kasia-indexer `notify_sound`, `silent_tokens`), Received KAS and .kachat included.
    let notifySound: Bool
    /// Authors whose new posts this device wants a push for - the bell beside Follow
    /// (PUSH_EXTENSIONS.md §3a). Pubkeys, 66-hex compressed.
    let kapostsWatchAuthors: [String]
    /// Everyone this account blocked or muted on KaPost (66-hex): the push service sends no
    /// KaPost push whose actor is one of them (kasia-indexer `kaposts_blocked_pubkeys`; the list
    /// replaces the stored one).
    let kapostsBlockedPubkeys: [String]
    let primaryAddress: String?
    let aliases: [String]
    /// "development" | "production" - which APNs endpoint this device's token is valid for.
    let apnsEnvironment: String
    /// "k": this registration is K, the all-in-one app, which takes every kind of push (chats,
    /// groups, KaPost, rooms, Received KAS, .kachat). Without it the push service treats the
    /// `com.kachat.app` topic as the old chats-only KaChat (kachat-indexer docs/K_ALL_IN_ONE_PUSH.md).
    let app: String
    /// Received KAS (`address_activity`): the spending and Cold Storage addresses whose receives
    /// notify; empty with Address Activity off. The chatting address stays in `watchedAddresses`.
    let watchOnlyAddresses: [String]
    /// The gift and invite links this account gave that wait to be opened (owner, 2026-12-05: the
    /// indexer's only part in gifts and invites): a `gift_opened` push when one is spent
    /// (kachat-indexer docs/GIFT_OPENED_PUSH.md).
    let giftAddresses: [String]
    /// This account's gift request pot (owner, 2026-12-05): a `gift_request` push for each request
    /// (kachat-indexer docs/GIFT_REQUEST_PUSH.md).
    let giftRequestPots: [String]
    /// This account's vault addresses a withdrawal would be spent from (owner, 2026-12-14): a `vault_spent` push the
    /// moment one is spent, so a withdrawal nobody started here is seen while it can still be cancelled
    /// (kachat-indexer docs/VAULT_SPENT_PUSH.md). K also checks every time it opens.
    let vaultAddresses: [String]
    let auth: PushAuthRequest?

    enum CodingKeys: String, CodingKey {
        case deviceToken = "device_token"
        case platform
        case watchedAddresses = "watched_addresses"
        case watchedGroupIds = "watched_group_ids"
        case watchedPublicChatChannels = "watched_broadcast_channels"
        case hiddenPublicChatSenders = "hidden_broadcast_senders"
        case kapostsPubkey = "kaposts_pubkey"
        case kapostsNotifyLikes = "kaposts_notify_likes"
        case kapostsNotifyDislikes = "kaposts_notify_dislikes"
        case kapostsNotifyComments = "kaposts_notify_comments"
        case kapostsNotifyReposts = "kaposts_notify_reposts"
        case kapostsNotifyFollows = "kaposts_notify_follows"
        case kapostsNotifyMentions = "kaposts_notify_mentions"
        case notifySound = "notify_sound"
        case kapostsWatchAuthors = "kaposts_watch_authors"
        case kapostsBlockedPubkeys = "kaposts_blocked_pubkeys"
        case primaryAddress = "primary_address"
        case aliases
        case apnsEnvironment = "apns_environment"
        case app
        case watchOnlyAddresses = "watch_only_addresses"
        case giftAddresses = "gift_addresses"
        case giftRequestPots = "gift_request_pots"
        case vaultAddresses = "vault_addresses"
        case auth
    }
}

struct PushUpdateRequest: Codable {
    let deviceToken: String
    let watchedAddresses: [String]
    let watchedGroupIds: [String]?
    let watchedPublicChatChannels: [String]
    let hiddenPublicChatSenders: [String: [String]]
    let kapostsPubkey: String?
    /// See PushRegistrationRequest: the same five switches, kept current on every update.
    let kapostsNotifyLikes: Bool
    let kapostsNotifyDislikes: Bool
    let kapostsNotifyComments: Bool
    let kapostsNotifyReposts: Bool
    let kapostsNotifyFollows: Bool
    /// "mentioned you" (Settings > Notifications > Mentions; audit 2026-11-24 notifications).
    let kapostsNotifyMentions: Bool
    /// Settings > Notifications > Play sound: false makes every push from the service silent
    /// (kasia-indexer `notify_sound`, `silent_tokens`), Received KAS and .kachat included.
    let notifySound: Bool
    /// Authors whose new posts this device wants a push for - the bell beside Follow
    /// (PUSH_EXTENSIONS.md §3a). Pubkeys, 66-hex compressed.
    let kapostsWatchAuthors: [String]
    /// Everyone this account blocked or muted on KaPost (66-hex): the push service sends no
    /// KaPost push whose actor is one of them (kasia-indexer `kaposts_blocked_pubkeys`; the list
    /// replaces the stored one).
    let kapostsBlockedPubkeys: [String]
    let primaryAddress: String?
    let aliases: [String]
    /// "development" | "production" - which APNs endpoint this device's token is valid for.
    let apnsEnvironment: String
    /// "k": this registration is K, the all-in-one app, which takes every kind of push (chats,
    /// groups, KaPost, rooms, Received KAS, .kachat). Without it the push service treats the
    /// `com.kachat.app` topic as the old chats-only KaChat (kachat-indexer docs/K_ALL_IN_ONE_PUSH.md).
    let app: String
    /// Received KAS (`address_activity`): the spending and Cold Storage addresses whose receives
    /// notify; empty with Address Activity off. The chatting address stays in `watchedAddresses`.
    let watchOnlyAddresses: [String]
    /// The gift and invite links this account gave that wait to be opened (owner, 2026-12-05: the
    /// indexer's only part in gifts and invites): a `gift_opened` push when one is spent
    /// (kachat-indexer docs/GIFT_OPENED_PUSH.md).
    let giftAddresses: [String]
    /// This account's gift request pot (owner, 2026-12-05): a `gift_request` push for each request
    /// (kachat-indexer docs/GIFT_REQUEST_PUSH.md).
    let giftRequestPots: [String]
    /// This account's vault addresses a withdrawal would be spent from (owner, 2026-12-14): a `vault_spent` push the
    /// moment one is spent, so a withdrawal nobody started here is seen while it can still be cancelled
    /// (kachat-indexer docs/VAULT_SPENT_PUSH.md). K also checks every time it opens.
    let vaultAddresses: [String]
    let auth: PushAuthRequest?

    enum CodingKeys: String, CodingKey {
        case deviceToken = "device_token"
        case watchedAddresses = "watched_addresses"
        case watchedGroupIds = "watched_group_ids"
        case watchedPublicChatChannels = "watched_broadcast_channels"
        case hiddenPublicChatSenders = "hidden_broadcast_senders"
        case kapostsPubkey = "kaposts_pubkey"
        case kapostsNotifyLikes = "kaposts_notify_likes"
        case kapostsNotifyDislikes = "kaposts_notify_dislikes"
        case kapostsNotifyComments = "kaposts_notify_comments"
        case kapostsNotifyReposts = "kaposts_notify_reposts"
        case kapostsNotifyFollows = "kaposts_notify_follows"
        case kapostsNotifyMentions = "kaposts_notify_mentions"
        case notifySound = "notify_sound"
        case kapostsWatchAuthors = "kaposts_watch_authors"
        case kapostsBlockedPubkeys = "kaposts_blocked_pubkeys"
        case primaryAddress = "primary_address"
        case aliases
        case apnsEnvironment = "apns_environment"
        case app
        case watchOnlyAddresses = "watch_only_addresses"
        case giftAddresses = "gift_addresses"
        case giftRequestPots = "gift_request_pots"
        case vaultAddresses = "vault_addresses"
        case auth
    }
}

struct PushUnregisterRequest: Codable {
    let deviceToken: String
    let auth: PushAuthRequest?

    enum CodingKeys: String, CodingKey {
        case deviceToken = "device_token"
        case auth
    }
}

struct PushAuthRequest: Codable {
    let walletPubkey: String
    let walletAddress: String
    let nonce: String
    let timestampMs: UInt64
    let expiresAtMs: UInt64
    let signature: String
    let devicecheckToken: String?
    let deviceAuth: PushDeviceAuthRequest?

    enum CodingKeys: String, CodingKey {
        case walletPubkey = "wallet_pubkey"
        case walletAddress = "wallet_address"
        case nonce
        case timestampMs = "timestamp_ms"
        case expiresAtMs = "expires_at_ms"
        case signature
        case devicecheckToken = "devicecheck_token"
        case deviceAuth = "device_auth"
    }
}

struct PushDeviceAuthRequest: Codable {
    let scheme: String
    let keyId: String
    let pubkey: String
    let counter: UInt64
    let signature: String

    enum CodingKeys: String, CodingKey {
        case scheme
        case keyId = "key_id"
        case pubkey
        case counter
        case signature
    }
}

private struct PushChallengeResponse: Decodable {
    let nonce: String
    let issuedAtMs: UInt64
    let expiresAtMs: UInt64

    enum CodingKeys: String, CodingKey {
        case nonce
        case issuedAtMs = "issued_at_ms"
        case expiresAtMs = "expires_at_ms"
    }
}

private struct PushIndexerErrorResponse: Decodable {
    let error: String
}

// MARK: - Errors

enum PushError: LocalizedError {
    case permissionDenied
    case noDeviceToken
    case invalidResponse
    case registrationFailed(statusCode: Int, reason: String?)
    case updateFailed
    case registrationTimedOut
    case registrationInProgress
    case noWatchedAddresses
    case authFailed(reason: String)
    case noPushService

    var errorDescription: String? {
        switch self {
        case .noPushService:
            return NSLocalizedString("This network has no push service yet.", comment: "Push error: the current network has no push service address")
        case .permissionDenied:
            return AppLocalization.string("Notification permission denied")
        case .noDeviceToken:
            return AppLocalization.string("No device token available. Please enable notifications.")
        case .invalidResponse:
            return AppLocalization.string("Invalid response from server")
        case .registrationFailed(let statusCode, let reason):
            if let reason,
               !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return String(format: AppLocalization.string("Registration failed (status: %lld): %@"), Int64(statusCode), reason)
            }
            return String(format: AppLocalization.string("Registration failed (status: %lld)"), Int64(statusCode))
        case .updateFailed:
            return AppLocalization.string("Failed to update push registration")
        case .registrationTimedOut:
            return AppLocalization.string("Push registration timed out")
        case .registrationInProgress:
            return AppLocalization.string("Push registration already in progress")
        case .noWatchedAddresses:
            return AppLocalization.string("No addresses available for push notifications")
        case .authFailed(let reason):
            return String(format: AppLocalization.string("Push auth failed: %@"), reason)
        }
    }
}
