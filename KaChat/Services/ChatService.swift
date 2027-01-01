import Foundation
import Combine
import UIKit
import UserNotifications
import CryptoKit

/// RPC connection status for the status indicator
enum RpcConnectionStatus {
    case connected      // UTXO subscription confirmed (green)
    case connecting     // Connection is being established (orange)
    case disconnected   // Not connected (red)
}

enum CatchUpSyncTrigger: String {
    case appActive = "app-active"
    case subscriptionRestart = "subscription-restart"
    case rpcSubscriptionsRestored = "rpc-subscriptions-restored"
    case pushMarkedUnreliable = "push-marked-unreliable"
    case failedSyncRetry = "failed-sync-retry"
    case indexerRecovered = "indexer-recovered"
}

/// Which chats are being fetched, for the Chats list's rows. Its own object: on `ChatService` a sync redrew the open chat twice
/// for every contact it got to.
@MainActor
final class ChatFetchStates: ObservableObject {
    static let shared = ChatFetchStates()
    private(set) var states: [String: ChatService.ChatFetchState] = [:]
    private var isAnnounced = false

    /// Another account: none of the last one's marks (audit 2026-12-05 L15).
    func reset() {
        guard !states.isEmpty else { return }
        states = [:]
        objectWillChange.send()
    }

    func set(_ state: ChatService.ChatFetchState?, for address: String) {
        states[address] = state
        guard !isAnnounced else { return }
        isAnnounced = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.isAnnounced = false
            self?.objectWillChange.send()
        }
    }
}

@MainActor
final class ChatService: ObservableObject {
    static let shared = ChatService()

    @Published var conversations: [Conversation] = [] {
        didSet {
            // every change, anywhere: the ingest index checks it (audit 2026-12-10-4 M12)
            conversationsGeneration &+= 1
            scheduleBadgeUpdate()
            scheduleChatListSnapshotPersist()
        }
    }
    @Published var isLoading = false
    @Published var declinedContacts: Set<String> = []
    /// Message Requests state per wallet (`ChatRequestState`), loaded on first use - see the
    /// Message Requests section of ChatService+Conversations.swift.
    var chatRequestCache: [String: ChatRequestState] = [:]
    /// `messageRequestCount` for the inputs it was last worked out from: the chat list reads it on
    /// every redraw, and working it out scans the messages of every unanswered chat.
    var requestCountMemo: (key: Int, count: Int)?
    /// Bumped on every accept / reject / private / block change, so lists re-filter.
    @Published var chatRequestsRevision = 0
    /// Whether each indexer answers inbox lookups (`KasiaAPIClient.probeInboxSupport`).
    var inboxSupportByIndexer: [String: Bool] = [:]
    var inboxSyncInFlight = false
    /// The wallet whose first-contact messages the block stream is being read for (indexer down).
    var inboxBlockScanWallet: String?
    var inboxBlockScanHandlerId: UUID?
    @Published var replyingTo: ChatMessage?
    /// The message whose text the composer is editing (the user's own) - see `sendEdit`.
    @Published var editingMessage: ChatMessage?
    private(set) var replyingIn: String?
    private(set) var editingIn: String?
    /// This wallet's reactions, keyed by the txId of the message they target - loaded once per
    /// conversation (see `loadReactions(for:)`) and kept live afterward by `sendReaction`/the
    /// incoming-reaction interception in `addMessageToConversation` applying updates directly,
    /// rather than a Core Data change-notification round trip for every update.
    @Published var reactionsByTxId: [String: [MessageStore.ReactionSnapshot]] = [:]
    /// The newest edit per message txId, for the open conversation - see `MessageEditCodec`.
    @Published var editsByTxId: [String: MessageEditSnapshot] = [:]
    /// The newest edit of each chat's last message, for the chat list's preview line
    /// (`loadPreviewEdits`). `editsByTxId` only holds the chats opened since launch, so the list
    /// kept showing a message's text from before it was edited.
    @Published var previewEditsByTxId: [String: MessageEditSnapshot] = [:]
    /// Your own edits going out, and the ones that failed (`failedEditText`).
    @Published var outgoingEdits = OutgoingEdits()
    /// Newest reaction per contact, across every message in that conversation - not scoped to
    /// whichever single conversation is currently open (unlike `reactionsByTxId`), since the chat
    /// list needs this for every row at once. Refreshed by `refreshLatestReactionPreviews()`; see
    /// `ChatListView`'s `ConversationRow` for where it's compared against `lastMessage.timestamp`.
    @Published var latestReactionByContact: [String: MessageStore.LatestReactionPreview] = [:]
    /// The account and the store's reaction revision `latestReactionByContact` was last read for (audit 2026-12-20).
    var lastReactionPreviewRead: (owner: String?, revision: Int)?
    var settingsViewModel: SettingsViewModel?
    var cachedSettings = SettingsViewModel.loadSettings()
    @Published var activeConversationAddress: String?
    /// The chat screen that opened it: only that one closing closes it (`leaveConversation`).
    var activeConversationViewer: UUID?
    enum ChatFetchState {
        case loading
        case failed
    }
    var chatFetchStates: [String: ChatFetchState] { ChatFetchStates.shared.states }

    /// Sets (or clears, with nil) a contact's fetch state, publishing only when it changes.
    /// Every chat list row reads this dictionary, and a same-value write - removing a key that
    /// is not there, re-marking a loading contact loading - still re-rendered all of them, twice
    /// per contact on every full sync.
    func setChatFetchState(_ state: ChatFetchState?, for address: String) {
        guard chatFetchStates[address] != state else { return }
        if let state {
            ChatFetchStates.shared.set(state, for: address)
        } else {
            ChatFetchStates.shared.set(nil, for: address)
        }
    }

    /// Per-contact last-read blockTime, seeded from the persisted read cursor when messages are
    /// loaded from the store and advanced when a chat is read. `addMessageToConversation` consults
    /// it so the initial full re-sync (which re-fetches all history with `lastPollTime == 0`) never
    /// counts an already-read message as unread - the txId dedup alone misses messages re-fetched
    /// below the trimmed in-memory window. Unseeded contacts default to 0 (no gating), preserving
    /// existing behavior. Cleared on wallet switch.
    var readCursorByAddress: [String: Int64] = [:]
    /// The account whose saved read cursors are in `readCursorByAddress` (`seedReadCursorsIfNeeded`).
    var readCursorsSeededFor: String?
    /// The account whose saved messages are in `conversations`; until then only the newest of each
    /// chat is (the list's snapshot), so a re-read message can't be told from a new one.
    var conversationsHydratedFor: String?
    /// When `conversationsHydratedFor` was last set: the initial sync's Phase 3 skips a second
    /// full read moments after the launch's own (audit 2026-12-10-4 M12).
    var conversationsHydratedAt: Date?
    /// Cache of `historyReadThroughMs`.
    var cachedHistoryReadThrough: (address: String, blockTimeMs: Int64)?
    /// Reply originals read from the store, by "account|contact|txId" (audit 2026-12-10-3 M2).
    var storedOriginalMemo: [String: ChatMessage] = [:]
    /// Bumped by every change to `conversations` (audit 2026-12-10-4 M12).
    var conversationsGeneration: UInt64 = 0

