import Foundation
import SwiftUI
import Combine
import CryptoKit
import P256K
import UIKit
import UserNotifications

/// Orchestrates KaChat's group chat feature: group lifecycle (create/add/remove member, epoch
/// rotation) and sending/receiving `gcomm` group messages.
///
/// Architecturally self-contained: owns its own block-scan discovery
/// (`NodePoolService.shared.subscribeBlockAdded(client:)`) rather than threading group state through
/// `ChatService`'s 1:1 contact/conversation machinery, so this feature can't regress existing
/// 1:1 messaging. Reuses `ChatService`'s UTXO reservation coordination
/// (`prepareMessageUtxos`/`enqueueOutgoingTxOperation`/etc.) since that's shared, correctness-
/// critical state across every service that spends the wallet's UTXOs.
///
/// Two on-chain payload types, both self-stash (sender spends their own UTXOs, output returns
/// to their own address), both discovered via the same block-scan:
///  - `kchat:1:gcomm:...` - a group message (see GroupCipher, protocol spec).
///  - `kchat:1:gctl:...` - a control message (`gctl_root`/`gctl_epoch`), ECIES-encrypted
///    (via KasiaCipher, the same crypto 1:1 contextual messages use) to one specific recipient.
///    The spec describes this as riding "the existing 1:1 encrypted COMM channel" - here that
///    means reusing the same ECIES scheme and self-stash shape, not literally routing through
///    ChatService's contact/conversation UI, so control payloads never leak into a 1:1 chat.
///
/// Deliberately no invite-link/beacon join path: every member is added directly by the admin,
/// who already knows who they are (see `addMember`/`createGroup`). A prior revision had a
/// publicly-joinable invite beacon (KaChat extension, not in the reference spec) - removed once
/// group chats route through indexers, since a way for anyone to discover and join a group's
/// *encrypted* chat is exactly the kind of thing that could be used to infer something bad is
/// happening inside it and pressure an indexer operator into censoring it.
@MainActor
final class GroupChatService: ObservableObject {
    static let shared = GroupChatService()

    @Published private(set) var groups: [GroupChat] = []
    /// Groups you were added to and haven't answered: never in `groups` until accepted.
    @Published private(set) var groupInvites: [PendingGroupInvite] = []
    /// A tapped invite notification, waiting for the Chats tab to open Message Requests.
    @Published var pendingMessageRequestsOpen = false
    /// Group id -> member address -> "invited", "joined" or "declined" (`GroupMemberStatusCodec`).
    /// A member with no entry has no invite on record: groups from before invites were answered.
    @Published private(set) var groupMemberStatuses: [String: [String: String]] = [:]
    /// Only one pass of sending answers at a time: each is a transaction.
    private var isPublishingGroupAnswers = false
    @Published var groupMessages: [String: [GroupMessage]] = [:]
    /// Mirrors `ChatService.replyingTo` - set via a message's
    /// "Reply" action, consumed (wrapped into the outgoing payload, then cleared) by
    /// `sendGroupMessage`.
    @Published var replyingTo: GroupMessage?
    /// The group message whose text the composer is editing (the user's own) - see `sendGroupEdit`.
    @Published var editingMessage: GroupMessage?
    /// This wallet's group reactions, keyed by targetTxId then further by groupId at the top
    /// level - mirrors `ChatService.reactionsByTxId`'s shape for 1:1. Loaded once per group open
    /// (see `loadGroupReactions`) and kept live afterward by `sendGroupReaction`/the
    /// incoming-reaction interception in `handleIncomingGroupMessage` updating it directly.
    @Published var reactionsByGroupId: [String: [String: [GroupStore.ReactionSnapshot]]] = [:] {
        didSet { reactionsRevision &+= 1 }
    }
    /// Moves on every change to `reactionsByGroupId`, so a chat list row's reaction preview is
    /// worked out again only then (audit 2026-11-27 C12).
    private(set) var reactionsRevision = 0
    /// The newest edit per message txId, per group - see `MessageEditCodec`.
    @Published var editsByGroupId: [String: [String: MessageEditSnapshot]] = [:]
    /// Your own edits going out, and the ones that failed (`failedEditText`).
    @Published private(set) var outgoingEdits = OutgoingEdits()

    /// The text of this message's failed edit, when there is one to retry.
    func failedEditText(_ targetTxId: String) -> String? { outgoingEdits.failed[targetTxId] }

    /// Set when a group-chat push notification is tapped before `ChatListView` exists yet
    /// (cold start) - consumed and cleared by `ChatListView.checkPendingGroupNavigation()`.
    @Published var pendingGroupNavigation: String?

    /// Set when a group notification that names no group is tapped - the undecryptable-push
    /// fallback (thread id "group", see `NotificationService.deliverGroupFallback`). There's no
    /// room to open, so the chat list is the destination; consumed by `ChatListView`.
    @Published var pendingGroupListNavigation = false

    /// The group currently on-screen, if any - mirrors `ChatService.activeConversationAddress`.
    /// Checked when a new incoming message arrives so it doesn't bump the unread badge for a
    /// group the user is already actively reading (see `handleIncomingGroupMessage`).
    @Published var activeGroupId: String?
    /// The group screen that opened it: only that one closing closes it, as in 1:1.
    private var activeGroupViewer: UUID?

    private let store = GroupStore.shared
    private let keychain = KeychainService.shared

    private var blockNotificationHandlerId: UUID?
    private var isScanningActive = false
    /// Whether group traffic is arriving live right now - from the indexer poll, or from the
    /// block stream where the indexer has no `since` reads. The catch-up ride-along on the
    /// foreground sweep runs less often while this is true.
    var isLiveDeliveryActive: Bool { isScanningActive || (livePollTask != nil && indexerLiveDeliveryAvailable) }

    // MARK: - Live delivery from the indexer

    /// The foreground poll behind `startLivePolling`: the open group every few seconds, every
    /// group plus control every half minute. While the indexer answers, the block stream is
    /// not registered for groups at all (`updateScanningStateIfNeeded`) - the stream was tens
    /// of megabytes an hour and the largest battery cost in the app, for a few seconds'
    /// immediacy that a poll against the indexer gives up nothing anyone notices.
    private var livePollTask: Task<Void, Never>?
    /// The indexer answered a `since` read this session. Flips the block-stream gate.
    private var indexerLiveDeliveryAvailable = false {
        didSet { if oldValue != indexerLiveDeliveryAvailable { updateScanningStateIfNeeded() } }
    }
    /// The indexer stopped answering: the node's block stream carries groups until it's back,
    /// on an expensive connection too, since nothing else can.
    private var indexerIsDown = false {
        didSet { if oldValue != indexerIsDown { updateScanningStateIfNeeded() } }
    }
    /// Two cursors: the open group's fast poll must not move the one the all-groups pass
    /// reads from, or messages in other groups between the two would be skipped.
    private var openGroupSinceBlockTime: UInt64 = 0
    private var allGroupsSinceBlockTime: UInt64 = 0
    private static let livePollOpenGroupSeconds: Double = 5
    /// A pass starts a little before its cursor: the indexer's clock and a reorg both move.
    private static let livePollRewindMs: UInt64 = 10_000
    private static let livePollStartLookbackMs: UInt64 = 2 * 60 * 1000
    /// Member lanes per `since` read: the indexer takes at most this many ids in one request.
    private static let liveIdsPerRead = 256

    func startLivePolling() {
        guard livePollTask == nil, hasActiveWallet else { return }
        livePollTask = Task { @MainActor [weak self] in
            var lastFullPass = Date.distantPast
            var lastFullBeat: Int?
            while !Task.isCancelled {
                guard let self else { return }
                let expensive = NetworkEpochMonitor.shared.isExpensivePath
                if UIApplication.shared.applicationState == .active, !self.groups.isEmpty {
                    // Every group once per shared beat, with a group open too (audit 2026-11-27
                    // B5: it ran on a 30-60 s clock of its own then). With push covering every
                    // group, every 5 minutes as a safety net (B4): a group push runs the catch-up
                    // at once (`PushNotificationManager`, "Group push -> catch-up sync").
                    let beat = Self.currentLivePollBeat()
                    let full = beat != lastFullBeat
                        && (!self.pushCoversGroupTraffic
                            || Date().timeIntervalSince(lastFullPass) >= Self.livePollPushSafetyNetSeconds - 5)
                    if full {
                        // The beat is spent either way (a failing pass mustn't run again every
                        // 5 s with a group open), but the 5-minute safety-net turn only once the
                        // pass completed (audit 2026-11-29): a failed read, a skipped indexer
                        // or no keys yet tries again on the next beat, not 5 minutes later.
                        lastFullBeat = beat
                        // Messages this pass finds itself are checked against the push ledger
                        // when push should have announced them (`PushKindReliability.groups`).
                        self.judgingGroupPushes = self.pushWatchesEveryGroup
                        let completed = await self.pollIndexerForLiveGroupTraffic(groups: self.groups, includeControl: true, cursor: \.allGroupsSinceBlockTime)
                        self.judgingGroupPushes = false
                        if completed {
                            lastFullPass = Date()
                            self.lastCompletedLivePassAt = lastFullPass
                        }
                    } else if let open = self.activeGroupId, let group = self.groups.first(where: { $0.id == open }) {
                        // Control too: a rekey or a new member's lane has to be in before the messages that
                        // follow it (audit 2026-12-10-2 R1).
                        _ = await self.pollIndexerForLiveGroupTraffic(groups: [group], includeControl: true, cursor: \.openGroupSinceBlockTime)
                    }
                    if Task.isCancelled { return }
                }
                if self.activeGroupId == nil {
                    // No group open: nothing to do until the next full pass, which runs on the
                    // shared foreground beat (audit 2026-11-25 B4, B16; it used to tick every 5 s
                    // for nothing). Opening a group wakes the sleep (`wakeLivePoll`); that wake
                    // is still in the same beat, so it brings the open group's fast poll, not a
                    // pass over every group (audit 2026-11-25 M7).
                    let beat = Task { @MainActor in await ForegroundBeat.sleepUntilNextBeat(offset: Self.livePollBeatOffset) }
                    self.livePollSleepTask = beat
                    await beat.value
                    self.livePollSleepTask = nil
                } else {
                    // The open group's own cadence, cut short at the beat so the full pass
                    // lands on it.
                    let openEvery = Self.livePollOpenGroupSeconds * (expensive ? 3 : 1)
                    let toBeat = ForegroundBeat.delayToNextBeat(interval: ForegroundBeat.interval, offset: Self.livePollBeatOffset, now: Date())
                    try? await Task.sleep(nanoseconds: UInt64(min(openEvery, toBeat) * 1_000_000_000))
                }
            }
        }
    }

    /// When the all-groups live pass last read everything it asked for.
    private(set) var lastCompletedLivePassAt: Date?

    /// Whether the 1:1 sweep's group catch-up has anything to add now (audit 2026-12-10 M9): not while the live pass
    /// completed within `interval`, nor, with push covering every group, within the live pass's 5-minute safety net of
    /// the last catch-up.
    func sweepGroupCatchUpIsDue(lastCatchUpAt: Date?, interval: TimeInterval) -> Bool {
        if let at = lastCompletedLivePassAt, Date().timeIntervalSince(at) < interval { return false }
        if pushCoversGroupTraffic, let last = lastCatchUpAt,
           Date().timeIntervalSince(last) < Self.livePollPushSafetyNetSeconds - 5 { return false }
        return true
    }

    /// Where the group pass sits inside the shared beat.
    private static let livePollBeatOffset: TimeInterval = 3
    /// With push covering every group, how often the full pass runs anyway.
    private static let livePollPushSafetyNetSeconds: TimeInterval = 5 * 60

    /// Which shared beat it is now (a little slack, so a wake right at the beat counts as it).
    private static func currentLivePollBeat() -> Int {
        let t = Date().timeIntervalSince1970 - livePollBeatOffset + 0.5
        return Int(floor(t / ForegroundBeat.interval))
    }

    /// Push is registered, has proven itself (`PushReliabilityState`), and watches every group:
    /// a silenced group or a quiet member gets no push (`collectWatchedGroupIds`), so then the
    /// pass keeps every beat.
    /// Group pushes have to have proven themselves too (audit 2026-11-29,
    /// `PushKindReliability.groups`): the 1:1 state alone slowed groups whose pushes never came.
    private var pushCoversGroupTraffic: Bool {
        let chat = ChatService.shared
        guard chat.pushReliabilityState == .reliable, PushKindReliability.groups.isReliable else { return false }
        return pushWatchesEveryGroup
    }

    /// Push is registered and every group's messages are pushed (no silenced group, no quiet
    /// member): a message the pass finds then should have had a push.
    private var pushWatchesEveryGroup: Bool {
        guard ChatService.shared.isPushChannelOperational() else { return false }
        return groups.allSatisfy { !silentNotifications(for: $0.id) && quietMemberAddresses(for: $0.id).isEmpty }
    }

    /// True while the all-groups pass runs with push watching every group.
    private var judgingGroupPushes = false

    func stopLivePolling() {
        livePollSleepTask?.cancel()
        livePollSleepTask = nil
        livePollTask?.cancel()
        livePollTask = nil
        // A stopped pass covers nothing from here on (audit 2026-12-10-2 R1).
        lastCompletedLivePassAt = nil
    }

    /// The beat sleep of a loop with no group open, so opening one can end it at once.
    private var livePollSleepTask: Task<Void, Never>?

    /// A group opened: the open group's fast poll starts now rather than at the next beat.
    private func wakeLivePoll() {
        livePollSleepTask?.cancel()
    }

    /// One pass: control since the cursor when asked, then the given groups' messages since it.
    /// Rows go through the same ingest as the catch-up sync and the block scan, which dedupe
    /// by txId, so the deliberate overlap between passes is harmless.
    /// True once the pass read everything it asked for and had to reject nothing for a missing
    /// root or roster entry.
    @discardableResult
    private func pollIndexerForLiveGroupTraffic(
        groups: [GroupChat],
        includeControl: Bool,
        cursor: ReferenceWritableKeyPath<GroupChatService, UInt64>
    ) async -> Bool {
        guard let wallet = WalletManager.shared.currentWallet else { return false }
        if await KasiaAPIClient.shared.shouldSkipIndexer() { return false }
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        if self[keyPath: cursor] == 0 { self[keyPath: cursor] = nowMs - Self.livePollStartLookbackMs }
        let since = self[keyPath: cursor] > Self.livePollRewindMs ? self[keyPath: cursor] - Self.livePollRewindMs : 0
        let startCursor = self[keyPath: cursor]
        let groupIds = Set(groups.map(\.id))
        var oldestRejected: Int64?

        do {
            // Control first (audit 2026-12-10-2 R1): a rekey's root and a new member have to be in
            // before the messages that follow them, or those are rejected for "no root" and a new
            // member's lane isn't read at all. Control rows are read from the same `since` every
            // pass and dedupe on ingest, so they never move the cursor.
            // Paged as the messages are (audit 2026-12-17-2): a full page means more may be waiting
            // past it. Still full after the last page, the pass doesn't count as complete, so the
            // sweep's catch-up reads the rest.
            var controlIncomplete = false
            if includeControl {
                let senders = Array(Set(groups.map(\.adminAddress).filter { !$0.isEmpty }))
                if !senders.isEmpty {
                    var controlPage = since
                    for pageIndex in 0..<10 {
                        guard let response = try await KasiaAPIClient.shared.getGroupControlSince(senders: senders, recipient: wallet.publicAddress, sinceBlockTime: controlPage, limit: 200) else { break }
                        guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress, !Task.isCancelled else { return false }
                        for msg in response.controls {
                            guard let payloadString = Self.reconstructPayloadString(prefix: Self.gctlPrefix, messagePayloadHex: msg.messagePayload) else { continue }
                            handleIncomingControlMessage(payloadString, senderAddress: msg.sender, blockTime: msg.blockTime)
                        }
                        guard response.controls.count >= 200 else { break }
                        let latest = response.latestBlockTime ?? response.controls.map(\.blockTime).max() ?? controlPage
                        guard latest > controlPage, pageIndex < 9 else {
                            controlIncomplete = true
                            break
                        }
                        controlPage = latest
                    }
                }
                guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { return false }
            }

            // The lanes come from the groups as they are now, after control (a member just added).
            var blindedIds: [String] = []
            for group in self.groups where groupIds.contains(group.id) {
                guard let bag = try? keychain.loadGroupBag(groupId: group.id),
                      let blindingKey = Data(hexString: bag.blindingKey) else { continue }
                for member in group.members {
                    guard let memberPubKey = Data(hexString: member.xOnlyPubKeyHex) else { continue }
                    blindedIds.append(GroupCipher.deriveBlindedGroupId(blindingKey: blindingKey, memberXOnlyPubKey: memberPubKey).hexString)
                }
            }
            guard !blindedIds.isEmpty else { return false }

            // Messages, in chunks of 256 member lanes (the indexer's cap per read) and paged
            // within each chunk: a full page means more may be waiting past it. Every chunk is
            // read each pass and the cursor moves only as far as the chunk that got least far,
            // so lanes past the first 256 aren't skipped while the cursor advances
            // (audit 2026-11-24 #14).
            var reached: UInt64?
            // A chunk read to its end holds nothing back: an empty one (no messages, no `latestBlockTime`) kept the
            // whole cursor at its start (audit 2026-12-20, Battery 5). Only a chunk left mid-page limits it.
            var newestOfAll: UInt64?
            var chunkStart = 0
            while chunkStart < blindedIds.count {
                let chunk = Array(blindedIds[chunkStart..<min(chunkStart + Self.liveIdsPerRead, blindedIds.count)])
                chunkStart += Self.liveIdsPerRead
                var chunkNewest = startCursor
                var page = since
                var chunkComplete = false
                for _ in 0..<10 {
                    guard let response = try await KasiaAPIClient.shared.getGroupMessagesSince(blindedGroupIds: chunk, sinceBlockTime: page, limit: 200) else {
                        indexerLiveDeliveryAvailable = false
                        stopLivePolling()
                        return false
                    }
                    // The account may have changed during the read (audit 2026-12-17-2).
                    guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress, !Task.isCancelled else { return false }
                    if !indexerLiveDeliveryAvailable {
                        AppLog.log("%@", "[GroupChatService] Indexer serves group 'since' reads; live delivery moves off the block stream")
                        indexerLiveDeliveryAvailable = true
                    }
                    // one store save for the page (audit 2026-12-10 M7); rows rejected for a
                    // missing root or roster entry are noted while it runs (R1)
                    liveRejectionOldest = nil
                    collectingLiveRejections = true
                    store.performBatch {
                        for msg in response.messages {
                            guard let payloadString = Self.reconstructPayloadString(prefix: Self.gcommPrefix, messagePayloadHex: msg.messagePayload),
                                  let parsed = GroupCipher.parseGroupMessagePayload(payloadString) else { continue }
                            handleIncomingGroupMessage(parsed, txId: msg.txId, blockTime: Int64(clamping: msg.blockTime))
                            chunkNewest = max(chunkNewest, msg.blockTime)
                        }
                    }
                    collectingLiveRejections = false
                    if let rejected = liveRejectionOldest {
                        oldestRejected = min(oldestRejected ?? rejected, rejected)
                    }
                    liveRejectionOldest = nil
                    let latest = response.latestBlockTime ?? response.messages.map(\.blockTime).max() ?? page
                    chunkNewest = max(chunkNewest, latest)
                    guard response.messages.count >= 200 else { chunkComplete = true; break }
                    guard latest > page else { break }
                    page = latest
                }
                newestOfAll = max(newestOfAll ?? chunkNewest, chunkNewest)
                if !chunkComplete { reached = min(reached ?? chunkNewest, chunkNewest) }
            }
            var next = max(startCursor, reached ?? newestOfAll ?? startCursor)
            if let rejected = oldestRejected {
                // Held just below the oldest rejected row, so the next pass reads it again once its
                // root or roster has come (audit 2026-12-10-2 R1). Never further back than
                // `liveRejectionHoldMs`, and only during a row's 2-minute grace
                // (`noteLiveRejection`): after that the row is let go, stops holding the cursor and
                // the pass counts as complete again (audit 2026-12-10-3 R1, comment 2026-12-10-5 L7).
                let held = UInt64(max(0, rejected - 1))
                let floor = nowMs > Self.liveRejectionHoldMs ? nowMs - Self.liveRejectionHoldMs : 0
                next = max(min(next, held), min(floor, next))
                AppLog.log("[GroupChatService] Live pass held its cursor for rows it couldn't read yet")
            }
            self[keyPath: cursor] = next
            return oldestRejected == nil && !controlIncomplete
        } catch {
            collectingLiveRejections = false
            liveRejectionOldest = nil
            // The next tick tries again; the cursor stays where it was.
            AppLog.log("[GroupChatService] Live indexer poll failed: %@", error.localizedDescription)
            return false
        }
    }

    /// Set only around a live pass's synchronous ingest (audit 2026-12-10-2 R1): the oldest row
    /// it rejected for a missing epoch root or a sender not (yet) in the roster.
    private var collectingLiveRejections = false
    private var liveRejectionOldest: Int64?
    /// How far back a live pass may hold its cursor for rows it couldn't read yet.
    private static let liveRejectionHoldMs: UInt64 = 10 * 60 * 1000

    /// When each rejected row was first seen (audit 2026-12-10-3 R1): a removed member's group
    /// rejects every new message forever, so a row holds the cursor only for its first couple of
    /// minutes, then is let go. Bounded to the newest 500.
    private var liveRejectionFirstSeen: [String: Date] = [:]
    private static let liveRejectionGrace: TimeInterval = 2 * 60
    /// Rows whose rejection was already logged, so a row rejected every pass logs once (R1).
    private var loggedRejectionTxIds: Set<String> = []

    /// True the first time a row's rejection is seen; later passes stay quiet (audit 2026-12-10-3 R1).
    private func firstRejectionLog(_ txId: String) -> Bool {
        if loggedRejectionTxIds.contains(txId) { return false }
        if loggedRejectionTxIds.count >= 2_000 { loggedRejectionTxIds.removeAll(keepingCapacity: true) }
        loggedRejectionTxIds.insert(txId)
        return true
    }

    private func noteLiveRejection(blockTime: Int64, txId: String) {
        guard collectingLiveRejections else { return }
        let now = Date()
        let firstSeen: Date
        if let seen = liveRejectionFirstSeen[txId] {
            firstSeen = seen
        } else {
            if liveRejectionFirstSeen.count >= 500,
               let oldest = liveRejectionFirstSeen.min(by: { $0.value < $1.value })?.key {
                liveRejectionFirstSeen.removeValue(forKey: oldest)
            }
            liveRejectionFirstSeen[txId] = now
            firstSeen = now
        }
        // Past its grace the row no longer holds the cursor or the pass (R1).
        guard now.timeIntervalSince(firstSeen) < Self.liveRejectionGrace else { return }
        liveRejectionOldest = min(liveRejectionOldest ?? blockTime, blockTime)
    }

    /// Read from the (nonisolated) block-notification callback as a cheap pre-parse gate; written
    /// only alongside isScanningActive on the main actor. Benign bool race by design.
    private nonisolated(unsafe) var isScanningActiveMirror = false
    private var hasActiveWallet = false
    private var cancellables = Set<AnyCancellable>()

    /// Per-sync-object opaque catch-up cursors (`gcomm|groupId|blindedId`, `gctl|adminAddress`,
    /// `gctl-recipient|walletAddress`) - lossless, unlike a plain `block_time` (which can collide
    /// across items sharing a timestamp), so unlike ChatService's UInt64 cursor store this is kept
    /// separately here rather than reused. See docs/GROUP_CHAT_API.md.
    private var groupCatchUpCursors: [String: String] = [:]
    private let groupCatchUpCursorsKey = "kachat_group_catchup_cursors"

    /// Sync keys whose whole history has been walked once from the beginning.
    ///
    /// A cursor only ever moves FORWARD, and until catch-up learned to page it advanced past a
    /// whole 50-row page per sync - so on a device that synced while a group already had history,
    /// everything before the cursor was skipped and could never be fetched again. Paging alone
    /// does not repair that: it walks forward from wherever the cursor already landed. This makes
    /// the first run per sync key start from nothing instead, which the store's txId dedupe makes
    /// free to repeat.
    private var groupDeepBackfilled: Set<String> = []
    private let groupDeepBackfilledKey = "kachat_group_deep_backfilled"
    private let groupImportReadSeededKey = "kachat_group_import_read_seeded"

    /// Per-group "last opened" timestamp, for the Chats tab unread badge - one timestamp
    /// per group rather than a per-message read flag (would need a Core Data migration; see
    /// plan doc), persisted the same way as `groupCatchUpCursors`.
    @Published private(set) var groupLastReadAt: [String: Date] = [:]
    private let groupLastReadAtKey = "kachat_group_last_read_at"
    /// Per group, messages that arrived after it was read but carry a block time at or before the
    /// read marker (audit 2026-12-01-3 C2, as rooms' `lateUnreadByChannel`): unread is "newer than
    /// the marker", so a message the indexer or a member's history served late was never counted.
    /// Cleared by reading the group. Per wallet.
    private var groupLateUnread: [String: Set<String>] = [:]
    private let groupLateUnreadKey = "kachat_group_late_unread"
    /// How far before the marker a newly arrived message still counts as late rather than
    /// history paged in.
    private static let lateUnreadWindow: TimeInterval = 10 * 60
    private static let lateUnreadCapPerGroup = 200

    /// Per-group set of hidden member addresses (their messages are filtered out of the thread,
    /// the same idea as hiding a sender, but scoped per-group rather than
    /// globally - a member hidden in one group shouldn't affect how they show up in another),
    /// persisted the same way as `groupCatchUpCursors`/`groupLastReadAt`.
    @Published private(set) var groupHiddenMembers: [String: Set<String>] = [:]
    private let groupHiddenMembersKey = "kachat_group_hidden_members"

    /// Per-group set of muted member addresses - unlike hiding, their messages still show up in
    /// the thread, they just stop generating notifications (enforced by excluding their blinded
    /// group id from push registration - see `PushNotificationManager.collectWatchedGroupIds`).
    @Published private(set) var groupMutedMembers: [String: Set<String>] = [:]
    private let groupMutedMembersKey = "kachat_group_muted_members"
    private let groupMemberStatusesKey = "kachat_group_member_statuses"
    /// Group id -> people the admin took out of it (`recordFormerMembers`).
    private var groupFormerMembers: [String: [FormerGroupMember]] = [:]
    private let groupFormerMembersKey = "kachat_group_former_members"
    private static let maxFormerMembersPerGroup = 64
    /// A removal's lane is read for this long after this device learned of it: long enough for
    /// the catch-up that found the removal to have read that lane past it.
    private static let formerMemberLaneMs: UInt64 = 30 * 24 * 60 * 60 * 1000
    /// Admin only. Group id -> members still owed a signed root (`resendSignedRootsToLegacyGroups`).
    private var groupSignedRootOutbox: [String: [String]] = [:]
    private let groupSignedRootOutboxKey = "kachat_group_signed_root_outbox"
    private var isResendingSignedRoots = false
    private let groupInviteAnswersKey = "kachat_group_invite_answers"

    /// Groups where "Only notify if I am mentioned" is on - enforced in the Notification Service
    /// Extension (`NotificationService.handleGroupPush`), which decrypts the payload anyway to
    /// show its banner, so it can cheaply check for an `@{myAddress}` mention before deciding
    /// whether to actually present it. Synced to the shared App Group container so that
    /// extension (a separate process) can read it - see `SharedDataManager.syncGroupsForExtension`.
    @Published private(set) var groupMentionsOnlyNotifications: Set<String> = []
    private let groupMentionsOnlyNotificationsKey = "kachat_group_mentions_only"

    /// Groups muted outright - no banner, ever, mentioned or not. Sits ABOVE the mentions-only
    /// rule: silent wins, and the extension checks it before anything else, including before the
    /// undecryptable-push fallback that used to notify unconditionally.
    @Published private(set) var groupSilentNotifications: Set<String> = []
    private let groupSilentNotificationsKey = "kachat_group_silent"

    // Admin-set group photos (groupId -> hex of a compressed JPEG), distributed via gctl_photo and
    // persisted per wallet in UserDefaults (avoids a Core Data migration; photos aren't secret).
    @Published private(set) var groupPhotos: [String: String] = [:]
    /// 300 KB of photo as hex.
    private static let maxStoredGroupPhotoHexChars = 600_000
    private var groupPhotosDefaultsKey: String? {
        guard let addr = WalletManager.shared.currentWallet?.publicAddress else { return nil }
        return "kachat_group_photos_\(addr)"
    }
    private func loadGroupPhotos() {
        guard let key = groupPhotosDefaultsKey, let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else { groupPhotos = [:]; return }
        groupPhotos = decoded
    }
    private func persistGroupPhotos() {
        guard let key = groupPhotosDefaultsKey else { return }
        if let data = try? JSONEncoder().encode(groupPhotos) { UserDefaults.standard.set(data, forKey: key) }
    }
    /// Local-only photo update (also used when a gctl_photo arrives). hex == nil clears it.
    func setLocalGroupPhoto(_ groupId: String, hex: String?) {
        // Kept as hex in UserDefaults (4 MB for the app): a photo over 300 KB isn't stored
        // (audit 2026-12-17-2). On-chain group photos are far smaller.
        if let hex, hex.utf8.count > Self.maxStoredGroupPhotoHexChars {
            AppLog.log("[GroupChatService] Group photo of %d bytes not stored: over the 300 KB cap", hex.utf8.count / 2)
            return
        }
        if let hex, !hex.isEmpty { groupPhotos[groupId] = hex } else { groupPhotos.removeValue(forKey: groupId) }
        persistGroupPhotos()
    }

    // Block time of the last gctl_photo we applied per group. The by-sender catch-up returns one
    // control per member (M+ copies per action) and a cursor reset (e.g. after reimport) re-scans
    // ALL history — without this guard each historical photo transition re-applied and re-emitted a
    // "changed/removed the group photo" line, flooding the thread. Persisted per wallet.
    private var groupPhotoUpdatedAt: [String: UInt64] = [:]
    private var groupPhotoUpdatedAtKey: String? {
        guard let addr = WalletManager.shared.currentWallet?.publicAddress else { return nil }
        return "kachat_group_photo_bt_\(addr)"
    }
    private func loadGroupPhotoUpdatedAt() {
        guard let key = groupPhotoUpdatedAtKey, let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: UInt64].self, from: data) else { groupPhotoUpdatedAt = [:]; return }
        groupPhotoUpdatedAt = decoded
    }
    private func persistGroupPhotoUpdatedAt() {
        guard let key = groupPhotoUpdatedAtKey else { return }
        if let data = try? JSONEncoder().encode(groupPhotoUpdatedAt) { UserDefaults.standard.set(data, forKey: key) }
    }

    /// Estimated total on-chain fee (KAS string) for a group action that sends `controlTx` small
    /// control messages and `photoTx` (larger) gctl_photo messages. Pure mass computation (no
    /// network), returning the policy fee this device actually pays. nil on failure.
    /// In a quantum-safe group (or a new one that will be, `newGroupIsQuantumSafe`: one of `controlTx` is the admin's own
    /// copy) every member's copy is a box, about 1,160 bytes more, twice that in hex (`quantumSafeBoxHexBytes`).
    func estimateGroupActionFeeKas(groupId: String, controlTx: Int, photoTx: Int, newGroupIsQuantumSafe: Bool = false) -> String? {
        guard let addr = WalletManager.shared.currentWallet?.publicAddress,
              let scriptPubKey = KaspaAddress.scriptPublicKey(from: addr) else { return nil }
        let boxed = groupId.isEmpty ? newGroupIsQuantumSafe : isQuantumSafe(groupId)
        var totalSompi: UInt64 = 0
        if controlTx > 0 {
            let per = KasiaTransactionBuilder.estimateGroupPayloadFee(payload: Data(count: 1600), inputCount: 1, senderScriptPubKey: scriptPubKey)
            let boxes = boxed ? (groupId.isEmpty ? max(0, controlTx - 1) : controlTx) : 0
            totalSompi += per * UInt64(controlTx - boxes)
            if boxes > 0 {
                let perBox = KasiaTransactionBuilder.estimateGroupPayloadFee(payload: Data(count: 1600 + Self.quantumSafeBoxHexBytes), inputCount: 1,
                                                                             senderScriptPubKey: scriptPubKey)
                totalSompi += perBox * UInt64(boxes)
            }
        }
        if photoTx > 0 {
            let photoBytes = 2 * ((groupPhotos[groupId]?.count ?? 0) + 300) + (boxed ? Self.quantumSafeBoxHexBytes : 0)   // gctl_photo wire ≈
            let per = KasiaTransactionBuilder.estimateGroupPayloadFee(payload: Data(count: photoBytes), inputCount: 1, senderScriptPubKey: scriptPubKey)
            totalSompi += per * UInt64(photoTx)
        }
        return String(format: "%.6f", Double(totalSompi) / 100_000_000.0)
    }

    /// Estimated total fee (KAS string) for sending a NEW group photo of `hexLength` hex chars to
    /// `txCount` members — used to confirm a photo change before the photo is stored.
    func estimateGroupPhotoFeeKas(hexLength: Int, txCount: Int, groupId: String? = nil) -> String? {
        guard txCount > 0, let addr = WalletManager.shared.currentWallet?.publicAddress,
              let scriptPubKey = KaspaAddress.scriptPublicKey(from: addr) else { return nil }
        let boxed = groupId.map(isQuantumSafe) ?? false
        let per = KasiaTransactionBuilder.estimateGroupPayloadFee(payload: Data(count: 2 * (hexLength + 300) + (boxed ? Self.quantumSafeBoxHexBytes : 0)),
                                                                  inputCount: 1, senderScriptPubKey: scriptPubKey)
        return String(format: "%.6f", Double(per * UInt64(txCount)) / 100_000_000.0)
    }

    /// What a box adds to a control message's hex: header and kid (8), X-Wing's ciphertext (1,120), nonce and tag (28).
    private static let quantumSafeBoxHexBytes = 2 * (8 + 1_120 + 28)

    /// Whether a group made now with these members would be quantum-safe: sending on and every member's key already known
    /// here (the creation reads any it doesn't know; an estimate never waits for that).
    func newGroupWouldBeQuantumSafe(members: [String]) -> Bool {
        QuantumSafe.sends && !members.isEmpty && members.allSatisfy { QuantumSafeKeyDirectory.shared.pinned($0) != nil }
    }

    // nonisolated: pure constants/helpers with no actor state, referenced from the off-main
    // block-scan extractor (extractBlockScanHits).
    // `kchat:` migration: write the new root, still read the legacy `ciph_msg:` root (tail identical).
    private nonisolated static let gcommPrefix = "kchat:1:gcomm:"        // write
    private nonisolated static let gctlPrefix = "kchat:1:gctl:"          // write
    private nonisolated static let legacyGcommPrefix = "ciph_msg:1:gcomm:" // read-only
    private nonisolated static let legacyGctlPrefix = "ciph_msg:1:gctl:"   // read-only
    private nonisolated static let gcommPrefixHex = hexPrefix(gcommPrefix)
    private nonisolated static let gctlPrefixHex = hexPrefix(gctlPrefix)
    private nonisolated static let legacyGcommPrefixHex = hexPrefix(legacyGcommPrefix)
    private nonisolated static let legacyGctlPrefixHex = hexPrefix(legacyGctlPrefix)

    private nonisolated static func hexPrefix(_ string: String) -> String {
        string.utf8.map { String(format: "%02x", $0) }.joined()
    }

    /// Wallet the currently in-memory `groupLastReadAt`/`groupHiddenMembers`/`groupMutedMembers`/
    /// `groupMentionsOnlyNotifications`/`groupCatchUpCursors` belong to. Every UserDefaults key
    /// for those five is suffixed with this address (see `scopedDefaultsKey`) so switching between
    /// multiple accounts on the same device can't let one account's read/mute/hide state leak
    /// into, or get overwritten by, another's - previously all five shared one un-scoped global
    /// key, which is how logging out, creating a second account, then logging back into the first
    /// could reset every group back to "unread."
    private var currentWalletAddress: String?
    /// Bumped on every account change (audit 2026-12-01-3 C6, as PublicChatService's): a catch-up
    /// page that comes back after a switch is the old account's, so it's dropped, never ingested
    /// or used to advance the new account's cursors.
    private var walletGeneration = 0
    /// A send older than this has no task left: it died with the last run.
    private let runStartedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
    /// The accounts `settlePendingSendsFromBeforeThisRun` has been through in this run.
    private var leftoverPendingSendsCheckedWallets: Set<String> = []
    /// See `prepareToRestoreMissingGroupKeys`.
    private var groupKeyRestoreAttempts: Set<String> = []

    /// nil (falling back to the base, un-scoped key) when there's no active wallet - matches every
    /// other per-wallet store in this codebase reading nothing until a wallet is set.
    private func scopedDefaultsKey(_ base: String) -> String? {
        guard let currentWalletAddress else { return nil }
        return "\(base)_\(currentWalletAddress)"
    }

    private init() {
        // Re-evaluate scanning as the node pool warms up - see updateScanningStateIfNeeded's
        // gating on activeNodeCount for why this needs to be reactive, not just re-checked at
        // wallet-load time (activeNodeCount is almost always still 0 right then, at cold start).
        NodePoolService.shared.$activeNodeCount
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateScanningStateIfNeeded()
            }
            .store(in: &cancellables)
        // The indexer going down moves live delivery to the block stream, and back when it recovers.
        NotificationCenter.default.publisher(for: .indexerAvailabilityChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, let down = note.userInfo?["down"] as? Bool else { return }
                if down { self.indexerLiveDeliveryAvailable = false }
                self.indexerIsDown = down
            }
            .store(in: &cancellables)
        // Block streaming is disabled on expensive (cellular/metered) paths - re-evaluate when
        // the path flips either way so WiFi->cellular stops the stream and cellular->WiFi
        // restores it. See updateScanningStateIfNeeded.
        NetworkEpochMonitor.shared.expensivePathPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateScanningStateIfNeeded()
            }
            .store(in: &cancellables)
        loadGroupCatchUpCursors()
        loadGroupLastReadAt()
        loadGroupHiddenMembers()
        loadGroupMutedMembers()
        loadGroupMentionsOnlyNotifications()
    }

    private func loadGroupCatchUpCursors() {
        groupCatchUpCursors = loadScoped(groupCatchUpCursorsKey) ?? [:]
        groupDeepBackfilled = Set((loadScoped(groupDeepBackfilledKey) ?? []) as [String])
        groupsAwaitingNewerRoot = loadScoped(groupAwaitingRootKey) ?? [:]
        groupsAwaitingLaterRoot = loadScoped(groupAwaitingLaterRootKey) ?? [:]
        groupEpochsBeforeCatchUp = loadScoped(groupEpochsBeforeCatchUpKey) ?? [:]
    }

    private func saveGroupCatchUpCursors() {
        saveScoped(groupCatchUpCursorsKey, groupCatchUpCursors)
    }

    /// Marked only once a run reaches the true end, so an interrupted backfill retries from the
    /// beginning rather than leaving a hole behind.
    private func markDeepBackfilled(_ syncKey: String) {
        guard !groupDeepBackfilled.contains(syncKey) else { return }
        groupDeepBackfilled.insert(syncKey)
        saveScoped(groupDeepBackfilledKey, Array(groupDeepBackfilled))
    }

    private func loadGroupLastReadAt() {
        groupLastReadAt = loadScoped(groupLastReadAtKey) ?? [:]
        groupLateUnread = loadScoped(groupLateUnreadKey) ?? [:]
    }

    private func saveGroupLateUnread() {
        saveScoped(groupLateUnreadKey, groupLateUnread)
    }

    /// Notes a just-stored incoming message as late (audit 2026-12-01-3 C2): at or before the
    /// group's read marker but at most `lateUnreadWindow` older, while the group isn't on screen,
    /// and not history from before this wallet was imported here.
    private func noteLateUnreadIfNeeded(_ message: GroupMessage, groupId: String) {
        guard !message.isOutgoing, let marker = groupLastReadAt[groupId],
              message.timestamp <= marker,
              message.timestamp > marker.addingTimeInterval(-Self.lateUnreadWindow) else { return }
        guard !(activeGroupId == groupId && UIApplication.shared.applicationState == .active) else { return }
        let baselineMs = ChatService.shared.walletImportBaselineMs(for: WalletManager.shared.currentWallet?.publicAddress)
        guard baselineMs <= 0 || message.blockTime >= baselineMs else { return }
        var set = groupLateUnread[groupId] ?? []
        guard set.count < Self.lateUnreadCapPerGroup, set.insert(message.txId).inserted else { return }
        groupLateUnread[groupId] = set
        saveGroupLateUnread()
    }

    private func saveGroupLastReadAt() {
        saveScoped(groupLastReadAtKey, groupLastReadAt)
    }

    /// Reads the current wallet's scoped key; if that's never been written yet, falls back to the
    /// old un-scoped global key (read-only, one-time migration for whichever account first loads
    /// after the per-wallet scoping fix - never written back to, so it's still there for any other
    /// account on this device to migrate from too, the first time each of them is loaded).
    private func loadScoped<T: Decodable>(_ baseKey: String) -> T? {
        // No active wallet - nothing to scope to, and no reason to fall back to the legacy blob
        // either (there's no group list on screen to misattribute it to).
        guard let key = scopedDefaultsKey(baseKey) else { return nil }
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode(T.self, from: data) {
            return decoded
        }
        guard let legacyData = UserDefaults.standard.data(forKey: baseKey) else { return nil }
        return try? JSONDecoder().decode(T.self, from: legacyData)
    }

    private func saveScoped<T: Encodable>(_ baseKey: String, _ value: T) {
        guard let key = scopedDefaultsKey(baseKey), let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    private func loadGroupHiddenMembers() {
        groupHiddenMembers = loadScoped(groupHiddenMembersKey) ?? [:]
    }

    private func saveGroupHiddenMembers() {
        saveScoped(groupHiddenMembersKey, groupHiddenMembers)
    }

    /// Hides a member's messages in one group's thread - their messages stay stored (recoverable
    /// via `unhideMember`), just filtered out of what's displayed.
    func hideMember(_ address: String, in groupId: String) {
        groupHiddenMembers[groupId, default: []].insert(address)
        saveGroupHiddenMembers()
        hiddenMembersChanged()
    }

    func unhideMember(_ address: String, in groupId: String) {
        groupHiddenMembers[groupId]?.remove(address)
        saveGroupHiddenMembers()
        hiddenMembersChanged()
    }

    /// Someone you stopped seeing doesn't notify either (audit 2026-11-24 notifications): their
    /// messages leave the unread count, so the badge is redone, and their blinded id leaves the
    /// push watch list (`collectWatchedGroupIds`), which only `$groupMutedMembers` and
    /// `$groupSilentNotifications` refresh on their own.
    private func hiddenMembersChanged() {
        ChatService.shared.scheduleBadgeUpdate()
        guard AppSettings.load().notificationMode == .remotePush else { return }
        Task { await PushNotificationManager.shared.updateWatchedAddresses() }
    }

    /// The members whose messages never notify in this group: muted ("never notify you") and
    /// hidden ("stop seeing their messages").
    func quietMemberAddresses(for groupId: String) -> Set<String> {
        mutedMemberAddresses(for: groupId).union(hiddenMemberAddresses(for: groupId))
    }

    func hiddenMemberAddresses(for groupId: String) -> Set<String> {
        groupHiddenMembers[groupId] ?? []
    }

    private func loadGroupMutedMembers() {
        groupMutedMembers = loadScoped(groupMutedMembersKey) ?? [:]
    }

    private func saveGroupMutedMembers() {
        saveScoped(groupMutedMembersKey, groupMutedMembers)
    }

    /// Mutes a member's notifications in one group - their messages still show up in the thread
    /// (unlike `hideMember`), they just stop triggering push notifications.
    func muteMember(_ address: String, in groupId: String) {
        groupMutedMembers[groupId, default: []].insert(address)
        saveGroupMutedMembers()
    }

    func unmuteMember(_ address: String, in groupId: String) {
        groupMutedMembers[groupId]?.remove(address)
        saveGroupMutedMembers()
    }

    func mutedMemberAddresses(for groupId: String) -> Set<String> {
        groupMutedMembers[groupId] ?? []
    }

    private func loadGroupMentionsOnlyNotifications() {
        // Not applied while mentions are off (MentionsFeature): nobody can mention you, so a
        // stored "only if mentioned" would silence the group. The stored choice is left alone
        // for when mentions return; the extension is synced from this in-memory (empty) set.
        groupMentionsOnlyNotifications = MentionsFeature.enabled
            ? (loadScoped(groupMentionsOnlyNotificationsKey) ?? [])
            : []
        groupSilentNotifications = loadScoped(groupSilentNotificationsKey) ?? []
    }

    private func saveGroupMentionsOnlyNotifications() {
        saveScoped(groupMentionsOnlyNotificationsKey, groupMentionsOnlyNotifications)
        SharedDataManager.syncGroupsForExtension()
    }

    private func saveGroupSilentNotifications() {
        saveScoped(groupSilentNotificationsKey, groupSilentNotifications)
        SharedDataManager.syncGroupsForExtension()
    }

    /// A new group message's banner while the app is open (`InAppBanner`), with the push's rules:
    /// nothing for a silent group, only personal messages in a mentions-only one, nothing from
    /// history caught up after joining.
    private func postInAppBanner(group: GroupChat, message: GroupMessage) {
        let settings = AppSettings.load()
        guard settings.notificationsEnabled,
              !ChatService.shared.suppressNotificationsUntilSynced,
              message.deliveryStatus != .pending,
              InAppBanner.isRecent(blockTimeMs: message.blockTime),
              message.timestamp >= group.createdAt.addingTimeInterval(-120),
              !silentNotifications(for: group.id) else { return }
        let sender = message.senderAddress ?? ""
        // A muted or hidden member never notifies, as their push never comes (they're off the
        // watch list): before, the open app still bannered them (audit 2026-11-24 notifications).
        if !sender.isEmpty, quietMemberAddresses(for: group.id).contains(sender) { return }
        if mentionsOnlyNotifications(for: group.id), !isPersonalMessage(message.content, groupId: group.id) { return }
        InAppBanner.post(
            txId: message.txId,
            title: group.name,
            subtitle: memberDisplayName(sender, in: group),
            body: GroupMentionCodec.decodeForDisplay(
                MessageReplyCodec.previewText(for: message.content),
                members: group.members,
                resolveDisplayName: { self.memberDisplayName($0, in: group) }
            ),
            threadIdentifier: "group:\(group.id)",
            categoryIdentifier: AppDelegate.messageCategoryId,
            sender: sender,
            sound: settings.incomingNotificationSoundEnabled
        )
    }

    /// A message that @'s you: a row in Profile's bell (owner, 2026-11-25), whatever the group's
    /// notification setting. Not from a member you muted or hid, nor history from before you joined.
    private func recordMentionIfAny(group: GroupChat, message: GroupMessage) {
        guard !message.isOutgoing,
              let me = WalletManager.shared.currentWallet?.publicAddress, !me.isEmpty,
              message.timestamp >= group.createdAt.addingTimeInterval(-120),
              GroupMentionCodec.mentions(me, in: MessageReplyCodec.unwrappedText(message.content)) else { return }
        let sender = message.senderAddress ?? ""
        if !sender.isEmpty, quietMemberAddresses(for: group.id).contains(sender) { return }
        let preview = GroupMentionCodec.decodeForDisplay(
            MessageReplyCodec.previewText(for: message.content),
            members: group.members,
            resolveDisplayName: { self.memberDisplayName($0, in: group) }
        )
        GlobalNotificationCenter.shared.recordMention(
            sender: memberDisplayName(sender, in: group), place: group.name, preview: preview,
            txId: message.txId, blockTime: message.blockTime, target: "group:\(group.id)"
        )
    }

    /// A message is personal when it replies to one of mine or @mentions me, by address or by my
    /// KNS name (the notification extension's mentions-only rule). No wallet: personal.
    /// A reply counts only when the stored original is mine: the envelope's `replyToSender` is the
    /// sender's own claim (audit 2026-12-10-3 M2).
    private func isPersonalMessage(_ content: String, groupId: String) -> Bool {
        guard let me = WalletManager.shared.currentWallet?.publicAddress, !me.isEmpty else { return true }
        if let reply = MessageReplyCodec.parse(content), !reply.replyToId.isEmpty,
           let original = storedOriginalIncludingStore(replyToId: reply.replyToId, groupId: groupId),
           original.isOutgoing || original.senderAddress == me {
            return true
        }
        let ownText = MessageReplyCodec.unwrappedText(content)
        if GroupMentionCodec.mentions(me, in: ownText) { return true }
        return false
    }

    /// Originals read from the store for reply quotes, by "account|groupId|txId" (audit 2026-12-10-3 M2;
    /// the account in the key and cleared on a switch, audit 2026-12-10-4 L1).
    private var storedOriginalMemo: [String: GroupMessage] = [:]
    /// Originals the store didn't have, so a reply doesn't read the Keychain and the store on every
    /// draw (audit 2026-12-10-4 L1). Bounded, cleared on a switch; a message stored drops its own miss.
    private var storedOriginalMisses: Set<String> = []

    private func storedOriginalKey(replyToId: String, groupId: String) -> String {
        "\(currentWalletAddress ?? "")|\(groupId)|\(replyToId)"
    }

    /// Forgets every original read for reply quotes: the account changed (audit 2026-12-10-4 L1).
    private func resetStoredOriginals() {
        storedOriginalMemo.removeAll()
        storedOriginalMisses.removeAll()
    }

    /// The message a reply points at, from memory only (cheap enough for a view's body): the
    /// group's loaded messages, then what `loadStoredOriginal` already read. Nil means "original
    /// not loaded"; a quote then shows no name (audit 2026-12-10-3 M2). A hidden placeholder
    /// counts as not loaded (audit 2026-12-10-4 M6).
    func storedOriginal(replyToId: String, groupId: String) -> GroupMessage? {
        guard !replyToId.isEmpty else { return nil }
        if let loaded = groupMessages[groupId]?.first(where: { $0.txId == replyToId }) {
            return ChatMessage.isHiddenPlaceholder(loaded.content) ? nil : loaded
        }
        return storedOriginalMemo[storedOriginalKey(replyToId: replyToId, groupId: groupId)]
    }

    /// `storedOriginal`, then the group's store, decrypted and remembered for the next sync read
    /// (audit 2026-12-10-3 M2).
    @discardableResult
    func loadStoredOriginal(replyToId: String, groupId: String) async -> GroupMessage? {
        storedOriginalIncludingStore(replyToId: replyToId, groupId: groupId)
    }

    private func storedOriginalIncludingStore(replyToId: String, groupId: String) -> GroupMessage? {
        if let found = storedOriginal(replyToId: replyToId, groupId: groupId) { return found }
        let memoKey = storedOriginalKey(replyToId: replyToId, groupId: groupId)
        guard !replyToId.hasPrefix("pending_"), !storedOriginalMisses.contains(memoKey) else { return nil }
        guard let bag = try? keychain.loadGroupBag(groupId: groupId),
              let gid = Data(hexString: groupId),
              let row = store.message(txId: replyToId, groupId: groupId),
              let message = Self.decryptGroupRows([row], groupId: groupId, gid: gid, bag: bag).first,
              !ChatMessage.isHiddenPlaceholder(message.content) else {
            // remembered, so the next reply to it doesn't read again (audit 2026-12-10-4 L1)
            if storedOriginalMisses.count >= 500 { storedOriginalMisses.removeAll(keepingCapacity: true) }
            storedOriginalMisses.insert(memoKey)
            return nil
        }
        if storedOriginalMemo.count >= 500 { storedOriginalMemo.removeAll(keepingCapacity: true) }
        storedOriginalMemo[memoKey] = message
        return message
    }

    /// Your name for them, else their name in the group, else a short address.
    private func memberDisplayName(_ address: String, in group: GroupChat) -> String {
        if let assigned = ContactsManager.shared.getContact(byAddress: address)?.assignedName {
            return assigned
        }
        if let member = group.members.first(where: { $0.address == address }),
           let displayName = member.displayName, !displayName.isEmpty {
            return displayName
        }
        return Contact.generateDefaultAlias(from: address)
    }

    func silentNotifications(for groupId: String) -> Bool {
        groupSilentNotifications.contains(groupId)
    }

    func setSilentNotifications(_ enabled: Bool, for groupId: String) {
        if enabled {
            groupSilentNotifications.insert(groupId)
        } else {
            groupSilentNotifications.remove(groupId)
        }
        saveGroupSilentNotifications()
    }

    func mentionsOnlyNotifications(for groupId: String) -> Bool {
        groupMentionsOnlyNotifications.contains(groupId)
    }

    func setMentionsOnlyNotifications(_ enabled: Bool, for groupId: String) {
        if enabled {
            groupMentionsOnlyNotifications.insert(groupId)
        } else {
            groupMentionsOnlyNotifications.remove(groupId)
        }
        saveGroupMentionsOnlyNotifications()
    }

    /// One-shot per imported wallet: after the first full catch-up that actually finds groups,
    /// everything this device rediscovered on chain is history, not new mail.
    ///
    /// 1:1 chats get this for free - `ChatService.addMessageToConversation` floors their read
    /// cursor at `walletImportBaselineMs`, so backfilled messages never bump a badge. A group's
    /// badge is driven by `groupLastReadAt` instead, which a seed re-import has no value for, so
    /// every rediscovered group counted its whole history as unread and non-admin groups also
    /// picked up the never-opened minimum. Same fix the archive restore already applies in
    /// `importGroups`, at the only other moment a device acquires groups it never opened.
    private func seedImportReadMarkersIfNeeded() {
        guard let address = WalletManager.shared.currentWallet?.publicAddress, !address.isEmpty else { return }
        // 0 means this wallet predates the import baseline (it was never imported onto this
        // device), so there is no backfill to gate and its unread state is genuine.
        let baselineMs = ChatService.shared.walletImportBaselineMs(for: address)
        guard baselineMs > 0 else { return }
        guard let key = scopedDefaultsKey(groupImportReadSeededKey) else { return }
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        // Nothing discovered yet (first catch-up failed, or it is still early): leave the flag
        // unburned and try again on the next one rather than seeding an empty list.
        guard !groups.isEmpty else { return }
        UserDefaults.standard.set(true, forKey: key)

        // The marker goes at the import moment, not "now". Seeding "now" would also swallow
        // anything that genuinely arrived after the import - including, on the release that
        // introduces this, real unread mail on a device that imported long ago.
        let importedAt = Date(timeIntervalSince1970: TimeInterval(baselineMs) / 1000)
        var seeded = false
        for group in groups where groupLastReadAt[group.id] == nil {
            groupLastReadAt[group.id] = importedAt
            seeded = true
        }
        if seeded {
            saveGroupLastReadAt()
            ChatService.shared.scheduleBadgeUpdate()
        }
    }

    /// The same marker for one group, at the moment it's rediscovered, so it never shows as unread
    /// while the catch-up runs and one found by a later catch-up is covered too. An invite mined
    /// after the import is genuinely new and keeps its unread state.
    private func seedImportReadMarker(forRediscovered groupId: String, inviteBlockTime: UInt64) {
        guard inviteBlockTime > 0, store.group(id: groupId) != nil, groupLastReadAt[groupId] == nil else { return }
        let baselineMs = ChatService.shared.walletImportBaselineMs(for: WalletManager.shared.currentWallet?.publicAddress)
        guard baselineMs > 0, inviteBlockTime < UInt64(baselineMs) else { return }
        groupLastReadAt[groupId] = Date(timeIntervalSince1970: TimeInterval(baselineMs) / 1000)
        saveGroupLastReadAt()
        ChatService.shared.scheduleBadgeUpdate()
    }

    /// Counts a member's reaction as unread when it's on a message of yours (owner, 2026-12-28).
    private func countReaction(_ reaction: MessageReactionContent, txId: String, reactorAddress: String, groupId: String, at: Int64) {
        guard let me = WalletManager.shared.currentWallet?.publicAddress, reactorAddress != me,
              UnreadReactions.shared.isNew(txId: txId, at: at),
              let target = storedOriginalIncludingStore(replyToId: reaction.targetTxId, groupId: groupId),
              target.isOutgoing || target.senderAddress == me else { return }
        let isOnScreen = activeGroupId == groupId && UIApplication.shared.applicationState == .active
        let change = UnreadReactions.shared.note(.group(groupId), target: reaction.targetTxId, reactor: reactorAddress, txId: txId,
                                                 at: at, isAdded: reaction.action == "add", isOnScreen: isOnScreen)
        guard change != 0 else { return }
        objectWillChange.send()
        ChatService.shared.scheduleBadgeUpdate()
    }

    /// Marks a group as opened, clearing its unread badge contribution.
    func markGroupAsRead(_ groupId: String) {
        ChatService.clearDeliveredNotifications(threadIdentifier: "group:\(groupId)")
        UnreadReactions.shared.read(.group(groupId))
        // Up to the newest message shown, by block time, not the phone's clock (audit
        // 2026-12-01-3 C2): unread compares block times, so a clock ahead of the chain swallowed
        // a message mined just after reading. Incoming only (your own unsent ones carry the
        // phone's clock and never count). Never backward; from now only with nothing loaded.
        let newest = groupMessages[groupId]?.lazy.filter { !$0.isOutgoing }.map(\.timestamp).max()
        var marker = newest ?? Date()
        if let previous = groupLastReadAt[groupId], previous > marker { marker = previous }
        groupLastReadAt[groupId] = marker
        saveGroupLastReadAt()
        if groupLateUnread.removeValue(forKey: groupId) != nil { saveGroupLateUnread() }
        ChatService.shared.scheduleBadgeUpdate()
    }

    /// Forces a group back to "unread" - clears the last-read timestamp entirely rather than
    /// setting it to some sentinel in the past, so this is exactly the same state (and reuses
    /// the same counting logic in `unreadCount(for:)`) as "never opened," matching how a freshly
    /// invited member's group looks before they've opened it.
    func markGroupAsUnread(_ groupId: String) {
        groupLastReadAt.removeValue(forKey: groupId)
        saveGroupLastReadAt()
        if groupLateUnread.removeValue(forKey: groupId) != nil { saveGroupLateUnread() }
        ChatService.shared.scheduleBadgeUpdate()
    }

    /// Unread count for one group's tab-badge contribution: messages newer than this group's
    /// last-opened timestamp. A group that's never been opened and that we didn't create
    /// ourselves counts as at least 1, covering "new group added, zero messages yet."
    func unreadCount(for group: GroupChat) -> Int {
        let messages = groupMessages[group.id] ?? []
        let fingerprint = UnreadFingerprint(
            messageCount: messages.count,
            lastBlockTime: messages.last?.blockTime ?? 0,
            lastReadAt: groupLastReadAt[group.id],
            hiddenSenders: hiddenMemberAddresses(for: group.id),
            late: groupLateUnread[group.id] ?? [],
            reactions: UnreadReactions.shared.count(.group(group.id), leavingOut: hiddenMemberAddresses(for: group.id))
        )
        if let cached = unreadCache[group.id], cached.fingerprint == fingerprint {
            return cached.value
        }
        let value = computeUnreadCount(for: group, messages: messages, lastReadAt: fingerprint.lastReadAt,
                                       hiddenSenders: fingerprint.hiddenSenders, late: fingerprint.late)
            + fingerprint.reactions
        unreadCache[group.id] = (fingerprint, value)
        return value
    }

    private func computeUnreadCount(for group: GroupChat, messages: [GroupMessage], lastReadAt: Date?,
                                    hiddenSenders: Set<String>, late: Set<String>) -> Int {
        // A hidden member's messages aren't in the thread, so they aren't unread either: the
        // badge counted mail you could never see to clear (audit 2026-11-24 notifications).
        func counts(_ message: GroupMessage) -> Bool {
            guard !message.isOutgoing else { return false }
            guard let sender = message.senderAddress else { return true }
            // "Alice joined", "photo changed": system lines aren't mail (audit 2026-12-10-3 L1).
            guard sender != Self.systemSender else { return false }
            return !hiddenSenders.contains(sender)
        }
        // A long voice note's parts count once (MESSAGING.md, "Long voice notes").
        guard let lastReadAt else {
            let count = VoicePartGrouping.unreadUnits(messages.filter(counts))
            return group.isAdmin ? count : max(count, 1)
        }
        // Late arrivals under the marker count too (audit 2026-12-01-3 C2).
        return VoicePartGrouping.unreadUnits(messages.filter {
            counts($0) && ($0.timestamp > lastReadAt || late.contains($0.txId))
        })
    }

    /// Everything `computeUnreadCount` actually reads, cheap to derive. A delivery-status change
    /// (pending -> sent -> failed) is the one common in-place mutation, and it moves none of
    /// these, so keeping the cached count there is correct rather than merely convenient.
    private struct UnreadFingerprint: Equatable {
        let messageCount: Int
        let lastBlockTime: Int64
        let lastReadAt: Date?
        /// Hiding or unhiding a member changes the count with no new message.
        let hiddenSenders: Set<String>
        /// Late arrivals under the read marker (audit 2026-12-01-3 C2).
        let late: Set<String>
        /// Reactions to your messages, not looked at yet.
        let reactions: Int
    }

    /// Memoises `unreadCount(for:)`, which SwiftUI calls from view bodies - the Chats tab
    /// badge alone sums it across every group on every render of the chat list. Filtering each
    /// group's whole message array there made the list O(groups x messages) per frame, which is
    /// exactly the work that made scrolling with real group history stutter.
    private var unreadCache: [String: (fingerprint: UnreadFingerprint, value: Int)] = [:]

    /// Total unread across all groups, for the Chats tab badge.
    var totalGroupUnreadCount: Int {
        groups.reduce(0) { $0 + unreadCount(for: $1) }
    }

    /// Bulk "Mark as Read" for multi-selected groups in the chat list - mirrors
    /// `ChatService.markConversationsAsRead`'s shape.
    func markGroupsAsRead(_ groups: [GroupChat]) {
        for group in groups where unreadCount(for: group) > 0 {
            markGroupAsRead(group.id)
        }
    }

    /// Bulk "Mark as Unread" for multi-selected groups in the chat list - mirrors
    /// `ChatService.markConversationsAsUnread`'s shape.
    func markGroupsAsUnread(_ groups: [GroupChat]) {
        for group in groups where unreadCount(for: group) == 0 {
            markGroupAsUnread(group.id)
        }
    }

    // MARK: - Reply

    func startReplyTo(_ message: GroupMessage) {
        replyingTo = message
    }

    /// Only the group it was started in shows it and sends it (audit 2026-12-04 H1).
    func reply(in groupId: String) -> GroupMessage? { replyingTo?.groupId == groupId ? replyingTo : nil }
    func editing(in groupId: String) -> GroupMessage? { editingMessage?.groupId == groupId ? editingMessage : nil }

    /// For the message being sent: the next one is no reply, however soon it follows.
    func takeReply(in groupId: String) -> GroupMessage? {
        guard let reply = reply(in: groupId) else { return nil }
        replyingTo = nil
        return reply
    }

    func cancelReply() {
        replyingTo = nil
    }

    /// The newest message a group holds, by its time: older ones found by a catch-up can come after it in the list, and the
    /// Chats row showed one of those (audit 2026-12-29).
    func newestMessage(in groupId: String) -> GroupMessage? {
        guard let rows = groupMessages[groupId], var newest = rows.last else { return nil }
        for row in rows.suffix(100) where row.timestamp > newest.timestamp { newest = row }
        return newest
    }

    // MARK: - Edit

    func startEditing(_ message: GroupMessage) {
        replyingTo = nil
        // one left unfinished in another group: its text isn't a message to send there
        // (what was typed there before it is, audit 2026-12-29)
        if let other = editingMessage?.groupId, other != message.groupId {
            ChatService.shared.setDraft(TextBeforeEdit.take(in: "group:\(other)"), for: "group:\(other)")
        }
        editingMessage = message
    }

    func cancelEditing() {
        editingMessage = nil
    }

    func applyLocalGroupEdit(_ edit: MessageEditSnapshot, groupId: String) {
        if let current = editsByGroupId[groupId]?[edit.targetTxId], current.deliveryStatus == .sent,
           current.blockTime > edit.blockTime, current.editTxId != edit.editTxId {
            return
        }
        editsByGroupId[groupId, default: [:]][edit.targetTxId] = edit
    }

    // MARK: - Active group tracking (unread suppression while viewing)

    /// Mirrors `ChatService.enterConversation(for:)` - call from the group thread's `.onAppear`.
    func enterGroup(_ groupId: String, viewer: UUID) {
        activeGroupViewer = viewer
        activeGroupId = groupId
        wakeLivePoll()
        loadGroupReactions(for: groupId)
        // What arrived while the app was away, now - a thread opened from a tapped
        // notification used to show its stored history and wait for the next app-active
        // catch-up for the message the notification was about.
        // Not when the live pass (woken just above) completed within the beat: it read every group's new
        // messages, and the whole catch-up is about 2N+1 indexer reads (audit 2026-12-20, Battery 4).
        if let at = lastCompletedLivePassAt, Date().timeIntervalSince(at) < ForegroundBeat.interval { return }
        // Nor when a catch-up running or just done read it: queued, it made another full pass (audit 2026-12-21 B1).
        if let account = WalletManager.shared.currentWallet?.publicAddress, catchUpCoversRequestNow(account: account, recent: true) { return }
        Task { [weak self] in
            guard let self, self.activeGroupId == groupId else { return }
            // Through the push manager's coalescing gate, so a tapped push (which runs the same
            // catch-up) and this open never run two full syncs at once.
            await PushNotificationManager.shared.runGroupCatchUp()
        }
    }

    /// Loads this group's reactions from disk into the live in-memory index - mirrors
    /// `ChatService.loadReactions(for:)` for 1:1.
    ///
    /// Read on a background context - opening a group, and warming every group at wallet load,
    /// used to read each group's reactions and edits synchronously on the main thread. Live
    /// changes that land while the read is in flight (an incoming reaction, your own tap) are
    /// already in the store AND the index, so any key that moved during the read keeps its
    /// live value rather than the read's.
    func loadGroupReactions(for groupId: String) {
        let editsBefore = editsByGroupId[groupId]
        let reactionsBefore = reactionsByGroupId[groupId]
        Task { @MainActor [weak self] in
            guard let self else { return }
            let edits = await self.store.fetchGroupEditsAsync(groupId: groupId).compactMapValues {
                self.outgoingEdits.asRead($0, shown: self.editsByGroupId[groupId]?[$0.targetTxId])
            }
            let reactions = await self.store.fetchGroupReactionsAsync(groupId: groupId)
            let mergedEdits = Self.keepingLiveChanges(read: edits, before: editsBefore, now: self.editsByGroupId[groupId])
            if self.editsByGroupId[groupId] != mergedEdits { self.editsByGroupId[groupId] = mergedEdits }
            let mergedReactions = Self.keepingLiveChanges(read: reactions, before: reactionsBefore, now: self.reactionsByGroupId[groupId])
            if self.reactionsByGroupId[groupId] != mergedReactions { self.reactionsByGroupId[groupId] = mergedReactions }
        }
    }

    /// `read` from the store, overlaid with every key the live index changed (set or removed)
    /// between `before` (when the read started) and `now`.
    private static func keepingLiveChanges<V: Equatable>(read: [String: V], before: [String: V]?, now: [String: V]?) -> [String: V] {
        let before = before ?? [:]
        let now = now ?? [:]
        guard before != now else { return read }
        var merged = read
        for key in Set(before.keys).union(now.keys) where before[key] != now[key] {
            merged[key] = now[key]
        }
        return merged
    }

    private func applyLocalGroupReaction(targetTxId: String, groupId: String, reactorAddress: String, emoji: String, deliveryStatus: ChatMessage.DeliveryStatus = .sent, failedAction: String? = nil, blockTime: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        var existing = reactionsByGroupId[groupId]?[targetTxId] ?? []
        existing.removeAll { $0.reactorAddress == reactorAddress }
        existing.append(GroupStore.ReactionSnapshot(targetTxId: targetTxId, reactorAddress: reactorAddress, emoji: emoji, deliveryStatus: deliveryStatus, failedAction: failedAction, blockTime: blockTime))
        reactionsByGroupId[groupId, default: [:]][targetTxId] = existing
    }

    private func removeLocalGroupReaction(targetTxId: String, groupId: String, reactorAddress: String) {
        guard var existing = reactionsByGroupId[groupId]?[targetTxId] else { return }
        existing.removeAll { $0.reactorAddress == reactorAddress }
        if existing.isEmpty {
            reactionsByGroupId[groupId]?.removeValue(forKey: targetTxId)
        } else {
            reactionsByGroupId[groupId, default: [:]][targetTxId] = existing
        }
    }

    /// Mirrors `ChatService.leaveConversation()` - call from the group thread's `.onDisappear`.
    /// Only the group that is leaving clears the mark (audit 2026-12-01-3 C3): switching from
    /// group A to B in place appears B (`enterGroup(B)`) before A's onDisappear runs, which
    /// cleared B's mark and left B counting unread while on screen.
    /// The same group opened again as its old screen closes is told apart by `viewer` (2026-12-03).
    func exitGroup(_ groupId: String, viewer: UUID) {
        guard activeGroupId == groupId, activeGroupViewer == viewer else { return }
        activeGroupViewer = nil
        activeGroupId = nil
    }

    // MARK: - Wallet lifecycle

    func setCurrentWallet(_ walletAddress: String?) {
        hasActiveWallet = walletAddress != nil
        currentWalletAddress = walletAddress
        walletGeneration &+= 1
        groupsAwaitingNewerRoot = [:]
        groupsAwaitingLaterRoot = [:]
        groupEpochsBeforeCatchUp = [:]
        keychain.setGroupBagWallet(walletAddress)
        // quantum-safe chat keys follow the same account (nil for a wallet-only one, as here): a send right after launch
        // is sealed with a chat's key before anything was read
        QuantumSafeChatKeyStore.shared.setAccount(walletAddress)
        // Another wallet's store: what this one handled says nothing about it.
        handledGroupTxIds.removeAll()
        groupEditsWaitingForTarget.removeAll()
        outgoingEdits = OutgoingEdits()
        chainCatchUpCursors.removeAll()
        chainControlProofs.removeAll()
        groupFormerMembers = loadScoped(groupFormerMembersKey) ?? [:]
        groupSignedRootOutbox = loadScoped(groupSignedRootOutboxKey) ?? [:]
        groupRootOwed = loadScoped(groupRootOwedKey) ?? [:]
        groupRemovals = loadScoped(groupRemovalsKey) ?? [:]
        loadGroupCatchUpCursors()
        loadGroupLastReadAt()
        loadGroupHiddenMembers()
        loadGroupMutedMembers()
        loadGroupMentionsOnlyNotifications()
        loadGroupPhotos()
        loadGroupPhotoUpdatedAt()
        stopLivePolling()
        openGroupSinceBlockTime = 0
        allGroupsSinceBlockTime = 0
        // The last account's pass says nothing about this one (audit 2026-12-10-2 R1).
        lastCompletedLivePassAt = nil
        groups = []
        groupMessages.removeAll()
        unreadCache.removeAll()
        resetStoredOriginals()
        replyingTo = nil
        editingMessage = nil
        loadGroupInvites()
        groupMemberStatuses = loadScoped(groupMemberStatusesKey) ?? [:]
        updateScanningStateIfNeeded()
        // The store opens off the main thread now; the groups are read once it says so.
        let targetWallet = walletAddress
        store.setCurrentWallet(walletAddress) { [weak self] in
            guard let self else { return }
            // The store calls back on the main thread (CoreDataStoreLoader); this is the
            // service's own actor, so no hop is needed.
            MainActor.assumeIsolated {
                guard self.currentWalletAddress == targetWallet else { return }
                self.groups = targetWallet == nil ? [] : self.store.allGroups()
                // Load every group's history off the main actor (see loadMessages), one group per
                // run-loop tick, so a wallet with group history doesn't freeze the UI on
                // login/launch. This used to be a synchronous decrypt storm (3 HKDF + ChaChaPoly
                // per message, every group, inline).
                Task { [weak self] in
                    guard let self else { return }
                    // First, so nothing past the setting is decrypted and shown only to go.
                    await self.store.applyRetentionInBackground(SettingsViewModel.loadSettings().messageRetention)
                    for group in self.groups {
                        guard self.currentWalletAddress == targetWallet else { return }
                        // The same window the 1:1 side trims to. Every group used to be loaded in
                        // full here and stay resident for the process lifetime - ten busy groups
                        // was hundreds of MB. The chat list needs only the newest messages from a
                        // group that is not open; opening one loads its whole history.
                        self.loadMessages(for: group.id, newestLimit: ChatService.inMemoryConversationWindowSize)
                        // Reactions too: the chat list's reaction preview and the incoming-reaction
                        // replay check both need every group's index warm, not just opened groups'.
                        self.loadGroupReactions(for: group.id)
                        await Task.yield()
                    }
                    // Every group's history is now in memory - refresh the extension's own-txId
                    // list so reactions to this wallet's messages are recognized as personal in
                    // the push path.
                    Self.syncOwnSendsForExtension()
                }
                self.updateScanningStateIfNeeded()
                if UIApplication.shared.applicationState == .active { self.startLivePolling() }
                ChatService.shared.scheduleBadgeUpdate()
            }
        }
    }

    /// Clears all local group data for the current wallet (Core Data + Keychain bags).
    /// Call from the same wallet-reset paths that call `MessageStore` clearAll.
    /// Everything of one account's groups, for Delete Account. Waits for its store to open first:
    /// `setCurrentWallet` alone returns before the groups are readable, and `clearAllLocalData`
    /// would then find none, leaving their keys and messages behind.
    func wipeLocalData(forWallet address: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            store.setCurrentWallet(address) { continuation.resume() }
        }
        // Pointed at this account only to clear it: `setCurrentWallet` would load its messages and
        // start the live poll for the account being deleted (audit 2026-12-10-5 L3).
        stopLivePolling()
        hasActiveWallet = false
        currentWalletAddress = address
        walletGeneration &+= 1
        keychain.setGroupBagWallet(address)
        groupInvitesReadFailed = false
        groups = store.allGroups()
        clearAllLocalData()
        Self.forgetOwnSendsForExtension(forWallet: address)
        // The emptied file and its WAL still hold what was in it: gone too.
        store.destroyLocalStoreFiles()
    }

    func clearAllLocalData() {
        for group in groups {
            try? keychain.deleteGroupBag(groupId: group.id)
        }
        store.clearAll()
        handledGroupTxIds.removeAll()
        chainCatchUpCursors.removeAll()
        chainControlProofs.removeAll()
        groupFormerMembers = [:]
        groupSignedRootOutbox = [:]
        groupRootOwed = [:]
        groupRemovals = [:]
        groups = []
        groupInvites = []
        saveGroupInvites()
        groupMemberStatuses = [:]
        groupMessages.removeAll()
        groupCatchUpCursors = [:]
        groupLastReadAt = [:]
        groupLateUnread = [:]
        groupHiddenMembers = [:]
        groupMutedMembers = [:]
        groupMentionsOnlyNotifications = []
        groupDeepBackfilled = []
        // The two one-shots go too: left behind, restoring this account would skip marking its
        // groups read and stop their history walk at the first page.
        for baseKey in [groupMemberStatusesKey, groupFormerMembersKey, groupSignedRootOutboxKey, groupRootOwedKey, groupRemovalsKey, groupInviteAnswersKey, groupCatchUpCursorsKey, groupLastReadAtKey, groupLateUnreadKey, groupHiddenMembersKey, groupMutedMembersKey, groupMentionsOnlyNotificationsKey, groupSilentNotificationsKey, groupImportReadSeededKey, groupDeepBackfilledKey, groupAwaitingRootKey, groupAwaitingLaterRootKey, groupQuantumSafeCaughtUpKey, groupEpochsBeforeCatchUpKey, groupLostRewalkKey] {
            if let key = scopedDefaultsKey(baseKey) {
                UserDefaults.standard.removeObject(forKey: key)
            }
            // Also clear the legacy un-scoped key so a pre-migration blob can't keep resurfacing
            // via loadScoped's fallback for whichever account loads next.
            UserDefaults.standard.removeObject(forKey: baseKey)
        }
        updateScanningStateIfNeeded()
        ChatService.shared.scheduleBadgeUpdate()
    }

    // MARK: - Cross-platform backup archive (manual export/import)

    /// Full group key material for the shared backup archive - including the admin's groupSeed,
    /// which lives ONLY on the creating device and has no on-chain invite for other devices of
    /// the same account to recover from. deviceId/msgCounter are per-device and omitted.
    func archiveGroups() async throws -> [ChatHistoryArchiveGroup] {
        // groups that couldn't be read are never left out quietly
        guard store.isLoaded else { throw ChatService.ChatHistoryArchiveError.storageUnavailable }
        // Every group's rows first, off the main queue (see `GroupStore.messageRows`); the
        // per-group assembly below is unchanged.
        var rowsByGroup: [String: [CDGroupMessageSnapshot]] = [:]
        var editsByGroup: [String: [ChatHistoryArchiveEdit]] = [:]
        var reactionsByGroup: [String: [ChatHistoryArchiveReaction]] = [:]
        for group in groups {
            rowsByGroup[group.id] = await store.messageRows(forGroup: group.id)
            editsByGroup[group.id] = await store.fetchGroupEditsAsync(groupId: group.id).values.filter { $0.deliveryStatus == .sent }.map {
                .init(targetTxId: $0.targetTxId, text: $0.text, editTxId: $0.editTxId, blockTime: $0.blockTime)
            }
            reactionsByGroup[group.id] = await store.fetchGroupReactionsAsync(groupId: group.id).values.flatMap { $0 }
                .filter { $0.deliveryStatus == .sent }.map {
                    .init(targetTxId: $0.targetTxId, reactorAddress: $0.reactorAddress, emoji: $0.emoji, reactionTxId: $0.reactionTxId, blockTime: $0.blockTime)
                }
        }
        return groups.compactMap { group in
            guard let bag = try? keychain.loadGroupBag(groupId: group.id) else { return nil }
            // Decrypt each group's stored history so it can be restored even if the indexer prunes.
            let archivedMessages: [ChatHistoryArchiveGroupMessage] = Data(hexString: group.id).map { gid in
                Self.decryptGroupRows(rowsByGroup[group.id] ?? [], groupId: group.id, gid: gid, bag: bag).compactMap { m in
                    guard !m.txId.hasPrefix("pending_") else { return nil }
                    // Membership system lines are re-derived from roster changes on each device —
                    // don't ship them in the backup (they'd re-appear out of context on restore).
                    guard m.senderAddress != GroupChatService.systemSender else { return nil }
                    return ChatHistoryArchiveGroupMessage(
                        msgIdHex: nil, txId: m.txId,
                        senderAddress: m.senderAddress, senderIdHex: m.senderIdHex.isEmpty ? nil : m.senderIdHex,
                        content: m.content, blockTime: UInt64(max(0, m.blockTime)), isOutgoing: m.isOutgoing
                    )
                }
            } ?? []
            return ChatHistoryArchiveGroup(
                groupId: group.id,
                name: group.name,
                isAdmin: group.isAdmin,
                adminAddress: group.adminAddress,
                adminSigningPub: group.adminXOnlyPubKeyHex,
                groupSeed: bag.groupSeed,
                groupRootEpoch: bag.groupRootEpoch,
                blindingKey: bag.blindingKey,
                currentEpoch: bag.currentEpoch,
                previousRoots: bag.previousRoots,
                members: group.members.map {
                    ChatHistoryArchiveGroupMember(address: $0.address, xOnlyPubKeyHex: $0.xOnlyPubKeyHex, isAdmin: $0.isAdmin)
                },
                messages: archivedMessages,
                photo: groupPhotos[group.id],
                edits: editsByGroup[group.id],
                reactions: reactionsByGroup[group.id]
            )
        }
    }

    /// Restore groups from a shared backup archive. Recovers admin groups (groupSeed present)
    /// as well as member ones. Mints a fresh deviceId per group so this device's sends can't
    /// collide with msg_ids the exporting device already used; never downgrades a newer epoch.
    /// A group this phone is already further along with keeps its own keys, name and members; the archive adds its messages and
    /// the older keys (until 2027-01-01 such a group was passed over, its history with it).
    func importArchiveGroups(_ archiveGroups: [ChatHistoryArchiveGroup]) throws {
        guard store.isLoaded else { throw ChatService.ChatHistoryArchiveError.storageUnavailable }
        let failedBefore = store.failedSaves
        store.performBatch { restoreArchiveGroups(archiveGroups) }
        groups = store.allGroups()
        SharedDataManager.syncGroupsForExtension()
        for g in archiveGroups where groups.contains(where: { $0.id == g.groupId }) { loadMessages(for: g.groupId) }
        updateScanningStateIfNeeded()
        guard store.failedSaves == failedBefore else { throw ChatService.ChatHistoryArchiveError.storageUnavailable }
    }

    private func restoreArchiveGroups(_ archiveGroups: [ChatHistoryArchiveGroup]) {
        var seededReadMarkers = false
        for g in archiveGroups {
            // Never resurrect a group you deleted (tombstoned) - same rule as the on-chain path.
            if isGroupTombstoned(g.groupId, adminSigningPub: g.adminSigningPub) { continue }
            guard let groupRootEpoch = g.groupRootEpoch, let blindingKey = g.blindingKey else { continue }
            // A group already held keeps its admin, as on the on-chain path (`completeJoin`): an
            // archive naming another one is ignored for that group.
            let held = groups.first(where: { $0.id.lowercased() == g.groupId.lowercased() })
            if let held, held.adminXOnlyPubKeyHex.lowercased() != (g.adminSigningPub ?? "").lowercased() {
                continue
            }
            let existingBag = try? keychain.loadGroupBag(groupId: g.groupId)
            // the phone's own keys are this archive's or newer: they stay the current ones
            let keepsOwnKeys = existingBag.map { !$0.groupRootEpoch.isEmpty && $0.currentEpoch >= g.currentEpoch } ?? false
            let deviceId = existingBag?.deviceId ?? GroupCipher.generateDeviceId().hexString
            let msgCounter = existingBag?.currentEpoch == g.currentEpoch ? (existingBag?.msgCounter ?? 0) : 0
            // MERGE the retired epoch roots; never replace them. `previousRoots` is the only way
            // a NON-ADMIN decrypts epochs the group has already left (the re-derive fallback
            // needs `groupSeed`, which only the admin holds). Rebuilding the bag from the archive
            // without them silently made every pre-rotation message undecryptable: the ciphertext
            // was still on the device, the key to read it had been thrown away. That is how
            // connecting a cloud account could destroy group history a seed import had just
            // rebuilt.
            var mergedPreviousRoots = existingBag?.previousRoots ?? [:]
            for (epoch, root) in g.previousRoots ?? [:] where mergedPreviousRoots[epoch] == nil {
                mergedPreviousRoots[epoch] = root
            }
            // Moving to a newer epoch retires the root we currently hold - keep it, or this
            // restore would lose the very history it is being asked to preserve.
            if let existingBag, existingBag.currentEpoch < g.currentEpoch {
                mergedPreviousRoots[String(existingBag.currentEpoch)] = existingBag.groupRootEpoch
            }
            // Without the group on the phone, the saved version would refuse the chain's newer members (`completeJoin`).
            let rosterVersion = held == nil ? nil : existingBag?.rosterVersion
            var bag: GroupBag
            if keepsOwnKeys, let existingBag {
                bag = existingBag
                bag.groupSeed = existingBag.groupSeed ?? g.groupSeed
                bag.rosterVersion = rosterVersion
                if existingBag.currentEpoch > g.currentEpoch, mergedPreviousRoots[String(g.currentEpoch)] == nil {
                    mergedPreviousRoots[String(g.currentEpoch)] = groupRootEpoch
                }
                bag.previousRoots = mergedPreviousRoots.isEmpty ? nil : mergedPreviousRoots
            } else {
                bag = GroupBag(
                    groupId: g.groupId, groupSeed: g.groupSeed ?? existingBag?.groupSeed, groupRootEpoch: groupRootEpoch,
                    blindingKey: blindingKey, currentEpoch: g.currentEpoch, deviceId: deviceId, msgCounter: msgCounter,
                    selfInviteEpoch: existingBag?.selfInviteEpoch,
                    previousRoots: mergedPreviousRoots.isEmpty ? nil : mergedPreviousRoots,
                    rosterVersion: rosterVersion,
                    replacedRoots: existingBag?.replacedRoots
                )
            }
            // another root the archive has for an epoch messages also went out under
            _ = bag.keepReplacedRoot(groupRootEpoch, epoch: g.currentEpoch)
            for (epoch, root) in g.previousRoots ?? [:] {
                if let epoch = UInt64(epoch) { _ = bag.keepReplacedRoot(root, epoch: epoch) }
            }
            try? keychain.saveGroupBag(bag)
            // A root the seed doesn't make came the quantum-safe way: noted before anything can send the admin's own copy, which
            // went out today's way until the chain was read (audit 2027-01-01).
            if let seedHex = bag.groupSeed, let seed = Data(hexString: seedHex), let gid = Data(hexString: g.groupId),
               GroupCipher.deriveGroupRootEpoch(groupSeed: seed, groupId: gid, epoch: bag.currentEpoch).hexString != bag.groupRootEpoch.lowercased(),
               let account = currentWalletAddress {
                QuantumSafeGroupEpochs.note(g.groupId, epoch: bag.currentEpoch, account: account)
            }
            let members = g.members.map {
                GroupMember(address: $0.address, xOnlyPubKeyHex: $0.xOnlyPubKeyHex ?? "", isAdmin: $0.isAdmin, displayName: nil)
            }
            let group = GroupChat(
                id: g.groupId, name: g.name, adminAddress: g.adminAddress ?? "",
                adminXOnlyPubKeyHex: g.adminSigningPub ?? "", members: members,
                currentEpoch: bag.currentEpoch, createdAt: held?.createdAt ?? Date(), isAdmin: g.isAdmin
            )
            let keepsOwnGroup = held != nil && keepsOwnKeys
            if !keepsOwnGroup { store.upsertGroup(group) }

            // Restore the admin-set group photo (if the archive carried one).
            if let photo = g.photo, !photo.isEmpty, !keepsOwnGroup || groupPhotos[g.groupId] == nil {
                setLocalGroupPhoto(g.groupId, hex: photo)
            }

            // Restore decrypted message history under the negative-epoch sentinel, deduped by txId.
            let deletedHere = DeletedMessageLog.all(.group)
            var restored = Set<String>()
            for m in g.messages ?? [] {
                let txId = (m.txId?.isEmpty == false ? m.txId! : "imported_\((m.msgIdHex ?? UUID().uuidString))")
                // one deleted on this phone stays deleted
                if deletedHere.contains(txId) { continue }
                let isNew = store.insertImportedPlaintextMessage(
                    txId: txId, groupId: g.groupId, senderAddress: m.senderAddress,
                    senderIdHex: m.senderIdHex ?? "", msgIdHex: m.msgIdHex ?? "",
                    content: m.content, blockTime: Int64(clamping: m.blockTime), isOutgoing: m.isOutgoing
                )
                if isNew { restored.insert(txId) }
            }
            for edit in g.edits ?? [] where !deletedHere.contains(edit.targetTxId) {
                store.upsertGroupEdit(targetTxId: edit.targetTxId, groupId: g.groupId, text: edit.text, editTxId: edit.editTxId, blockTime: edit.blockTime)
            }
            // a message this phone already had keeps its own: one taken back since isn't put back
            for reaction in g.reactions ?? [] where restored.contains(reaction.targetTxId) {
                store.upsertGroupReaction(targetTxId: reaction.targetTxId, groupId: g.groupId, reactorAddress: reaction.reactorAddress,
                                          emoji: reaction.emoji, reactionTxId: reaction.reactionTxId, blockTime: reaction.blockTime)
            }

            // Restored history is history, not new mail: without a read marker this group would
            // count every restored (and immediately catch-up-fetched) message as unread, plus
            // the "never opened" minimum badge for member groups. Seed the marker at the restore
            // moment - but only when this device has none, so a live device's genuine unread
            // state is left alone.
            if groupLastReadAt[g.groupId] == nil {
                groupLastReadAt[g.groupId] = Date()
                seededReadMarkers = true
            }
        }
        if seededReadMarkers {
            saveGroupLastReadAt()
            ChatService.shared.scheduleBadgeUpdate()
        }
    }

    // MARK: - GroupChat creation & membership

    /// One step of creating a group or changing its members, reported as it happens so the
    /// screen can show the progress (owner, 2026-11-24: "so you are not lost thinking it broke").
    /// `key` is a member's address, or `GroupActionStep.setUp` / `.recoveryCopy`.
    typealias GroupActionReport = @MainActor (_ key: String, _ phase: GroupActionPhase) -> Void

    enum GroupActionStep {
        static let setUp = "#setup"
        static let recoveryCopy = "#recovery"
    }

    enum GroupActionPhase {
        case started
        case finished
        case failed(Error)
    }

    func createGroup(name: String, members: [Contact], report: GroupActionReport? = nil) async throws -> GroupChat {
        report?(GroupActionStep.setUp, .started)
        guard let wallet = WalletManager.shared.currentWallet,
              let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KasiaError.walletNotFound
        }
        let adminXOnlyPub = try schnorrXOnlyPublicKey(from: privateKey)
        // quantum-safe from the start when everyone it's made with has a published key; otherwise today's way, until they do
        // (`upgradeGroupsToQuantumSafeIfReady`)
        let quantumSafe = (try? await quantumSafeEpochDecision(members: members.map(\.address), refusing: false)) ?? false
        guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { throw KasiaError.walletNotFound }

        let groupSeed = GroupCipher.generateGroupSeed()
        let groupId = GroupCipher.deriveGroupId(groupSeed: groupSeed)
        // random in a quantum-safe group (see `rotateEpoch`)
        let groupRootEpoch0 = quantumSafe ? GroupCipher.generateGroupSeed()
            : GroupCipher.deriveGroupRootEpoch(groupSeed: groupSeed, groupId: groupId, epoch: 0)
        let blindingKey = GroupCipher.deriveBlindingKey(groupSeed: groupSeed, groupId: groupId)
        let deviceId = GroupCipher.generateDeviceId()

        var roster: [GroupMember] = [
            GroupMember(address: wallet.publicAddress, xOnlyPubKeyHex: adminXOnlyPub.hexString, isAdmin: true, displayName: nil)
        ]
        for contact in members {
            guard let memberXOnlyPub = KaspaAddress.publicKey(from: contact.address) else { continue }
            roster.append(GroupMember(address: contact.address, xOnlyPubKeyHex: memberXOnlyPub.hexString, isAdmin: false, displayName: contact.alias))
        }

        let bag = GroupBag(
            groupId: groupId.hexString,
            groupSeed: groupSeed.hexString,
            groupRootEpoch: groupRootEpoch0.hexString,
            blindingKey: blindingKey.hexString,
            currentEpoch: 0,
            deviceId: deviceId.hexString,
            msgCounter: 0
        )
        try keychain.saveGroupBag(bag)
        if quantumSafe { QuantumSafeGroupEpochs.note(groupId.hexString, epoch: 0, account: wallet.publicAddress) }

        let group = GroupChat(
            id: groupId.hexString,
            name: name,
            adminAddress: wallet.publicAddress,
            adminXOnlyPubKeyHex: adminXOnlyPub.hexString,
            members: roster,
            currentEpoch: 0,
            createdAt: Date(),
            isAdmin: true
        )
        store.upsertGroup(group)
        groups = store.allGroups()
        SharedDataManager.syncGroupsForExtension()
        groupMessages[group.id] = []
        for member in roster where !member.isAdmin {
            setMemberStatus(GroupMemberStatusCodec.Status.invited.rawValue, address: member.address, groupId: group.id)
        }
        updateScanningStateIfNeeded()
        report?(GroupActionStep.setUp, .finished)

        // Distribute gctl_root to each initial member directly - they must already be 1:1
        // contacts, i.e. their pubkey is resolvable from their address (every member is added
        // this way; there's no invite-link bootstrap path, see file doc).
        // Owed to every member before the first send, each taken off as theirs goes: a kill midway
        // leaves a trace, sent again on the next catch-up (audit 2026-12-10-5 M5).
        let invitees = roster.filter { !$0.isAdmin }.map(\.address)
        setRootOwed(invitees, groupId: group.id, account: wallet.publicAddress)
        memberChangesInFlight.insert(group.id)
        let sendErrors = await deliverOwedRoots(groupId: group.id, members: invitees, account: wallet.publicAddress, report: report) { address in
            try await self.sendRootControlMessage(group: group, bag: bag, to: address, privateKey: privateKey)
        }
        memberChangesInFlight.remove(group.id)
        if !sendErrors.isEmpty {
            AppLog.log("[GroupChatService] %d/%d member(s) failed to receive gctl_root for new group %@",
                       sendErrors.count, roster.count - 1, String(group.id.prefix(12)))
        }
        // Self-addressed recovery copy (seed-carrying) so a seedless re-import finds this group.
        // Best-effort: failure just leaves selfInviteEpoch unset and the sync backfill retries.
        report?(GroupActionStep.recoveryCopy, .started)
        do {
            try await sendSelfRootControlMessage(group: group, bag: bag, privateKey: privateKey)
            report?(GroupActionStep.recoveryCopy, .finished)
        } catch {
            report?(GroupActionStep.recoveryCopy, .failed(error))
        }

        return group
    }

    /// Adds a member directly (requires an existing 1:1-resolvable address) - bumps the epoch
    /// and redistributes the new root to every member (old + new), matching the reference
    /// spec's "membership change -> epoch rotation" model.
    func addMember(_ contact: Contact, to groupId: String, report: GroupActionReport? = nil) async throws {
        // one membership change per group at a time, adds and removals alike (audit 2026-12-10-5 L5)
        try beginMemberChange(groupId)
        defer { memberChangesInFlight.remove(groupId) }
        try await rotateEpoch(groupId: groupId, reason: .add, report: report) { roster in
            guard let xOnlyPub = KaspaAddress.publicKey(from: contact.address) else {
                throw KasiaError.invalidAddress
            }
            if !roster.contains(where: { $0.address == contact.address }) {
                // Creation's cap holds for adds too (audit 2026-12-17-2): a member's phone refuses a
                // roster over `maxPendingInviteMembers`.
                guard roster.filter({ !$0.isAdmin }).count < Self.maxGroupMembers else {
                    throw KasiaError.networkError(AppLocalization.string("A group can't have more than 50 members."))
                }
                roster.append(GroupMember(address: contact.address, xOnlyPubKeyHex: xOnlyPub.hexString, isAdmin: false, displayName: contact.alias))
            }
        }
    }

    /// The most members besides the admin, as at creation (`AddContactView.maxGroupMembers`).
    static let maxGroupMembers = 50

    /// Removes a member and rotates the epoch so the removed member can no longer decrypt
    /// future messages (the new root is only distributed to remaining members).
    /// One key rotation per group at a time: a second tap mid-rotation rotated twice (audit
    /// 2026-12-10-4 M9). A call while an add, a removal or a resend of owed keys runs throws, so the
    /// screen never says "removed" for one that didn't happen (audit 2026-12-10-5 L5).
    func removeMember(_ member: GroupMember, from groupId: String) async throws {
        try beginMemberChange(groupId)
        defer { memberChangesInFlight.remove(groupId) }
        try await rotateEpoch(groupId: groupId, reason: .remove) { roster in
            roster.removeAll { $0.address == member.address }
        }
    }

    /// Groups with a membership change (creation's invites, an add, a removal, owed keys resent)
    /// being sent (audit 2026-12-10-4 M9, 2026-12-10-5 L5).
    private var memberChangesInFlight: Set<String> = []

    /// Claims the group for one membership change, or throws that another is being sent (audit 2026-12-10-5 L5).
    private func beginMemberChange(_ groupId: String) throws {
        guard memberChangesInFlight.insert(groupId).inserted else {
            throw KasiaError.networkError(AppLocalization.string("Another change to this group is still being sent. Try again once it's done."))
        }
    }

    // MARK: - Quantum-safe groups (QUANTUM_SAFE_CHATS.md section 9)

    /// Whether the group's current keys went out the quantum-safe way.
    func isQuantumSafe(_ groupId: String) -> Bool {
        guard let account = WalletManager.shared.currentWallet?.publicAddress,
              let bag = try? keychain.loadGroupBag(groupId: groupId) else { return false }
        return QuantumSafeGroupEpochs.contains(groupId, epoch: bag.currentEpoch, account: account)
    }

    /// Whether a new epoch for `members` (the admin may be among them) goes out the quantum-safe way: each has a published
    /// key. `refusing`: the group is quantum-safe already, so one without a key (or who couldn't be checked) is refused
    /// with their name, never let in today's way (owner, 2026-12-19). False when this account can't seal (sending off,
    /// no words on this phone).
    private func quantumSafeEpochDecision(members: [String], refusing: Bool) async throws -> Bool {
        guard QuantumSafe.sends, !WalletOnly.isOn, let keys = QuantumSafeAccount.keys() else {
            if refusing { throw KasiaError.networkError(AppLocalization.string("This group is quantum-safe, and this phone can't seal its keys.")) }
            return false
        }
        var missing: [String] = [], unchecked: [String] = []
        for address in Set(members.map { $0.lowercased() }) where address != keys.account {
            switch await QuantumSafeKeyDirectory.shared.lookup(address) {
            case .key: continue
            case .none: missing.append(address)
            case .unknown: unchecked.append(address)
            }
        }
        if missing.isEmpty && unchecked.isEmpty { return true }
        guard refusing else { return false }
        if let first = missing.first {
            throw KasiaError.networkError(String(format: AppLocalization.string("%@ can't join this quantum-safe group until they update K."),
                                                 groupMemberLabel(first, fallback: nil)))
        }
        throw KasiaError.networkError(String(format: AppLocalization.string("Couldn't check whether %@ can get quantum-safe keys. Try again."),
                                             groupMemberLabel(unchecked[0], fallback: nil)))
    }

    /// A quantum-safe group's control message: to someone else, a box to their published key (only their words open it); to
    /// this account, sealed with its own key from its words, for its other devices and a restore.
    private func quantumSafeControlSeal(_ json: Data, to recipientPublicKey: Data, account: String) async throws -> Data {
        guard let keys = QuantumSafeAccount.keys(), keys.account == account.lowercased(),
              let hrp = account.split(separator: ":").first else {
            throw KasiaError.networkError(AppLocalization.string("This group is quantum-safe, and this phone can't seal its keys."))
        }
        let xOnly = recipientPublicKey.count == 33 ? Data(recipientPublicKey.dropFirst()) : recipientPublicKey
        let recipient = KaspaAddress(hrp: String(hrp), type: .pubKey, payload: xOnly).address.lowercased()
        if recipient == keys.account { return try QuantumSafeCipher.sealSelf(json, selfKey: keys.selfKey) }
        guard case .key(let record) = await QuantumSafeKeyDirectory.shared.lookup(recipient) else {
            throw KasiaError.networkError(String(format: AppLocalization.string("Couldn't check whether %@ can get quantum-safe keys. Try again."),
                                                 groupMemberLabel(recipient, fallback: nil)))
        }
        let (ciphertext, ssX) = try QuantumSafeKEM.encapsulate(to: record.kemPublicKey)
        return try QuantumSafeCipher.sealBox(json, kid: record.kid, ciphertext: ciphertext, ssX: ssX, recipient: recipient)
    }

    /// The line where a group's messages start being quantum-safe (stored English, shown translated: `GroupSystemLine`).
    private func noteGroupTurnedQuantumSafe(_ groupId: String, epoch: UInt64) {
        insertGroupSystemLine(groupId, GroupSystemLine.quantumSafeLine, stableKey: "pq_\(epoch)")
    }

    /// When each group's upgrade was last tried, so one that fails isn't paid for again every pass.
    private var quantumSafeUpgradeTriedAt: [String: Date] = [:]
    private static let quantumSafeUpgradeRetry: TimeInterval = 6 * 3600
    private var isUpgradingGroups = false

    /// The admin's groups that aren't quantum-safe yet become so by themselves (owner, 2026-12-19) once every member has a
    /// published key: a new epoch with a root from the words (`quantumSafeRoot`), each member's copy in a box, about 0.005 KAS a member. Only while K
    /// is open, never beside a change being sent or keys still owed.
    func upgradeGroupsToQuantumSafeIfReady() async {
        guard QuantumSafe.sends, !WalletOnly.isOn, AppActiveGate.isActive, !isUpgradingGroups,
              let account = WalletManager.shared.currentWallet?.publicAddress, currentWalletAddress == account,
              QuantumSafeAccount.keys() != nil else { return }
        isUpgradingGroups = true
        defer { isUpgradingGroups = false }
        let now = Date()
        for group in groups where group.isAdmin {
            guard WalletManager.shared.currentWallet?.publicAddress == account, AppActiveGate.isActive else { return }
            guard !isQuantumSafe(group.id), !memberChangesInFlight.contains(group.id),
                  groupRootOwed[group.id]?.isEmpty ?? true else { continue }
            if let tried = quantumSafeUpgradeTriedAt[group.id], now.timeIntervalSince(tried) < Self.quantumSafeUpgradeRetry { continue }
            guard (try? await quantumSafeEpochDecision(members: group.members.map(\.address), refusing: false)) == true,
                  !memberChangesInFlight.contains(group.id), !isQuantumSafe(group.id) else { continue }
            quantumSafeUpgradeTriedAt[group.id] = now
            do {
                try beginMemberChange(group.id)
                defer { memberChangesInFlight.remove(group.id) }
                try await rotateEpoch(groupId: group.id, reason: .rotate, requireQuantumSafe: true) { _ in }
                AppLog.log("[GroupChatService] Group %@ is quantum-safe now", String(group.id.prefix(12)))
            } catch {
                AppLog.log("[GroupChatService] Group %@ not made quantum-safe yet: %@", String(group.id.prefix(12)), error.localizedDescription)
            }
        }
    }

    // MARK: - Removed from a group (audit 2026-12-28 M10)

    /// "group:admin" -> the first epoch this account isn't in, from that admin's signed notice. Being added again brings a root of a
    /// later epoch, which outdates it by itself.
    @Published private(set) var groupRemovals: [String: UInt64] = [:]
    private let groupRemovalsKey = "kachat_group_removals"

    /// The admin took this account out: nothing sent there can be read any more.
    func isRemoved(from groupId: String) -> Bool {
        guard !groupRemovals.isEmpty, let group = groups.first(where: { $0.id == groupId }),
              let epoch = groupRemovals[PendingGroupInvite.key(groupId: groupId, adminSigningPub: group.adminXOnlyPubKeyHex)] else { return false }
        return epoch > group.currentEpoch
    }

    private func refuseIfRemoved(from groupId: String) throws {
        if isRemoved(from: groupId) { throw KasiaError.networkError(AppLocalization.string("You were removed from the group chat")) }
    }

    private func applyRemoval(_ payload: GroupCipher.GroupRemovedPayload, myAddress: String) {
        guard payload.member.lowercased() == myAddress.lowercased(), GroupCipher.verifyRemovedPayload(payload) else { return }
        let groupId = payload.groupId.lowercased()
        let key = PendingGroupInvite.key(groupId: groupId, adminSigningPub: payload.adminSigningPub)
        // only that group's own admin, or the one whose invite waits here
        let held = store.group(id: groupId).flatMap { $0.adminXOnlyPubKeyHex.lowercased() == payload.adminSigningPub.lowercased() ? $0 : nil }
        guard held != nil || groupInvites.contains(where: { $0.id == key }), payload.epoch > groupRemovals[key] ?? 0 else { return }
        groupRemovals[key] = payload.epoch
        saveScoped(groupRemovalsKey, groupRemovals)
        guard let held, payload.epoch > held.currentEpoch else { return }
        insertGroupSystemLine(groupId, GroupSystemLine.removedLine, stableKey: "removed_\(payload.epoch)")
        // off the push watch list, as a silenced group
        hiddenMembersChanged()
    }

    // MARK: - Keys owed to members (audit 2026-12-10-5 M5)

    /// Admin only. Group id -> members a membership change still owes the group's current root:
    /// written before the first delivery, each member taken off as theirs goes. A kill or an outage
    /// midway leaves the rest here, shown in Group Info (`undeliveredMembers`) and sent again by the
    /// catch-up (`resendOwedRoots`). Per account (`kachat_group_root_owed_<account>`).
    @Published private(set) var groupRootOwed: [String: [String]] = [:]
    private let groupRootOwedKey = "kachat_group_root_owed"
    private var isResendingOwedRoots = false
    /// Members ("group|address") whose key's send had an unknown outcome: it may still land, so it
    /// isn't sent again (paid) for 10 minutes (audit 2026-12-10-6 R5).
    private var owedRootHoldUntil: [String: Date] = [:]
    private static let owedRootUnknownHold: TimeInterval = 600

    /// The members of this group who haven't got its current key yet, for Group Info.
    func undeliveredMembers(in groupId: String) -> Set<String> {
        Set(groupRootOwed[groupId] ?? [])
    }

    private func setRootOwed(_ members: [String], groupId: String, account: String) {
        guard currentWalletAddress == account else { return }
        if members.isEmpty {
            guard groupRootOwed.removeValue(forKey: groupId) != nil else { return }
        } else {
            groupRootOwed[groupId] = members
        }
        saveScoped(groupRootOwedKey, groupRootOwed)
    }

    private func rootDelivered(to member: String, groupId: String, account: String) {
        guard currentWalletAddress == account, var owed = groupRootOwed[groupId], owed.contains(member) else { return }
        owed.removeAll { $0 == member }
        setRootOwed(owed, groupId: groupId, account: account)
    }

    /// An error every member's delivery would hit: no node answered, not enough Kaspa, or the
    /// account changed. Neither retried nor tried on the next member (audit 2026-12-10-5 M5).
    private func hitsEveryMember(_ error: Error) -> Bool {
        if error is GroupSendAccountChangedError { return true }
        let chat = ChatService.shared
        if chat.isInsufficientFundsError(error) || chat.isInsufficientBalancePopupError(error) { return true }
        if case let KasiaError.networkError(message) = error {
            return message == ChatService.noNodeAnsweredMessage || message == PublicChatService.notEnoughKasMessage
        }
        return false
    }

    /// Sends each owed member their part in turn, taking them off the owed set as theirs goes, inside
    /// a background task ended once. Stops at an error every member would hit, the rest still owed
    /// and reported failed with it (audit 2026-12-10-5 M5).
    /// `yields`: a background resend stops for a change the admin starts meanwhile, and doesn't
    /// mark a member served by it, since that change owes them its own key (audit 2026-12-10-6 R5).
    private func deliverOwedRoots(groupId: String, members: [String], account: String, report: GroupActionReport?,
                                  yields: (() -> Bool)? = nil,
                                  send: (String) async throws -> Void) async -> [Error] {
        let background = MediaPartsBackgroundTask(name: "kachat.group-keys")
        defer { background.end() }
        var errors: [Error] = []
        for (index, member) in members.enumerated() {
            if yields?() == true { break }
            report?(member, .started)
            do {
                try await send(member)
                if yields?() == true { break }
                rootDelivered(to: member, groupId: groupId, account: account)
                report?(member, .finished)
            } catch {
                errors.append(error)
                report?(member, .failed(error))
                // may still land: not paid for again for a while (audit 2026-12-10-6 R5)
                if error is SendOutcomeUnknownError {
                    owedRootHoldUntil[groupId + "|" + member.lowercased()] = Date().addingTimeInterval(Self.owedRootUnknownHold)
                }
                guard hitsEveryMember(error) else { continue }
                for rest in members.dropFirst(index + 1) {
                    errors.append(error)
                    report?(rest, .failed(error))
                }
                break
            }
        }
        return errors
    }

    /// Sends the current root to every member still owed one (on the catch-up, so on activation and
    /// the sweep's group pass). A group with a change being sent is left to it (audit 2026-12-10-5 M5).
    /// Only while K is open: never from a push wake, these are paid sends. It holds no claim on the
    /// group, so an add or a removal the admin starts isn't refused for it: the resend stops instead
    /// (audit 2026-12-10-6 R5).
    private func resendOwedRoots() async {
        guard AppActiveGate.isActive,
              !isResendingOwedRoots, !groupRootOwed.isEmpty,
              let wallet = WalletManager.shared.currentWallet, currentWalletAddress == wallet.publicAddress,
              let privateKey = WalletManager.shared.getPrivateKey() else { return }
        let account = wallet.publicAddress
        isResendingOwedRoots = true
        defer { isResendingOwedRoots = false }
        let now = Date()
        owedRootHoldUntil = owedRootHoldUntil.filter { $0.value > now }
        for (groupId, owed) in groupRootOwed {
            guard currentWalletAddress == account, WalletManager.shared.currentWallet?.publicAddress == account,
                  AppActiveGate.isActive else { return }
            guard !memberChangesInFlight.contains(groupId) else { continue }
            // not readable yet (the store still opening): kept for the next pass
            guard let group = store.group(id: groupId), let bag = try? keychain.loadGroupBag(groupId: groupId) else { continue }
            guard group.isAdmin else {
                setRootOwed([], groupId: groupId, account: account)
                continue
            }
            // someone removed since then isn't owed anything
            let members = owed.filter { address in address != account && group.members.contains { $0.address == address } }
            setRootOwed(members, groupId: groupId, account: account)
            // one whose last send may still land waits out its hold
            let due = members.filter { owedRootHoldUntil[groupId + "|" + $0.lowercased()] == nil }
            guard !due.isEmpty else { continue }
            let errors = await deliverOwedRoots(
                groupId: groupId, members: due, account: account, report: nil,
                yields: { [weak self] in
                    guard let self else { return true }
                    return self.memberChangesInFlight.contains(groupId) || !AppActiveGate.isActive
                }
            ) { address in
                try await self.sendRootControlMessage(group: group, bag: bag, to: address, privateKey: privateKey)
            }
            if let last = errors.last, hitsEveryMember(last) { return }
        }
    }

    /// Renames a group and redistributes the updated `gctl_root` to every member so they all see
    /// the new name - unlike `addMember`/`removeMember`, this does NOT rotate the epoch (a name
    /// change isn't a forward-secrecy event), so it re-signs and re-sends the root at the
    /// *current* epoch. `applyRootPayload`'s replay guard only rejects a strictly older epoch
    /// than what's already stored, so a same-epoch re-send like this is accepted and simply
    /// updates the locally-cached name/roster.
    func renameGroup(_ groupId: String, to newName: String) async throws {
        guard var group = store.group(id: groupId), group.isAdmin else {
            throw KasiaError.networkError("Only the group admin can rename the group.")
        }
        // The same name costs N+1 fees for nothing (audit 2026-12-10-4 L5).
        let trimmedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedName != group.name.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        guard let bag = try keychain.loadGroupBag(groupId: groupId) else {
            throw KasiaError.networkError("Missing admin group secrets.")
        }
        guard let wallet = WalletManager.shared.currentWallet, let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KasiaError.walletNotFound
        }

        // never beside a change that's sending keys: some phones would get the old name last (audit 2026-12-28)
        try beginMemberChange(groupId)
        defer { memberChangesInFlight.remove(groupId) }
        let previousName = group.name
        group.name = newName
        store.upsertGroup(group)
        groups = store.allGroups()
        SharedDataManager.syncGroupsForExtension()
        if previousName != newName {
            insertGroupSystemLine(groupId, "You changed the group name to \"\(newName)\"")
        }
        // Self-addressed root so the SAME account's OTHER devices pick up the new name.
        try? await sendSelfRootControlMessage(group: group, bag: bag, privateKey: privateKey)

        var sendErrors: [Error] = []
        for member in group.members where member.address != wallet.publicAddress {
            do {
                try await sendRootControlMessage(group: group, bag: bag, to: member.address, privateKey: privateKey)
            } catch {
                sendErrors.append(error)
            }
        }
        if !sendErrors.isEmpty {
            AppLog.log("[GroupChatService] %d member(s) failed to receive the renamed gctl_root for group %@",
                       sendErrors.count, String(groupId.prefix(12)))
            throw KasiaError.networkError("Renamed, but \(sendErrors.count) member(s) may not have received the update yet.")
        }
    }

    /// Re-broadcast the CURRENT root to every member (admin) — retries invites that failed to
    /// send, without rotating the epoch. Throws if any member still can't be reached.
    func resendInvites(_ groupId: String) async throws {
        guard let group = store.group(id: groupId), group.isAdmin else {
            throw KasiaError.networkError("Only the group admin can resend invites.")
        }
        guard let bag = try keychain.loadGroupBag(groupId: groupId) else { throw KasiaError.networkError("Missing admin group secrets.") }
        guard let wallet = WalletManager.shared.currentWallet, let privateKey = WalletManager.shared.getPrivateKey() else { throw KasiaError.walletNotFound }
        // never beside an add, a removal or a resend of owed keys (audit 2026-12-10-5 L5)
        try beginMemberChange(groupId)
        defer { memberChangesInFlight.remove(groupId) }
        let background = MediaPartsBackgroundTask(name: "kachat.group-keys")
        defer { background.end() }
        let members = group.members.map(\.address).filter { $0 != wallet.publicAddress }
        var sendErrors: [Error] = []
        for (index, address) in members.enumerated() {
            do {
                try await sendRootControlMessage(group: group, bag: bag, to: address, privateKey: privateKey)
                // one owed the key has it now (audit 2026-12-10-5 M5)
                rootDelivered(to: address, groupId: groupId, account: wallet.publicAddress)
            } catch {
                sendErrors.append(error)
                // the rest would fail the same way (audit 2026-12-10-5 M5)
                if hitsEveryMember(error) {
                    sendErrors += Array(repeating: error, count: members.count - index - 1)
                    break
                }
            }
        }
        // Also re-push the group photo so anyone who missed it catches up. A failure is said, not
        // dropped (audit 2026-12-10-5 L5).
        var photoError: Error?
        if let hex = groupPhotos[groupId], !hex.isEmpty, !(sendErrors.last.map({ hitsEveryMember($0) }) ?? false) {
            do { try await distributeGroupPhoto(group: group, photoHex: hex, privateKey: privateKey, myAddress: wallet.publicAddress) }
            catch { photoError = error }
        }
        if !sendErrors.isEmpty {
            throw KasiaError.networkError("\(sendErrors.count) invite(s) still could not be sent.")
        }
        if let photoError { throw photoError }
    }

    /// Re-broadcast the current root to ONE member (admin) — a targeted retry of a single invite.
    func resendInvite(to address: String, groupId: String) async throws {
        guard let group = store.group(id: groupId), group.isAdmin else {
            throw KasiaError.networkError("Only the group admin can resend invites.")
        }
        guard let bag = try keychain.loadGroupBag(groupId: groupId) else { throw KasiaError.networkError("Missing admin group secrets.") }
        guard let wallet = WalletManager.shared.currentWallet, let privateKey = WalletManager.shared.getPrivateKey() else { throw KasiaError.walletNotFound }
        guard address != wallet.publicAddress else { return }
        // only someone still in the group: a row left on a screen opened before they were removed never sends them the
        // key again (audit 2026-12-19)
        guard group.members.contains(where: { $0.address.lowercased() == address.lowercased() }) else { return }
        try beginMemberChange(groupId)
        defer { memberChangesInFlight.remove(groupId) }
        try await sendRootControlMessage(group: group, bag: bag, to: address, privateKey: privateKey)
        // one owed the key has it now (audit 2026-12-10-5 M5)
        rootDelivered(to: address, groupId: groupId, account: wallet.publicAddress)
    }

    /// Admin: set (photoHex = hex of a compressed JPEG) or clear (photoHex = "") the group photo,
    /// then push it to every member via a signed gctl_photo control message.
    func setGroupPhoto(_ groupId: String, photoHex: String) async throws {
        guard let group = store.group(id: groupId), group.isAdmin else {
            throw KasiaError.networkError("Only the group admin can change the group photo.")
        }
        guard let wallet = WalletManager.shared.currentWallet, let privateKey = WalletManager.shared.getPrivateKey() else { throw KasiaError.walletNotFound }
        await MainActor.run {
            setLocalGroupPhoto(groupId, hex: photoHex.isEmpty ? nil : photoHex)
            insertGroupSystemLine(groupId, photoHex.isEmpty ? "You removed the group photo" : "You changed the group photo")
        }
        try await distributeGroupPhoto(group: group, photoHex: photoHex, privateKey: privateKey, myAddress: wallet.publicAddress)
    }

    /// Send the current group photo to every member (admin). Every member is tried; the ones that
    /// went stay sent, and any that failed (the self copy too) throw at the end, so the screen can
    /// say so (audit 2026-12-10-4 L5). Resend Invites sends the photo again.
    private func distributeGroupPhoto(group: GroupChat, photoHex: String, privateKey: Data, myAddress: String) async throws {
        guard let gid = Data(hexString: group.id), let adminXOnlyPub = Data(hexString: group.adminXOnlyPubKeyHex) else { return }
        let payload = try GroupCipher.buildSignedPhotoPayload(groupId: gid, photoHex: photoHex, signingPub: adminXOnlyPub, privateKey: privateKey)
        let json = try JSONEncoder().encode(payload)
        var failed = 0
        for member in group.members where member.address != myAddress {
            guard let recipientPublicKey = KaspaAddress.publicKey(from: member.address) else { continue }
            do { try await sendControlPayload(json, to: recipientPublicKey, from: myAddress, privateKey: privateKey, group: group.id) }
            catch { failed += 1 }
        }
        // Also send a self-addressed copy so the SAME account's OTHER devices sync the photo change.
        if let selfPub = KaspaAddress.publicKey(from: myAddress) {
            do { try await sendControlPayload(json, to: selfPub, from: myAddress, privateKey: privateKey, group: group.id) }
            catch { failed += 1 }
        }
        if failed > 0 {
            AppLog.log("[GroupChatService] %d group photo copies failed for group %@", failed, String(group.id.prefix(12)))
            // its own sentence: it was the photo, not an invite (audit 2026-12-10-5 L5); Resend Invites sends it again
            throw GroupPhotoNotDelivered(count: failed)
        }
    }

    /// Deletes a group locally: its message history, Keychain-held secrets (root/seed/blinding
    /// key), and roster. Local-only - there's no
    /// server-side group record to delete, and other members aren't notified (the trust model
    /// is single-admin push, not a shared membership ledger, so this device simply stops
    /// tracking the group and can no longer decrypt or send to it).
    func deleteGroup(_ groupId: String) {
        let admin = store.group(id: groupId)?.adminXOnlyPubKeyHex
        // nothing is owed for a group that's gone (audit 2026-12-10-5 M5)
        if let account = currentWalletAddress { setRootOwed([], groupId: groupId, account: account) }
        try? keychain.deleteGroupBag(groupId: groupId)
        store.deleteGroup(id: groupId)
        forgetFormerMembers(ofGroup: groupId)
        // Its messages are gone from the store; a re-join must be able to store them again.
        handledGroupTxIds.removeAll()
        groups.removeAll { $0.id == groupId }
        groupMessages.removeValue(forKey: groupId)
        UnreadReactions.shared.read(.group(groupId))
        SharedDataManager.syncGroupsForExtension()
        updateScanningStateIfNeeded()
        // Tombstone it so discovery/recovery never re-adds it, and publish an on-chain delete
        // marker (best-effort; the catch-up backfill retries) so the delete survives a seedless
        // re-import too. Local intent is recorded now; the chain write is async.
        let adminSigningPub = admin?.isEmpty == false ? admin : nil
        recordGroupTombstone(groupId, adminSigningPub: adminSigningPub, published: false)
        Task { try? await publishGroupTombstone(groupId, adminSigningPub: adminSigningPub) }
    }

    // MARK: - Group deletion tombstones (UserDefaults-backed, per wallet)

    private var tombstonesDefaultsKey: String? {
        guard let addr = WalletManager.shared.currentWallet?.publicAddress else { return nil }
        return "kachat_group_tombstones_\(addr)"
    }
    /// Entries are `PendingGroupInvite.key` (that admin's offer of the id), or a bare group id for
    /// that id from any admin, which is what a v1 marker means.
    private struct GroupTombstoneState: Codable { var deleted: [String] = []; var published: [String] = [] }
    private func loadTombstoneState() -> GroupTombstoneState {
        guard let key = tombstonesDefaultsKey, let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(GroupTombstoneState.self, from: data) else { return GroupTombstoneState() }
        return decoded
    }
    private func saveTombstoneState(_ state: GroupTombstoneState) {
        guard let key = tombstonesDefaultsKey, let data = try? JSONEncoder().encode(state) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
    /// With no admin to go on (an older backup), any marker for this id counts.
    func isGroupTombstoned(_ groupId: String, adminSigningPub: String?) -> Bool {
        let deleted = loadTombstoneState().deleted
        if deleted.contains(groupId) { return true }
        guard let adminSigningPub else { return deleted.contains { $0.hasPrefix(groupId + ":") } }
        return deleted.contains(PendingGroupInvite.key(groupId: groupId, adminSigningPub: adminSigningPub))
    }
    private func recordGroupTombstone(_ groupId: String, adminSigningPub: String?, published: Bool) {
        let entry = adminSigningPub.map { PendingGroupInvite.key(groupId: groupId, adminSigningPub: $0) } ?? groupId
        var state = loadTombstoneState()
        if !state.deleted.contains(entry) { state.deleted.append(entry) }
        if published, !state.published.contains(entry) { state.published.append(entry) }
        saveTombstoneState(state)
        // A deleted group's invite goes with it, unless it's only waiting to say you declined.
        groupInvites.removeAll {
            $0.groupId == groupId && $0.rejected != true && (adminSigningPub == nil || $0.id == entry)
        }
        saveGroupInvites()
    }
    private func markTombstonePublished(_ entry: String) {
        var state = loadTombstoneState()
        if !state.published.contains(entry) { state.published.append(entry) }
        saveTombstoneState(state)
    }
    /// Self-addressed, self-signed delete marker — only our key can produce one, only our key
    /// can read it (see the signing_pub == self + verify check in handleIncomingControlMessage).
    private func publishGroupTombstone(_ groupId: String, adminSigningPub: String?, owner: String? = nil) async throws {
        guard let gid = Data(hexString: groupId),
              let wallet = WalletManager.shared.currentWallet, let privateKey = WalletManager.shared.getPrivateKey(),
              let selfPub = KaspaAddress.publicKey(from: wallet.publicAddress) else { return }
        // the account the marker belongs to (audit 2026-12-08-3 M13)
        if let owner, owner != wallet.publicAddress { return }
        let signingPub = try schnorrXOnlyPublicKey(from: privateKey)
        let payload = try GroupCipher.buildSignedTombstonePayload(
            groupId: gid, adminSigningPub: adminSigningPub.flatMap { Data(hexString: $0) }, signingPub: signingPub, privateKey: privateKey
        )
        let json = try JSONEncoder().encode(payload)
        try await sendControlPayload(json, to: selfPub, from: wallet.publicAddress, privateKey: privateKey)
        guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { return }
        markTombstonePublished(adminSigningPub.map { PendingGroupInvite.key(groupId: groupId, adminSigningPub: $0) } ?? groupId)
    }

    /// Deletes the given messages from this device only - purely local (Core Data + in-memory),
    /// never on-chain. Mirrors `ChatService.deleteMessages(_:from:)` - see its doc comment for why
    /// this distinction is surfaced to the user in the confirmation alert.
    func deleteMessages(_ txIds: Set<String>, groupId: String, remember: Bool = true) {
        guard !txIds.isEmpty else { return }
        // so a catch-up or a walk of the stream doesn't put them back (DeletedMessageLog)
        if remember { DeletedMessageLog.add(txIds, kind: .group) }
        groupMessages[groupId]?.removeAll { txIds.contains($0.txId) }
        for txId in txIds {
            store.deleteMessage(txId: txId)
        }
    }

    /// Reserved sender for iMessage-style membership lines ("X was added/removed"). Stored as a
    /// negative-epoch plaintext row; the group thread renders these centered, not as bubbles.
    static let systemSender = "system"

    /// How long a membership/rename/photo line stays in the thread.
    ///
    /// These lines report a change, and a change is only news while it is recent. Left forever
    /// they pile up between the actual conversation - a group that adds and removes a few people
    /// ends up with more bookkeeping than messages. They are dropped from the thread after this,
    /// and pruned from the store so they do not accumulate there either.
    static let systemMessageLifetime: TimeInterval = 600

    /// True when this line has outlived `systemMessageLifetime` and should no longer be shown.
    static func isExpiredSystemMessage(_ message: GroupMessage, now: Date = Date()) -> Bool {
        guard message.senderAddress == systemSender else { return false }
        return now.timeIntervalSince(message.timestamp) > systemMessageLifetime
    }

    /// Drops expired system lines from memory and from the store, for one group. Called when a
    /// thread is opened and as its messages reload, so they never build up.
    func pruneExpiredSystemMessages(for groupId: String) {
        let expired = (groupMessages[groupId] ?? []).filter { Self.isExpiredSystemMessage($0) }
        guard !expired.isEmpty else { return }
        deleteMessages(Set(expired.map(\.txId)), groupId: groupId, remember: false)
    }

    /// Best display name for a membership line: contact alias → roster snapshot → KNS → fallback.
    private func groupMemberLabel(_ address: String, fallback: String?) -> String {
        if let assigned = ContactsManager.shared.getContact(byAddress: address)?.assignedName { return assigned }
        if let saved = AddressBookManager.shared.entry(for: address)?.customName { return saved }
        if let f = fallback, !f.isEmpty { return f }
        return Contact.generateDefaultAlias(from: address)
    }

    /// A member as a membership line stores them: the full address, which the thread swaps for
    /// their current name as it draws the line (`GroupSystemLine.display`), so a .kachat name or
    /// a contact name that lands later shows too. The short address saved before never updated
    /// (2026-11-24: "joined the group is showing my address not the domain").
    private func systemLineMember(_ address: String) -> String { address }

    /// Insert one iMessage-style system line (photo/name change) into a group thread.
    /// `stableKey`, when given, makes the row's txId deterministic (derived from the control's
    /// block time) so re-processing the same control can't insert a duplicate line — the DB dedupes
    /// on txId. Without it we fall back to a wall-clock id (fine for one-shot local emits).
    func insertGroupSystemLine(_ groupId: String, _ text: String, stableKey: String? = nil) {
        let t = Int64(Date().timeIntervalSince1970 * 1000)
        let txId = stableKey.map { "sys_\(groupId.prefix(8))_\($0)" } ?? "sys_\(groupId.prefix(8))_\(t)_\(text.prefix(12))"
        store.insertImportedPlaintextMessage(txId: txId, groupId: groupId, senderAddress: Self.systemSender, senderIdHex: "", msgIdHex: "", content: text, blockTime: t, isOutgoing: false)
        loadMessages(for: groupId)
    }

    /// Emit "X was added" / "Y was removed" lines for a roster change, stored as system messages.
    private func insertMembershipSystemMessages(groupId: String, oldMembers: [GroupMember], newMembers: [GroupMember]) {
        let oldAddrs = Set(oldMembers.map { $0.address })
        let newAddrs = Set(newMembers.map { $0.address })
        var t = Int64(Date().timeIntervalSince1970 * 1000)
        for m in newMembers where !oldAddrs.contains(m.address) {
            setMemberStatus(GroupMemberStatusCodec.Status.invited.rawValue, address: m.address, groupId: groupId)
            let label = systemLineMember(m.address)
            store.insertImportedPlaintextMessage(txId: "sys_\(groupId.prefix(8))_\(t)_add", groupId: groupId, senderAddress: Self.systemSender, senderIdHex: "", msgIdHex: "", content: "\(label) was invited to the group chat", blockTime: t, isOutgoing: false)
            t += 1
        }
        for m in oldMembers where !newAddrs.contains(m.address) {
            setMemberStatus(nil, address: m.address, groupId: groupId)
            let label = systemLineMember(m.address)
            store.insertImportedPlaintextMessage(txId: "sys_\(groupId.prefix(8))_\(t)_rem", groupId: groupId, senderAddress: Self.systemSender, senderIdHex: "", msgIdHex: "", content: "\(label) was removed from the group chat", blockTime: t, isOutgoing: false)
            t += 1
        }
    }

    /// `requireQuantumSafe`: the automatic upgrade's, which never pays for a rotation that isn't quantum-safe, nor rotates a group
    /// another of the admin's devices made quantum-safe meanwhile (audit 2026-12-21 L-Groups).
    private func rotateEpoch(groupId: String, reason: GroupCipher.EpochChangeReason, report: GroupActionReport? = nil,
                             requireQuantumSafe: Bool = false,
                             mutateRoster: (inout [GroupMember]) throws -> Void) async throws {
        // Catch up on our OWN control stream before reading the roster.
        //
        // The same account can be admin on two devices. Each holds its own copy of the roster,
        // and a rotation rebuilds the roster from that copy - so a device that had not yet seen
        // the other's change would send out a roster without it, and everyone would treat that
        // as a removal. Reported exactly that way: a member added on one phone vanished when the
        // other phone added someone else.
        //
        // The self-addressed root each rotation sends is what carries the change between our own
        // devices; this is the read side of it. Best effort - offline, we proceed on what we
        // have, which is no worse than before. Read AFTER this, never before.
        if let myAddress = WalletManager.shared.currentWallet?.publicAddress {
            let isCurrent = await catchUpGroupControlByRecipient(recipientAddress: myAddress)
            // the automatic one waits: nobody asked for it, and another device may have just changed the group (audit 2027-01-01 M3)
            if requireQuantumSafe, !isCurrent { throw KasiaError.networkError("The group's latest changes couldn't be read.") }
        }
        if requireQuantumSafe, isQuantumSafe(groupId) {
            throw KasiaError.networkError("This group is quantum-safe already.")
        }
        // Whether the new keys go out the quantum-safe way: everyone who'll hold them has a published key. Looked up
        // first, since it waits on the network: nothing below may wait between reading the bag and saving it (its
        // message counter). A quantum-safe group refuses anyone without one (owner, 2026-12-19).
        guard let preview = store.group(id: groupId), preview.isAdmin else {
            throw KasiaError.networkError("Only the group admin can change membership.")
        }
        var previewRoster = preview.members
        try mutateRoster(&previewRoster)
        let wasQuantumSafe = isQuantumSafe(groupId)
        let quantumSafe = try await quantumSafeEpochDecision(members: previewRoster.map(\.address), refusing: wasQuantumSafe)
        if requireQuantumSafe, !quantumSafe || isQuantumSafe(groupId) {
            throw KasiaError.networkError("Not every member can get quantum-safe keys now, or the group is quantum-safe already.")
        }
        guard var group = store.group(id: groupId), group.isAdmin else {
            throw KasiaError.networkError("Only the group admin can change membership.")
        }
        guard var bag = try keychain.loadGroupBag(groupId: groupId), let groupSeedHex = bag.groupSeed,
              let groupSeed = Data(hexString: groupSeedHex), let gid = Data(hexString: groupId) else {
            throw KasiaError.networkError("Missing admin group secrets.")
        }
        guard let wallet = WalletManager.shared.currentWallet, let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KasiaError.walletNotFound
        }

        let previousRoster = group.members
        // whoever never joined isn't told they're out: it rang as an invite (audit 2026-12-28)
        let joined = Set(previousRoster.map(\.address).filter { inviteStatus(of: $0, in: groupId) == nil })
        var roster = group.members
        try mutateRoster(&roster)

        let newEpoch = bag.currentEpoch + 1
        // A quantum-safe epoch's root is never from the seed: an older group's seed went out today's way, and a recording
        // of it would give every root it makes. It's from the admin's words (`quantumSafeRoot`, audit 2026-12-21 M4), random
        // only without them. Its copies on chain (members' boxes, the admin's own) are how any phone gets it back.
        let newRoot = quantumSafe
            ? (quantumSafeRoot(groupId: gid, epoch: newEpoch, roster: roster, account: wallet.publicAddress) ?? GroupCipher.generateGroupSeed())
            : GroupCipher.deriveGroupRootEpoch(groupSeed: groupSeed, groupId: gid, epoch: newEpoch)
        // Keep the outgoing root so this epoch's messages stay readable afterwards. The admin
        // could re-derive it from the seed, but every other device cannot - and this is the same
        // archive their bag relies on, so both sides behave identically.
        bag.previousRoots = (bag.previousRoots ?? [:]).merging([String(bag.currentEpoch): bag.groupRootEpoch]) { _, new in new }
        bag.currentEpoch = newEpoch
        bag.groupRootEpoch = newRoot.hexString
        try keychain.saveGroupBag(bag)
        // before any send: every control message of this epoch is sealed the quantum-safe way
        if quantumSafe { QuantumSafeGroupEpochs.note(groupId, epoch: newEpoch, account: wallet.publicAddress) }

        group.members = roster
        group.currentEpoch = newEpoch
        store.upsertGroup(group)
        groups = store.allGroups()
        SharedDataManager.syncGroupsForExtension()
        recordFormerMembers(groupId: groupId, oldMembers: previousRoster, newMembers: roster, lastEpoch: newEpoch - 1, removedAt: 0)
        // iMessage-style membership lines for the admin (other members get theirs when they
        // receive the rotated root — see applyRootPayload).
        insertMembershipSystemMessages(groupId: groupId, oldMembers: previousRoster, newMembers: roster)
        if quantumSafe, !wasQuantumSafe { noteGroupTurnedQuantumSafe(groupId, epoch: newEpoch) }
        loadMessages(for: groupId)
        // The new key is owed to every member before anything is sent, each taken off as theirs
        // goes; whoever a removal took out isn't owed it (audit 2026-12-10-5 M5).
        let recipients = roster.map(\.address).filter { $0 != wallet.publicAddress }
        setRootOwed(recipients, groupId: groupId, account: wallet.publicAddress)

        // FIRST, before any member delivery: the self-addressed root is how this account's other
        // devices learn what just changed. It used to be sent only by the catch-up backfill,
        // which meant the other phone stayed on a stale roster until its next sync - long enough
        // for it to make its own change and overwrite this one.
        try? await sendSelfRootControlMessage(group: group, bag: bag, privateKey: privateKey)

        let sendErrors = await deliverOwedRoots(groupId: groupId, members: recipients, account: wallet.publicAddress, report: report) { address in
            try await self.sendEpochControlMessage(groupId: gid, epoch: newEpoch, reason: reason, to: address, adminPrivateKey: privateKey)
            try await self.sendRootControlMessage(group: group, bag: bag, to: address, privateKey: privateKey)
        }
        // Whoever this took out is told, last: the keys of those who stay come first.
        let staying = Set(roster.map(\.address))
        for gone in previousRoster where !staying.contains(gone.address) && joined.contains(gone.address) && gone.address != wallet.publicAddress {
            do { try await sendRemovedControlMessage(groupId: gid, epoch: newEpoch, to: gone.address, adminPrivateKey: privateKey, quantumSafe: wasQuantumSafe) }
            catch { AppLog.log("[GroupChatService] Removal notice not sent: %@", error.localizedDescription) }
        }
        // A newly-added member should also receive the current group photo (root doesn't carry it).
        // Not when every send just failed the same way; a failure is said, not dropped (audit 2026-12-10-5 L5).
        var photoError: Error?
        if let hex = groupPhotos[groupId], !hex.isEmpty, !(sendErrors.last.map({ hitsEveryMember($0) }) ?? false) {
            do { try await distributeGroupPhoto(group: group, photoHex: hex, privateKey: privateKey, myAddress: wallet.publicAddress) }
            catch { photoError = error }
        }
        if !sendErrors.isEmpty {
            AppLog.log("[GroupChatService] %d member(s) failed to receive epoch rotation for group %@",
                       sendErrors.count, String(groupId.prefix(12)))
            throw KasiaError.networkError("Epoch rotated, but \(sendErrors.count) member(s) may not have received the update yet.")
        }
        if let photoError { throw photoError }
    }

    /// A quantum-safe epoch's root (audit 2026-12-21 M4): from the admin's quantum-safe keys, which only its words give and which
    /// never go on chain (the admin's own copy of every root is sealed with them already), so two of the admin's devices upgrading a
    /// group at once make the same root, where two random ones left members on one and the other's messages unreadable. The
    /// roster is in it, so two different changes to the same epoch still differ. Never the group seed, which went out today's
    /// way. Nil without this account's words.
    private func quantumSafeRoot(groupId: Data, epoch: UInt64, roster: [GroupMember], account: String) -> Data? {
        guard let keys = QuantumSafeAccount.keys(), keys.account == account.lowercased() else { return nil }
        var info = groupId
        withUnsafeBytes(of: epoch.bigEndian) { info.append(contentsOf: $0) }
        let members = roster.map { $0.address.lowercased() }.sorted().joined(separator: "\n")
        info.append(Data(SHA256.hash(data: Data(members.utf8))))
        return QuantumSafeKeys.hkdf(keys.root, salt: "kachat-pq-group-root-v1", info: info)
    }

    // MARK: - Sending group messages

    /// Sends a photo to the group - same inline JSON envelope 1:1 chat's `ChatService.sendImage`
    /// uses (`{"type":"file","name","size","mimeType","content":"data:...;base64,..."}`), just
    /// carried as a `gcomm` message's plaintext instead of a 1:1 contextual message. Reusing the
    /// exact envelope shape means `MediaFile`/`LazyImageBubble` (`MessageBubbleView.swift`) render
    /// it with no changes.
    func sendGroupImage(_ imageData: Data, to groupId: String, fileName: String = "photo.jpg", mimeType: String = "image/jpeg",
                        replyTo reply: GroupMessage? = nil, owner: String? = nil, feeScale: Double = 1,
                        onShown: (@MainActor () -> Void)? = nil) async throws {
        guard !imageData.isEmpty else {
            throw KasiaError.networkError("Image is empty")
        }
        if onShown != nil { await MediaFile.prime(imageData, mimeType: mimeType) }
        // Bigger than one transaction carries (Medium, High): its chunks, as one multi-part photo.
        let chunks = PhotoPolicy.chunks(imageData, forGroup: true)
        if chunks.count > 1 {
            try await sendGroupMediaParts(chunks, to: groupId, mimeType: mimeType, owner: owner, feeScale: feeScale, onShown: onShown)
            return
        }
        let base64 = imageData.base64EncodedString()
        // Deterministic field order (mimeType before content) - see MediaFileEnvelope.
        let jsonString = MediaFileEnvelope.json(
            name: fileName,
            size: imageData.count,
            mimeType: mimeType,
            dataUrlContent: "data:\(mimeType);base64,\(base64)"
        )
        try await sendGroupMessage(jsonString, to: groupId, replyTo: reply, owner: owner, feeScale: feeScale, onShown: onShown)
    }

    /// Sends a voice message to the group - same envelope/reuse rationale as `sendGroupImage`,
    /// sealed as the binary media frame (`groupPlaintextData`).
    func sendGroupAudio(_ audioData: Data, to groupId: String, fileName: String = "voice.webm", mimeType: String = "audio/webm",
                        replyTo reply: GroupMessage? = nil, owner: String? = nil, feeScale: Double = 1) async throws {
        guard !audioData.isEmpty else {
            throw KasiaError.networkError("Audio file is empty")
        }
        let base64 = audioData.base64EncodedString()
        let jsonString = MediaFileEnvelope.json(
            name: fileName,
            size: audioData.count,
            mimeType: mimeType,
            dataUrlContent: "data:\(mimeType);base64,\(base64)"
        )
        try await sendGroupMessage(jsonString, to: groupId, replyTo: reply, owner: owner, feeScale: feeScale)
    }

    // MARK: - Fee estimation

    /// Live "fee: N KAS" preview while composing a group text message - builds the exact real
    /// `gcomm` payload (same crypto as an actual send) rather than a size heuristic, matching
    /// the broadcast-payload fee estimate. Read-only: doesn't touch
    /// `msgCounter` (a throwaway counter value is fine for sizing, since msg_id is a fixed 24
    /// bytes regardless of the counter's value).
    /// `wrapReply: false` sizes the text exactly as given: a long voice note's parts never carry
    /// the reply envelope (`sendGroupVoiceNoteParts`).
    func estimateGroupMessageFee(_ text: String, for groupId: String, feeOverride: UInt64? = nil, wrapReply: Bool = true) async throws -> UInt64 {
        if let feeOverride {
            return feeOverride
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KasiaError.networkError("Message is empty")
        }
        guard let bag = try keychain.loadGroupBag(groupId: groupId),
              let gid = Data(hexString: groupId),
              let groupRootEpoch = Data(hexString: bag.groupRootEpoch),
              let blindingKey = Data(hexString: bag.blindingKey),
              let deviceId = Data(hexString: bag.deviceId) else {
            throw KasiaError.networkError("Missing group secrets - try rejoining this group.")
        }
        guard let wallet = WalletManager.shared.currentWallet, let privateKey = WalletManager.shared.getPrivateKey(),
              let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: wallet.publicAddress) else {
            throw KasiaError.walletNotFound
        }
        let senderXOnlyPub = try schnorrXOnlyPublicKey(from: privateKey)
        let senderId = GroupCipher.deriveSenderId(senderAddress: wallet.publicAddress)
        let msgId = GroupCipher.buildMsgId(deviceId: deviceId, counter: bag.msgCounter + 1)
        // Account for the reply envelope's extra bytes, matching the wrapping `sendGroupMessage` does.
        let estimatedPlaintext: String
        if wrapReply, let reply = reply(in: groupId) {
            estimatedPlaintext = MessageReplyCodec.encode(
                replyToId: reply.txId, replyToSender: reply.senderAddress ?? "",
                replyToPreview: MessageReplyCodec.previewText(for: reply.content), text: trimmed
            )
        } else {
            estimatedPlaintext = trimmed
        }
        let ciphertext = try GroupCipher.encryptMessage(
            plaintextData: Self.groupPlaintextData(for: estimatedPlaintext), groupRootEpoch: groupRootEpoch, groupId: gid, epoch: bag.currentEpoch, senderId: senderId, msgId: msgId
        )
        let aad = GroupCipher.buildMessageAAD(groupId: gid, epoch: bag.currentEpoch, senderId: senderId, msgId: msgId)
        let signature = try GroupCipher.sign(
            GroupCipher.buildMessageSigningPayload(aad: aad, ciphertextWithTag: ciphertext), privateKey: privateKey
        )
        let blindedGroupId = GroupCipher.deriveBlindedGroupId(blindingKey: blindingKey, memberXOnlyPubKey: senderXOnlyPub)
        let payloadString = GroupCipher.buildGroupMessagePayload(
            blindedGroupId: blindedGroupId, epoch: bag.currentEpoch, senderId: senderId, senderPubKey: senderXOnlyPub,
            msgId: msgId, ciphertext: ciphertext, signature: signature
        )
        return KasiaTransactionBuilder.estimatePublicChatFee(
            payload: Data(payloadString.utf8), inputCount: 1, senderScriptPubKey: senderScriptPubKey
        )
    }

    /// The `gcomm` payload size of a voice note of `rawBytes` of WebM, sealed as the binary media
    /// frame (`groupPlaintextData`): 9 bytes of magic and length + ~142 of header JSON (the
    /// `voicePart` tag included) + the raw bytes, +16 tag, as hex, + ~391 of fixed fields.
    func estimatedGroupVoiceWirePayloadSize(rawBytes: Int) -> Int {
        (9 + 142 + rawBytes + 16) * 2 + 391
    }

    /// Fee preview for a group voice note of `rawBytes` of WebM (one part of a long note).
    func estimateGroupVoiceFee(rawBytes: Int) -> UInt64? {
        guard let wallet = WalletManager.shared.currentWallet,
              let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: wallet.publicAddress) else {
            return nil
        }
        return KasiaTransactionBuilder.estimatePublicChatFee(
            payload: Data(count: estimatedGroupVoiceWirePayloadSize(rawBytes: rawBytes)),
            inputCount: 1,
            senderScriptPubKey: senderScriptPubKey
        )
    }

    func sendGroupMessage(_ text: String, to groupId: String, feeOverride: UInt64? = nil, replyTo reply: GroupMessage? = nil, owner: String? = nil,
                          feeScale: Double = 1, onShown: (@MainActor () -> Void)? = nil) async throws {
        guard let shown = try showGroupMessage(text, to: groupId, replyTo: reply, owner: owner) else { return }
        if let onShown {
            onShown()
            // sealing a photo holds the main thread: once the chat has come to rest
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        try await sendShownGroupMessage(shown, feeOverride: feeOverride, feeScale: feeScale)
    }

    /// The first half of a send, done within the tap: the chat draws the emptied text field and the new message in one go
    /// (`SendFlight`). Its keys, sealing and signing take long enough to show as lag, so they come after.
    func showGroupMessage(_ text: String, to groupId: String, replyTo reply: GroupMessage? = nil, owner: String? = nil) throws -> GroupMessage? {
        try ChatService.shared.refuseOtherAccount(owner)
        // If replying, wrap the content in the shared reply envelope (matches
        // ChatService.sendMessage) so the quote survives even if
        // the original message is later pruned.
        let payload: String
        if let reply {
            payload = MessageReplyCodec.encode(
                replyToId: reply.txId, replyToSender: reply.senderAddress ?? "",
                replyToPreview: MessageReplyCodec.previewText(for: reply.content), text: text
            )
        } else {
            payload = text
        }
        #if DEBUG
        if FakeSends.isOn, let wallet = WalletManager.shared.currentWallet {
            let now = Date()
            groupMessages[groupId, default: []].append(GroupMessage(
                id: UUID(), groupId: groupId, txId: "pending_\(UUID().uuidString)", senderAddress: wallet.publicAddress, senderIdHex: "", content: payload,
                timestamp: now, blockTime: Int64(now.timeIntervalSince1970 * 1000), isOutgoing: true, deliveryStatus: .sent
            ))
            if let other = groupMessages[groupId]?.last(where: { !$0.isOutgoing && $0.senderAddress != Self.systemSender })?.senderAddress {
                FakeSends.answer {
                    self.groupMessages[groupId, default: []].append(GroupMessage(
                        id: UUID(), groupId: groupId, txId: "pending_\(UUID().uuidString)", senderAddress: other, senderIdHex: "", content: payload,
                        timestamp: Date(), blockTime: Int64(Date().timeIntervalSince1970 * 1000), isOutgoing: false, deliveryStatus: .sent
                    ))
                }
            }
            return nil
        }
        #endif
        guard let wallet = WalletManager.shared.currentWallet else { throw KasiaError.walletNotFound }
        let now = Date()
        let pending = GroupMessage(
            id: UUID(), groupId: groupId, txId: "pending_\(UUID().uuidString)", senderAddress: wallet.publicAddress,
            senderIdHex: GroupCipher.deriveSenderId(senderAddress: wallet.publicAddress).hexString, content: payload, timestamp: now,
            blockTime: Int64(now.timeIntervalSince1970 * 1000), isOutgoing: true, deliveryStatus: .pending
        )
        // not animated here: the chat flies its bubble in (`SendFlight`)
        groupMessages[groupId, default: []].append(pending)
        return pending
    }

    /// And the rest of it.
    /// A message that wasn't sealed, so nothing was sent or kept: the composer can have it back (audit 2026-12-05 L9).
    struct NotSealedError: LocalizedError {
        let underlying: Error
        var errorDescription: String? { UserFacingError.message(for: underlying) }
    }

    /// Sends shown in the chat go out in the order they were shown, whatever waits before one is sealed (audit
    /// 2026-12-05 L10); other group sends wait for them (`waitForShownSends`).
    private var shownSends: Task<Void, Never>?

    func waitForShownSends() async { await shownSends?.value }

    /// `pause`: sealing holds the main thread for a few frames, so the composer's send waits for the chat to come to rest.
    func sendShownGroupMessage(_ pending: GroupMessage, feeOverride: UInt64? = nil, feeScale: Double = 1, pause: TimeInterval = 0) async throws {
        let before = shownSends
        let turn = Task {
            await before?.value
            if pause > 0 { try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
        }
        shownSends = turn
        await turn.value
        let groupId = pending.groupId
        let prepared: PreparedGroupSend
        do {
            // never sealed or stored as another account's
            guard let address = WalletManager.shared.currentWallet?.publicAddress, address == pending.senderAddress else { throw KasiaError.walletNotFound }
            prepared = try prepareGroupSend(pending.content, to: groupId, shown: pending)
        } catch {
            groupMessages[groupId]?.removeAll { $0.txId == pending.txId }
            throw NotSealedError(underlying: error)
        }
        // the speed priced from the transaction it builds, in its turn (audit 2026-12-08-4 L21)
        try await submitPreparedGroupSend(prepared, feeOverride: feeOverride, feeScale: feeScale)
    }

    /// The bytes a group message is sealed as. A voice note or photo (an `audio/*` or `image/*`
    /// media-file JSON) is the binary media frame since 2026-11-11 (`ContextualMediaFrame`,
    /// MESSAGING.md "In group chats" and "Photos: quality tiers"): raw bytes instead of base64,
    /// about 2 payload bytes per file byte instead of 2.67. Older and other clients can't read it
    /// until they're updated. Everything else stays UTF-8 text.
    static func groupPlaintextData(for content: String) -> Data {
        if VoiceMessageSniff.isVoiceMessage(content) || InlineFileSniff.isImage(content),
           let frame = ContextualMediaFrame.frame(forEnvelope: content) {
            return frame
        }
        return Data(content.utf8)
    }

    /// One group message sealed and on screen as pending, not yet sent.
    /// The fee a send went with, by its pending id, for its retries (audit 2026-12-08 L5).
    private var retryFeeByPending: [String: UInt64] = [:]

    /// A send's speed, kept by its row for retries, priced from each transaction it builds (audit 2026-12-08-4 L16, L21).
    private var retryScaleByPending: [String: Double] = [:]

    private func rememberRetryScale(_ scale: Double, for pendingId: String) -> Double {
        guard scale > 1.0001 else { return retryScaleByPending[pendingId] ?? scale }
        if retryScaleByPending[pendingId] == nil, retryScaleByPending.count >= 500 {
            retryScaleByPending.remove(at: retryScaleByPending.startIndex)
        }
        retryScaleByPending[pendingId] = scale
        return scale
    }

    /// The fee a send's first try had, kept for its retries: room is made before it goes in, never by dropping the one
    /// just set (audit 2026-12-08-3 L2).
    private func rememberRetryFee(_ fee: UInt64?, for pendingId: String) -> UInt64? {
        guard let fee else { return retryFeeByPending[pendingId] }
        if retryFeeByPending[pendingId] == nil, retryFeeByPending.count >= 500 {
            retryFeeByPending.remove(at: retryFeeByPending.startIndex)
        }
        retryFeeByPending[pendingId] = fee
        return fee
    }

    private struct PreparedGroupSend {
        let groupId: String
        let pendingId: String
        let pendingMessage: GroupMessage
        let payload: String
        let payloadString: String
        let senderIdHex: String
        let walletAddress: String
        let privateKey: Data
    }

    /// Seals `payload` under a fresh msg_id and adds its pending row - the first half of a send.
    private func prepareGroupSend(_ payload: String, to groupId: String, timestamp: Date = Date(), shown: GroupMessage? = nil) throws -> PreparedGroupSend {
        guard store.group(id: groupId) != nil else {
            throw KasiaError.networkError("Unknown group.")
        }
        try refuseIfRemoved(from: groupId)
        guard var bag = try keychain.loadGroupBag(groupId: groupId),
              let gid = Data(hexString: groupId),
              let groupRootEpoch = Data(hexString: bag.groupRootEpoch),
              let blindingKey = Data(hexString: bag.blindingKey),
              let deviceId = Data(hexString: bag.deviceId) else {
            throw KasiaError.networkError("Missing group secrets - try rejoining this group.")
        }
        guard let wallet = WalletManager.shared.currentWallet, let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KasiaError.walletNotFound
        }
        let senderXOnlyPub = try schnorrXOnlyPublicKey(from: privateKey)
        let senderId = GroupCipher.deriveSenderId(senderAddress: wallet.publicAddress)

        // Persist the incremented counter BEFORE building/sending - a msg_id must never be
        // reused even if the send itself later fails (spec: "Message ID reuse breaks
        // confidentiality/integrity").
        bag.msgCounter += 1
        let counter = bag.msgCounter
        try keychain.saveGroupBag(bag)

        let msgId = GroupCipher.buildMsgId(deviceId: deviceId, counter: counter)
        let ciphertext = try GroupCipher.encryptMessage(
            plaintextData: Self.groupPlaintextData(for: payload), groupRootEpoch: groupRootEpoch, groupId: gid, epoch: bag.currentEpoch, senderId: senderId, msgId: msgId
        )
        let aad = GroupCipher.buildMessageAAD(groupId: gid, epoch: bag.currentEpoch, senderId: senderId, msgId: msgId)
        let signature = try GroupCipher.sign(
            GroupCipher.buildMessageSigningPayload(aad: aad, ciphertextWithTag: ciphertext), privateKey: privateKey
        )
        let blindedGroupId = GroupCipher.deriveBlindedGroupId(blindingKey: blindingKey, memberXOnlyPubKey: senderXOnlyPub)
        let payloadString = GroupCipher.buildGroupMessagePayload(
            blindedGroupId: blindedGroupId, epoch: bag.currentEpoch, senderId: senderId, senderPubKey: senderXOnlyPub,
            msgId: msgId, ciphertext: ciphertext, signature: signature
        )

        let pendingId = shown?.txId ?? "pending_\(UUID().uuidString)"
        let pendingTimestamp = timestamp
        let pendingMessage = shown ?? GroupMessage(
            id: UUID(), groupId: groupId, txId: pendingId, senderAddress: wallet.publicAddress,
            senderIdHex: senderId.hexString, content: payload, timestamp: pendingTimestamp,
            blockTime: Int64(pendingTimestamp.timeIntervalSince1970 * 1000), isOutgoing: true, deliveryStatus: .pending
        )
        if shown == nil { groupMessages[groupId, default: []].append(pendingMessage) }
        store.insertMessage(
            txId: pendingId, groupId: groupId, senderAddress: wallet.publicAddress, senderIdHex: senderId.hexString,
            epoch: bag.currentEpoch, msgIdHex: msgId.hexString, contentEncrypted: ciphertext,
            blockTime: pendingMessage.blockTime, isOutgoing: true, deliveryStatus: .pending
        )
        return PreparedGroupSend(
            groupId: groupId, pendingId: pendingId, pendingMessage: pendingMessage, payload: payload,
            payloadString: payloadString, senderIdHex: senderId.hexString,
            walletAddress: wallet.publicAddress, privateKey: privateKey
        )
    }

    /// Sends a prepared message through the outgoing queue and settles its row - the second half.
    private func submitPreparedGroupSend(_ prepared: PreparedGroupSend, feeOverride: UInt64? = nil, feeScale: Double = 1) async throws {
        let groupId = prepared.groupId
        let pendingId = prepared.pendingId
        let pendingMessage = prepared.pendingMessage
        // a retry keeps the fee or speed its first try had (audit 2026-12-08 L5)
        let feeOverride = rememberRetryFee(feeOverride, for: pendingId)
        let feeScale = rememberRetryScale(feeScale, for: pendingId)
        do {
            let realTxId = try await ChatService.shared.enqueueOutgoingTxOperation { [weak self] in
                try await self?.sendSelfStashPayload(prepared.payloadString, from: prepared.walletAddress, privateKey: prepared.privateKey,
                                                     feeOverride: feeOverride, feeScale: feeScale) ?? ""
            }
            retryFeeByPending[pendingId] = nil
            retryScaleByPending[pendingId] = nil
            store.resolvePendingMessage(pendingId: pendingId, realId: realTxId, blockTime: pendingMessage.blockTime)
            if let index = groupMessages[groupId]?.firstIndex(where: { $0.txId == pendingId }) {
                groupMessages[groupId]?[index] = GroupMessage(
                    id: pendingMessage.id, groupId: groupId, txId: realTxId, senderAddress: prepared.walletAddress,
                    senderIdHex: prepared.senderIdHex, content: prepared.payload, timestamp: pendingMessage.timestamp,
                    blockTime: pendingMessage.blockTime, isOutgoing: true, deliveryStatus: .sent
                )
            }
            // The message just got its real txId - share it with the notification extension so a
            // reaction to it counts as personal under "Only Notify if I'm Mentioned".
            Self.syncOwnSendsForExtension()
        } catch let error as GroupSendAccountChangedError {
            // Another account's store is open now: the row stays with its own account, where the
            // next launch fails it (`settlePendingMessages`).
            throw error
        } catch {
            // An unknown outcome may have landed: Not confirmed, no Retry, until its copy arrives.
            let status: ChatMessage.DeliveryStatus = error is SendOutcomeUnknownError ? .warning : .failed
            markPreparedGroupSend(prepared, status: status)
            throw error
        }
    }

    private func markPreparedGroupSend(_ prepared: PreparedGroupSend, status: ChatMessage.DeliveryStatus) {
        store.markMessageFailed(pendingId: prepared.pendingId, status: status)
        if let index = groupMessages[prepared.groupId]?.firstIndex(where: { $0.txId == prepared.pendingId }) {
            groupMessages[prepared.groupId]?[index].deliveryStatus = status
        }
    }

    /// A long on-chain voice note in a group (MESSAGING.md, "Long voice notes (multi-part)"):
    /// each of `parts` is a complete WebM-Opus file of at most 9.8 s, sent as its own ordinary
    /// group voice message whose media-file JSON carries the `voicePart` tag - so an old client
    /// shows N notes in order and this app shows one.
    ///
    /// - The balance is checked for ALL parts before anything goes out.
    /// - Every part is sealed and on screen as pending up front, then they go through the
    ///   outgoing queue one after another, so each spends the previous one's change.
    /// - A part that fails stops the rest: they are marked failed too, and Retry on the bubble
    ///   resends only the failed parts (`retryGroupVoiceNoteParts`).
    /// - No reply envelope on the parts (it would push a part past what one transaction holds);
    ///   a reply being composed is dropped, as after any send.
    func sendGroupVoiceNoteParts(_ parts: [Data], to groupId: String, mimeType: String = "audio/webm", owner: String? = nil,
                                 feeScale: Double = 1) async throws {
        try await sendGroupMediaParts(parts, to: groupId, mimeType: mimeType, owner: owner, feeScale: feeScale)
    }

    /// The parts of one long voice note or one multi-part photo (`mediaPart` tag on JPEG
    /// chunks; MESSAGING.md "Photos: quality tiers and multi-part photos"), sent as described on
    /// `sendGroupVoiceNoteParts`.
    func sendGroupMediaParts(_ parts: [Data], to groupId: String, mimeType: String, owner: String? = nil,
                             feeScale: Double = 1, onShown: (@MainActor () -> Void)? = nil) async throws {
        try ChatService.shared.refuseOtherAccount(owner)
        guard parts.count >= 2, parts.count <= VoicePartTag.maxParts, !parts.contains(where: \.isEmpty) else {
            throw KasiaError.networkError("Audio file is empty")
        }
        let isPhoto = mimeType.lowercased().hasPrefix("image/")
        let noteId = VoicePartTag.newGroupId()
        var contents: [String] = []
        for (offset, data) in parts.enumerated() {
            guard let tag = VoicePartTag(id: noteId, index: offset + 1, count: parts.count) else {
                throw KasiaError.networkError("Audio file is empty")
            }
            contents.append(MediaFileEnvelope.json(
                name: isPhoto ? MediaPartName.photo(index: tag.index, count: tag.count, mimeType: mimeType) : tag.fileName,
                size: data.count,
                mimeType: mimeType,
                dataUrlContent: "data:\(mimeType);base64,\(data.base64EncodedString())",
                voicePart: isPhoto ? nil : tag,
                mediaPart: isPhoto ? tag : nil
            ))
        }

        // The whole note first, before a single part goes out.
        do {
            try await ensureSufficientBalanceForGroupParts(contents, groupId: groupId, feeScale: feeScale)
        } catch {
            let chatService = ChatService.shared
            if chatService.isNoConfirmedInputsError(error) {
                AppLog.log("[GroupChatService] Voice note precheck deferred: %@", error.localizedDescription)
            } else if chatService.shouldBypassBalancePrecheck(error) {
                AppLog.log("[GroupChatService] Voice note balance precheck unavailable, continuing send: %@", error.localizedDescription)
            } else {
                throw error
            }
        }
        // the check took a while: never this account's parts in another's group (audit 2026-12-05 M5)
        try ChatService.shared.refuseOtherAccount(owner)
        await waitForShownSends()

        guard let wallet = WalletManager.shared.currentWallet else { throw KasiaError.walletNotFound }
        guard try keychain.loadGroupBag(groupId: groupId) != nil else {
            throw KasiaError.networkError("Missing group secrets - try rejoining this group.")
        }
        // The whole of it on screen at once, then sealed behind its bubble: each part's sealing takes a moment, and the chat
        // keeps moving between them.
        let start = Date()
        let senderIdHex = GroupCipher.deriveSenderId(senderAddress: wallet.publicAddress).hexString
        let shown = contents.enumerated().map { offset, content in
            let timestamp = start.addingTimeInterval(Double(offset) / 1000)
            return GroupMessage(
                id: UUID(), groupId: groupId, txId: "pending_\(UUID().uuidString)", senderAddress: wallet.publicAddress, senderIdHex: senderIdHex,
                content: content, timestamp: timestamp, blockTime: Int64(timestamp.timeIntervalSince1970 * 1000), isOutgoing: true, deliveryStatus: .pending
            )
        }
        groupMessages[groupId, default: []].append(contentsOf: shown)
        if let onShown {
            onShown()
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        var prepared: [PreparedGroupSend] = []
        do {
            for message in shown {
                guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { throw KasiaError.walletNotFound }
                prepared.append(try prepareGroupSend(message.content, to: groupId, shown: message))
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        } catch {
            for part in prepared { markPreparedGroupSend(part, status: .failed) }
            // never sealed, so never stored: nothing of them stays
            let sealed = Set(prepared.map(\.pendingId))
            let unsealed = Set(shown.map(\.txId)).subtracting(sealed)
            groupMessages[groupId]?.removeAll { unsealed.contains($0.txId) }
            throw error
        }

        // every part's fee kept by its row now: parts after one that fails are retried at the speed too (audit 2026-12-08-3 L3)
        for part in prepared { _ = rememberRetryScale(feeScale, for: part.pendingId) }
        for (offset, part) in prepared.enumerated() {
            do {
                try await submitPreparedGroupSend(part, feeScale: feeScale)
            } catch {
                // The rest never went: failed too, so one Retry resends them in order. Not after
                // an account switch: their rows aren't in the store that's open now.
                if !(error is GroupSendAccountChangedError) {
                    for rest in prepared[(offset + 1)...] {
                        markPreparedGroupSend(rest, status: .failed)
                    }
                }
                throw error
            }
        }
    }

    /// Retry on a long voice note's bubble: only its failed parts, in index order, one after
    /// another. Stops at the first that fails again, and the parts after it stay failed.
    ///
    /// - The parts are read live, not from the copies the bubble passed: a part a Retry
    ///   already sent is no longer failed and isn't sent twice.
    /// - Every one goes Sending before the first goes out, so the bubble shows Sending for the
    ///   whole Retry (any failed part shows Failed) and a second tap finds nothing to resend.
    /// - A second Retry while one runs does nothing (`retryingGroupMessageIds`).
    func retryGroupVoiceNoteParts(_ failedParts: [GroupMessage]) async throws {
        let ids = failedParts.filter(\.isOutgoing).map(\.id)
        guard !ids.contains(where: { retryingGroupMessageIds.contains($0) }) else { return }
        let live = failedParts.compactMap { liveFailedOutgoingRow(like: $0) }
        guard !live.isEmpty else { return }
        retryingGroupMessageIds.formUnion(live.map(\.id))
        defer { retryingGroupMessageIds.subtract(live.map(\.id)) }
        for part in live { setOutgoingRowStatus(part, .pending) }

        let ownerAddress = WalletManager.shared.currentWallet?.publicAddress
        for (offset, part) in live.enumerated() {
            do {
                try await resendGroupMessage(part, ownerAddress: ownerAddress)
            } catch {
                if !(error is GroupSendAccountChangedError) {
                    for rest in live[(offset + 1)...] { setOutgoingRowStatus(rest, .failed) }
                }
                throw error
            }
        }
    }

    /// Group messages being resent right now, so a second Retry tap is a no-op.
    private var retryingGroupMessageIds: Set<UUID> = []

    /// The in-memory row `message` stands for, if it is still an outgoing failed send under the
    /// same `pending_…` txId. Nil once it was sent, deleted or is being resent.
    private func liveFailedOutgoingRow(like message: GroupMessage) -> GroupMessage? {
        guard message.isOutgoing,
              let row = groupMessages[message.groupId]?.first(where: { $0.id == message.id }),
              row.txId == message.txId, row.isOutgoing, row.deliveryStatus == .failed else { return nil }
        return row
    }

    /// One outgoing row's status, on screen and in the store (keyed by its `pending_…` txId).
    private func setOutgoingRowStatus(_ message: GroupMessage, _ status: ChatMessage.DeliveryStatus) {
        store.markMessageFailed(pendingId: message.txId, status: status)
        if let index = groupMessages[message.groupId]?.firstIndex(where: { $0.id == message.id }) {
            groupMessages[message.groupId]?[index].deliveryStatus = status
        }
    }

    /// What all of a long note's parts cost together, against the coins there are, leaving the
    /// dust threshold over so the last part still has a change output to stand on.
    private func ensureSufficientBalanceForGroupParts(_ contents: [String], groupId: String, feeScale: Double = 1) async throws {
        guard let wallet = WalletManager.shared.currentWallet else {
            throw KasiaError.walletNotFound
        }
        let chatService = ChatService.shared
        var totalFee: UInt64 = 0
        for content in contents {
            let fee = try await estimateGroupMessageFee(content, for: groupId, wrapReply: false)
            // at the speed the parts go at (audit 2026-12-08 M5)
            totalFee = chatService.addSompiSafely(totalFee, FeeSpeed.scaled(fee, feeScale))
        }
        // a node's answer: an empty REST one is "No Kaspa node answered", never "add KAS" (audit 2026-12-08-6 L10)
        let utxos = await chatService.ripened(try await chatService.nodeAnsweredUtxos([wallet.publicAddress]))
        let available = chatService.prepareMessageUtxos(confirmed: utxos)
            .reduce(UInt64(0)) { chatService.addSompiSafely($0, $1.amount) }
        guard available > 0 else {
            throw chatService.noSpendableError(utxos)
        }
        let required = chatService.addSompiSafely(totalFee, KasiaTransactionBuilder.dustThreshold)
        guard available >= required else {
            throw chatService.formatInsufficientBalanceError(plannedSpendSompi: required, availableSompi: available)
        }
    }

    /// Re-sends a previously-failed group message IN PLACE - it reuses the existing failed row (its
    /// stable `id` and `pending_…` txId) rather than inserting a new one, so Retry never duplicates
    /// the message. `message.content` is already the final payload (reply envelope included if it
    /// was a reply), so it's re-encrypted as-is under a fresh msg_id (reusing a msg_id is forbidden;
    /// the message's identity is unchanged).
    ///
    /// The row is read live and goes Sending at once, so a second tap (or a tap on a copy the
    /// screen still shows as failed) finds nothing to resend.
    func retryGroupMessage(_ message: GroupMessage) async throws {
        guard !retryingGroupMessageIds.contains(message.id),
              let row = liveFailedOutgoingRow(like: message) else { return }
        retryingGroupMessageIds.insert(row.id)
        defer { retryingGroupMessageIds.remove(row.id) }
        setOutgoingRowStatus(row, .pending)
        try await resendGroupMessage(row, ownerAddress: WalletManager.shared.currentWallet?.publicAddress)
    }

    /// The resend itself, for a row already marked Sending. A failure marks it failed again (or
    /// Not confirmed when the outcome is unknown), unless the account changed: its row is not
    /// in this account's store, and the next launch settles it.
    private func resendGroupMessage(_ message: GroupMessage, ownerAddress: String?) async throws {
        let groupId = message.groupId
        do {
            try await resendGroupMessageSealed(message, ownerAddress: ownerAddress)
        } catch {
            // Thrown before the queue (missing secrets, no wallet): failed again, as it was.
            if !(error is GroupSendAccountChangedError),
               groupMessages[groupId]?.first(where: { $0.id == message.id })?.deliveryStatus == .pending {
                setOutgoingRowStatus(message, .failed)
            }
            throw error
        }
    }

    private func resendGroupMessageSealed(_ message: GroupMessage, ownerAddress: String?) async throws {
        let groupId = message.groupId
        // Each part of a long note is resent at its own turn: never under an account switched to
        // since the Retry was tapped.
        guard let ownerAddress, WalletManager.shared.currentWallet?.publicAddress == ownerAddress,
              currentWalletAddress == ownerAddress else {
            throw GroupSendAccountChangedError()
        }
        guard store.group(id: groupId) != nil else {
            throw KasiaError.networkError("Unknown group.")
        }
        try refuseIfRemoved(from: groupId)
        guard var bag = try keychain.loadGroupBag(groupId: groupId),
              let gid = Data(hexString: groupId),
              let groupRootEpoch = Data(hexString: bag.groupRootEpoch),
              let blindingKey = Data(hexString: bag.blindingKey),
              let deviceId = Data(hexString: bag.deviceId) else {
            throw KasiaError.networkError("Missing group secrets - try rejoining this group.")
        }
        guard let wallet = WalletManager.shared.currentWallet, let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KasiaError.walletNotFound
        }
        let senderXOnlyPub = try schnorrXOnlyPublicKey(from: privateKey)
        let senderId = GroupCipher.deriveSenderId(senderAddress: wallet.publicAddress)
        let payload = message.content

        // Fresh msg_id/counter for the resend (msg_id reuse is forbidden), even though the message
        // identity/row is unchanged.
        bag.msgCounter += 1
        let counter = bag.msgCounter
        try keychain.saveGroupBag(bag)

        let msgId = GroupCipher.buildMsgId(deviceId: deviceId, counter: counter)
        let ciphertext = try GroupCipher.encryptMessage(
            plaintextData: Self.groupPlaintextData(for: payload), groupRootEpoch: groupRootEpoch, groupId: gid, epoch: bag.currentEpoch, senderId: senderId, msgId: msgId
        )
        let aad = GroupCipher.buildMessageAAD(groupId: gid, epoch: bag.currentEpoch, senderId: senderId, msgId: msgId)
        let signature = try GroupCipher.sign(
            GroupCipher.buildMessageSigningPayload(aad: aad, ciphertextWithTag: ciphertext), privateKey: privateKey
        )
        let blindedGroupId = GroupCipher.deriveBlindedGroupId(blindingKey: blindingKey, memberXOnlyPubKey: senderXOnlyPub)
        let payloadString = GroupCipher.buildGroupMessagePayload(
            blindedGroupId: blindedGroupId, epoch: bag.currentEpoch, senderId: senderId, senderPubKey: senderXOnlyPub,
            msgId: msgId, ciphertext: ciphertext, signature: signature
        )

        // The failed row's own id is its `pending_…` txId (it never got a real one). Reuse it: the
        // caller already flipped it back to pending; resolve/fail the SAME row - no insert.
        let pendingId = message.txId
        // the row is what this try sends, so its delivered copy settles it (audit 2026-12-08-3 M12)
        store.resealPendingMessage(pendingId: pendingId, epoch: bag.currentEpoch, msgIdHex: msgId.hexString, contentEncrypted: ciphertext)
        // the fee its first try had: a Priority part is retried at Priority (audit 2026-12-08-2 M2)
        let feeOverride = retryFeeByPending[pendingId]
        let feeScale = retryScaleByPending[pendingId] ?? 1

        do {
            let realTxId = try await ChatService.shared.enqueueOutgoingTxOperation { [weak self] in
                try await self?.sendSelfStashPayload(payloadString, from: wallet.publicAddress, privateKey: privateKey,
                                                     feeOverride: feeOverride, feeScale: feeScale) ?? ""
            }
            retryFeeByPending[pendingId] = nil
            retryScaleByPending[pendingId] = nil
            store.resolvePendingMessage(pendingId: pendingId, realId: realTxId, blockTime: message.blockTime)
            if let index = groupMessages[groupId]?.firstIndex(where: { $0.id == message.id }) {
                groupMessages[groupId]?[index] = GroupMessage(
                    id: message.id, groupId: groupId, txId: realTxId, senderAddress: wallet.publicAddress,
                    senderIdHex: senderId.hexString, content: payload, timestamp: message.timestamp,
                    blockTime: message.blockTime, isOutgoing: true, deliveryStatus: .sent
                )
            }
            // Same as sendGroupMessage: the retried message now has a real txId to share.
            Self.syncOwnSendsForExtension()
        } catch let error as GroupSendAccountChangedError {
            // Another account's store is open now: leave the row for the next launch to settle.
            throw error
        } catch {
            let status: ChatMessage.DeliveryStatus = error is SendOutcomeUnknownError ? .warning : .failed
            store.markMessageFailed(pendingId: pendingId, status: status)
            if let index = groupMessages[groupId]?.firstIndex(where: { $0.id == message.id }) {
                groupMessages[groupId]?[index].deliveryStatus = status
            }
            throw error
        }
    }

    /// Reacts to `targetTxId` with `emoji` ("add"), or removes this wallet's existing reaction on
    /// it ("remove"). Unlike `sendGroupMessage`, this never creates a visible pending bubble - the
    /// reaction is applied to the local reactions store immediately (optimistic UI) and the
    /// actual send reuses the exact same single self-stash broadcast `sendGroupMessage` uses,
    /// which already reaches every member via the shared group root key - no per-member fan-out
    /// needed.
    func sendGroupReaction(targetTxId: String, groupId: String, emoji: String, action: String) async throws {
        await waitForShownSends()
        try refuseIfRemoved(from: groupId)
        guard var bag = try keychain.loadGroupBag(groupId: groupId),
              let gid = Data(hexString: groupId),
              let groupRootEpoch = Data(hexString: bag.groupRootEpoch),
              let blindingKey = Data(hexString: bag.blindingKey),
              let deviceId = Data(hexString: bag.deviceId) else {
            throw KasiaError.networkError("Missing group secrets - try rejoining this group.")
        }
        guard let wallet = WalletManager.shared.currentWallet, let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KasiaError.walletNotFound
        }
        let senderXOnlyPub = try schnorrXOnlyPublicKey(from: privateKey)
        let senderId = GroupCipher.deriveSenderId(senderAddress: wallet.publicAddress)
        let payload = MessageReactionCodec.encode(targetTxId: targetTxId, emoji: emoji, action: action)

        if action == "add" {
            // Optimistically pending (no icon) - flips to sent (green checkmark) on submit, or
            // failed (red error + Retry) if the send doesn't go through.
            applyLocalGroupReaction(targetTxId: targetTxId, groupId: groupId, reactorAddress: wallet.publicAddress, emoji: emoji, deliveryStatus: .pending)
            store.upsertGroupReaction(targetTxId: targetTxId, groupId: groupId, reactorAddress: wallet.publicAddress, emoji: emoji, reactionTxId: nil, blockTime: Int64(Date().timeIntervalSince1970 * 1000), deliveryStatus: "pending")
        } else {
            removeLocalGroupReaction(targetTxId: targetTxId, groupId: groupId, reactorAddress: wallet.publicAddress)
            store.removeGroupReaction(targetTxId: targetTxId, reactorAddress: wallet.publicAddress)
        }

        bag.msgCounter += 1
        let counter = bag.msgCounter
        try keychain.saveGroupBag(bag)

        let msgId = GroupCipher.buildMsgId(deviceId: deviceId, counter: counter)
        let ciphertext = try GroupCipher.encryptMessage(
            plaintext: payload, groupRootEpoch: groupRootEpoch, groupId: gid, epoch: bag.currentEpoch, senderId: senderId, msgId: msgId
        )
        let aad = GroupCipher.buildMessageAAD(groupId: gid, epoch: bag.currentEpoch, senderId: senderId, msgId: msgId)
        let signature = try GroupCipher.sign(
            GroupCipher.buildMessageSigningPayload(aad: aad, ciphertextWithTag: ciphertext), privateKey: privateKey
        )
        let blindedGroupId = GroupCipher.deriveBlindedGroupId(blindingKey: blindingKey, memberXOnlyPubKey: senderXOnlyPub)
        let payloadString = GroupCipher.buildGroupMessagePayload(
            blindedGroupId: blindedGroupId, epoch: bag.currentEpoch, senderId: senderId, senderPubKey: senderXOnlyPub,
            msgId: msgId, ciphertext: ciphertext, signature: signature
        )

        do {
            let realTxId = try await ChatService.shared.enqueueOutgoingTxOperation { [weak self] in
                try await self?.sendSelfStashPayload(payloadString, from: wallet.publicAddress, privateKey: privateKey) ?? ""
            }
            if action == "add" {
                // Success flips pending -> sent (green checkmark) and clears any prior failed flag.
                applyLocalGroupReaction(targetTxId: targetTxId, groupId: groupId, reactorAddress: wallet.publicAddress, emoji: emoji, deliveryStatus: .sent)
                store.upsertGroupReaction(targetTxId: targetTxId, groupId: groupId, reactorAddress: wallet.publicAddress, emoji: emoji, reactionTxId: realTxId, blockTime: Int64(Date().timeIntervalSince1970 * 1000), deliveryStatus: nil, failedAction: nil)
            }
        } catch let error as GroupSendAccountChangedError {
            // Signed in as someone else now: nothing of this reaction belongs in their store.
            throw error
        } catch let unknown as SendOutcomeUnknownError {
            // It may have gone out: left as it is, as in public chats, with no Retry that could pay twice. Its copy from
            // the chain settles it.
            throw unknown
        } catch {
            // The reaction tx failed to send. Flag it failed so the pill shows the red error icon and
            // a "Retry" appears under the message. A failed "remove" restores the optimistically-
            // deleted reaction (marked failed) so it isn't silently lost; Retry re-attempts the change.
            applyLocalGroupReaction(targetTxId: targetTxId, groupId: groupId, reactorAddress: wallet.publicAddress, emoji: emoji, deliveryStatus: .failed, failedAction: action)
            store.upsertGroupReaction(targetTxId: targetTxId, groupId: groupId, reactorAddress: wallet.publicAddress, emoji: emoji, reactionTxId: nil, blockTime: Int64(Date().timeIntervalSince1970 * 1000), deliveryStatus: "failed", failedAction: action)
            throw error
        }
    }

    /// Re-attempts a group reaction whose send previously failed. `action` is the failed reaction's
    /// stored `failedAction` ("add"/"remove"). Delegates to `sendGroupReaction`, which clears the
    /// failed flag optimistically and re-flags it only if this attempt fails too.
    func retryGroupReaction(targetTxId: String, groupId: String, emoji: String, action: String) async throws {
        try await sendGroupReaction(targetTxId: targetTxId, groupId: groupId, emoji: emoji, action: action)
    }

    /// Edits one of this wallet's own text messages in a group: applied locally at once
    /// (pending), then sent as an edit envelope in a group-encrypted message exactly like a
    /// reaction - one transaction, no new bubble. Sent or failed follow.
    func sendGroupEdit(targetTxId: String, groupId: String, text: String) async throws {
        await waitForShownSends()
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        try refuseIfRemoved(from: groupId)
        guard var bag = try keychain.loadGroupBag(groupId: groupId),
              let gid = Data(hexString: groupId),
              let groupRootEpoch = Data(hexString: bag.groupRootEpoch),
              let blindingKey = Data(hexString: bag.blindingKey),
              let deviceId = Data(hexString: bag.deviceId) else {
            throw KasiaError.networkError("Missing group secrets - try rejoining this group.")
        }
        guard let wallet = WalletManager.shared.currentWallet, let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KasiaError.walletNotFound
        }
        if editing(in: groupId)?.txId == targetTxId { editingMessage = nil }
        let senderXOnlyPub = try schnorrXOnlyPublicKey(from: privateKey)
        let senderId = GroupCipher.deriveSenderId(senderAddress: wallet.publicAddress)
        let payload = MessageEditCodec.encode(targetTxId: targetTxId, text: clean)
        let now = Int64(Date().timeIntervalSince1970 * 1000)

        bag.msgCounter += 1
        let counter = bag.msgCounter
        try keychain.saveGroupBag(bag)

        let msgId = GroupCipher.buildMsgId(deviceId: deviceId, counter: counter)
        let ciphertext = try GroupCipher.encryptMessage(
            plaintext: payload, groupRootEpoch: groupRootEpoch, groupId: gid, epoch: bag.currentEpoch, senderId: senderId, msgId: msgId
        )
        let aad = GroupCipher.buildMessageAAD(groupId: gid, epoch: bag.currentEpoch, senderId: senderId, msgId: msgId)
        let signature = try GroupCipher.sign(
            GroupCipher.buildMessageSigningPayload(aad: aad, ciphertextWithTag: ciphertext), privateKey: privateKey
        )
        let blindedGroupId = GroupCipher.deriveBlindedGroupId(blindingKey: blindingKey, memberXOnlyPubKey: senderXOnlyPub)
        let payloadString = GroupCipher.buildGroupMessagePayload(
            blindedGroupId: blindedGroupId, epoch: bag.currentEpoch, senderId: senderId, senderPubKey: senderXOnlyPub,
            msgId: msgId, ciphertext: ciphertext, signature: signature
        )

        // shown once it's sealed: what threw above left it Sending for good
        outgoingEdits.begin(targetTxId, at: now, shown: editsByGroupId[groupId]?[targetTxId])
        applyLocalGroupEdit(MessageEditSnapshot(targetTxId: targetTxId, text: clean, editTxId: nil, blockTime: now, deliveryStatus: .pending), groupId: groupId)
        store.upsertGroupEdit(targetTxId: targetTxId, groupId: groupId, text: clean, editTxId: nil, blockTime: now, deliveryStatus: "pending")

        do {
            let realTxId = try await ChatService.shared.enqueueOutgoingTxOperation { [weak self] in
                try await self?.sendSelfStashPayload(payloadString, from: wallet.publicAddress, privateKey: privateKey) ?? ""
            }
            guard currentWalletAddress == wallet.publicAddress else { return }
            let sent = MessageEditSnapshot(targetTxId: targetTxId, text: clean, editTxId: realTxId, blockTime: now, deliveryStatus: .sent)
            outgoingEdits.went(sent, at: now)
            applyLocalGroupEdit(sent, groupId: groupId)
            store.upsertGroupEdit(targetTxId: targetTxId, groupId: groupId, text: clean, editTxId: realTxId, blockTime: now, deliveryStatus: nil)
        } catch let error as GroupSendAccountChangedError {
            throw error
        } catch let unknown as SendOutcomeUnknownError {
            // It may have landed: "Not confirmed" with no Retry, which could pay twice. Its copy from the chain settles it.
            guard currentWalletAddress == wallet.publicAddress else { throw unknown }
            let maybe = MessageEditSnapshot(targetTxId: targetTxId, text: clean, editTxId: unknown.txId.isEmpty ? nil : unknown.txId,
                                            blockTime: now, deliveryStatus: .warning)
            outgoingEdits.went(maybe, at: now)
            applyLocalGroupEdit(maybe, groupId: groupId)
            store.upsertGroupEdit(targetTxId: targetTxId, groupId: groupId, text: clean, editTxId: maybe.editTxId, blockTime: now, deliveryStatus: "warning")
            throw unknown
        } catch {
            // Never sent: the message goes back to what it read, and the text waits for Retry (audit 2026-12-31 M1).
            guard currentWalletAddress == wallet.publicAddress else { throw error }
            let outcome = outgoingEdits.neverLeft(targetTxId, text: clean, at: now)
            if outcome.goesBack {
                if let shown = editsByGroupId[groupId]?[targetTxId], shown.deliveryStatus == .pending, shown.blockTime == now {
                    editsByGroupId[groupId]?[targetTxId] = outcome.to
                }
                store.restoreGroupEdit(targetTxId: targetTxId, madeAt: now, to: outcome.to)
            }
            throw error
        }
    }

    /// Shared self-stash send primitive for gcomm/gctl payloads - mirrors
    /// the original public-room sender's UTXO fetch/reserve/submit sequence exactly,
    /// reusing `ChatService`'s shared UTXO reservation state so group sends can't race with
    /// 1:1 sends for the same UTXOs.
    private func sendSelfStashPayload(_ payloadString: String, from address: String, privateKey: Data, feeOverride: UInt64? = nil,
                                      feeScale: Double = 1) async throws -> String {
        // Runs at the send's turn in the outgoing queue, which can be well after it was sealed: a
        // queued group send never goes out once another account is signed in (Log Out, Delete
        // Account or a switch since), as 1:1's `refuseIfAccountChanged`.
        guard WalletManager.shared.currentWallet?.publicAddress == address,
              currentWalletAddress == address else {
            AppLog.log("[GroupChatService] Refused a queued group send: the account changed")
            throw GroupSendAccountChangedError()
        }
        let chatService = ChatService.shared
        // the REST API alone, empty or not: "No Kaspa node answered", never "not enough KAS" (audit 2026-12-08-5 L9)
        let freshUtxos = await chatService.ripened(try await chatService.nodeAnsweredUtxos([address]))
        let candidateUtxos = chatService.prepareMessageUtxos(confirmed: freshUtxos)
        guard !candidateUtxos.isEmpty else {
            throw chatService.noSpendableError(freshUtxos)
        }

        // a speed: this transaction's own fee times it (audit 2026-12-08-4 L21: a one-input estimate lost it on more inputs)
        var feeOverride = feeOverride
        if feeOverride == nil, feeScale > 1.0001 {
            let plain = try KasiaTransactionBuilder.buildGroupPayloadTx(
                from: address, payloadString: payloadString, senderPrivateKey: privateKey, utxos: candidateUtxos, feeOverride: nil
            )
            let inputs = chatService.spentMessageUtxos(from: plain, candidates: candidateUtxos).reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            let outputs = plain.outputs.reduce(UInt64(0)) { $0.addingSaturated($1.value) }
            if inputs > outputs { feeOverride = FeeSpeed.scaled(inputs - outputs, feeScale) }
        }
        let tx = try KasiaTransactionBuilder.buildGroupPayloadTx(
            from: address, payloadString: payloadString, senderPrivateKey: privateKey, utxos: candidateUtxos, feeOverride: feeOverride
        )
        let spentUtxos = chatService.spentMessageUtxos(from: tx, candidates: candidateUtxos)
        let usesUnconfirmedInputs = spentUtxos.contains { $0.blockDaaScore == 0 }

        do {
            let txId: String
            do {
                let (t, _) = try await NodePoolService.shared.submitTransaction(tx, allowOrphan: usesUnconfirmedInputs)
                txId = t
            } catch {
                // A hedged submit can land on a node that briefly lags the DAG tip and rejects a tx
                // spending an input we believe is confirmed as an orphan ("...orphan is disallowed").
                // Retry once tolerating orphan — the node parks it until the parent propagates
                // (sub-second) — rather than surfacing kaspad's raw rejection with no recovery. This
                // is the same recovery the 1:1/Android send paths use; the group path lacked it.
                if !usesUnconfirmedInputs, Self.isOrphanRejection(error) {
                    let (t, _) = try await NodePoolService.shared.submitTransaction(tx, allowOrphan: true)
                    txId = t
                } else {
                    throw error
                }
            }
            chatService.reserveMessageOutpoints(spentUtxos)
            chatService.consumePendingUtxos(spentUtxos)
            if let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: address) {
                chatService.addPendingOutputs(from: tx, txId: txId, senderScriptPubKey: senderScriptPubKey)
            }
            return txId
        } catch {
            chatService.releaseMessageOutpoints()
            // Never surface kaspad's raw "...orphan is disallowed" text — map it to a friendly,
            // actionable message (the send can simply be retried once the parent settles).
            if Self.isOrphanRejection(error) {
                throw KasiaError.networkError("The network is still confirming your last message. Please try again in a moment.")
            }
            throw error
        }
    }

    /// True when a submit was rejected as an orphan (parent not yet seen by the submitting node).
    nonisolated static func isOrphanRejection(_ error: Error) -> Bool {
        return error.localizedDescription.lowercased().contains("orphan")
    }

    // MARK: - Control message send (gctl_root / gctl_epoch)

    private func sendRootControlMessage(group: GroupChat, bag: GroupBag, to recipientAddress: String, privateKey: Data) async throws {
        guard let gid = Data(hexString: group.id),
              let groupRootEpoch = Data(hexString: bag.groupRootEpoch),
              let blindingKey = Data(hexString: bag.blindingKey),
              let adminXOnlyPub = Data(hexString: group.adminXOnlyPubKeyHex),
              let recipientPublicKey = KaspaAddress.publicKey(from: recipientAddress),
              let wallet = WalletManager.shared.currentWallet else {
            throw KasiaError.invalidAddress
        }
        let rootPayload = try GroupCipher.buildSignedRootPayload(
            groupId: gid, epoch: bag.currentEpoch, groupRootEpoch: groupRootEpoch, blindingKey: blindingKey,
            adminSigningPub: adminXOnlyPub, members: group.members.map { $0.address }, name: group.name,
            rosterVersion: nextRosterVersion(groupId: group.id), adminPrivateKey: privateKey
        )
        let json = try JSONEncoder().encode(rootPayload)
        try await sendControlPayload(json, to: recipientPublicKey, from: wallet.publicAddress, privateKey: privateKey, group: group.id)
    }

    /// Self-addressed recovery copy carrying the group seed (ECIES-encrypted to our own key, so
    /// members never see it). A seedless re-import of this wallet rediscovers the group via the
    /// by-recipient control scan and rebuilds it as admin. Marks selfInviteEpoch on the bag.
    private func sendSelfRootControlMessage(group: GroupChat, bag: GroupBag, privateKey: Data) async throws {
        guard let gid = Data(hexString: group.id),
              let groupRootEpoch = Data(hexString: bag.groupRootEpoch),
              let blindingKey = Data(hexString: bag.blindingKey),
              let seedHex = bag.groupSeed, let groupSeed = Data(hexString: seedHex),
              let adminXOnlyPub = Data(hexString: group.adminXOnlyPubKeyHex),
              let wallet = WalletManager.shared.currentWallet,
              let selfPublicKey = KaspaAddress.publicKey(from: wallet.publicAddress) else {
            throw KasiaError.invalidAddress
        }
        let rosterVersion = nextRosterVersion(groupId: group.id)
        let rootPayload = try GroupCipher.buildSignedRootPayload(
            groupId: gid, epoch: bag.currentEpoch, groupRootEpoch: groupRootEpoch, blindingKey: blindingKey,
            adminSigningPub: adminXOnlyPub, members: group.members.map { $0.address }, name: group.name,
            rosterVersion: rosterVersion, adminPrivateKey: privateKey, groupSeed: groupSeed
        )
        let json = try JSONEncoder().encode(rootPayload)
        try await sendControlPayload(json, to: selfPublicKey, from: wallet.publicAddress, privateKey: privateKey, group: group.id)
        // A fresh read, not the caller's copy: a group message sent while this was on its way raised
        // the message counter, and writing the older counter back would reuse a message id (and
        // its nonce) under the same epoch key.
        var updated = (try? keychain.loadGroupBag(groupId: group.id)) ?? bag
        if updated.currentEpoch == bag.currentEpoch {
            updated.selfInviteEpoch = bag.currentEpoch
        }
        updated.rosterVersion = max(updated.rosterVersion ?? 0, rosterVersion)
        try? keychain.saveGroupBag(updated)
    }

    /// The version for the next signed roster: the time in milliseconds, so the admin's devices agree
    /// without sharing a counter, and always above the last one this device saw, so a clock set back
    /// can't get the admin's own changes refused. Recorded from a fresh read of the bag, because the
    /// one a caller holds may be older than its message counter.
    private func nextRosterVersion(groupId: String) -> UInt64 {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        guard var bag = try? keychain.loadGroupBag(groupId: groupId) else { return now }
        let version = max(now, (bag.rosterVersion ?? 0) + 1)
        bag.rosterVersion = version
        try? keychain.saveGroupBag(bag)
        return version
    }

    private func sendEpochControlMessage(groupId: Data, epoch: UInt64, reason: GroupCipher.EpochChangeReason, to recipientAddress: String, adminPrivateKey: Data) async throws {
        guard let recipientPublicKey = KaspaAddress.publicKey(from: recipientAddress),
              let wallet = WalletManager.shared.currentWallet else {
            throw KasiaError.invalidAddress
        }
        // K never reads a notice, and in a quantum-safe group nothing that can't open its keys needs one: not paid for
        if isQuantumSafe(groupId.hexString) { return }
        let epochPayload = try GroupCipher.buildSignedEpochPayload(groupId: groupId, epoch: epoch, reason: reason, adminPrivateKey: adminPrivateKey)
        let json = try JSONEncoder().encode(epochPayload)
        try await sendControlPayload(json, to: recipientPublicKey, from: wallet.publicAddress, privateKey: adminPrivateKey)
    }

    /// Tells a removed member so (`GroupCipher.GroupRemovedPayload`), sealed as the group they were in was (`quantumSafe`): taking out
    /// the one member with no published key is what turns a group quantum-safe, and a box to them was refused, so they never heard.
    private func sendRemovedControlMessage(groupId: Data, epoch: UInt64, to address: String, adminPrivateKey: Data, quantumSafe: Bool) async throws {
        guard let recipientPublicKey = KaspaAddress.publicKey(from: address), let wallet = WalletManager.shared.currentWallet else {
            throw KasiaError.invalidAddress
        }
        let payload = try GroupCipher.buildSignedRemovedPayload(groupId: groupId, epoch: epoch, member: address,
                                                                adminSigningPub: schnorrXOnlyPublicKey(from: adminPrivateKey), adminPrivateKey: adminPrivateKey)
        try await sendControlPayload(JSONEncoder().encode(payload), to: recipientPublicKey, from: wallet.publicAddress,
                                     privateKey: adminPrivateKey, group: quantumSafe ? groupId.hexString : nil)
    }

    /// `recipientPublicKey` here is the recipient's x-only pubkey (`KaspaAddress.publicKey(from:)`
    /// returns x-only, not the full compressed key ECIES itself needs internally - `KasiaCipher`
    /// derives that). Wire format is recipient-addressed (`kchat:1:gctl:{recipient_xonly}:
    /// {encrypted}`), not the legacy unaddressed shape - see docs/GROUP_CHAT_API.md. This lets a
    /// brand-new member discover a "you were added" control via `GET /group-control/by-recipient`
    /// before it knows the admin's address at all, and lets push route it to their device even
    /// with zero locally-known groups (no more indexer-side fan-out-to-everyone fallback).
    /// `group`: the group it's about. A quantum-safe group's control messages are sealed to the recipient's published key
    /// (a box), or with the account's own key from its words for its own copy, never today's way (`quantumSafeControlSeal`).
    private func sendControlPayload(_ json: Data, to recipientPublicKey: Data, from senderAddress: String, privateKey: Data,
                                    group groupId: String? = nil) async throws {
        let sealedHex: String
        if let groupId, isQuantumSafe(groupId) {
            sealedHex = try await quantumSafeControlSeal(json, to: recipientPublicKey, account: senderAddress).hexString
        } else {
            let jsonString = String(data: json, encoding: .utf8) ?? "{}"
            sealedHex = try KasiaCipher.encrypt(jsonString, recipientPublicKey: recipientPublicKey).toHex()
        }
        let payloadString = Self.gctlPrefix + recipientPublicKey.hexString + ":" + sealedHex
        // Retry to ride out UTXO contention: each member's invite is its own tx, and a
        // back-to-back send fails until the prior tx's change output settles. Without this a
        // multi-member invite silently drops the 2nd+ members even though the loop doesn't abort.
        var lastError: Error?
        let attempts = 4
        for i in 0..<attempts {
            do {
                try await ChatService.shared.enqueueOutgoingTxOperation { [weak self] in
                    _ = try await self?.sendSelfStashPayload(payloadString, from: senderAddress, privateKey: privateKey)
                }
                return
            } catch let error as GroupSendAccountChangedError {
                throw error
            } catch let error as SendOutcomeUnknownError {
                // It may have gone out: another attempt would be a second, new transaction
                // (audit 2026-11-29 G3). The caller treats it as maybe sent.
                throw error
            } catch {
                // no node, not enough Kaspa: another try in 1.8 s fails the same way (audit 2026-12-10-5 M5)
                if hitsEveryMember(error) { throw error }
                lastError = error
                if i < attempts - 1 { try? await Task.sleep(nanoseconds: 1_800_000_000) }
            }
        }
        throw lastError ?? NSError(domain: "KaChat", code: -1, userInfo: [NSLocalizedDescriptionKey: "Group invite send failed."])
    }

    // MARK: - Message loading (decrypt-on-read from stored ciphertext)

    /// `newestLimit` is the login loop's memory window; a thread opening passes nil for the full
    /// history. See `GroupStore.messageRows(forGroup:newestLimit:)` for why the two differ.
    func loadMessages(for groupId: String, newestLimit: Int? = nil) {
        // Non-blocking: the ciphertext rows are fetched on a background context, decrypted OFF
        // the main actor, and the result published back on main. Decrypting inline froze the UI -
        // especially in `setCurrentWallet`, which loads every group on login/launch - and the
        // fetch itself was a main-queue read of the group's whole history for the same reason.
        let targetWallet = currentWalletAddress
        guard let bag = try? keychain.loadGroupBag(groupId: groupId),
              let gid = Data(hexString: groupId) else {
            groupMessages[groupId] = []
            return
        }
        let store = self.store
        Task { [weak self] in
            let rows = await store.messageRows(forGroup: groupId, newestLimit: newestLimit)
            let decoded = await Task.detached(priority: .userInitiated) {
                Self.decryptGroupRows(rows, groupId: groupId, gid: gid, bag: bag)
            }.value
            // Discard if the wallet changed while we were decrypting (avoids a stale group's
            // messages landing under a different account).
            guard let self, self.currentWalletAddress == targetWallet else { return }
            // Merge, don't clobber. `rows` was snapshotted from the store BEFORE we decrypted;
            // meanwhile catch-up sync / the live block-scan (both @MainActor, same as this write)
            // may have appended newly-arrived messages to the in-memory array. Overwriting with the
            // stale decoded snapshot would drop those just-received messages until the next
            // relaunch - the "reopening the app doesn't reload missed group messages" bug. Keep any
            // in-memory message whose txId isn't in the decoded set (the newest, caught-up ones),
            // appended after the store history so chronological order is preserved.
            //
            // For a WINDOWED load that rule needs a floor. Everything older than the window is
            // also "not in the decoded set", and re-appending it would rebuild the full history
            // the window exists to avoid - so only messages at or after the window's oldest row
            // count as caught-up ones.
            let existing = self.groupMessages[groupId] ?? []
            let decodedTxIds = Set(decoded.map { $0.txId })
            let floor = newestLimit == nil ? nil : decoded.first?.timestamp
            let inMemoryOnly = existing.filter { message in
                guard !decodedTxIds.contains(message.txId) else { return false }
                if let floor { return message.timestamp >= floor }
                return true
            }
            self.groupMessages[groupId] = inMemoryOnly.isEmpty ? decoded : decoded + inMemoryOnly
        }
    }

    /// The words of every message in your groups, decrypted off the main thread (`MessageSearch`): members you've hidden
    /// left out, an edited message with its newest words, @mentions as names.
    func searchableMessages() async -> [SearchableMessage] {
        let owner = currentWalletAddress
        var result: [SearchableMessage] = []
        for group in groups {
            guard let bag = try? keychain.loadGroupBag(groupId: group.id), let gid = Data(hexString: group.id) else { continue }
            let hidden = hiddenMemberAddresses(for: group.id)
            let names = Dictionary(group.members.map { ($0.address, ContactsManager.shared.displayName(for: $0.address)) },
                                   uniquingKeysWith: { first, _ in first })
            // photos and voice notes have no words: never held, let alone decrypted (audit 2026-12-26 M5)
            let rows = await store.messageRows(forGroup: group.id, maxBytes: SearchableMessage.maxStoredBytes)
            let edits = await store.fetchGroupEditsAsync(groupId: group.id)
            guard currentWalletAddress == owner else { return [] }
            result += await Task.detached(priority: .userInitiated) {
                return Self.decryptGroupRows(rows, groupId: group.id, gid: gid, bag: bag).compactMap { message -> SearchableMessage? in
                    guard message.senderAddress != "system", !hidden.contains(message.senderAddress ?? "") else { return nil }
                    let content = edits[message.txId].map { MessageEditCodec.apply($0.text, to: message.content) } ?? message.content
                    guard let words = SearchableMessage.words(in: content) else { return nil }
                    return SearchableMessage(
                        place: .group(group.id), txId: message.txId, senderAddress: message.senderAddress,
                        isOutgoing: message.isOutgoing, date: message.timestamp,
                        text: GroupMentionCodec.decodeForDisplay(words, members: group.members) { names[$0] ?? "" }
                    )
                }
            }.value
        }
        return result
    }

    /// Admins can derive any past epoch's root on demand (they hold groupSeed); non-admins only
    /// retain the current epoch's root - by design, this is the protocol's forward-secrecy
    /// boundary, not a bug.
    private func groupRootEpoch(for epoch: UInt64, bag: GroupBag, groupId: Data) -> Data? {
        // Deliberately a straight delegation. There used to be a second copy of this logic in
        // `rootEpoch` for the off-main decrypt path, and it had silently lost the `previousRoots`
        // branch - see that function.
        Self.rootEpoch(for: epoch, bag: bag, groupId: groupId,
                       seedDerives: !isQuantumSafeEpoch(epoch, bag: bag, groupId: groupId.hexString))
    }

    /// A quantum-safe epoch's root is never the seed's (audit 2026-12-21 L-Groups): on the admin's other devices the seed's key
    /// for one decrypted wrong and was never tried again. Such an epoch, or one above the current one of a quantum-safe group,
    /// has no root until its own comes.
    private func isQuantumSafeEpoch(_ epoch: UInt64, bag: GroupBag, groupId: String) -> Bool {
        guard bag.groupSeed != nil, let account = WalletManager.shared.currentWallet?.publicAddress else { return false }
        if QuantumSafeGroupEpochs.contains(groupId, epoch: epoch, account: account) { return true }
        return epoch > bag.currentEpoch && QuantumSafeGroupEpochs.contains(groupId, epoch: bag.currentEpoch, account: account)
    }

    // MARK: - Off-main decrypt (nonisolated statics so they run on a background executor)

    /// The root that decrypts a message sent at `epoch`, or nil when this device holds no key for
    /// it. Callable off the main actor (pure crypto, value-type inputs only), and the single
    /// implementation both the ingest path and the stored-history decrypt path use.
    ///
    /// The `previousRoots` branch is not optional, and leaving it out of this copy is what made
    /// the iPhone lose group history. Ingest consulted the archive and the message appeared;
    /// `decryptGroupRows` did not, so on the next load - relaunch, wallet set, opening the thread,
    /// an account switch - every message from before the last epoch rotation failed to decrypt and
    /// dropped out of the thread. The ciphertext was in Core Data the whole time. It hit non-admin
    /// members hardest, since the seed fallback below only exists for the admin, and it fired
    /// whenever a member was added or removed (both rotate the epoch) or on any import that
    /// replayed a rotation. Android never had it: one lookup, used everywhere.
    nonisolated private static func rootEpoch(for epoch: UInt64, bag: GroupBag, groupId: Data, seedDerives: Bool = true) -> Data? {
        if epoch == bag.currentEpoch, let root = Data(hexString: bag.groupRootEpoch) {
            return root
        }
        // A member who kept the old root can still read the old messages. Checked BEFORE the
        // seed fallback because only the admin has a seed - for everyone else this archive is
        // the only way history survives a membership change. See `GroupBag.previousRoots`.
        if let archived = bag.previousRoots?[String(epoch)], let root = Data(hexString: archived) {
            return root
        }
        if seedDerives, let seedHex = bag.groupSeed, let seed = Data(hexString: seedHex) {
            return GroupCipher.deriveGroupRootEpoch(groupSeed: seed, groupId: groupId, epoch: epoch)
        }
        return nil
    }

    /// A message opened with its epoch's root, else with another root that epoch had (`GroupBag.replacedRoots`).
    nonisolated private static func openMessage(_ ciphertext: Data, root: Data, bag: GroupBag, gid: Data, epoch: UInt64,
                                                senderId: Data, msgId: Data) -> String? {
        let others = (bag.replacedRoots?[String(epoch)] ?? []).compactMap { Data(hexString: $0) }
        for key in [root] + others {
            if let plaintext = try? GroupCipher.decryptMessage(
                ciphertextWithTag: ciphertext, groupRootEpoch: key, groupId: gid, epoch: epoch, senderId: senderId, msgId: msgId
            ) { return plaintext }
        }
        return nil
    }

    /// Decrypts a group's stored ciphertext rows into plaintext messages. Pure/value-type only, so
    /// it runs off the main actor - decryption (3 HKDF + ChaChaPoly per message) is the dominant
    /// cost that used to freeze login/launch when done inline for every group.
    nonisolated private static func decryptGroupRows(_ rows: [CDGroupMessageSnapshot], groupId: String, gid: Data, bag: GroupBag) -> [GroupMessage] {
        var decoded: [GroupMessage] = []
        decoded.reserveCapacity(rows.count)
        for row in rows {
            // Backup-restored rows carry decrypted plaintext (UTF-8 bytes) under the negative
            // epoch sentinel - no group key involved. Preserves history the indexer may have pruned.
            if row.isImportedPlaintext {
                guard let plaintext = String(data: row.contentEncrypted, encoding: .utf8) else { continue }
                // a `member_status` stored by an older build is never a bubble (audit 2026-12-10-5 L5)
                if GroupMemberStatusCodec.isEnvelope(plaintext) { continue }
                decoded.append(GroupMessage(
                    id: UUID(), groupId: groupId, txId: row.txId, senderAddress: row.senderAddress,
                    senderIdHex: row.senderIdHex, content: plaintext, timestamp: Date(timeIntervalSince1970: Double(row.blockTime) / 1000),
                    blockTime: row.blockTime, isOutgoing: row.isOutgoing, deliveryStatus: row.deliveryStatus
                ))
                continue
            }
            guard let msgId = Data(hexString: row.msgIdHex),
                  let root = rootEpoch(for: row.epoch, bag: bag, groupId: gid) else { continue }
            let senderId = Data(hexString: row.senderIdHex) ?? Data()
            guard let plaintext = openMessage(row.contentEncrypted, root: root, bag: bag, gid: gid, epoch: row.epoch,
                                              senderId: senderId, msgId: msgId) else { continue }
            if GroupMemberStatusCodec.isEnvelope(plaintext) { continue }
            decoded.append(GroupMessage(
                id: UUID(), groupId: groupId, txId: row.txId, senderAddress: row.senderAddress,
                senderIdHex: row.senderIdHex, content: plaintext, timestamp: Date(timeIntervalSince1970: Double(row.blockTime) / 1000),
                blockTime: row.blockTime, isOutgoing: row.isOutgoing, deliveryStatus: row.deliveryStatus
            ))
        }
        return decoded
    }

    // MARK: - Block-scan discovery lifecycle

    private func updateScanningStateIfNeeded() {
        // Scan only when this wallet actually HAS at least one group. The block stream is the
        // single biggest data consumer in the app (~every block, ~10x/sec, full transaction
        // payloads), and a wallet with zero groups was paying that cost purely for `gctl_root`
        // direct-add invite discovery. That discovery no longer needs the stream:
        // `performCatchUpSync` runs `catchUpGroupControlByRecipient` UNCONDITIONALLY (even with
        // zero local groups, cursor-based, addressed to our own wallet), on every app-active
        // AND at most once a minute via the foreground sweep ride-along (see
        // `ChatService.startForegroundContactSweep`), so an invite lands within ~60s while the
        // app is open instead of instantly - an accepted tradeoff for not streaming every block.
        // Every group create/join/leave path already calls this method, so the stream starts
        // with the first group and stops with the last.
        //
        // On an expensive (cellular/hotspot/Low Data Mode) path, never stream blocks at all,
        // groups or not - the same 60s cursored catch-up carries group MESSAGES too, so group
        // chat on cellular is up to ~60s latent unless a push delivers sooner. WiFi keeps the
        // live stream. The expensive-path sink in `init` re-evaluates this on path changes.
        //
        // Also gated on activeNodeCount > 0: starting the instant the wallet loads (right at cold
        // app launch, before the pool has found any healthy node yet) forced subscribeBlockAdded
        // to compete with the pool's own cold-start discovery/probing for connection resources -
        // real contention that visibly delayed the app connecting to any nodes at all (found via
        // the same issue on Android's mirrored GroupScanningService). Waiting for at least one
        // active node means this only starts once there's already a healthy connection to piggyback on.
        // And never while the indexer delivers live (see `startLivePolling`): the stream is
        // the fallback for an indexer without the `since` reads, not the primary path.
        let shouldScan = hasActiveWallet
            && !groups.isEmpty
            && (!NetworkEpochMonitor.shared.isExpensivePath || indexerIsDown)
            && NodePoolService.shared.activeNodeCount > 0
            && !indexerLiveDeliveryAvailable
        guard shouldScan != isScanningActive else { return }
        isScanningActive = shouldScan
        isScanningActiveMirror = shouldScan
        if shouldScan {
            if blockNotificationHandlerId == nil {
                blockNotificationHandlerId = NodePoolService.shared.addBlockHandler { [weak self] block in
                    // Cheap gate FIRST: other clients (rooms, the Explorer, the inbox scan) can keep
                    // the block stream on after this scan stops, so without this the scan below
                    // would run ~10x/sec even with scanning off.
                    guard self?.isScanningActiveMirror == true else { return }
                    // Blocks arrive ~10x/sec continuously. The stream parses each once into a
                    // `ScannedBlock`; this is a prefix scan over its payloads on a single SERIAL
                    // utility queue (not one detached Task per block) so slow blocks can't stack
                    // into unbounded concurrency; the MainActor is only touched for the rare
                    // block that actually carries group traffic.
                    Self.blockScanQueue.async {
                        let hits = Self.extractBlockScanHits(from: block)
                        guard !hits.isEmpty else { return }
                        Task { @MainActor in
                            self?.ingestBlockScanHits(hits)
                        }
                    }
                }
            }
            Task { await NodePoolService.shared.subscribeBlockAdded(client: "group-scan") }
        } else {
            Task { await NodePoolService.shared.unsubscribeBlockAdded(client: "group-scan") }
        }
    }

    /// A block-scan candidate extracted OFF the main actor - only what the MainActor ingest needs.
    private enum BlockScanHit {
        case gcomm(parsed: GroupCipher.ParsedGroupMessage, txId: String, blockTime: Int64)
        /// `senderAddress` is only what the first output claims, so `txId` comes along to prove it.
        case gctl(payload: String, senderAddress: String, txId: String, blockTime: Int64)
    }

    /// One serial lane for all block parsing - bounds concurrency to a single off-main worker.
    private nonisolated static let blockScanQueue = DispatchQueue(label: "com.kachat.groupBlockScan", qos: .utility)

    /// Runs off-main (pure parsing: prefix filter, hex/UTF-8 decode, gcomm parse, gctl
    /// sender-address derivation - no actor state touched). See the handler above.
    private nonisolated static func extractBlockScanHits(from block: ScannedBlock) -> [BlockScanHit] {
        var hits: [BlockScanHit] = []
        for tx in block.transactions {
            let payloadHex = tx.payloadHex
            // Dual-read: new `kchat:` hex root and legacy `ciph_msg:` hex root.
            let matchesGcomm = payloadHex.hasPrefix(Self.gcommPrefixHex) || payloadHex.hasPrefix(Self.legacyGcommPrefixHex)
            let matchesGctl = payloadHex.hasPrefix(Self.gctlPrefixHex) || payloadHex.hasPrefix(Self.legacyGctlPrefixHex)
            guard matchesGcomm || matchesGctl else { continue }
            guard let payloadData = CryptoUtils.hexToData(payloadHex),
                  let payloadString = String(data: payloadData, encoding: .utf8) else { continue }

            let txId = tx.txId
            let blockTime = tx.blockTime

            if matchesGcomm {
                guard let parsed = GroupCipher.parseGroupMessagePayload(payloadString) else {
                    AppLog.log("[GroupChatService] Failed to parse gcomm payload for tx %@", txId)
                    continue
                }
                hits.append(.gcomm(parsed: parsed, txId: txId, blockTime: blockTime))
            } else if matchesGctl {
                // Settings read only HERE, on an actual gctl hit (rare) - reading them per block
                // did ~20 contended cross-thread refcount ops 10x/sec against strings the main
                // thread also touches.
                let hrp = AppSettings.load().networkType == .mainnet ? "kaspa" : "kaspatest"
                guard let scriptData = CryptoUtils.hexToData(tx.firstOutputScriptHex),
                      let senderAddress = KaspaAddress.address(fromScriptPublicKey: scriptData, hrp: hrp) else { continue }
                hits.append(.gctl(payload: Self.normalizeControlPayload(payloadString), senderAddress: senderAddress, txId: txId, blockTime: blockTime))
            }
        }
        return hits
    }

    /// MainActor ingest of pre-extracted candidates - the only per-block work left on main, and it
    /// only runs for blocks that actually carry group traffic.
    private func ingestBlockScanHits(_ hits: [BlockScanHit]) {
        guard isScanningActive else { return }
        for hit in hits {
            switch hit {
            case .gcomm(let parsed, let txId, let blockTime):
                handleIncomingGroupMessage(parsed, txId: txId, blockTime: blockTime)
            case .gctl(let payload, let senderAddress, let txId, let blockTime):
                handleIncomingControlMessage(payload, senderAddress: senderAddress, blockTime: blockTime > 0 ? UInt64(blockTime) : 0, blockScanTxId: txId)
            }
        }
    }

    /// gcomm txids fully handled this session (inserted, or applied as a reaction or edit).
    /// Catch-up re-serves its rewind window on every pass and the live poll repeats it, and each
    /// re-serve paid the signature check, the decrypt and a store fetch again, on the main
    /// actor, before the store's own dedupe said "already have it". Only successes are
    /// remembered: a message rejected for a missing epoch key must be tried again once the key
    /// arrives.
    private var handledGroupTxIds: Set<String> = []

    private func markGroupTxHandled(_ txId: String) {
        if handledGroupTxIds.count >= 20_000 { handledGroupTxIds.removeAll(keepingCapacity: true) }
        handledGroupTxIds.insert(txId)
    }

    private func handleIncomingGroupMessage(_ parsed: GroupCipher.ParsedGroupMessage, txId: String, blockTime: Int64) {
        guard !handledGroupTxIds.contains(txId) else { return }
        var matchedAnyGroup = false
        for group in groups {
            guard let bag = try? keychain.loadGroupBag(groupId: group.id),
                  let blindingKey = Data(hexString: bag.blindingKey),
                  let gid = Data(hexString: group.id) else { continue }

            let candidateBlindedId = GroupCipher.deriveBlindedGroupId(blindingKey: blindingKey, memberXOnlyPubKey: parsed.senderPubKey)
            guard candidateBlindedId == parsed.blindedGroupId else { continue }
            matchedAnyGroup = true

            // Found the group. Verify sender identity: pubkey -> address -> in roster -> hashes to senderId.
            let hrp = AppSettings.load().networkType == .mainnet ? "kaspa" : "kaspatest"
            let senderAddress = KaspaAddress(hrp: hrp, type: .pubKey, payload: parsed.senderPubKey).address
            // Someone since removed still counts for what they sent while they were in: a device
            // that catches up late would otherwise lose it.
            guard !senderAddress.isEmpty,
                  group.members.contains(where: { $0.address == senderAddress })
                    || wasMember(senderAddress, ofGroup: group.id, atEpoch: parsed.epoch, blockTime: blockTime) else {
                if firstRejectionLog(txId) {
                    AppLog.log("[GroupChatService] Rejected gcomm for group %@: sender %@ not in roster %@",
                               String(group.id.prefix(12)), senderAddress, group.members.map { $0.address }.joined(separator: ","))
                }
                refreshRejections?.senderNotInRoster += 1
                noteLiveRejection(blockTime: blockTime, txId: txId)
                return
            }
            guard GroupCipher.deriveSenderId(senderAddress: senderAddress) == parsed.senderId else {
                AppLog.log("[GroupChatService] Rejected gcomm for group %@: senderId mismatch for %@", String(group.id.prefix(12)), senderAddress)
                return
            }

            let aad = GroupCipher.buildMessageAAD(groupId: gid, epoch: parsed.epoch, senderId: parsed.senderId, msgId: parsed.msgId)
            guard GroupCipher.verify(parsed.signature, message: GroupCipher.buildMessageSigningPayload(aad: aad, ciphertextWithTag: parsed.ciphertext), xOnlyPublicKey: parsed.senderPubKey) else {
                AppLog.log("[GroupChatService] Rejected gcomm for group %@: bad signature from %@", String(group.id.prefix(12)), senderAddress)
                return
            }

            guard let root = groupRootEpoch(for: parsed.epoch, bag: bag, groupId: gid) else {
                refreshRejections?.noRootForEpoch += 1
                // a newer epoch's key hasn't come yet: once it does, this group's lanes are read again
                noteAwaitingNewerRoot(group.id, epoch: parsed.epoch, currentEpoch: bag.currentEpoch)
                noteLiveRejection(blockTime: blockTime, txId: txId)
                if firstRejectionLog(txId) {
                    AppLog.log("[GroupChatService] Rejected gcomm for group %@: no root for epoch %llu (local currentEpoch=%llu)",
                               String(group.id.prefix(12)), parsed.epoch, bag.currentEpoch)
                }
                return
            }
            guard let plaintext = Self.openMessage(parsed.ciphertext, root: root, bag: bag, gid: gid, epoch: parsed.epoch,
                                                   senderId: parsed.senderId, msgId: parsed.msgId) else {
                refreshRejections?.decryptFailed += 1
                // A newer epoch's key from the seed (the admin's other device) is wrong when that epoch went out quantum-safe:
                // read again once its root comes, as with no root (audit 2026-12-21 L-Groups).
                if parsed.epoch > bag.currentEpoch, bag.groupSeed != nil {
                    noteAwaitingNewerRoot(group.id, epoch: parsed.epoch, currentEpoch: bag.currentEpoch)
                    noteLiveRejection(blockTime: blockTime, txId: txId)
                }
                AppLog.log("[GroupChatService] Rejected gcomm for group %@: decrypt failed from %@", String(group.id.prefix(12)), senderAddress)
                return
            }

            // An edit whose message isn't here yet waits for it, unclaimed (audit 2026-12-10-2 L13): claimed
            // and dropped, it was lost, since the pass that brings the message doesn't read the edit again.
            if let edit = MessageEditCodec.parse(plaintext),
               groupMessage(txId: edit.targetTxId, groupId: group.id, gid: gid, bag: bag) == nil {
                parkGroupEdit(ParkedGroupEdit(
                    targetTxId: edit.targetTxId, text: edit.text, editTxId: txId, blockTime: blockTime,
                    senderAddress: senderAddress, senderIdHex: parsed.senderId.hexString,
                    epoch: parsed.epoch, msgIdHex: parsed.msgId.hexString
                ), groupId: group.id)
                return
            }

            // Everything above passes for a copy of someone's payload in a new transaction too:
            // the signature doesn't cover the transaction. Each message id counts once, and it's
            // written down here, before any of the branches below acts on it.
            guard store.claimMessageId(
                groupId: group.id, senderIdHex: parsed.senderId.hexString, epoch: parsed.epoch,
                msgIdHex: parsed.msgId.hexString, txId: txId, blockTime: blockTime
            ) else {
                AppLog.log("[GroupChatService] Dropped a replay in group %@: tx %@", String(group.id.prefix(12)), txId)
                markGroupTxHandled(txId)
                return
            }

            // Someone answering their invite: updates the member list, never a bubble.
            if let status = GroupMemberStatusCodec.parse(plaintext) {
                applyMemberStatus(status, address: senderAddress, groupId: group.id, txId: txId, blockTime: UInt64(max(0, blockTime)))
                markGroupTxHandled(txId)
                return
            }
            // any other `member_status` (an "invited", a status nobody knows): never a bubble (audit 2026-12-10-5 L5)
            if GroupMemberStatusCodec.isEnvelope(plaintext) {
                markGroupTxHandled(txId)
                return
            }
            // Anything else they send means they're in, whether or not their answer got here.
            if groupMemberStatuses[group.id]?[senderAddress] != nil {
                setMemberStatus(GroupMemberStatusCodec.Status.joined.rawValue, address: senderAddress, groupId: group.id)
            }

            // Reactions are never shown as their own chat bubble - just attached to the message
            // they target - so intercept and route to the reactions store before this ever
            // becomes a GroupMessage. Our own outgoing reactions already apply their local update
            // at send time (sendGroupReaction), so this mainly covers incoming ones.
            // An edit changes the message it names - if the editor sent it - and is never a
            // bubble. Judged against the group's own messages (the store has them all).
            if let edit = MessageEditCodec.parse(plaintext) {
                if let target = groupMessage(txId: edit.targetTxId, groupId: group.id, gid: gid, bag: bag),
                   target.senderAddress == senderAddress, MessageEditCodec.isEditable(target.content) {
                    let snapshot = MessageEditSnapshot(targetTxId: edit.targetTxId, text: edit.text, editTxId: txId, blockTime: blockTime, deliveryStatus: .sent)
                    applyLocalGroupEdit(snapshot, groupId: group.id)
                    store.upsertGroupEdit(targetTxId: edit.targetTxId, groupId: group.id, text: edit.text, editTxId: txId, blockTime: blockTime)
                    markGroupTxHandled(txId)
                }
                return
            }

            if let reaction = MessageReactionCodec.parse(plaintext) {
                countReaction(reaction, txId: txId, reactorAddress: senderAddress, groupId: group.id, at: blockTime)
                if reaction.action == "add" {
                    applyLocalGroupReaction(targetTxId: reaction.targetTxId, groupId: group.id, reactorAddress: senderAddress, emoji: reaction.emoji)
                    store.upsertGroupReaction(targetTxId: reaction.targetTxId, groupId: group.id, reactorAddress: senderAddress, emoji: reaction.emoji, reactionTxId: txId, blockTime: blockTime)
                } else {
                    removeLocalGroupReaction(targetTxId: reaction.targetTxId, groupId: group.id, reactorAddress: senderAddress)
                    store.removeGroupReaction(targetTxId: reaction.targetTxId, reactorAddress: senderAddress)
                }
                markGroupTxHandled(txId)
                return
            }

            // Past the Message retention setting it isn't kept, even if a walk of the whole
            // stream (a repair, a restore) brings it back.
            if blockTime > 0, let cutoff = ChatService.shared.messageRetentionCutoffMs(), UInt64(blockTime) < cutoff {
                markGroupTxHandled(txId)
                return
            }

            // Deleted on this device: the stream still carries it.
            if DeletedMessageLog.contains(txId, kind: .group) {
                markGroupTxHandled(txId)
                return
            }

            let inserted = store.insertMessage(
                txId: txId, groupId: group.id, senderAddress: senderAddress, senderIdHex: parsed.senderId.hexString,
                epoch: parsed.epoch, msgIdHex: parsed.msgId.hexString, contentEncrypted: parsed.ciphertext,
                blockTime: blockTime, isOutgoing: senderAddress == WalletManager.shared.currentWallet?.publicAddress,
                deliveryStatus: .sent
            )
            // Stored now, or already stored: either way this tx never needs handling again.
            markGroupTxHandled(txId)
            guard inserted else { return }
            // an original remembered as missing may be this one (audit 2026-12-10-4 L1)
            storedOriginalMisses.remove(storedOriginalKey(replyToId: txId, groupId: group.id))
            if let failedCopy = store.removeFailedCopy(groupId: group.id, msgIdHex: parsed.msgId.hexString) {
                groupMessages[group.id]?.removeAll { $0.txId == failedCopy }
            }

            let message = GroupMessage(
                id: UUID(), groupId: group.id, txId: txId, senderAddress: senderAddress, senderIdHex: parsed.senderId.hexString,
                content: plaintext, timestamp: Date(timeIntervalSince1970: Double(blockTime) / 1000), blockTime: blockTime,
                isOutgoing: senderAddress == WalletManager.shared.currentWallet?.publicAddress, deliveryStatus: .sent
            )
            groupMessages[group.id, default: []].append(message)
            applyParkedGroupEdits(targeting: message, groupId: group.id)
            noteLateUnreadIfNeeded(message, groupId: group.id)
            recordMentionIfAny(group: group, message: message)
            if judgingGroupPushes, !message.isOutgoing {
                PushKindReliability.groups.noteFound(txId: txId, blockTimeMs: blockTime)
            }
            // Own message echoed back (sent from another device of this wallet, or self-stash
            // catch-up): keep the extension's own-txId list fresh so reactions to it are
            // recognized as personal in the push path. Rare (dedup drops re-served own sends
            // above), so the UserDefaults write doesn't run per catch-up row.
            if message.isOutgoing {
                Self.syncOwnSendsForExtension()
            }
            // Already looking at this group's thread right now - keep it marked read instead of
            // letting the badge tick up for a message the user is actively seeing arrive live
            // (mirrors ChatService's identical `isUserViewing` check). Covers both this live
            // block-scan path and catch-up sync, which also routes through this function.
            // Anywhere else in the open app, its banner comes from here at once (`InAppBanner`).
            if !message.isOutgoing, activeGroupId == group.id, UIApplication.shared.applicationState == .active {
                markGroupAsRead(group.id)
            } else if !message.isOutgoing,
                      !VoicePartGrouping.isLaterPart(message, among: groupMessages[group.id] ?? []) {
                postInAppBanner(group: group, message: message)
            }
            ChatService.shared.scheduleBadgeUpdate()
            return
        }
        if !matchedAnyGroup {
            AppLog.log("[GroupChatService] Rejected gcomm: no local group matched blindedGroupId %@", parsed.blindedGroupId.hexString)
        }
    }

    /// An edit that came before its message (audit 2026-12-10-2 L13), with what its claim needs.
    private struct ParkedGroupEdit {
        let targetTxId: String
        let text: String
        let editTxId: String
        let blockTime: Int64
        let senderAddress: String
        let senderIdHex: String
        let epoch: UInt64
        let msgIdHex: String
    }

    /// Edits waiting for their message, per group, newest 200 (as rooms' `editsWaitingForTarget`).
    private var groupEditsWaitingForTarget: [String: [ParkedGroupEdit]] = [:]

    private func parkGroupEdit(_ edit: ParkedGroupEdit, groupId: String) {
        var waiting = groupEditsWaitingForTarget[groupId] ?? []
        guard !waiting.contains(where: { $0.editTxId == edit.editTxId }) else { return }
        waiting.append(edit)
        groupEditsWaitingForTarget[groupId] = Array(waiting.suffix(200))
    }

    /// The edits that were waiting for `message`, applied now it's here: only its sender's, each
    /// message id once (the same claim as on arrival).
    private func applyParkedGroupEdits(targeting message: GroupMessage, groupId: String) {
        guard let waiting = groupEditsWaitingForTarget[groupId],
              waiting.contains(where: { $0.targetTxId == message.txId }) else { return }
        let matched = waiting.filter { $0.targetTxId == message.txId }.sorted { $0.blockTime < $1.blockTime }
        let rest = waiting.filter { $0.targetTxId != message.txId }
        groupEditsWaitingForTarget[groupId] = rest.isEmpty ? nil : rest
        guard MessageEditCodec.isEditable(message.content) else { return }
        for edit in matched where edit.senderAddress == message.senderAddress {
            guard store.claimMessageId(
                groupId: groupId, senderIdHex: edit.senderIdHex, epoch: edit.epoch,
                msgIdHex: edit.msgIdHex, txId: edit.editTxId, blockTime: edit.blockTime
            ) else {
                markGroupTxHandled(edit.editTxId)
                continue
            }
            let snapshot = MessageEditSnapshot(targetTxId: edit.targetTxId, text: edit.text, editTxId: edit.editTxId, blockTime: edit.blockTime, deliveryStatus: .sent)
            applyLocalGroupEdit(snapshot, groupId: groupId)
            store.upsertGroupEdit(targetTxId: edit.targetTxId, groupId: groupId, text: edit.text, editTxId: edit.editTxId, blockTime: edit.blockTime)
            markGroupTxHandled(edit.editTxId)
        }
    }

    /// The in-memory list, or the store for one outside its window (only the open thread holds a
    /// group's whole history).
    private func groupMessage(txId: String, groupId: String, gid: Data, bag: GroupBag) -> GroupMessage? {
        if let loaded = groupMessages[groupId]?.first(where: { $0.txId == txId }) { return loaded }
        guard let row = store.message(txId: txId, groupId: groupId) else { return nil }
        return Self.decryptGroupRows([row], groupId: groupId, gid: gid, bag: bag).first
    }

    /// Recipient-addressed gctl (`kchat:1:gctl:{recipient_xonly_pubkey}:{encrypted}`) is only
    /// relevant to the live block-scan path here - the indexer already strips this routing prefix
    /// from `message_payload` in REST catch-up responses (see docs/GROUP_CHAT_API.md), so catch-up
    /// never needs this. Detects and strips an addressed-format recipient prefix, if present, so
    /// the rest of the parse/decrypt path (shared with legacy gctl) always sees the uniform
    /// `kchat:1:gctl:{encrypted}` shape. No recipient-address filtering happens here - same as
    /// legacy gctl already relied on, a mismatched recipient's ECIES decrypt just fails silently.
    private nonisolated static func normalizeControlPayload(_ payloadString: String) -> String {
        // Dual-read: accept either root, then ALWAYS re-root to the canonical `kchat:` gctl
        // prefix so the downstream `dropFirst(gctlPrefix.count)` is correct for old and new.
        let root: String
        if payloadString.hasPrefix(gctlPrefix) { root = gctlPrefix }
        else if payloadString.hasPrefix(legacyGctlPrefix) { root = legacyGctlPrefix }
        else { return payloadString }
        let rest = payloadString.dropFirst(root.count)
        let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 64,
              parts[0].allSatisfy({ $0.isHexDigit }) else {
            return gctlPrefix + rest
        }
        return gctlPrefix + parts[1]
    }

    private func handleIncomingControlMessage(_ payloadString: String, senderAddress: String, blockTime: UInt64 = 0, blockScanTxId: String? = nil) {
        guard let wallet = WalletManager.shared.currentWallet, let privateKey = WalletManager.shared.getPrivateKey() else { return }
        // Normally we ignore our own echoed controls — EXCEPT the self-addressed recovery root
        // (sender == us, carries group_seed), which is exactly how a seedless import rebuilds an
        // admin group. Non-recovery self-echoes still short-circuit below.
        let isSelfSent = wallet.publicAddress == senderAddress
        let hexPayload = String(payloadString.dropFirst(Self.gctlPrefix.count))
        // a quantum-safe group's: a box to this account's published key, or its own copy sealed with its words' key
        var openedQuantumSafe = false
        /// Which quantum-safe type it came as: the admin's own devices count only their own copy (type 3, which needs the
        /// admin's words), never a box, which anyone can seal around a root the admin signed (audit 2026-12-19).
        var openedKind: UInt8?
        let jsonData: Data
        if let sealed = Data(hexString: hexPayload), QuantumSafeCipher.kind(of: sealed) != nil,
           case .opened(let plain) = QuantumSafeReader.open(sealed, context: ChatService.shared.quantumSafeContext(privateKey: privateKey, counterpart: nil)) {
            openedQuantumSafe = true
            openedKind = QuantumSafeCipher.kind(of: sealed)
            jsonData = plain
        } else {
            guard let plaintext = try? KasiaCipher.decryptHex(hexPayload, privateKey: privateKey),
                  let data = plaintext.data(using: .utf8) else { return }
            jsonData = data
        }

        // A self-addressed delete marker — honor ONLY our own (signed by + addressed to us).
        if let tomb = try? JSONDecoder().decode(GroupCipher.GroupTombstonePayload.self, from: jsonData), tomb.type == "gctl_tombstone" {
            let myPub = WalletManager.shared.getPrivateKey().flatMap { try? schnorrXOnlyPublicKey(from: $0).hexString }
            if tomb.signingPub == myPub, GroupCipher.verifyTombstonePayload(tomb) {
                recordGroupTombstone(tomb.groupId, adminSigningPub: tomb.adminSigningPub, published: true)
                // A marker about another admin's offer of this id says nothing about the group held here.
                if let held = store.group(id: tomb.groupId),
                   tomb.adminSigningPub == nil || tomb.adminSigningPub?.lowercased() == held.adminXOnlyPubKeyHex.lowercased() {
                    deleteLocalGroupForTombstone(tomb.groupId)
                }
            }
            return
        }
        // You accepted this group on another device, or before restoring these words.
        if let accept = try? JSONDecoder().decode(GroupCipher.GroupInviteAcceptPayload.self, from: jsonData), accept.type == "gctl_invite_accept" {
            let myPub = (try? schnorrXOnlyPublicKey(from: privateKey))?.hexString
            guard accept.signingPub == myPub, GroupCipher.verifyInviteAcceptPayload(accept) else { return }
            let key = PendingGroupInvite.key(groupId: accept.groupId, adminSigningPub: accept.adminSigningPub)
            var answers = loadInviteAnswers()
            if !answers.accepted.contains(key) { answers.accepted.append(key) }
            if !answers.published.contains(key) { answers.published.append(key) }
            saveInviteAnswers(answers)
            if let invite = groupInvites.first(where: { $0.id == key }) {
                joinGroupInvite(invite)
            }
            return
        }
        if let removed = try? JSONDecoder().decode(GroupCipher.GroupRemovedPayload.self, from: jsonData), removed.type == "gctl_removed" {
            applyRemoval(removed, myAddress: wallet.publicAddress)
            return
        }
        // An admin-set group photo — apply ONLY if signed by THIS group's known admin.
        if let photo = try? JSONDecoder().decode(GroupCipher.GroupPhotoPayload.self, from: jsonData), photo.type == "gctl_photo" {
            guard let group = store.group(id: photo.groupId) else { return }
            // The signature covers only the group and the photo, so a removed member could replay an
            // old one in a new transaction: the transaction must come from the admin's key too, as K
            // Desktop checks (audit 2026-12-10-5 L5). A blank sender passes, as for a root.
            let hrp = AppSettings.load().networkType == .mainnet ? "kaspa" : "kaspatest"
            guard GroupCipher.rootSenderAllowed(senderAddress: senderAddress, adminSigningPub: group.adminXOnlyPubKeyHex, hrp: hrp) else {
                AppLog.log("[GroupChatService] Refused a photo for %@ sent by someone other than its admin", String(photo.groupId.prefix(12)))
                return
            }
            // From the block scan that sender is only the first output: the inputs settle it.
            if let blockScanTxId, !isSelfSent {
                let claimedSender = senderAddress
                let myAddress = wallet.publicAddress
                Task { [weak self] in
                    guard await ChatService.shared.provenSender(of: blockScanTxId, expected: claimedSender, myAddress: myAddress) == .proven,
                          WalletManager.shared.currentWallet?.publicAddress == myAddress else { return }
                    self?.handleIncomingControlMessage(payloadString, senderAddress: claimedSender, blockTime: blockTime)
                }
                return
            }
            if photo.signingPub == group.adminXOnlyPubKeyHex, GroupCipher.verifyPhotoPayload(photo) {
                // Ignore any photo control strictly older than the last one we applied. This makes
                // re-scans (cursor reset / by-sender M-copy fan-out) no-ops and is the primary guard
                // against the duplicate "removed the group photo" flood.
                if blockTime > 0, blockTime < (groupPhotoUpdatedAt[photo.groupId] ?? 0) { return }
                let newHex = photo.photo.isEmpty ? nil : photo.photo
                let changed = groupPhotos[photo.groupId] != newHex
                // The same photo at the same time again is a no-op: no rewrite, no republish
                // (audit 2026-12-10-3 R1).
                if !changed, blockTime > 0, blockTime == groupPhotoUpdatedAt[photo.groupId] { return }
                if changed { setLocalGroupPhoto(photo.groupId, hex: newHex) }
                if blockTime > 0 { groupPhotoUpdatedAt[photo.groupId] = blockTime; persistGroupPhotoUpdatedAt() }
                if changed {
                    // "You" on the admin's own other devices; the admin's name for regular members.
                    let who = group.isAdmin ? "You" : groupMemberLabel(group.adminAddress, fallback: nil)
                    // Stable per-control key (block time) so a re-delivery can't duplicate the line.
                    insertGroupSystemLine(photo.groupId, newHex == nil ? "\(who) removed the group photo" : "\(who) changed the group photo", stableKey: "photo_\(blockTime)")
                }
            }
            return
        }
        if var rootPayload = try? JSONDecoder().decode(GroupCipher.GroupRootPayload.self, from: jsonData), rootPayload.type == "gctl_root" {
            // The signature covers bytes, while everything remembered about a group is keyed by this
            // text: an uppercase copy of an id would read as one you never answered or deleted.
            rootPayload.groupId = rootPayload.groupId.lowercased()
            rootPayload.adminSigningPub = rootPayload.adminSigningPub.lowercased()
            if isSelfSent && rootPayload.groupSeed == nil { return } // our own member-copy echo — ignore
            guard GroupCipher.verifyRootPayload(rootPayload) else { return }
            if rootPayload.rosterSig != nil || rootPayload.rosterVersion != nil {
                // The admin signed the name and members, so it doesn't matter who delivered them. One
                // that fails has been edited: it never falls back to the sender rule below.
                guard GroupCipher.verifyRoster(rootPayload) else {
                    AppLog.log("[GroupChatService] Refused a root for %@ with a bad roster signature", String(rootPayload.groupId.prefix(12)))
                    return
                }
            } else {
                let hrp = AppSettings.load().networkType == .mainnet ? "kaspa" : "kaspatest"
                guard GroupCipher.rootSenderAllowed(senderAddress: senderAddress, adminSigningPub: rootPayload.adminSigningPub, hrp: hrp) else {
                    AppLog.log("[GroupChatService] Refused a root for %@ sent by someone other than its admin", String(rootPayload.groupId.prefix(12)))
                    return
                }
                // From the block scan that sender is only the first output, which whoever built
                // the transaction picks, and this root's roster rests on it. The inputs settle
                // it; if they can't yet, catch-up delivers the root again.
                if let blockScanTxId, !isSelfSent {
                    let claimedSender = senderAddress
                    let myAddress = wallet.publicAddress
                    Task { [weak self] in
                        guard await ChatService.shared.provenSender(of: blockScanTxId, expected: claimedSender, myAddress: myAddress) == .proven,
                              WalletManager.shared.currentWallet?.publicAddress == myAddress else { return }
                        self?.handleIncomingControlMessage(payloadString, senderAddress: claimedSender, blockTime: blockTime)
                    }
                    return
                }
            }
            let isNewGroup = store.group(id: rootPayload.groupId) == nil
            // its keys came the quantum-safe way: that epoch is noted (a held invite's too, for when it's accepted)
            let wasQuantumSafe = !isNewGroup && isQuantumSafe(rootPayload.groupId)
            let isAdminHere = rootPayload.adminSigningPub == (try? schnorrXOnlyPublicKey(from: privateKey))?.hexString.lowercased()
            // Nobody joins a group by being added to it: a group this device doesn't hold waits in
            // Message Requests. Your own (the admin's recovery copy) just comes back, and so does one
            // you already said yes to: that admin's, not whoever else signs a root for this id.
            let myPub = (try? schnorrXOnlyPublicKey(from: privateKey))?.hexString.lowercased()
            let inviteKey = PendingGroupInvite.key(groupId: rootPayload.groupId, adminSigningPub: rootPayload.adminSigningPub)
            let isHeldInvite = isNewGroup && rootPayload.adminSigningPub != myPub
                && !loadInviteAnswers().accepted.contains(inviteKey)
            // Anyone who knows the id can sign a root naming themselves admin and box it to you (audit 2026-12-20 H1):
            // only the held group's own admin marks it quantum-safe. A held invite's note is kept under its admin,
            // and moves to the group when that invite is accepted (`joinGroupInvite`).
            // as `completeJoin`: a held group with no admin recorded takes the root's
            let storedAdmin = store.group(id: rootPayload.groupId)?.adminXOnlyPubKeyHex.lowercased() ?? ""
            let heldAdmin: String? = storedAdmin.isEmpty ? nil : storedAdmin
            if openedQuantumSafe,
               openedKind == (isAdminHere ? QuantumSafeCipher.Kind.selfSealed.rawValue : QuantumSafeCipher.Kind.box.rawValue),
               isHeldInvite || heldAdmin == nil || heldAdmin == rootPayload.adminSigningPub {
                let noteId = isHeldInvite ? inviteKey : rootPayload.groupId
                let epoch = rootPayload.epoch, account = wallet.publicAddress
                // Anyone holding the admin's signed root can box it to you too, so only a box from the admin counts
                // (audit 2027-01-01). A blank sender passes, as for a photo; the block scan's is settled by the inputs.
                let hrp = AppSettings.load().networkType == .mainnet ? "kaspa" : "kaspatest"
                if !isAdminHere, !GroupCipher.rootSenderAllowed(senderAddress: senderAddress, adminSigningPub: rootPayload.adminSigningPub, hrp: hrp) {
                    AppLog.log("[GroupChatService] Root for %@ not boxed by its admin: not marked quantum-safe", String(rootPayload.groupId.prefix(12)))
                } else if !isAdminHere, let blockScanTxId, !QuantumSafeGroupEpochs.contains(noteId, epoch: epoch, account: account) {
                    let groupId = rootPayload.groupId
                    Task { [weak self] in
                        guard await ChatService.shared.provenSender(of: blockScanTxId, expected: senderAddress, myAddress: account) == .proven,
                              let self, self.currentWalletAddress == account else { return }
                        QuantumSafeGroupEpochs.note(noteId, epoch: epoch, account: account)
                        if !isHeldInvite, !isNewGroup, !wasQuantumSafe, self.isQuantumSafe(groupId) {
                            self.noteGroupTurnedQuantumSafe(groupId, epoch: epoch)
                        }
                        self.objectWillChange.send()
                    }
                } else {
                    QuantumSafeGroupEpochs.note(noteId, epoch: epoch, account: account)
                }
            }
            if isHeldInvite {
                holdGroupInvite(rootPayload, blockTime: blockTime)
                return
            }
            completeJoin(from: rootPayload, blockTime: blockTime)
            if isNewGroup { seedImportReadMarker(forRediscovered: rootPayload.groupId, inviteBlockTime: blockTime) }
            rereadGroupsWithLateRoots(only: rootPayload.groupId)
            if openedQuantumSafe, !isNewGroup, !wasQuantumSafe, isQuantumSafe(rootPayload.groupId) {
                noteGroupTurnedQuantumSafe(rootPayload.groupId, epoch: rootPayload.epoch)
            }
        }
        // gctl_epoch is an advance-notice heads-up only (spec: state updates on gctl_root
        // arrival, not on gctl_epoch) - no local state change needed here in the data layer;
        // Phase 3 UI may surface it as a transient "membership changing..." hint.
    }

    // MARK: - Group invites (Message Requests)

    /// Invites waiting for an answer, newest first, leaving out any group this device has since
    /// come to hold (importing a chat archive brings joined groups back on its own).
    var pendingGroupInvites: [PendingGroupInvite] {
        groupInvites
            .filter { invite in
                invite.rejected != true && !groups.contains { $0.id == invite.groupId }
                    // taken out again before answering
                    && (groupRemovals[invite.id] ?? 0) <= invite.latest.epoch
            }
            .sorted { $0.invitedAt > $1.invitedAt }
    }

    private static let maxPendingGroupInvites = 50
    private static let maxPendingGroupInvitesPerAdmin = 5
    /// Roots kept per waiting invite, newest epochs: each is the group's keys for one epoch, so
    /// they're history if you join, but anyone can send root after root for one invite, and every
    /// one sat in the Keychain (re-written whole on each save) and in memory without end. Once
    /// joined, catch-up brings older roots again through the joined-group path.
    private static let maxRootsPerPendingInvite = 8
    /// Size limits on a root held as an invite. K makes groups of at most 50
    /// (AddContactView.maxGroupMembers); these are well above anything a real client sends.
    private static let maxPendingInviteMembers = 128
    private static let maxPendingInviteFieldBytes = 256

    /// Whether a root from someone you haven't accepted is small enough to hold. A stranger's
    /// root is checked before it costs memory, Keychain space and Message Requests rows.
    private static func pendingInviteRootIsReasonable(_ payload: GroupCipher.GroupRootPayload) -> Bool {
        guard payload.members.count <= maxPendingInviteMembers,
              payload.name.utf8.count <= maxPendingInviteFieldBytes,
              payload.members.allSatisfy({ $0.utf8.count <= maxPendingInviteFieldBytes }) else { return false }
        let fields = [payload.groupId, payload.groupRootEpoch, payload.blindingKey, payload.adminSigningPub, payload.sig, payload.rosterSig ?? ""]
        return fields.allSatisfy { $0.utf8.count <= maxPendingInviteFieldBytes }
    }

    /// Two roots are the same when their encoded bytes match (audit 2026-12-10-3 R1).
    private static func sameRoot(_ a: GroupCipher.GroupRootPayload, _ b: GroupCipher.GroupRootPayload) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let da = try? encoder.encode(a), let db = try? encoder.encode(b) else { return false }
        return da == db
    }

    private func holdGroupInvite(_ payload: GroupCipher.GroupRootPayload, blockTime: UInt64) {
        guard Self.pendingInviteRootIsReasonable(payload) else {
            AppLog.log("[GroupChatService] Refused an oversized group invite root for %@", String(payload.groupId.prefix(12)))
            return
        }
        guard !isGroupTombstoned(payload.groupId, adminSigningPub: payload.adminSigningPub),
              let me = WalletManager.shared.currentWallet?.publicAddress.lowercased() else { return }
        let includesMe = payload.members.contains { $0.lowercased() == me }
        let key = PendingGroupInvite.key(groupId: payload.groupId, adminSigningPub: payload.adminSigningPub)
        if let index = groupInvites.firstIndex(where: { $0.id == key }) {
            // The same root read again (every live pass re-reads control) changes nothing, so it
            // never rewrites the Keychain (audit 2026-12-10-3 R1).
            if groupInvites[index].invitedAt >= blockTime,
               let held = groupInvites[index].roots.first(where: { $0.epoch == payload.epoch }),
               Self.sameRoot(held, payload) { return }
            // Later roots of the same invite, from the same admin: the group's history if you
            // join. One that leaves you out takes the invite back. A different admin's root for
            // this id is its own invite, so whoever got here first can't shut the real one out.
            // A signed roster isn't replaced by an unsigned or older one for the same epoch.
            if let heldVersion = groupInvites[index].roots.first(where: { $0.epoch == payload.epoch })?.rosterVersion,
               (payload.rosterVersion ?? 0) < heldVersion { return }
            let isNewest = payload.epoch >= groupInvites[index].latest.epoch
            if isNewest, !includesMe {
                groupInvites.remove(at: index)
            } else {
                groupInvites[index].roots.removeAll { $0.epoch == payload.epoch }
                groupInvites[index].roots.append(payload)
                groupInvites[index].roots.sort { $0.epoch < $1.epoch }
                if groupInvites[index].roots.count > Self.maxRootsPerPendingInvite {
                    // Oldest first, so the newest (`latest`) always stays.
                    groupInvites[index].roots.removeFirst(groupInvites[index].roots.count - Self.maxRootsPerPendingInvite)
                }
                groupInvites[index].invitedAt = max(groupInvites[index].invitedAt, blockTime)
            }
        } else {
            let hrp = AppSettings.load().networkType == .mainnet ? "kaspa" : "kaspatest"
            let adminAddress = KaspaAddress(hrp: hrp, type: .pubKey, payload: Data(hexString: payload.adminSigningPub) ?? Data()).address
            // Someone you rejected stays ignored, in groups too.
            guard includesMe, !adminAddress.isEmpty, !ChatService.shared.isChatBlocked(adminAddress) else { return }
            // Anyone can name you in a root for the price of a transaction, and each one sits in
            // the Keychain and in Message Requests until it's answered.
            let waiting = groupInvites.filter { $0.rejected != true }
            guard waiting.count < Self.maxPendingGroupInvites,
                  waiting.filter({ $0.adminAddress == adminAddress }).count < Self.maxPendingGroupInvitesPerAdmin else {
                AppLog.log("[GroupChatService] Too many group invites waiting; dropped one from %@", String(adminAddress.suffix(10)))
                return
            }
            groupInvites.append(PendingGroupInvite(adminAddress: adminAddress, invitedAt: blockTime, roots: [payload]))
        }
        saveGroupInvites()
    }

    /// Accept: the group is joined now and its history comes in with the next catch-up. The answer
    /// goes on chain, encrypted: to your own devices, and to the group as a status message.
    func acceptGroupInvite(_ invite: PendingGroupInvite) {
        joinGroupInvite(invite)
        var answers = loadInviteAnswers()
        if !answers.accepted.contains(invite.id) { answers.accepted.append(invite.id) }
        if !answers.statusOutbox.contains(invite.groupId) { answers.statusOutbox.append(invite.groupId) }
        saveInviteAnswers(answers)
        Task {
            await publishGroupAnswers()
            await performCatchUpSync(force: true)
            await PushNotificationManager.shared.updateWatchedAddresses()
        }
    }

    /// Newest root first, so the older ones only fill in history and nothing reads as a
    /// membership change. A device holds one group per id, so another admin's offer of it goes too,
    /// unless it's only waiting to say you declined.
    private func joinGroupInvite(_ invite: PendingGroupInvite) {
        groupInvites.removeAll { $0.groupId == invite.groupId && ($0.rejected != true || $0.id == invite.id) }
        saveGroupInvites()
        let account = WalletManager.shared.currentWallet?.publicAddress
        for root in invite.roots.sorted(by: { $0.epoch > $1.epoch }) {
            // the epochs this admin's invite came quantum-safe in (noted under the invite, audit 2026-12-20 H1)
            if let account, QuantumSafeGroupEpochs.contains(invite.id, epoch: root.epoch, account: account) {
                QuantumSafeGroupEpochs.note(invite.groupId, epoch: root.epoch, account: account)
            }
            completeJoin(from: root)
        }
        seedImportReadMarker(forRediscovered: invite.groupId, inviteBlockTime: invite.invitedAt)
    }

    /// Reject: this admin's offer is never made again, here or after a restore (the same on-chain
    /// delete marker a deleted group publishes), and its members see you declined. The invite's keys
    /// stay only until that message has gone out, since they're what it's sent with.
    func rejectGroupInvite(_ invite: PendingGroupInvite) {
        guard let index = groupInvites.firstIndex(where: { $0.id == invite.id }) else { return }
        groupInvites[index].rejected = true
        saveGroupInvites()
        recordGroupTombstone(invite.groupId, adminSigningPub: invite.adminSigningPub, published: false)
        Task {
            try? await publishGroupTombstone(invite.groupId, adminSigningPub: invite.adminSigningPub)
            await publishGroupAnswers()
        }
    }

    /// Sends every answer still owed. Each is a transaction, so one that can't go yet (no funds, no
    /// connection) waits for the next catch-up, like a delete marker.
    private func publishGroupAnswers() async {
        guard !isPublishingGroupAnswers else { return }
        isPublishingGroupAnswers = true
        defer { isPublishingGroupAnswers = false }
        guard let wallet = WalletManager.shared.currentWallet,
              let privateKey = WalletManager.shared.getPrivateKey(),
              let selfPub = KaspaAddress.publicKey(from: wallet.publicAddress),
              let signingPub = try? schnorrXOnlyPublicKey(from: privateKey) else { return }
        // Every answer here is this account's (its invites, its keys): after a switch mid-run
        // the next one would be sealed and sent as the new account (audit 2026-11-29 G2).
        let owner = wallet.publicAddress
        func stillOwner() -> Bool { WalletManager.shared.currentWallet?.publicAddress == owner }

        for key in loadInviteAnswers().accepted where !loadInviteAnswers().published.contains(key) {
            guard stillOwner() else { return }
            let parts = key.split(separator: ":")
            guard parts.count == 2,
                  let gid = Data(hexString: String(parts[0])),
                  let admin = Data(hexString: String(parts[1])),
                  let payload = try? GroupCipher.buildSignedInviteAcceptPayload(groupId: gid, adminSigningPub: admin, signingPub: signingPub, privateKey: privateKey),
                  let json = try? JSONEncoder().encode(payload) else { continue }
            guard (try? await sendControlPayload(json, to: selfPub, from: wallet.publicAddress, privateKey: privateKey)) != nil else { continue }
            // written into the account that sent it, not one switched to meanwhile
            guard stillOwner() else { return }
            var answers = loadInviteAnswers()
            answers.published.append(key)
            saveInviteAnswers(answers)
        }
        for groupId in loadInviteAnswers().statusOutbox {
            guard stillOwner() else { return }
            if var bag = try? keychain.loadGroupBag(groupId: groupId), let deviceId = Data(hexString: bag.deviceId) {
                bag.msgCounter += 1
                guard (try? keychain.saveGroupBag(bag)) != nil else { continue }
                let sent: Void? = try? await sendMemberStatus(
                    .joined, groupId: groupId, rootHex: bag.groupRootEpoch, blindingKeyHex: bag.blindingKey, epoch: bag.currentEpoch,
                    msgId: GroupCipher.buildMsgId(deviceId: deviceId, counter: bag.msgCounter), owner: owner
                )
                guard sent != nil else { continue }
            }
            guard stillOwner() else { return }
            var answers = loadInviteAnswers()
            answers.statusOutbox.removeAll { $0 == groupId }
            saveInviteAnswers(answers)
        }
        for invite in groupInvites where invite.rejected == true {
            guard stillOwner() else { return }
            let root = invite.latest
            let sent: Void? = try? await sendMemberStatus(
                .declined, groupId: invite.groupId, rootHex: root.groupRootEpoch, blindingKeyHex: root.blindingKey, epoch: root.epoch,
                msgId: GroupCipher.buildMsgId(deviceId: GroupCipher.generateDeviceId(), counter: 1), owner: owner
            )
            guard sent != nil else { continue }
            guard stillOwner() else { return }
            groupInvites.removeAll { $0.id == invite.id }
            saveGroupInvites()
        }
    }

    /// One group message saying you joined or declined. Encrypted to the group like any message, and
    /// signed by you, so only members can read it and nobody can say it for you.
    private func sendMemberStatus(
        _ status: GroupMemberStatusCodec.Status,
        groupId: String,
        rootHex: String,
        blindingKeyHex: String,
        epoch: UInt64,
        msgId: Data,
        owner: String
    ) async throws {
        // Only as the account the answer belongs to (audit 2026-11-29 G2).
        guard WalletManager.shared.currentWallet?.publicAddress == owner else {
            throw GroupSendAccountChangedError()
        }
        guard let gid = Data(hexString: groupId),
              let groupRootEpoch = Data(hexString: rootHex),
              let blindingKey = Data(hexString: blindingKeyHex),
              let wallet = WalletManager.shared.currentWallet,
              let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KasiaError.networkError("Missing group secrets")
        }
        let senderXOnlyPub = try schnorrXOnlyPublicKey(from: privateKey)
        let senderId = GroupCipher.deriveSenderId(senderAddress: wallet.publicAddress)
        let ciphertext = try GroupCipher.encryptMessage(
            plaintext: GroupMemberStatusCodec.encode(status), groupRootEpoch: groupRootEpoch, groupId: gid, epoch: epoch, senderId: senderId, msgId: msgId
        )
        let aad = GroupCipher.buildMessageAAD(groupId: gid, epoch: epoch, senderId: senderId, msgId: msgId)
        let signature = try GroupCipher.sign(
            GroupCipher.buildMessageSigningPayload(aad: aad, ciphertextWithTag: ciphertext), privateKey: privateKey
        )
        let blindedGroupId = GroupCipher.deriveBlindedGroupId(blindingKey: blindingKey, memberXOnlyPubKey: senderXOnlyPub)
        let payloadString = GroupCipher.buildGroupMessagePayload(
            blindedGroupId: blindedGroupId, epoch: epoch, senderId: senderId, senderPubKey: senderXOnlyPub,
            msgId: msgId, ciphertext: ciphertext, signature: signature
        )
        _ = try await ChatService.shared.enqueueOutgoingTxOperation { [weak self] in
            try await self?.sendSelfStashPayload(payloadString, from: wallet.publicAddress, privateKey: privateKey)
        }
    }

    /// Where this member stands on their invite, when there's something to say: "invited" or
    /// "declined". Someone who joined is just a member.
    func inviteStatus(of address: String, in groupId: String) -> String? {
        let status = groupMemberStatuses[groupId]?[address]
        return status == GroupMemberStatusCodec.Status.joined.rawValue ? nil : status
    }

    private func setMemberStatus(_ status: String?, address: String, groupId: String) {
        guard groupMemberStatuses[groupId]?[address] != status else { return }
        groupMemberStatuses[groupId, default: [:]][address] = status
        saveScoped(groupMemberStatusesKey, groupMemberStatuses)
    }

    /// A status message from `address`. "X joined" only reads as news while it's recent: history
    /// loaded by joining later updates the list and adds no lines.
    private func applyMemberStatus(_ status: GroupMemberStatusCodec.Status, address: String, groupId: String, txId: String, blockTime: UInt64) {
        let changed = groupMemberStatuses[groupId]?[address] != status.rawValue
        setMemberStatus(status.rawValue, address: address, groupId: groupId)
        let isRecent = blockTime > 0 && Date().timeIntervalSince1970 * 1000 - Double(blockTime) < Self.systemMessageLifetime * 1000
        guard changed, isRecent, address != WalletManager.shared.currentWallet?.publicAddress else { return }
        let label = systemLineMember(address)
        insertGroupSystemLine(groupId, status == .joined ? "\(label) joined the group" : "\(label) declined the invite", stableKey: "status_\(txId.prefix(12))")
    }

    /// What answers this wallet has given, and which are on chain yet. `accepted` and `published`
    /// hold `PendingGroupInvite.key`; a bare group id there is from the first invite build, whose
    /// group is already pinned to its admin on that device and is offered again after a restore.
    private struct GroupInviteAnswers: Codable {
        var accepted: [String] = []
        var published: [String] = []
        var statusOutbox: [String] = []
    }

    private func loadInviteAnswers() -> GroupInviteAnswers {
        loadScoped(groupInviteAnswersKey) ?? GroupInviteAnswers()
    }

    private func saveInviteAnswers(_ answers: GroupInviteAnswers) {
        saveScoped(groupInviteAnswersKey, answers)
    }

    /// Saved invites this build can't read, written back as they were, and whether the last Keychain read
    /// failed (locked, or not a list): then nothing is written over what's there (audit 2026-12-10-4 M1).
    private var unreadableGroupInvites: [Data] = []
    private var groupInvitesReadFailed = false

    /// The saved invites one at a time; nil when the Keychain couldn't be read or holds something that isn't a list.
    private func readSavedGroupInvites(address: String) -> (items: [PendingGroupInvite], unreadable: [Data])? {
        let data: Data?
        do {
            data = try keychain.loadGroupInvites(walletAddress: address)
        } catch {
            AppLog.log("[Groups] Saved group invites couldn't be read: %@", error.localizedDescription)
            return nil
        }
        guard let data else { return (items: [], unreadable: []) }
        guard let decoded = SavedList.decodeEach(PendingGroupInvite.self, from: data) else {
            AppLog.log("[Groups] Saved group invites aren't a list: left as they are")
            return nil
        }
        return decoded
    }

    private func loadGroupInvites() {
        groupInvites = []
        unreadableGroupInvites = []
        groupInvitesReadFailed = false
        if let address = currentWalletAddress {
            if let saved = readSavedGroupInvites(address: address) {
                groupInvites = saved.items
                unreadableGroupInvites = saved.unreadable
            } else {
                groupInvitesReadFailed = true
            }
        }
        syncAnsweredGroupInvitesForExtension()
    }

    private func saveGroupInvites() {
        syncAnsweredGroupInvitesForExtension()
        guard let address = currentWalletAddress else { return }
        if groupInvitesReadFailed {
            // Never [] (or this session's few) over invites that couldn't be read: read again, and
            // write only once that works, keeping what was saved (audit 2026-12-10-4 M1).
            guard let saved = readSavedGroupInvites(address: address) else { return }
            let held = Set(groupInvites.map(\.id))
            groupInvites += saved.items.filter { !held.contains($0.id) }
            unreadableGroupInvites = saved.unreadable
            groupInvitesReadFailed = false
            syncAnsweredGroupInvitesForExtension()
        }
        if groupInvites.isEmpty, unreadableGroupInvites.isEmpty {
            try? keychain.deleteGroupInvites(walletAddress: address)
        } else if let data = SavedList.encodeEach(groupInvites, keeping: unreadableGroupInvites) {
            try? keychain.saveGroupInvites(data, walletAddress: address)
        }
    }

    /// Groups the push extension shouldn't announce as a new invite: already waiting, or rejected.
    private func syncAnsweredGroupInvitesForExtension() {
        SharedDataManager.setHandledGroupInvites(groupInvites.map(\.id) + loadTombstoneState().deleted)
    }

    /// Applies a verified `gctl_root` payload: creates or updates the local GroupBag + roster.
    /// Refuses to downgrade to an older epoch than what's already stored (replay protection).
    /// Removes a group locally when a tombstone for it arrives (the tombstone itself is already
    /// recorded by the caller). Deliberately does NOT call deleteGroup, which would re-publish.
    private func deleteLocalGroupForTombstone(_ groupId: String) {
        try? keychain.deleteGroupBag(groupId: groupId)
        store.deleteGroup(id: groupId)
        forgetFormerMembers(ofGroup: groupId)
        // Its messages are gone from the store; a re-join must be able to store them again.
        handledGroupTxIds.removeAll()
        groups.removeAll { $0.id == groupId }
        groupMessages.removeValue(forKey: groupId)
        UnreadReactions.shared.read(.group(groupId))
        SharedDataManager.syncGroupsForExtension()
        updateScanningStateIfNeeded()
    }

    private func completeJoin(from payload: GroupCipher.GroupRootPayload, blockTime: UInt64 = 0) {
        // A tombstoned group must never be re-added — this makes a delete survive a seedless
        // re-import against the recovery invite.
        if isGroupTombstoned(payload.groupId, adminSigningPub: payload.adminSigningPub) { return }
        // The signature only proves the payload agrees with itself (see `verifyRootPayload`):
        // anyone who knows a group id can sign a root naming themselves admin. A group this device
        // holds keeps the admin it has, or a removed member could take it over with a higher epoch.
        if let knownAdmin = store.group(id: payload.groupId)?.adminXOnlyPubKeyHex, !knownAdmin.isEmpty,
           knownAdmin.lowercased() != payload.adminSigningPub.lowercased() {
            AppLog.log("[GroupChatService] Refused a root for %@ signed by a different admin", String(payload.groupId.prefix(12)))
            return
        }
        // Refuse to downgrade to an older epoch than what's already stored locally (replay
        // protection); otherwise apply (covers both "brand new group" and "legitimate advance").
        let heldBag = try? keychain.loadGroupBag(groupId: payload.groupId)
        if let existingBag = heldBag,
           existingBag.currentEpoch > payload.epoch {
            // A root for an OLDER epoch is not an attack to drop on the floor - it is history
            // this device may no longer hold. Archiving it is strictly additive (currentEpoch
            // and the current root are untouched, so there is no downgrade), and it is what
            // makes re-walking the control stream actually repair a thread: without it a
            // refresh re-downloads pre-rotation ciphertext it still has no key for, which is
            // why refreshing appeared to do nothing.
            archivePreviousRoot(epoch: payload.epoch, root: payload.groupRootEpoch, into: existingBag)
            return
        }
        // After a signed roster, an unsigned or older one can't change the name or members. A newer
        // epoch's keys still count, since only the admin can sign those: an admin device on an older
        // app would otherwise cut every member off from the group's new messages.
        // Only for a group this phone holds: the Keychain outlives K, and its version is above the one on the admin's own newest
        // copy (each member's copy took a newer one), so after a reinstall none of the admin's groups came back (audit 2027-01-01 H1).
        if let heldBag, let pinned = heldBag.rosterVersion, (payload.rosterVersion ?? 0) < pinned,
           let held = store.group(id: payload.groupId) {
            guard payload.epoch > heldBag.currentEpoch else {
                AppLog.log("[GroupChatService] Refused a root for %@ with no newer signed roster", String(payload.groupId.prefix(12)))
                // its keys may still be ones messages went out under
                keepReplacedRoot(payload.groupRootEpoch, epoch: payload.epoch, in: heldBag)
                return
            }
            var keysOnly = payload
            keysOnly.members = held.members.map(\.address)
            keysOnly.name = held.name
            keysOnly.rosterVersion = nil
            keysOnly.rosterSig = nil
            applyRootPayload(keysOnly)
            return
        }
        applyRootPayload(payload, blockTime: blockTime)
    }

    /// Records a retired epoch's root without touching the current epoch. Non-admins have no
    /// other way back to pre-rotation messages: the re-derive fallback needs `groupSeed`, which
    /// only the admin holds.
    private func archivePreviousRoot(epoch: UInt64, root: String, into bag: GroupBag) {
        guard !root.isEmpty else { return }
        var updated = bag
        var roots = updated.previousRoots ?? [:]
        let key = String(epoch)
        guard roots[key] != root else { return }
        if roots[key]?.isEmpty == false {
            keepReplacedRoot(root, epoch: epoch, in: bag)
            return
        }
        roots[key] = root
        updated.previousRoots = roots
        try? keychain.saveGroupBag(updated)
        refreshRejections?.epochRootsArchived += 1
        AppLog.log("[GroupChatService] Archived epoch %llu root for a group whose bag is newer", epoch)
    }

    /// A second root for an epoch this phone has one for (`GroupBag.replacedRoots`): what was sent under it was turned away, so it's read again.
    private func keepReplacedRoot(_ root: String, epoch: UInt64, in bag: GroupBag) {
        var updated = bag
        guard updated.keepReplacedRoot(root, epoch: epoch) else { return }
        try? keychain.saveGroupBag(updated)
        noteAwaitingRoot(bag.groupId, epoch: epoch, currentEpoch: bag.currentEpoch)
        AppLog.log("[GroupChatService] Kept another root of epoch %llu for %@", epoch, String(bag.groupId.prefix(12)))
    }

    private func applyRootPayload(_ payload: GroupCipher.GroupRootPayload, blockTime: UInt64 = 0) {
        // A group with no keys has lost them, and the first root back may be an old one from the
        // walk that restores them: what's stored is no baseline to report membership changes from.
        let hadKeys = (try? keychain.loadGroupBag(groupId: payload.groupId)) != nil
        // Roster + name we held BEFORE this root updates them — used to emit "X was added/removed"
        // and "renamed" system lines. nil on a first-time join (no baseline → no false storm).
        let previousGroupForDiff = hadKeys ? store.group(id: payload.groupId) : nil
        let previousRosterForDiff = previousGroupForDiff?.members
        // device_id is persistent per device (spec) - preserve it across epoch-rotation
        // updates to an already-joined group; only a genuinely first-time join mints a new
        // one. msgCounter resets to 0 only when the epoch actually advances (spec: "update
        // currentEpoch, reset counter") - a same-epoch re-send of the root (e.g. `renameGroup`,
        // which doesn't rotate the epoch, or any other duplicate delivery of the same payload)
        // must NOT reset it, since a msg_id must never be reused (see `sendGroupMessage`'s own
        // doc comment) - resetting here would let this device's next send collide with a
        // counter value it already used earlier in the same epoch. groupSeed is preserved
        // defensively in case this device somehow already held admin secrets for this group
        // (normally it won't - the admin never sends gctl_root/an invite to itself).
        let existingBag = try? keychain.loadGroupBag(groupId: payload.groupId)
        let deviceId = existingBag?.deviceId ?? GroupCipher.generateDeviceId().hexString
        let preservedCounter = existingBag?.currentEpoch == payload.epoch ? (existingBag?.msgCounter ?? 0) : 0
        // Admin self-recovery: a self-addressed root carries the group seed. Trust it ONLY if it
        // re-derives the SIGNED group_id + blinding_key (that binding authenticates the otherwise
        // unsigned seed). When valid, this is our own group and we hold admin secrets again.
        var recoveredSeedHex: String? = nil
        let myXOnlyPubHex: String? = WalletManager.shared.getPrivateKey().flatMap { try? schnorrXOnlyPublicKey(from: $0).hexString }
        if let seedHex = payload.groupSeed, let seed = Data(hexString: seedHex),
           let gid = Data(hexString: payload.groupId),
           let myPub = myXOnlyPubHex, payload.adminSigningPub == myPub {
            let derivedId = GroupCipher.deriveGroupId(groupSeed: seed).hexString
            let derivedBlinding = GroupCipher.deriveBlindingKey(groupSeed: seed, groupId: gid).hexString
            if derivedId == payload.groupId && derivedBlinding == payload.blindingKey { recoveredSeedHex = seedHex }
        }
        // Archive the root being replaced. This is THE line that keeps a non-admin member's
        // history: without it, the arrival of a rotated root made every message from the previous
        // epoch undecryptable and the thread rendered empty from that moment on.
        var previousRoots = existingBag?.previousRoots ?? [:]
        if let existingBag, existingBag.currentEpoch != payload.epoch, !existingBag.groupRootEpoch.isEmpty {
            previousRoots[String(existingBag.currentEpoch)] = existingBag.groupRootEpoch
        }
        var bag = GroupBag(
            groupId: payload.groupId,
            groupSeed: recoveredSeedHex ?? existingBag?.groupSeed,
            groupRootEpoch: payload.groupRootEpoch,
            blindingKey: payload.blindingKey,
            currentEpoch: payload.epoch,
            deviceId: deviceId,
            msgCounter: preservedCounter,
            // A recovered admin group already has its recovery invite on chain for this epoch.
            selfInviteEpoch: recoveredSeedHex != nil ? payload.epoch : existingBag?.selfInviteEpoch,
            previousRoots: previousRoots.isEmpty ? nil : previousRoots,
            rosterVersion: payload.rosterVersion ?? existingBag?.rosterVersion,
            replacedRoots: existingBag?.replacedRoots
        )
        // another root for the same epoch: messages went out under the one it replaces too (audit 2027-01-01 M3)
        if let existingBag, existingBag.currentEpoch == payload.epoch,
           bag.keepReplacedRoot(existingBag.groupRootEpoch, epoch: payload.epoch) {
            noteAwaitingRoot(payload.groupId, epoch: payload.epoch, currentEpoch: payload.epoch)
        }

        var members: [GroupMember] = []
        for address in payload.members {
            guard let xOnlyPub = KaspaAddress.publicKey(from: address) else { continue }
            let isAdminMember = xOnlyPub.hexString == payload.adminSigningPub
            members.append(GroupMember(address: address, xOnlyPubKeyHex: xOnlyPub.hexString, isAdmin: isAdminMember, displayName: nil))
        }

        let hrp = AppSettings.load().networkType == .mainnet ? "kaspa" : "kaspatest"
        let derivedAdminAddress = KaspaAddress(hrp: hrp, type: .pubKey, payload: Data(hexString: payload.adminSigningPub) ?? Data()).address
        let adminAddress = derivedAdminAddress.isEmpty
            ? (members.first(where: { $0.isAdmin })?.address ?? "")
            : derivedAdminAddress

        // The group keeps the date it was first stored (audit 2026-12-10-2 M8): every root used to
        // reset it to now, which pushed older @mentions out of the bell and empty groups to the top.
        let storedGroup = previousGroupForDiff ?? store.group(id: payload.groupId)
        let group = GroupChat(
            id: payload.groupId, name: payload.name, adminAddress: adminAddress, adminXOnlyPubKeyHex: payload.adminSigningPub,
            members: members, currentEpoch: payload.epoch, createdAt: storedGroup?.createdAt ?? Date(),
            isAdmin: WalletManager.shared.currentWallet?.publicAddress == adminAddress
        )
        // A root that changes nothing (a same-epoch re-delivery) writes nothing (M8): no Keychain
        // write, save, publish or extension sync.
        if let existingBag, let storedGroup, groupMessages[group.id] != nil,
           groups.contains(where: { $0.id == group.id }),
           Self.sameBag(existingBag, bag), Self.sameGroup(storedGroup, group) {
            return
        }
        try? keychain.saveGroupBag(bag)
        store.upsertGroup(group)
        groups = store.allGroups()
        SharedDataManager.syncGroupsForExtension()
        if groupMessages[group.id] == nil {
            groupMessages[group.id] = []
        }
        if let prev = previousRosterForDiff {
            recordFormerMembers(groupId: group.id, oldMembers: prev, newMembers: members, lastEpoch: payload.epoch > 0 ? payload.epoch - 1 : 0, removedAt: blockTime)
            insertMembershipSystemMessages(groupId: group.id, oldMembers: prev, newMembers: members)
        }
        // Rename line for members (the admin emits its own in renameGroup); "You" on the admin's
        // own other devices.
        if let previous = previousGroupForDiff, previous.name != group.name {
            let who = group.isAdmin ? "You" : groupMemberLabel(group.adminAddress, fallback: nil)
            insertGroupSystemLine(group.id, "\(who) changed the group name to \"\(group.name)\"")
        }
        loadMessages(for: group.id)
        updateScanningStateIfNeeded()
    }

    /// Every field of a bag a root sets (audit 2026-12-10-2 M8).
    private static func sameBag(_ a: GroupBag, _ b: GroupBag) -> Bool {
        a.groupId == b.groupId && a.groupSeed == b.groupSeed && a.groupRootEpoch == b.groupRootEpoch
            && a.blindingKey == b.blindingKey && a.currentEpoch == b.currentEpoch && a.deviceId == b.deviceId
            && a.msgCounter == b.msgCounter && a.selfInviteEpoch == b.selfInviteEpoch
            && (a.previousRoots ?? [:]) == (b.previousRoots ?? [:]) && a.rosterVersion == b.rosterVersion
            && (a.replacedRoots ?? [:]) == (b.replacedRoots ?? [:])
    }

    /// The stored group against the one a root would store: name, admin, epoch and roster.
    private static func sameGroup(_ stored: GroupChat, _ new: GroupChat) -> Bool {
        stored.name == new.name && stored.adminAddress == new.adminAddress
            && stored.adminXOnlyPubKeyHex == new.adminXOnlyPubKeyHex && stored.currentEpoch == new.currentEpoch
            && stored.isAdmin == new.isAdmin
            && stored.members.map { [$0.address, $0.xOnlyPubKeyHex, String($0.isAdmin)] }
                == new.members.map { [$0.address, $0.xOnlyPubKeyHex, String($0.isAdmin)] }
    }

    // MARK: - Catch-up Sync

    /// The catch-up pass running now and the account it's for (audit 2026-12-17-2).
    private var catchUpSyncRun: (account: String, token: UUID)?
    /// A catch-up was asked for while one ran: it goes once more.
    private var catchUpSyncAgain = false
    /// When the running pass began reading, nil before it has; and when the last finished one did (audit 2026-12-21 B1).
    private var catchUpSyncReadAt: Date?
    private var lastCatchUpSyncReadAt: (account: String, at: Date)?
    /// A pass that began reading this recently reads what a new request is for: back from the background, the app, the push
    /// queue and the group opened from the push each asked, and each made another full pass.
    private static let catchUpCoversFor: TimeInterval = 30

    /// Whether a catch-up for `account`, running or just done, already reads what a request now would (audit 2026-12-21 B1).
    /// One that hasn't begun reading always does; one that began within 30 s only while K is active, where the live pass and
    /// the open group's poll read what lands after (a push wake in the background has neither).
    /// `recent`: a pass that began reading within 30 s covers it too. Only for opening a group, whose own poll reads it from then
    /// on; a push for a message that landed after a pass read its lane isn't covered by that pass (audit 2026-12-21 review of B1).
    private func catchUpCoversRequestNow(account: String, recent: Bool = false) -> Bool {
        let running = catchUpSyncRun?.account == account
        if running, catchUpSyncReadAt == nil { return true }
        guard recent, AppActiveGate.isActive else { return false }
        let now = Date()
        if running, let readAt = catchUpSyncReadAt, now.timeIntervalSince(readAt) < Self.catchUpCoversFor { return true }
        if let last = lastCatchUpSyncReadAt, last.account == account, now.timeIntervalSince(last.at) < Self.catchUpCoversFor { return true }
        return false
    }

    /// Fetches missed `gcomm`/`gctl` history from the indexer, so a device that wasn't actively
    /// block-scanning while away (backgrounded, killed, or just closed) still catches up. Runs
    /// three kinds of sync object, each with its own persisted opaque cursor (see
    /// `groupCatchUpCursors`):
    ///  - `gcomm` per known group member (`blinded_group_id` is per-sender, not per-group, so
    ///    this queries once per member, using their blinded id recomputed from the group's shared
    ///    blindingKey).
    ///  - `gctl` by admin address, for groups already joined.
    ///  - `gctl` by our own wallet address (recipient-addressed) - runs unconditionally, even with
    ///    zero local groups, since this is what actually discovers "you were added to a group"
    ///    without needing to already know the admin. This replaced the indexer's old
    ///    fan-out-to-every-device push fallback for that same case.
    /// `force`: go once more even when the running pass began reading just now (a group just joined).
    func performCatchUpSync(force: Bool = false) async {
        guard hasActiveWallet else { return }
        guard let wallet = WalletManager.shared.currentWallet else { return }
        // One pass per account at a time (audit 2026-12-17-2): foreground, pull to refresh, the
        // sweep and push all start one, and two at once sent the self root and tombstones twice,
        // each a fee. A call while one runs asks it to go once more when it's done (a group just
        // joined is read then); a pass for an account left since doesn't hold the new one's back.
        // Not when the running pass hasn't begun reading yet: it reads what this asks for (audit 2026-12-21 B1).
        if catchUpSyncRun?.account == wallet.publicAddress {
            if force || !catchUpCoversRequestNow(account: wallet.publicAddress) { catchUpSyncAgain = true }
            return
        }
        let runToken = UUID()
        catchUpSyncRun = (wallet.publicAddress, runToken)
        defer {
            if catchUpSyncRun?.token == runToken {
                catchUpSyncRun = nil
                catchUpSyncReadAt = nil
            }
        }
        repeat {
            catchUpSyncAgain = false
            catchUpSyncReadAt = nil
            await runCatchUpSync()
            if let readAt = catchUpSyncReadAt, catchUpSyncRun?.token == runToken {
                lastCatchUpSyncReadAt = (wallet.publicAddress, readAt)
            }
        } while catchUpSyncAgain
            && catchUpSyncRun?.token == runToken
            && WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress
    }

    private func runCatchUpSync() async {
        guard hasActiveWallet else { return }
        guard let wallet = WalletManager.shared.currentWallet else { return }
        // Every backfill below is a paid transaction: never from a push wake or with K in the background (audit
        // 2026-12-20, Low); the next pass with K open sends what's owed.
        let mayPay = AppActiveGate.isActive

        // Backfill recovery invites for any admin group that lacks one for its current epoch —
        // i.e. every group created before this feature existed. One-time per group per epoch;
        // once on chain, a seedless import of this wallet rediscovers the group with no backup.
        if mayPay, let privateKey = WalletManager.shared.getPrivateKey() {
            for group in groups where group.isAdmin {
                // signed with this account's key only while it's the one signed in: never the old one's groups as the
                // account switched to (audit 2026-12-08-3 M13)
                guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { return }
                guard let bag = try? keychain.loadGroupBag(groupId: group.id),
                      bag.groupSeed != nil, bag.selfInviteEpoch != bag.currentEpoch else { continue }
                try? await sendSelfRootControlMessage(group: group, bag: bag, privateKey: privateKey)
            }
        }
        // Backfill delete markers for groups deleted while offline (or whose publish failed).
        guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { return }
        let tombState = loadTombstoneState()
        for entry in tombState.deleted where mayPay && !tombState.published.contains(entry) {
            // the old account's markers are never published as the account switched to (audit 2026-12-08-3 M13)
            guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { return }
            let parts = entry.split(separator: ":")
            try? await publishGroupTombstone(String(parts[0]), adminSigningPub: parts.count == 2 ? String(parts[1]) : nil,
                                             owner: wallet.publicAddress)
        }
        guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { return }
        // the account this pass is for, checked after every await of its first phase too (audit 2026-12-08-4 L33)
        let startGeneration = walletGeneration
        let stillThisAccount = { [weak self] in
            self?.walletGeneration == startGeneration && WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress
        }
        if mayPay { await publishGroupAnswers() }
        guard stillThisAccount() else { return }
        // what's on the indexer or chain from here on is read by this pass (audit 2026-12-21 B1)
        catchUpSyncReadAt = Date()

        // Not while the indexer is down: what's missed is read from the chain instead.
        if await KasiaAPIClient.shared.shouldSkipIndexer() {
            guard stillThisAccount() else { return }
            await catchUpGroupsFromChain()
            return
        }
        guard stillThisAccount() else { return }

        let restoringKeys = prepareToRestoreMissingGroupKeys()
        beginQuantumSafeCatchUpIfNeeded()
        rewalkForLostGroupsOnce(recipientAddress: wallet.publicAddress)

        await catchUpGroupControlByRecipient(recipientAddress: wallet.publicAddress)
        guard stillThisAccount() else { return }
        // after the catch-up: an admin's second device must not sign a roster it hasn't updated
        if mayPay { await resendSignedRootsToLegacyGroups() }
        guard stillThisAccount() else { return }
        // keys a membership change still owes members, beside the catch-up, not before it (audit 2026-12-10-5 M5)
        if !groupRootOwed.isEmpty { Task { [weak self] in await self?.resendOwedRoots() } }
        // groups every member of which can now get quantum-safe keys
        Task { [weak self] in await self?.upgradeGroupsToQuantumSafeIfReady() }

        // Pass 1 - CONTROL first. gctl carries epoch advances + the new epoch's root (and roster
        // changes). A non-admin who was offline when the admin added/removed a member holds no root
        // for the new epoch, so any message sent at that epoch would be rejected ("no root for
        // epoch") AND its catch-up cursor would advance past it, losing it permanently. Ingesting
        // control before messages guarantees we hold the latest root/roster before decrypting.
        for group in groups where !group.adminAddress.isEmpty {
            guard stillThisAccount() else { return }
            await catchUpGroupControl(adminAddress: group.adminAddress)
        }
        guard stillThisAccount() else { return }
        noteEpochsFromQuantumSafeCatchUp(recipientAddress: wallet.publicAddress)
        rereadGroupsWithLateRoots()

        // Pass 2 - MESSAGES. Re-read `groups` (control catch-up above may have changed rosters/epoch)
        // so newly-added members are queried too and the current-epoch root is available.
        let generation = walletGeneration
        for group in groups {
            // the account changed during an earlier group's await (audit 2026-12-01-3 C6)
            guard walletGeneration == generation else { return }
            // a late key's re-read (just above) walks this group's lanes from the start already (audit 2026-12-21 B7)
            if lateRootRereadsRunning.contains(group.id) { continue }
            guard let bag = try? keychain.loadGroupBag(groupId: group.id),
                  let blindingKey = Data(hexString: bag.blindingKey) else { continue }

            let blindedIds: [String] = catchUpLanePubKeys(for: group).compactMap { pubKeyHex in
                guard let memberPubKey = Data(hexString: pubKeyHex) else { return nil }
                return GroupCipher.deriveBlindedGroupId(blindingKey: blindingKey, memberXOnlyPubKey: memberPubKey).hexString
            }
            // Every member in one request where the indexer serves the batched endpoint
            // (GROUP_MESSAGES_INDEXER.md); one request per member where it does not.
            if await catchUpGroupMessagesBatched(groupId: group.id, blindedIds: blindedIds) { continue }
            for blindedId in blindedIds {
                await catchUpGroupMessages(groupId: group.id, blindedGroupIdHex: blindedId)
            }
        }
        // Nothing below is for the account that started this pass (audit 2026-12-01-3 C6).
        guard walletGeneration == generation else { return }

        // The indexer went down during this pass.
        let indexerDown = await KasiaAPIClient.shared.isIndexerDown
        // the account this pass is for, after that await too (audit 2026-12-08-5 L17)
        guard stillThisAccount() else { return }
        if indexerDown {
            await catchUpGroupsFromChain()
            return
        }

        // Groups and their history are both in hand now, so a seed re-import's rediscovered
        // groups can be marked read in one pass.
        seedImportReadMarkersIfNeeded()
        // only for the account this pass is for (L33)
        guard stillThisAccount() else { return }
        settlePendingSendsFromBeforeThisRun(walletAddress: wallet.publicAddress)

        // A restored group went off the push watch list while its keys were missing.
        if restoringKeys.contains(where: { !isGroupKeyMissing($0) }) {
            await PushNotificationManager.shared.updateWatchedAddresses()
        }
    }

    /// How far back the chain is read for groups while the indexer is down.
    private static let chainCatchUpLookbackMs: UInt64 = 3 * 24 * 60 * 60 * 1000
    /// Address -> newest row read from its chain history. In memory only: when the indexer's back
    /// it serves the outage window anyway.
    private var chainCatchUpCursors: [String: UInt64] = [:]
    /// `gctl` txid -> whether its sender was proven, once known.
    private var chainControlProofs: [String: Bool] = [:]
    private var isCatchingUpFromChain = false

    /// The catch-up with the indexer down: every `gcomm` and `gctl` is a transaction from its
    /// author to themselves, so each admin's and member's own history holds them. Control first,
    /// for the same reason as `performCatchUpSync`. The indexer's cursors stay where they are, so
    /// it serves the same window again when it's back, and the ingest dedupes by txId. Invites to
    /// groups this wallet doesn't know yet can't be found this way: those come from the block stream.
    ///
    /// Each address keeps its own cursor at the newest row seen, so a pass during an outage asks
    /// only for what's new, instead of re-reading days of history for every member, every time.
    private func catchUpGroupsFromChain() async {
        guard !isCatchingUpFromChain, let wallet = WalletManager.shared.currentWallet else { return }
        isCatchingUpFromChain = true
        defer { isCatchingUpFromChain = false }
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let rewound = allGroupsSinceBlockTime > Self.livePollRewindMs ? allGroupsSinceBlockTime - Self.livePollRewindMs : 0
        let since = max(rewound, nowMs - Self.chainCatchUpLookbackMs)
        let admins = Set(groups.map(\.adminAddress).filter { !$0.isEmpty })
        let members = Set(groups.flatMap { group in
            group.members.map(\.address) + recentFormerMembers(of: group.id).map(\.address)
        }).subtracting(admins)
        for address in Array(admins) + Array(members) {
            guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { return }
            let from = max(since, chainCatchUpCursors[address] ?? 0)
            guard let history = try? await KasiaAPIClient.shared.chainTransactions(address: address, since: from) else { continue }
            var newestSeen = from
            for tx in history {
                let isControl = tx.payloadHex.hasPrefix(Self.gctlPrefixHex) || tx.payloadHex.hasPrefix(Self.legacyGctlPrefixHex)
                let isMessage = tx.payloadHex.hasPrefix(Self.gcommPrefixHex) || tx.payloadHex.hasPrefix(Self.legacyGcommPrefixHex)
                if tx.senders.contains(address.lowercased()), isControl || isMessage,
                   let bytes = Data(hexString: tx.payloadHex),
                   let payload = String(data: bytes, encoding: .utf8) {
                    if isControl {
                        let proof = await chainControlProof(txId: tx.txId, sender: address, walletAddress: wallet.publicAddress)
                        guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { return }
                        // Not listed yet, or the REST API is struggling: stop this address here, so
                        // the next pass starts from this row. Order matters for control.
                        if proof == .unknown { break }
                        if proof == .proven {
                            handleIncomingControlMessage(Self.normalizeControlPayload(payload), senderAddress: address, blockTime: tx.blockTime)
                        }
                    } else if let parsed = GroupCipher.parseGroupMessagePayload(payload) {
                        handleIncomingGroupMessage(parsed, txId: tx.txId, blockTime: Int64(clamping: tx.blockTime))
                    }
                }
                // Capped at now: one row claiming a far-future time would freeze the cursor.
                newestSeen = max(newestSeen, min(tx.blockTime, nowMs))
            }
            chainCatchUpCursors[address] = newestSeen
        }
    }

    /// Whether a `gctl` row really came from `sender`: the history's sender list is only what the
    /// REST API reports. Remembered per transaction, so a pass doesn't check a row twice. Your own
    /// rows aren't asked about: `provenSender` proves someone else's inputs, and those rows
    /// authenticate themselves (a recovery root re-derives its seed, the rest are signed).
    private func chainControlProof(txId: String, sender: String, walletAddress: String) async -> ChatService.SenderProof {
        if sender.lowercased() == walletAddress.lowercased() { return .proven }
        if let known = chainControlProofs[txId] { return known ? .proven : .forged }
        let proof = await ChatService.shared.provenSender(of: txId, expected: sender, myAddress: walletAddress)
        if proof != .unknown {
            if chainControlProofs.count >= 20_000 { chainControlProofs.removeAll(keepingCapacity: true) }
            chainControlProofs[txId] = proof == .proven
        }
        return proof
    }

    // MARK: - Former members

    /// Keeps who a root (or this admin) just took out of a group, so a device catching up late can
    /// still accept what they said while they were in. A rejoiner's entry stays: the roster check
    /// passes first, and removing them again replaces it.
    private func recordFormerMembers(groupId: String, oldMembers: [GroupMember], newMembers: [GroupMember], lastEpoch: UInt64, removedAt: UInt64) {
        let current = Set(newMembers.map(\.address))
        let removed = oldMembers.filter { !current.contains($0.address) }
        guard !removed.isEmpty else { return }
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        var former = groupFormerMembers[groupId] ?? []
        former.removeAll { entry in removed.contains { $0.address == entry.address } }
        former += removed.map {
            FormerGroupMember(address: $0.address, xOnlyPubKeyHex: $0.xOnlyPubKeyHex, lastEpoch: lastEpoch, removedAt: removedAt > 0 ? removedAt : nowMs, recordedAt: nowMs)
        }
        groupFormerMembers[groupId] = Array(former.suffix(Self.maxFormerMembersPerGroup))
        saveScoped(groupFormerMembersKey, groupFormerMembers)
    }

    private func forgetFormerMembers(ofGroup groupId: String) {
        guard groupFormerMembers.removeValue(forKey: groupId) != nil else { return }
        saveScoped(groupFormerMembersKey, groupFormerMembers)
    }

    /// Whether `address` was in this group for `epoch` when this block was made. A block time at or
    /// after the removal doesn't count: they keep the old epoch's key, and could still sign with it.
    private func wasMember(_ address: String, ofGroup groupId: String, atEpoch epoch: UInt64, blockTime: Int64) -> Bool {
        guard blockTime > 0, let former = groupFormerMembers[groupId]?.first(where: { $0.address == address }) else { return false }
        return epoch <= former.lastEpoch && UInt64(blockTime) < former.removedAt
    }

    private func recentFormerMembers(of groupId: String) -> [FormerGroupMember] {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        return (groupFormerMembers[groupId] ?? []).filter { nowMs < $0.recordedAt + Self.formerMemberLaneMs }
    }

    /// The people whose lanes a catch-up reads: the roster, and anyone only lately gone from it.
    private func catchUpLanePubKeys(for group: GroupChat) -> [String] {
        group.members.map(\.xOnlyPubKeyHex) + recentFormerMembers(of: group.id).map(\.xOnlyPubKeyHex)
    }

    // MARK: - Own sends for the push extension

    /// This account's newest group sends, by account, in the App Group (`shared_group_own_sends_v1`,
    /// lowercased account -> txIds, newest 500): the push extension counts a reply as "to me" under
    /// "Only Notify if I'm Mentioned" only when it quotes one of them, as `isPersonalMessage` asks
    /// the stored original (audit 2026-12-10-5 M4). The envelope's `replyToSender` is the sender's claim.
    nonisolated static let ownGroupSendsKey = "shared_group_own_sends_v1"
    private static let ownGroupSendsAccounts = 10

    private static var ownSendsSyncTask: Task<Void, Never>?

    /// Both lists: the shared one reactions read, and the one by account. Coalesced into one run
    /// 2 s after the last call, with one store read for both: a restore files hundreds of own
    /// messages, and each read the store twice and wrote the App Group (audit 2026-12-10-6 B1).
    static func syncOwnSendsForExtension() {
        ownSendsSyncTask?.cancel()
        ownSendsSyncTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            await writeOwnSendsForExtension()
        }
    }

    private static func writeOwnSendsForExtension() async {
        guard let account = GroupStore.shared.currentWalletAddress else { return }
        let txIds = await GroupStore.shared.ownOutgoingTxIds(limit: 500)
        // the store still this account's
        guard !Task.isCancelled, GroupStore.shared.currentWalletAddress == account else { return }
        SharedDataManager.syncOwnGroupTxIdsForExtension(txIds: txIds)
        // a store not open yet never writes over the list
        guard !txIds.isEmpty, let defaults = UserDefaults(suiteName: "group.com.kachat.app") else { return }
        var all = defaults.dictionary(forKey: ownGroupSendsKey) as? [String: [String]] ?? [:]
        let key = account.lowercased()
        guard all[key] != txIds else { return }
        all[key] = txIds
        for other in Array(all.keys) where other != key && all.count > ownGroupSendsAccounts {
            all.removeValue(forKey: other)
        }
        defaults.set(all, forKey: ownGroupSendsKey)
    }

    /// Delete Account: that account's list goes (audit 2026-12-10-5 M4).
    static func forgetOwnSendsForExtension(forWallet address: String) {
        guard let defaults = UserDefaults(suiteName: "group.com.kachat.app"),
              var all = defaults.dictionary(forKey: ownGroupSendsKey) as? [String: [String]],
              all.removeValue(forKey: address.lowercased()) != nil else { return }
        if all.isEmpty { defaults.removeObject(forKey: ownGroupSendsKey) } else { defaults.set(all, forKey: ownGroupSendsKey) }
    }

    // MARK: - Signed rosters for older groups

    /// Rosters on groups made before signed rosters are only as good as the delivery that brought
    /// them. Once per such group, the admin sends every member a root with a signed roster
    /// (`completeJoin` then holds them to it). A send that fails is tried again by the next
    /// catch-up, for that member only: the outbox is written before the first send, because
    /// the send itself sets `rosterVersion`, which is what marks a group as already done.
    private func resendSignedRootsToLegacyGroups() async {
        guard !isResendingSignedRoots,
              let wallet = WalletManager.shared.currentWallet,
              let privateKey = WalletManager.shared.getPrivateKey() else { return }
        isResendingSignedRoots = true
        defer { isResendingSignedRoots = false }

        for group in groups where group.isAdmin {
            guard let bag = try? keychain.loadGroupBag(groupId: group.id),
                  bag.groupSeed != nil, bag.rosterVersion == nil, groupSignedRootOutbox[group.id] == nil else { continue }
            groupSignedRootOutbox[group.id] = group.members.map(\.address).filter { $0 != wallet.publicAddress }
            saveScoped(groupSignedRootOutboxKey, groupSignedRootOutbox)
            // The same account's other devices are held to it too.
            try? await sendSelfRootControlMessage(group: group, bag: bag, privateKey: privateKey)
            guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { return }
        }

        for (groupId, owed) in groupSignedRootOutbox {
            guard let group = groups.first(where: { $0.id == groupId }), group.isAdmin,
                  let bag = try? keychain.loadGroupBag(groupId: groupId) else {
                groupSignedRootOutbox.removeValue(forKey: groupId)
                saveScoped(groupSignedRootOutboxKey, groupSignedRootOutbox)
                continue
            }
            // Someone removed since then isn't owed anything.
            var remaining = owed.filter { address in group.members.contains { $0.address == address } }
            while let address = remaining.first {
                do {
                    try await sendRootControlMessage(group: group, bag: bag, to: address, privateKey: privateKey)
                } catch {
                    break
                }
                guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { return }
                remaining.removeFirst()
                groupSignedRootOutbox[groupId] = remaining
                saveScoped(groupSignedRootOutboxKey, groupSignedRootOutbox)
            }
            if remaining.isEmpty {
                groupSignedRootOutbox.removeValue(forKey: groupId)
                saveScoped(groupSignedRootOutboxKey, groupSignedRootOutbox)
            }
        }
    }

    /// A send still pending from before this run started stays on Sending for good with nothing left
    /// working on it. Once per account, after its first catch-up has brought in any copy that did get
    /// delivered: that copy replaces it, and anything else is marked Not confirmed.
    private func settlePendingSendsFromBeforeThisRun(walletAddress: String) {
        guard leftoverPendingSendsCheckedWallets.insert(walletAddress).inserted else { return }
        let settled = store.settlePendingMessages(sentBeforeMs: runStartedAtMs)
        // Not confirmed, not Failed: it may have gone out (audit 2026-11-29 G4).
        for row in settled.unconfirmed {
            if let index = groupMessages[row.groupId]?.firstIndex(where: { $0.txId == row.txId }) {
                groupMessages[row.groupId]?[index].deliveryStatus = .warning
            }
        }
        for row in settled.removed {
            groupMessages[row.groupId]?.removeAll { $0.txId == row.txId }
        }
    }

    /// Whether this account's keys for the group are really gone, as opposed to a Keychain that
    /// couldn't be read just now.
    private func isGroupKeyMissing(_ groupId: String) -> Bool {
        do {
            return try keychain.loadGroupBag(groupId: groupId) == nil
        } catch {
            return false
        }
    }

    /// A listed group with no keys reads as an empty thread, and catch-up alone never brings them
    /// back: its cursors are already past the root that carried them. So those streams are walked
    /// again, and the root rewrites the keys through `completeJoin`, still from the admin this
    /// device has on record. Once per launch for a group, since one whose root can't be found would
    /// otherwise walk everything on every catch-up. Returns the groups being restored.
    private func prepareToRestoreMissingGroupKeys() -> [String] {
        var restoring: [String] = []
        for group in groups where isGroupKeyMissing(group.id) {
            let attempt = "\(currentWalletAddress ?? "")|\(group.id)"
            guard groupKeyRestoreAttempts.insert(attempt).inserted else { continue }
            AppLog.log("[GroupChatService] No keys for %@ - walking its streams again to restore them", String(group.id.prefix(12)))
            resetCatchUpCursors(for: group)
            restoring.append(group.id)
        }
        return restoring
    }

    /// Drops every cursor a group's repair depends on, so each stream is walked from the start -
    /// and the CONTROL streams matter more than the message ones. Dropping only `gcomm`
    /// re-downloaded pre-rotation ciphertext while the control cursors stayed put, so the epoch
    /// roots needed to read it were never re-acquired: the refresh did real work and changed nothing
    /// you could see. `gctl-recipient` carries this device's own invites and `gctl` the admin's
    /// rotations; both are shared with other groups, which is fine - a re-walk is idempotent
    /// everywhere.
    private func resetCatchUpCursors(for group: GroupChat) {
        var keysToReset: Set<String> = ["gctl-recipient|\(WalletManager.shared.currentWallet?.publicAddress.lowercased() ?? "")"]
        if !group.adminAddress.isEmpty {
            keysToReset.insert("gctl|\(group.adminAddress.lowercased())")
        }
        for key in groupCatchUpCursors.keys where key.hasPrefix("gcomm|\(group.id)|") {
            keysToReset.insert(key)
        }
        for key in keysToReset {
            groupCatchUpCursors.removeValue(forKey: key)
            // Also clear the one-shot deep-backfill mark, or the walk stops at the first page
            // instead of going back through the whole stream.
            groupDeepBackfilled.remove(key)
        }
        saveGroupCatchUpCursors()
        saveScoped(groupDeepBackfilledKey, Array(groupDeepBackfilled))
    }

    /// Why the last repair could not keep a message. Populated only while `forceRefresh` runs,
    /// so a refresh that recovers nothing can say WHICH wall it hit instead of just "0".
    struct GroupRefreshRejections: Equatable {
        var noRootForEpoch = 0
        var senderNotInRoster = 0
        var decryptFailed = 0
        var epochRootsArchived = 0
        var isEmpty: Bool { noRootForEpoch == 0 && senderNotInRoster == 0 && decryptFailed == 0 }
    }

    /// Non-nil only for the duration of a `forceRefresh`.
    private(set) var refreshRejections: GroupRefreshRejections?

    /// Groups that turned a message away for an epoch newer than the keys held (audit 2026-12-20 M5): the catch-up's
    /// cursors moved past it, so when that epoch's root comes the group's message lanes are read again from the start
    /// (`rereadGroupMessagesAfterLateRoot`; ingest dedupes by txId and message id). Saved per account, group id -> the newest epoch
    /// turned away, and dropped only once the re-read ran: the root often comes in a later launch, its cursors already past the rows.
    private var groupsAwaitingNewerRoot: [String: UInt64] = [:]
    private var lateRootRereadsRunning: Set<String> = []
    private let groupAwaitingRootKey = "kachat_group_awaiting_root_v1"
    /// The lowest epoch above the awaited one that was turned away too: waited for next, once the awaited one's re-read is
    /// through. Keeping the lowest, never the highest, means a member's made-up epoch can't hide a real one (audit 2026-12-21
    /// review of M3).
    private var groupsAwaitingLaterRoot: [String: UInt64] = [:]
    private let groupAwaitingLaterRootKey = "kachat_group_awaiting_later_root_v1"
    /// How far above the epoch held a turned-away message's epoch is believed (audit 2026-12-21 M3): the epoch is the sender's
    /// own, and one far ahead (near UInt64.max) kept the group waiting for a key that never comes, every real one ignored.
    private static let lateRootEpochWindow: UInt64 = 8

    private static func lateRootTop(_ currentEpoch: UInt64) -> UInt64 {
        currentEpoch > UInt64.max - lateRootEpochWindow ? UInt64.max : currentEpoch + lateRootEpochWindow
    }

    /// Notes a message turned away for a newer epoch: only within the window, keeping the newest real one there.
    private func noteAwaitingNewerRoot(_ groupId: String, epoch: UInt64, currentEpoch: UInt64) {
        let top = Self.lateRootTop(currentEpoch)
        guard epoch > currentEpoch, epoch <= top else { return }
        noteAwaitingRoot(groupId, epoch: epoch, currentEpoch: currentEpoch)
    }

    private func noteAwaitingRoot(_ groupId: String, epoch: UInt64, currentEpoch: UInt64) {
        let top = Self.lateRootTop(currentEpoch)
        // the lowest is awaited first and the next lowest waits behind it; anything past the window is a made-up epoch
        let held = [groupsAwaitingNewerRoot[groupId], groupsAwaitingLaterRoot[groupId]].compactMap { $0 }.filter { $0 <= top }
        let lowest = Array(Set(held + [epoch])).sorted()
        groupsAwaitingNewerRoot[groupId] = lowest[0]
        groupsAwaitingLaterRoot[groupId] = lowest.count > 1 ? lowest[1] : nil
        saveScoped(groupAwaitingRootKey, groupsAwaitingNewerRoot)
        saveScoped(groupAwaitingLaterRootKey, groupsAwaitingLaterRoot)
    }

    /// A K from before quantum-safe groups couldn't open their keys (a box, or the admin's own copy) and moved its control cursors
    /// past them, so 5.6 never asked for them again (2026-12-21, found by K Desktop). Once per account the control streams are walked
    /// from the start again; the cursors dropped here are saved, so a walk cut short starts over by itself.
    private let groupQuantumSafeCaughtUpKey = "kachat_group_pq_caught_up_v1"
    /// Group id -> the epoch held before that walk: one that brings a newer one has messages that were turned away unnoted (that K
    /// kept no list), so they're read again too. Empty once the walk is through.
    private var groupEpochsBeforeCatchUp: [String: UInt64] = [:]
    private let groupEpochsBeforeCatchUpKey = "kachat_group_pq_epochs_before_v1"

    private func beginQuantumSafeCatchUpIfNeeded() {
        guard (loadScoped(groupQuantumSafeCaughtUpKey) as Bool?) != true, QuantumSafeAccount.keys() != nil,
              WalletManager.shared.getPrivateKey() != nil else { return }
        for group in groups {
            guard let bag = try? keychain.loadGroupBag(groupId: group.id) else { continue }
            groupEpochsBeforeCatchUp[group.id] = bag.currentEpoch
        }
        saveScoped(groupEpochsBeforeCatchUpKey, groupEpochsBeforeCatchUp)
        let control = Set(groupCatchUpCursors.keys).union(groupDeepBackfilled).filter { $0.hasPrefix("gctl|") || $0.hasPrefix("gctl-recipient|") }
        for key in control {
            groupCatchUpCursors.removeValue(forKey: key)
            groupDeepBackfilled.remove(key)
        }
        saveGroupCatchUpCursors()
        saveScoped(groupDeepBackfilledKey, Array(groupDeepBackfilled))
        saveScoped(groupQuantumSafeCaughtUpKey, true)
        AppLog.log("[GroupChatService] Quantum-safe groups: reading the group keys again, for any an older K couldn't open")
    }

    /// Until 2027-01-01 a reinstalled K refused the admin's own copies of its groups (`completeJoin`) and read past them: once per
    /// account they're read again, so those groups come back.
    private let groupLostRewalkKey = "kachat_group_lost_rewalk_v1"

    private func rewalkForLostGroupsOnce(recipientAddress: String) {
        guard (loadScoped(groupLostRewalkKey) as Bool?) != true else { return }
        let key = "gctl-recipient|\(recipientAddress.lowercased())"
        groupCatchUpCursors.removeValue(forKey: key)
        groupDeepBackfilled.remove(key)
        saveGroupCatchUpCursors()
        saveScoped(groupDeepBackfilledKey, Array(groupDeepBackfilled))
        saveScoped(groupLostRewalkKey, true)
    }

    /// After a control pass: the groups it brought a newer epoch for wait for their messages to be read again.
    private func noteEpochsFromQuantumSafeCatchUp(recipientAddress: String) {
        guard !groupEpochsBeforeCatchUp.isEmpty else { return }
        for (groupId, before) in groupEpochsBeforeCatchUp {
            guard let bag = try? keychain.loadGroupBag(groupId: groupId), bag.currentEpoch > before else { continue }
            groupEpochsBeforeCatchUp[groupId] = bag.currentEpoch
            // one held past the window is a sender's made-up epoch, never kept over this (audit 2026-12-21 M3)
            let held = groupsAwaitingNewerRoot[groupId].flatMap { $0 <= Self.lateRootTop(bag.currentEpoch) ? $0 : nil }
            groupsAwaitingNewerRoot[groupId] = max(held ?? 0, bag.currentEpoch)
        }
        saveScoped(groupAwaitingRootKey, groupsAwaitingNewerRoot)
        let streams = ["gctl-recipient|\(recipientAddress.lowercased())"]
            + groups.filter { !$0.adminAddress.isEmpty }.map { "gctl|\($0.adminAddress.lowercased())" }
        if streams.allSatisfy({ groupDeepBackfilled.contains($0) }) { groupEpochsBeforeCatchUp = [:] }
        saveScoped(groupEpochsBeforeCatchUpKey, groupEpochsBeforeCatchUp)
    }

    /// Re-reads every waiting group (or `only` that one) whose keys have reached the epoch it turned messages away for. Run when a root
    /// lands and after each catch-up's control pass, which covers a root re-delivered unchanged (skipped before it reaches here).
    private func rereadGroupsWithLateRoots(only: String? = nil) {
        var dropped = false
        for (groupId, epoch) in groupsAwaitingNewerRoot where only == nil || only == groupId {
            guard let bag = try? keychain.loadGroupBag(groupId: groupId) else { continue }
            // saved by an older build from a sender's made-up epoch: never reached (audit 2026-12-21 M3)
            if epoch > Self.lateRootTop(bag.currentEpoch) {
                groupsAwaitingNewerRoot.removeValue(forKey: groupId)
                dropped = true
                continue
            }
            if bag.currentEpoch >= epoch { rereadGroupMessagesAfterLateRoot(groupId) }
        }
        if dropped { saveScoped(groupAwaitingRootKey, groupsAwaitingNewerRoot) }
    }

    private func rereadGroupMessagesAfterLateRoot(_ groupId: String) {
        guard groupsAwaitingNewerRoot[groupId] != nil, !lateRootRereadsRunning.contains(groupId),
              let bag = try? keychain.loadGroupBag(groupId: groupId),
              let blindingKey = Data(hexString: bag.blindingKey),
              let group = groups.first(where: { $0.id == groupId }) else { return }
        lateRootRereadsRunning.insert(groupId)
        for key in groupCatchUpCursors.keys where key.hasPrefix("gcomm|\(groupId)|") {
            groupCatchUpCursors.removeValue(forKey: key)
            groupDeepBackfilled.remove(key)
        }
        saveGroupCatchUpCursors()
        saveScoped(groupDeepBackfilledKey, Array(groupDeepBackfilled))
        let blindedIds: [String] = catchUpLanePubKeys(for: group).compactMap { pubKeyHex in
            guard let memberPubKey = Data(hexString: pubKeyHex) else { return nil }
            return GroupCipher.deriveBlindedGroupId(blindingKey: blindingKey, memberXOnlyPubKey: memberPubKey).hexString
        }
        let generation = walletGeneration
        Task { [weak self] in
            guard let self else { return }
            defer { self.lateRootRereadsRunning.remove(groupId) }
            guard self.walletGeneration == generation else { return }
            if !(await self.catchUpGroupMessagesBatched(groupId: groupId, blindedIds: blindedIds)) {
                for blindedId in blindedIds {
                    await self.catchUpGroupMessages(groupId: groupId, blindedGroupIdHex: blindedId)
                }
            }
            // done only for the account it ran for; an epoch turned away meanwhile (higher) keeps it waiting
            guard self.walletGeneration == generation,
                  let need = self.groupsAwaitingNewerRoot[groupId], bag.currentEpoch >= need else { return }
            // an epoch turned away above the one just read waits next (or is already here: read again for it too)
            if let later = self.groupsAwaitingLaterRoot.removeValue(forKey: groupId), later > need {
                self.groupsAwaitingNewerRoot[groupId] = later
            } else {
                self.groupsAwaitingNewerRoot.removeValue(forKey: groupId)
            }
            self.saveScoped(self.groupAwaitingRootKey, self.groupsAwaitingNewerRoot)
            self.saveScoped(self.groupAwaitingLaterRootKey, self.groupsAwaitingLaterRoot)
            if let next = self.groupsAwaitingNewerRoot[groupId], let now = try? self.keychain.loadGroupBag(groupId: groupId),
               now.currentEpoch >= next {
                // after this read's own end (it's still marked running here)
                Task { @MainActor [weak self] in self?.rereadGroupMessagesAfterLateRoot(groupId) }
            }
        }
    }

    /// Live state for `forceRefresh`, so a repair that walks the whole chain reads as real work
    /// rather than a spinner that might mean nothing. nil while idle.
    @Published private(set) var refreshProgress: GroupRefreshProgress?

    struct GroupRefreshProgress: Equatable {
        enum Phase: Equatable {
            case invites
            case control
            case messages(done: Int, total: Int)
            case rebuilding
            case finished(recovered: Int, rejections: GroupRefreshRejections)

            var label: String {
                switch self {
                case .invites: return AppLocalization.string("Re-reading your group invites")
                case .control: return AppLocalization.string("Re-reading roster and epoch keys")
                case .messages(let done, let total):
                    return String(format: AppLocalization.string("Re-fetching messages (%lld of %lld members)"), done, total)
                case .rebuilding: return AppLocalization.string("Decrypting history")
                case .finished: return AppLocalization.string("Done")
                }
            }
        }

        var groupId: String
        var phase: Phase
    }

    /// Clears the finished state once the user dismisses the progress sheet.
    func clearRefreshProgress() {
        refreshProgress = nil
    }

    /// Groups currently being force-refreshed, so the button can show progress and refuse a
    /// second tap.
    @Published private(set) var refreshingGroupIds: Set<String> = []

    /// Re-fetches everything this device is entitled to see in one group, from the beginning.
    ///
    /// Ordinary catch-up is cursor-based: each (group, member) stream remembers where it got to
    /// and asks only for what is newer. That is right for routine sync and useless as a repair
    /// tool - if a cursor ever advanced past a message (an epoch this device could not decrypt at
    /// the time, an ingest that failed, a roster it did not yet know about), no amount of waiting
    /// will go back for it. This drops those cursors and walks the streams again.
    ///
    /// Control comes first for the same reason `performCatchUpSync` does it in that order: the
    /// roster and the current epoch's root have to be in hand before the messages are decrypted,
    /// or the messages get rejected and the fresh cursor advances past them all over again.
    func forceRefresh(groupId: String) async {
        guard !refreshingGroupIds.contains(groupId) else { return }
        guard let group = groups.first(where: { $0.id == groupId }) else { return }
        refreshingGroupIds.insert(groupId)
        defer { refreshingGroupIds.remove(groupId) }
        let messagesBefore = groupMessages[groupId]?.count ?? 0
        refreshRejections = GroupRefreshRejections()
        defer { refreshRejections = nil }
        refreshProgress = GroupRefreshProgress(groupId: groupId, phase: .invites)

        resetCatchUpCursors(for: group)

        if let wallet = WalletManager.shared.currentWallet {
            await catchUpGroupControlByRecipient(recipientAddress: wallet.publicAddress)
        }
        refreshProgress = GroupRefreshProgress(groupId: groupId, phase: .control)
        if !group.adminAddress.isEmpty {
            await catchUpGroupControl(adminAddress: group.adminAddress)
        }

        // Re-read the group: control catch-up may have changed the roster or the epoch.
        guard let refreshed = groups.first(where: { $0.id == groupId }),
              let bag = try? keychain.loadGroupBag(groupId: groupId),
              let blindingKey = Data(hexString: bag.blindingKey) else {
            refreshProgress = GroupRefreshProgress(groupId: groupId, phase: .finished(recovered: 0, rejections: refreshRejections ?? GroupRefreshRejections()))
            return
        }
        // Everyone ever removed too: this is the walk for finding what was missed.
        let lanePubKeys = refreshed.members.map(\.xOnlyPubKeyHex) + (groupFormerMembers[groupId] ?? []).map(\.xOnlyPubKeyHex)
        let total = lanePubKeys.count
        for (index, pubKeyHex) in lanePubKeys.enumerated() {
            refreshProgress = GroupRefreshProgress(groupId: groupId, phase: .messages(done: index, total: total))
            guard let memberPubKey = Data(hexString: pubKeyHex) else { continue }
            let blindedGroupId = GroupCipher.deriveBlindedGroupId(blindingKey: blindingKey, memberXOnlyPubKey: memberPubKey)
            await catchUpGroupMessages(groupId: groupId, blindedGroupIdHex: blindedGroupId.hexString)
        }
        refreshProgress = GroupRefreshProgress(groupId: groupId, phase: .rebuilding)
        loadMessages(for: groupId)
        // `loadMessages` decrypts off the main actor and publishes back, so the count is not
        // final the instant it returns - wait briefly for the store read to land rather than
        // reporting zero recovered for a refresh that actually worked.
        try? await Task.sleep(nanoseconds: 700_000_000)
        let recovered = max(0, (groupMessages[groupId]?.count ?? 0) - messagesBefore)
        let rejections = refreshRejections ?? GroupRefreshRejections()
        AppLog.log("[GroupChatService] Refresh of %@ finished: recovered %d, archived %d epoch roots, rejected %d (no root) / %d (sender not in roster) / %d (decrypt failed)",
                   String(groupId.prefix(12)), recovered, rejections.epochRootsArchived,
                   rejections.noRootForEpoch, rejections.senderNotInRoster, rejections.decryptFailed)
        refreshProgress = GroupRefreshProgress(groupId: groupId, phase: .finished(recovered: recovered, rejections: rejections))
    }

    /// Pages until the indexer runs out, rather than taking one 50-message page per sync.
    ///
    /// One page per sync meant a group whose history is longer than 50 messages could only ever
    /// catch up 50 at a time, once per sync - so a freshly imported wallet joined a busy group
    /// and saw a fragment of it, with the rest arriving over however many syncs it took. The
    /// cursor advances per page, so an interrupted run resumes where it stopped rather than
    /// refetching.
    private func catchUpGroupMessages(groupId: String, blindedGroupIdHex: String) async {
        let syncKey = "gcomm|\(groupId)|\(blindedGroupIdHex)"
        // The first run per key starts from NOTHING, not from the stored cursor - see
        // `groupDeepBackfilled`. Everything a pre-paging sync skipped lives before that cursor,
        // and walking forward from it can never reach any of it.
        let isDeepBackfill = !groupDeepBackfilled.contains(syncKey)
        var cursor: String? = isDeepBackfill ? nil : groupCatchUpCursors[syncKey]
        // 40 x 50 = 2000 messages in one run - far beyond any real group, and a bound so a
        // misbehaving cursor cannot loop forever.
        var pagesLeft = 40
        let generation = walletGeneration
        while pagesLeft > 0 {
            pagesLeft -= 1
            do {
                let messages = try await KasiaAPIClient.shared.getGroupMessages(
                    blindedGroupId: blindedGroupIdHex, limit: 50, cursor: cursor
                )
                // Another account now (audit 2026-12-01-3 C6): this page and its cursor are the
                // old one's.
                guard walletGeneration == generation else { return }
                if messages.isEmpty {
                    markDeepBackfilled(syncKey)
                    return
                }
                cursor = messages.last?.cursor
                // one store save for the page (audit 2026-12-10 M7)
                store.performBatch {
                    for msg in messages {
                        guard let payloadString = Self.reconstructPayloadString(prefix: Self.gcommPrefix, messagePayloadHex: msg.messagePayload),
                              let parsed = GroupCipher.parseGroupMessagePayload(payloadString) else { continue }
                        handleIncomingGroupMessage(parsed, txId: msg.txId, blockTime: Int64(clamping: msg.blockTime))
                    }
                }
                // Cursor AFTER the page is ingested, never before. Written first, an
                // interruption between the write and the ingest - backgrounded, killed, wallet
                // switched - left the cursor sitting past messages that were never stored, and
                // ordinary sync only ever walks forward, so that page was gone for good.
                advanceGroupCatchUpCursor(for: syncKey, from: cursor)
                // A short page is the last page.
                if messages.count < 50 {
                    markDeepBackfilled(syncKey)
                    return
                }
            } catch {
                AppLog.log("[GroupChatService] Catch-up gcomm fetch failed for group %@: %@",
                           String(groupId.prefix(12)), error.localizedDescription)
                return
            }
        }
        // Page budget spent mid-stream. The walk from the start up to `cursor` was contiguous,
        // so resuming from it next run loses nothing - and marking the key is the only thing that
        // makes that resume happen. Without this, a stream longer than 2000 items restarted from
        // nothing on every launch and could never reach its own newest end.
        markDeepBackfilled(syncKey)
    }

    /// The batched form of `catchUpGroupMessages`: every member's lane advances in the same
    /// request, each with its own cursor and deep-backfill state, until every lane has reached
    /// its end or spent its page budget. Returns false only when the indexer has no batched
    /// endpoint, so the caller runs the per-member path instead; a request that fails for any
    /// other reason is logged and counts as handled (the per-member path would fail the same
    /// way, at member count times the cost).
    private func catchUpGroupMessagesBatched(groupId: String, blindedIds: [String]) async -> Bool {
        guard !blindedIds.isEmpty else { return true }
        struct Lane {
            var cursor: String?
            var pagesLeft = 40
            var done = false
        }
        var lanes: [String: Lane] = [:]
        let generation = walletGeneration
        for blindedId in blindedIds {
            let syncKey = "gcomm|\(groupId)|\(blindedId)"
            let isDeepBackfill = !groupDeepBackfilled.contains(syncKey)
            lanes[blindedId] = Lane(cursor: isDeepBackfill ? nil : groupCatchUpCursors[syncKey])
        }
        while true {
            let active = lanes.filter { !$0.value.done && $0.value.pagesLeft > 0 }
            guard !active.isEmpty else { break }
            let queries = active.map { KasiaAPIClient.GroupMessagesBatchQuery(blindedGroupId: $0.key, cursor: $0.value.cursor, limit: 50) }
            let results: [String: [GroupMessageResponse]]
            do {
                guard let batch = try await KasiaAPIClient.shared.getGroupMessagesBatch(queries) else {
                    return walletGeneration != generation
                }
                results = batch
            } catch {
                AppLog.log("[GroupChatService] Batched catch-up fetch failed for group %@: %@",
                           String(groupId.prefix(12)), error.localizedDescription)
                return true
            }
            // Another account now (audit 2026-12-01-3 C6): the page and its cursors are the old
            // one's. Handled, so the caller doesn't walk the old group per member either.
            guard walletGeneration == generation else { return true }
            for (blindedId, _) in active {
                let syncKey = "gcomm|\(groupId)|\(blindedId)"
                let messages = results[blindedId] ?? []
                if messages.isEmpty {
                    markDeepBackfilled(syncKey)
                    lanes[blindedId]?.done = true
                    continue
                }
                // one store save for the page (audit 2026-12-10 M7)
                store.performBatch {
                    for msg in messages {
                        guard let payloadString = Self.reconstructPayloadString(prefix: Self.gcommPrefix, messagePayloadHex: msg.messagePayload),
                              let parsed = GroupCipher.parseGroupMessagePayload(payloadString) else { continue }
                        handleIncomingGroupMessage(parsed, txId: msg.txId, blockTime: Int64(clamping: msg.blockTime))
                    }
                }
                // Cursor AFTER the page is ingested, never before - see catchUpGroupMessages.
                let cursor = messages.last?.cursor
                advanceGroupCatchUpCursor(for: syncKey, from: cursor)
                lanes[blindedId]?.cursor = cursor
                lanes[blindedId]?.pagesLeft -= 1
                if messages.count < 50 {
                    markDeepBackfilled(syncKey)
                    lanes[blindedId]?.done = true
                }
            }
        }
        // Page budget spent mid-stream on some lane: the walk was contiguous, so resuming from
        // its cursor next run loses nothing - see catchUpGroupMessages.
        guard walletGeneration == generation else { return true }
        for (blindedId, lane) in lanes where !lane.done {
            markDeepBackfilled("gcomm|\(groupId)|\(blindedId)")
        }
        return true
    }

    /// Paged for the same reason as `catchUpGroupMessages`, and it matters more here: control
    /// carries epoch advances and roster changes, and stopping halfway through them leaves this
    /// device holding a stale root that later messages cannot be decrypted against.
    private func catchUpGroupControl(adminAddress: String) async {
        let syncKey = "gctl|\(adminAddress.lowercased())"
        let generation = walletGeneration
        // Deep-backfilled once, like gcomm - and it matters more here. A skipped control message
        // is a skipped epoch root, and a member holding no root for the epoch an old message was
        // sent at cannot DECRYPT it, however many times it is fetched.
        let isDeepBackfill = !groupDeepBackfilled.contains(syncKey)
        var cursor: String? = isDeepBackfill ? nil : groupCatchUpCursors[syncKey]
        var pagesLeft = 40
        while pagesLeft > 0 {
            pagesLeft -= 1
            do {
                let messages = try await KasiaAPIClient.shared.getGroupControl(
                    sender: adminAddress, limit: 50, cursor: cursor
                )
                guard walletGeneration == generation else { return } // audit 2026-12-01-3 C6
                if messages.isEmpty {
                    markDeepBackfilled(syncKey)
                    return
                }
                cursor = messages.last?.cursor
                for msg in messages {
                    guard let payloadString = Self.reconstructPayloadString(prefix: Self.gctlPrefix, messagePayloadHex: msg.messagePayload) else { continue }
                    handleIncomingControlMessage(payloadString, senderAddress: msg.sender, blockTime: msg.blockTime)
                }
                // Cursor AFTER the page is ingested, never before. Written first, an
                // interruption between the write and the ingest - backgrounded, killed, wallet
                // switched - left the cursor sitting past messages that were never stored, and
                // ordinary sync only ever walks forward, so that page was gone for good.
                advanceGroupCatchUpCursor(for: syncKey, from: cursor)
                if messages.count < 50 {
                    markDeepBackfilled(syncKey)
                    return
                }
            } catch {
                AppLog.log("[GroupChatService] Catch-up gctl-by-sender fetch failed for admin %@: %@",
                           String(adminAddress.suffix(10)), error.localizedDescription)
                return
            }
        }
        // Page budget spent mid-stream. The walk from the start up to `cursor` was contiguous,
        // so resuming from it next run loses nothing - and marking the key is the only thing that
        // makes that resume happen. Without this, a stream longer than 2000 items restarted from
        // nothing on every launch and could never reach its own newest end.
        markDeepBackfilled(syncKey)
    }

    /// Discovers "you were added to a group" via recipient-addressed `gctl` - the only catch-up
    /// path that works before this device knows any group exists at all. See `performCatchUpSync`.
    /// False when it couldn't be read to its end.
    @discardableResult
    private func catchUpGroupControlByRecipient(recipientAddress: String) async -> Bool {
        let syncKey = "gctl-recipient|\(recipientAddress.lowercased())"
        let generation = walletGeneration
        // Paged like the other two. This is the path a seedless import discovers groups through,
        // so a wallet in more than 50 lifetime invites would otherwise find only some of them.
        let isDeepBackfill = !groupDeepBackfilled.contains(syncKey)
        var cursor: String? = isDeepBackfill ? nil : groupCatchUpCursors[syncKey]
        var pagesLeft = 40
        while pagesLeft > 0 {
            pagesLeft -= 1
            do {
                let messages = try await KasiaAPIClient.shared.getGroupControlByRecipient(
                    recipient: recipientAddress, limit: 50, cursor: cursor
                )
                guard walletGeneration == generation else { return false } // audit 2026-12-01-3 C6
                if messages.isEmpty {
                    markDeepBackfilled(syncKey)
                    return true
                }
                cursor = messages.last?.cursor
                for msg in messages {
                    guard let payloadString = Self.reconstructPayloadString(prefix: Self.gctlPrefix, messagePayloadHex: msg.messagePayload) else { continue }
                    handleIncomingControlMessage(payloadString, senderAddress: msg.sender, blockTime: msg.blockTime)
                }
                // Cursor AFTER the page is ingested, never before. Written first, an
                // interruption between the write and the ingest - backgrounded, killed, wallet
                // switched - left the cursor sitting past messages that were never stored, and
                // ordinary sync only ever walks forward, so that page was gone for good.
                advanceGroupCatchUpCursor(for: syncKey, from: cursor)
                if messages.count < 50 {
                    markDeepBackfilled(syncKey)
                    return true
                }
            } catch {
                AppLog.log("[GroupChatService] Catch-up gctl-by-recipient fetch failed: %@", error.localizedDescription)
                return false
            }
        }
        // Page budget spent mid-stream. The walk from the start up to `cursor` was contiguous,
        // so resuming from it next run loses nothing - and marking the key is the only thing that
        // makes that resume happen. Without this, a stream longer than 2000 items restarted from
        // nothing on every launch and could never reach its own newest end.
        markDeepBackfilled(syncKey)
        return false
    }

    private func advanceGroupCatchUpCursor(for syncKey: String, from cursor: String?) {
        guard let cursor else { return }
        groupCatchUpCursors[syncKey] = cursor
        saveGroupCatchUpCursors()
    }

    /// Reverses the indexer's double-hex-encoding of `message_payload` (it hex-encodes the raw
    /// on-chain sealed hex text as stored) back into the original `kchat:1:<type>:<hex>` (or legacy `ciph_msg:1:`)
    /// on-chain payload string, so it can feed straight into the same parse/decrypt path the
    /// live block-scan uses.
    private static func reconstructPayloadString(prefix: String, messagePayloadHex: String) -> String? {
        guard let asciiBytes = CryptoUtils.hexToData(messagePayloadHex),
              let hexText = String(data: asciiBytes, encoding: .utf8) else { return nil }
        return prefix + hexText
    }

    // MARK: - Helpers

    private func schnorrXOnlyPublicKey(from privateKey: Data) throws -> Data {
        let key = try P256K.Schnorr.PrivateKey(dataRepresentation: privateKey)
        return Data(key.xonly.bytes)
    }
}

/// Someone taken out of a group, for telling what they sent while they were in from what they send
/// after (`GroupChatService.wasMember`). Stored per wallet in `UserDefaults`, like member statuses.
/// A queued group send whose turn came after another account was signed in. It is refused, and
/// nothing about it is written into the store that's open now.
struct GroupSendAccountChangedError: LocalizedError {
    var errorDescription: String? {
        AppLocalization.string("Not sent: you switched accounts before this went out.")
    }
}

struct FormerGroupMember: Codable {
    let address: String
    let xOnlyPubKeyHex: String
    /// The last epoch they held the key for.
    let lastEpoch: UInt64
    /// Block time (ms) of the root that took them out.
    let removedAt: UInt64
    /// When this device learned of it (ms): only how long their lane is still read.
    let recordedAt: UInt64
}

/// A group you were added to and haven't answered. It holds every root received so far, in the
/// Keychain: those are the group's keys, and accepting turns them into a joined group.
/// It's one admin's offer of a group id, not the group: nothing ties an id to its admin, and anyone
/// who knows one can sign a root for it, so two admins' roots for an id are two invites.
struct PendingGroupInvite: Codable, Identifiable {
    let adminAddress: String
    var invitedAt: UInt64
    /// Oldest first; never empty.
    var roots: [GroupCipher.GroupRootPayload]
    /// Rejected, and still waiting to tell the group. Gone from Message Requests already.
    var rejected: Bool? = nil

    var latest: GroupCipher.GroupRootPayload { roots[roots.count - 1] }
    var id: String { Self.key(groupId: groupId, adminSigningPub: adminSigningPub) }
    var groupId: String { latest.groupId }
    var name: String { latest.name }
    var members: [String] { latest.members }
    var adminSigningPub: String { latest.adminSigningPub }

    static func key(groupId: String, adminSigningPub: String) -> String {
        "\(groupId.lowercased()):\(adminSigningPub.lowercased())"
    }
}

/// Some copies of a group photo didn't go (audit 2026-12-10-5 L5): its own sentence, not the invites'.
/// A caller that already did what it was asked (an add, a resend) may show it as a note, not a failure.
struct GroupPhotoNotDelivered: LocalizedError {
    let count: Int
    var errorDescription: String? {
        String(format: AppLocalization.string("%lld member(s) didn't get the new photo."), locale: AppLocalization.locale, Int64(count))
    }
}

/// The group message a member sends to answer their invite (MESSAGING.md, "Group invites"). It reads
/// like any encrypted group message on chain.
enum GroupMemberStatusCodec {
    enum Status: String { case invited, joined, declined }

    private struct Envelope: Codable {
        var type = "member_status"
        let status: String
    }

    static func encode(_ status: Status) -> String {
        guard let data = try? JSONEncoder().encode(Envelope(status: status.rawValue)) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Any `member_status` envelope, whatever its status (one crafted with "invited" or nonsense
    /// included): never a bubble, as Android hides them (audit 2026-12-10-5 L5).
    static func isEnvelope(_ text: String) -> Bool {
        guard text.first == "{", text.contains("member_status"), let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["type"] as? String == "member_status"
    }

    /// Only an answer: nobody can send themselves back to "invited".
    static func parse(_ text: String) -> Status? {
        guard text.first == "{", let data = text.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.type == "member_status",
              let status = Status(rawValue: envelope.status), status != .invited else { return nil }
        return status
    }
}