    /// Cache for the persisted per-wallet import baseline (ms since epoch) - the moment the
    /// wallet first landed on this device. Everything mined before it is history a re-import or
    /// backfill fetches, not new mail, so `addMessageToConversation` treats it as a floor on the
    /// per-contact read cursor (no unread badges, no local notifications for backfilled history).
    /// 0 / absent for wallets imported before this existed, which disables the gate entirely and
    /// preserves their old behavior. See `recordWalletImportBaseline` / `walletImportBaselineMs`.
    var cachedWalletImportBaseline: (address: String, blockTimeMs: Int64)?

    enum ContactFetchResult {
        case success(added: Bool)
        case failure
    }

    var chatFetchCounts: [String: Int] = [:]
    var chatFetchFailed: Set<String> = []

    /// Pending navigation from notification tap (used when app launches from terminated state)
    @Published var pendingChatNavigation: String?
    /// A tapped profile link: the chat list opens User Info for this address
    /// (`KaChatLinkRouter.openProfile`).
    @Published var pendingProfileAddress: String?

    /// Images handed over from the Share Extension, keyed by contact address. Staged here until
    /// that contact's chat opens, then attached to the composer as a pending photo
    /// (see `ChatDetailView.attachPendingShareImageIfAvailable`). Session-only by design.
    var pendingShareImages: [String: Data] = [:]

    func stagePendingShareImage(_ data: Data, for contactAddress: String) {
        pendingShareImages[contactAddress] = data
    }

    func pendingShareImage(for contactAddress: String) -> Data? {
        pendingShareImages[contactAddress]
    }

    func clearPendingShareImage(for contactAddress: String) {
        pendingShareImages.removeValue(forKey: contactAddress)
    }

    // Connection status properties
    @Published var isRpcSubscribed = false
    @Published var lastSuccessfulSyncDate: Date?
    // Connection node + latency live on a DEDICATED observable, not @Published here: they update
    // ~every 2s (latency EWMA) and are shown ONLY in the connection-detail screen, but as
    // @Published on this shared @EnvironmentObject each tick re-rendered every observer,
    // including the chat thread. NodeConnectionInfo.shared is watched only by that screen.
    var currentConnectedNode: String? {
        get { NodeConnectionInfo.shared.currentConnectedNode }
        set { NodeConnectionInfo.shared.currentConnectedNode = newValue }
    }
    var currentNodeLatencyMs: Int? {
        get { NodeConnectionInfo.shared.currentNodeLatencyMs }
        set { NodeConnectionInfo.shared.currentNodeLatencyMs = newValue }
    }

    struct QueuedUtxoNotification {
        let parsed: ParsedUtxosChangedNotification
        let txIds: Set<String>
    }

    enum OutgoingAttemptPhase {
        case queued
        case submitting
        case submitted
    }

    struct OutgoingTxAttempt {
        let messageId: UUID
        let pendingTxId: String
        let contactAddress: String
        let messageType: ChatMessage.MessageType
        var txId: String?
        var phase: OutgoingAttemptPhase
        var updatedAt: Date
    }

    struct SyncObjectCursor: Codable {
        var lastFetchedBlockTime: UInt64
    }

    enum PushReliabilityState: String {
        case disabled
        case unknown
        case reliable
        case unreliable
    }

    struct PendingPushObservation {
        let txId: String
        let senderAddress: String
        let observedAt: Date
    }

    /// Computed connection status based on node subscription state
    var connectionStatus: RpcConnectionStatus {
        let nodePoolState = NodePoolService.shared.subscriptionState
        switch nodePoolState {
        case .subscribed:
            return .connected
        case .connecting, .failover:
            return .connecting
        case .disconnected, .failed:
            break
        }
        if isRpcSubscribed {
            return .connected
        }
        return .disconnected
    }

    let apiClient = KasiaAPIClient.shared
    let contactsManager = ContactsManager.shared
    let userDefaults = UserDefaults.standard
    let messageStore = MessageStore.shared
    var messageSyncTask: Task<Void, Never>?
    /// Goes up when a new save takes a waiting one's place (`scheduleMessageStoreSync`).
    var messageSyncRun = 0
    var messageStoreReloadTask: Task<Void, Never>?
    var lastMessageStoreReloadAt: Date = .distantPast
#if targetEnvironment(macCatalyst)
    let messageStoreReloadMinInterval: TimeInterval = 2.5
#else
    let messageStoreReloadMinInterval: TimeInterval = 1.0
#endif
    // Keep only a recent in-memory slice per conversation by default.
    // Older pages are loaded on demand in ChatDetailView.
    // `nonisolated static` (not an instance property) so `trimMessagesForMemory` can stay
    // `nonisolated static` and run off the main actor - see that function's doc comment. `static`
    // alone isn't enough: a static member of an `@MainActor` type is still actor-isolated by
    // default unless explicitly marked `nonisolated` too.
    nonisolated static let inMemoryConversationWindowSize = 160

    /// The background load of the open chat's whole history (see `loadFullHistory`).
    var fullHistoryLoadTask: Task<Void, Never>?
    /// The chat most recently left, trimmed back to the in-memory window once the chat list is
    /// showing again (`trimLeftConversationIfNeeded`).
    var lastLeftConversationAddress: String?

    struct PendingOutgoingRef {
        let txId: String
        let messageType: ChatMessage.MessageType
        let timestamp: Date
    }
    var pendingOutgoingQueue: [String: [PendingOutgoingRef]] = [:]
    /// A send older than this has no task or retry timer left: they died with the last run.
    let runStartedAt = Date()
    /// When a message was last tried, by its `pending_` id: a copy read back after a late Retry is still that message's.
    var outgoingTriedAt: [String: Date] = [:]
    /// The accounts `failPendingSendsFromBeforeThisRun` has been through in this run.
    var leftoverPendingSendsCheckedWallets: Set<String> = []
    var olderHistoryPageTasks: [String: Task<Int, Never>] = [:]
    var olderHistoryExhaustedContacts: Set<String> = []
    var needsMessageStoreSyncAfterBatch = false
    /// A batch's cursors (and `lastPollTime`) wait for its messages to be written: killed between the two, the next sync reads them
    /// again rather than past them (audit 2026-12-20).
    var cursorsOwedAfterWrite = false
    /// "account|cursor key" of the chats read again from `quantumSafeBeganMs` in this run (`quantumSafeCatchUpFloor`).
    var quantumSafeReadAgain: Set<String> = []
    /// Where that read stopped for a chat with more than one read holds: the next goes on from there (audit 2027-01-01).
    var quantumSafeReadAgainFrom: [String: UInt64] = [:]
    /// Whose key couldn't be looked up just now (`waitForQuantumSafeHistory`): not waited for again for half a minute.
    var quantumSafeLookupFailedAt: [String: Date] = [:]
    /// Sends turned away because their account was left: marked failed once it's back (`failPendingSendsFromBeforeThisRun`).
    var sendsRefusedOnSwitch: Set<String> = []
    /// The account whose catch-up is done once its messages are written (`saveOwedCursors`).
    var quantumSafeCaughtUpOwed: String?
    /// The account whose saved `quantumSafeReadAgain` was read in, and how many of its entries are saved (audit 2026-12-21 B5).
    var quantumSafeReadAgainLoadedFor: String?
    var quantumSafeReadAgainSavedCount = 0
    /// Rows written straight to the store, which isn't waited for (`keepReadAgain`, memos, `replaceUnreadableMessage`): txId -> the
    /// text written. Read back before the catch-up's state is saved (audit 2026-12-21 L-QS).
    var quantumSafeRefiles: [String: String] = [:]
    var quantumSafeRefilesChecking = false
    /// Chats whose key came in this run after their messages (lowercased address -> when): a stored unreadable copy of one read
    /// again is written over, as the catch-up does (audit 2026-12-21 L-QS).
    var quantumSafeKeyLearnedAt: [String: UInt64] = [:]
    /// Writes of dirty chats under way: their set is emptied as they start, so an empty set alone doesn't mean nothing is only in memory.
    var dirtyWritesInFlight = 0
    var lastMessageStoreSyncScheduledAt: Date?
    /// A save put off to the end of the throttle window is waiting; later saves ride on it.
    var messageStoreSyncTrailingPending = false
    let messageStoreSyncMinInterval: TimeInterval = 5.0
    var dirtyConversationAddresses = Set<String>()
    var lastFullStoreMaintenanceAt: Date = .distantPast
    let fullStoreMaintenanceInterval: TimeInterval = 600
    var legacyMigrationScheduled = false
    var resolveRetryCounts: [String: Int] = [:]
    var resolveRetryTasks: [String: Task<Void, Never>] = [:]
    var incomingResolutionPendingTxIds = Set<String>()
    var incomingResolutionWarningTxIds = Set<String>()
    var incomingResolutionAmountHints: [String: UInt64] = [:]
    var hiddenPaymentTxIdTimestamps: [String: UInt64] = [:]
    let incomingResolutionMaxAdditionalRetries = 10
    let incomingResolutionBaseDelayNs: UInt64 = 2_000_000_000
    let incomingResolutionMaxDelayNs: UInt64 = 300_000_000_000
    let hiddenPaymentTxMaxAgeMs: UInt64 = 30 * 24 * 60 * 60 * 1000
    var selfStashRetryCounts: [String: Int] = [:]
    /// A contact's live message whose payload couldn't be read yet: tries so far (`resolveAndProcessSelfStash`).
    var contactSelfStashRetries: [String: Int] = [:]
    var selfStashFirstAttemptAt: [String: Date] = [:]
    var mempoolResolveInFlight = Set<String>()
    var mempoolResolvedTxIds = Set<String>()
    var mempoolPayloadByTxId: [String: String] = [:]
    /// Spending-address chat payments whose send got no answer, by txid: the notice each owes
    /// (`sendOwedSpendingNoticeIfAny`). Kept across an account switch; each names its owner.
    var owedSpendingNotices: [String: OwedSpendingNotice] = [:]
    var contextualFetchInFlight = Set<String>()
    var handshakeFetchTasks: [String: Task<[HandshakeResponse], Error>] = [:]
    var paymentFetchTasks: [String: Task<PaymentFetch, Error>] = [:]
    let messagesKey = "kachat_messages"
    /// The pre-5.3 key that held every account's drafts; read once, then removed.
    let draftsKey = "kachat_message_drafts"
    let aliasesKey = "kachat_conversation_aliases"
    let ourAliasesKey = "kachat_our_aliases"
    let conversationPrimaryAliasesKey = "kachat_conversation_aliases_primary"
    let ourPrimaryAliasesKey = "kachat_our_aliases_primary"
    let conversationAliasUpdatedAtKey = "kachat_conversation_aliases_updated_at"
    let ourAliasUpdatedAtKey = "kachat_our_aliases_updated_at"
    let conversationIdsKey = "kachat_conversation_ids"
    let declinedContactsKey = "kachat_declined_contacts"
    /// The sync high-water marks, kept per network (IOS-004): one key is one account on both
    /// networks, but each chain has its own history, so a time synced on testnet must never be
    /// where mainnet starts reading (and the other way round). Mainnet keeps the original keys.
    /// The network is fixed for the process (a switch applies at launch), so these are stable.
    var lastPollTimeKey: String { Self.networkScopedKey("kachat_last_poll_time") }
    var syncCursorsKey: String { Self.networkScopedKey("kachat_sync_object_cursors") }

    static func networkScopedKey(_ base: String, network: NetworkType = AppSettings.load().networkType) -> String {
        network == .mainnet ? base : "\(base)_\(network.rawValue)"
    }

    /// Once: the unscoped keys held whichever network synced last. If that is testnet (the app
    /// runs on it now), they move to the testnet keys and mainnet starts without a cursor - a
    /// full re-read, instead of starting from testnet's time and missing mainnet history.
    static func migrateSyncCursorsToNetworkScopeIfNeeded(_ defaults: UserDefaults) {
        let doneKey = "kachat_sync_cursors_network_scoped"
        guard !defaults.bool(forKey: doneKey) else { return }
        defaults.set(true, forKey: doneKey)
        guard AppSettings.load().networkType == .testnet else { return }
        for base in ["kachat_last_poll_time", "kachat_sync_object_cursors"] {
            let scoped = networkScopedKey(base, network: .testnet)
            if defaults.object(forKey: scoped) == nil, let value = defaults.object(forKey: base) {
                defaults.set(value, forKey: scoped)
            }
            defaults.removeObject(forKey: base)
        }
    }
    let pendingSelfStashKey = "kachat_pending_self_stash"
    let routingStatesKey = "kachat_routing_states"
    let deterministicMigrationDoneKey = "kachat_deterministic_migration_done"
    let pushReliabilityStateKey = "kachat_push_reliability_state"
    let pushConsecutiveMissesKey = "kachat_push_consecutive_misses"
    let pushLastCatchUpSyncAtKey = "kachat_push_last_catchup_sync_at"
    let pushLastReregisterAtKey = "kachat_push_last_reregister_at"
    let hiddenPaymentTxIdsKey = "kachat_hidden_payment_tx_ids_v1"
    let syncReorgBufferMs: UInt64 = 600_000
    /// Short reorg rewind for the HIGH-FREQUENCY live-tail fetch paths (the ~2s open-chat poll
    /// and the 5s foreground contact sweep). Rewinding the cursor a full 10 minutes on every
    /// one of those fetches re-downloaded the same recent window hundreds of times per hour;
    /// 90s still comfortably covers real reorg depth for a poll that just ran seconds ago, and
    /// the txId dedupe in `addMessageToConversation` remains the safety net. Catch-up syncs
    /// (subscription restore, app-active, push-triggered) keep the full `syncReorgBufferMs`.
    let liveTailReorgBufferMs: UInt64 = 90_000

    var activeContacts: [Contact] {
        contactsManager.activeContacts
    }

    var currentSettings: AppSettings {
        settingsViewModel?.settings ?? cachedSettings
    }

    /// Delay between syncs when UTXO subscription is inactive (60 seconds after last sync completes)
    let pollDelayAfterSync: TimeInterval = 60.0

    var pollTask: Task<Void, Never>?
    /// Fast per-contact indexer poll for the CURRENTLY-OPEN 1:1 chat. iOS otherwise relies only
    /// on the confirmation-gated utxosChanged push for live DMs (no foreground indexer poll at
    /// all, unlike desktop's 5s and Android's 2s loops), which made new incoming messages in an
    /// open chat lag. This gives the actively-viewed conversation 2 s delivery while it's busy or the
    /// subscription is down, 8 s (24 s on cellular) otherwise.
    var activeChatPollTask: Task<Void, Never>?
    /// Foreground defense-in-depth indexer sweep over ALL active contacts (desktop polls every
    /// 5s, Android every 2s; iOS otherwise trusts the utxosChanged push alone for closed chats).
    /// Serial per-contact `fetchContextualMessagesFromContact` calls, ~30s between sweeps, backs
    /// off on indexer failure. Runs only while the app is active AND the UTXO subscription is
    /// down or unverified (see `isUtxoSubscriptionHealthy`); cancelled on background, wallet
    /// switch/teardown and logout. Owned by `startForegroundContactSweep()`.
    ///
    /// It used to walk up to 40 contacts every 5 s whether or not the subscription was fine -
    /// 250-480 indexer requests a minute on a busy wallet, more traffic than the subscription
    /// it was backing up, and load on the indexer that grew with every user.
    var foregroundSweepTask: Task<Void, Never>?
    /// The sweep runs on `ForegroundBeat` (30 s on Wi-Fi, 60 s on cellular); after a failed sweep
    /// it waits twice as many beats, up to this, so an unreachable indexer is never hammered in
    /// a tight loop, back to every beat on the next success.
    let foregroundSweepMaxInterval: TimeInterval = 120.0
    /// Per-sweep contact cap. The few most recently active contacts are in every pass
    /// (`foregroundSweepPinnedContacts`); the rest of the window rotates through everyone
    /// else, so with many contacts each one is reached within a few passes rather than the
    /// long tail never being reached at all.
    let foregroundSweepMaxContacts = 12
    let foregroundSweepPinnedContacts = 4
    /// Where the rotating part of the sweep window resumes on the next pass.
    var foregroundSweepRotationOffset = 0
    /// How recently the primary subscription must have been verified alive for the sweep to
    /// stand down: the pool's own healthy window (about 40 s on Wi-Fi, 100 s on an expensive
    /// path, where the keepalive is 45 s), plus a little slack for a tick that runs late. A fixed
    /// 120 s left the sweep standing down for over a minute on Wi-Fi after the keepalive had
    /// stopped proving anything (audit 2026-11-25 N10).
    var utxoSubscriptionFreshness: TimeInterval {
        NodePoolService.shared.subscriptionHealthyWindow + 20
    }
    /// Group-chat backstop riding on the sweep loop. Live group delivery is the blockAdded
    /// block-scan (GroupChatService), whose only recovery is a catch-up on scenePhase .active -
    /// while the app SITS open, a block missed during a brief stream gap stayed missing until
    /// the next background/foreground cycle. The sweep loop runs a cursor-based
    /// `GroupChatService.performCatchUpSync()` at most once per this interval as the group
    /// equivalent of the 1:1 contact sweep.
    var lastForegroundGroupCatchUpAt: Date?
    /// Every three minutes while group traffic is arriving live (the indexer poll, or the
    /// block stream; the catch-up then only covers gaps), every minute while it is not.
    var foregroundGroupCatchUpInterval: TimeInterval {
        GroupChatService.shared.isLiveDeliveryActive ? 180.0 : 60.0
    }
    /// The one-shot 4-phase initial sync started by `startPolling`. Tracked so wallet transitions
    /// (import/switch/logout) can cancel it - otherwise the previous wallet's historical sync keeps
    /// running past the switch and writes its messages into the *new* wallet's store, leaking one
    /// account's chats into another. Backed up by the write-time `isActiveWallet` guard.
    var initialSyncTask: Task<Void, Never>?
    var lastPollTime: UInt64 = 0
    var syncObjectCursors: [String: SyncObjectCursor] = [:]
    var syncObjectCursorsDirty = false
    /// Where a chat was asked to be read again from while a read of it was still filing: that read's cursor stops there.
    var rewindsDuringRead: [String: UInt64] = [:]
    @Published var isSyncInProgress = false
    /// How many syncs are running: see `beginSyncBlockTime`.
    var syncDepth = 0

    var syncMaxBlockTime: UInt64?
    var isConfigured = false
    /// On-chain payload kinds already read (see `onChainPayloadKind`), so each transaction is
    /// fetched at most once per launch.
    var onChainPayloadKinds: [String: OnChainPayloadKind] = [:]
    /// When each old-style alias sync object was last queried successfully (in memory, so every
    /// launch queries each once) - the slow lane in `shouldPollAlias`.
    var legacyAliasPolledAtMs: [String: UInt64] = [:]
    /// True after startPolling() completes its full initial sync (Phases 1-4).
    /// Prevents redundant heavy re-sync on Mac Catalyst window reopen.
    var hasCompletedInitialSync = false
    var contactsCancellable: AnyCancellable?
    /// `observeChattingBalanceForNotices`: payment notices waiting for the chatting address.
    var unsentNoticesCancellable: AnyCancellable?
    var sendingUnsentNotices = false
    /// Retries held payment notices on a timer (`scheduleUnsentNoticeRetry`).
    var unsentNoticeRetryTask: Task<Void, Never>?
    var settingsCancellable: AnyCancellable?
    var pingLatencyCancellable: AnyCancellable?
    var nodePoolSubscriptionStateCancellable: AnyCancellable?
    var nodePoolPrimaryEndpointCancellable: AnyCancellable?

    // UTXO subscription state for real-time payment notifications
    var utxoSubscriptionToken: UUID?
    /// `setupUtxoSubscription` runs now (it can overlap itself across its awaits). While one
    /// runs, the pool reaching `.subscribed` is its own doing and its handler is on the way.
    var utxoSubscriptionSetupsInFlight = 0
    /// Puts our handler back on a subscription the pool brought up by itself
    /// (`restoreUtxoHandlerIfNeeded`); one at a time.
    var utxoHandlerRestoreTask: Task<Void, Never>?
    /// When the fallback poll last read payments by themselves (`pollPaymentsWhileSweepCovers`).
    var fallbackPaymentPollAt: Date?
    var isUtxoSubscribed = false {
        didSet {
            isRpcSubscribed = isUtxoSubscribed
            if !isUtxoSubscribed {
                currentConnectedNode = nil
                currentNodeLatencyMs = nil
            }
        }
    }
    var utxoFetchInFlight = false
    var queuedUtxoNotifications: [QueuedUtxoNotification] = []
    var lastPaymentFetchTime: UInt64 = 0
    /// Payments may have been missed from this block time (ms) on: the next full sync fetches
    /// them even while the UTXO subscription is up (`requestPaymentCatchUp`). nil = nothing missed.
    /// Saved per account: the messages' cursors move on without it, so a K closed before that read would never ask again
    /// (audit 2026-12-28).
    var paymentCatchUpSince: UInt64? {
        get {
            guard let account = WalletManager.shared.currentWallet?.publicAddress else { return nil }
            return (userDefaults.object(forKey: Self.paymentCatchUpKey(account)) as? NSNumber)?.uint64Value
        }
        set {
            guard let account = WalletManager.shared.currentWallet?.publicAddress else { return }
            if let newValue {
                userDefaults.set(NSNumber(value: newValue), forKey: Self.paymentCatchUpKey(account))
            } else {
                userDefaults.removeObject(forKey: Self.paymentCatchUpKey(account))
            }
        }
    }
    static func paymentCatchUpKey(_ account: String) -> String { "kachat_payment_catch_up_since_\(account.lowercased())" }
    /// The last history the payments were read from, for the other direction, or to go on from where the server cut it short.
    var paymentHistoryRead: PaymentHistoryRead?
    var paymentCatchUpRetry: Task<Void, Never>?
    /// The next look at payments the network hasn't accepted yet, and how many there were in a row (`lookAgainForHeldPayments`).
    var heldPaymentLook: Task<Void, Never>?
    var heldPaymentLooks = 0
    /// The second look at payments after K opens (`readPaymentsOnceMoreSoon`).
    var secondPaymentLook: Task<Void, Never>?
    /// Tips whose payment is being, or was, looked for this run, as "account|txid" (`followReceivedTip`).
    var followedTips: Set<String> = []
    /// How far the inbox was read, saved once what it brought is in the store (`saveOwedCursors`).
    var inboxCursorOwed: UInt64?
    /// Read whole, up to being written: the window goes once those payments are in the store (`saveOwedCursors`).
    var paymentsCaughtUpOwed: (account: String, since: UInt64)?
    /// The earliest catch-up asked for since the last payment read began: it outlives that read.
    var paymentCatchUpAsked: UInt64?
    var paymentCatchUpInFlight = false

    // Track in-flight resolve operations to prevent duplicates from multiple UTXO notifications
    let inFlightResolveTracker = InFlightResolveTracker()

    // Track if we've ever been subscribed (to detect restarts vs initial setup)
    var hasEverBeenSubscribed = false

    // Track subscribed address count to detect when resubscription is needed
    var lastSubscribedAddressCount = 0
    var lastSubscribedAddresses: Set<String> = []
    var pendingResubscriptionTask: Task<Void, Never>?
    var subscriptionBalanceRefreshTask: Task<Void, Never>?
    var needsResubscriptionAfterSync = false
    var catchUpSyncInFlight = false
    /// The pending retry after a full sync that didn't finish (`noteFullSyncFinished`).
    var failedSyncRetryTask: Task<Void, Never>?
    var failedSyncRetryCount = 0

    // Push-channel reliability tracking (UTXO txId -> matching APNs delivery).
    var pushReliabilityState: PushReliabilityState = .disabled
    var pushConsecutiveMisses = 0
    var pendingPushObservations: [String: PendingPushObservation] = [:]
    var pushObservationTasks: [String: Task<Void, Never>] = [:]
    var pushSeenByTxId: [String: Date] = [:]
    var lastCatchUpSyncAt: Date?
    var lastPushReregisterAt: Date?
    let pushObservationGraceInterval: TimeInterval = 60
    let pushLeadMatchTolerance: TimeInterval = 30
    let pushObservationRetention: TimeInterval = 600
    let reliablePushCatchUpDebounce: TimeInterval = 600
    let pushReregisterCooldown: TimeInterval = 600

    var badgeUpdateTask: Task<Void, Never>?
    var chatListSnapshotPersistTask: Task<Void, Never>?
    var pendingLastMessageUpdates: [UUID: Date] = [:]
    var pendingLastMessageUpdateWorkItem: DispatchWorkItem?
    let lastMessageBatchDelay: TimeInterval = 2

    // Serialize all outgoing tx sends to avoid UTXO contention/orphan errors.
    var outgoingTxTail: Task<Void, Never>?
    var reservedMessageOutpoints: [String: Date] = [:]
    /// Coins a "Not confirmed" send spent ("txid:index" → until): the next send from the same
    /// coins must spend one of them too, so the two conflict and at most one can land.
    var unknownOutcomeOutpoints: [String: Date] = [:]
    /// Parts of a 1:1 long voice note whose Retry is running: a second tap while it runs does
    /// nothing, so no part goes twice or out of order.
    var retryingVoicePartIds: Set<UUID> = []
    var pendingMessageUtxos: [String: (utxo: UTXO, expiresAt: Date)] = [:]
    let pendingMessageUtxoTTL: TimeInterval = 120
    /// How long a spent coin stays out of every pick. Longer than `pendingMessageUtxoTTL`: a
    /// transaction can wait in the mempool for minutes, and offering its coin again makes the
    /// next send a rejected double spend.
    let reservedOutpointTTL: TimeInterval = 600
    var outgoingAttemptsByMessageId: [UUID: OutgoingTxAttempt] = [:]
    var outgoingAttemptByPendingTxId: [String: UUID] = [:]
    var outgoingAttemptByRealTxId: [String: UUID] = [:]
    let outgoingAttemptTTL: TimeInterval = 900
    var scheduledSendRetries = Set<String>()
    var noInputRetryCounts: [String: Int] = [:]
    /// KaPosts tips by pending id, so a retried tip is still a tip (`sendPaymentInternal`).
    var pendingTips: [String: KaPostTip] = [:]
    let spendableFundsRetryAttempts = 5
    let spendableFundsRetryBaseDelay: TimeInterval = 0.1
    var lastMessageCompactionAt: Date = .distantPast
    let messageCompactionCooldown: TimeInterval = 30
    let messageCompactionInputThreshold = 4
    let messageCompactionFeeThresholdSompi: UInt64 = 5_000
    let messageCompactionMaxInputs = 8
    let messageCompactionTargetBurstMessages = 8

    // Suppress notifications during initial sync after wallet import/create
    var suppressNotificationsUntilSynced = false

    // Maps contact address -> their aliases (for fetching their messages TO us)
    var conversationAliases: [String: Set<String>] = [:]
    // Maps contact address -> most recent incoming alias
    var conversationPrimaryAliases: [String: String] = [:]
    var conversationAliasUpdatedAt: [String: UInt64] = [:]
    // Maps contact address -> OUR aliases (for fetching our messages TO them)
    var ourAliases: [String: Set<String>] = [:]
    // Maps contact address -> most recent outgoing alias
    var ourPrimaryAliases: [String: String] = [:]
    var ourAliasUpdatedAt: [String: UInt64] = [:]
    // Deterministic alias routing state per contact
    var routingStates: [String: ConversationRoutingState] = [:]
    // Maps contact address -> conversation id from handshake
    var conversationIds: [String: String] = [:]
    // Drafts keyed by contact address
    var messageDrafts: [String: String] = [:]
    /// The account (lowercased address) whose drafts `messageDrafts` holds; nil when signed out.
    var draftsOwner: String?
    // Debounces the drafts' disk write so typing doesn't JSON-encode + write UserDefaults on the
    // main thread on every keystroke (see setDraft / flushPendingDraftSave).
    var draftSaveTask: Task<Void, Never>?
    // Pending self-stash jobs that couldn't be sent due to missing UTXOs
    var pendingSelfStash: [PendingSelfStash] = []
    /// Contacts this wallet has a `saved_handshake` note for - read back by
    /// `fetchSavedHandshakes`, or written/queued here - and whether a complete read-back has
    /// happened yet, so `ensureContactStash` never writes a note it cannot know is missing.
    /// Per wallet, loaded by `loadContactStashStateIfNeeded`.
    var contactStashKnownAddresses: Set<String> = []
    var contactStashIndexComplete = false
    var contactStashStateWallet: String?
    /// A pending self-stash send pass is running (`attemptPendingSelfStashSends`).
    var isFlushingSelfStash = false
    var cachedUtxos: [UTXO] = []
    var cachedUtxosTimestamp: Date?
    let utxoCacheInterval: TimeInterval = 20

    var rpcReconnectObserver: NSObjectProtocol?
    var conversationCountCancellable: AnyCancellable?
    /// Keeps the notification extension's Message Requests lists current.
    var chatRequestsShareCancellable: AnyCancellable?
    /// Names landing for hidden requests' senders (audit 2026-11-24 #13).
    var hiddenRequestAnnounceCancellable: AnyCancellable?

    private init() {
        NotificationCenter.default.addObserver(forName: .indexerAvailabilityChanged, object: nil, queue: .main) { [weak self] note in
            let downSinceMs = note.userInfo?["downSinceMs"] as? UInt64
            Task { @MainActor [weak self] in
                await self?.refreshInboxBlockScan()
                if let downSinceMs { await self?.catchUpAfterIndexerOutage(downSinceMs: downSinceMs) }
            }
        }
        Self.migrateSyncCursorsToNetworkScopeIfNeeded(userDefaults)
        lastPollTime = UInt64(userDefaults.integer(forKey: lastPollTimeKey))
        migrateLegacyMessagesIfNeeded()
        Task { @MainActor [weak self] in
            await self?.loadMessagesFromStoreIfNeeded(onlyIfEmpty: true)
            // One-time retroactive fix for messages stuck as "📤 Sent via another device"
            // placeholders that were actually reactions, not real messages, from before
            // `isKnownReaction`'s guards existed - see MessageStore.deleteStuckReactionPlaceholderMessages.
            // The Core Data rows are already gone; also drop them from the in-memory
            // conversations array already loaded above, so the UI doesn't keep showing them
            // until the next full reload.
            guard let self else { return }
            let deletedTxIds = await self.messageStore.deleteStuckReactionPlaceholderMessages()
            guard !deletedTxIds.isEmpty else { return }
            let deletedSet = Set(deletedTxIds)
            for index in self.conversations.indices {
                self.conversations[index].messages.removeAll { deletedSet.contains($0.txId) }
            }
        }
        // Drafts load per account on first use (ensureDraftsBelongToCurrentWallet).
        loadConversationAliases()
        loadOurAliases()
        loadConversationIds()
        loadRoutingStates()
        loadSyncObjectCursors()
        loadPendingSelfStash()
        loadDeclinedContacts()
        loadPushReliabilityState()
        loadHiddenPaymentTxIds()
        observeContacts()
        observeChattingBalanceForNotices()
        observeSettings()
        observeRpcReconnection()
        observePingLatency()
        observeNodePoolConnectionState()
        observeConversationCount()
        Task { @MainActor [weak self] in
            await self?.messageStore.applyRetentionInBackground(SettingsViewModel.loadSettings().messageRetention)
        }
    }

    /// `address`: the chat it was started in. Only that chat's composer shows it and sends it (audit 2026-12-04 H1).
    func startReplyTo(_ message: ChatMessage, in address: String) {
        replyingIn = address
        replyingTo = message
    }

    func reply(in address: String) -> ChatMessage? { replyingIn == address ? replyingTo : nil }

    /// For the message being sent: the next one is no reply, however soon it follows.
    func takeReply(in address: String) -> ChatMessage? {
        guard let reply = reply(in: address) else { return nil }
        replyingTo = nil
        return reply
    }

    func cancelReply() {
        replyingTo = nil
    }

    // MARK: - Edit

    /// As a reply: the edit stays with the chat it was started in (audit 2026-12-04 H2).
    func startEditing(_ message: ChatMessage, in address: String) {
        replyingTo = nil
        // one left unfinished in another chat: its text isn't a message to send there
        // (what was typed there before it is: back in its place, audit 2026-12-29)
        if editingMessage != nil, let other = editingIn, other != address { setDraft(TextBeforeEdit.take(in: other), for: other) }
        editingIn = address
        editingMessage = message
    }

    func editing(in address: String) -> ChatMessage? { editingIn == address ? editingMessage : nil }

    func cancelEditing() {
        editingMessage = nil
    }

    /// Observe conversation count changes to trigger resubscription when new chats are added
    private func observeConversationCount() {
        conversationCountCancellable = $conversations
            .map { $0.count }
            .removeDuplicates()
            .dropFirst()  // Skip initial value
            .sink { [weak self] _ in
                self?.checkAndResubscribeIfNeeded()
            }
        // A chat arriving, or an accept / reject / private change, can move someone in or out
        // of Message Requests - the extension decides from these lists whether to ring.
        chatRequestsShareCancellable = $conversations.map { _ in () }
            .merge(with: $chatRequestsRevision.map { _ in () })
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.shareChatRequestsWithExtension()
                self?.announceNamedHiddenRequests()
            }
        // A name landing can make a hidden request ring (Who Can Message You? = usernames).
        hiddenRequestAnnounceCancellable = KachatNamesRegistry.shared.objectWillChange
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.announceNamedHiddenRequests()
            }
    }

    /// With Who Can Message You? set to usernames, the notification extension silences a
    /// request from someone it knows no name for and files them in the App Group
    /// (`chat_hidden_request_addresses`, "wallet|address"), since it can't look names up. Once
    /// the app knows their name, the request rings here, once, as the extension would have rung it
    /// (audit 2026-11-24 #13).
    func announceNamedHiddenRequests() {
        guard WhoCanMessage.current == .usernames,
              let wallet = WalletManager.shared.currentWallet?.publicAddress.lowercased(),
              let defaults = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier) else { return }
        // Not while the first sync is catching up: the entries stay filed and ring once it's done,
        // like every other incoming notice (audit 2026-11-24 notifications).
        guard !suppressNotificationsUntilSynced else { return }
        // With notifications off the requests are still settled (dropped from the hidden list and
        // marked notified) but nothing rings, so turning them back on doesn't ring old requests.
        let settings = currentSettings
        let mayNotify = settings.notificationsEnabled && settings.shouldDeliverIncomingNotification(for: nil)
        let hiddenKey = "chat_hidden_request_addresses"
        var hidden = defaults.stringArray(forKey: hiddenKey) ?? []
        let prefix = wallet + "|"
        guard hidden.contains(where: { $0.hasPrefix(prefix) }) else { return }
        let notifiedKey = "chat_request_notified_v2"
        var notified = defaults.stringArray(forKey: notifiedKey) ?? []
        let blocked = blockedAddresses
        var changed = false
        for entry in hidden where entry.hasPrefix(prefix) {
            let address = String(entry.dropFirst(prefix.count))
            guard let conversation = conversations.first(where: { $0.contact.address.lowercased() == address }) else {
                continue  // not loaded yet: asked again on the next change
            }
            // accepted, blocked or no longer a request: nothing to announce
            guard isMessageRequest(conversation), !blocked.contains(address) else {
                hidden.removeAll { $0 == entry }
                changed = true
                continue
            }
            guard let label = KachatNamesRegistry.shared.cachedIdentity(for: address)?.label else { continue }
            hidden.removeAll { $0 == entry }
            changed = true
            guard !notified.contains(entry) else { continue }
            notified.append(entry)
            guard mayNotify else { continue }
            let content = UNMutableNotificationContent()
            content.title = AppLocalization.string("New message request")
            content.body = String(format: AppLocalization.string("%@ wants to chat with you."), KachatNameLabel.display(label))
            content.threadIdentifier = "message_requests"
            // Play sound, as the extension would have rung it (audit 2026-11-24 notifications)
            content.sound = settings.shouldPlayIncomingNotificationSound(for: nil) ? .default : nil
            UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "message-request-\(address)", content: NotificationPrivacy.inApp(content), trigger: nil
            ))
        }
        guard changed else { return }
        if notified.count > 500 { notified.removeFirst(notified.count - 500) }
        defaults.set(notified, forKey: notifiedKey)
        defaults.set(hidden, forKey: hiddenKey)
    }

    func shareChatRequestsWithExtension() {
        // every request, hidden ones too: the extension stays silent for all of them
        SharedDataManager.syncChatRequestsForExtension(
            requests: conversations.filter { isMessageRequest($0) }.map(\.contact.address),
            blocked: Array(blockedAddresses)
        )
    }

    /// Observe NodePoolService ping latency for real-time latency updates.
    /// Throttled + de-duplicated: the raw latency EWMA changes many times/second while the node
    /// pool fires RPCs during the initial sync, and each change published `currentNodeLatencyMs`
    /// (@Published) → a `ChatService.objectWillChange` recomputing every observer. The value is only
    /// shown in the connection-detail sheet, so once every 2s (latest value) is plenty and keeps
    /// this off the per-frame hot path.
    private func observePingLatency() {
        pingLatencyCancellable = NodePoolService.shared.$lastPingLatencyMs
            .throttle(for: .seconds(2), scheduler: DispatchQueue.main, latest: true)
            .removeDuplicates()
            .sink { [weak self] latencyMs in
                guard let latency = latencyMs else { return }
                self?.currentNodeLatencyMs = latency
            }
    }

    /// Observe NodePool subscription/primary endpoint as the source of truth for status UI
    private func observeNodePoolConnectionState() {
        nodePoolPrimaryEndpointCancellable = NodePoolService.shared.$primaryEndpoint
            .receive(on: DispatchQueue.main)
            .sink { [weak self] endpoint in
                self?.currentConnectedNode = endpoint?.url
            }

        nodePoolSubscriptionStateCancellable = NodePoolService.shared.$subscriptionState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                switch state {
                case .subscribed:
                    // Subscribed with no handler of ours means nothing reads utxosChanged: the
                    // pool came back by a route of its own (the stats pass, the public
                    // fallback's hand-back, Settings) after our subscribe had failed. Saying
                    // "subscribed" then stood the sweep and the fallback poll down with nobody
                    // listening (audit 2026-11-25 N1); the handler goes back first, and the setup
                    // sets the flag itself.
                    if self.utxoSubscriptionToken != nil {
                        if !self.isUtxoSubscribed {
                            self.isUtxoSubscribed = true
                        }
                    } else {
                        self.restoreUtxoHandlerIfNeeded(reason: "pool subscribed without our handler")
                    }
                case .disconnected, .failed:
                    if self.isUtxoSubscribed {
                        self.isUtxoSubscribed = false
                    }
                case .connecting, .failover:
                    break
                }
            }
    }

    /// Runs `setupUtxoSubscription` when the pool is subscribed (or says it came back) but no
    /// utxosChanged handler of ours is on it. Not while a setup is already running (its handler
    /// is on the way), not without a wallet, and not in the background in push mode, where the
    /// subscription is paused on purpose. A retry of ours still waiting out its backoff is
    /// replaced: the pool is up now, so the setup only widens the live subscription. Returns the
    /// running restore so a caller can wait for the handler before its catch-up.
    @discardableResult
    func restoreUtxoHandlerIfNeeded(reason: String) -> Task<Void, Never>? {
        if let running = utxoHandlerRestoreTask { return running }
        guard utxoSubscriptionToken == nil, utxoSubscriptionSetupsInFlight == 0,
              WalletManager.shared.currentWallet != nil else { return nil }
        if UIApplication.shared.applicationState == .background,
           settingsViewModel?.settings.notificationMode == .remotePush {
            return nil
        }
        subscriptionRetryTask?.cancel()
        subscriptionRetryTask = nil
        AppLog.log("[ChatService] Putting the utxosChanged handler back (%@)", reason)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.setupUtxoSubscription()
            // A cancel (account switch) has cleared the slot already, maybe for a newer restore.
            if !Task.isCancelled { self.utxoHandlerRestoreTask = nil }
        }
        utxoHandlerRestoreTask = task
        return task
    }

    let chatHistoryArchiveVersion = 1

    private func observeRpcReconnection() {
        // Listen for subscription restoration (fetch missed messages)
        // A quantum-safe message read before its chat's setup was: fetch that chat again now its key is known.
        NotificationCenter.default.addObserver(forName: .quantumSafeChatKeyLearned, object: nil, queue: .main) { [weak self] note in
            guard let peer = note.userInfo?["peer"] as? String, let account = note.userInfo?["account"] as? String else { return }
            let since = note.userInfo?["since"] as? UInt64
            Task { @MainActor in self?.refetchAfterQuantumSafeKey(peer: peer, account: account, waitingSince: since) }
        }
        rpcReconnectObserver = NotificationCenter.default.addObserver(
            forName: .rpcSubscriptionsRestored,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            AppLog.log("[ChatService] RPC subscriptions restored - syncing to catch any missed messages")
            Task { @MainActor in
                // The pool re-subscribed on its own after this service's own subscribe had
                // failed (it leaves that retry to the pool, audit 2026-11-25 B19): no handler of
                // ours is on it yet, so add it (a widen of the live subscription, no new connect),
                // which also stops the fallback poll. Shared with the state listener above, so
                // the two never run a setup each.
                if let restore = self?.restoreUtxoHandlerIfNeeded(reason: "subscriptions restored") {
                    await restore.value
                }
                // the dead window may have held a payment too: the UTXO notification for it
                // never came and is not replayed
                self?.requestPaymentCatchUp(lookBackMs: 15 * 60 * 1000)
                // force: this notification only fires when the utxosChanged subscription was
                // just found dead and re-armed - i.e. there WAS a window with no UTXO
                // notifications. Push reliability is scored by correlating APNs receipts
                // against UTXO-notified messages, so during that same dead window there were
                // no observations and no way to accumulate misses: a stale "reliable" state
                // cannot be trusted here. Skipping this catch-up on the push-reliable
                // debounce is exactly the dead-subscription + wrongly-reliable-push hole
                // that leaves the missed window's messages invisible until the user opens
                // the chat.
                await self?.maybeRunCatchUpSync(trigger: .rpcSubscriptionsRestored, force: true)
            }
        }
    }

    // NOTE: the wipe-and-resync now lives in
    // `wipeAndResyncIncomingMessages(contacts:progress:)` (ChatService+Fetching.swift), driven
    // by `IncomingResyncCoordinator` so it reports progress and survives view teardown.

    /// Reset chat state for new/imported wallet - clears data but keeps polling active
    /// - Parameter skipStoreClear: If true, skips calling messageStore.clearAll() (use when switching to a fresh wallet store)
    func resetForNewWallet(skipStoreClear: Bool = false) {
        paymentHistoryRead = nil
        paymentsCaughtUpOwed = nil
        paymentCatchUpAsked = nil
        paymentCatchUpRetry?.cancel()
        paymentCatchUpRetry = nil
        heldPaymentLook?.cancel()
        heldPaymentLook = nil
        heldPaymentLooks = 0
        inboxCursorOwed = nil
        // Cancel any sync work belonging to the previous wallet before we wipe in-memory state.
        // The initial 4-phase sync task and the debounced message-store writer are otherwise
        // untracked by stopPolling and would keep writing the old wallet's data after the switch.
        pollTask?.cancel()
        pollTask = nil
        activeChatPollTask?.cancel()
        activeChatPollTask = nil
        stopForegroundContactSweep()
        initialSyncTask?.cancel()
        initialSyncTask = nil
        messageSyncTask?.cancel()
        messageSyncTask = nil
        subscriptionRetryTask?.cancel()
        subscriptionRetryTask = nil
        pendingResubscriptionTask?.cancel()
        pendingResubscriptionTask = nil
        subscriptionBalanceRefreshTask?.cancel()
        subscriptionBalanceRefreshTask = nil
        let wasSuppressingSnapshotPersistence = suppressChatListSnapshotPersistence
        suppressChatListSnapshotPersistence = true
        replyingTo = nil
        editingMessage = nil
        conversations = []
        ChatFetchStates.shared.reset()
        suppressChatListSnapshotPersistence = wasSuppressingSnapshotPersistence
        lastSubscribedAddressCount = 0
        lastSubscribedAddresses = []
        needsResubscriptionAfterSync = false
        conversationAliases = [:]
        conversationPrimaryAliases = [:]
        conversationAliasUpdatedAt = [:]
        ourAliases = [:]
        ourPrimaryAliases = [:]
        ourAliasUpdatedAt = [:]
        conversationIds = [:]
        pendingSelfStash = []
        declinedContacts = []
        lastPollTime = 0
        // the last account's newest time, which a sync of it still running would save as this one's (audit 2026-12-21 M9);
        // `syncDepth` stays: that sync still ends itself
        syncMaxBlockTime = nil
        cursorsOwedAfterWrite = false
        quantumSafeReadAgain = []
        quantumSafeReadAgainFrom = [:]
        quantumSafeCaughtUpOwed = nil
        quantumSafeReadAgainLoadedFor = nil
        quantumSafeReadAgainSavedCount = 0
        quantumSafeRefiles = [:]
        quantumSafeKeyLearnedAt = [:]
        syncObjectCursors = [:]
        readCursorByAddress = [:]
        readCursorsSeededFor = nil
        conversationsHydratedFor = nil
        conversationsHydratedAt = nil
        // the last account's reply originals (audit 2026-12-10-4 L1) and ingest index (M12)
        storedOriginalMemo = [:]
        Self.resetIngestIndex()
        // A reload still waiting was the last account's: the next one must not wait on it and
        // find nothing loaded.
        messageStoreReloadTask?.cancel()
        messageStoreReloadTask = nil
        lastMessageStoreReloadAt = .distantPast
        syncObjectCursorsDirty = false
        lastPaymentFetchTime = 0
        isConfigured = false
        isUtxoSubscribed = false
        hasEverBeenSubscribed = false
        cachedUtxos = []
        cachedUtxosTimestamp = nil
        catchUpSyncInFlight = false
        pushReliabilityState = .disabled
        pushConsecutiveMisses = 0
        pendingPushObservations.removeAll()
        for task in pushObservationTasks.values {
            task.cancel()
        }
        pushObservationTasks.removeAll()
        pushSeenByTxId.removeAll()
        lastCatchUpSyncAt = nil
        lastPushReregisterAt = nil
        resolveRetryCounts = [:]
        for (_, task) in resolveRetryTasks {
            task.cancel()
        }
        resolveRetryTasks = [:]
        incomingResolutionPendingTxIds = []
        incomingResolutionWarningTxIds = []
        incomingResolutionAmountHints = [:]
        // the last account's mempool payloads and fetched transactions (B2, B6)
        mempoolPayloadByTxId = [:]
        FullTransactionCache.shared.removeAll()
        hiddenPaymentTxIdTimestamps = [:]
        // The last account's edited previews must not show in the next one's chat list (audit
        // 2026-11-25 M9); the open thread's edits go with them.
        previewEditsByTxId = [:]
        editsByTxId = [:]
        outgoingEdits = OutgoingEdits()
        fallbackPaymentPollAt = nil
        utxoHandlerRestoreTask?.cancel()
        utxoHandlerRestoreTask = nil
        // The last account's drafts go to its own key and leave memory; the next account's are
        // loaded the first time a composer asks.
        flushPendingDraftSave()
        messageDrafts = [:]
        draftsOwner = nil
        suppressNotificationsUntilSynced = true  // Suppress notifications during initial sync
        hasCompletedInitialSync = false  // Allow full re-sync for new wallet
        // a new wallet starts from scratch on both networks
        for network in NetworkType.allCases {
            userDefaults.removeObject(forKey: Self.networkScopedKey("kachat_last_poll_time", network: network))
            userDefaults.removeObject(forKey: Self.networkScopedKey("kachat_sync_object_cursors", network: network))
        }
        userDefaults.removeObject(forKey: messagesKey)
        userDefaults.removeObject(forKey: aliasesKey)
        userDefaults.removeObject(forKey: conversationPrimaryAliasesKey)
        userDefaults.removeObject(forKey: conversationAliasUpdatedAtKey)
        userDefaults.removeObject(forKey: ourAliasesKey)
        userDefaults.removeObject(forKey: ourPrimaryAliasesKey)
        userDefaults.removeObject(forKey: ourAliasUpdatedAtKey)
        userDefaults.removeObject(forKey: conversationIdsKey)
        userDefaults.removeObject(forKey: pendingSelfStashKey)
        userDefaults.removeObject(forKey: declinedContactsKey)
        userDefaults.removeObject(forKey: routingStatesKey)
        userDefaults.removeObject(forKey: deterministicMigrationDoneKey)
        userDefaults.removeObject(forKey: pushReliabilityStateKey)
        userDefaults.removeObject(forKey: pushConsecutiveMissesKey)
        userDefaults.removeObject(forKey: pushLastCatchUpSyncAtKey)
        userDefaults.removeObject(forKey: pushLastReregisterAtKey)
        userDefaults.removeObject(forKey: hiddenPaymentTxIdsKey)
        routingStates = [:]
        if !skipStoreClear {
            messageStore.clearAll()
        }
    }

    /// True while `address` is still the active wallet. An in-flight sync captures the wallet it
    /// started for and calls this immediately before applying results to the in-memory
    /// `conversations` list or persisting them; if the user has since switched/imported a different
    /// account, the sync aborts. This is the write-time backstop that guarantees one account's
    /// messages can never be stamped into another's store even if a stale sync task outlives the
    /// switch. See `WalletManager.importWallet`.
    func isActiveWallet(_ address: String) -> Bool {
        return WalletManager.shared.currentWallet?.publicAddress == address
    }

    // MARK: - Public Methods

    /// Start message sync - uses RPC notifications when available, polling as fallback
    /// Start fallback polling loop when UTXO subscription is unavailable
    /// Waits 60 seconds after each sync completes before starting next one
    /// Setup UTXO subscription for real-time payment and message notifications
    /// Task for subscription retry
    var subscriptionRetryTask: Task<Void, Never>?
    /// Consecutive failed subscription retry rounds - drives the capped exponential backoff in
    /// `scheduleSubscriptionRetry` (1s doubling to a 30s cap, mirroring GRPCStreamConnection's
    /// auto-reconnect). Reset to 0 whenever the subscription comes up.
    var subscriptionRetryAttempts = 0
    var startPollingWhenStoreReadyTask: Task<Void, Never>?
    var suppressChatListSnapshotPersistence = false

}


/// Node connection + ping latency, split out of ChatService so their frequent (~2s) updates
/// re-render only the connection-detail screen instead of every ChatService observer.
@MainActor
final class NodeConnectionInfo: ObservableObject {
    static let shared = NodeConnectionInfo()
    @Published var currentConnectedNode: String?
    @Published var currentNodeLatencyMs: Int?
    private init() {}
}
