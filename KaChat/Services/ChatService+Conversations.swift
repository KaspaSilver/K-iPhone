import Foundation
import SwiftUI
import Combine
import UIKit
import UserNotifications
import CryptoKit
import Intents

// MARK: - Conversation state, message sending, handshake sending, fee estimation

/// Thrown by `ChatService.sendMediaParts` once the note's rows are in the chat: the failed parts
/// carry Retry, so the composer clears instead of offering to send the whole note again.
struct MediaPartsSendError: LocalizedError {
    let underlying: Error
    var errorDescription: String? { underlying.localizedDescription }
}

extension ChatService {
    /// `viewer` is the chat screen showing it; nil (the chess board over a chat) keeps the one it has.
    func enterConversation(for address: String, viewer: UUID? = nil) {
        if let viewer { activeConversationViewer = viewer }
        // The chat before it, when its screen hasn't closed yet (and no longer will close this one).
        if let before = activeConversationAddress, before != address {
            lastLeftConversationAddress = before
        }
        activeConversationAddress = address
        AppLog.log("[ChatService] Entered conversation for %@", String(address.suffix(12)))
        // their quantum-safe key, ahead of the next text (which then carries the setup without waiting on a read)
        prefetchQuantumSafeKey(for: address)
        startActiveChatPoll(for: address)
        loadFullHistory(for: address)
        // Straight away, not on the poll's first tick two seconds out: a chat opened from a
        // tapped notification showed its stored history and nothing newer until the reader
        // left and came back. The tapped push's own message lands through the push handler;
        // everything else that arrived while the app was away comes from this fetch.
        Task { [weak self] in
            guard let self, self.activeConversationAddress == address else { return }
            await self.fetchNewMessages(forActiveOnly: address)
        }
        loadReactions(for: address)
        // Keep the Share Extension's "Recent" list fresh: opening a chat counts as touching it.
        let alias = ContactsManager.shared.displayName(for: address)
        SharedDataManager.recordRecentConversation(address: address, alias: alias)
    }

    /// Returns total number of stored messages using a background worker to avoid
    /// blocking the main actor during expensive Core Data count queries.
    func storedMessageCountAsync(for contactAddress: String) async -> Int {
        await messageStore.countMessages(contactAddress: contactAddress)
    }

    /// Async/background fetch variant that keeps Core Data page
    /// reads and decrypt work off the main actor. The final in-memory merge still happens on
    /// the main actor for published state consistency.
    /// Pulls the whole stored history of the open chat into memory in the background. The list
    /// then only ever grows its rendered window over messages already in memory - scrolling up
    /// never waits on a store read, and the top of the chat is there the moment the reader
    /// reaches it. The open conversation is exempt from the memory trim (see
    /// `trimMessagesForMemory`'s callers); `leaveConversation` trims it back once the chat is left.
    ///
    /// Gentle on purpose. It waits out the push animation, then reads pages off the main actor
    /// and merges them in batches of `fullHistoryMergeBatch` messages. It used to merge and
    /// publish `conversations` after every 500-message page, starting while the chat was still
    /// sliding in; each publish re-rendered the chat list underneath, every row in it and the
    /// open thread, and re-ran the thread's snapshot rebuild over the whole history - dozens of
    /// times over for a long chat, which is the lag right after opening one.
    private static let fullHistoryPageSize = 500
    private static let fullHistoryMergeBatch = 3_000
    /// The most this preload holds (audit 2026-11-29 R3): it read up to 400 pages, 200,000
    /// decrypted rows with photo and voice parts inside them, into memory with no limit. Past
    /// either cap it stops; the rest is still paged in from the store as the reader scrolls up
    /// (`loadOlderMessagesPageAsync`), since the chat isn't marked exhausted.
    /// 2,000 rows / 8 MB since audit 2026-12-10-4 M12 (20,000 / 48 MB before): older pages come in
    /// as the reader scrolls up, as they always could.
    private static let fullHistoryMaxRows = 2_000
    private static let fullHistoryMaxBytes = 8 * 1024 * 1024

    private func loadFullHistory(for address: String) {
        fullHistoryLoadTask?.cancel()
        fullHistoryLoadTask = Task { @MainActor [weak self] in
            // Past the push transition, so the first frames of the chat are not competing.
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, !Task.isCancelled, self.activeConversationAddress == address,
                  !self.olderHistoryExhaustedContacts.contains(address),
                  let key = self.messageEncryptionKey(),
                  let index = self.conversations.firstIndex(where: { $0.contact.address == address }) else { return }

            var cursor = self.oldestLoadedCursor(in: self.conversations[index])
            var pending: [ChatMessage] = []
            var exhausted = false
            var heldRows = self.conversations[index].messages.count
            var heldBytes = 0
            for _ in 0..<400 {
                guard !Task.isCancelled, self.activeConversationAddress == address else { break }
                guard heldRows < Self.fullHistoryMaxRows, heldBytes < Self.fullHistoryMaxBytes else {
                    AppLog.log("[ChatService] Full history preload stopped at %d rows for %@", heldRows, String(address.suffix(12)))
                    break
                }
                let page = await self.messageStore.fetchMessagesPageAsync(
                    contactAddress: address,
                    decryptionKey: key,
                    limit: Self.fullHistoryPageSize,
                    olderThan: cursor
                )
                pending.append(contentsOf: page.messages)
                heldRows += page.messages.count
                heldBytes += page.messages.reduce(0) { $0 + $1.content.utf8.count }
                guard let oldest = page.messages.min(by: Self.isMessageOrderedBefore), page.hasMore else {
                    exhausted = true
                    break
                }
                cursor = MessageStore.MessagePageCursor(
                    blockTime: Int64(clamping: oldest.blockTime),
                    timestamp: oldest.timestamp,
                    txId: oldest.txId
                )
                if pending.count >= Self.fullHistoryMergeBatch {
                    self.mergeOlderHistory(pending, into: address)
                    pending.removeAll(keepingCapacity: true)
                }
            }
            guard !Task.isCancelled, self.activeConversationAddress == address else { return }
            if !pending.isEmpty { self.mergeOlderHistory(pending, into: address) }
            if exhausted { self.olderHistoryExhaustedContacts.insert(address) }
        }
    }

    /// One merge and one publish for a batch of older pages.
    private func mergeOlderHistory(_ older: [ChatMessage], into address: String) {
        guard let index = conversations.firstIndex(where: { $0.contact.address == address }) else { return }
        var updatedConversations = conversations
        var conversation = updatedConversations[index]
        let merged = Self.dedupeMessages(older + conversation.messages)
        guard merged.count != conversation.messages.count else { return }
        conversation.messages = merged
        updatedConversations[index] = conversation
        conversations = updatedConversations
    }

    @discardableResult
    func loadOlderMessagesPageAsync(for contactAddress: String, pageSize: Int) async -> Int {
        guard pageSize > 0 else { return 0 }
        guard !olderHistoryExhaustedContacts.contains(contactAddress) else { return 0 }
        if let inFlight = olderHistoryPageTasks[contactAddress] {
            return await inFlight.value
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return 0 }
            return await self.loadOlderMessagesPageInternal(for: contactAddress, pageSize: pageSize)
        }
        olderHistoryPageTasks[contactAddress] = task
        let loaded = await task.value
        olderHistoryPageTasks[contactAddress] = nil
        return loaded
    }

    func loadOlderMessagesPageInternal(for contactAddress: String, pageSize: Int) async -> Int {
        guard let index = conversations.firstIndex(where: { $0.contact.address == contactAddress }) else { return 0 }
        guard let key = messageEncryptionKey() else { return 0 }
        let cursor = oldestLoadedCursor(in: conversations[index])

        let page = await messageStore.fetchMessagesPageAsync(
            contactAddress: contactAddress,
            decryptionKey: key,
            limit: pageSize,
            olderThan: cursor
        )
        guard !page.messages.isEmpty else {
            olderHistoryExhaustedContacts.insert(contactAddress)
            return 0
        }

        guard let conversationIndex = conversations.firstIndex(where: { $0.contact.address == contactAddress }) else {
            return 0
        }
        var updatedConversations = conversations
        var conversation = updatedConversations[conversationIndex]
        let beforeCount = conversation.messages.count
        conversation.messages = Self.dedupeMessages(page.messages + conversation.messages)
        let loadedCount = max(0, conversation.messages.count - beforeCount)

        if page.hasMore {
            olderHistoryExhaustedContacts.remove(contactAddress)
        } else {
            olderHistoryExhaustedContacts.insert(contactAddress)
        }

        updatedConversations[conversationIndex] = conversation
        conversations = updatedConversations
        return loadedCount
    }

    func oldestLoadedCursor(in conversation: Conversation) -> MessageStore.MessagePageCursor? {
        // From the oldest sent, non-handshake row: the window always keeps handshakes and unsent or failed rows however
        // old, and paging from one of those found nothing older, marked the chat done, and left its middle unreachable
        // (Android's audit 2026-12-07, High)
        let paged = conversation.messages.filter { $0.messageType != .handshake && $0.deliveryStatus == .sent }
        guard let oldest = (paged.isEmpty ? conversation.messages : paged).min(by: Self.isMessageOrderedBefore) else { return nil }
        return MessageStore.MessagePageCursor(
            blockTime: Int64(clamping: oldest.blockTime),
            timestamp: oldest.timestamp,
            txId: oldest.txId
        )
    }

    /// Called when leaving a chat view - clears active conversation and flushes read status. Only for
    /// the screen that has the chat open: a chat opened as another closes appears before the old one's
    /// onDisappear, which cleared the new chat's mark, so its messages pinged, counted as unread and
    /// lost the 2 s poll while you were reading it (2026-12-03).
    func leaveConversation(viewer: UUID) {
        guard activeConversationViewer == viewer else {
            AppLog.log("[ChatService] An older chat screen closed; the open one stays open")
            return
        }
        activeConversationViewer = nil
        activeChatPollTask?.cancel()
        activeChatPollTask = nil
        fullHistoryLoadTask?.cancel()
        fullHistoryLoadTask = nil
        if let left = activeConversationAddress { lastLeftConversationAddress = left }
        activeConversationAddress = nil
        Self.resetIngestIndex() // audit 2026-12-10-4 M12
        AppLog.log("[ChatService] Left conversation")
    }

    /// Lets go of the history `loadFullHistory` pulled in, back to the normal in-memory window,
    /// once the reader is really back on the chat list - called from `ChatListView.onAppear`.
    /// Not from `leaveConversation`: a chat also "disappears" for a tab switch, the camera or a
    /// call screen, and trimming there cut a reader scrolled far up a long chat back to the
    /// newest messages, losing their place. Without any trim, every long chat opened in a
    /// session stayed whole in memory, and every later `conversations` publish carried it.
    func trimLeftConversationIfNeeded() {
        guard let address = lastLeftConversationAddress, activeConversationAddress != address else { return }
        lastLeftConversationAddress = nil
        guard let index = conversations.firstIndex(where: { $0.contact.address == address }) else { return }
        let current = conversations[index].messages
        guard current.count > Self.inMemoryConversationWindowSize else { return }
        let trimmed = Self.trimMessagesForMemory(current)
        guard trimmed.count < current.count else { return }
        var updatedConversations = conversations
        updatedConversations[index].messages = trimmed
        conversations = updatedConversations
        Self.resetIngestIndex() // audit 2026-12-10-4 M12
        // The store still has everything; paging back up must be allowed to find it.
        olderHistoryExhaustedContacts.remove(address)
    }

    /// While a 1:1 chat is open and the app is foregrounded, poll the indexer for new messages
    /// from that contact. Idempotent with the utxosChanged push (both dedupe by txId), which
    /// already shows a message about a second after its block, so the poll's pace follows how
    /// much it's needed (owner, 2026-12-21; audit 2026-12-20 Battery 1): every 2 s while the
    /// subscription is down or for a minute after anything in the chat moved (opening it, a send,
    /// a message in), else every 8 s, 24 s on cellular or Low Data Mode. The loop wakes each
    /// second only to look at the chat in memory, so a send or a message brings the fast pace
    /// back at once; nothing goes on the network between polls.
    private func startActiveChatPoll(for address: String) {
        activeChatPollTask?.cancel()
        activeChatPollTask = Task { [weak self] in
            AppLog.log("[ChatService] Active chat poll started")
            defer { AppLog.log("[ChatService] Active chat poll stopped") }
            var lastActivity = Date()   // opening the chat counts
            var lastMark = self?.openChatActivityMark(address)
            var lastFetch = Date.distantPast
            while !Task.isCancelled {
                guard let self else { return }
                if self.activeConversationAddress != address { return }
                let mark = self.openChatActivityMark(address)
                if mark != lastMark {
                    lastMark = mark
                    lastActivity = Date()
                }
                if Date().timeIntervalSince(lastFetch) >= self.activeChatPollInterval(lastActivity: lastActivity),
                   UIApplication.shared.applicationState == .active,
                   let wallet = WalletManager.shared.currentWallet,
                   let privateKey = WalletManager.shared.getPrivateKey() {
                    _ = await self.fetchContextualMessagesFromContact(
                        contactAddress: address, myAddress: wallet.publicAddress, privateKey: privateKey,
                        reorgRewindMs: self.liveTailReorgBufferMs
                    )
                    lastFetch = Date()
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    /// How long the open-chat poll waits between reads (see `startActiveChatPoll`).
    private func activeChatPollInterval(lastActivity: Date) -> TimeInterval {
        if !isUtxoSubscriptionHealthy || Date().timeIntervalSince(lastActivity) < 60 { return 2 }
        return NetworkEpochMonitor.shared.isExpensivePath ? 24 : 8
    }

    /// Changes when a newer message comes in or a send moves along in the chat with `address`; never for older pages loaded
    /// above (audit 2026-12-21 B4: a count kept the 2 s pace a minute for each page).
    private func openChatActivityMark(_ address: String) -> String {
        guard let conversation = conversations.first(where: { $0.contact.address == address }) else { return "" }
        let sending = conversation.messages.suffix(50).reduce(0) { $0 + ($1.isOutgoing && $1.deliveryStatus == .pending ? 1 : 0) }
        return "\(conversation.messages.last?.id.description ?? "")|\(sending)"
    }

    /// Cancel the open-chat poll while the app is backgrounded. The loop already skips its fetch
    /// when the app is not active, but it still woke every second to find that out; the scene-phase
    /// handler stops it outright, the same way it stops the foreground contact sweep. The chat
    /// stays "open" (`activeConversationAddress` is kept) so `resumeActiveChatPollIfNeeded()` can
    /// bring the poll back on the next `.active`.
    func stopActiveChatPollForBackground() {
        guard let task = activeChatPollTask else { return }
        task.cancel()
        activeChatPollTask = nil
    }

    /// Restart the open-chat poll after `stopActiveChatPollForBackground()` if a conversation is
    /// still open. No-op when no chat is open or the poll is already running.
    func resumeActiveChatPollIfNeeded() {
        guard let address = activeConversationAddress else { return }
        if let task = activeChatPollTask, !task.isCancelled { return }
        startActiveChatPoll(for: address)
    }

    // MARK: - Foreground contact sweep (defense-in-depth for live 1:1 delivery)

    /// Start the global foreground indexer sweep if it isn't already running. Mirrors desktop's
    /// 5s / Android's 2s foreground polls: while the app is active, walk the most recently active
    /// contacts one at a time calling `fetchContextualMessagesFromContact` (the same per-contact
    /// fetch the utxosChanged push and the open-chat poll use), ~5s between full sweeps.
    ///
    /// This is a backstop for any silent failure of the utxosChanged subscription, not the primary
    /// delivery path - so it is deliberately gentle: serial fetches with a short gap (never N
    /// concurrent requests), the next sweep starts only after the previous one finishes, the
    /// currently-open chat is skipped (`startActiveChatPoll` already covers it), nothing
    /// runs while a full sync is in flight or before the initial sync has completed, and a failed
    /// sweep doubles the interval (up to 60s) until a sweep succeeds again.
    ///
    /// Idempotent with every other fetch path: `fetchContextualMessagesFromContact` skips txIds
    /// already in the store and `addMessageToConversation` re-checks by txId at insert.
    func startForegroundContactSweep() {
        if let task = foregroundSweepTask, !task.isCancelled { return }
        guard WalletManager.shared.currentWallet != nil else { return }
        // Runs on app-active and wallet load: a KNS commit left without its reveal (from before
        // KNS left K) gets finished, which returns its coins (audit 2026-11-24 #4).
        Task { @MainActor in await KNSRevealRecovery.resumeIfNeeded() }
        // Kaspa Gifts nobody opened come back, and one whose message is owed gets it.
        Task { @MainActor in await KaspaGiftManager.shared.run() }
        // A gift request that was waiting its turn when K closed goes out now.
        Task { @MainActor in GiftRequestAsker.resumePending() }
        // Invites nobody opened go back to the shared pot.
        Task { @MainActor in await InviteManager.shared.run() }
        // Covenants: sends on hold whose time is over leave.
        Task { @MainActor in
            await WaitingPeriodManager.shared.run()
            await InheritanceManager.shared.run()
        }
        // payments still waiting to get into a block
        SlowSends.shared.run()
        AppLog.log("[ChatService] Foreground contact sweep started (%.0fs beat, cap %d)",
                   ForegroundBeat.interval, foregroundSweepMaxContacts)
        foregroundSweepTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // The sweep sleeps to the shared foreground beat (30 s on Wi-Fi, 60 s on cellular),
            // so the radio wakes once per beat with the other polls (audit 2026-11-27 B5). A
            // failed sweep waits 2, then 4 beats, up to `foregroundSweepMaxInterval`.
            var beatsBetweenSweeps = 1
            var beat = 0
            // Seed the group-catch-up clock: scenePhase .active just ran its own
            // GroupChatService.performCatchUpSync(), so the ride-along below should first
            // fire an interval from now, not duplicate that round trip immediately.
            self.lastForegroundGroupCatchUpAt = Date()
            while !Task.isCancelled {
                // The inbox (first messages, no handshake) every beat; every second beat while
                // push is reliable, since a first message also comes as a push then.
                let includeInbox = self.pushReliabilityState != .reliable || beat % 2 == 0
                beat &+= 1
                let swept = await self.runForegroundContactSweep(includeInbox: includeInbox)
                if Task.isCancelled { return }
                switch swept {
                case .failed:
                    let maxBeats = max(1, Int(self.foregroundSweepMaxInterval / ForegroundBeat.interval))
                    let next = min(beatsBetweenSweeps * 2, maxBeats)
                    if next != beatsBetweenSweeps {
                        AppLog.log("[ChatService] Foreground contact sweep backing off to %d beats after indexer failure", next)
                    }
                    beatsBetweenSweeps = next
                case .succeeded:
                    if beatsBetweenSweeps != 1 {
                        AppLog.log("%@", "[ChatService] Foreground contact sweep recovered - back to every beat")
                    }
                    beatsBetweenSweeps = 1
                case .skipped:
                    break  // gated out (inactive / syncing / not ready) - keep the current pace
                }
                // Group-chat backstop (see `lastForegroundGroupCatchUpAt`): groups have no
                // per-contact sweep equivalent - their live path is the blockAdded block-scan,
                // and a block missed during a stream gap only got recovered on the next
                // app-foreground catch-up. Run the cursor-based group catch-up at most once per
                // `foregroundGroupCatchUpInterval` while the app is active, on the same beat as
                // the sweep, so an open app converges on missed group messages without needing a
                // background/foreground cycle.
                if UIApplication.shared.applicationState == .active,
                   WalletManager.shared.currentWallet != nil,
                   // two seconds of slack: the beat lands a moment either side of the interval
                   self.lastForegroundGroupCatchUpAt.map({ Date().timeIntervalSince($0) >= self.foregroundGroupCatchUpInterval - 2 }) ?? true {
                    // Skipped while the group live pass keeps up, or push covers groups and the last catch-up is under
                    // 5 minutes old (audit 2026-12-10 M9): only a catch-up that runs moves the clock.
                    if GroupChatService.shared.sweepGroupCatchUpIsDue(
                        lastCatchUpAt: self.lastForegroundGroupCatchUpAt, interval: self.foregroundGroupCatchUpInterval) {
                        self.lastForegroundGroupCatchUpAt = Date()
                        await GroupChatService.shared.performCatchUpSync()
                    }
                }
                // someone asking through this account's referral link joins Chats (owner, 2026-12-06)
                if !WalletOnly.isOn { GiftRequestManager.shared.checkWhileOpen() }
                for _ in 0..<beatsBetweenSweeps {
                    await ForegroundBeat.sleepUntilNextBeat(offset: 2.2)
                    if Task.isCancelled { return }
                }
            }
        }
    }

    /// Cancel the foreground sweep (app backgrounded, wallet switch/teardown, logout).
    func stopForegroundContactSweep() {
        guard let task = foregroundSweepTask else { return }
        task.cancel()
        foregroundSweepTask = nil
        AppLog.log("[ChatService] Foreground contact sweep stopped")
    }

    enum ForegroundSweepOutcome {
        case succeeded
        case failed
        case skipped
    }

    /// One serial pass over the sweep targets. Returns `.failed` on the first indexer error (the
    /// rest of the pass is abandoned so an unreachable indexer costs one request per sweep, not
    /// one per contact), `.skipped` when gating kept it from doing any work.
    private func runForegroundContactSweep(includeInbox: Bool = true) async -> ForegroundSweepOutcome {
        guard !WalletOnly.isOn, UIApplication.shared.applicationState == .active,
              isConfigured,
              apiClient.hasIndexer,
              hasCompletedInitialSync,
              !isSyncInProgress,
              let wallet = WalletManager.shared.currentWallet,
              let privateKey = WalletManager.shared.getPrivateKey() else {
            return .skipped
        }
        // People writing to us for the first time, without a handshake (Message Requests). The
        // live subscription never sees these (the inbox tag is the indexer's), so this runs
        // whether or not it is healthy (every second beat while push is reliable, B5).
        if includeInbox {
            await syncInbox()
            if Task.isCancelled { return .skipped }
        }
        // The subscription delivers everything the rest of this sweep would find, within a second
        // or two, for as long as it is verified alive. The rest is for when it is not.
        guard !isUtxoSubscriptionHealthy else { return .skipped }
        let myAddress = wallet.publicAddress

        // Incoming handshakes first, and BEFORE the empty-targets guard below, because neither
        // the per-contact loop nor an empty target list can ever surface a first handshake:
        // `foregroundSweepTargets` only includes contacts that already have an incoming alias,
        // which is precisely what a first handshake creates, and a wallet with no contacts at all
        // would return early having polled nothing.
        if !(await sweepIncomingHandshakes(myAddress: myAddress, privateKey: privateKey)) {
            return .failed
        }
        if Task.isCancelled { return .skipped }

        let targets = nextForegroundSweepWindow(excluding: activeConversationAddress)
        guard !targets.isEmpty else { return .succeeded }

        for address in targets {
            if Task.isCancelled { return .skipped }
            // Re-check live conditions per contact: the app may have gone inactive or the user
            // may have opened this very chat mid-sweep (the open-chat poll owns it from then on).
            guard UIApplication.shared.applicationState == .active else { return .skipped }
            guard isActiveWallet(myAddress) else { return .skipped }
            if activeConversationAddress == address { continue }
            let result = await fetchContextualMessagesFromContact(
                contactAddress: address, myAddress: myAddress, privateKey: privateKey,
                reorgRewindMs: liveTailReorgBufferMs
            )
            if case .failure = result { return .failed }
            // Gentle pacing between contacts so a sweep is a trickle, not a burst.
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        return .succeeded
    }

    /// One cursor-based incoming-handshake fetch per sweep pass (not per contact), so a
    /// handshake from someone who is not a contact yet appears while you sit on the chat list.
    ///
    /// Nothing periodic used to look for one. `fetchHandshakesOnly` runs once, as a startup
    /// bootstrap phase; the contact sweep is by definition blind to a first handshake; and the
    /// fallback poll only runs while the utxosChanged subscription is DOWN. So a stranger's
    /// handshake had exactly one live path - the utxosChanged notification's unknown-sender
    /// resolution - and every way that can come up empty (the payload not on the tx endpoint
    /// yet, the mempool entry already gone, the indexer a beat behind) left the handshake
    /// invisible until an app foreground cycle or a pull to refresh. Which is what it did.
    ///
    /// Android has always polled handshakes on every cycle of its own foreground loop
    /// (`ChatRepository.syncMessages` calls `syncHandshakes`); this is the iOS equivalent.
    ///
    /// Deliberately NOT `fetchHandshakesOnly`: that also fetches outgoing handshakes and runs the
    /// self-stash recovery scan from block time 0, which is a bootstrap's job, not a 5s poll's.
    /// Returns false on an indexer error so the sweep's own backoff applies.
    private func sweepIncomingHandshakes(myAddress: String, privateKey: Data?) async -> Bool {
        let key = handshakeSyncObjectKey(direction: "in", address: myAddress)
        let nowMs = currentTimeMs()
        let fallbackSince = lastPollTime > syncReorgBufferMs ? lastPollTime - syncReorgBufferMs : lastPollTime
        let since = syncStartBlockTime(for: key, fallbackBlockTime: fallbackSince, nowMs: nowMs)
        let incoming: [HandshakeResponse]
        do {
            incoming = try await fetchIncomingHandshakes(for: myAddress, blockTime: since)
        } catch {
            AppLog.log("[ChatService] Foreground handshake sweep failed: %@", error.localizedDescription)
            return false
        }
        guard !incoming.isEmpty else { return true }
        AppLog.log("[ChatService] Foreground sweep picked up %d incoming handshake(s)", incoming.count)
        // Idempotent: `processHandshakes` dedupes by txId, so re-serving the same handshake
        // across the cursor's reorg rewind costs nothing.
        await processHandshakes(incoming, isOutgoing: false, myAddress: myAddress, privateKey: privateKey)
        guard isActiveWallet(myAddress) else { return true }
        // Advanced only on a successful fetch, so a failed pass re-asks the same window, and only past what's filed
        // (audit 2026-12-31).
        advanceSyncCursor(for: key, from: since, maxBlockTime: incoming.compactMap { $0.blockTime }.newestBlockTime())
        saveMessages()
        saveConversationAliases()
        return true
    }

    /// Whether the UTXO subscription is up and was verified alive recently enough to trust:
    /// subscribed on a primary whose last successful subscribe or keepalive ping is within
    /// `utxoSubscriptionFreshness`.
    var isUtxoSubscriptionHealthy: Bool {
        guard isUtxoSubscribed else { return false }
        let pool = NodePoolService.shared
        guard pool.subscriptionState == .subscribed, let healthyAt = pool.subscriptionLastHealthyAt else { return false }
        return Date().timeIntervalSince(healthyAt) < utxoSubscriptionFreshness
    }

    /// This pass's window: the `foregroundSweepPinnedContacts` most recently active contacts
    /// every time, then the next slice of everyone else, resuming where the last pass stopped.
    private func nextForegroundSweepWindow(excluding openAddress: String?) -> [String] {
        let ordered = foregroundSweepTargets(excluding: openAddress)
        guard ordered.count > foregroundSweepMaxContacts else {
            foregroundSweepRotationOffset = 0
            return ordered
        }
        let pinned = Array(ordered.prefix(foregroundSweepPinnedContacts))
        let rest = Array(ordered.dropFirst(foregroundSweepPinnedContacts))
        let sliceSize = foregroundSweepMaxContacts - pinned.count
        var slice: [String] = []
        var index = foregroundSweepRotationOffset % rest.count
        for _ in 0..<min(sliceSize, rest.count) {
            slice.append(rest[index])
            index = (index + 1) % rest.count
        }
        foregroundSweepRotationOffset = index
        return pinned + slice
    }

    /// Sweep target rule: active contacts that already have an incoming alias (no alias = no
    /// handshake yet = nothing to fetch, and `fetchContextualMessagesFromContact` would return
    /// early anyway), minus the currently-open chat, ordered by most recent activity
    /// (`Contact.lastMessageAt` desc, then newest-added first). `nextForegroundSweepWindow`
    /// cuts a pass's window out of this.
    private func foregroundSweepTargets(excluding openAddress: String?) -> [String] {
        let candidates = contactsManager.activeContacts.filter { contact in
            contact.address != openAddress && !incomingAliases(for: contact.address).isEmpty
        }
        let ordered = candidates.sorted { a, b in
            switch (a.lastMessageAt, b.lastMessageAt) {
            case let (la?, lb?) where la != lb: return la > lb
            case (.some, .none): return true
            case (.none, .some): return false
            default: return a.addedAt > b.addedAt
            }
        }
        return ordered.map { $0.address }
    }

    /// Fetch only handshakes (lightweight, needed to establish encryption keys)
    /// NOTE: Assumes configureAPIIfNeeded() was already called by startup flow
    func fetchHandshakesOnly() async {
        guard let wallet = WalletManager.shared.currentWallet else {
            AppLog.log("[ChatService] fetchHandshakesOnly: No wallet")
            return
        }

        guard isConfigured else {
            AppLog.log("[ChatService] fetchHandshakesOnly: API not configured")
            return
        }
        guard apiClient.hasIndexer else {
            AppLog.log("%@", "[ChatService] fetchHandshakesOnly: no indexer on this network, skipping")
            return
        }

        let nowMs = currentTimeMs()
        let fallbackSince = lastPollTime > syncReorgBufferMs ? lastPollTime - syncReorgBufferMs : lastPollTime
        let incomingHandshakeKey = handshakeSyncObjectKey(direction: "in", address: wallet.publicAddress)
        let outgoingHandshakeKey = handshakeSyncObjectKey(direction: "out", address: wallet.publicAddress)
        let incomingSince = syncStartBlockTime(
            for: incomingHandshakeKey,
            fallbackBlockTime: fallbackSince,
            nowMs: nowMs
        )
        let outgoingSince = syncStartBlockTime(
            for: outgoingHandshakeKey,
            fallbackBlockTime: fallbackSince,
            nowMs: nowMs
        )
        let privateKey = WalletManager.shared.getPrivateKey()

        AppLog.log("[ChatService] Fetching incoming handshakes (since=%llu)...", incomingSince)
        // Phase-isolated like fetchNewMessages: a failed bootstrap phase is logged and skipped,
        // the remaining phases still run, and Phase 4's full sync re-covers whatever was missed
        // (the failed phase's cursor never advanced).
        let incoming: [HandshakeResponse]
        if let fetched = await retryUntilSuccess(
            label: "fetch incoming handshakes (bootstrap)",
            operation: { [self] in try await fetchIncomingHandshakes(for: wallet.publicAddress, blockTime: incomingSince) }
        ) {
            incoming = fetched
            AppLog.log("[ChatService] Fetched %d incoming handshakes", fetched.count)
        } else {
            incoming = []
            AppLog.log("[ChatService] Failed to fetch incoming handshakes - continuing bootstrap")
        }

        AppLog.log("[ChatService] Fetching outgoing handshakes...")

        let outgoing: [HandshakeResponse]
        if let fetched = await retryUntilSuccess(
            label: "fetch outgoing handshakes (bootstrap)",
            operation: { [self] in try await fetchOutgoingHandshakes(for: wallet.publicAddress, blockTime: outgoingSince) }
        ) {
            outgoing = fetched
            AppLog.log("[ChatService] Fetched %d outgoing handshakes", fetched.count)
        } else {
            outgoing = []
            AppLog.log("[ChatService] Failed to fetch outgoing handshakes - continuing bootstrap")
        }

        AppLog.log("[ChatService] Handshake bootstrap: %d incoming, %d outgoing", incoming.count, outgoing.count)

        // Process handshakes to extract aliases
        AppLog.log("[ChatService] Processing handshakes...")
        await processHandshakes(incoming, isOutgoing: false, myAddress: wallet.publicAddress, privateKey: privateKey)
        await processHandshakes(outgoing, isOutgoing: true, myAddress: wallet.publicAddress, privateKey: privateKey)
        AppLog.log("[ChatService] Handshakes processed")
        guard isActiveWallet(wallet.publicAddress) else { return }
        // past them only once they're filed (audit 2026-12-31); a read that failed brought none
        advanceSyncCursor(for: incomingHandshakeKey, from: incomingSince, maxBlockTime: incoming.compactMap { $0.blockTime }.newestBlockTime())
        advanceSyncCursor(for: outgoingHandshakeKey, from: outgoingSince, maxBlockTime: outgoing.compactMap { $0.blockTime }.newestBlockTime())

        // Fetch saved handshakes from self-stash. Short retry budget: this recovery scan always
        // re-reads from block_time 0, so there is nothing to lose by giving up quickly, and the
        // ~60s default budget would delay Phase 2-4 (and thus the foreground sweep, gated on
        // hasCompletedInitialSync) by a minute while the endpoint is down.
        AppLog.log("[ChatService] Fetching saved handshakes from self-stash...")
        _ = await retryUntilSuccess(
            label: "fetch saved handshakes (bootstrap)",
            maxAttempts: Self.syncPhaseMaxRetryAttempts,
            operation: { [self] in try await fetchSavedHandshakes(myAddress: wallet.publicAddress, privateKey: privateKey) }
        )
        AppLog.log("[ChatService] Self-stash fetch complete")

        saveConversationAliases()
        saveOurAliases()
        saveConversationIds()
        saveRoutingStates()

        AppLog.log("[ChatService] Handshake bootstrap complete. Aliases: %d, Our aliases: %d, Routing: %d", conversationAliases.count, ourAliases.count, routingStates.count)
    }

    func fetchNewMessages(forActiveOnly activeAddress: String? = nil) async {
        guard !WalletOnly.isOn else { return }
        guard let wallet = WalletManager.shared.currentWallet else {
            AppLog.log("%@", "[ChatService] Skipping fetch - no wallet")
            return
        }

        // Ensure API is configured
        await configureAPIIfNeeded()
        guard isConfigured else {
            AppLog.log("%@", "[ChatService] Skipping fetch - API not configured")
            return
        }
        // this account's quantum-safe key record, once; not waited for. With no indexer too (testnet): whether one is
        // already there is read from the chain then
        if QuantumSafe.sends {
            Task { await self.publishQuantumSafeKeyIfNeeded() }
            if let account = WalletManager.shared.currentWallet?.publicAddress {
                Task { await QuantumSafeSetupWatch.check(account: account) }
            }
        }
        guard apiClient.hasIndexer else {
            // Messages still arrive live over the node subscription; only the indexer catch-up
            // is skipped until this network gets an indexer address.
            AppLog.log("%@", "[ChatService] Skipping fetch - no indexer on this network")
            return
        }

        // Try to flush pending self-stash transactions if any
        await attemptPendingSelfStashSends()

        await seedReadCursorsIfNeeded()

        var activeFetchSucceeded = false
        if let active = activeAddress {
            setChatFetchState(.loading, for: active)
        } else if !isLoading {
            isLoading = true
        }
        beginSyncBlockTime()  // Enables batching for Core Data writes
        var syncSucceeded = false
        var paymentsCutShort = false
        let isFullFetch = activeAddress == nil
        let shouldSuppressNotifications = activeAddress == nil && lastPollTime == 0
        let previousSuppress = suppressNotificationsUntilSynced
        if shouldSuppressNotifications {
            suppressNotificationsUntilSynced = true
        }
        defer {
            if shouldSuppressNotifications {
                suppressNotificationsUntilSynced = previousSuppress
            }
            if let active = activeAddress {
                setChatFetchState(activeFetchSucceeded ? nil : .failed, for: active)
            }
            // Same-value writes still publish, re-rendering every observer.
            if isLoading { isLoading = false }
            // Check if resubscription was deferred during sync
            executeResubscriptionIfNeeded()
            // nor while one sent waits for the network: its row would say Failed, and be paid again by hand
            if syncSucceeded && isFullFetch && !paymentsCutShort && !hasSentPaymentWaiting(wallet: wallet.publicAddress) { failPendingSendsFromBeforeThisRun(walletAddress: wallet.publicAddress) }
            // Only a full fetch has read every chat, so only it moves the global fallback.
            endSyncBlockTime(success: syncSucceeded && isFullFetch)  // This handles batched save
        }

        AppLog.log("%@", "[ChatService] Fetching messages for: \(wallet.publicAddress.suffix(10)), fullFetch=\(isFullFetch), lastPollTime=\(lastPollTime)")

        // Fetch handshakes first (they establish aliases) with per-object cursors.
        let nowMs = currentTimeMs()
        let fallbackSince = lastPollTime > syncReorgBufferMs ? lastPollTime - syncReorgBufferMs : lastPollTime
        let messageSince = applyMessageRetention(to: fallbackSince)
        let incomingHandshakeKey = handshakeSyncObjectKey(direction: "in", address: wallet.publicAddress)
        let outgoingHandshakeKey = handshakeSyncObjectKey(direction: "out", address: wallet.publicAddress)
        let incomingHandshakeSince = syncStartBlockTime(
            for: incomingHandshakeKey,
            fallbackBlockTime: fallbackSince,
            nowMs: nowMs
        )
        let outgoingHandshakeSince = syncStartBlockTime(
            for: outgoingHandshakeKey,
            fallbackBlockTime: fallbackSince,
            nowMs: nowMs
        )

        // PHASE ISOLATION: every fetch phase below is independent. A phase that exhausts its
        // (short) retry budget is logged and SKIPPED for this cycle only - its per-object cursor
        // simply doesn't advance, so the next cycle re-covers the missed window - and all the
        // phases behind it still run. One persistently failing endpoint (seen live: the indexer
        // 500ing /self-stash/by-owner mid-pagination) must never starve contextual message
        // delivery; the old guard-return coupling here is exactly why new messages only appeared
        // on pull-to-refresh while the saved-handshake fetch was failing. `allPhasesSucceeded`
        // stays false when any cursor-bearing phase failed, so endSyncBlockTime never advances
        // the global lastPollTime fallback cursor past an unfetched window.
        var allPhasesSucceeded = true

        let incoming: [HandshakeResponse]
        if let fetched = await retryUntilSuccess(
            label: "fetch incoming handshakes",
            maxAttempts: Self.syncPhaseMaxRetryAttempts,
            operation: { [self] in try await fetchIncomingHandshakes(for: wallet.publicAddress, blockTime: incomingHandshakeSince) }
        ) {
            incoming = fetched
            advanceSyncCursor(for: incomingHandshakeKey, from: incomingHandshakeSince, maxBlockTime: fetched.compactMap { $0.blockTime }.newestBlockTime())
        } else {
            incoming = []
            allPhasesSucceeded = false
            AppLog.log("%@", "[ChatService] Incoming handshake phase skipped this cycle - continuing with remaining phases")
        }

        let outgoing: [HandshakeResponse]
        if let fetched = await retryUntilSuccess(
            label: "fetch outgoing handshakes",
            maxAttempts: Self.syncPhaseMaxRetryAttempts,
            operation: { [self] in try await fetchOutgoingHandshakes(for: wallet.publicAddress, blockTime: outgoingHandshakeSince) }
        ) {
            outgoing = fetched
            advanceSyncCursor(for: outgoingHandshakeKey, from: outgoingHandshakeSince, maxBlockTime: fetched.compactMap { $0.blockTime }.newestBlockTime())
        } else {
            outgoing = []
            allPhasesSucceeded = false
            AppLog.log("%@", "[ChatService] Outgoing handshake phase skipped this cycle - continuing with remaining phases")
        }

        // First contact without a handshake (Message Requests) - its own cursor, its own phase.
        if activeAddress == nil {
            await syncInbox()
        }

        var inPayments: [PaymentResponse] = []
        var outPayments: [PaymentResponse] = []
        // Fetch payments only on full fetch AND when not using UTXO subscription (or on initial
        // sync when lastPaymentFetchTime is 0, or when a payment may have been missed while the
        // subscription was paused, dead, or a live lookup gave up - `paymentCatchUpSince`)
        let catchUpSince = paymentCatchUpSince
        let shouldFetchPayments = activeAddress == nil && (!isUtxoSubscribed || lastPaymentFetchTime == 0 || catchUpSince != nil)
        let paymentSince = min(messageSince, catchUpSince ?? messageSince)
        var paymentsPhaseSucceeded = true
        if shouldFetchPayments {
            paymentCatchUpAsked = nil
            AppLog.log("[ChatService] === FETCHING PAYMENTS (full fetch, utxoSubscribed=%d) ===", isUtxoSubscribed ? 1 : 0)
            if let incomingPayments = await retryUntilSuccess(
                label: "fetch incoming payments",
                maxAttempts: Self.syncPhaseMaxRetryAttempts,
                operation: { [self] in try await fetchIncomingPayments(for: wallet.publicAddress, blockTime: paymentSince) }
            ) {
                inPayments = incomingPayments.payments
                // cut short by the server: what came goes in, and the window stays owed (`owePayments`). Not a failed sync: that
                // read everything again every few minutes, from the first page (audit 2026-12-28 M1)
                if !incomingPayments.complete { paymentsPhaseSucceeded = false; paymentsCutShort = true }
            } else {
                paymentsPhaseSucceeded = false
                allPhasesSucceeded = false
                AppLog.log("%@", "[ChatService] Incoming payment phase skipped this cycle - continuing with remaining phases")
            }

            if let outgoingPayments = await retryUntilSuccess(
                label: "fetch outgoing payments",
                maxAttempts: Self.syncPhaseMaxRetryAttempts,
                operation: { [self] in try await fetchOutgoingPayments(for: wallet.publicAddress, blockTime: paymentSince) }
            ) {
                outPayments = outgoingPayments.payments
                if !outgoingPayments.complete { paymentsPhaseSucceeded = false; paymentsCutShort = true }
            } else {
                paymentsPhaseSucceeded = false
                allPhasesSucceeded = false
                AppLog.log("%@", "[ChatService] Outgoing payment phase skipped this cycle - continuing with remaining phases")
            }
            AppLog.log("[ChatService] === PAYMENT FETCH COMPLETE: in=%d, out=%d ===", inPayments.count, outPayments.count)

            // Update last payment fetch time for UTXO subscription - only when BOTH payment
            // fetches actually succeeded. Advancing this cursor (or setting the initial-sync
            // baseline) off a failed fetch would permanently skip the unfetched window.
            if paymentsCutShort, isActiveWallet(wallet.publicAddress) { owePayments(since: paymentSince) }
            if paymentsPhaseSucceeded, isActiveWallet(wallet.publicAddress) {
                if !inPayments.isEmpty || !outPayments.isEmpty {
                    let maxInTime = inPayments.compactMap { $0.blockTime }.newestBlockTime() ?? 0
                    let maxOutTime = outPayments.compactMap { $0.blockTime }.newestBlockTime() ?? 0
                    lastPaymentFetchTime = max(maxInTime, maxOutTime, lastPaymentFetchTime)
                } else if lastPaymentFetchTime == 0 {
                    // Set to current time if no payments found on initial sync
                    lastPaymentFetchTime = fallbackSince > 0 ? fallbackSince : UInt64(Date().timeIntervalSince1970 * 1000)
                }
            }
        } else if activeAddress != nil {
            AppLog.log("[ChatService] Skipping payment fetch - active conversation only")
        } else {
            AppLog.log("[ChatService] Skipping payment fetch - UTXO subscription active")
        }

        AppLog.log("[ChatService] Fetched: %d incoming handshakes, %d outgoing handshakes", incoming.count, outgoing.count)
        if shouldFetchPayments {
            AppLog.log("[ChatService] Fetched: %d incoming payments, %d outgoing payments", inPayments.count, outPayments.count)
        }

        // The fetches above cross many network `await`s. If the user switched/imported a different
        // wallet in that window, applying these results now would write the previous wallet's
        // messages into the new wallet's store. Bail out before touching any shared state.
        guard isActiveWallet(wallet.publicAddress) else {
            AppLog.log("%@", "[ChatService] Wallet changed mid-sync - discarding stale results for \(wallet.publicAddress.suffix(10))")
            return
        }

        // Get private key for decryption
        let privateKey = WalletManager.shared.getPrivateKey()

        // Process handshakes - this extracts aliases
        await processHandshakes(incoming, isOutgoing: false, myAddress: wallet.publicAddress, privateKey: privateKey)
        await processHandshakes(outgoing, isOutgoing: true, myAddress: wallet.publicAddress, privateKey: privateKey)
        if shouldFetchPayments {
            // Filter out handshake transactions from payment lists to prevent
            // handshakes being duplicated as payment messages (Bug 4: wallet re-import)
            let handshakeTxIds = Set(incoming.map { $0.txId } + outgoing.map { $0.txId })
            if !handshakeTxIds.isEmpty {
                let inBefore = inPayments.count
                let outBefore = outPayments.count
                inPayments = inPayments.filter { !handshakeTxIds.contains($0.txId) }
                outPayments = outPayments.filter { !handshakeTxIds.contains($0.txId) }
                let filtered = (inBefore - inPayments.count) + (outBefore - outPayments.count)
                if filtered > 0 {
                    AppLog.log("[ChatService] Filtered %d handshake txs from payment results", filtered)
                }
            }
            await processPayments(inPayments, isOutgoing: false, myAddress: wallet.publicAddress, privateKey: privateKey)
            await processPayments(outPayments, isOutgoing: true, myAddress: wallet.publicAddress, privateKey: privateKey)
            if paymentsPhaseSucceeded { paymentsCaughtUp(from: paymentSince, account: wallet.publicAddress) }
        }

        // Fetch saved handshakes from self-stash to get our aliases for outgoing messages.
        // This is a self-healing RECOVERY scan, not a prerequisite for new-message delivery:
        // it always re-reads the self-stash from block_time 0 (no cursor to corrupt), so a
        // failed attempt loses nothing - the next cycle scans the exact same range. It must
        // never bail out of the sync: when the indexer persistently 5xxes this one endpoint,
        // the contextual-message phases below still have to run.
        if await retryUntilSuccess(
            label: "fetch saved handshakes",
            maxAttempts: Self.syncPhaseMaxRetryAttempts,
            operation: { [self] in try await fetchSavedHandshakes(myAddress: wallet.publicAddress, privateKey: privateKey) }
        ) == nil {
            AppLog.log("%@", "[ChatService] Saved-handshake phase skipped this cycle - continuing to contextual messages")
        }

        // Reclassify misidentified handshakes:
        // If self-stash confirms we have handshakes with a contact but conversation has
        // no handshake messages, the earliest payment is likely the handshake (Bug 4 fix)
        await reclassifyMisidentifiedHandshakes()
        purgeContractAddressPaymentChats()

        // Migrate legacy aliases to deterministic routing states (one-time)
        if let privKey = privateKey {
            migrateToDeterministicAliases(privateKey: privKey)
        }

        // Re-check ownership after the handshake/payment processing awaits, before the contextual
        // message fetch pulls and stores per-conversation history under this wallet.
        guard isActiveWallet(wallet.publicAddress) else {
            AppLog.log("%@", "[ChatService] Wallet changed mid-sync - skipping contextual fetch for \(wallet.publicAddress.suffix(10))")
            return
        }

        // Now fetch contextual messages for all known aliases
        // A summary, not the maps: the full dump wrote every contact's address into the device
        // log on every sync. Verbose API Logging adds a shortened map: never a whole alias paired
        // with a whole address.
        func aliasSummary(_ map: [String: Set<String>]) -> String {
            let tags = map.values.reduce(0) { $0 + $1.count }
            let withExtras = map.values.filter { $0.count > 1 }.count
            return "\(map.count) contacts, \(tags) tags (\(withExtras) with legacy extras)"
        }
        AppLog.log("%@", "[ChatService] Aliases - incoming: \(aliasSummary(conversationAliases)); ours: \(aliasSummary(ourAliases)); routing states: \(routingStates.count)")
        if currentSettings.verboseAPILogging {
            func shortened(_ map: [String: Set<String>]) -> String {
                map.map { entry -> String in
                    let tags = entry.value.map { String($0.prefix(4)) + "…" }.sorted()
                    return "…\(entry.key.suffix(8)): \(tags)"
                }
                .sorted().joined(separator: ", ")
            }
            AppLog.log("%@", "[ChatService] Current aliases: \(shortened(conversationAliases))")
            AppLog.log("%@", "[ChatService] Our aliases: \(shortened(ourAliases))")
        }
        // once per account: what a K from before quantum-safe chats read past
        let quantumSafeFloor = isFullFetch ? quantumSafeCatchUpFloor(account: wallet.publicAddress) : nil
        if quantumSafeFloor != nil { AppLog.log("[ChatService] Quantum-safe chats: reading every chat again since December 18") }
        if let active = activeAddress {
            let completed = await fetchContextualMessagesForActive(
                contactAddress: active,
                myAddress: wallet.publicAddress,
                privateKey: privateKey,
                fallbackSince: fallbackSince,
                nowMs: nowMs
            )
            activeFetchSucceeded = completed
            if !completed { allPhasesSucceeded = false }
        } else {
            let completed = await fetchContextualMessages(
                myAddress: wallet.publicAddress,
                privateKey: privateKey,
                fallbackSince: fallbackSince,
                nowMs: nowMs,
                quantumSafeFloor: quantumSafeFloor
            )
            if !completed { allPhasesSucceeded = false }
            if completed, let quantumSafeFloor, isActiveWallet(wallet.publicAddress),
               await !fillQuantumSafeMemos(since: applyMessageRetention(to: quantumSafeFloor), myAddress: wallet.publicAddress, privateKey: privateKey) {
                allPhasesSucceeded = false
            }
        }

        // A contextual pass can come back false because the wallet changed mid-fetch; never
        // persist this run's aliases/cursors into the new wallet's state in that case.
        guard isActiveWallet(wallet.publicAddress) else {
            AppLog.log("%@", "[ChatService] Wallet changed mid-sync - skipping finalization for \(wallet.publicAddress.suffix(10))")
            return
        }

        await retryIncomingWarningResolutionsOnSync(
            myAddress: wallet.publicAddress,
            privateKey: privateKey
        )

        // Note: saveMessages() is handled by defer block via endSyncBlockTime() to leverage batching
        // Only save metadata that doesn't go through MessageStore
        saveConversationAliases()
        saveOurAliases()
        saveConversationIds()
        saveRoutingStates()

        // Cycle-level success (advances the global lastPollTime fallback cursor via
        // endSyncBlockTime and drives connection status) requires every cursor-bearing phase to
        // have succeeded. The saved-handshake recovery scan is deliberately excluded: it always
        // re-scans from block_time 0, so skipping it has zero cursor cost and must not make an
        // otherwise-healthy cycle look failed while one indexer endpoint is broken.
        if allPhasesSucceeded {
            // Update last successful sync date for connection status
            lastSuccessfulSyncDate = Date()
            if isFullFetch {
                await apiClient.recordIndexerSyncSuccess()
                MessageStore.shared.clearSyncTrouble()
            }
        }
        // awaits since the last check: a switch there must not mark this account's sync a success, or its newest time would be
        // saved as the next account's `lastPollTime` (audit 2026-12-21 M9)
        guard isActiveWallet(wallet.publicAddress) else {
            AppLog.log("%@", "[ChatService] Wallet changed mid-sync - skipping finalization for \(wallet.publicAddress.suffix(10))")
            return
        }
        if isFullFetch {
            noteFullSyncFinished(succeeded: allPhasesSucceeded)
        }

        // marked after its messages are saved: `endSyncBlockTime`, or the write it leaves them to
        if allPhasesSucceeded, paymentsPhaseSucceeded, quantumSafeFloor != nil { quantumSafeCaughtUpOwed = wallet.publicAddress }

        syncSucceeded = allPhasesSucceeded
        AppLog.log("%@", "[ChatService] Fetch complete (allPhases=\(allPhasesSucceeded ? "ok" : "partial")). Total conversations: \(conversations.count), lastPollTime updated to: \(lastPollTime)")
    }

    func getConversation(for contact: Contact) -> Conversation? {
        // By address too: a `Contact` made for someone met in a room has an id of its own until it's saved, and
        // looking only at the id gave one person a second chat. Saved, that list stopped K at every launch
        // (TestFlight, 2026-12-03).
        if let same = conversations.first(where: { $0.contact.id == contact.id }) { return same }
        let address = contact.address.lowercased()
        return conversations.first { $0.contact.address.lowercased() == address }
    }

    /// Your chat with yourself - notes to self, and where messages from unknown senders land -
    /// exists for every account from the start and cannot be deleted: created here if missing
    /// (a new or freshly imported account has no messages to build it from), and any earlier
    /// deletion of it is undone. The chat list pins it first.
    func ensureSelfConversation() {
        guard let mine = WalletManager.shared.currentWallet?.publicAddress, !mine.isEmpty,
              isActiveWallet(mine) else { return }
        contactsManager.clearDeletionTombstone(mine)
        let contact = contactsManager.getOrCreateContact(address: mine)
        _ = getOrCreateConversation(for: contact)
    }

    func getOrCreateConversation(for contact: Contact) -> Conversation {
        if let existing = getConversation(for: contact) {
            return existing
        }

        let conversation = Conversation(contact: contact)
        conversations.append(conversation)
        markConversationDirty(contact.address)
        saveMessages()
        return conversation
    }

    func fetchSendUtxos(for walletAddress: String) async throws -> [UTXO] {
        let read = try await NodePoolService.shared.getUtxosByAddressesSourced([walletAddress])
        // read from the REST API alone, empty or not: nothing can be spent, and it's no node's answer, not missing Kaspa
        // (audit 2026-12-07-4 L14, 2026-12-08-5 L9)
        if read.fromRest { throw KasiaError.networkError(Self.noNodeAnsweredMessage) }
        updateWalletBalanceIfNeeded(address: walletAddress, utxos: read.utxos)
        return await ripened(read.utxos)
    }

    /// Mining rewards old enough to spend are coins like any other, the Chatting Address's too: it counted them in its balance and never
    /// sent them (2026-12-17). Younger ones stay marked, and left out. The score is asked for only when there are any.
    func ripened(_ utxos: [UTXO]) async -> [UTXO] {
        guard utxos.contains(where: { $0.isCoinbase }), let score = await NodePoolService.shared.currentVirtualDaaScore() else { return utxos }
        return Self.ripened(utxos, virtualDaaScore: score)
    }
    nonisolated static func ripened(_ utxos: [UTXO], virtualDaaScore: UInt64?) -> [UTXO] {
        utxos.map { coin in
            guard coin.isCoinbase, !KasiaTransactionBuilder.isYoungReward(coin, virtualDaaScore: virtualDaaScore) else { return coin }
            var ripe = coin
            ripe.isCoinbase = false
            return ripe
        }
    }

    /// Every coin read came from the REST API (no node answered): nothing can be spent, and that's the reason to give.
    /// `addresses`: what was read. An empty answer from the REST API alone says nothing either (audit 2026-12-08-3 L16).
    func requireNodeAnswer(_ utxos: [UTXO], for addresses: [String] = []) throws {
        if !utxos.isEmpty, utxos.allSatisfy(\.fromRest) {
            throw KasiaError.networkError(Self.noNodeAnsweredMessage)
        }
        // a best effort for callers that hold only the coins; a read that decides something uses `nodeAnsweredUtxos`, told
        // by the read itself (audit 2026-12-08-5 L29)
        if utxos.isEmpty, NodePoolService.shared.answeredByRestOnly(addresses) {
            throw KasiaError.networkError(Self.noNodeAnsweredMessage)
        }
    }

    /// The coins on `addresses` as a node says: only the REST API answering throws "No Kaspa node answered", an empty
    /// answer from it included, told by the read itself (audit 2026-12-08-4 L13).
    func nodeAnsweredUtxos(_ addresses: [String]) async throws -> [UTXO] {
        let read = try await NodePoolService.shared.getUtxosByAddressesSourced(addresses)
        if read.fromRest { throw KasiaError.networkError(Self.noNodeAnsweredMessage) }
        return read.utxos
    }

    static var noNodeAnsweredMessage: String { AppLocalization.string("No Kaspa node answered. Try again in a moment.") }

    /// Why a message can't go when no coin is free: no node answered (REST alone), nothing plain to spend (only
    /// covenant-bound coins, which never become spendable), or coins still on their way (audit 2026-12-07-4 L14).
    func noSpendableError(_ utxos: [UTXO]) -> KasiaError {
        if !utxos.isEmpty, utxos.allSatisfy(\.fromRest) { return .networkError(Self.noNodeAnsweredMessage) }
        let couldFree = utxos.contains { $0.covenantId == nil && !$0.fromRest && !$0.isCoinbase } || !pendingMessageUtxos.isEmpty
        if !couldFree { return .networkError(PublicChatService.notEnoughKasMessage) }
        return .networkError(noSpendableFundsYetMessage())
    }

    func formatInsufficientBalanceError(plannedSpendSompi: UInt64, availableSompi: UInt64) -> KasiaError {
        let planned = formatKasAmount(plannedSpendSompi)
        let available = formatKasAmount(availableSompi)
        let template = KaspaUnit.label(AppLocalization.string("Planned spend %@ KAS, but available balance %@ KAS is less than required."))
        let message = String(format: template, locale: AppLocalization.locale, planned, available)
        return KasiaError.networkError(
            message
        )
    }

    func noSpendableFundsYetMessage() -> String {
        AppLocalization.string("No spendable funds available yet. Wait for confirmations and try again.")
    }

    func matchesLocalizedTemplate(_ message: String, key: String) -> Bool {
        let lowered = message.lowercased()
        let localized = KaspaUnit.label(AppLocalization.string(key)).lowercased()
        let segments = localized.components(separatedBy: "%@").filter { !$0.isEmpty }
        guard !segments.isEmpty else { return lowered == localized }

        var searchStart = lowered.startIndex
        for segment in segments {
            guard let range = lowered.range(of: segment, range: searchStart..<lowered.endIndex) else {
                return false
            }
            searchStart = range.upperBound
        }
        return true
    }

    func isInsufficientFundsError(_ error: Error) -> Bool {
        if case let KasiaError.networkError(message) = error {
            return message.lowercased().contains("insufficient funds")
        }
        return error.localizedDescription.lowercased().contains("insufficient funds")
    }

    func isInsufficientBalancePopupError(_ error: Error) -> Bool {
        if case let KasiaError.networkError(message) = error {
            return matchesLocalizedTemplate(
                message,
                key: "Planned spend %@ KAS, but available balance %@ KAS is less than required."
            )
        }
        return false
    }

    func shouldBypassBalancePrecheck(_ error: Error) -> Bool {
        guard case let KasiaError.networkError(message) = error else {
            return false
        }
        if isInsufficientBalancePopupError(error) {
            return false
        }

        let lowered = message.lowercased()
        return lowered.contains("timeout")
            || lowered.contains("connection")
            || lowered.contains("endpoint")
            || lowered.contains("no active nodes")
            || lowered.contains("all endpoints")
            || lowered.contains("unexpected response")
            || lowered.contains("all hedged requests failed")
            || lowered.contains("network path changed")
    }

    func addSompiSafely(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }

    func enqueueOutgoingTxOperation<T>(
        _ operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        let previous = outgoingTxTail
        let operationTask = Task<T, Error> { @MainActor in
            if let previous {
                await previous.value
            }
            return try await operation()
        }
        outgoingTxTail = Task<Void, Never> { @MainActor in
            _ = try? await operationTask.value
        }
        return try await operationTask.value
    }

    /// A queued send runs when its turn comes, and the person may have switched accounts since:
    /// it is refused rather than signed with the new account's key. Its row went with the old
    /// account's messages, where the leftover check fails it at the next launch
    /// (`failPendingSendsFromBeforeThisRun`).
    func refuseIfAccountChanged(ownerAddress: String?, currentAddress: String, pendingTxId: String?, contactAddress: String) throws {
        guard let ownerAddress, ownerAddress != currentAddress else { return }
        AppLog.log("[ChatService] Refused a queued send: the account changed")
        if let pendingTxId {
            markPendingMessageFailed(pendingTxId, contactAddress: contactAddress)
            // its row is the other account's: it read Sending there until K was opened again (audit 2027-01-01)
            sendsRefusedOnSwitch.insert(pendingTxId)
            leftoverPendingSendsCheckedWallets.remove(ownerAddress)
        }
        throw KasiaError.networkError(AppLocalization.string("Not sent: you switched accounts before this went out."))
    }

    func isNoConfirmedInputsError(_ error: Error) -> Bool {
        let localizedNoSpendableFunds = noSpendableFundsYetMessage().lowercased()
        if case let KasiaError.networkError(message) = error {
            let lowered = message.lowercased()
            return lowered.contains(localizedNoSpendableFunds)
                || lowered.contains("no spendable funds available yet")
                || lowered.contains("no confirmed spendable utxos available")
                || lowered.contains("no spendable utxos available")
                // translated too: in another language the payment never waited (audit 2026-12-08-5 M1)
                || lowered.contains(AppLocalization.string("No spendable UTXOs available").lowercased())
                || lowered.contains("no utxos available")
        }
        let lowered = error.localizedDescription.lowercased()
        return lowered.contains(localizedNoSpendableFunds)
            || lowered.contains("no spendable funds available yet")
            || lowered.contains("no confirmed spendable utxos available")
            || lowered.contains("no spendable utxos available")
            || lowered.contains(AppLocalization.string("No spendable UTXOs available").lowercased())
            || lowered.contains("no utxos available")
        // "No Kaspa node answered" is not one: it fails with Retry, never re-queued forever (audit 2026-12-08 L13)
    }

    func nextNoInputRetryDelay(for pendingTxId: String) -> TimeInterval {
        let nextAttempt = (noInputRetryCounts[pendingTxId] ?? 0) + 1
        noInputRetryCounts[pendingTxId] = nextAttempt
        let base = min(60.0, pow(2.0, Double(max(0, nextAttempt - 1))))
        let jitter = Double.random(in: 0.10...0.35)
        return base + (base * jitter)
    }

    func clearNoInputRetryState(for pendingTxId: String?) {
        guard let pendingTxId else { return }
        noInputRetryCounts.removeValue(forKey: pendingTxId)
        scheduledSendRetries.remove(pendingTxId)
        pendingTips.removeValue(forKey: pendingTxId)
    }

    func shouldAttemptMessageUtxoCompaction(
        currentMessageTx: KaspaRpcTransaction,
        plannedFeeSompi: UInt64,
        singleInputFeeSompi: UInt64,
        availableUtxos: [UTXO]
    ) -> Bool {
        guard Date().timeIntervalSince(lastMessageCompactionAt) >= messageCompactionCooldown else {
            return false
        }
        let spendableCount = availableUtxos.filter { !$0.isCoinbase }.count
        guard spendableCount >= 2 else { return false }

        if currentMessageTx.inputs.count >= messageCompactionInputThreshold {
            return true
        }
        guard currentMessageTx.inputs.count > 1 else {
            return false
        }

        let extraFeeSompi = plannedFeeSompi > singleInputFeeSompi
            ? plannedFeeSompi - singleInputFeeSompi
            : 0
        return extraFeeSompi >= messageCompactionFeeThresholdSompi
    }

    func messageCompactionTargetOutputSompi(
        alias: String,
        content: String,
        recipientPublicKey: Data,
        senderScriptPubKey: Data
    ) -> UInt64 {
        let fallback = addSompiSafely(KasiaTransactionBuilder.dustThreshold, 30_000)
        guard let burstMultiplier = UInt64(exactly: messageCompactionTargetBurstMessages) else {
            return fallback
        }

        do {
            let payload = try KasiaTransactionBuilder.buildContextualMessagePayload(
                alias: alias,
                message: content,
                recipientPublicKey: recipientPublicKey
            )
            let singleInputFee = KasiaTransactionBuilder.estimateContextualMessageFee(
                payload: payload,
                inputCount: 1,
                senderScriptPubKey: senderScriptPubKey
            )
            let (burstTotal, overflow) = singleInputFee.multipliedReportingOverflow(by: burstMultiplier)
            let safeBurstTotal = overflow ? UInt64.max : burstTotal
            return addSompiSafely(KasiaTransactionBuilder.dustThreshold, safeBurstTotal)
        } catch {
            return fallback
        }
    }

    func autoCompactMessageUtxos(
        rpcManager: NodePoolService,
        walletAddress: String,
        privateKey: Data,
        senderScriptPubKey: Data,
        availableUtxos: [UTXO],
        minOutputAmount: UInt64
    ) async throws -> (txId: String, endpoint: String) {
        let spendableUtxos = availableUtxos.filter { !$0.isCoinbase }
        let compaction = try KasiaTransactionBuilder.buildMessageCompactionTx(
            from: walletAddress,
            senderPrivateKey: privateKey,
            utxos: spendableUtxos,
            minOutputAmount: minOutputAmount,
            maxInputs: messageCompactionMaxInputs
        )

        let usesUnconfirmedInputs = compaction.selectedUtxos.contains { $0.blockDaaScore == 0 }
        let submitted = try await rpcManager.submitTransaction(compaction.transaction, allowOrphan: usesUnconfirmedInputs)
        reserveMessageOutpoints(compaction.selectedUtxos)
        consumePendingUtxos(compaction.selectedUtxos)
        addPendingOutputs(from: compaction.transaction, txId: submitted.txId, senderScriptPubKey: senderScriptPubKey)
        lastMessageCompactionAt = Date()

        AppLog.log("[ChatService] Auto-compaction tx %@ submitted (inputs=%d, output=%llu, allowOrphan=%@)",
              String(submitted.txId.prefix(12)),
              compaction.selectedUtxos.count,
              compaction.outputAmount,
              usesUnconfirmedInputs ? "true" : "false")
        return submitted
    }

    func ensureSufficientBalanceForMessageSend(
        to contact: Contact,
        content: String,
        walletAddress: String,
        privateKey: Data,
        /// The fee it goes with: a typed one, or its own times a speed (audit 2026-12-08-4 L20: Normal was counted, and a
        /// speed it couldn't afford failed with the builder's raw error).
        feeOverride: UInt64? = nil,
        feeScale: Double = 1
    ) async throws {
        guard let recipientPublicKey = KaspaAddress.publicKey(from: contact.address) else {
            throw KasiaError.invalidAddress
        }
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: walletAddress) else {
            throw KasiaError.invalidAddress
        }

        ensureRoutingState(for: contact.address, privateKey: privateKey)
        let alias = outgoingAlias(for: contact.address)
        let utxos = try await fetchSendUtxos(for: walletAddress)
        let availableUtxos = prepareMessageUtxos(confirmed: utxos)
        let confirmedSpendableTotal = utxos
            .filter { $0.blockDaaScore > 0 && !$0.isCoinbase && $0.isPlainSpendable }
            .reduce(UInt64(0)) { partial, utxo in
                addSompiSafely(partial, utxo.amount)
            }
        let availableBalance = availableUtxos.reduce(UInt64(0)) { partial, utxo in
            addSompiSafely(partial, utxo.amount)
        }
        let payload = try KasiaTransactionBuilder.buildContextualMessagePayload(
            alias: alias,
            message: content,
            recipientPublicKey: recipientPublicKey
        )
        let normalFee = KasiaTransactionBuilder.estimateContextualMessageFee(
            payload: payload,
            inputCount: 1,
            senderScriptPubKey: senderScriptPubKey
        )
        let estimatedFee = feeOverride.map { max($0, normalFee) } ?? FeeSpeed.scaled(normalFee, feeScale)

        guard !availableUtxos.isEmpty else {
            if confirmedSpendableTotal > 0 {
                throw KasiaError.networkError(noSpendableFundsYetMessage())
            }
            throw formatInsufficientBalanceError(
                plannedSpendSompi: estimatedFee,
                availableSompi: availableBalance
            )
        }

        do {
            // built at the fee it will pay (a typed one, or its own times the speed): Normal was checked before (audit
            // 2026-12-08-5 L7)
            _ = try KasiaTransactionBuilder.buildContextualMessageTx(
                from: walletAddress,
                to: contact.address,
                alias: alias,
                message: content,
                senderPrivateKey: privateKey,
                recipientPublicKey: recipientPublicKey,
                utxos: availableUtxos,
                feeOverride: feeOverride ?? (feeScale > 1.0001 ? FeeSpeed.scaled(normalFee, feeScale) : nil)
            )
        } catch {
            if isInsufficientFundsError(error) {
                throw formatInsufficientBalanceError(
                    plannedSpendSompi: estimatedFee,
                    availableSompi: availableBalance
                )
            }
            throw error
        }
    }

    func ensureSufficientBalanceForPaymentSend(
        to contact: Contact,
        amountSompi: UInt64,
        note: String,
        walletAddress: String,
        privateKey: Data,
        /// The speed's or typed fee's extra: counted, so one the balance can't pay says so (audit 2026-12-08-6 L12).
        extraFeeSompi: UInt64 = 0
    ) async throws {
        guard let recipientPublicKey = KaspaAddress.publicKey(from: contact.address) else {
            throw KasiaError.invalidAddress
        }
        guard let recipientScriptPubKey = KaspaAddress.scriptPublicKey(from: contact.address),
              let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: walletAddress) else {
            throw KasiaError.invalidAddress
        }

        let utxos = try await fetchSendUtxos(for: walletAddress)
        let spendable = utxos.filter { $0.blockDaaScore > 0 && !$0.isCoinbase && $0.isPlainSpendable }
        let totalNonCoinbaseBalance = utxos
            .filter { !$0.isCoinbase && $0.isPlainSpendable }
            .reduce(UInt64(0)) { partial, utxo in
                addSompiSafely(partial, utxo.amount)
            }
        let availableBalance = spendable.reduce(UInt64(0)) { partial, utxo in
            addSompiSafely(partial, utxo.amount)
        }

        let paymentPayload = try KasiaTransactionBuilder.buildPaymentPayload(
            message: note,
            amount: amountSompi,
            recipientPublicKey: recipientPublicKey
        )
        let estimatedFee = (try? KasiaTransactionBuilder.estimatePaymentFee(
            utxos: spendable,
            payload: paymentPayload,
            amount: amountSompi,
            recipientScriptPubKey: recipientScriptPubKey,
            senderScriptPubKey: senderScriptPubKey
        ))?.networkFee ?? KasiaTransactionBuilder.estimateSendAllFee(
            utxos: spendable,
            payload: paymentPayload,
            recipientScriptPubKey: recipientScriptPubKey,
            senderScriptPubKey: senderScriptPubKey
        )
        let plannedSpend = addSompiSafely(addSompiSafely(amountSompi, estimatedFee), extraFeeSompi)

        guard !spendable.isEmpty else {
            if totalNonCoinbaseBalance > 0 {
                throw KasiaError.networkError(noSpendableFundsYetMessage())
            }
            throw formatInsufficientBalanceError(
                plannedSpendSompi: plannedSpend,
                availableSompi: availableBalance
            )
        }

        do {
            _ = try KasiaTransactionBuilder.buildPaymentTx(
                from: walletAddress,
                to: contact.address,
                amount: amountSompi,
                note: note,
                senderPrivateKey: privateKey,
                recipientPublicKey: recipientPublicKey,
                utxos: spendable,
                extraFeeSompi: extraFeeSompi
            )
        } catch {
            if isInsufficientFundsError(error) {
                throw formatInsufficientBalanceError(
                    plannedSpendSompi: plannedSpend,
                    availableSompi: availableBalance
                )
            }
            throw error
        }
    }

    func ensureSufficientBalanceForHandshakeSend(
        to contact: Contact,
        isResponse: Bool,
        walletAddress: String,
        alias: String,
        conversationId: String?,
        privateKey: Data,
        recipientPublicKey: Data
    ) async throws {
        let utxos = try await fetchSendUtxos(for: walletAddress)
        let spendable = utxos.filter { $0.blockDaaScore > 0 && !$0.isCoinbase && $0.isPlainSpendable }
        let totalNonCoinbaseBalance = utxos
            .filter { !$0.isCoinbase && $0.isPlainSpendable }
            .reduce(UInt64(0)) { partial, utxo in
                addSompiSafely(partial, utxo.amount)
            }
        let (handshakeUtxos, _) = splitUtxosForHandshake(spendable)
        let availableBalance = handshakeUtxos.reduce(UInt64(0)) { partial, utxo in
            addSompiSafely(partial, utxo.amount)
        }
        let plannedSpend = KasiaTransactionBuilder.handshakeAmount

        guard !handshakeUtxos.isEmpty else {
            if totalNonCoinbaseBalance > 0 {
                throw KasiaError.networkError(noSpendableFundsYetMessage())
            }
            throw formatInsufficientBalanceError(
                plannedSpendSompi: plannedSpend,
                availableSompi: availableBalance
            )
        }

        do {
            _ = try KasiaTransactionBuilder.buildHandshakeTx(
                from: walletAddress,
                to: contact.address,
                alias: alias,
                conversationId: conversationId,
                isResponse: isResponse,
                senderPrivateKey: privateKey,
                recipientPublicKey: recipientPublicKey,
                utxos: handshakeUtxos
            )
        } catch {
            if isInsufficientFundsError(error) {
                throw formatInsufficientBalanceError(
                    plannedSpendSompi: plannedSpend,
                    availableSompi: availableBalance
                )
            }
            throw error
        }
    }

    /// `replyTo`: what the composer is replying to; every other send (a notification's Reply, Siri, a share) has none. `owner`:
    /// the account it was sent from, where something slow came first. `onShown`: it's in the chat, so the composer lets it go.
    func sendMessage(to contact: Contact, content: String, messageType: ChatMessage.MessageType = .contextual, feeOverride: UInt64? = nil,
                     replyTo reply: ChatMessage? = nil, owner: String? = nil, feeScale: Double = 1,
                     onShown: (@MainActor () -> Void)? = nil) async throws {
        guard let shown = try showMessage(to: contact, content: content, messageType: messageType, replyTo: reply, owner: owner) else { return }
        onShown?()
        // a speed is priced from the payload that goes, its reply envelope included (audit 2026-12-08-2 L6)
        try await sendShownMessage(shown, feeOverride: feeOverride, feeScale: feeScale)
    }

    /// A message in its chat as Sending, with nothing done for it yet.
    struct ShownMessage {
        fileprivate let contact: Contact
        fileprivate let message: ChatMessage
        fileprivate let walletAddress: String
        fileprivate let privateKey: Data
    }

    /// The first half of a send, done within the tap: the chat draws the emptied text field and the new message in one go
    /// (`SendFlight`). Nil when there's nothing to send.
    func showMessage(to contact: Contact, content: String, messageType: ChatMessage.MessageType = .contextual,
                     replyTo reply: ChatMessage? = nil, owner: String? = nil) throws -> ShownMessage? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // an upload or a photo being made smaller can outlast the account that sent it
        try refuseOtherAccount(owner)
        // Writing to someone is consent: their chat is accepted, and a block on them lifts.
        acceptChat(contact.address)
        guard let wallet = WalletManager.shared.currentWallet else {
            throw KasiaError.walletNotFound
        }
        guard let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KasiaError.keychainError("Could not get private key")
        }

        // If replying, wrap the content in the shared reply envelope (matches the group send) so the quote survives even if the original message is later pruned.
        let payload: String
        if let reply {
            let preview = MessageReplyCodec.previewText(for: reply.content)
            payload = MessageReplyCodec.encode(
                replyToId: reply.txId,
                replyToSender: reply.senderAddress,
                replyToPreview: preview,
                text: trimmed
            )
        } else {
            payload = trimmed
        }

        let pendingTxId = "pending_\(UUID().uuidString)"
        let pendingTimestamp = Date()
        #if DEBUG
        if FakeSends.isOn {
            addMessageToConversation(ChatMessage(
                txId: pendingTxId, senderAddress: wallet.publicAddress, receiverAddress: contact.address, content: payload, timestamp: pendingTimestamp,
                blockTime: UInt64(pendingTimestamp.timeIntervalSince1970 * 1000), isOutgoing: true, messageType: messageType, deliveryStatus: .sent
            ), contactAddress: contact.address)
            FakeSends.answer {
                self.addMessageToConversation(ChatMessage(
                    txId: "pending_\(UUID().uuidString)", senderAddress: contact.address, receiverAddress: wallet.publicAddress, content: payload, timestamp: Date(),
                    blockTime: UInt64(Date().timeIntervalSince1970 * 1000), isOutgoing: false, messageType: messageType, deliveryStatus: .sent
                ), contactAddress: contact.address)
            }
            return nil
        }
        #endif
        let pendingMessage = ChatMessage(
            txId: pendingTxId,
            senderAddress: wallet.publicAddress,
            receiverAddress: contact.address,
            content: payload,
            timestamp: pendingTimestamp,
            blockTime: UInt64(pendingTimestamp.timeIntervalSince1970 * 1000),
            isOutgoing: true,
            messageType: messageType,
            deliveryStatus: .pending
        )
        addMessageToConversation(pendingMessage, contactAddress: contact.address)
        enqueuePendingOutgoing(contactAddress: contact.address, pendingTxId: pendingTxId, messageType: messageType, timestamp: pendingTimestamp)
        saveMessages()
        return ShownMessage(contact: contact, message: pendingMessage, walletAddress: wallet.publicAddress, privateKey: privateKey)
    }


    /// And the rest of it.
    func sendShownMessage(_ shown: ShownMessage, feeOverride: UInt64? = nil, feeScale: Double = 1) async throws {
        let contact = shown.contact, pendingMessage = shown.message
        let pendingTxId = pendingMessage.txId, payload = pendingMessage.content
        // between the tap and here the account can't have changed, but nothing is signed for another one
        try refuseOtherAccount(shown.walletAddress)

        // its fee or speed kept by its row now: a check that fails before `sendMessageInternal` still retries at it (audit
        // 2026-12-08-4 L14)
        _ = OutgoingMessageFees.fee(feeOverride, for: pendingTxId)
        _ = OutgoingMessageFees.scale(feeScale, for: pendingTxId)
        // Queued at once, with nothing awaited first: texts go out in the order they were sent (audit 2026-12-08-3 M4). The
        // balance check and the speed's price (`feeScale`, inside `sendMessageInternal`) run at its turn.
        try await enqueueOutgoingTxOperation {
            do {
                try await self.ensureSufficientBalanceForMessageSend(
                    to: contact,
                    content: payload,
                    walletAddress: shown.walletAddress,
                    privateKey: shown.privateKey,
                    feeOverride: feeOverride,
                    feeScale: feeScale
                )
            } catch {
                if self.isInsufficientBalancePopupError(error) {
                    self.markPendingMessageFailed(pendingTxId, contactAddress: contact.address)
                    throw error
                } else if self.isNoConfirmedInputsError(error) {
                    AppLog.log("[ChatService] Message send precheck deferred: %@", error.localizedDescription)
                } else if self.shouldBypassBalancePrecheck(error) {
                    AppLog.log("[ChatService] Message balance precheck unavailable, continuing send: %@", error.localizedDescription)
                } else {
                    self.markPendingMessageFailed(pendingTxId, contactAddress: contact.address)
                    throw error
                }
            }
            try await self.sendMessageInternal(
                to: contact,
                content: payload,
                messageType: pendingMessage.messageType,
                pendingTxId: pendingTxId,
                pendingMessageId: pendingMessage.id,
                feeOverride: feeOverride,
                feeScale: feeScale,
                ownerAddress: shown.walletAddress
            )
        }

        // Successful send: refresh the Share Extension's recents and donate an
        // INSendMessageIntent so iOS can surface this conversation as a share-sheet
        // direct target (requires IntentsSupported in the extension's Info.plist).
        SharedDataManager.recordRecentConversation(address: contact.address, alias: contact.alias)
        donateSendMessageIntent(for: contact)
    }

    /// Donates an INSendMessageIntent for this conversation. After a few donations iOS shows the
    /// conversation as a suggested direct target in the system share sheet; the Share Extension
    /// reads the donated `conversationIdentifier` (the contact address) back from
    /// `extensionContext.intent` to pre-select the contact.
    private func donateSendMessageIntent(for contact: Contact) {
        let trimmedAlias = contact.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmedAlias.isEmpty ? Contact.generateDefaultAlias(from: contact.address) : trimmedAlias

        let recipient = INPerson(
            personHandle: INPersonHandle(value: contact.address, type: .unknown),
            nameComponents: nil,
            displayName: displayName,
            image: nil,
            contactIdentifier: nil,
            customIdentifier: contact.address
        )

        let intent = INSendMessageIntent(
            recipients: [recipient],
            outgoingMessageType: .outgoingMessageText,
            content: nil,
            speakableGroupName: INSpeakableString(spokenPhrase: displayName),
            conversationIdentifier: contact.address,
            serviceName: "KaChat",
            sender: nil,
            attachments: nil
        )

        let interaction = INInteraction(intent: intent, response: nil)
        interaction.groupIdentifier = contact.address
        interaction.direction = .outgoing
        interaction.donate { error in
            if let error {
                AppLog.log("[ChatService] INSendMessageIntent donation failed: %@", error.localizedDescription)
            }
        }
    }

    func sendAudio(
        to contact: Contact,
        audioData: Data,
        fileName: String = "audio.webm",
        mimeType: String = "audio/webm",
        replyTo reply: ChatMessage? = nil,
        owner: String? = nil,
        /// Its own fee times this (the fee panel's speed or Edit, owner 2026-12-08), priced from what it sends: a note
        /// sent on chain after its Nextcloud upload failed is priced as itself, not as the link (audit 2026-12-08 M4).
        feeScale: Double = 1,
        onShown: (@MainActor () -> Void)? = nil
    ) async throws {
        guard !audioData.isEmpty else {
            throw KasiaError.networkError("Audio file is empty")
        }

        let resolvedFileName = fileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "audio.webm"
            : fileName
        let resolvedMimeType = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "audio/webm"
            : mimeType
        let base64 = audioData.base64EncodedString()
        // Deterministic field order (mimeType before the multi-MB content) so every client's
        // head-window preview sniff can identify the media kind - see MediaFileEnvelope.
        let jsonString = MediaFileEnvelope.json(
            name: resolvedFileName,
            size: audioData.count,
            mimeType: resolvedMimeType,
            dataUrlContent: "data:\(resolvedMimeType);base64,\(base64)"
        )

        try await sendMessage(to: contact, content: jsonString, messageType: .audio, replyTo: reply, owner: owner,
                              feeScale: feeScale, onShown: onShown)
    }

    /// A long on-chain voice note (MESSAGING.md, "Long voice notes (multi-part)"): each of
    /// `parts` is a complete WebM-Opus file of at most 14.5 s, sent as its own ordinary voice
    /// message tagged `voicePart` {id, index, count}, so old clients show N notes in order and
    /// this app shows one.
    ///
    /// - The balance is checked for ALL parts before anything goes out, so a half-sent note is
    ///   unlikely.
    /// - Every part's row is created up front (the one bubble shows Sending), then the parts go
    ///   through the outgoing queue one after another, so each spends the previous one's change.
    /// - A part that fails stops the rest: they are marked failed too, and Retry on the bubble
    ///   resends only the failed parts (`retryVoiceNoteParts`).
    /// - Parts carry no reply envelope: a reply would take them off the binary media frame and
    ///   past what one transaction carries. A reply being composed is dropped, as after any send.
    func sendVoiceNoteParts(
        to contact: Contact,
        parts: [Data],
        mimeType: String = "audio/webm",
        owner: String? = nil,
        /// Each part pays its own fee times this (the fee panel's speed or Edit, owner 2026-12-08); 1 is the network's.
        feeScale: Double = 1,
        onShown: (@MainActor () -> Void)? = nil
    ) async throws {
        try await sendMediaParts(to: contact, parts: parts, mimeType: mimeType, owner: owner, feeScale: feeScale, onShown: onShown)
    }

    /// Nothing one account was sending goes out from another.
    func refuseOtherAccount(_ owner: String?) throws {
        guard let owner, WalletManager.shared.currentWallet?.publicAddress != owner else { return }
        throw KasiaError.walletNotFound
    }

    /// The parts of one long voice note or one multi-part photo (`mediaPart` tag, chunks of the
    /// JPEG; MESSAGING.md "Photos: quality tiers and multi-part photos"), sent as described on
    /// `sendVoiceNoteParts`.
    func sendMediaParts(
        to contact: Contact,
        parts: [Data],
        mimeType: String,
        owner: String? = nil,
        feeScale: Double = 1,
        onShown: (@MainActor () -> Void)? = nil
    ) async throws {
        try refuseOtherAccount(owner)
        guard parts.count >= 2, parts.count <= VoicePartTag.maxParts, !parts.contains(where: \.isEmpty) else {
            throw KasiaError.networkError("Audio file is empty")
        }
        acceptChat(contact.address)
        guard let wallet = WalletManager.shared.currentWallet else {
            throw KasiaError.walletNotFound
        }
        guard let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KasiaError.keychainError("Could not get private key")
        }
        let resolvedMimeType = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "audio/webm"
            : mimeType
        let isPhoto = resolvedMimeType.lowercased().hasPrefix("image/")
        let groupId = VoicePartTag.newGroupId()
        var contents: [String] = []
        for (offset, data) in parts.enumerated() {
            guard let tag = VoicePartTag(id: groupId, index: offset + 1, count: parts.count) else {
                throw KasiaError.networkError("Audio file is empty")
            }
            contents.append(MediaFileEnvelope.json(
                name: isPhoto ? MediaPartName.photo(index: tag.index, count: tag.count, mimeType: resolvedMimeType) : tag.fileName,
                size: data.count,
                mimeType: resolvedMimeType,
                dataUrlContent: "data:\(resolvedMimeType);base64,\(data.base64EncodedString())",
                voicePart: isPhoto ? nil : tag,
                mediaPart: isPhoto ? tag : nil
            ))
        }

        // The whole note first, before a single part goes out.
        do {
            try await ensureSufficientBalanceForVoiceParts(
                to: contact,
                contents: contents,
                walletAddress: wallet.publicAddress,
                privateKey: privateKey,
                feeScale: feeScale
            )
        } catch {
            if isNoConfirmedInputsError(error) {
                AppLog.log("[ChatService] Voice note precheck deferred: %@", error.localizedDescription)
            } else if shouldBypassBalancePrecheck(error) {
                AppLog.log("[ChatService] Voice note balance precheck unavailable, continuing send: %@", error.localizedDescription)
            } else {
                throw error
            }
        }
        // the check took a while: never this account's parts in another's chats (audit 2026-12-05 M5)
        try refuseOtherAccount(wallet.publicAddress)

        // Every part's row now, a millisecond apart so they keep their order.
        let start = Date()
        var pending: [(txId: String, id: UUID, content: String)] = []
        for (offset, content) in contents.enumerated() {
            let pendingTxId = "pending_\(UUID().uuidString)"
            let timestamp = start.addingTimeInterval(Double(offset) / 1000)
            let message = ChatMessage(
                txId: pendingTxId,
                senderAddress: wallet.publicAddress,
                receiverAddress: contact.address,
                content: content,
                timestamp: timestamp,
                blockTime: UInt64(timestamp.timeIntervalSince1970 * 1000),
                isOutgoing: true,
                messageType: .audio,
                deliveryStatus: .pending
            )
            addMessageToConversation(message, contactAddress: contact.address)
            enqueuePendingOutgoing(contactAddress: contact.address, pendingTxId: pendingTxId, messageType: .audio, timestamp: timestamp)
            pending.append((pendingTxId, message.id, content))
        }
        onShown?()
        saveMessages()

        // Leaving K mid-note: iOS gives the remaining parts time to go out, ended once whichever
        // comes first, the loop or the expiry (audit 2026-12-06 M7).
        let background = MediaPartsBackgroundTask(name: "kachat.media-parts")
        defer { background.end() }
        // every part's speed kept by its row now: parts after one that fails are retried at it too (audit 2026-12-08-3 L3)
        for part in pending { _ = OutgoingMessageFees.scale(feeScale, for: part.txId) }
        for (offset, part) in pending.enumerated() {
            do {
                try await enqueueOutgoingTxOperation {
                    try await self.sendMessageInternal(
                        to: contact,
                        content: part.content,
                        messageType: .audio,
                        pendingTxId: part.txId,
                        pendingMessageId: part.id,
                        // each part's own fee times the speed, priced in the queue (L1)
                        feeScale: feeScale,
                        ownerAddress: wallet.publicAddress,
                        failInsteadOfDeferring: true
                    )
                }
            } catch {
                // A throw that left this part's row on Sending (a key unreadable this instant)
                // fails it, so the bubble offers Retry rather than waiting forever.
                let row = conversations.first(where: { $0.contact.address == contact.address })?
                    .messages.first(where: { $0.id == part.id })
                if row?.deliveryStatus == .pending {
                    markPendingMessageFailed(row?.txId ?? part.txId, contactAddress: contact.address)
                }
                // The rest never went: failed too, so one Retry resends them in order.
                for rest in pending[(offset + 1)...] {
                    markPendingMessageFailed(rest.txId, contactAddress: contact.address)
                }
                saveMessages()
                // The note is in the chat now, its failed parts with Retry: the composer clears
                // rather than offering to send the whole note (and pay for it) again.
                throw MediaPartsSendError(underlying: error)
            }
        }

        SharedDataManager.recordRecentConversation(address: contact.address, alias: contact.alias)
        donateSendMessageIntent(for: contact)
    }

    /// Retry on a long voice note's bubble: only its failed parts, in index order, one after
    /// another. Stops at the first that fails again.
    func retryVoiceNoteParts(_ failedParts: [ChatMessage], contact: Contact) async throws {
        let ids = Set(failedParts.map(\.id))
        guard !ids.isEmpty, retryingVoicePartIds.isDisjoint(with: ids) else { return }
        retryingVoicePartIds.formUnion(ids)
        defer { retryingVoicePartIds.subtract(ids) }
        for part in failedParts where part.isOutgoing && part.deliveryStatus == .failed {
            try await retryOutgoingMessage(part, contact: contact, asPart: true)
        }
    }

    /// The balance check for a long voice note: what all its parts cost together (each a
    /// self-send paying only its fee), and the first part must build on the coins there are.
    /// Leaves the dust threshold over, so the last part still has a change output to stand on.
    func ensureSufficientBalanceForVoiceParts(
        to contact: Contact,
        contents: [String],
        walletAddress: String,
        privateKey: Data,
        /// The speed every part pays at (audit 2026-12-08 M5: the check counted Normal).
        feeScale: Double = 1
    ) async throws {
        guard let first = contents.first else { return }
        guard let recipientPublicKey = KaspaAddress.publicKey(from: contact.address),
              let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: walletAddress) else {
            throw KasiaError.invalidAddress
        }
        try await ensureSufficientBalanceForMessageSend(
            to: contact,
            content: first,
            walletAddress: walletAddress,
            privateKey: privateKey
        )
        ensureRoutingState(for: contact.address, privateKey: privateKey)
        let alias = outgoingAlias(for: contact.address)
        var totalFee: UInt64 = 0
        for content in contents {
            let payload = try KasiaTransactionBuilder.buildContextualMessagePayload(
                alias: alias,
                message: content,
                recipientPublicKey: recipientPublicKey
            )
            totalFee = addSompiSafely(totalFee, FeeSpeed.scaled(KasiaTransactionBuilder.estimateContextualMessageFee(
                payload: payload,
                inputCount: 1,
                senderScriptPubKey: senderScriptPubKey
            ), feeScale))
        }
        let utxos = try await fetchSendUtxos(for: walletAddress)
        let available = prepareMessageUtxos(confirmed: utxos).reduce(UInt64(0)) { addSompiSafely($0, $1.amount) }
        let required = addSompiSafely(totalFee, KasiaTransactionBuilder.dustThreshold)
        guard available >= required else {
            throw formatInsufficientBalanceError(plannedSpendSompi: required, availableSompi: available)
        }
    }

    /// Sends a photo - same inline JSON envelope as `sendAudio`, just an image mimeType, matching
    /// Android's `ImageMessage` (which itself reuses its `VoiceMessageContent` shape). Reuses the
    /// `.audio` message type since rendering already keys off the JSON's `mimeType`, not this.
    func sendImage(
        to contact: Contact,
        imageData: Data,
        fileName: String = "photo.jpg",
        mimeType: String = "image/jpeg",
        replyTo reply: ChatMessage? = nil,
        owner: String? = nil,
        /// Each transaction pays its own fee times this (the speed picked after the quality, owner 2026-12-08).
        feeScale: Double = 1,
        onShown: (@MainActor () -> Void)? = nil
    ) async throws {
        guard !imageData.isEmpty else {
            throw KasiaError.networkError("Image is empty")
        }
        if onShown != nil { await MediaFile.prime(imageData, mimeType: mimeType.isEmpty ? "image/jpeg" : mimeType) }
        // Bigger than one transaction carries (a Medium or High photo): its chunks, as one
        // multi-part photo.
        let chunks = PhotoPolicy.chunks(imageData, forGroup: false)
        if chunks.count > 1 {
            try await sendMediaParts(to: contact, parts: chunks, mimeType: mimeType.isEmpty ? "image/jpeg" : mimeType, owner: owner,
                                     feeScale: feeScale, onShown: onShown)
            return
        }

        let resolvedFileName = fileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "photo.jpg"
            : fileName
        let resolvedMimeType = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "image/jpeg"
            : mimeType
        let base64 = imageData.base64EncodedString()
        let jsonString = MediaFileEnvelope.json(
            name: resolvedFileName,
            size: imageData.count,
            mimeType: resolvedMimeType,
            dataUrlContent: "data:\(resolvedMimeType);base64,\(base64)"
        )
        try await sendMessage(to: contact, content: jsonString, messageType: .audio, replyTo: reply,
                              owner: owner, feeScale: feeScale, onShown: onShown)
    }

    /// `asPart`: one part of a long voice note or photo, so an error fails it rather than
    /// scheduling a later retry that the next parts would overtake.
    func retryOutgoingMessage(_ message: ChatMessage, contact: Contact, asPart: Bool = false) async throws {
        // Not confirmed may have landed: a second send could post or pay it twice.
        guard message.isOutgoing, message.deliveryStatus != .warning else { return }
        switch message.messageType {
        case .contextual, .audio:
            // Pending from this moment, before the queue reaches it: a second tap finds nothing
            // left to retry, where the row used to stay Failed and post twice.
            guard let row = conversations.first(where: { $0.contact.address == contact.address })?
                .messages.first(where: { $0.id == message.id }),
                  row.txId == message.txId, row.deliveryStatus == .failed else { return }
            resetPendingMessage(message.txId, contactAddress: contact.address)
            saveMessages()
            let ownerAddress = WalletManager.shared.currentWallet?.publicAddress
            try await enqueueOutgoingTxOperation {
                // a text retried at a fee or speed of its own: checked against the balance first, so one it can't pay says
                // so as a first send does, never the builder's raw error (audit 2026-12-08-6 L11)
                let keptFee = OutgoingMessageFees.fee(nil, for: message.txId)
                let keptScale = OutgoingMessageFees.scale(1, for: message.txId)
                if !asPart, message.messageType == .contextual, keptFee != nil || keptScale > 1.0001,
                   let wallet = WalletManager.shared.currentWallet, wallet.publicAddress == ownerAddress,
                   let privateKey = WalletManager.shared.getPrivateKey() {
                    do {
                        try await self.ensureSufficientBalanceForMessageSend(
                            to: contact, content: message.content, walletAddress: wallet.publicAddress, privateKey: privateKey,
                            feeOverride: keptFee, feeScale: keptScale
                        )
                    } catch {
                        if self.isInsufficientBalancePopupError(error) {
                            self.markPendingMessageFailed(message.txId, contactAddress: contact.address)
                            throw error
                        }
                        // anything else (no confirmed inputs yet, no answer): the send below says what it is
                    }
                }
                try await self.sendMessageInternal(
                    to: contact,
                    content: message.content,
                    messageType: message.messageType,
                    pendingTxId: message.txId,
                    pendingMessageId: message.id,
                    ownerAddress: ownerAddress,
                    failInsteadOfDeferring: asPart
                )
            }
        case .handshake:
            let isResponse = shouldRetryHandshakeAsResponse(for: contact.address)
            let pendingTxId = message.txId.hasPrefix("pending_") ? message.txId : nil
            try await sendHandshake(to: contact, isResponse: isResponse, pendingTxId: pendingTxId)
        case .payment:
            return
        }
    }

    func sendMessageInternal(
        to contact: Contact,
        content: String,
        messageType: ChatMessage.MessageType,
        pendingTxId: String?,
        pendingMessageId: UUID? = nil,
        spendableFundsRetryAttempt: Int = 0,
        feeOverride: UInt64? = nil,
        /// A speed: this transaction's own fee times it, priced here, in the queue, from what's built (audit 2026-12-08-3
        /// L1, M4: priced before the queue, a failed estimate sent it at Normal and the wait let a later text go first).
        feeScale: Double = 1,
        /// The account this send was queued under: it never signs as another one.
        ownerAddress: String? = nil,
        /// A part of a multi-part note: a later retry would let the next parts go first, so an
        /// error that would schedule one fails the part instead and the caller stops there.
        failInsteadOfDeferring: Bool = false
    ) async throws {
        guard let wallet = WalletManager.shared.currentWallet else {
            throw KasiaError.walletNotFound
        }
        try refuseIfAccountChanged(ownerAddress: ownerAddress, currentAddress: wallet.publicAddress, pendingTxId: pendingTxId, contactAddress: contact.address)

        // By the time the queue gets here the row may be Sent, Not confirmed or deleted: nothing
        // to send, and sending anyway could post it twice.
        if let pendingTxId {
            let row = conversations.first(where: { $0.contact.address == contact.address })?
                .messages.first(where: { $0.txId == pendingTxId })
            guard let row, row.deliveryStatus == .pending || row.deliveryStatus == .failed else {
                AppLog.log("[ChatService] Queued send %@ has nothing left to send", String(pendingTxId.prefix(12)))
                return
            }
        }

        guard let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KasiaError.keychainError("Could not get private key")
        }

        // Get recipient's public key from their address
        guard let recipientPublicKey = KaspaAddress.publicKey(from: contact.address) else {
            throw KasiaError.invalidAddress
        }
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: wallet.publicAddress) else {
            throw KasiaError.invalidAddress
        }

        // "You start chatting back to someone who told you they are chatting with you": until
        // this very moment we had no routing state and no alias for them, so nothing they sent
        // us was ever queried (see recoverPreRelationshipHistory). Detect that transition BEFORE
        // ensureRoutingState creates the state, and pull their history in the background - the
        // send itself must not wait on a from-genesis fetch.
        let hadNoRelationship = routingStates[contact.address] == nil
            && (conversationAliases[contact.address]?.isEmpty ?? true)

        // Ensure routing state exists, then get our alias (deterministic preferred)
        ensureRoutingState(for: contact.address, privateKey: privateKey)
        let alias = outgoingAlias(for: contact.address)
        // First contact carries their inbox tag so they can find it (NO_HANDSHAKE_MESSAGING.md).
        let inboxTag = await firstContactInboxTag(for: contact.address)

        if hadNoRelationship {
            let recoveryAddress = contact.address
            Task { [weak self] in
                await self?.recoverPreRelationshipHistory(for: recoveryAddress)
            }
        }

        let resolvedPendingTxId = pendingTxId ?? "pending_\(UUID().uuidString)"
        var activePendingMessageId = pendingMessageId
        if pendingTxId == nil {
            let pendingTimestamp = Date()
            let pendingMessage = ChatMessage(
                txId: resolvedPendingTxId,
                senderAddress: wallet.publicAddress,
                receiverAddress: contact.address,
                content: content,
                timestamp: pendingTimestamp,
                blockTime: UInt64(pendingTimestamp.timeIntervalSince1970 * 1000),
                isOutgoing: true,
                messageType: messageType,
                deliveryStatus: .pending
            )
            // not animated here: the chat flies its bubble in (`SendFlight`)
            addMessageToConversation(pendingMessage, contactAddress: contact.address)
            enqueuePendingOutgoing(contactAddress: contact.address, pendingTxId: resolvedPendingTxId, messageType: messageType, timestamp: pendingTimestamp)
            activePendingMessageId = pendingMessage.id
        } else {
            resetPendingMessage(resolvedPendingTxId, contactAddress: contact.address)
        }
        saveMessages()

        let activePendingTxId = resolvedPendingTxId
        // the fee its first try had, kept for every retry of it (the no-funds wait, a scheduled retry, Retry): a speed
        // never drops back to Normal (audit 2026-12-08-2 M2)
        let feeOverride = OutgoingMessageFees.fee(feeOverride, for: activePendingTxId)
        let feeScale = OutgoingMessageFees.scale(feeScale, for: activePendingTxId)
        if activePendingMessageId == nil {
            activePendingMessageId = resolveMessageIdForPending(contactAddress: contact.address, pendingTxId: activePendingTxId)
        }
        if let activePendingMessageId {
            registerOutgoingAttempt(
                messageId: activePendingMessageId,
                pendingTxId: activePendingTxId,
                contactAddress: contact.address,
                messageType: messageType
            )
            markOutgoingAttemptSubmitting(messageId: activePendingMessageId)
        }

        do {
            // Connect to Kaspa node
            let rpcManager = NodePoolService.shared
            let settings = currentSettings

            AppLog.log("%@", "[ChatService] Starting message send to \(contact.address.suffix(10))")

            // Connect via gRPC manager
            if !rpcManager.isConnected {
                AppLog.log("%@", "[ChatService] RPC not connected, connecting...")
                try await rpcManager.connect(network: settings.networkType)
            } else {
                AppLog.log("%@", "[ChatService] RPC already connected")
            }

            try await waitForQuantumSafeHistory(
                with: contact.address, carriesSetup: messageType == .contextual && ContextualMediaFrame.frame(forEnvelope: content) == nil
            )

            // Fetch UTXOs for our address: a node's answer, never an empty REST one read as "Zero balance" (audit
            // 2026-12-08-6 L10)
            let utxos = await ripened(try await nodeAnsweredUtxos([wallet.publicAddress]))
            try refuseIfCannotSeal(as: wallet.publicAddress, pendingTxId: activePendingTxId, contactAddress: contact.address)
            updateWalletBalanceIfNeeded(address: wallet.publicAddress, utxos: utxos)
            let availableUtxos = prepareMessageUtxos(confirmed: utxos)
            guard !availableUtxos.isEmpty else {
                // only what could ever be spent counts: a covenant-bound coin is no balance to wait on (audit
                // 2026-12-07-4 L14)
                if !utxos.isEmpty, utxos.allSatisfy(\.fromRest) { throw KasiaError.networkError(Self.noNodeAnsweredMessage) }
                // mining rewards too young to spend don't pay for a message yet: with only those, it says so instead
                // of waiting for ever (audit 2026-12-08-3 L9)
                if !utxos.isEmpty, !utxos.contains(where: { $0.isPlainSpendable && !$0.isCoinbase }), pendingMessageUtxos.isEmpty {
                    throw noSpendableError(utxos)
                }
                let totalBalanceSompi = try utxos.filter(\.isPlainSpendable).totalAmount()
                if totalBalanceSompi == 0 {
                    AppLog.log("[ChatService] No confirmed UTXOs available - wallet balance is zero for %@",
                          String(activePendingTxId.prefix(12)))
                    throw KasiaError.networkError("Zero balance: add funds to your wallet and try again.")
                }

                AppLog.log("[ChatService] No confirmed spendable UTXOs available for %@",
                      String(activePendingTxId.prefix(12)))
                throw KasiaError.networkError(noSpendableFundsYetMessage())
            }

            AppLog.log("%@", "[ChatService] Found \(availableUtxos.count) available UTXOs for sending")

            // a typed fee, or the speed's fee once priced from this transaction below
            var speedFee = feeOverride
            // a text to someone with a published quantum-safe key, in a chat that has none yet, carries its setup
            // (QUANTUM_SAFE_CHATS.md, section 6); a send that can't pay for it goes the old way
            var setupOffer = quantumSafeSetupOffer(for: contact.address, content: content, messageType: messageType)
            let buildMessageTransaction: ([UTXO]) throws -> KaspaRpcTransaction = { candidateUtxos in
                // every build: compaction and a refused submit wait on the network between two
                try self.refuseIfCannotSeal(as: wallet.publicAddress, pendingTxId: activePendingTxId, contactAddress: contact.address)
                let build = {
                    try KasiaTransactionBuilder.buildContextualMessageTx(
                        from: wallet.publicAddress,
                        to: contact.address,
                        alias: alias,
                        message: content,
                        senderPrivateKey: privateKey,
                        recipientPublicKey: recipientPublicKey,
                        utxos: candidateUtxos,
                        feeOverride: speedFee,
                        inboxTag: inboxTag
                    )
                }
                guard let offer = setupOffer else { return try build() }
                do {
                    return try QuantumSafeSetupOffer.$current.withValue(offer) { try build() }
                } catch {
                    AppLog.log("%@", "[QuantumSafe] the setup didn't fit this send: sent the old way, next text tries again")
                    setupOffer = nil
                    return try build()
                }
            }

            var candidateUtxos = availableUtxos
            // A speed: each transaction built pays its own fee times it (the builder keeps it within the message fee's
            // limits), priced again whenever it's rebuilt (compaction, confirmed-only), and kept for its retries (audit
            // 2026-12-08-3 L1, 2026-12-08-4 L15). Compaction is decided on the plain fee, never the speed's.
            let pricesSpeed = speedFee == nil && feeScale > 1.0001
            var plainFee: UInt64 = 0
            func buildAtSpeed(_ candidates: [UTXO]) throws -> KaspaRpcTransaction {
                guard pricesSpeed else { return try buildMessageTransaction(candidates) }
                speedFee = nil
                let plain = try buildMessageTransaction(candidates)
                let inputs = spentMessageUtxos(from: plain, candidates: candidates).reduce(UInt64(0)) { addSompiSafely($0, $1.amount) }
                let outputs = plain.outputs.reduce(UInt64(0)) { addSompiSafely($0, $1.value) }
                guard inputs > outputs else { return plain }
                plainFee = inputs - outputs
                // local to this try: a retry prices its own transaction again from the kept speed, never this fee (audit
                // 2026-12-08-5 L8)
                speedFee = FeeSpeed.scaled(plainFee, feeScale)
                return try buildMessageTransaction(candidates)
            }
            var transaction = try buildAtSpeed(candidateUtxos)
            var spentUtxos = spentMessageUtxos(from: transaction, candidates: candidateUtxos)
            let initialMessageInputCount = transaction.inputs.count
            var totalInputSompi = spentUtxos.reduce(UInt64(0)) { partial, utxo in
                addSompiSafely(partial, utxo.amount)
            }
            var totalOutputSompi = transaction.outputs.reduce(UInt64(0)) { partial, output in
                addSompiSafely(partial, output.value)
            }
            var effectiveFeeSompi = totalInputSompi > totalOutputSompi
                ? totalInputSompi - totalOutputSompi
                : 0
            let singleInputFeeSompi = KasiaTransactionBuilder.estimateContextualMessageFee(
                payload: transaction.payload,
                inputCount: 1,
                senderScriptPubKey: senderScriptPubKey
            )

            if shouldAttemptMessageUtxoCompaction(
                currentMessageTx: transaction,
                plannedFeeSompi: pricesSpeed ? plainFee : effectiveFeeSompi,
                singleInputFeeSompi: singleInputFeeSompi,
                availableUtxos: candidateUtxos
            ) {
                let compactionTarget = messageCompactionTargetOutputSompi(
                    alias: alias,
                    content: content,
                    recipientPublicKey: recipientPublicKey,
                    senderScriptPubKey: senderScriptPubKey
                )
                var didSubmitCompaction = false
                do {
                    let compactionResult = try await autoCompactMessageUtxos(
                        rpcManager: rpcManager,
                        walletAddress: wallet.publicAddress,
                        privateKey: privateKey,
                        senderScriptPubKey: senderScriptPubKey,
                        availableUtxos: candidateUtxos,
                        minOutputAmount: compactionTarget
                    )
                    didSubmitCompaction = true
                    AppLog.log("%@", "[ChatService] Auto-compaction submitted: \(compactionResult.txId) via \(compactionResult.endpoint)")

                    candidateUtxos = prepareMessageUtxos(confirmed: utxos)
                    transaction = try buildAtSpeed(candidateUtxos)
                    spentUtxos = spentMessageUtxos(from: transaction, candidates: candidateUtxos)
                    totalInputSompi = spentUtxos.reduce(UInt64(0)) { partial, utxo in
                        addSompiSafely(partial, utxo.amount)
                    }
                    totalOutputSompi = transaction.outputs.reduce(UInt64(0)) { partial, output in
                        addSompiSafely(partial, output.value)
                    }
                    effectiveFeeSompi = totalInputSompi > totalOutputSompi
                        ? totalInputSompi - totalOutputSompi
                        : 0
                    AppLog.log("[ChatService] Auto-compaction refreshed message inputs for %@: %d -> %d",
                          String(activePendingTxId.prefix(12)),
                          initialMessageInputCount,
                          transaction.inputs.count)
                } catch {
                    if didSubmitCompaction {
                        throw error
                    }
                    AppLog.log("[ChatService] Auto-compaction skipped for %@: %@",
                          String(activePendingTxId.prefix(12)),
                          error.localizedDescription)
                }
            }

            let usesUnconfirmedInputs = spentUtxos.contains { $0.blockDaaScore == 0 }
            let extraFeeSompi = effectiveFeeSompi > singleInputFeeSompi
                ? effectiveFeeSompi - singleInputFeeSompi
                : 0
            AppLog.log("[ChatService] Message tx plan %@: inputs=%d fee=%llu singleInputFee=%llu extra=%llu allowOrphan=%@",
                  String(activePendingTxId.prefix(12)),
                  transaction.inputs.count,
                  effectiveFeeSompi,
                  singleInputFeeSompi,
                  extraFeeSompi,
                  usesUnconfirmedInputs ? "true" : "false")

            let txId: String
            let endpoint: String
            do {
                let submitted = try await rpcManager.submitTransaction(transaction, allowOrphan: usesUnconfirmedInputs)
                txId = submitted.txId
                endpoint = submitted.endpoint
            } catch {
                // It may have landed: no fallback send on other coins, which could post it twice.
                if error is SendOutcomeUnknownError { throw error }
                let signatureRejected = isSignatureRejection(error)
                if signatureRejected {
                    logSignatureRejection(pendingTxId: activePendingTxId, inputs: spentUtxos, senderScriptPubKey: senderScriptPubKey)
                    // a chained coin whose recorded amount or script is wrong would fail every retry
                    // until it expires: drop the pending coins this attempt used
                    consumePendingUtxos(spentUtxos.filter { $0.blockDaaScore == 0 })
                }
                let shouldFallbackToConfirmed = usesUnconfirmedInputs &&
                    (shouldRetrySendError(error) || shouldRetryNoSpendableFundsError(error) || signatureRejected)
                guard shouldFallbackToConfirmed else { throw error }

                let confirmedOnlyUtxos = candidateUtxos.filter { $0.blockDaaScore > 0 }
                guard !confirmedOnlyUtxos.isEmpty else { throw error }

                AppLog.log("[ChatService] Message submit fallback to confirmed-only inputs for %@",
                      String(activePendingTxId.prefix(12)))

                let confirmedOnlyTransaction = try buildAtSpeed(confirmedOnlyUtxos)
                let confirmedOnlyInputs = confirmedOnlyTransaction.inputs.count
                if confirmedOnlyInputs > 2 {
                    AppLog.log("[ChatService] Skipping expensive confirmed-only fallback for %@ (inputs=%d)",
                          String(activePendingTxId.prefix(12)),
                          confirmedOnlyInputs)
                    throw error
                }

                transaction = confirmedOnlyTransaction
                spentUtxos = spentMessageUtxos(from: transaction, candidates: confirmedOnlyUtxos)

                let submitted = try await rpcManager.submitTransaction(transaction, allowOrphan: false)
                txId = submitted.txId
                endpoint = submitted.endpoint
            }

            AppLog.log("%@", "[ChatService] Transaction submitted: \(txId.prefix(12))… via \(endpoint)")
            // the setup that went out, if this text carried one: its chat key seals everything after it
            if let setupOffer, let chatKey = setupOffer.chatKey(sentIn: transaction.payload) {
                QuantumSafeChatKeyStore.shared.add(chatKey)
                // followed until it's on chain: one that never lands takes its key with it (audit 2026-12-19)
                QuantumSafeSetupWatch.sent(convId: chatKey.convId, txId: txId,
                                           inputs: transaction.inputs.map { "\($0.previousOutpoint.transactionId):\($0.previousOutpoint.index)" },
                                           account: wallet.publicAddress)
                AppLog.log("%@", "[QuantumSafe] chat with \(contact.address.suffix(10)) is quantum-safe from here on")
            }
            OutgoingMessageFees.forget(activePendingTxId)
            // what follows is this account's bookkeeping: after a switch it would land in the other one (audit 2026-12-08-3 L8)
            let stillThisAccount = isActiveWallet(wallet.publicAddress)
            // The one tagged first message is out - nothing after it to this address is tagged.
            if inboxTag != nil, stillThisAccount {
                updateChatRequests { $0.inboxTagged.insert(contact.address.lowercased()) }
            }

            reserveMessageOutpoints(spentUtxos)
            consumePendingUtxos(spentUtxos)
            addPendingOutputs(from: transaction, txId: txId, senderScriptPubKey: senderScriptPubKey)
            clearNoInputRetryState(for: activePendingTxId)

            // Update the pending message with the real transaction ID
            if let activePendingMessageId {
                _ = updatePendingMessageById(
                    activePendingMessageId,
                    newTxId: txId,
                    contactAddress: contact.address
                )
            } else {
                _ = updatePendingMessage(activePendingTxId, withRealTxId: txId, contactAddress: contact.address)
            }
            markOutgoingAttemptSubmitted(
                messageId: activePendingMessageId,
                pendingTxId: activePendingTxId,
                contactAddress: contact.address,
                messageType: messageType,
                txId: txId
            )

            // Store our alias for future messages
            if stillThisAccount {
                addOurAlias(alias, for: contact.address, blockTime: nil)
                saveOurAliases()
            }
            if stillThisAccount, conversationIds[contact.address] == nil, let pendingConvId = conversationIds["pending_\(contact.address)"] {
                conversationIds[contact.address] = pendingConvId
                conversationIds.removeValue(forKey: "pending_\(contact.address)")
                saveConversationIds()
            }

            saveMessages()

        } catch {
            releaseMessageOutpoints()
            if let acceptedTxId = acceptedTransactionId(from: error) {
                AppLog.log("[ChatService] Message already accepted by consensus for %@ -> promoting pending to %@",
                      String(activePendingTxId.prefix(12)),
                      String(acceptedTxId.prefix(12)))
                OutgoingMessageFees.forget(activePendingTxId)
                if let activePendingMessageId {
                    _ = updatePendingMessageById(
                        activePendingMessageId,
                        newTxId: acceptedTxId,
                        contactAddress: contact.address
                    )
                } else {
                    _ = updatePendingMessage(activePendingTxId, withRealTxId: acceptedTxId, contactAddress: contact.address)
                }
                markOutgoingAttemptSubmitted(
                    messageId: activePendingMessageId,
                    pendingTxId: activePendingTxId,
                    contactAddress: contact.address,
                    messageType: messageType,
                    txId: acceptedTxId
                )
                clearNoInputRetryState(for: activePendingTxId)
                saveMessages()
                return
            }
            if let unknown = error as? SendOutcomeUnknownError {
                // It may have landed: never Retry (that could post it twice). The row takes the
                // transaction's own id and shows Not confirmed until its delivered copy arrives.
                markSendUnconfirmed(
                    contactAddress: contact.address,
                    pendingTxId: activePendingTxId,
                    pendingMessageId: activePendingMessageId,
                    messageType: messageType,
                    txId: unknown.txId
                )
                saveMessages()
                throw unknown
            }
            if shouldRetryNoSpendableFundsError(error),
               spendableFundsRetryAttempt < spendableFundsRetryAttempts {
                let retryNumber = spendableFundsRetryAttempt + 1
                let retryDelay = spendableFundsRetryDelay(for: retryNumber)
                if let jitterRatio = retryDelay.jitterRatio {
                    AppLog.log(
                        "[ChatService] Retrying send (no spendable funds) for %@ (%d/%d) in %.0fms (+%.0f%% jitter)",
                        String(activePendingTxId.prefix(12)),
                        retryNumber,
                        spendableFundsRetryAttempts,
                        retryDelay.seconds * 1000,
                        jitterRatio * 100
                    )
                } else {
                    AppLog.log(
                        "[ChatService] Retrying send (no spendable funds) for %@ (%d/%d) in %.0fms",
                        String(activePendingTxId.prefix(12)),
                        retryNumber,
                        spendableFundsRetryAttempts,
                        retryDelay.seconds * 1000
                    )
                }
                try await Task.sleep(nanoseconds: UInt64(retryDelay.seconds * 1_000_000_000))
                try await sendMessageInternal(
                    to: contact,
                    content: content,
                    messageType: messageType,
                    pendingTxId: activePendingTxId,
                    pendingMessageId: activePendingMessageId,
                    spendableFundsRetryAttempt: retryNumber,
                    ownerAddress: ownerAddress ?? wallet.publicAddress,
                    failInsteadOfDeferring: failInsteadOfDeferring
                )
                return
            }
            // waiting for coins, at most as long as a payment waits (12 tries): then it fails, with Retry (audit
            // 2026-12-08-3 L9)
            if shouldRetryNoSpendableFundsError(error), !failInsteadOfDeferring, (noInputRetryCounts[activePendingTxId] ?? 0) < 12 {
                let delay = nextNoInputRetryDelay(for: activePendingTxId)
                AppLog.log(
                    "[ChatService] Deferred retry (no confirmed inputs) for %@ in %.0fs",
                    String(activePendingTxId.prefix(12)),
                    delay
                )
                scheduleOutgoingRetry(
                    contact: contact,
                    pendingTxId: activePendingTxId,
                    pendingMessageId: activePendingMessageId,
                    messageType: messageType,
                    delaySeconds: delay
                )
                return
            }
            if shouldRetrySendError(error), !failInsteadOfDeferring {
                AppLog.log("[ChatService] Message send retry scheduled for %@: %@",
                      String(activePendingTxId.prefix(12)), error.localizedDescription)
                scheduleOutgoingRetry(
                    contact: contact,
                    pendingTxId: activePendingTxId,
                    pendingMessageId: activePendingMessageId,
                    messageType: messageType,
                    delaySeconds: 4
                )
                return
            }
            markOutgoingAttemptFailed(
                messageId: activePendingMessageId,
                pendingTxId: activePendingTxId
            )
            markPendingMessageFailed(activePendingTxId, contactAddress: contact.address)
            saveMessages()
            throw error
        }
    }

    func resolveMessageIdForPending(contactAddress: String, pendingTxId: String) -> UUID? {
        guard let convIndex = conversations.firstIndex(where: { $0.contact.address == contactAddress }) else {
            return nil
        }
        return conversations[convIndex].messages.first(where: { $0.txId == pendingTxId })?.id
    }

    func resolveMessageIdForTx(contactAddress: String, txId: String) -> UUID? {
        guard let convIndex = conversations.firstIndex(where: { $0.contact.address == contactAddress }) else {
            return nil
        }
        return conversations[convIndex].messages.first(where: { $0.txId == txId })?.id
    }

    func pruneOutgoingAttempts(now: Date = Date()) {
        let staleIds = outgoingAttemptsByMessageId.compactMap { messageId, attempt -> UUID? in
            if now.timeIntervalSince(attempt.updatedAt) > outgoingAttemptTTL {
                return messageId
            }
            return nil
        }

        for staleId in staleIds {
            guard let attempt = outgoingAttemptsByMessageId.removeValue(forKey: staleId) else { continue }
            outgoingAttemptByPendingTxId.removeValue(forKey: attempt.pendingTxId)
            if let txId = attempt.txId {
                outgoingAttemptByRealTxId.removeValue(forKey: txId)
            }
        }
    }

    func registerOutgoingAttempt(
        messageId: UUID,
        pendingTxId: String,
        contactAddress: String,
        messageType: ChatMessage.MessageType
    ) {
        pruneOutgoingAttempts()
        if let existing = outgoingAttemptsByMessageId[messageId] {
            outgoingAttemptByPendingTxId.removeValue(forKey: existing.pendingTxId)
            if let txId = existing.txId {
                outgoingAttemptByRealTxId.removeValue(forKey: txId)
            }
        }
        let now = Date()
        let attempt = OutgoingTxAttempt(
            messageId: messageId,
            pendingTxId: pendingTxId,
            contactAddress: contactAddress,
            messageType: messageType,
            txId: nil,
            phase: .queued,
            updatedAt: now
        )
        outgoingAttemptsByMessageId[messageId] = attempt
        outgoingAttemptByPendingTxId[pendingTxId] = messageId
    }

    func markOutgoingAttemptSubmitting(messageId: UUID?) {
        guard let messageId else { return }
        pruneOutgoingAttempts()
        guard var attempt = outgoingAttemptsByMessageId[messageId] else { return }
        attempt.phase = .submitting
        attempt.updatedAt = Date()
        outgoingAttemptsByMessageId[messageId] = attempt
    }

    func markOutgoingAttemptSubmitted(
        messageId: UUID?,
        pendingTxId: String,
        contactAddress: String,
        messageType: ChatMessage.MessageType,
        txId: String
    ) {
        pruneOutgoingAttempts()
        let resolvedMessageId = messageId
            ?? outgoingAttemptByPendingTxId[pendingTxId]
            ?? resolveMessageIdForTx(contactAddress: contactAddress, txId: txId)
            ?? resolveMessageIdForPending(contactAddress: contactAddress, pendingTxId: pendingTxId)

        guard let resolvedMessageId else { return }

        if let existing = outgoingAttemptsByMessageId[resolvedMessageId] {
            outgoingAttemptByPendingTxId.removeValue(forKey: existing.pendingTxId)
            if let existingTxId = existing.txId {
                outgoingAttemptByRealTxId.removeValue(forKey: existingTxId)
            }
        }

        let attempt = OutgoingTxAttempt(
            messageId: resolvedMessageId,
            pendingTxId: pendingTxId,
            contactAddress: contactAddress,
            messageType: messageType,
            txId: txId,
            phase: .submitted,
            updatedAt: Date()
        )
        outgoingAttemptsByMessageId[resolvedMessageId] = attempt
        outgoingAttemptByRealTxId[txId] = resolvedMessageId
    }

    func markOutgoingAttemptFailed(messageId: UUID?, pendingTxId: String?) {
        pruneOutgoingAttempts()

        if let messageId,
           let existing = outgoingAttemptsByMessageId.removeValue(forKey: messageId) {
            outgoingAttemptByPendingTxId.removeValue(forKey: existing.pendingTxId)
            if let existingTxId = existing.txId {
                outgoingAttemptByRealTxId.removeValue(forKey: existingTxId)
            }
            return
        }

        if let pendingTxId,
           let mappedMessageId = outgoingAttemptByPendingTxId.removeValue(forKey: pendingTxId),
           let existing = outgoingAttemptsByMessageId.removeValue(forKey: mappedMessageId),
           let existingTxId = existing.txId {
            outgoingAttemptByRealTxId.removeValue(forKey: existingTxId)
        }
    }

    func hasInFlightOutgoingAttemptWithoutTxId(for contactAddress: String) -> Bool {
        pruneOutgoingAttempts()
        return outgoingAttemptsByMessageId.values.contains {
            $0.contactAddress == contactAddress &&
            $0.txId == nil &&
            ($0.phase == .queued || $0.phase == .submitting)
        }
    }

    func isKnownOutgoingAttemptTxId(_ txId: String) -> Bool {
        pruneOutgoingAttempts()
        return outgoingAttemptByRealTxId[txId] != nil
    }

    func shouldDeferClassification(
        txId: String,
        txAddedAddresses: Set<String>,
        contactAddresses: Set<String>
    ) -> Bool {
        if isKnownOutgoingAttemptTxId(txId) {
            return false
        }

        let touchedContacts = txAddedAddresses.intersection(contactAddresses)
        guard !touchedContacts.isEmpty else { return false }

        for contact in touchedContacts {
            if hasInFlightOutgoingAttemptWithoutTxId(for: contact) {
                return true
            }
        }
        return false
    }

    func promoteKnownOutgoingAttempt(contactAddress: String, newTxId: String) -> Bool {
        pruneOutgoingAttempts()

        if let attemptId = outgoingAttemptByRealTxId[newTxId],
           let existing = outgoingAttemptsByMessageId[attemptId],
           existing.contactAddress == contactAddress {
            return true
        }

        let candidate = outgoingAttemptsByMessageId.values
            .filter {
                $0.contactAddress == contactAddress &&
                $0.txId == nil &&
                ($0.phase == .queued || $0.phase == .submitting)
            }
            .sorted { $0.updatedAt < $1.updatedAt }
            .first

        if let candidate,
           updatePendingMessageById(candidate.messageId, newTxId: newTxId, contactAddress: contactAddress) {
            markOutgoingAttemptSubmitted(
                messageId: candidate.messageId,
                pendingTxId: candidate.pendingTxId,
                contactAddress: contactAddress,
                messageType: candidate.messageType,
                txId: newTxId
            )
            saveMessages()
            return true
        }

        if updatePendingFromQueue(contactAddress: contactAddress, newTxId: newTxId, messageType: .payment) ||
            updateOldestPendingOutgoingMessage(contactAddress: contactAddress, newTxId: newTxId, messageType: .payment) {
            return true
        }

        return false
    }

    func outpointKey(_ outpoint: UTXO.Outpoint) -> String {
        "\(outpoint.transactionId):\(outpoint.index)"
    }

    func spentMessageUtxos(from transaction: KaspaRpcTransaction, candidates: [UTXO]) -> [UTXO] {
        let spentKeys = Set(transaction.inputs.map { outpointKey($0.previousOutpoint) })
        return candidates.filter { spentKeys.contains(outpointKey($0.outpoint)) }
    }

    func prepareMessageUtxos(confirmed: [UTXO]) -> [UTXO] {
        let now = Date()
        pruneMessageUtxoCaches(confirmed: confirmed, now: now)
        let confirmedSpendable = confirmed
            .filter { $0.blockDaaScore > 0 && !$0.isCoinbase && $0.isPlainSpendable }
        // A pending coin is only ever signed by the chatting key, so only coins locked to the
        // chatting address may be offered. The cache is shared and outlives an account switch;
        // a coin locked to another address, signed with this key, is rejected by the network
        // ("false stack entry at end of script execution"). The script was written by
        // `addPendingOutputs` from `KaspaAddress.scriptPublicKey(from:)`, so it compares exactly.
        let chattingScript = WalletManager.shared.currentWallet.flatMap { KaspaAddress.scriptPublicKey(from: $0.publicAddress) }
        let pendingSpendable = pendingMessageUtxos.values
            .map(\.utxo)
            .filter { !$0.isCoinbase && (chattingScript == nil || $0.scriptPublicKey == chattingScript) }

        var merged: [UTXO] = []
        var seenOutpoints = Set<String>()
        for utxo in pendingSpendable + confirmedSpendable {
            let key = outpointKey(utxo.outpoint)
            guard reservedMessageOutpoints[key] == nil else { continue }
            guard seenOutpoints.insert(key).inserted else { continue }
            merged.append(utxo)
        }
        return merged
    }

    func pruneMessageUtxoCaches(confirmed: [UTXO], now: Date) {
        reservedMessageOutpoints = reservedMessageOutpoints.filter { $0.value > now }
        let confirmedKeys = Set(confirmed.map { outpointKey($0.outpoint) })
        pendingMessageUtxos = pendingMessageUtxos.filter { key, entry in
            entry.expiresAt > now && !confirmedKeys.contains(key)
        }
    }

    func reserveMessageOutpoints(_ utxos: [UTXO]) {
        let expiration = Date().addingTimeInterval(reservedOutpointTTL)
        for utxo in utxos {
            reservedMessageOutpoints[outpointKey(utxo.outpoint)] = expiration
        }
    }

    /// Called by `NodePoolService` for every transaction it sends (or may have sent): its inputs
    /// stay out of every coin pick (`unreservedUtxos`, `prepareMessageUtxos`) until they expire.
    /// `owner`: the account the send belongs to, captured before its submit (an answer can come after a switch).
    func reserveSpentOutpoints(_ outpoints: [UTXO.Outpoint], owner: String? = nil) {
        SlowSends.shared.noteSpent(outpoints)
        let expiration = Date().addingTimeInterval(reservedOutpointTTL)
        for outpoint in outpoints {
            let key = outpointKey(outpoint)
            if let until = reservedMessageOutpoints[key], until > expiration { continue }
            reservedMessageOutpoints[key] = expiration
            pendingMessageUtxos.removeValue(forKey: key)
        }
        saveSpentOutpoints(outpoints.map(outpointKey), until: expiration, owner: owner)
    }

    /// A waiting send said not to have gone through: its coins go back into the pick at once, where the unknown-outcome mark puts them
    /// first, so a send made again spends the same coins and both can't land (audit 2026-12-17-2 H1).
    func releaseSpentOutpoints(_ outpoints: [UTXO.Outpoint], owner: String) {
        let keys = Set(outpoints.map(outpointKey))
        for key in keys { reservedMessageOutpoints.removeValue(forKey: key) }
        let name = Self.spentOutpointsKey(wallet: owner)
        if var saved = UserDefaults.standard.dictionary(forKey: name) as? [String: Double] {
            for key in keys { saved.removeValue(forKey: key) }
            UserDefaults.standard.set(saved, forKey: name)
        }
        invalidateUtxoCache()
    }

    /// Coins of sends that went out, kept with the account for as long as they're held back: reopened on a busy network, K offered a coin one
    /// of its own waiting sends had already spent, and the network refused what was built on it (2026-12-17). Never a send whose outcome is
    /// unknown: that one's coins have to lead the next pick.
    nonisolated static func spentOutpointsKey(wallet: String) -> String { "kachat_spent_outpoints_v1_\(wallet.lowercased())" }
    private func saveSpentOutpoints(_ keys: [String], until: Date, owner: String? = nil) {
        guard let wallet = owner ?? WalletManager.shared.currentWallet?.publicAddress, !keys.isEmpty else { return }
        let name = Self.spentOutpointsKey(wallet: wallet)
        let now = Date().timeIntervalSince1970
        var saved = (UserDefaults.standard.dictionary(forKey: name) as? [String: Double] ?? [:]).filter { $0.value > now }
        for key in keys { saved[key] = until.timeIntervalSince1970 }
        if saved.count > 300 { saved = Dictionary(saved.sorted { $0.value > $1.value }.prefix(300).map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first }) }
        UserDefaults.standard.set(saved, forKey: name)
    }
    func loadSpentOutpoints(for wallet: String) {
        let now = Date()
        for (key, until) in UserDefaults.standard.dictionary(forKey: Self.spentOutpointsKey(wallet: wallet)) as? [String: Double] ?? [:] {
            let date = Date(timeIntervalSince1970: until)
            if date > now, unknownOutcomeOutpoints[key] == nil, (reservedMessageOutpoints[key] ?? .distantPast) < date { reservedMessageOutpoints[key] = date }
        }
    }

    /// Holds back coins by outpoint key ("txid:index"), as `reserveSpentOutpoints` does: a
    /// scheduled KaPost the indexer sent keeps its coins out of every pick until they confirm.
    func reserveOutpointKeys(_ keys: [String]) {
        let expiration = Date().addingTimeInterval(reservedOutpointTTL)
        for key in keys {
            reservedMessageOutpoints[key] = expiration
            pendingMessageUtxos.removeValue(forKey: key)
        }
        invalidateUtxoCache()
    }

    /// Called by `NodePoolService` just BEFORE a submit: the transaction's coins leave every pick
    /// while its submit runs, so a send running beside it (a name action, a payment) can't build
    /// on the same coins. Returns what each key held before, for `releaseSubmitHold`; a coin
    /// already held for longer is left as it is.
    func holdOutpointsForSubmit(_ outpoints: [UTXO.Outpoint]) -> [(key: String, previous: Date?)] {
        // a waiting payment whose change this spends can't have its fee raised any more, from the moment it goes (audit 2026-12-17-2)
        SlowSends.shared.noteSpent(outpoints)
        let expiration = Date().addingTimeInterval(reservedOutpointTTL)
        var held: [(key: String, previous: Date?)] = []
        var seen = Set<String>()
        for outpoint in outpoints {
            let key = outpointKey(outpoint)
            guard seen.insert(key).inserted else { continue }
            let previous = reservedMessageOutpoints[key]
            if let previous, previous >= expiration { continue }
            held.append((key: key, previous: previous))
            reservedMessageOutpoints[key] = expiration
        }
        return held
    }

    /// Holds coins by "txid:index" (a Trestly swap's inputs, which aren't `UTXO`s here) for as
    /// long as a send's own, so the next send can't pick them.
    func reserveOutpoints(_ keys: [String]) {
        let expiration = Date().addingTimeInterval(reservedOutpointTTL)
        for key in keys {
            if let until = reservedMessageOutpoints[key], until > expiration { continue }
            reservedMessageOutpoints[key] = expiration
        }
    }

    /// Every "txid:index" a send from this app is holding right now (kUSDT's coins aren't `UTXO`s,
    /// so they're filtered by key: `TokenWallet.apply`, `KusdtTransfer.prepare`).
    func heldOutpointKeys() -> Set<String> {
        let now = Date()
        return Set(reservedMessageOutpoints.filter { $0.value > now }.keys)
    }

    /// How long a "Not confirmed" send's coins lead every pick: a day, saved per account, so a relaunch or a mark ten
    /// minutes old can't let a resend take other coins while the first send may still land (audit 2026-12-10-6 MO5).
    /// A mark only orders a pick (it never holds a coin back), so a coin already spent just never shows up again.
    static let unknownOutcomeMarkLifetime: TimeInterval = 86_400
    /// At most this many marks are kept, the newest.
    static let unknownOutcomeMarkCap = 200

    /// Where an account's unknown-outcome marks are saved ("txid:index" -> when marked, seconds since 1970).
    nonisolated static func unknownOutcomeKey(wallet: String) -> String {
        "kachat_unknown_outcome_coins_\(wallet.lowercased())"
    }

    /// A submit whose answer was lost: its coins are remembered for a day, on disk with the account (MO5). `owner`: the
    /// account that sent it, captured before its awaits; another account now, only that account's saved marks get them
    /// (audit 2026-12-21 L-Sends).
    func markUnknownOutcome(_ outpoints: [UTXO.Outpoint], owner: String? = nil) {
        if let owner, owner.lowercased() != WalletManager.shared.currentWallet?.publicAddress.lowercased() {
            let defaultsKey = Self.unknownOutcomeKey(wallet: owner)
            var saved = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Double] ?? [:]
            let now = Date().timeIntervalSince1970
            for outpoint in outpoints { saved[outpointKey(outpoint)] = now }
            saved = saved.filter { now - $0.value < Self.unknownOutcomeMarkLifetime }
            if saved.count > Self.unknownOutcomeMarkCap {
                saved = Dictionary(saved.sorted { $0.value > $1.value }.prefix(Self.unknownOutcomeMarkCap).map { ($0.key, $0.value) },
                                   uniquingKeysWith: { a, _ in a })
            }
            UserDefaults.standard.set(saved, forKey: defaultsKey)
            return
        }
        let expiration = Date().addingTimeInterval(Self.unknownOutcomeMarkLifetime)
        for outpoint in outpoints { unknownOutcomeOutpoints[outpointKey(outpoint)] = expiration }
        // the hot wallet's selectors read them off the main actor (KasiaTransactionBuilder, M1)
        KasiaTransactionBuilder.UnknownOutcomeCoins.mark(outpoints.map { outpointKey($0) }, until: expiration)
        saveUnknownOutcomeMarks()
    }

    /// Writes the live marks under the signed-in account, the newest `unknownOutcomeMarkCap` (MO5).
    private func saveUnknownOutcomeMarks() {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress else { return }
        let now = Date()
        let live = unknownOutcomeOutpoints.filter { $0.value > now }
            .sorted { $0.value > $1.value }
            .prefix(Self.unknownOutcomeMarkCap)
        // saved as when each was marked
        var saved: [String: Double] = [:]
        for (key, until) in live {
            saved[key] = until.addingTimeInterval(-Self.unknownOutcomeMarkLifetime).timeIntervalSince1970
        }
        let defaultsKey = Self.unknownOutcomeKey(wallet: wallet)
        if saved.isEmpty {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
        } else {
            UserDefaults.standard.set(saved, forKey: defaultsKey)
        }
    }

    /// Loads `wallet`'s saved unknown-outcome marks, in place of whatever the last account left in memory: called when
    /// an account is loaded or signed in (MO5). Marks older than a day are dropped.
    func loadUnknownOutcomeMarks(for wallet: String) {
        let saved = UserDefaults.standard.dictionary(forKey: Self.unknownOutcomeKey(wallet: wallet)) as? [String: Double] ?? [:]
        let now = Date()
        var marks: [String: Date] = [:]
        for (key, markedAt) in saved {
            let until = Date(timeIntervalSince1970: markedAt).addingTimeInterval(Self.unknownOutcomeMarkLifetime)
            if until > now { marks[key] = until }
        }
        unknownOutcomeOutpoints = marks
        KasiaTransactionBuilder.UnknownOutcomeCoins.replaceAll(with: marks)
        if marks.count != saved.count { saveUnknownOutcomeMarks() }
    }

    /// The coin an automatic pick should lead with after a "Not confirmed" send (KaPay's rule): one
    /// of that send's coins, the largest, so the new send and the unconfirmed one conflict and at
    /// most one lands. Nil when no such coin is among `spendable`.
    func conflictingOutpoint(in spendable: [UTXO]) -> String? {
        let now = Date()
        unknownOutcomeOutpoints = unknownOutcomeOutpoints.filter { $0.value > now }
        guard !unknownOutcomeOutpoints.isEmpty else { return nil }
        return spendable
            .filter { unknownOutcomeOutpoints[outpointKey($0.outpoint)] != nil }
            .max { $0.amount < $1.amount }
            .map { outpointKey($0.outpoint) }
    }

    /// Every "txid:index" a "Not confirmed" send spent and that may still land.
    func unknownOutcomeKeys() -> Set<String> {
        let now = Date()
        return Set(unknownOutcomeOutpoints.filter { $0.value > now }.keys)
    }

    /// A submit that failed, or whose outcome is unknown: its coins go back to what they were, so
    /// a resend picks the same ones and at most one of the two can land.
    func releaseSubmitHold(_ held: [(key: String, previous: Date?)]) {
        for entry in held {
            if let previous = entry.previous {
                reservedMessageOutpoints[entry.key] = previous
            } else {
                reservedMessageOutpoints.removeValue(forKey: entry.key)
            }
        }
    }

    func consumePendingUtxos(_ utxos: [UTXO]) {
        for utxo in utxos {
            pendingMessageUtxos.removeValue(forKey: outpointKey(utxo.outpoint))
        }
    }

    /// A payment's fee is being raised (`SlowSends`): what the try it replaces left over is taken off the offer before the replacement goes
    /// out, so nothing sent meanwhile builds on change that may never exist (audit 2026-12-17-2 M3). Returns what was offered.
    func withdrawOfferedChange(of txId: String) -> [String: (utxo: UTXO, expiresAt: Date)] {
        let prefix = txId.lowercased() + ":"
        let taken = pendingMessageUtxos.filter { $0.key.lowercased().hasPrefix(prefix) }
        taken.keys.forEach { pendingMessageUtxos.removeValue(forKey: $0) }
        if !taken.isEmpty { invalidateUtxoCache() }
        return taken
    }
    /// The raise was refused: the first try still stands, and so does its change.
    func restoreOfferedChange(_ taken: [String: (utxo: UTXO, expiresAt: Date)]) {
        guard !taken.isEmpty else { return }
        let now = Date()
        for (key, entry) in taken where entry.expiresAt > now { pendingMessageUtxos[key] = entry }
        invalidateUtxoCache()
    }
    /// Another try than these landed: none of their change will ever exist.
    func dropOfferedChange(of txIds: [String]) {
        var dropped = false
        for txId in txIds where !withdrawOfferedChange(of: txId).isEmpty { dropped = true }
        if dropped { invalidateUtxoCache() }
    }

    /// A payment's fee was raised and a node took the new one (`SlowSends`): the first one never lands, so what it left over follows the new
    /// one. `hadOffered`: the first try's change was on offer (`withdrawOfferedChange`).
    func sendReplaced(old: String, new: String, transaction: KaspaRpcTransaction, hadOffered: Bool) {
        if hadOffered, let own = WalletManager.shared.currentWallet?.publicAddress, let script = KaspaAddress.scriptPublicKey(from: own) {
            addPendingOutputs(from: transaction, txId: new, senderScriptPubKey: script)
        }
        invalidateUtxoCache()
    }

    /// The message about a chat's payment goes with the try that counts: its id, its amount where the fee came out of that, and the notice the
    /// other person gets. Nothing about the other try stays, here or in the store.
    func movePaymentRow(from old: String, to new: String, chat: SlowSends.Chat, was: UInt64, sompi: UInt64, owner: String) {
        guard old != new else { return }
        // the try that lost: its notice, read back or still on its way, never files a bubble again (audit 2026-12-20 M1)
        noteLostPaymentTry(old, wallet: owner)
        forgetLostPaymentTry(new, wallet: owner)
        if let postId = chat.tipPostId { KaPostTipLedger.shared.record(txId: new, postId: postId) }
        if let index = conversations.firstIndex(where: { $0.messages.contains { $0.txId.lowercased() == old } }),
           let row = conversations[index].messages.first(where: { $0.txId.lowercased() == old }) {
            var content = row.content
            if was != sompi, let range = content.range(of: formatKasAmount(was)) { content.replaceSubrange(range, with: formatKasAmount(sompi)) }
            // in one go: an open chat redraws for a new id, not for a new text
            updateConversation(at: index) { conversation in
                conversation.messages.removeAll { $0.txId == new }
                guard let at = conversation.messages.firstIndex(where: { $0.id == row.id }) else { return }
                conversation.messages[at] = ChatMessage(
                    id: row.id, txId: new, senderAddress: row.senderAddress, receiverAddress: row.receiverAddress, content: content,
                    timestamp: row.timestamp, blockTime: row.blockTime, acceptingBlock: "mempool", isOutgoing: row.isOutgoing,
                    messageType: row.messageType, deliveryStatus: .sent)
            }
            messageStore.deleteMessage(txId: row.txId)
            saveMessages()
        }
        dropUnsentNotice(old)
        if chat.tells, let contact = ContactsManager.shared.getContact(byAddress: chat.contact) {
            sendSpendingPaymentNotice(to: contact, txId: new, amountSompi: sompi, memo: chat.memo, owner: owner, replaces: old)
        }
    }

    func addPendingOutputs(from transaction: KaspaRpcTransaction, txId: String, senderScriptPubKey: Data) {
        let expiration = Date().addingTimeInterval(pendingMessageUtxoTTL)
        for (index, output) in transaction.outputs.enumerated() {
            guard output.scriptPublicKey.script == senderScriptPubKey else { continue }
            let utxo = UTXO(
                address: "",
                outpoint: UTXO.Outpoint(transactionId: txId, index: UInt32(index)),
                amount: output.value,
                scriptPublicKey: senderScriptPubKey,
                blockDaaScore: 0,
                isCoinbase: false
            )
            pendingMessageUtxos[outpointKey(utxo.outpoint)] = (utxo, expiration)
        }
    }

    func releaseMessageOutpoints() {
        let now = Date()
        reservedMessageOutpoints = reservedMessageOutpoints.filter { $0.value > now }
        pendingMessageUtxos = pendingMessageUtxos.filter { $0.value.expiresAt > now }
    }

    /// The node refused an input's signature (kaspad "failed to verify the signature script").
    func isSignatureRejection(_ error: Error) -> Bool {
        error.localizedDescription.lowercased().contains("signature script")
    }

    /// Every input of a rejected message, so a signature failure names its coin: amount, whether
    /// it was pending (a chained change output) or confirmed, and whether its script is the
    /// sender's own.
    func logSignatureRejection(pendingTxId: String, inputs: [UTXO], senderScriptPubKey: Data) {
        AppLog.log("[ChatService] Signature rejected for %@ - %d input(s):", String(pendingTxId.prefix(12)), inputs.count)
        for (index, utxo) in inputs.enumerated() {
            AppLog.log("[ChatService]   input %d %@:%d amount=%llu %@ script=%@ coinbase=%@",
                       index, String(utxo.outpoint.transactionId.prefix(16)), Int(utxo.outpoint.index), utxo.amount,
                       utxo.blockDaaScore == 0 ? "PENDING" : "confirmed",
                       utxo.scriptPublicKey == senderScriptPubKey ? "sender" : "OTHER(\(utxo.scriptPublicKey.count)B)",
                       utxo.isCoinbase ? "yes" : "no")
        }
    }

    func shouldRetrySendError(_ error: Error) -> Bool {
        let message = error.localizedDescription.lowercased()
        return message.contains("orphan") || message.contains("already spent")
    }

    func shouldRetryNoSpendableFundsError(_ error: Error) -> Bool {
        isNoConfirmedInputsError(error)
    }

    func spendableFundsRetryDelay(for retryNumber: Int) -> (seconds: TimeInterval, jitterRatio: Double?) {
        let normalizedRetry = max(1, retryNumber)
        let baseDelay = spendableFundsRetryBaseDelay * pow(2.0, Double(normalizedRetry - 1))
        guard normalizedRetry > 2 else {
            return (baseDelay, nil)
        }

        let jitterRatio = Double.random(in: 0.10...0.40)
        let jitterDelay = baseDelay * jitterRatio
        return (baseDelay + jitterDelay, jitterRatio)
    }

    func acceptedTransactionId(from error: Error) -> String? {
        let message = error.localizedDescription
        guard message.lowercased().contains("already accepted by the consensus") else { return nil }
        return extractLikelyTxId(from: message)
    }

    func extractLikelyTxId(from text: String) -> String? {
        if let txIdAfterKeyword = extractTxId(after: "transaction", in: text) {
            return txIdAfterKeyword
        }
        return extractFirstHex64(in: text)
    }

    func extractTxId(after keyword: String, in text: String) -> String? {
        let lowered = text.lowercased()
        guard let range = lowered.range(of: keyword) else { return nil }
        let tail = String(lowered[range.upperBound...])
        return extractFirstHex64AllowingWhitespace(in: tail)
    }

    func extractFirstHex64(in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "[0-9a-fA-F]{64}") else { return nil }
        let full = text as NSString
        let range = NSRange(location: 0, length: full.length)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        return full.substring(with: match.range).lowercased()
    }

    func extractFirstHex64AllowingWhitespace(in text: String) -> String? {
        // Some node errors wrap txId across newlines/spaces. Accept and compact it.
        guard let regex = try? NSRegularExpression(pattern: "([0-9a-fA-F][0-9a-fA-F\\s]{63,200})") else { return nil }
        let full = text as NSString
        let range = NSRange(location: 0, length: full.length)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        let raw = full.substring(with: match.range)
        let compact = raw.filter { $0.isHexDigit }
        guard compact.count >= 64 else { return nil }
        return String(compact.prefix(64)).lowercased()
    }

    func scheduleOutgoingRetry(
        contact: Contact,
        pendingTxId: String,
        pendingMessageId: UUID?,
        messageType: ChatMessage.MessageType,
        delaySeconds: TimeInterval,
        paymentAmountSompi: UInt64? = nil,
        paymentNote: String = "",
        /// The spending address a payment was asked to come from (see `sendPayment`).
        paymentSourceIndex: Int? = nil,
        /// The payment's extra (Fast / Priority / custom) fee and coin-control selection.
        paymentExtraFeeSompi: UInt64 = 0,
        paymentManualUtxos: [UTXO]? = nil,
        /// The fee the payment's Review showed: the retry rebuilds from the coins of that later
        /// moment and is held to it, as the swipe was.
        paymentExpectedFeeSompi: UInt64? = nil,
        handshakeIsResponse: Bool? = nil
    ) {
        guard !scheduledSendRetries.contains(pendingTxId) else { return }
        scheduledSendRetries.insert(pendingTxId)
        // The account it was scheduled under: after a switch it never signs as the new one.
        let owner = WalletManager.shared.currentWallet?.publicAddress
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self else { return }
            self.scheduledSendRetries.remove(pendingTxId)
            guard let owner, WalletManager.shared.currentWallet?.publicAddress == owner else {
                AppLog.log("[ChatService] Dropped a scheduled retry: the account changed")
                return
            }
            guard let convIndex = self.conversations.firstIndex(where: { $0.contact.address == contact.address }),
                  let message = self.conversations[convIndex].messages.first(where: { $0.txId == pendingTxId || $0.id == pendingMessageId }) else {
                self.clearNoInputRetryState(for: pendingTxId)
                return
            }
            // Sent, or Not confirmed (it may have landed): never sent again from here.
            guard message.deliveryStatus != .sent, message.deliveryStatus != .warning else {
                self.clearNoInputRetryState(for: pendingTxId)
                return
            }

            let retryPendingTxId = message.txId
            let retryPendingMessageId = message.id
            do {
                try await self.enqueueOutgoingTxOperation {
                    switch messageType {
                    case .contextual, .audio:
                        try await self.sendMessageInternal(
                            to: contact,
                            content: message.content,
                            messageType: messageType,
                            pendingTxId: retryPendingTxId,
                            pendingMessageId: retryPendingMessageId,
                            ownerAddress: owner
                        )
                    case .payment:
                        guard let paymentAmountSompi else { return }
                        try await self.sendPaymentInternal(
                            to: contact,
                            amountSompi: paymentAmountSompi,
                            note: paymentNote,
                            pendingTxId: retryPendingTxId,
                            extraFeeSompi: paymentExtraFeeSompi,
                            sourceSpendingIndex: paymentSourceIndex,
                            manualUtxos: paymentManualUtxos,
                            expectedFeeSompi: paymentExpectedFeeSompi,
                            ownerAddress: owner
                        )
                    case .handshake:
                        let isResponse = handshakeIsResponse ?? self.shouldRetryHandshakeAsResponse(for: contact.address)
                        try await self.sendHandshakeInternal(
                            to: contact,
                            isResponse: isResponse,
                            pendingTxId: retryPendingTxId,
                            ownerAddress: owner
                        )
                    }
                }
            } catch {
                // Individual send handlers decide whether to reschedule or fail.
            }
        }
    }

    /// Returns the submitted transaction id, or nil when the send was DEFERRED rather than
    /// broadcast (no confirmed inputs yet - it is retried on a timer). Discardable, since most
    /// callers only care that it did not throw; the ones that show a sent confirmation use it.
    @discardableResult
    func sendPayment(
        to contact: Contact,
        amountSompi: UInt64,
        note: String = "",
        pendingTxId: String? = nil,
        extraFeeSompi: UInt64 = 0,
        /// Pay from this spending address instead of the primary (Chats Payment Privacy on; the
        /// Send KAS sheet's Available pill). nil = the primary, as always.
        sourceSpendingIndex: Int? = nil,
        /// Coin control: spend only these coins of the source address. nil = automatic.
        manualUtxos: [UTXO]? = nil,
        /// A KaPosts tip: the payment names the post (KAPOSTS_INDEXER.md 5.11). Only from the
        /// chatting address: with a `sourceSpendingIndex` it goes as a private payment instead.
        tip: KaPostTip? = nil,
        /// The fee the Review showed (as in `sendWithdrawal`). nil holds it to nothing.
        expectedFeeSompi: UInt64? = nil,
        /// False: the chat is accepted later by the caller (a Message Requests Send a Gift, once its sheet is closed:
        /// accepting at once took the chat and its sheet away mid-send; audit 2026-12-08-2 M7).
        acceptsChat: Bool = true,
        /// The account it was asked for on, when something slow came before this. nil = the one signed in now.
        owner: String? = nil
    ) async throws -> String? {
        if let owner, owner != WalletManager.shared.currentWallet?.publicAddress { throw KasiaError.walletNotFound }
        // Paying someone is reaching out to them, like writing to them.
        if acceptsChat { acceptChat(contact.address) }
        let ownerAddress = WalletManager.shared.currentWallet?.publicAddress
        return try await enqueueOutgoingTxOperation {
            try await self.sendPaymentInternal(
                to: contact,
                amountSompi: amountSompi,
                note: note,
                pendingTxId: pendingTxId,
                extraFeeSompi: extraFeeSompi,
                sourceSpendingIndex: sourceSpendingIndex,
                manualUtxos: manualUtxos,
                tip: tip,
                expectedFeeSompi: expectedFeeSompi,
                ownerAddress: ownerAddress
            )
        }
    }

    /// How many times a payment waiting for confirmed coins is tried again (about 8 minutes, the
    /// delays doubling to a minute) before it is marked Failed.
    static let maxDeferredPaymentRetries = 12

    @discardableResult
    func sendPaymentInternal(
        to contact: Contact,
        amountSompi: UInt64,
        note: String = "",
        pendingTxId: String? = nil,
        /// Extra priority fee (Fast/Priority tiers) on top of the computed base fee.
        extraFeeSompi: UInt64 = 0,
        sourceSpendingIndex: Int? = nil,
        manualUtxos: [UTXO]? = nil,
        tip: KaPostTip? = nil,
        /// The Review's fee, nil for a deferred retry: no Review is on screen to go back to.
        expectedFeeSompi: UInt64? = nil,
        /// The account this payment was queued under: it never signs as another one.
        ownerAddress: String? = nil
    ) async throws -> String? {
        guard amountSompi > 0 else {
            throw KasiaError.networkError("Amount must be greater than zero")
        }
        // A tip stays a tip on a retry (which knows only the pending id). Only one from the
        // chatting address is a tip (KAPOSTS_INDEXER.md 5.11): from another address it's a
        // private payment, which doesn't name the post or count on it.
        let tip = sourceSpendingIndex == nil ? (tip ?? pendingTxId.flatMap { pendingTips[$0] }) : nil
        guard let wallet = WalletManager.shared.currentWallet else {
            throw KasiaError.walletNotFound
        }
        try refuseIfAccountChanged(ownerAddress: ownerAddress, currentAddress: wallet.publicAddress, pendingTxId: pendingTxId, contactAddress: contact.address)
        // a memo is words to them too (from another address it goes in the notice, which waits itself)
        if sourceSpendingIndex == nil, !note.isEmpty {
            do {
                try await waitForQuantumSafeHistory(with: contact.address, carriesSetup: false)
            } catch {
                if let pendingTxId {
                    markPendingMessageFailed(pendingTxId, contactAddress: contact.address)
                    saveMessages()
                }
                throw error
            }
            try refuseIfCannotSeal(as: wallet.publicAddress, wasWalletOnly: WalletOnly.isOn, pendingTxId: pendingTxId, contactAddress: contact.address)
        }
        // Before any bubble exists: thrown after one, it stayed on Sending for good.
        if let reason = KaspaAddress.otherNetworkReason(contact.address) {
            if let pendingTxId {
                markPendingMessageFailed(pendingTxId, contactAddress: contact.address)
                saveMessages()
            }
            throw KasiaError.networkError(reason)
        }
        // FUNDING SOURCE - keyed on the per-account Chats Payment Privacy toggle:
        //
        // The From the person chose: the chatting address (nil, the default) - funded with the
        // identity key, change back to it - or one of their spending addresses: a quantum one's
        // change goes to a never-used address, a regular one's only when the send empties it
        // (else back to itself), and an emptied source is replaced by that address in Manage
        // Addresses (`settleSpendingChange`). Estimators must agree - see
        // `paymentFundingSourceAddress` and `estimatePaymentFee`.
        let sourceAddress: String
        let sourcePrivateKey: Data
        // The brand-new quantum-safe slot (KIP-22) a spending source's change may go to: never
        // used before, its key hidden until IT spends. Slot and address from the account the
        // source was derived from (IOS-109). A quantum source always takes one; a regular one
        // only when the send empties it (owner, 2026-12-01: below, once the coins are known).
        var claimedSlot: (index: Int, address: String)?
        if let spendingIndex = sourceSpendingIndex {
            guard let spendingAddress = WalletManager.shared.spendingAddress(at: spendingIndex),
                  let spendingPrivateKey = WalletManager.shared.spendingPrivateKey(at: spendingIndex) else {
                throw KasiaError.keychainError("Could not derive spending address")
            }
            // A quantum source's spend reveals its key: change back to it would park funds on a
            // revealed key (IOS-104). A legacy source may still fall back to itself.
            if WalletManager.isQuantumIndex(spendingIndex) {
                // claimed for the account this send started on, refused after a switch
                // (audit 2026-12-01-3 S1)
                guard let slot = try await WalletManager.shared.claimFreshChangeSlot(owner: wallet.publicAddress) else {
                    throw KasiaError.keychainError(AppLocalization.string("Couldn't prepare the next address. Try again."))
                }
                claimedSlot = slot
            }
            sourceAddress = spendingAddress
            sourcePrivateKey = spendingPrivateKey
        } else {
            guard let identityKey = WalletManager.shared.getPrivateKey() else {
                throw KasiaError.keychainError("Could not get private key")
            }
            sourceAddress = wallet.publicAddress
            sourcePrivateKey = identityKey
        }
        // the change slot stays off payment requests until this send ends
        defer { WalletManager.shared.releaseFreshChange(claimedSlot?.address) }
        let fromChattingAddress = sourceSpendingIndex == nil
        // Where the built transaction puts its change: a fresh slot (`freshChangeIndex`), or nil
        // for the source itself.
        var changeAddress: String?
        var freshChangeIndex: Int?
        // Set once the transaction is built: a send with no change (Max) leaves the fresh slot
        // unrevealed, so no empty quantum address appears (owner, 2026-11-30).
        var changeLanded = false
        // The send spent every coin its source held: the change's new address takes its place
        // (`WalletManager.replaceSpendingAddress`).
        var sourceEmptied = false

        if pendingTxId == nil {
            do {
                try await ensureSufficientBalanceForPaymentSend(
                    to: contact,
                    amountSompi: amountSompi,
                    note: note,
                    walletAddress: sourceAddress,
                    privateKey: sourcePrivateKey,
                    extraFeeSompi: extraFeeSompi
                )
            } catch {
                if isInsufficientBalancePopupError(error) {
                    throw error
                } else if isNoConfirmedInputsError(error) {
                    AppLog.log("[ChatService] Payment send precheck deferred: %@", error.localizedDescription)
                } else if shouldBypassBalancePrecheck(error) {
                    AppLog.log("[ChatService] Payment balance precheck unavailable, continuing send: %@", error.localizedDescription)
                } else {
                    throw error
                }
            }
        }

        let activePendingTxId = pendingTxId ?? "pending_\(UUID().uuidString)"
        if let tip { pendingTips[activePendingTxId] = tip }
        let pendingMessageId: UUID
        if pendingTxId == nil {
            let formattedAmount = formatKasAmount(amountSompi)
            let pendingTimestamp = Date()
            // The memo goes in now: it is encrypted to the recipient, so this device can never
            // read it back from the chain - the local bubble is the only place it can show.
            let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
            let pendingContent: String
            if trimmedNote.isEmpty {
                pendingContent = String(format: KaspaUnit.label(AppLocalization.string("Sent %@ KAS")), formattedAmount)
            } else {
                pendingContent = String(format: KaspaUnit.label(AppLocalization.string("Sent %@ KAS — %@")), formattedAmount, trimmedNote)
            }
            let pendingMessage = ChatMessage(
                txId: activePendingTxId,
                senderAddress: wallet.publicAddress,
                receiverAddress: contact.address,
                content: pendingContent,
                timestamp: pendingTimestamp,
                blockTime: UInt64(pendingTimestamp.timeIntervalSince1970 * 1000),
                acceptingBlock: nil,
                isOutgoing: true,
                messageType: .payment,
                deliveryStatus: .pending
            )
            pendingMessageId = pendingMessage.id
            addMessageToConversation(pendingMessage, contactAddress: contact.address)
            enqueuePendingOutgoing(contactAddress: contact.address, pendingTxId: activePendingTxId, messageType: .payment, timestamp: pendingTimestamp)
            saveMessages()
        } else {
            resetPendingMessage(activePendingTxId, contactAddress: contact.address)
            guard let existing = resolveMessageIdForPending(contactAddress: contact.address, pendingTxId: activePendingTxId) else {
                throw KasiaError.networkError("Pending payment not found for retry")
            }
            pendingMessageId = existing
        }

        registerOutgoingAttempt(
            messageId: pendingMessageId,
            pendingTxId: activePendingTxId,
            contactAddress: contact.address,
            messageType: .payment
        )
        markOutgoingAttemptSubmitting(messageId: pendingMessageId)

        // Paid to the contact's chatting address (the memo is encrypted to its key).
        let destinationAddress = contact.address

        do {
            let rpcManager = NodePoolService.shared
            let settings = currentSettings

            if !rpcManager.isConnected {
                try await rpcManager.connect(network: settings.networkType)
            }

            let utxos = await ripened(try await rpcManager.getUtxosByAddresses([sourceAddress]))
            // only the backup server answered: say so, not that the coins are missing (audit 2026-12-08 L14)
            try requireNodeAnswer(utxos, for: [sourceAddress])
            // coins a send or message from this app just spent are listed until that is in a block
            let confirmed = unreservedUtxos(utxos.filter { $0.blockDaaScore > 0 && !$0.isCoinbase })
            // A quantum-safe source (KIP-22) spends every coin it can, whatever coin control
            // picked: the spend makes this key public, and a coin left here would sit behind it
            // (M2). Mature mining rewards too (L2). `estimatePaymentFee` prices the same set.
            var quantumCoins: [UTXO]?
            var quantumDaaScore: UInt64?
            if let spendingIndex = sourceSpendingIndex, WalletManager.isQuantumIndex(spendingIndex) {
                let listed = unreservedUtxos(utxos.filter { $0.blockDaaScore > 0 })
                quantumDaaScore = await resolveVirtualDaaScore(nil, utxos: listed)
                quantumCoins = Self.quantumSendSet(listed, virtualDaaScore: quantumDaaScore).coins
            }
            // Coin control: only the chosen coins (still unspent) - the builder picks from these.
            // If every chosen coin is gone, refuse: falling back to all coins would spend ones
            // the person deliberately left out (previews may fall back; the send may not).
            let spendable: [UTXO]
            if let quantumCoins {
                spendable = quantumCoins
            } else if let manualUtxos, !manualUtxos.isEmpty {
                guard let resolved = resolveManualUtxos(manualUtxos, against: confirmed) else {
                    throw KasiaError.networkError("Selected UTXOs are no longer available - please reselect")
                }
                spendable = resolved
            } else {
                spendable = confirmed
            }
            guard !spendable.isEmpty else {
                throw KasiaError.networkError(AppLocalization.string("No spendable UTXOs available"))
            }

            // The payment's note is sealed to the contact's CHAT key, whichever address it pays:
            // that is the key every client decrypts payment payloads with (Android and Desktop
            // seal to it too). A pool address's key was readable by nobody.
            guard let recipientPublicKey = KaspaAddress.publicKey(from: contact.address),
                  KaspaAddress.publicKey(from: destinationAddress) != nil else {
                throw KasiaError.invalidAddress
            }

            // From a spending address it is a plain transfer, and the chatting address tells the
            // chat about it right after (`sendSpendingPaymentNotice`): the payee has never seen
            // that address, so a chat payment from it would open a stranger's Message Request on
            // their side instead of landing in this chat (XP-022).
            // A tip: the same sealed note, inside a signed payload that names the post.
            var tipPayload: Data?
            if let tip {
                let sealed = try KasiaTransactionBuilder.sealedPaymentHex(message: note, amount: amountSompi, recipientPublicKey: recipientPublicKey, senderPrivateKey: sourcePrivateKey)
                let pubkey = try KaPostsAPIClient.shared.requesterPubkey()
                let signature = try WalletManager.shared.signArbitraryMessage(
                    KaPostsProtocol.tipSigningString(postId: tip.postId, authorPubkey: tip.authorPubkey, sealedHex: sealed),
                    mode: .kaspaPersonalMessage
                )
                tipPayload = Data(KaPostsProtocol.tipPayload(pubkey: pubkey, signature: signature, postId: tip.postId,
                                                             authorPubkey: tip.authorPubkey, sealedHex: sealed).utf8)
            }
            var tx: KaspaRpcTransaction
            if fromChattingAddress {
                tx = try KasiaTransactionBuilder.buildPaymentTx(
                    from: sourceAddress,
                    to: destinationAddress,
                    amount: amountSompi,
                    note: note,
                    senderPrivateKey: sourcePrivateKey,
                    recipientPublicKey: recipientPublicKey,
                    utxos: spendable,
                    changeAddress: nil,
                    extraFeeSompi: extraFeeSompi,
                    payloadOverride: tipPayload
                )
            } else {
                // A quantum-safe source (KIP-22) spends with its redeem script pushed after the
                // signature; nil for a quantum index means the seed is unreadable this instant.
                var senderRedeemScript: Data?
                if let spendingIndex = sourceSpendingIndex, WalletManager.isQuantumIndex(spendingIndex) {
                    guard let redeem = WalletManager.shared.quantumRedeemScript(at: spendingIndex) else {
                        throw KasiaError.keychainError("Could not derive the quantum address's key")
                    }
                    senderRedeemScript = redeem
                    // (its coins, `quantumCoins`, were picked above)
                }
                func buildTransfer(change: String?) throws -> KaspaRpcTransaction {
                    try KasiaTransactionBuilder.buildPlainTransferTx(
                        from: sourceAddress,
                        to: destinationAddress,
                        amount: amountSompi,
                        senderPrivateKey: sourcePrivateKey,
                        utxos: spendable,
                        manualUtxos: quantumCoins,
                        extraFeeSompi: extraFeeSompi,
                        changeAddress: change,
                        // mature mining rewards in `quantumCoins` are kept only with the DAA score
                        virtualDaaScore: quantumDaaScore,
                        senderRedeemScript: senderRedeemScript
                    )
                }
                if let claimedSlot {
                    // a quantum source: change always to the fresh slot
                    tx = try buildTransfer(change: claimedSlot.address)
                    changeAddress = claimedSlot.address
                    freshChangeIndex = claimedSlot.index
                } else {
                    // A regular source keeps its change unless this send empties it (owner,
                    // 2026-12-01: Manage Addresses only grows when you add an address). Then the
                    // change goes to a fresh slot that takes the source's place. The estimate
                    // makes the same choice (`estimatePaymentFee`), so the fee matches.
                    tx = try buildTransfer(change: nil)
                    // (no change at all, a Max: nothing to move, so no slot is probed)
                    if tx.pays(to: sourceAddress), sendEmptiesSource(listed: utxos, transaction: tx) {
                        // Several awaits in: the source's key is the account this send started
                        // on (`wallet`), so its change slot must be too. The claim refuses when
                        // another account is active by now, and nothing goes out (audit
                        // 2026-12-01-3 S1): the change can't land on the other account's slot.
                        if let slot = try await WalletManager.shared.claimFreshChangeSlot(owner: wallet.publicAddress) {
                            claimedSlot = slot
                            if let rebuilt = try? buildTransfer(change: slot.address) {
                                tx = rebuilt
                                changeAddress = slot.address
                                freshChangeIndex = slot.index
                            }
                        }
                    }
                }
                sourceEmptied = sendEmptiesSource(listed: utxos, transaction: tx)
            }

            try checkFeeAgainstReview(tx, spending: quantumCoins ?? spendable, expectedFeeSompi: expectedFeeSompi)
            changeLanded = changeAddress.map { tx.pays(to: $0) } ?? false
            // checked again after the reads above, as the other sends are (audit 2026-12-20 M2)
            try refuseIfAccountChanged(ownerAddress: wallet.publicAddress, currentAddress: WalletManager.shared.currentWallet?.publicAddress ?? "",
                                       pendingTxId: activePendingTxId, contactAddress: contact.address)

            // Submit via RPC manager
            AppLog.log("[ChatService] Submitting payment via RPC manager...")
            let (txId, endpoint) = try await rpcManager.submitTransaction(tx, allowOrphan: false, escalateOrphan: false, marksUnknownOutcome: true)
            AppLog.log("[ChatService] Payment submitted: \(txId.prefix(12))… via \(endpoint)")
            // The chat's card says "Sent tip" and opens the post.
            if let tip, tipPayload != nil { KaPostTipLedger.shared.record(txId: txId, postId: tip.postId) }
            if fromChattingAddress, let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: sourceAddress) {
                // Chatting-address-funded payment (privacy OFF) spends from the SAME UTXO set
                // message sends use - the same outpoint bookkeeping every message send does
                // keeps an immediately-following message from racing onto the just-spent
                // outpoints before the node reflects them. Spending-chain payments (ON) don't
                // touch that set, so they skip this exactly as before.
                let spentUtxos = spentMessageUtxos(from: tx, candidates: spendable)
                reserveMessageOutpoints(spentUtxos)
                consumePendingUtxos(spentUtxos)
                addPendingOutputs(from: tx, txId: txId, senderScriptPubKey: senderScriptPubKey)
            }
            _ = updatePendingMessageById(pendingMessageId, newTxId: txId, contactAddress: contact.address)
            markOutgoingAttemptSubmitted(
                messageId: pendingMessageId,
                pendingTxId: activePendingTxId,
                contactAddress: contact.address,
                messageType: .payment,
                txId: txId
            )
            clearNoInputRetryState(for: activePendingTxId)
            saveMessages()
            SlowSends.shared.watch(tx, txId: txId, spent: quantumCoins ?? spendable, sources: sourceSpendingIndex.map { [sourceAddress: $0] } ?? [:],
                                   owner: wallet.publicAddress, recipient: destinationAddress,
                                   chat: .init(contact: contact.address, memo: note, tipPostId: tipPayload == nil ? nil : tip?.postId, tells: !fromChattingAddress))
            // a tip goes to Your Address, never the chat with the poster (owner, 2026-12-14)
            if tip != nil, tipPayload != nil { moveSentTipToOwnChat(txId: txId, pendingTxId: activePendingTxId, contactAddress: contact.address) }
            if !fromChattingAddress {
                // a spend reveals the key for good: the shield comes off (KIP-22)
                if let spendingIndex = sourceSpendingIndex, WalletManager.isQuantumIndex(spendingIndex) {
                    WalletManager.shared.markQuantumAddressSpent(sourceAddress, owner: wallet.publicAddress)
                }
            }
            if let spendingIndex = sourceSpendingIndex, let freshChangeIndex, changeLanded {
                // the account this send started on, even if another is active by now (IOS-109)
                await settleSpendingChange(from: spendingIndex, to: freshChangeIndex, sourceEmptied: sourceEmptied,
                                           owner: wallet.publicAddress, sourceAddress: sourceAddress,
                                           spentOutpoints: Set(tx.inputs.map { outpointKey($0.previousOutpoint) }))
            }
            if !fromChattingAddress {
                sendSpendingPaymentNotice(to: contact, txId: txId, amountSompi: amountSompi, memo: note, owner: wallet.publicAddress)
            }
            return txId
        } catch {
            if let acceptedTxId = acceptedTransactionId(from: error) {
                AppLog.log("[ChatService] Payment already accepted by consensus for %@ -> promoting pending to %@",
                      String(activePendingTxId.prefix(12)),
                      String(acceptedTxId.prefix(12)))
                _ = updatePendingMessageById(pendingMessageId, newTxId: acceptedTxId, contactAddress: contact.address)
                markOutgoingAttemptSubmitted(
                    messageId: pendingMessageId,
                    pendingTxId: activePendingTxId,
                    contactAddress: contact.address,
                    messageType: .payment,
                    txId: acceptedTxId
                )
                clearNoInputRetryState(for: activePendingTxId)
                saveMessages()
                if let tip {
                    KaPostTipLedger.shared.record(txId: acceptedTxId, postId: tip.postId)
                    moveSentTipToOwnChat(txId: acceptedTxId, pendingTxId: activePendingTxId, contactAddress: contact.address)
                }
                if !fromChattingAddress, let spendingIndex = sourceSpendingIndex, WalletManager.isQuantumIndex(spendingIndex) {
                    WalletManager.shared.markQuantumAddressSpent(sourceAddress, owner: wallet.publicAddress)
                }
                if let spendingIndex = sourceSpendingIndex, let freshChangeIndex, changeLanded {
                    // (its inputs are held as spent by the node pool's send, `reserveSpentOutpoints`)
                    await settleSpendingChange(from: spendingIndex, to: freshChangeIndex, sourceEmptied: sourceEmptied,
                                               owner: wallet.publicAddress, sourceAddress: sourceAddress)
                }
                if !fromChattingAddress {
                    sendSpendingPaymentNotice(to: contact, txId: acceptedTxId, amountSompi: amountSompi, memo: note, owner: wallet.publicAddress)
                }
                return acceptedTxId
            }

            if error is SendOutcomeUnknownError {
                // It may have landed: its change may be on the fresh address, and its key on chain.
                // Watched but hidden until it holds Kaspa (owner, 2026-12-01): nothing is replaced
                // on an outcome nobody knows.
                if let freshChangeIndex, changeLanded {
                    await WalletManager.shared.revealSpendingAddress(at: freshChangeIndex, owner: wallet.publicAddress, shown: false)
                }
                if !fromChattingAddress, let spendingIndex = sourceSpendingIndex, WalletManager.isQuantumIndex(spendingIndex) {
                    WalletManager.shared.markQuantumAddressSpent(sourceAddress, owner: wallet.publicAddress)
                }
                // From a spending address, its payment_notice goes once the payment shows up
                // (`settleUnconfirmedSend`): sent now it could name a payment that never lands,
                // and never sent, the payee has the KAS with no bubble or memo (audit 2026-11-27 C5).
                if !fromChattingAddress, let unknown = error as? SendOutcomeUnknownError {
                    owedSpendingNotices[unknown.txId.lowercased()] = OwedSpendingNotice(
                        contactAddress: contact.address, amountSompi: amountSompi, memo: note,
                        owner: wallet.publicAddress, at: Date())
                }
                // Never Failed with Retry, which could pay twice: Not confirmed, under the
                // transaction's own id, until the payment shows up.
                markSendUnconfirmed(
                    contactAddress: contact.address,
                    pendingTxId: activePendingTxId,
                    pendingMessageId: pendingMessageId,
                    messageType: .payment,
                    txId: (error as? SendOutcomeUnknownError)?.txId ?? activePendingTxId
                )
                saveMessages()
                throw error
            }

            if error is SendFeeChangedError, pendingTxId != nil {
                // A deferred retry: no Review is on screen to show the new fee, so the bubble
                // stays as a Failed payment rather than vanishing; nothing went out.
                markOutgoingAttemptFailed(messageId: pendingMessageId, pendingTxId: activePendingTxId)
                markPendingMessageFailed(activePendingTxId, contactAddress: contact.address)
                clearNoInputRetryState(for: activePendingTxId)
                saveMessages()
                throw error
            }
            if error is SendFeeChangedError {
                // Nothing went out and the Review shows the new fee: the next swipe makes its own
                // bubble, so this one goes rather than staying behind as a Failed payment.
                markOutgoingAttemptFailed(messageId: pendingMessageId, pendingTxId: activePendingTxId)
                removePendingOutgoing(contactAddress: contact.address, pendingTxId: activePendingTxId)
                clearNoInputRetryState(for: activePendingTxId)
                deleteMessages([activePendingTxId], from: contact)
                saveMessages()
                throw error
            }

            if isNoConfirmedInputsError(error),
               (noInputRetryCounts[activePendingTxId] ?? 0) < Self.maxDeferredPaymentRetries {
                let delay = nextNoInputRetryDelay(for: activePendingTxId)
                AppLog.log(
                    "[ChatService] Payment deferred retry %@ in %.0fs (no confirmed inputs)",
                    String(activePendingTxId.prefix(12)),
                    delay
                )
                scheduleOutgoingRetry(
                    contact: contact,
                    pendingTxId: activePendingTxId,
                    pendingMessageId: pendingMessageId,
                    messageType: .payment,
                    delaySeconds: delay,
                    paymentAmountSompi: amountSompi,
                    paymentNote: note,
                    paymentSourceIndex: sourceSpendingIndex,
                    paymentExtraFeeSompi: extraFeeSompi,
                    paymentManualUtxos: manualUtxos,
                    paymentExpectedFeeSompi: expectedFeeSompi
                )
                // Deferred, not sent - nothing to confirm yet.
                return nil
            }

            markOutgoingAttemptFailed(messageId: pendingMessageId, pendingTxId: activePendingTxId)
            markPendingMessageFailed(activePendingTxId, contactAddress: contact.address)
            clearNoInputRetryState(for: activePendingTxId)
            saveMessages()
            throw error
        }
    }

    /// Sends a plain KAS transfer from the wallet's identity address to an arbitrary
    /// recipient address (Profile > Chatting Address > Withdraw Kaspa). Unlike sendPayment,
    /// this carries no KaChat protocol payload and has no chat/conversation bookkeeping
    /// (pending message, delivery status, etc.) since the recipient isn't necessarily a
    /// contact. Returns the submitted transaction id.
    /// `expectedFeeSompi`: the fee the Review showed. A send built at the swipe that would pay more
    /// (its coins changed since the Review) throws `SendFeeChangedError` and sends nothing.
    func sendWithdrawal(toAddress: String, amountSompi: UInt64, manualUtxos: [UTXO]? = nil, extraFeeSompi: UInt64 = 0, expectedFeeSompi: UInt64? = nil) async throws -> String {
        guard amountSompi > 0 else {
            throw KasiaError.networkError("Amount must be greater than zero")
        }
        guard KaspaAddress.scriptPublicKey(from: toAddress) != nil else {
            throw KasiaError.invalidAddress
        }
        // the script ignores the prefix: a kaspatest: address on mainnet would pay real KAS
        if let reason = KaspaAddress.otherNetworkReason(toAddress) { throw KasiaError.networkError(reason) }
        // The same test the address field uses (checksum, prefix, version), here too: a
        // resolved .k / .kaspa name or any other caller reaches the send without that field.
        guard KaspaAddress.isValidOnActiveNetwork(toAddress) else { throw KasiaError.invalidAddress }
        guard let wallet = WalletManager.shared.currentWallet else {
            throw KasiaError.walletNotFound
        }
        guard let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KasiaError.keychainError("Could not get private key")
        }
        // the account this send belongs to, captured before it queues (audit 2026-12-10-6 MO9)
        let owner = wallet.publicAddress

        return try await enqueueOutgoingTxOperation {
            // A send queued behind another can start after an account switch: the key and address above are the old
            // account's, so it's refused, as `sendFromSpendingAddress` refuses (audit 2026-12-10-6 MO9).
            guard WalletManager.shared.currentWallet?.publicAddress == owner else {
                AppLog.log("[ChatService] Refused a queued withdrawal: the account changed")
                throw KasiaError.networkError(AppLocalization.string("Not sent: you switched accounts before this went out."))
            }
            let rpcManager = NodePoolService.shared
            let settings = self.currentSettings

            if !rpcManager.isConnected {
                try await rpcManager.connect(network: settings.networkType)
            }

            let utxos = await self.ripened(try await rpcManager.getUtxosByAddresses([wallet.publicAddress]))
            // only the backup server answered: say so, not that the coins are missing (audit 2026-12-08 L14)
            try self.requireNodeAnswer(utxos, for: [wallet.publicAddress])
            self.updateWalletBalanceIfNeeded(address: wallet.publicAddress, utxos: utxos)
            let spendable = self.unreservedUtxos(utxos.filter { $0.blockDaaScore > 0 && !$0.isCoinbase })
            guard !spendable.isEmpty else {
                throw KasiaError.networkError(AppLocalization.string("No spendable UTXOs available"))
            }

            // Coin control passes back whichever UTXOs the user picked in the picker sheet,
            // which may be stale by the time the send actually fires - re-resolve by outpoint
            // against the fresh `spendable` fetch above rather than trusting the picker's
            // snapshot outright. Same pattern as sendFromSpendingAddress.
            var resolvedManualUtxos: [UTXO]?
            if let manualUtxos, !manualUtxos.isEmpty {
                func outpointKey(_ utxo: UTXO) -> String { "\(utxo.outpoint.transactionId):\(utxo.outpoint.index)" }
                let spendableByOutpoint = Dictionary(spendable.map { (outpointKey($0), $0) }, uniquingKeysWith: { first, _ in first })
                let resolved = manualUtxos.compactMap { spendableByOutpoint[outpointKey($0)] }
                guard !resolved.isEmpty else {
                    throw KasiaError.networkError("Selected UTXOs are no longer available - please reselect")
                }
                resolvedManualUtxos = resolved
            }

            let tx = try KasiaTransactionBuilder.buildPlainTransferTx(
                from: wallet.publicAddress,
                to: toAddress,
                amount: amountSompi,
                senderPrivateKey: privateKey,
                utxos: spendable,
                manualUtxos: resolvedManualUtxos,
                extraFeeSompi: extraFeeSompi
            )

            try self.checkFeeAgainstReview(tx, spending: spendable, expectedFeeSompi: expectedFeeSompi)
            // checked again after the reads above (MO9)
            guard WalletManager.shared.currentWallet?.publicAddress == owner else {
                throw KasiaError.networkError(AppLocalization.string("Not sent: you switched accounts before this went out."))
            }
            AppLog.log("[ChatService] Submitting withdrawal via RPC manager...")
            let (txId, endpoint) = try await rpcManager.submitTransaction(
                tx, allowOrphan: false, escalateOrphan: false,
                marksUnknownOutcome: toAddress.lowercased() != wallet.publicAddress.lowercased())
            AppLog.log("[ChatService] Withdrawal submitted: \(txId.prefix(12))… via \(endpoint)")
            // The same bookkeeping a message or a chat payment does: the node lists these coins
            // until the spend is in a block, so without it the next send or message (signed by
            // this same address) picks a coin this one already spent and is refused.
            self.recordPlainSend(tx, spent: spendable, txId: txId,
                                 changeScriptPubKey: KaspaAddress.scriptPublicKey(from: wallet.publicAddress))
            SlowSends.shared.watch(tx, txId: txId, spent: spendable, sources: [:], owner: owner, recipient: toAddress)
            return txId
        }
    }

    /// Estimates the total fee (base + optional priority tip) for a withdrawal, without
    /// requiring a gRPC connection (uses the same REST-fallback UTXO fetch as other fee
    /// previews, since this only needs read access for the estimate).
    func estimateWithdrawalFee(toAddress: String, amountSompi: UInt64, manualUtxos: [UTXO]? = nil, extraFeeSompi: UInt64 = 0) async throws -> SendFeeEstimate {
        guard amountSompi > 0 else { throw KasiaError.networkError("Amount is zero") }
        guard let wallet = WalletManager.shared.currentWallet else { throw KasiaError.walletNotFound }
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: wallet.publicAddress),
              let recipientScriptPubKey = KaspaAddress.scriptPublicKey(from: toAddress) else {
            throw KasiaError.invalidAddress
        }

        let spendable = try await withdrawalSpendableUtxos(for: wallet.publicAddress)
        guard !spendable.isEmpty else {
            throw KasiaError.networkError("No spendable UTXOs")
        }
        let resolvedManualUtxos = try resolveReviewSelection(manualUtxos, against: spendable)

        return try KasiaTransactionBuilder.estimatePlainTransferFee(
            utxos: spendable,
            amount: amountSompi,
            recipientScriptPubKey: recipientScriptPubKey,
            senderScriptPubKey: senderScriptPubKey,
            manualUtxos: resolvedManualUtxos,
            extraFeeSompi: extraFeeSompi
        )
    }

    /// Maximum sendable amount for a withdrawal (balance minus the send-all fee, no change
    /// output). Mirrors estimateMaxPaymentAmount's approach for in-chat payments. With
    /// [manualUtxos] set (coin control active), "max" means max spendable from just that
    /// selected subset - same semantics as estimateMaxSpendingAddressAmount.
    /// `cappedAtInputLimit`: the address holds more coins than one transaction can spend, so this is
    /// the most its largest `maxInputsPerTransaction` coins can send (what the send itself picks,
    /// largest first) - not the whole balance, which no single transaction could carry.
    func estimateMaxWithdrawalAmount(toAddress: String, manualUtxos: [UTXO]? = nil, extraFeeSompi: UInt64 = 0) async throws -> (amountSompi: UInt64, cappedAtInputLimit: Bool) {
        guard let wallet = WalletManager.shared.currentWallet else { throw KasiaError.walletNotFound }
        guard let recipientScriptPubKey = KaspaAddress.scriptPublicKey(from: toAddress),
              let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: wallet.publicAddress) else {
            throw KasiaError.invalidAddress
        }

        let spendable = try await withdrawalSpendableUtxos(for: wallet.publicAddress)
        guard !spendable.isEmpty else {
            throw KasiaError.networkError("No spendable UTXOs")
        }
        let resolvedManualUtxos = try resolveReviewSelection(manualUtxos, against: spendable)
        let chunk = resolvedManualUtxos == nil ? Self.oneTransactionChunk(spendable) : nil
        let maxSet = resolvedManualUtxos ?? chunk ?? spendable

        let totalBalance = try maxSet.totalAmount()

        let fee = KasiaTransactionBuilder.estimateSendAllFee(
            utxos: maxSet,
            payload: Data(),
            recipientScriptPubKey: recipientScriptPubKey,
            senderScriptPubKey: senderScriptPubKey,
            extraFeeSompi: extraFeeSompi
        )

        guard totalBalance > fee else {
            throw KasiaError.networkError("Balance too low to cover fee")
        }

        return (totalBalance - fee, chunk != nil)
    }

    /// The largest `maxInputsPerTransaction` coins, when there are more than one transaction can
    /// spend; nil when every coin fits. Largest first, the order `selectUtxosForPayment` adds them
    /// in, so a Max (or Compound) worked out from this chunk is exactly what the send then builds.
    /// After a "Not confirmed" send the selector leads with one of its coins, wherever it ranks,
    /// so the chunk does too (audit 2026-12-01-2 L1, as Cold Storage's Max): without it Max was
    /// the 80 largest, a sum the lead plus 79 others can't reach, and the send was refused.
    static func oneTransactionChunk(_ spendable: [UTXO]) -> [UTXO]? {
        guard spendable.count > KasiaTransactionBuilder.maxInputsPerTransaction else { return nil }
        let sorted = spendable.sorted { $0.amount > $1.amount }
        let lead = KasiaTransactionBuilder.UnknownOutcomeCoins.leading(in: spendable)
        return Array(KasiaTransactionBuilder.leadingWith(lead, sorted).prefix(KasiaTransactionBuilder.maxInputsPerTransaction))
    }

    /// What a hot-wallet quantum (KIP-22) source's send spends out of `listed` (its coins, less
    /// any a send from this app is holding), and how many of `listed` it leaves behind the key it
    /// puts on chain. Every coin the builder can take, up to the input cap
    /// (`quantumSourceCoins`): mining rewards only once mature against `virtualDaaScore`, as
    /// `spendableForBuild` keeps them. The ones it can't take (past the cap, unripe or unpriced
    /// rewards) are counted rather than quietly skipped (audit 2026-12-01-2 L2).
    static func quantumSendSet(_ listed: [UTXO], virtualDaaScore: UInt64?) -> (coins: [UTXO], leftBehind: Int) {
        let usable = KasiaTransactionBuilder.spendableForBuild(listed, virtualDaaScore: virtualDaaScore)
        let coins = KasiaTransactionBuilder.quantumSourceCoins(usable)
        return (coins, max(0, listed.count - coins.count))
    }

    struct QuantumPaymentSet {
        let coins: [UTXO]
        let leftBehind: Int
        let virtualDaaScore: UInt64?
    }

    /// `quantumSendSet` for a chat payment's quantum source, read fresh as `sendPaymentInternal`
    /// reads it: confirmed coins, mining rewards included once mature.
    private func quantumPaymentSet(for address: String) async throws -> QuantumPaymentSet {
        let utxos = try await NodePoolService.shared.getUtxosByAddresses([address])
        // only the backup server answered: say so, not that the coins are missing (audit 2026-12-08 L14)
        try requireNodeAnswer(utxos, for: [address])
        updateWalletBalanceIfNeeded(address: address, utxos: utxos)
        let listed = unreservedUtxos(utxos.filter { $0.blockDaaScore > 0 })
        let vds = await resolveVirtualDaaScore(nil, utxos: listed)
        let set = Self.quantumSendSet(listed, virtualDaaScore: vds)
        return QuantumPaymentSet(coins: set.coins, leftBehind: set.leftBehind, virtualDaaScore: vds)
    }

    /// What a plain send from the chatting address may spend, fetched fresh rather than from the
    /// 20-second `fetchUtxosWithFallback` cache: right after a send or a message that cache still
    /// lists the coins they spent, and a Max worked out from it was more than the address holds.
    /// The same filter `sendWithdrawal` builds with, so the estimate and the send agree.
    private func withdrawalSpendableUtxos(for address: String) async throws -> [UTXO] {
        let utxos = await ripened(try await NodePoolService.shared.getUtxosByAddresses([address]))
        // only the backup server answered: say so, not that the coins are missing (audit 2026-12-08 L14)
        try requireNodeAnswer(utxos, for: [address])
        updateWalletBalanceIfNeeded(address: address, utxos: utxos)
        let spendable = withdrawalSpendable(utxos)
        // all of it is on its way somewhere: that passes by itself (2026-12-17)
        if spendable.isEmpty, utxos.contains(where: { $0.isPlainSpendable && !$0.isCoinbase }) { throw KasiaError.networkError(noSpendableFundsYetMessage()) }
        return spendable
    }

    /// What a plain send from the chatting address may spend out of `utxos` (read through `ripened`): confirmed, not
    /// mining rewards too young to spend, not held by a scheduled KaPost and not just spent by this app (`unreservedUtxos`).
    func withdrawalSpendable(_ utxos: [UTXO]) -> [UTXO] {
        unreservedUtxos(utxos.filter { $0.blockDaaScore > 0 && !$0.isCoinbase })
    }

    /// Leaves out coins a transaction from this app has just spent (`reservedMessageOutpoints`):
    /// the node goes on listing them until that spend is in a block. Coins a scheduled KaPost
    /// holds are left out too (`KaPostsScheduledStore.filterReserved`): its signed transaction
    /// spends them later.
    func unreservedUtxos(_ utxos: [UTXO]) -> [UTXO] {
        let now = Date()
        return KaPostsScheduledStore.filterReserved(utxos).filter { utxo in
            // A covenant-bound coin can only be spent under its covenant's rules: never in a
            // plain send, message or record. Nor one read from the REST API, which can't say (audit 2026-12-07-3 M6).
            guard utxo.isPlainSpendable else { return false }
            guard let until = reservedMessageOutpoints[outpointKey(utxo.outpoint)] else { return true }
            return until <= now
        }
    }

    /// After a plain send: its coins are reserved so neither the next send nor the next message
    /// picks them again, and the UTXO cache is dropped. With a `txId` and `changeScriptPubKey`
    /// (the chatting address), its outputs back there are offered to the next message the way a
    /// message's own change is.
    func recordPlainSend(_ tx: KaspaRpcTransaction, spent candidates: [UTXO], txId: String?, changeScriptPubKey: Data?) {
        // an address list read before this send has the old balance (2026-12-17)
        RecentSpendingList.value = nil
        let spentUtxos = spentMessageUtxos(from: tx, candidates: candidates)
        reserveMessageOutpoints(spentUtxos)
        consumePendingUtxos(spentUtxos)
        if let txId, let changeScriptPubKey {
            addPendingOutputs(from: tx, txId: txId, senderScriptPubKey: changeScriptPubKey)
        }
        invalidateUtxoCache()
    }

    /// Within this of the Review's fee a rebuilt send still goes out.
    static let reviewFeeMarginSompi: UInt64 = 1_000

    /// A send is built again at the swipe, from the coins of that moment. If they changed since
    /// the Review (a message spent one, a coin arrived) it can pick other coins and pay more,
    /// change too small to keep included: then nothing is sent and the Review shows the new fee.
    func checkFeeAgainstReview(_ tx: KaspaRpcTransaction, spending candidates: [UTXO], expectedFeeSompi: UInt64?) throws {
        guard let expectedFeeSompi else { return }
        let inputs = spentMessageUtxos(from: tx, candidates: candidates)
        guard inputs.count == tx.inputs.count else { return }
        let inTotal = inputs.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        let outTotal = tx.outputs.reduce(UInt64(0)) { $0.addingSaturated($1.value) }
        guard inTotal >= outTotal else { return }
        let fee = inTotal - outTotal
        if fee > expectedFeeSompi + Self.reviewFeeMarginSompi {
            AppLog.log("[ChatService] send would pay \(fee) sompi, the Review showed \(expectedFeeSompi): not sent")
            throw SendFeeChangedError(feeSompi: fee)
        }
    }

    /// Whether a send spending `spentOutpoints` leaves its source with nothing: every coin the node
    /// lists there (`listed`, unfiltered) is one of its inputs or one a send from this app already
    /// spent. A coin it doesn't spend (unconfirmed, an unripe mining reward, a kUSDT coin, one a
    /// scheduled KaPost holds) stays, so the source isn't empty. An empty listing knows nothing.
    /// Owner, 2026-12-01: a regular address's change goes to a new address only when the send
    /// empties it, and an emptied address is replaced by the one its change went to.
    func sendEmptiesSource(listed: [UTXO], spentOutpoints: Set<String>) -> Bool {
        guard !listed.isEmpty else { return false }
        let now = Date()
        return listed.allSatisfy { utxo in
            let key = outpointKey(utxo.outpoint)
            if spentOutpoints.contains(key) { return true }
            if let until = reservedMessageOutpoints[key], until > now { return true }
            return false
        }
    }

    func sendEmptiesSource(listed: [UTXO], transaction: KaspaRpcTransaction) -> Bool {
        sendEmptiesSource(listed: listed, spentOutpoints: Set(transaction.inputs.map { outpointKey($0.previousOutpoint) }))
    }

    /// A send from spending address `sourceIndex` was accepted and its change landed on the fresh
    /// slot `changeIndex`, for the account `owner` it was sent from. Emptied, the source is
    /// replaced by the new address (shown, named after it, the primary and Tips From moved;
    /// the source hidden: owner, 2026-12-01). Not emptied (a quantum source leaving coins past
    /// its cap), both stay shown; `primaryFollows` moves the primary anyway, and a quantum Tips
    /// From follows its key-revealing spend (M4). Cold Storage never comes here.
    /// `sourceAddress` and `spentOutpoints` (the send's inputs, "txid:index"): the source and the
    /// coins it spent, so the replacement reads the source once more and keeps it shown if Kaspa
    /// is still there (audit 2026-12-01-3 S3).
    func settleSpendingChange(from sourceIndex: Int, to changeIndex: Int, sourceEmptied: Bool,
                              owner: String?, primaryFollows: Bool = false,
                              sourceAddress: String? = nil, spentOutpoints: Set<String> = []) async {
        guard let owner, !owner.isEmpty else { return }
        if sourceEmptied {
            await WalletManager.shared.replaceSpendingAddress(sourceIndex, with: changeIndex, owner: owner,
                                                              oldAddress: sourceAddress, spentOutpoints: spentOutpoints)
            KaPostsTipSourceStore.shared.followChange(from: sourceIndex, to: changeIndex, owner: owner)
            return
        }
        await WalletManager.shared.revealSpendingAddress(at: changeIndex, owner: owner)
        if primaryFollows {
            await WalletManager.shared.setActiveSpendingAddress(changeIndex, owner: owner)
        }
        if WalletManager.isQuantumIndex(sourceIndex) {
            KaPostsTipSourceStore.shared.followChange(from: sourceIndex, to: changeIndex, owner: owner)
        }
    }

    /// Drops the 20-second UTXO cache: a send just spent some of what it holds.
    func invalidateUtxoCache() {
        cachedUtxos = []
        cachedUtxosTimestamp = nil
    }

    /// Sends a plain KAS transfer from a specific spending-chain address (Manage Addresses'
    /// per-row Withdraw action).
    ///
    /// For a NON-primary legacy index the change stays on the same address: that is a scoped,
    /// explicit single-address operation, and the row's own balance is what the user is
    /// managing. (A non-primary quantum source's change goes to a fresh slot, its key being
    /// revealed by the spend, but the primary stays where it is.) A legacy primary's change goes
    /// to a fresh slot only when the send empties it (owner, 2026-12-01: Manage Addresses only
    /// grows when you add an address); otherwise it stays on the address, primary and all. A
    /// source a send empties is replaced by its change's new address (`settleSpendingChange`):
    /// that address is shown, named after it and the primary if it was; the old one is hidden.
    /// `expectedFeeSompi` as in `sendWithdrawal`.
    /// `expectedAddress`: the address the caller shows for `index`. The send is acted on by
    /// index, so it refuses when that index is now another address (an account switched under
    /// the screen; audit 2026-11-28 L7, 2026-12-01 L1). Nil skips the check.
    func sendFromSpendingAddress(index: Int, toAddress: String, amountSompi: UInt64, manualUtxos: [UTXO]? = nil, extraFeeSompi: UInt64 = 0, expectedFeeSompi: UInt64? = nil, expectedAddress: String? = nil,
                                 isWatched: Bool = true) async throws -> String {
        // the account this send belongs to: what it writes after the network answers goes here,
        // even if another account is active by then (IOS-109)
        let owner = WalletManager.shared.currentWallet?.publicAddress
        guard amountSompi > 0 else {
            throw KasiaError.networkError("Amount must be greater than zero")
        }
        guard KaspaAddress.scriptPublicKey(from: toAddress) != nil else {
            throw KasiaError.invalidAddress
        }
        // the script ignores the prefix: a kaspatest: address on mainnet would pay real KAS
        if let reason = KaspaAddress.otherNetworkReason(toAddress) { throw KasiaError.networkError(reason) }
        // The same test the address field uses (checksum, prefix, version), here too: a
        // resolved .k / .kaspa name or any other caller reaches the send without that field.
        guard KaspaAddress.isValidOnActiveNetwork(toAddress) else { throw KasiaError.invalidAddress }
        guard let fromAddress = WalletManager.shared.spendingAddress(at: index),
              let privateKey = WalletManager.shared.spendingPrivateKey(at: index) else {
            throw KasiaError.keychainError("Could not derive this spending address")
        }
        if let expectedAddress, expectedAddress.lowercased() != fromAddress.lowercased() {
            throw KasiaError.networkError(AppLocalization.string("This address isn't part of the account you're signed in to."))
        }
        return try await enqueueOutgoingTxOperation {
            // The key above is the owner's; the change slot below comes from the account active
            // now. A queued send that starts after a switch would mix the two: refused, as
            // `sendPaymentInternal` refuses (audit 2026-12-01 L1).
            guard WalletManager.shared.currentWallet?.publicAddress == owner else {
                AppLog.log("[ChatService] Refused a queued spending-address send: the account changed")
                throw KasiaError.networkError(AppLocalization.string("Not sent: you switched accounts before this went out."))
            }
            guard WalletManager.shared.spendingAddress(at: index)?.lowercased() == fromAddress.lowercased() else {
                throw KasiaError.networkError(AppLocalization.string("This address isn't part of the account you're signed in to."))
            }
            // Picked inside the queue, as `sendPaymentInternal` does: two queued sends must not
            // both take the same fresh slot.
            // Fresh change index for a quantum source, or a legacy primary this send empties: past
            // the all-time max, so it has never been revealed, funded or offered (the same rule
            // `sendPaymentInternal` uses). Applied only after the node accepts the transaction, so
            // a failed send moves nothing. If the fresh address cannot be derived this instant, change stays put and
            // the primary stays put with it - rotating onto an address the change did not reach
            // would strand the funds behind a pointer. A self-send (the Compound action) moves
            // nothing out of the address, so it neither splits its consolidation onto a fresh
            // address nor rotates.
            var freshChangeIndex: Int?
            var changeAddress: String?
            // the fresh slot this send holds, released when it ends (revealed or not)
            var claimedSlot: (index: Int, address: String)?
            var target = toAddress
            let isSelfSend = toAddress.lowercased() == fromAddress.lowercased()
            let isPrimarySource = index == WalletManager.shared.currentSpendingAddressIndex
            let isQuantumSource = WalletManager.isQuantumIndex(index)
            // A quantum source's change must NEVER return to it - the spend reveals its key, and
            // change back would park funds on a revealed address (KIP-22). A legacy primary's
            // change goes to a fresh quantum slot only when the send empties it (owner,
            // 2026-12-01: decided once the coins are known, below). A legacy self-send
            // (Compound) still consolidates into the address itself; a quantum one moves to a
            // fresh quantum slot (below).
            if !isSelfSend, isQuantumSource {
                // for `owner`, refused after a switch (audit 2026-12-01-3 S1)
                guard let slot = try await WalletManager.shared.claimFreshChangeSlot(owner: owner) else {
                    // never change back onto the key this spend reveals (IOS-104)
                    throw KasiaError.keychainError(AppLocalization.string("Couldn't prepare the next address. Try again."))
                }
                claimedSlot = slot
                freshChangeIndex = slot.index
                changeAddress = slot.address
            } else if isSelfSend, isQuantumSource {
                // Compound of a quantum address: the spend puts its key on chain, so the coins
                // move to a fresh quantum slot instead of back onto it (audit 2026-12-01 M2, as
                // Cold Storage's compound). Same script length, so the Review's fee holds.
                guard let slot = try await WalletManager.shared.claimFreshChangeSlot(owner: owner) else {
                    throw KasiaError.keychainError(AppLocalization.string("Couldn't prepare the next address. Try again."))
                }
                claimedSlot = slot
                freshChangeIndex = slot.index
                changeAddress = slot.address
                target = slot.address
            }
            // the change slot stays off payment requests until this send ends
            defer { WalletManager.shared.releaseFreshChange(claimedSlot?.address) }

            let rpcManager = NodePoolService.shared
            let settings = self.currentSettings

            if !rpcManager.isConnected {
                try await rpcManager.connect(network: settings.networkType)
            }

            let utxos = try await rpcManager.getUtxosByAddresses([fromAddress])
            // only the backup server answered: say so, not that the coins are missing (audit 2026-12-08 L14)
            try self.requireNodeAnswer(utxos, for: [fromAddress])
            // Spendable = non-coinbase + matured coinbase (mining rewards). The old `!isCoinbase`
            // gate dropped every coinbase UTXO, which is why compounding/withdrawing a mining
            // address failed with a bare "No spendable UTXOs".
            let vds = await self.resolveVirtualDaaScore(nil, utxos: utxos)
            var spendable = self.unreservedUtxos(ChatService.spendableUtxos(utxos, virtualDaaScore: vds))
            if spendable.isEmpty, let manualUtxos, !manualUtxos.isEmpty {
                // The fresh fetch came back empty (transient pool/node condition) but the caller
                // pinned an explicit set (e.g. a compound chunk) - fall back to it; the node will
                // reject any of those inputs that were actually already spent. Never a coin this
                // app just spent or a scheduled post holds (audit 2026-12-07 L18).
                spendable = self.unreservedUtxos(ChatService.spendableUtxos(manualUtxos, virtualDaaScore: vds))
            }
            guard !spendable.isEmpty else {
                if let unknown = ChatService.unknownDaaScoreError(utxos, virtualDaaScore: vds) { throw unknown }
                throw KasiaError.networkError(AppLocalization.string("No spendable UTXOs available"))
            }

            // Coin control passes back whichever UTXOs the user picked in the picker sheet,
            // which may be stale by the time the send actually fires (spent by another device,
            // aged out, etc.) - re-resolve by outpoint against the fresh `spendable` fetch above
            // rather than trusting the picker's snapshot outright.
            var resolvedManualUtxos: [UTXO]?
            // (a quantum source spends every coin, so its picks don't matter: below)
            if !isQuantumSource, let manualUtxos, !manualUtxos.isEmpty {
                func outpointKey(_ utxo: UTXO) -> String { "\(utxo.outpoint.transactionId):\(utxo.outpoint.index)" }
                let spendableByOutpoint = Dictionary(spendable.map { (outpointKey($0), $0) }, uniquingKeysWith: { first, _ in first })
                let resolved = manualUtxos.compactMap { spendableByOutpoint[outpointKey($0)] }
                guard !resolved.isEmpty else {
                    throw KasiaError.networkError("Selected UTXOs are no longer available - please reselect")
                }
                resolvedManualUtxos = resolved
            }

            var senderRedeemScript: Data?
            if isQuantumSource {
                guard let redeem = WalletManager.shared.quantumRedeemScript(at: index) else {
                    throw KasiaError.keychainError("Could not derive the quantum address's key")
                }
                senderRedeemScript = redeem
                // Every coin goes, up to one transaction's cap: a coin left here would sit
                // behind the key this spend makes public (M2). Coin control has no say, as in
                // Cold Storage; the Review prices the same set (`estimateSpendingAddressWithdrawalFee`).
                // Mining rewards only as the builder takes them (mature, with a DAA score): the
                // rest are counted on the Review, not quietly dropped (L2).
                resolvedManualUtxos = Self.quantumSendSet(self.unreservedUtxos(utxos), virtualDaaScore: vds).coins
            }
            func buildTransfer(change: String?) throws -> KaspaRpcTransaction {
                try KasiaTransactionBuilder.buildPlainTransferTx(
                    from: fromAddress,
                    to: target,
                    amount: amountSompi,
                    senderPrivateKey: privateKey,
                    utxos: spendable,
                    manualUtxos: resolvedManualUtxos,
                    extraFeeSompi: extraFeeSompi,
                    changeAddress: change,
                    virtualDaaScore: vds,
                    senderRedeemScript: senderRedeemScript
                )
            }
            var tx = try buildTransfer(change: changeAddress)
            // A legacy primary's change goes to a fresh slot only when this send empties it; the
            // fresh address then takes its place (owner, 2026-12-01). Otherwise the change stays
            // on the address, and so does the primary. The Review priced the same choice
            // (`estimateSpendingAddressWithdrawalFee`).
            // The claim comes after the coin reads' awaits: it's for `owner`, the account whose
            // key signs, and refuses (nothing sent) when another is active by now (audit
            // 2026-12-01-3 S1).
            if !isSelfSend, !isQuantumSource, isPrimarySource, tx.pays(to: fromAddress),
               self.sendEmptiesSource(listed: utxos, transaction: tx),
               let slot = try await WalletManager.shared.claimFreshChangeSlot(owner: owner) {
                claimedSlot = slot
                if let rebuilt = try? buildTransfer(change: slot.address) {
                    tx = rebuilt
                    freshChangeIndex = slot.index
                    changeAddress = slot.address
                }
            }
            let sourceEmptied = self.sendEmptiesSource(listed: utxos, transaction: tx)

            try self.checkFeeAgainstReview(tx, spending: spendable, expectedFeeSompi: expectedFeeSompi)
            // A send with no change (Max) leaves the fresh slot unrevealed and the primary where
            // it is: no empty quantum address appears (owner, 2026-11-30).
            if let changeAddress, !tx.pays(to: changeAddress) { freshChangeIndex = nil }
            // and once more after the waits since: nothing goes out for an account that was left (audit 2026-12-28)
            guard WalletManager.shared.currentWallet?.publicAddress == owner else {
                throw KasiaError.networkError(AppLocalization.string("Not sent: you switched accounts before this went out."))
            }
            AppLog.log("[ChatService] Submitting spending-address withdrawal via RPC manager...")
            let txId: String
            let endpoint: String
            do {
                // a self-send (Compound) moves nothing out, so its coins don't steer the next pick (L3)
                (txId, endpoint) = try await rpcManager.submitTransaction(tx, allowOrphan: false, escalateOrphan: false,
                                                                          marksUnknownOutcome: !isSelfSend)
            } catch let unknown as SendOutcomeUnknownError {
                // It may have landed: its change may be on the fresh address, and its key on chain.
                if WalletManager.isQuantumIndex(index) {
                    WalletManager.shared.markQuantumAddressSpent(fromAddress, owner: owner)
                }
                // watched but hidden until it holds Kaspa: nothing is replaced on an unknown outcome
                if let freshChangeIndex {
                    await WalletManager.shared.revealSpendingAddress(at: freshChangeIndex, owner: owner, shown: false)
                }
                throw unknown
            }
            AppLog.log("[ChatService] Spending-address withdrawal submitted: \(txId.prefix(12))… via \(endpoint)")
            // its coins stay out of the next send from this address until the spend is in a block;
            // nothing here is offered to messages, which only spend the chatting address
            self.recordPlainSend(tx, spent: spendable, txId: nil, changeScriptPubKey: nil)
            if isWatched, let owner {
                SlowSends.shared.watch(tx, txId: txId, spent: spendable + (resolvedManualUtxos ?? []), sources: [fromAddress: index], owner: owner, recipient: target)
            }
            if WalletManager.isQuantumIndex(index) {
                // the spend put this address's key on chain for good (self-sends included)
                WalletManager.shared.markQuantumAddressSpent(fromAddress, owner: owner)
            }
            if let freshChangeIndex {
                // The primary follows its change onto the fresh address (Manage Addresses listens
                // and moves its star at once); an emptied source is replaced by it.
                await self.settleSpendingChange(from: index, to: freshChangeIndex, sourceEmptied: sourceEmptied,
                                                owner: owner, primaryFollows: isPrimarySource,
                                                sourceAddress: fromAddress,
                                                spentOutpoints: Set(tx.inputs.map { self.outpointKey($0.previousOutpoint) }))
            }
            return txId
        }
    }

    /// Kaspa coinbase (mining-reward) maturity, in DAA-score units: a coinbase UTXO is only
    /// spendable once `blockDaaScore + coinbaseMaturity < virtualDaaScore`. Matches Kaspa consensus
    /// and Kaspium (which uses the same 1000).
    static let coinbaseMaturity: UInt64 = 1000

    /// Filters a UTXO set to what's actually spendable *right now*. Non-coinbase UTXOs always are;
    /// coinbase (mining rewards) only once matured against `virtualDaaScore`. When the score is
    /// unknown (nil) coinbase is included and the node arbitrates - better than silently hiding a
    /// mining balance. This is why an address full of coinbase UTXOs used to fail every send/
    /// compound with a bare "No spendable UTXOs" (the old `!isCoinbase` filter dropped them all).
    static func spendableUtxos(_ utxos: [UTXO], virtualDaaScore: UInt64?) -> [UTXO] {
        utxos.filter { utxo in
            guard utxo.isCoinbase else { return true }
            // No DAA score: a mining reward can't be shown mature, so it's out, as the builder's own rule
            // (`KasiaTransactionBuilder.spendableForBuild`): Max, the chunks and the send all agree (audit 2026-12-10-6 MO6).
            guard let vds = virtualDaaScore else { return false }
            // overflow (a nonsense DAA score from a node) counts as not yet mature
            let (matureAt, overflow) = utxo.blockDaaScore.addingReportingOverflow(coinbaseMaturity)
            return !overflow && matureAt < vds
        }
    }

    /// Resolves the virtual DAA score needed for coinbase-maturity checks, fetching it from the
    /// pool only when it matters (the UTXO set actually contains coinbase). Non-mining addresses
    /// - the common case - never pay for a network round trip.
    func resolveVirtualDaaScore(_ provided: UInt64?, utxos: [UTXO]) async -> UInt64? {
        if let provided { return provided }
        guard utxos.contains(where: { $0.isCoinbase }) else { return nil }
        return await NodePoolService.shared.currentVirtualDaaScore()
    }

    /// Why nothing is spendable when mining rewards were left out only because the network's progress
    /// (the DAA score) couldn't be read, not because they're unripe (audit 2026-12-10-7 L7). nil otherwise.
    static func unknownDaaScoreError(_ utxos: [UTXO], virtualDaaScore: UInt64?) -> KasiaError? {
        guard virtualDaaScore == nil, utxos.contains(where: { $0.isCoinbase }) else { return nil }
        return KasiaError.networkError(AppLocalization.string("Couldn't read the network's progress. Try again in a moment."))
    }

    /// The largest set of UTXOs that fit in a single mass-safe transaction (up to
    /// `KasiaTransactionBuilder.maxInputsPerTransaction`, largest-first), plus the max self-send
    /// amount for exactly that set. Kaspa caps a transaction's mass (~89 inputs), so the compound
    /// UI's "Max" uses this to reflect *one transaction's worth* of consolidatable value instead of
    /// the whole (over-mass) balance - the user consolidates that chunk, then repeats to reduce
    /// further. Returns the chunk so the send spends exactly those inputs.
    func maxConsolidatableChunk(index: Int, extraFeeSompi: UInt64 = 0, availableUtxos: [UTXO] = []) async throws -> (amountSompi: UInt64, utxos: [UTXO]) {
        guard let fromAddress = WalletManager.shared.spendingAddress(at: index) else {
            throw KasiaError.keychainError("Could not derive this spending address")
        }
        // Prefer the UTXOs the caller already loaded for this address (exactly what the user sees
        // in the list) so the estimate never depends on a second pooled fetch that can transiently
        // come back empty while the first succeeded. Only fetch (with one retry) if none supplied.
        var utxos = availableUtxos
        if utxos.isEmpty {
            let rpcManager = NodePoolService.shared
            if !rpcManager.isConnected {
                try await rpcManager.connect(network: currentSettings.networkType)
            }
            utxos = try await rpcManager.getUtxosByAddresses([fromAddress])
            // only the backup server answered: say so, not that the coins are missing (audit 2026-12-08 L14)
            try requireNodeAnswer(utxos, for: [fromAddress])
            if utxos.isEmpty {
                utxos = try await rpcManager.getUtxosByAddresses([fromAddress])
                // only the backup server answered: say so, not that the coins are missing (audit 2026-12-08 L14)
                try requireNodeAnswer(utxos, for: [fromAddress])
            }
        }
        // Spendable = non-coinbase (always) + matured coinbase. A pure `!isCoinbase` gate is what
        // broke compounding on mining-reward addresses: it dropped every one of their coinbase
        // UTXOs. Fetch the virtual DAA score only when coinbase is actually present.
        let virtualDaaScore = await resolveVirtualDaaScore(nil, utxos: utxos)
        // only the backup server answered: say so, never "No spendable UTXOs" (audit 2026-12-08-2 L17)
        try requireNodeAnswer(utxos, for: [fromAddress])
        let spendable = unreservedUtxos(ChatService.spendableUtxos(utxos, virtualDaaScore: virtualDaaScore))
        guard !spendable.isEmpty else {
            if let unknown = ChatService.unknownDaaScoreError(utxos, virtualDaaScore: virtualDaaScore) { throw unknown }
            if utxos.contains(where: { $0.isCoinbase }) {
                throw KasiaError.networkError("These are mining (coinbase) rewards that haven't matured yet. Each becomes spendable a short time (about 1–2 minutes) after it's mined - try again shortly.")
            }
            throw KasiaError.networkError(AppLocalization.string("No spendable UTXOs available"))
        }
        // Largest-first, capped to what fits one transaction's mass. A quantum source's chunk is
        // the set its send spends (`quantumSourceCoins`, M2), so the two agree.
        let chunk = WalletManager.isQuantumIndex(index)
            ? KasiaTransactionBuilder.quantumSourceCoins(spendable)
            : Array(spendable.sorted { $0.amount > $1.amount }.prefix(KasiaTransactionBuilder.maxInputsPerTransaction))
        let amount = try await estimateMaxSpendingAddressAmount(index: index, toAddress: fromAddress, manualUtxos: chunk, extraFeeSompi: extraFeeSompi, availableUtxos: utxos, virtualDaaScore: virtualDaaScore).amountSompi
        return (amount, chunk)
    }

    /// Estimates the total fee for a spending-address withdrawal. Calls NodePoolService
    /// directly rather than fetchUtxosWithFallback, whose single-address UTXO cache would
    /// return the wrong address's data when estimating for anything but the identity address.
    func estimateSpendingAddressWithdrawalFee(index: Int, toAddress: String, amountSompi: UInt64, manualUtxos: [UTXO]? = nil, extraFeeSompi: UInt64 = 0, availableUtxos: [UTXO] = [], virtualDaaScore: UInt64? = nil) async throws -> SendFeeEstimate {
        guard amountSompi > 0 else { throw KasiaError.networkError("Amount is zero") }
        guard let fromAddress = WalletManager.shared.spendingAddress(at: index) else {
            throw KasiaError.keychainError("Could not derive this spending address")
        }
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: fromAddress),
              let recipientScriptPubKey = KaspaAddress.scriptPublicKey(from: toAddress) else {
            throw KasiaError.invalidAddress
        }

        let utxos = availableUtxos.isEmpty ? try await NodePoolService.shared.getUtxosByAddresses([fromAddress]) : availableUtxos
        let vds = await resolveVirtualDaaScore(virtualDaaScore, utxos: utxos)
        // the send leaves out coins just spent, so the estimate does too
        // only the backup server answered: say so, never "No spendable UTXOs" (audit 2026-12-08-2 L17)
        try requireNodeAnswer(utxos, for: [fromAddress])
        let spendable = unreservedUtxos(ChatService.spendableUtxos(utxos, virtualDaaScore: vds))
        guard !spendable.isEmpty else {
            if let unknown = ChatService.unknownDaaScoreError(utxos, virtualDaaScore: vds) { throw unknown }
            throw KasiaError.networkError("No spendable UTXOs")
        }
        // A quantum source spends every coin it can, whatever coin control says (M2): priced
        // on that set, and the coins it leaves (past the cap, or unripe mining rewards, L2) are
        // named on the Review.
        let quantumSet = WalletManager.isQuantumIndex(index) ? Self.quantumSendSet(unreservedUtxos(utxos), virtualDaaScore: vds) : nil
        let quantumCoins = quantumSet?.coins
        let resolvedManualUtxos = try quantumCoins ?? resolveReviewSelection(manualUtxos, against: spendable)

        func priced(change changeScriptPubKey: Data) throws -> SendFeeEstimate {
            try KasiaTransactionBuilder.estimatePlainTransferFee(
                utxos: spendable,
                amount: amountSompi,
                recipientScriptPubKey: recipientScriptPubKey,
                senderScriptPubKey: changeScriptPubKey,
                manualUtxos: resolvedManualUtxos,
                extraFeeSompi: extraFeeSompi,
                virtualDaaScore: vds,
                signatureScriptSize: WalletManager.isQuantumIndex(index)
                    ? KasiaTransactionBuilder.kip22SignatureScriptSize : 66
            )
        }
        // Change is priced at the script the send will put it on (`sendFromSpendingAddress`): a
        // legacy primary's goes to a fresh quantum slot only when the send empties it (owner,
        // 2026-12-01), a byte longer than its own P2PK, which costs more than
        // `reviewFeeMarginSompi` and had every such send refused at the swipe. Otherwise, or with
        // no slot derivable, the change stays on the source, and so does this.
        var estimate = try priced(change: senderScriptPubKey)
        if toAddress.lowercased() != fromAddress.lowercased(), !WalletManager.isQuantumIndex(index),
           index == WalletManager.shared.currentSpendingAddressIndex,
           sendEmptiesSource(listed: utxos, spentOutpoints: estimate.spentOutpoints),
           let slotAddress = WalletManager.shared.spendingAddress(at: WalletManager.shared.nextFreshQuantumIndex()),
           let slotScript = KaspaAddress.scriptPublicKey(from: slotAddress),
           let toFreshSlot = try? priced(change: slotScript) {
            estimate = toFreshSlot
        }
        if let quantumSet { estimate.coinsLeftBehind = quantumSet.leftBehind }
        return estimate
    }

    /// Maximum sendable amount from a specific spending address (balance minus the send-all
    /// fee, no change output). With coin control active (`manualUtxos` non-empty and still
    /// resolvable), "max" means max spendable from just the selected UTXOs, not the whole
    /// address - same semantics `KasiaTransactionBuilder.estimateSendAllFee` already applies.
    /// `cappedAtInputLimit` as in `estimateMaxWithdrawalAmount`.
    func estimateMaxSpendingAddressAmount(index: Int, toAddress: String, manualUtxos: [UTXO]? = nil, extraFeeSompi: UInt64 = 0, availableUtxos: [UTXO] = [], virtualDaaScore: UInt64? = nil) async throws -> (amountSompi: UInt64, cappedAtInputLimit: Bool) {
        guard let fromAddress = WalletManager.shared.spendingAddress(at: index) else {
            throw KasiaError.keychainError("Could not derive this spending address")
        }
        guard let recipientScriptPubKey = KaspaAddress.scriptPublicKey(from: toAddress),
              let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: fromAddress) else {
            throw KasiaError.invalidAddress
        }

        let utxos = availableUtxos.isEmpty ? try await NodePoolService.shared.getUtxosByAddresses([fromAddress]) : availableUtxos
        let vds = await resolveVirtualDaaScore(virtualDaaScore, utxos: utxos)
        // the send leaves out coins just spent, so the estimate does too
        // only the backup server answered: say so, never "No spendable UTXOs" (audit 2026-12-08-2 L17)
        try requireNodeAnswer(utxos, for: [fromAddress])
        let spendable = unreservedUtxos(ChatService.spendableUtxos(utxos, virtualDaaScore: vds))
        guard !spendable.isEmpty else {
            if let unknown = ChatService.unknownDaaScoreError(utxos, virtualDaaScore: vds) { throw unknown }
            throw KasiaError.networkError("No spendable UTXOs")
        }
        // a quantum source's Max is over the coins its send spends (M2, L2)
        let quantumSet = WalletManager.isQuantumIndex(index) ? Self.quantumSendSet(unreservedUtxos(utxos), virtualDaaScore: vds) : nil
        let quantumCoins = quantumSet?.coins
        let resolvedManualUtxos = try quantumCoins ?? resolveReviewSelection(manualUtxos, against: spendable)
        // more coins than one transaction can spend: Max is what its largest coins can send
        let chunk = resolvedManualUtxos == nil ? Self.oneTransactionChunk(spendable) : nil
        let maxSet = resolvedManualUtxos ?? chunk ?? spendable

        let totalBalance = try maxSet.totalAmount()

        let fee = KasiaTransactionBuilder.estimateSendAllFee(
            utxos: maxSet,
            payload: Data(),
            recipientScriptPubKey: recipientScriptPubKey,
            senderScriptPubKey: senderScriptPubKey,
            extraFeeSompi: extraFeeSompi,
            virtualDaaScore: vds,
            signatureScriptSize: WalletManager.isQuantumIndex(index)
                ? KasiaTransactionBuilder.kip22SignatureScriptSize : 66
        )

        guard totalBalance > fee else {
            throw KasiaError.networkError("Balance too low to cover fee")
        }

        let quantumCapped = (quantumSet?.leftBehind ?? 0) > 0
        return (totalBalance - fee, chunk != nil || quantumCapped)
    }

    /// Re-resolves a coin-control selection by outpoint against a freshly-fetched spendable
    /// list, since the selection may be stale by the time a fee/max preview or the actual send
    /// runs (spent by another device, aged out, etc.). Returns nil (fall back to automatic
    /// selection) if nothing manual was passed, or if every previously-selected UTXO is gone -
    /// callers that need to distinguish "gone" from "never selected" (i.e. the actual send,
    /// where silently falling back to automatic would spend UTXOs the user didn't choose) do
    /// their own stricter check instead of using this helper - see `sendFromSpendingAddress`.
    /// Coin control for a Review's fee or Max: the picked coins that are still spendable, nil for
    /// automatic. When none of the picked coins are left it throws the send's own error, rather
    /// than estimating automatic selection for a send that would then refuse to go.
    private func resolveReviewSelection(_ manualUtxos: [UTXO]?, against spendable: [UTXO]) throws -> [UTXO]? {
        guard let manualUtxos, !manualUtxos.isEmpty else { return nil }
        guard let resolved = resolveManualUtxos(manualUtxos, against: spendable) else {
            throw KasiaError.networkError("Selected UTXOs are no longer available - please reselect")
        }
        return resolved
    }

    private func resolveManualUtxos(_ manualUtxos: [UTXO]?, against spendable: [UTXO]) -> [UTXO]? {
        guard let manualUtxos, !manualUtxos.isEmpty else { return nil }
        func outpointKey(_ utxo: UTXO) -> String { "\(utxo.outpoint.transactionId):\(utxo.outpoint.index)" }
        let spendableByOutpoint = Dictionary(spendable.map { (outpointKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        let resolved = manualUtxos.compactMap { spendableByOutpoint[outpointKey($0)] }
        return resolved.isEmpty ? nil : resolved
    }

    /// Whether an address has ever appeared in a transaction, independent of its current
    /// balance (a swept-to-zero address still counts as used) — powers the "Used"/"Unused"
    /// badge in Manage Addresses. A transaction-count lookup, not a balance check.
    ///
    /// "Used" is MONOTONIC and address-intrinsic: once true it can never become false again,
    /// so positive answers are cached persistently and answered without a network round-trip
    /// forever after. Negative ("unused") answers are cached ONLY for this process's lifetime
    /// (`sessionUnusedAddresses`) — an unused address can become used at any moment, but only
    /// via our own sends or an external deposit, and a deposit means a nonzero balance, which
    /// every list load short-circuits to "used" before consulting any cache. Never persisted
    /// across launches. This is what makes Manage Addresses / Address Visibility (and cold
    /// storage discovery, which shares this primitive) open instantly instead of re-deriving
    /// used-ness over the network every time.
    /// The old global list, moved once into the first account that loads it (audit 2026-12-10-3 L17).
    private static let usedAddressCacheKey = "kachat_used_addresses_v1"
    /// Per account (audit 2026-12-10-3 L17): it was one global list, never pruned, that outlived
    /// Delete Account.
    private static func usedAddressKey(for account: String) -> String { "\(usedAddressCacheKey)_\(account)" }
    /// The newest this many are kept (audit 2026-12-10-3 L17).
    private static let usedAddressCacheCap = 20_000
    /// The account whose list is in memory.
    private static var usedAddressOwner: String?
    /// Session-only memory of CONFIRMED-unused probe results. In-memory by design: it must
    /// die with the process so a stale "unused" can never survive into a later launch.
    private static var sessionUnusedAddresses: Set<String> = []
    /// The persisted "used" list, read once into memory (audit 2026-11-28 M11: every row of an
    /// address list bridged and scanned the whole array, and every "used" rewrote it).
    private static var usedAddressList: [String]?
    private static var usedAddressSet: Set<String> = []
    private static var usedAddressSave: Task<Void, Never>?

    private static func loadUsedAddressesIfNeeded() {
        let owner = WalletManager.shared.currentWallet?.publicAddress ?? ""
        guard usedAddressList == nil || usedAddressOwner != owner else { return }
        // Another account's list still waiting to be written goes to its own key first.
        flushUsedAddressSave()
        let defaults = UserDefaults.standard
        var stored = owner.isEmpty ? [] : defaults.array(forKey: usedAddressKey(for: owner)) as? [String] ?? []
        if !owner.isEmpty, let legacy = defaults.array(forKey: usedAddressCacheKey) as? [String] {
            // once: the old global list joins this account's (audit 2026-12-10-3 L17)
            let known = Set(stored)
            stored.append(contentsOf: legacy.filter { !known.contains($0) })
            if stored.count > usedAddressCacheCap { stored.removeFirst(stored.count - usedAddressCacheCap) }
            defaults.set(stored, forKey: usedAddressKey(for: owner))
            defaults.removeObject(forKey: usedAddressCacheKey)
        }
        usedAddressOwner = owner
        usedAddressList = stored
        usedAddressSet = Set(stored)
    }

    /// Writes the list in memory now, under the account it belongs to.
    private static func flushUsedAddressSave() {
        guard let pending = usedAddressSave else { return }
        pending.cancel()
        usedAddressSave = nil
        if let owner = usedAddressOwner, !owner.isEmpty, let list = usedAddressList {
            UserDefaults.standard.set(list, forKey: usedAddressKey(for: owner))
        }
    }

    /// One write for any number of addresses marked within a second.
    private static func scheduleUsedAddressSave() {
        guard usedAddressSave == nil, let owner = usedAddressOwner, !owner.isEmpty else { return }
        usedAddressSave = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            usedAddressSave = nil
            // only while that account's list is still the one in memory
            if usedAddressOwner == owner, let list = usedAddressList {
                UserDefaults.standard.set(list, forKey: usedAddressKey(for: owner))
            }
        }
    }

    /// Delete Account: the account's used-address list, on disk and in memory (audit 2026-12-10-3 L17).
    func removeUsedAddressCache(for account: String) {
        if Self.usedAddressOwner == account {
            Self.usedAddressSave?.cancel()
            Self.usedAddressSave = nil
            Self.usedAddressList = nil
            Self.usedAddressSet = []
            Self.usedAddressOwner = nil
        }
        UserDefaults.standard.removeObject(forKey: Self.usedAddressKey(for: account))
    }

    /// Cache-only, synchronous view of used-ness: `true` = persistently confirmed used,
    /// `false` = confirmed unused earlier THIS session, `nil` = no cached answer (a network
    /// probe is needed). Lets list loads label rows on the first frame without a round-trip.
    func cachedSpendingAddressUsedState(_ address: String) -> Bool? {
        Self.loadUsedAddressesIfNeeded()
        if Self.usedAddressSet.contains(address) { return true }
        if Self.sessionUnusedAddresses.contains(address) { return false }
        return nil
    }

    /// Marks an address confirmed-used without a probe — e.g. it holds a balance right now,
    /// which proves history. "Used" is monotonic, so persisting this is always safe and makes
    /// every future launch answer instantly even after the balance is swept back to zero.
    func markSpendingAddressUsed(_ address: String) {
        Self.sessionUnusedAddresses.remove(address)
        Self.loadUsedAddressesIfNeeded()
        guard !Self.usedAddressSet.contains(address) else { return }
        Self.usedAddressSet.insert(address)
        Self.usedAddressList?.append(address)
        if let count = Self.usedAddressList?.count, count > Self.usedAddressCacheCap {
            // the oldest go first (audit 2026-12-10-3 L17)
            let dropped = Self.usedAddressList?.prefix(count - Self.usedAddressCacheCap) ?? []
            Self.usedAddressSet.subtract(dropped)
            Self.usedAddressList?.removeFirst(count - Self.usedAddressCacheCap)
        }
        Self.scheduleUsedAddressSave()
    }

    /// Whether a spending address has been used: `true` = confirmed used (cached or a
    /// successful count lookup found history), `false` = CONFIRMED unused (the REST probe
    /// succeeded and the count is genuinely zero), `nil` = the probe FAILED (network error,
    /// non-2xx, decode failure) so used-ness is unknown right now. Callers that make
    /// decisions off "unused" (the Generate recyclers, the Used/Unused badge) must treat `nil`
    /// as "don't know" - never as "unused" - so a rate-limited or offline probe can't recycle
    /// or mislabel an address that actually has history.
    ///
    /// The network probe is `GET /addresses/{address}/transactions-count` — a one-integer JSON
    /// body ({"total": N}, ~14 bytes) instead of the old `full-transactions?limit=1&
    /// resolve_previous_outpoints=light`, which made the server assemble (and us download and
    /// decode) an entire transaction with resolved outpoints just to answer a yes/no question.
    /// A short per-request timeout keeps a hung host from pinning a sweep's concurrency slot.
    ///
    /// `skipSessionCache`: ask the network even when this session saw the address unused, for a
    /// decision that must not rest on a stale "unused" (a quantum change address that may have
    /// been used since). A persisted "used" still answers at once: used never goes back.
    func spendingAddressUsedState(_ address: String, skipSessionCache: Bool = false) async -> Bool? {
        if let cached = cachedSpendingAddressUsedState(address), cached || !skipSessionCache { return cached }
        guard let url = kaspaRestURL(path: "/addresses/\(address)/transactions-count") else { return nil }
        return await readUsedState(of: address, from: url, timeout: 8)
    }

    private func readUsedState(of address: String, from url: URL, timeout: TimeInterval) async -> Bool? {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                return nil
            }
            let count = try JSONDecoder().decode(KaspaAddressTransactionsCountResponse.self, from: data)
            let used = count.total > 0
            if used {
                markSpendingAddressUsed(address)
            } else {
                Self.sessionUnusedAddresses.insert(address)
            }
            return used
        } catch {
            return nil
        }
    }

    /// For an address about to be handed out as a fresh one: the history says whether it was ever used, and a node whether it holds anything
    /// now. The history alone can be behind, or not go back far enough, and another phone with the same words may have used it (2026-12-17).
    ///
    /// One slow or refused answer used to be the end of it: "Couldn't reach the network" on a Fresh Address (owner, 2026-12-25). So it's
    /// asked again, of the Explorer's server too when K's own address is the one set (never past a server someone chose).
    /// `nodeIsEnough`: with no history to be had, a node saying the address is empty counts as fresh.
    func freshAddressUsedState(_ address: String, skipSessionCache: Bool = false, nodeIsEnough: Bool = false) async -> Bool? {
        var used: Bool?
        if let cached = cachedSpendingAddressUsedState(address), cached || !skipSessionCache {
            used = cached
        } else {
            let path = "/addresses/\(address)/transactions-count"
            let own = kaspaRestURL(path: path)
            let settings = currentSettings
            let isBuiltIn = settings.kaspaRestAPIURL == AppSettings.defaultKaspaRestURL(for: settings.networkType)
            let other = isBuiltIn ? URL(string: ExplorerAPI.baseURL + path) : own
            for (url, timeout) in [(own, 5.0), (other, 5.0), (own, 4.0)] {
                guard let url, !Task.isCancelled else { break }
                used = await readUsedState(of: address, from: url, timeout: timeout)
                if used != nil { break }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        guard used != true, let coins = try? await nodeAnsweredUtxos([address]) else { return used }
        guard coins.isEmpty else {
            markSpendingAddressUsed(address)
            return true
        }
        return used ?? (nodeIsEnough ? false : nil)
    }

    /// `wrapReply: false` sizes the content exactly as given: a long voice note's parts never
    /// carry the reply envelope (`sendVoiceNoteParts`).
    func estimateMessageFee(to contact: Contact, content: String, feeOverride: UInt64? = nil, wrapReply: Bool = true) async throws -> UInt64 {
        if let feeOverride { return feeOverride }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KasiaError.networkError("Message is empty")
        }

        guard let wallet = WalletManager.shared.currentWallet else {
            throw KasiaError.walletNotFound
        }

        guard let recipientPublicKey = KaspaAddress.publicKey(from: contact.address) else {
            throw KasiaError.invalidAddress
        }

        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: wallet.publicAddress) else {
            throw KasiaError.invalidAddress
        }

        let privateKey = WalletManager.shared.getPrivateKey()
        if let privateKey {
            ensureRoutingState(for: contact.address, privateKey: privateKey)
        }
        let alias = outgoingAlias(for: contact.address)
        // Account for the reply envelope's extra bytes, matching the wrapping `sendMessage` does.
        let estimatedContent: String
        if wrapReply, let reply = reply(in: contact.address) {
            let preview = MessageReplyCodec.previewText(for: reply.content)
            estimatedContent = MessageReplyCodec.encode(
                replyToId: reply.txId,
                replyToSender: reply.senderAddress,
                replyToPreview: preview,
                text: trimmed
            )
        } else {
            estimatedContent = trimmed
        }
        // Detached: ECDH + AEAD payload building is pure CPU work, and this whole method runs
        // on the main actor on a 200ms debounce while the user is TYPING — doing the crypto
        // inline was measurable keystroke lag on older devices.
        let payload = try await Task.detached(priority: .userInitiated) {
            try KasiaTransactionBuilder.buildContextualMessagePayload(
                alias: alias,
                message: estimatedContent,
                recipientPublicKey: recipientPublicKey
            )
        }.value

        // Use fallback method - doesn't require gRPC connection
        let utxos = try await fetchUtxosWithFallback(for: wallet.publicAddress)

        // only the backup server answered: say so, never "No spendable UTXOs" (audit 2026-12-08-2 L17)
        try requireNodeAnswer(utxos, for: [wallet.publicAddress])
        let availableUtxos = prepareMessageUtxos(confirmed: utxos)
        guard !availableUtxos.isEmpty else {
            throw KasiaError.networkError("No spendable UTXOs")
        }

        guard let privateKey else {
            return KasiaTransactionBuilder.estimateContextualMessageFee(
                payload: payload,
                inputCount: 1,
                senderScriptPubKey: senderScriptPubKey
            )
        }

        let estimateFeeFromBuiltTx: (KaspaRpcTransaction, [UTXO]) -> UInt64 = { transaction, candidates in
            let spent = self.spentMessageUtxos(from: transaction, candidates: candidates)
            let totalInputSompi = spent.reduce(UInt64(0)) { partial, utxo in
                self.addSompiSafely(partial, utxo.amount)
            }
            let totalOutputSompi = transaction.outputs.reduce(UInt64(0)) { partial, output in
                self.addSompiSafely(partial, output.value)
            }
            return totalInputSompi > totalOutputSompi
                ? totalInputSompi - totalOutputSompi
                : 0
        }

        // Detached for the same reason: this fully builds AND Schnorr-signs a transaction.
        let walletAddress = wallet.publicAddress
        let contactAddress = contact.address
        // the setup this text would carry is in its price too, about 0.003 KAS once per chat (audit 2027-01-01)
        let setupOffer = quantumSafeSetupOffer(for: contactAddress, content: trimmed, messageType: .contextual)
        let buildPriced: @Sendable ([UTXO]) throws -> KaspaRpcTransaction = { candidates in
            let build = {
                try KasiaTransactionBuilder.buildContextualMessageTx(
                    from: walletAddress,
                    to: contactAddress,
                    alias: alias,
                    message: trimmed,
                    senderPrivateKey: privateKey,
                    recipientPublicKey: recipientPublicKey,
                    utxos: candidates
                )
            }
            guard let setupOffer, let withSetup = try? QuantumSafeSetupOffer.$current.withValue(setupOffer, operation: build) else {
                return try build()
            }
            return withSetup
        }
        var messageTx = try await Task.detached(priority: .userInitiated) { try buildPriced(availableUtxos) }.value
        var messageFee = estimateFeeFromBuiltTx(messageTx, availableUtxos)
        let singleInputFeeSompi = KasiaTransactionBuilder.estimateContextualMessageFee(
            payload: messageTx.payload,
            inputCount: 1,
            senderScriptPubKey: senderScriptPubKey
        )

        // Mirror send-time heuristic: if message would be expensive, estimate post-compaction send fee.
        if shouldAttemptMessageUtxoCompaction(
            currentMessageTx: messageTx,
            plannedFeeSompi: messageFee,
            singleInputFeeSompi: singleInputFeeSompi,
            availableUtxos: availableUtxos
        ) {
            let compactionTarget = messageCompactionTargetOutputSompi(
                alias: alias,
                content: trimmed,
                recipientPublicKey: recipientPublicKey,
                senderScriptPubKey: senderScriptPubKey
            )

            if let compaction = try? KasiaTransactionBuilder.buildMessageCompactionTx(
                from: wallet.publicAddress,
                senderPrivateKey: privateKey,
                utxos: availableUtxos.filter { !$0.isCoinbase },
                minOutputAmount: compactionTarget,
                maxInputs: messageCompactionMaxInputs
            ) {
                let spentKeys = Set(compaction.selectedUtxos.map { outpointKey($0.outpoint) })
                var compactedCandidates = availableUtxos.filter { !spentKeys.contains(outpointKey($0.outpoint)) }

                if let compactionOutput = compaction.transaction.outputs.first {
                    let syntheticCompactionUtxo = UTXO(
                        address: "",
                        outpoint: UTXO.Outpoint(
                            transactionId: String(repeating: "a", count: 64),
                            index: 0
                        ),
                        amount: compactionOutput.value,
                        scriptPublicKey: senderScriptPubKey,
                        blockDaaScore: 0,
                        isCoinbase: false
                    )
                    compactedCandidates.insert(syntheticCompactionUtxo, at: 0)
                }

                messageTx = try buildPriced(compactedCandidates)
                messageFee = estimateFeeFromBuiltTx(messageTx, compactedCandidates)
            }
        }

        return messageFee
    }

    /// The payload a payment will carry, for pricing it: a tip carries the larger `kchat:1:tip:`
    /// one (signed, naming the post), so it is built the same way with a stand-in signature of
    /// the real length instead of asking for one.
    private func estimationPayload(note: String, amount: UInt64, recipientPublicKey: Data, tip: KaPostTip? = nil) throws -> Data {
        guard let tip else {
            return try KasiaTransactionBuilder.buildPaymentPayload(message: note, amount: amount, recipientPublicKey: recipientPublicKey)
        }
        let sealed = try KasiaTransactionBuilder.sealedPaymentHex(message: note, amount: amount, recipientPublicKey: recipientPublicKey)
        let pubkey = (try? KaPostsAPIClient.shared.requesterPubkey()) ?? String(repeating: "0", count: 66)
        return Data(KaPostsProtocol.tipPayload(pubkey: pubkey, signature: String(repeating: "0", count: 128), postId: tip.postId,
                                               authorPubkey: tip.authorPubkey, sealedHex: sealed).utf8)
    }

    /// The base (Normal) fee; a Fast / Priority / custom extra goes on top (see the Send KAS sheet).
    /// With `extraFeeSompi`, the estimate is built the way the send will be (see
    /// `KasiaTransactionBuilder.estimatePaymentFee`); its network fee includes the extra.
    func estimatePaymentFee(to contact: Contact, amountSompi: UInt64, note: String = "", sourceSpendingIndex: Int? = nil, manualUtxos: [UTXO]? = nil, extraFeeSompi: UInt64 = 0, tip: KaPostTip? = nil) async throws -> SendFeeEstimate {
        guard amountSompi > 0 else { throw KasiaError.networkError("Amount is zero") }
        // Must source from whatever `sendPaymentInternal` will actually spend from - the
        // spending chain with Chats Payment Privacy ON, the chatting address with it OFF (see
        // `paymentFundingSourceAddress`). Estimating from a hardcoded source here used to
        // silently compute against the wrong balance/UTXO set whenever it differed from the
        // address actually spent from.
        let sourceAddress = try paymentFundingSourceAddress(spendingIndex: sourceSpendingIndex)
        guard let recipientPublicKey = KaspaAddress.publicKey(from: contact.address) else {
            throw KasiaError.invalidAddress
        }

        let payload = try estimationPayload(note: note, amount: amountSompi, recipientPublicKey: recipientPublicKey, tip: tip)
        // The coins the send itself picks from, read fresh: the 20-second cache still lists coins
        // a message or send just spent. A quantum source's are every coin it can spend (M2, L2).
        let quantumSet: QuantumPaymentSet?
        let candidates: [UTXO]
        // every coin the node lists on a regular source, for whether the send empties it
        var listed: [UTXO] = []
        if let spendingIndex = sourceSpendingIndex, WalletManager.isQuantumIndex(spendingIndex) {
            let set = try await quantumPaymentSet(for: sourceAddress)
            quantumSet = set
            candidates = set.coins
        } else {
            quantumSet = nil
            // `withdrawalSpendableUtxos`, keeping the full listing
            listed = await ripened(try await NodePoolService.shared.getUtxosByAddresses([sourceAddress]))
            // only the backup server answered: say so, not that the coins are missing (audit 2026-12-08 L14)
            try requireNodeAnswer(listed, for: [sourceAddress])
            updateWalletBalanceIfNeeded(address: sourceAddress, utxos: listed)
            candidates = withdrawalSpendable(listed)
        }
        let spendable: [UTXO]
        if quantumSet != nil {
            spendable = candidates
        } else {
            spendable = try resolveReviewSelection(manualUtxos, against: candidates) ?? candidates
        }
        guard !spendable.isEmpty else {
            throw KasiaError.networkError("No spendable UTXOs")
        }

        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: sourceAddress),
              let recipientScriptPubKey = KaspaAddress.scriptPublicKey(from: contact.address) else {
            throw KasiaError.invalidAddress
        }

        if let spendingIndex = sourceSpendingIndex {
            // From a spending address the send is a plain transfer with no payload
            // (`sendPaymentInternal`): priced with the payload it doesn't carry, the fee shown was
            // higher than the one paid. The chat notice that follows is its own transaction
            // (`estimatePaymentNoticeFee`).
            var slotScript: Data?
            if let slotAddress = WalletManager.shared.spendingAddress(at: WalletManager.shared.nextFreshQuantumIndex()) {
                slotScript = KaspaAddress.scriptPublicKey(from: slotAddress)
            }
            // A quantum source spends every coin (the send's own set, M2); what it leaves is named.
            func priced(change changeScriptPubKey: Data) throws -> SendFeeEstimate {
                try KasiaTransactionBuilder.estimatePlainTransferFee(
                    utxos: spendable,
                    amount: amountSompi,
                    recipientScriptPubKey: recipientScriptPubKey,
                    senderScriptPubKey: changeScriptPubKey,
                    manualUtxos: quantumSet?.coins,
                    extraFeeSompi: extraFeeSompi,
                    virtualDaaScore: quantumSet?.virtualDaaScore,
                    signatureScriptSize: WalletManager.isQuantumIndex(spendingIndex)
                        ? KasiaTransactionBuilder.kip22SignatureScriptSize : 66
                )
            }
            var estimate: SendFeeEstimate
            if WalletManager.isQuantumIndex(spendingIndex) {
                // change always to a fresh quantum slot
                estimate = try priced(change: slotScript ?? senderScriptPubKey)
            } else {
                // A regular source keeps its change unless the send empties it; then the change
                // goes to a fresh slot (owner, 2026-12-01), as the send decides.
                estimate = try priced(change: senderScriptPubKey)
                if sendEmptiesSource(listed: listed, spentOutpoints: estimate.spentOutpoints),
                   let slotScript, let toFreshSlot = try? priced(change: slotScript) {
                    estimate = toFreshSlot
                }
            }
            if let quantumSet { estimate.coinsLeftBehind = quantumSet.leftBehind }
            return estimate
        }

        return try KasiaTransactionBuilder.estimatePaymentFee(
            utxos: spendable,
            payload: payload,
            amount: amountSompi,
            recipientScriptPubKey: recipientScriptPubKey,
            senderScriptPubKey: senderScriptPubKey,
            extraFeeSompi: extraFeeSompi,
            signatureScriptSize: sourceSpendingIndex.map(WalletManager.isQuantumIndex) == true
                ? KasiaTransactionBuilder.kip22SignatureScriptSize : 66
        )
    }

    /// What the chat notice after a payment From a spending address costs the chatting address
    /// (`sendSpendingPaymentNotice`): a second transaction, so the Review shows it beside the
    /// payment's own fee. Nil when it can't be priced (an empty chatting address: the notice
    /// then waits until it has KAS).
    func estimatePaymentNoticeFee(to contact: Contact, amountSompi: UInt64, memo: String) async -> UInt64? {
        let trimmedMemo = String(memo.trimmingCharacters(in: .whitespacesAndNewlines).prefix(PaymentNoticeContent.maxMemoLength))
        // A real txId's length: the notice's size, and so its fee, doesn't depend on which.
        let payload = PaymentPoolCodec.encode(
            PaymentNoticeContent(txId: String(repeating: "0", count: 64), amountSompi: amountSompi,
                                 address: contact.address, memo: trimmedMemo.isEmpty ? nil : trimmedMemo)
        )
        guard !payload.isEmpty else { return nil }
        return try? await estimateMessageFee(to: contact, content: payload, wrapReply: false)
    }

    /// Calculate maximum sendable amount (balance - fee for send-all transaction with no change output)
    /// `cappedAtInputLimit`: the source holds more coins than one transaction can spend, so Max is
    /// what its largest `maxInputsPerTransaction` carry.
    /// With a `feeMultiplier` (Fast, Priority; KaPosts' tip sheet), the extra is priced on this
    /// Max's own coins, base x (multiplier - 1), the way the Review prices it; `extraFeeSompi` is
    /// then ignored.
    func estimateMaxPaymentAmount(to contact: Contact, note: String = "", sourceSpendingIndex: Int? = nil, manualUtxos: [UTXO]? = nil, extraFeeSompi: UInt64 = 0, feeMultiplier: UInt64? = nil, tip: KaPostTip? = nil) async throws -> (amountSompi: UInt64, cappedAtInputLimit: Bool) {
        // Same toggle-aware sourcing as `estimatePaymentFee` above - see its doc comment.
        let sourceAddress = try paymentFundingSourceAddress(spendingIndex: sourceSpendingIndex)
        guard let recipientPublicKey = KaspaAddress.publicKey(from: contact.address) else {
            throw KasiaError.invalidAddress
        }

        // Fresh coins, as the send reads them (see `estimatePaymentFee`), and no more than one
        // transaction can spend: with more coins than that, Max is what its largest ones carry.
        // a quantum source's Max is over every coin its send spends, coin control aside (M2, L2)
        let isQuantumSource = sourceSpendingIndex.map(WalletManager.isQuantumIndex) == true
        var quantumSet: QuantumPaymentSet?
        let spendable: [UTXO]
        var picked: [UTXO] = []
        if isQuantumSource {
            let set = try await quantumPaymentSet(for: sourceAddress)
            quantumSet = set
            spendable = set.coins
        } else {
            let candidates = try await withdrawalSpendableUtxos(for: sourceAddress)
            picked = try resolveReviewSelection(manualUtxos, against: candidates) ?? candidates
            spendable = manualUtxos?.isEmpty == false ? picked : (Self.oneTransactionChunk(picked) ?? picked)
        }
        guard !spendable.isEmpty else {
            throw KasiaError.networkError("No spendable UTXOs")
        }

        let totalBalance = try spendable.totalAmount()

        guard let recipientScriptPubKey = KaspaAddress.scriptPublicKey(from: contact.address),
              let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: sourceAddress) else {
            throw KasiaError.invalidAddress
        }

        // Build payload with a placeholder amount (doesn't affect fee calculation significantly)
        let payload = try estimationPayload(note: note, amount: totalBalance, recipientPublicKey: recipientPublicKey, tip: sourceSpendingIndex == nil ? tip : nil)

        // Calculate fee for send-all (uses 2 outputs to match selectUtxosForPayment behavior)
        let fee = KasiaTransactionBuilder.estimateSendAllFee(
            utxos: spendable,
            payload: payload,
            recipientScriptPubKey: recipientScriptPubKey,
            senderScriptPubKey: senderScriptPubKey,
            virtualDaaScore: quantumSet?.virtualDaaScore,
            signatureScriptSize: sourceSpendingIndex.map(WalletManager.isQuantumIndex) == true
                ? KasiaTransactionBuilder.kip22SignatureScriptSize : 66
        )

        // Leave room for a Fast / Priority / custom extra on top of the base fee.
        let extra = feeMultiplier.map { $0 > 1 ? fee.multipliedReportingOverflow(by: $0 - 1).partialValue : 0 } ?? extraFeeSompi
        let totalFee = fee + extra
        guard totalBalance > totalFee else {
            throw KasiaError.networkError("Balance too low to cover fee")
        }

        let capped = quantumSet.map { $0.leftBehind > 0 } ?? (spendable.count < picked.count)
        return (totalBalance - totalFee, capped)
    }

    func sendHandshake(to contact: Contact, isResponse: Bool, pendingTxId: String? = nil) async throws {
        let owner = WalletManager.shared.currentWallet?.publicAddress
        try await enqueueOutgoingTxOperation {
            try await self.sendHandshakeInternal(to: contact, isResponse: isResponse, pendingTxId: pendingTxId, ownerAddress: owner)
        }
    }

    func sendHandshakeInternal(to contact: Contact, isResponse: Bool, pendingTxId: String? = nil,
                               /// The account it was queued under, as every other send's (audit 2026-12-31).
                               ownerAddress: String? = nil) async throws {
        guard let wallet = WalletManager.shared.currentWallet else {
            throw KasiaError.walletNotFound
        }
        try refuseIfAccountChanged(ownerAddress: ownerAddress, currentAddress: wallet.publicAddress, pendingTxId: pendingTxId,
                                   contactAddress: contact.address)

        guard let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KasiaError.keychainError("Could not get private key")
        }

        guard let recipientPublicKey = KaspaAddress.publicKey(from: contact.address) else {
            throw KasiaError.invalidAddress
        }
        guard let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: wallet.publicAddress) else {
            throw KasiaError.invalidAddress
        }

        // Ensure routing state exists for this contact before sending
        ensureRoutingState(for: contact.address, privateKey: privateKey)
        let alias = outgoingAlias(for: contact.address)
        let conversationId = conversationIds[contact.address] ?? generateConversationId()

        if pendingTxId == nil {
            do {
                try await ensureSufficientBalanceForHandshakeSend(
                    to: contact,
                    isResponse: isResponse,
                    walletAddress: wallet.publicAddress,
                    alias: alias,
                    conversationId: conversationId,
                    privateKey: privateKey,
                    recipientPublicKey: recipientPublicKey
                )
            } catch {
                if isInsufficientBalancePopupError(error) {
                    throw error
                } else if isNoConfirmedInputsError(error) {
                    AppLog.log("[ChatService] Handshake send precheck deferred: %@", error.localizedDescription)
                } else if shouldBypassBalancePrecheck(error) {
                    AppLog.log("[ChatService] Handshake balance precheck unavailable, continuing send: %@", error.localizedDescription)
                } else {
                    throw error
                }
            }
        }

        let activePendingTxId = pendingTxId ?? "pending_\(UUID().uuidString)"
        var activePendingMessageId: UUID?
        if pendingTxId == nil {
            let pendingTimestamp = Date()
            let handshakeContent = isResponse ? "[Request accepted]" : "[Request to communicate]"
            let pendingMessage = ChatMessage(
                txId: activePendingTxId,
                senderAddress: wallet.publicAddress,
                receiverAddress: contact.address,
                content: handshakeContent,
                timestamp: pendingTimestamp,
                blockTime: UInt64(pendingTimestamp.timeIntervalSince1970 * 1000),
                isOutgoing: true,
                messageType: .handshake,
                deliveryStatus: .pending
            )
            activePendingMessageId = pendingMessage.id
            addMessageToConversation(pendingMessage, contactAddress: contact.address)
            enqueuePendingOutgoing(
                contactAddress: contact.address,
                pendingTxId: activePendingTxId,
                messageType: .handshake,
                timestamp: pendingTimestamp
            )
        } else {
            resetPendingMessage(activePendingTxId, contactAddress: contact.address)
            activePendingMessageId = resolveMessageIdForPending(contactAddress: contact.address, pendingTxId: activePendingTxId)
        }
        saveMessages()
        if let activePendingMessageId {
            registerOutgoingAttempt(
                messageId: activePendingMessageId,
                pendingTxId: activePendingTxId,
                contactAddress: contact.address,
                messageType: .handshake
            )
            markOutgoingAttemptSubmitting(messageId: activePendingMessageId)
        }

        do {
            let rpcManager = NodePoolService.shared
            let settings = currentSettings

            if !rpcManager.isConnected {
                try await rpcManager.connect(network: settings.networkType)
            }

            let utxos = await self.ripened(try await rpcManager.getUtxosByAddresses([wallet.publicAddress]))
            // only the backup server answered: say so, not that the coins are missing (audit 2026-12-08 L14)
            try requireNodeAnswer(utxos, for: [wallet.publicAddress])
            updateWalletBalanceIfNeeded(address: wallet.publicAddress, utxos: utxos)
            // Never coins a message or send from this app has just spent (still unconfirmed).
            let spendable = unreservedUtxos(utxos.filter { $0.blockDaaScore > 0 && !$0.isCoinbase })
            guard !spendable.isEmpty else {
                throw KasiaError.networkError("No UTXOs available. Your account may be empty.")
            }

            // Split UTXOs so we can send self-stash as a second tx without double-spend
            let (handshakeUtxos, stashUtxos) = splitUtxosForHandshake(spendable)

            let transaction = try KasiaTransactionBuilder.buildHandshakeTx(
                from: wallet.publicAddress,
                to: contact.address,
                alias: alias,
                conversationId: conversationId,
                isResponse: isResponse,
                senderPrivateKey: privateKey,
                recipientPublicKey: recipientPublicKey,
                utxos: handshakeUtxos
            )

            let (txId, endpoint) = try await rpcManager.submitTransaction(transaction, allowOrphan: false)
            // Its coins stay out of the next message until the node shows them spent.
            recordPlainSend(transaction, spent: handshakeUtxos, txId: nil, changeScriptPubKey: nil)
            AppLog.log("[ChatService] Handshake submitted: \(txId.prefix(12))… via \(endpoint)")
            if let activePendingMessageId {
                _ = updatePendingMessageById(activePendingMessageId, newTxId: txId, contactAddress: contact.address)
            } else {
                _ = updatePendingMessage(activePendingTxId, withRealTxId: txId, contactAddress: contact.address)
            }
            markOutgoingAttemptSubmitted(
                messageId: activePendingMessageId,
                pendingTxId: activePendingTxId,
                contactAddress: contact.address,
                messageType: .handshake,
                txId: txId
            )
            clearNoInputRetryState(for: activePendingTxId)

            addOurAlias(alias, for: contact.address, blockTime: nil)
            saveOurAliases()
            conversationIds[contact.address] = conversationId
            saveConversationIds()

            saveMessages()

            // Create self-stash to persist handshake metadata (separate tx)
            await sendOrQueueSelfStash(
                contactAddress: contact.address,
                ourAlias: alias,
                theirAlias: primaryConversationAlias(for: contact.address),
                isResponse: isResponse,
                walletAddress: wallet.publicAddress,
                privateKey: privateKey,
                utxos: stashUtxos,
                handshakeTx: transaction,
                handshakeTxId: txId,
                senderScriptPubKey: senderScriptPubKey
            )
        } catch {
            if let acceptedTxId = acceptedTransactionId(from: error) {
                AppLog.log("[ChatService] Handshake already accepted by consensus for %@ -> promoting pending to %@",
                      String(activePendingTxId.prefix(12)),
                      String(acceptedTxId.prefix(12)))
                if let activePendingMessageId {
                    _ = updatePendingMessageById(activePendingMessageId, newTxId: acceptedTxId, contactAddress: contact.address)
                } else {
                    _ = updatePendingMessage(activePendingTxId, withRealTxId: acceptedTxId, contactAddress: contact.address)
                }
                markOutgoingAttemptSubmitted(
                    messageId: activePendingMessageId,
                    pendingTxId: activePendingTxId,
                    contactAddress: contact.address,
                    messageType: .handshake,
                    txId: acceptedTxId
                )
                clearNoInputRetryState(for: activePendingTxId)
                saveMessages()
                return
            }
            if let unknown = error as? SendOutcomeUnknownError {
                // It may have landed: Not confirmed, never a second handshake, until it shows up.
                markSendUnconfirmed(
                    contactAddress: contact.address,
                    pendingTxId: activePendingTxId,
                    pendingMessageId: activePendingMessageId,
                    messageType: .handshake,
                    txId: unknown.txId
                )
                saveMessages()
                throw unknown
            }

            if isNoConfirmedInputsError(error) {
                let delay = nextNoInputRetryDelay(for: activePendingTxId)
                AppLog.log(
                    "[ChatService] Handshake deferred retry %@ in %.0fs (no confirmed inputs)",
                    String(activePendingTxId.prefix(12)),
                    delay
                )
                scheduleOutgoingRetry(
                    contact: contact,
                    pendingTxId: activePendingTxId,
                    pendingMessageId: activePendingMessageId,
                    messageType: .handshake,
                    delaySeconds: delay,
                    handshakeIsResponse: isResponse
                )
                return
            }

            markOutgoingAttemptFailed(messageId: activePendingMessageId, pendingTxId: activePendingTxId)
            markPendingMessageFailed(activePendingTxId, contactAddress: contact.address)
            clearNoInputRetryState(for: activePendingTxId)
            saveMessages()
            throw error
        }
    }

    func shouldRetryHandshakeAsResponse(for contactAddress: String) -> Bool {
        guard let conversation = conversations.first(where: { $0.contact.address == contactAddress }) else {
            return false
        }
        return conversation.messages.contains {
            $0.messageType == .handshake && !$0.isOutgoing && $0.deliveryStatus != .failed
        }
    }

    /// Re-fetches a contact's ENTIRE contextual history from block time 0 and decrypts it, once,
    /// at the moment the relationship with them is established (we accept their handshake, or we
    /// message them back).
    ///
    /// Why it is needed - two separate gates conspired to hide the earlier messages:
    ///
    /// 1. Discovery. The contextual endpoint is queried per (sender address, alias) pair, and the
    ///    sweep in `fetchContextualMessages` only visits addresses in
    ///    `routingStates ∪ conversationAliases`. A stranger who has only sent us things is in
    ///    neither, so their messages were never requested at all.
    /// 2. The cursor. Even once they ARE in that set, a contact with no stored
    ///    `SyncObjectCursor` falls back to `lastPollTime - 10 minutes`
    ///    (`syncStartBlockTime`), so the sync asks only for the last few minutes and everything
    ///    older is skipped forever - the cursor is monotonic and never rewinds.
    ///
    /// Nothing is unrecoverable here: contextual messages are stateless ECIES whose ephemeral
    /// public key travels inside the on-chain payload (`KasiaCipher.decrypt`), keyed only by our
    /// long-term wallet key, and deterministic aliases derive from our own seed plus their
    /// address (`DeterministicAlias`). So the whole history can always be re-derived and
    /// re-decrypted after the fact.
    ///
    /// `syncContactHistoryFromGenesis` is the existing routine that does exactly this
    /// (`ensureRoutingState` + `fetchContextualMessagesForActive(fallbackSince: 0,
    /// forceExactBlockTime: true)`, which bypasses both the cursor and the retention clamp and
    /// deliberately does not advance the cursor). It was previously only wired to manual
    /// "Add Contact". Storage is idempotent - `addMessageToConversation` dedupes by txId - so a
    /// redundant run costs bandwidth, never duplicates.
    func recoverPreRelationshipHistory(for contactAddress: String) async {
        await syncContactHistoryFromGenesis(contactAddress)
    }

    func isConversationDeclined(_ address: String) -> Bool {
        declinedContacts.contains(address)
    }

    /// Drops the in-memory conversation and its routing bookkeeping for a permanently-deleted
    /// contact - pairs with `ContactsManager.deleteContact`, which handles the persisted
    /// contact/message/tombstone side of the same delete.
    func removeConversation(for address: String) {
        conversations.removeAll { $0.contact.address == address }
        UnreadReactions.shared.read(.chat(address))
        routingStates.removeValue(forKey: address)
        conversationAliases.removeValue(forKey: address)
        declinedContacts.remove(address)
        setChatFetchState(nil, for: address)
        chatFetchCounts.removeValue(forKey: address)
        chatFetchFailed.remove(address)
        // its reply originals go with it (audit 2026-12-10-4 L1)
        storedOriginalMemo = storedOriginalMemo.filter { !$0.key.contains("|\(address)|") }
    }

    /// Deletes the given messages from this device only - purely local (Core Data + in-memory),
    /// never on-chain. The recipient still has their own copy, and the underlying transaction
    /// remains permanently visible/scannable on the Kaspa blockchain - see the confirmation
    /// alert's wording in `ChatDetailView` for why that distinction is surfaced to the user.
    /// `unreadCount` isn't explicitly adjusted here even if a deleted message was unread - it's a
    /// stored counter, but self-corrects the next time `buildMergedConversations` runs (a cold
    /// start/reload), since it recomputes by filtering messages against `lastReadBlockTime` and a
    /// deleted message simply won't be there to count anymore.
    func deleteMessages(_ txIds: Set<String>, from contact: Contact) {
        guard !txIds.isEmpty,
              let index = conversations.firstIndex(where: { $0.contact.address == contact.address }) else { return }

        // Remembered first: the chain still holds these, and the next sync or the open chat's
        // poll would fetch them again and put them back.
        DeletedMessageLog.add(txIds, kind: .chat)

        let rowIds = Dictionary(conversations[index].messages.filter { txIds.contains($0.txId) }.map { ($0.txId, $0.id) },
                                uniquingKeysWith: { first, _ in first })
        updateConversation(at: index, persist: false) { updated in
            updated.messages.removeAll { txIds.contains($0.txId) }
        }

        for txId in txIds {
            messageStore.deleteMessage(txId: txId, leftoverOf: rowIds[txId], withItsEditsAndReactions: true)
        }
        // a deleted message is no reply's original any more (audit 2026-12-10-4 L1)
        storedOriginalMemo = storedOriginalMemo.filter { !txIds.contains($0.value.txId) }

        // Contact.lastMessageAt is a stored/denormalized field that's only ever bumped forward
        // elsewhere - recompute it down here in case the deleted message(s) included the most
        // recent one, so Chat Info / contact sort order don't keep showing a deleted message's time.
        if let newest = conversations[index].messages.map({ $0.timestamp }).max() {
            contactsManager.updateContactLastMessage(contact.id, at: newest)
        }
    }

    /// The chat list: not declined, not blocked, and not a Message Request (those sit behind
    /// the list's Message Requests row).
    func isConversationVisibleInChatList(_ conversation: Conversation, settings: AppSettings? = nil) -> Bool {
        !isConversationDeclined(conversation.contact.address)
            && !isChatBlocked(conversation.contact.address)
            && !isMessageRequest(conversation)
    }

    // MARK: - Message Requests (NO_HANDSHAKE_MESSAGING.md)

    private func chatRequestsKey(_ wallet: String) -> String {
        "kachat_chat_requests_v1.\(wallet.lowercased())"
    }

    /// The active wallet's Message Requests state, loaded (or started) on first use. Safe to
    /// read from a view's body: the cache is not published - changes go through
    /// `updateChatRequests`, which bumps `chatRequestsRevision`.
    func chatRequestState() -> ChatRequestState {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress.lowercased() else {
            return ChatRequestState()
        }
        if let cached = chatRequestCache[wallet] { return cached }
        let key = chatRequestsKey(wallet)
        let state: ChatRequestState
        if let data = userDefaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode(ChatRequestState.self, from: data) {
            state = decoded
        } else {
            // First run with Message Requests: everything already here stays an ordinary chat.
            state = ChatRequestState()
            if let data = try? JSONEncoder().encode(state) { userDefaults.set(data, forKey: key) }
        }
        chatRequestCache[wallet] = state
        return state
    }

    func updateChatRequests(_ change: (inout ChatRequestState) -> Void) {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress.lowercased() else { return }
        var state = chatRequestState()
        change(&state)
        chatRequestCache[wallet] = state
        if let data = try? JSONEncoder().encode(state) {
            userDefaults.set(data, forKey: chatRequestsKey(wallet))
        }
        chatRequestsRevision &+= 1
    }

    /// Blocked, wherever it was done: a rejected request, a post, a room or User Info. One block covers all of it (audit
    /// 2026-12-28 M2: one made on a post or in a room let their private messages through).
    func isChatBlocked(_ address: String) -> Bool {
        let key = address.lowercased()
        return chatRequestState().blocked.contains(key) || KaPostsModerationStore.shared.isBlocked(key)
    }

    var blockedAddresses: Set<String> {
        chatRequestState().blocked.union(KaPostsModerationStore.shared.blocked.map { $0.lowercased() })
    }

    /// Settings' Unblock: whichever list has them.
    func unblock(_ address: String) {
        KaPostsModerationStore.shared.unblock(address)
        let key = address.lowercased()
        if chatRequestState().blocked.contains(key) { updateChatRequests { $0.blocked.remove(key) } }
    }

    func isPrivateChat(_ address: String) -> Bool {
        chatRequestState().privateChats.contains(address.lowercased())
    }

    /// A conversation someone else started that the user hasn't accepted. Writing to them, a
    /// manually added contact, an explicit Accept, or a chat that already existed when Message
    /// Requests arrived (its first message predates `startedAt`) all make it an ordinary chat.
    func isMessageRequest(_ conversation: Conversation) -> Bool {
        let address = conversation.contact.address.lowercased()
        if address == WalletManager.shared.currentWallet?.publicAddress.lowercased() { return false }
        let state = chatRequestState()
        if state.accepted.contains(address) || state.privateChats.contains(address) || isChatBlocked(address) {
            return false
        }
        let contact = contactsManager.getContact(byAddress: conversation.contact.address) ?? conversation.contact
        guard contact.isAutoAdded, !contact.hasSentOutgoingMessage else { return false }
        if conversation.messages.contains(where: { $0.isOutgoing }) { return false }
        // a gift request lands in Message Requests like any first message from a stranger (owner, 2026-12-07); Send a
        // Gift, a reply or Accept moves it to Chats. Whatever its date: on a restore or a second phone the requests and
        // notes come back dated before this phone's `startedAt` (audit 2026-12-07-2 M2)
        if GiftRequestChat.isOnlyLocalRows(conversation) { return true }
        // dated by what came from them, never K's own rows, which a restore files with their old dates (audit
        // 2026-12-07-3 M4)
        let hasLocal = GiftRequestChat.hasAny
        guard let first = conversation.messages.lazy.filter({ !hasLocal || !GiftRequestChat.contains($0.txId) }).map(\.timestamp).min()
        else { return false }
        return first >= state.startedAt
    }

    /// A chat that's only an unanswered gift request (`GiftRequestChat.isUnansweredRequestChat`).
    func isUnansweredGiftRequestChat(_ conversation: Conversation) -> Bool {
        guard GiftRequestChat.hasAny else { return false }
        let address = conversation.contact.address.lowercased()
        let state = chatRequestState()
        let contact = contactsManager.getContact(byAddress: conversation.contact.address) ?? conversation.contact
        return GiftRequestChat.isUnansweredRequestChat(conversation, contact: contact,
                                                       accepted: state.accepted.contains(address) || state.privateChats.contains(address))
    }

    /// Chats that existed before Message Requests arrived stay ordinary chats for good. Decided
    /// from the oldest STORED message, once, and recorded as accepted: `isMessageRequest` only
    /// sees the messages held in memory (the newest 160), so an old chat whose early messages
    /// were trimmed (or removed by retention) used to turn into a request - leaving the chat list
    /// and the push watch list. Runs after the initial sync.
    func grandfatherPreexistingChats() async {
        // a switch while it reads: the next account's accepted set never gets this one's strangers (audit 2026-12-07-4 L12)
        guard let owner = WalletManager.shared.currentWallet?.publicAddress else { return }
        let state = chatRequestState()
        let candidates = conversations.filter { conversation in
            let address = conversation.contact.address.lowercased()
            if state.accepted.contains(address) || state.privateChats.contains(address) || isChatBlocked(address) { return false }
            let contact = contactsManager.getContact(byAddress: conversation.contact.address) ?? conversation.contact
            // a gift request or note is never a chat from before Message Requests (audit 2026-12-07-2 M2)
            return contact.isAutoAdded && !contact.hasSentOutgoingMessage && !GiftRequestChat.isOnlyLocalRows(conversation)
        }
        var preexisting: [String] = []
        // K's own rows (requests, gift and invite notes) never make a chat one from before (audit 2026-12-07-3 M4)
        let local = GiftRequestChat.allIds
        for conversation in candidates {
            let first = await messageStore.earliestMessageDate(contactAddress: conversation.contact.address, excluding: local)
            guard isActiveWallet(owner) else { return }
            if let first, first < state.startedAt {
                preexisting.append(conversation.contact.address.lowercased())
            }
        }
        guard !preexisting.isEmpty, isActiveWallet(owner) else { return }
        AppLog.log("[ChatService] %d chat(s) from before Message Requests kept as ordinary chats", preexisting.count)
        updateChatRequests { $0.accepted.formUnion(preexisting) }
    }

    /// How many chats wait in Message Requests - the chat list's row reads this on every draw,
    /// so it counts without building and sorting the list.
    var messageRequestCount: Int {
        // What the count depends on: each chat's messages (count and newest), the request
        // state's revision, the wallet, Who Can Message You? and, with Usernames only, the names
        // known so far. Cheap to hash next to scanning every unanswered chat's messages.
        var hasher = Hasher()
        hasher.combine(WalletManager.shared.currentWallet?.publicAddress)
        hasher.combine(chatRequestsRevision)
        // a request ignored leaves the usernames-only exemption (audit 2026-12-07-3 L9)
        hasher.combine(GiftRequestCards.shared.revision)
        let usernamesOnly = WhoCanMessage.current == .usernames
        hasher.combine(usernamesOnly)
        if usernamesOnly { hasher.combine(KachatNamesRegistry.shared.identityRevision) }
        hasher.combine(conversations.count)
        for conversation in conversations {
            hasher.combine(conversation.contact.address)
            // the live contact's flags, which `isMessageRequest` reads (audit 2026-11-24 #18)
            let contact = contactsManager.getContact(byAddress: conversation.contact.address) ?? conversation.contact
            hasher.combine(contact.isAutoAdded)
            hasher.combine(contact.hasSentOutgoingMessage)
            hasher.combine(conversation.messages.count)
            hasher.combine(conversation.lastMessage?.id)
        }
        let key = hasher.finalize()
        if let memo = requestCountMemo, memo.key == key { return memo.count }
        let count = conversations.lazy.filter { self.isMessageRequest($0) && !self.isHiddenRequest($0) }.count
        requestCountMemo = (key, count)
        return count
    }

    /// Message Requests, newest first, without the ones Who Can Message You? hides.
    var messageRequests: [Conversation] {
        conversations
            .filter { isMessageRequest($0) && !isHiddenRequest($0) }
            .sorted { ($0.lastMessage?.timestamp ?? .distantPast) > ($1.lastMessage?.timestamp ?? .distantPast) }
    }

    /// A request Settings > Chats > Who Can Message You? hides: Only Users with a Username is on and
    /// the sender has no .kachat name (or none known yet; one that lands shows the request).
    func isHiddenRequest(_ conversation: Conversation) -> Bool {
        guard WhoCanMessage.current == .usernames else { return false }
        // someone asking through your referral link is new, with no username yet: their request is shown whatever this
        // setting says, as the link invites exactly them (owner, 2026-12-07)
        // Only while the chat is just that request or note, and not ignored: a later message from them is any message
        // (audit 2026-12-07-2 L10, as the push extension sees it)
        if GiftRequestChat.isOnlyLocalRows(conversation),
           !conversation.messages.contains(where: { GiftRequestChat.isIgnoredRequest($0.txId) }) { return false }
        // and while it holds a request still waiting, whatever else they wrote (audit 2026-12-07-4 M2)
        if GiftRequestChat.holdsWaitingRequest(conversation) { return false }
        return KachatNamesRegistry.shared.cachedIdentity(for: conversation.contact.address)?.label == nil
    }

    /// Accept: the chat joins the chat list. Nothing is sent on chain. Also what writing to
    /// someone does - and it lifts a block, since messaging them is consent.
    func acceptChat(_ address: String) {
        let key = address.lowercased()
        // Writing to someone whose chat was deleted (reopened from Contacts, a post, a group) makes it a chat again, or
        // syncs and the next launch go on skipping it. What was deleted stays deleted (audit 2026-12-26 M2).
        contactsManager.clearDeletionTombstone(address, startingNow: KaChatBot.isBot(address))
        let state = chatRequestState()
        if state.accepted.contains(key), !isChatBlocked(key), !declinedContacts.contains(address) { return }
        KaPostsModerationStore.shared.unblock(address)
        updateChatRequests {
            $0.accepted.insert(key)
            $0.blocked.remove(key)
        }
        clearDeclined(address)
    }

    /// Deleting a chat forgets that it was accepted (or Private): a new chat from that person,
    /// after the deletion, lands in Message Requests. A block stays as it was.
    func forgetChatAcceptance(_ address: String) {
        let key = address.lowercased()
        let state = chatRequestState()
        guard state.accepted.contains(key) || state.privateChats.contains(key) else { return }
        updateChatRequests {
            $0.accepted.remove(key)
            $0.privateChats.remove(key)
        }
    }

    /// Reject: their messages are deleted from this device and the address is blocked - ignored
    /// by discovery, fetching and notifications until the user writes to them.
    func rejectChat(_ contact: Contact) {
        let key = contact.address.lowercased()
        updateChatRequests {
            $0.blocked.insert(key)
            $0.accepted.remove(key)
            $0.privateChats.remove(key)
        }
        KaPostsModerationStore.shared.block(key)
        UnreadReactions.shared.read(.chat(contact.address))
        Task { await messageStore.deleteConversation(contactAddress: contact.address) }
        removeConversation(for: contact.address)
        contactsManager.deleteContact(contact)
    }

    /// Starting a chat as Private: it never carries the inbox tag, so nothing on chain links the
    /// two people. The other side isn't notified; they see it once they start a private chat
    /// with this address too (NO_HANDSHAKE_MESSAGING.md §3.1).
    func setPrivateChat(_ address: String, _ isPrivate: Bool) {
        let key = address.lowercased()
        KaPostsModerationStore.shared.unblock(address)
        updateChatRequests {
            if isPrivate { $0.privateChats.insert(key) } else { $0.privateChats.remove(key) }
            $0.accepted.insert(key)
            $0.blocked.remove(key)
        }
        clearDeclined(address)
    }

    /// Whether the configured indexer answers inbox lookups - probed once per indexer URL; an
    /// unreachable indexer is asked again next time.
    func inboxSupported() async -> Bool {
        let base = apiClient.currentBaseURL ?? ""
        // no indexer at all (testnet): no handshakes there either (owner, 2026-12-17), and a first message carries its tag, for whoever reads the chain
        guard !base.isEmpty else { return true }
        if let known = inboxSupportByIndexer[base] { return known }
        // Not reachable: the default indexer files inbox tags, and a first message sent untagged
        // would never reach someone who has no chat with us yet.
        guard let answer = await apiClient.probeInboxSupport() else { return base == AppSettings.defaultIndexerURL }
        inboxSupportByIndexer[base] = answer
        return answer
    }

    /// The inbox tag for a message to `address`, or nil to send it untagged. Only the FIRST
    /// message carries it - one tagged message tells the recipient who wrote, and their app
    /// fetches everything after it by sender and alias, unlinked; tagging more would show how
    /// often you wrote. So: not once a tagged message has gone out to them (`inboxTagged`, set on
    /// a successful submit, so a failed one doesn't use it up), not once they have written to us,
    /// never in a Private chat, and only when the indexer files `dm` - one that doesn't know it
    /// drops the transaction from its index altogether.
    ///
    /// Only a MESSAGE from them counts as "written to us" - a payment does not. Someone who just
    /// sent KAS (a wallet send, or a chat payment) may have no chat with us at all, so an untagged
    /// reply would never reach them. Tagging costs nothing there: the payment already links the
    /// two addresses on chain.
    func firstContactInboxTag(for address: String) async -> String? {
        let me = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        guard address.lowercased() != me, !isPrivateChat(address),
              !chatRequestState().inboxTagged.contains(address.lowercased()) else { return nil }
        // addresses compare case-insensitively everywhere else in this check: an address typed
        // or scanned in upper case is still the established conversation
        let lowered = address.lowercased()
        let heardFrom = conversations.first { $0.contact.address.lowercased() == lowered }?
            .messages.contains { !$0.isOutgoing && $0.messageType != .payment } ?? false
        guard !heardFrom, await inboxSupported() else { return nil }
        return InboxTag.compute(for: address)
    }

    /// Finds people who wrote to this wallet first: asks the indexer for our inbox tag, then pulls
    /// each new sender's whole history the normal way (sender + alias). Blocked senders are
    /// skipped. Their chat lands in Message Requests (`isMessageRequest`).
    func syncInbox() async {
        guard !inboxSyncInFlight,
              let wallet = WalletManager.shared.currentWallet?.publicAddress,
              await inboxSupported() else { return }
        inboxSyncInFlight = true
        defer { inboxSyncInFlight = false }
        let since = max(chatRequestState().inboxCursor, inboxCursorOwed ?? 0)
        guard let found = try? await apiClient.getContextualMessagesByInbox(
            tag: InboxTag.compute(for: wallet),
            blockTime: since
        ), isActiveWallet(wallet) else { return }
        var senders: [String] = []
        for message in found {
            let sender = message.sender
            guard !sender.isEmpty, sender.lowercased() != wallet.lowercased(),
                  !isChatBlocked(sender), !senders.contains(sender) else { continue }
            if contactsManager.isAddressDeleted(sender) {
                // deleted: only something sent since brings them back, and a bot only through Add Bot
                guard !KaChatBot.isBot(sender),
                      !contactsManager.isDeletedAsOf(sender, txId: message.txId, blockTime: message.blockTime.map { Int64(clamping: $0) })
                else { continue }
                contactsManager.clearDeletionTombstone(sender) // (audit 2026-12-26 M2)
            }
            senders.append(sender)
        }
        // Someone already known is fetched by the ordinary sweep (it has their aliases); only a
        // new sender needs their whole history pulled once.
        var unfetchedTimes: [UInt64] = []
        // (known with nothing held too: K was closed before their first messages were saved)
        for sender in senders where routingStates[sender] == nil
            || !conversations.contains(where: { $0.contact.address.lowercased() == sender.lowercased() && !$0.messages.isEmpty }) {
            guard isActiveWallet(wallet) else { return }
            _ = contactsManager.getOrCreateContact(address: sender)
            if await !pullNewSenderHistory(sender, wallet: wallet) {
                unfetchedTimes += found.filter { $0.sender == sender }.compactMap(\.blockTime)
            }
        }
        guard isActiveWallet(wallet) else { return }
        // The cursor moves to the newest entry - but never past one whose sender the indexer
        // hasn't resolved yet (it answers with an empty sender until the spent input is known),
        // nor one whose sender's history didn't come in: those are asked for again next time,
        // or that sender would never be found. Moved only now, after the fetches.
        let heldBackTimes = found.filter { $0.sender.isEmpty }.compactMap(\.blockTime) + unfetchedTimes
        let resolvedNewest = found.filter { !$0.sender.isEmpty }.compactMap(\.blockTime).max()
        let nextCursor = heldBackTimes.min().map { min($0 > 0 ? $0 - 1 : 0, resolvedNewest ?? 0) } ?? resolvedNewest
        if let nextCursor, nextCursor > since {
            // saved with the messages it brought, as every read's place is (audit 2026-12-31-2 L)
            inboxCursorOwed = nextCursor
            if nothingOnlyInMemory { saveOwedCursors() }
        }
    }

    /// `syncContactHistoryFromGenesis`, saying whether the history came in. When it didn't, the
    /// routing state it made is taken back: an entry there marks the sender as already known,
    /// and `syncInbox` would then never pull them again.
    private func pullNewSenderHistory(_ sender: String, wallet: String) async -> Bool {
        await configureAPIIfNeeded()
        guard isConfigured, apiClient.hasIndexer else { return false }
        let privateKey = WalletManager.shared.getPrivateKey()
        let wasKnown = routingStates[sender] != nil
        ensureRoutingState(for: sender, privateKey: privateKey)
        await addContactToUtxoSubscription(sender)
        let completed = await fetchContextualMessagesForActive(
            contactAddress: sender,
            myAddress: wallet,
            privateKey: privateKey,
            fallbackSince: 0,
            nowMs: currentTimeMs(),
            forceExactBlockTime: true
        )
        guard completed else {
            if isActiveWallet(wallet), !wasKnown {
                routingStates.removeValue(forKey: sender)
                saveRoutingStates()
            }
            return false
        }
        saveMessages()
        return true
    }

    /// With the indexer down nothing can look an inbox tag up, so someone writing for the first
    /// time would go unseen: their address isn't subscribed to. Until it's back, every block from
    /// the node is checked for a first-contact message tagged for this wallet.
    func refreshInboxBlockScan() async {
        let wallet = await apiClient.isIndexerDown && !WalletOnly.isOn ? WalletManager.shared.currentWallet?.publicAddress : nil
        guard wallet != inboxBlockScanWallet else { return }
        if let handler = inboxBlockScanHandlerId {
            BlockScanRegistry.shared.remove(handler)
            inboxBlockScanHandlerId = nil
        }
        inboxBlockScanWallet = wallet
        guard let wallet else {
            await NodePoolService.shared.unsubscribeBlockAdded(client: "inbox-scan")
            return
        }
        let tagged = Data((ContextualPayloadFormat.dmPrefix + InboxTag.compute(for: wallet) + ":").utf8).hexString
        inboxBlockScanHandlerId = NodePoolService.shared.addBlockHandler { [weak self] block in
            for tx in block.transactions where tx.payloadHex.hasPrefix(tagged) {
                Task { @MainActor [weak self] in await self?.ingestInboxBlockHit(tx, wallet: wallet) }
            }
        }
        await NodePoolService.shared.subscribeBlockAdded(client: "inbox-scan")
    }

    /// The indexer is back: it serves the outage window again, so anything the chain's history
    /// didn't have comes in now. Messages already here are dropped by txId.
    func catchUpAfterIndexerOutage(downSinceMs: UInt64) async {
        let margin: UInt64 = 10 * 60 * 1000
        rewindAllSyncCursors(to: downSinceMs > margin ? downSinceMs - margin : 0)
        await maybeRunCatchUpSync(trigger: .indexerRecovered, force: true)
    }

    private static let inboxProofRetries = 3

    /// The first output only claims who wrote it; the input's signature has to prove it before
    /// a contact and a Message Request exist for them.
    private func ingestInboxBlockHit(_ tx: ScannedBlock.Transaction, wallet: String) async {
        guard isActiveWallet(wallet), await findLocalMessage(txId: tx.txId) == nil,
              !(await inFlightResolveTracker.contains(tx.txId)) else { return }
        await inFlightResolveTracker.insert(tx.txId)
        defer { Task { await inFlightResolveTracker.remove(tx.txId) } }
        let hrp = currentSettings.networkType == .mainnet ? "kaspa" : "kaspatest"
        guard let script = Data(hexString: tx.firstOutputScriptHex),
              let sender = KaspaAddress.address(fromScriptPublicKey: script, hrp: hrp),
              sender.lowercased() != wallet.lowercased(), !isChatBlocked(sender) else { return }
        // `.unknown` is the REST server not listing the new transaction yet, not a bad signature:
        // asked again a few times, or a first message from someone new would be lost for good.
        var proof = await provenSender(of: tx.txId, expected: sender, myAddress: wallet)
        var attempt = 0
        while proof == .unknown, attempt < Self.inboxProofRetries, isActiveWallet(wallet) {
            attempt += 1
            try? await Task.sleep(nanoseconds: UInt64(attempt) * 3_000_000_000)
            proof = await provenSender(of: tx.txId, expected: sender, myAddress: wallet)
        }
        guard proof == .proven, isActiveWallet(wallet) else { return }
        let isNewSender = routingStates[sender] == nil
        _ = contactsManager.getOrCreateContact(address: sender)
        if let privateKey = WalletManager.shared.getPrivateKey(),
           let text = await decryptContextualMessageFromRawPayload(tx.payloadHex, privateKey: privateKey, counterpart: sender, txId: tx.txId) {
            await addMessageFromPush(txId: tx.txId, sender: sender, content: text, timestamp: tx.blockTime, owner: wallet)
        }
        if isNewSender { await syncContactHistoryFromGenesis(sender) }
    }

    func pushEligibleConversationAddresses(settings: AppSettings? = nil) -> [String] {
        let settings = settings ?? currentSettings
        var addresses = Set<String>()
        for conversation in conversations {
            guard isConversationVisibleInChatList(conversation, settings: settings) else { continue }
            // an unanswered gift request isn't a chat to watch: free requests would crowd real chats out of the 256
            // (audit 2026-12-07 M1)
            guard !isUnansweredGiftRequestChat(conversation) else { continue }
            let contact = contactsManager.getContact(byAddress: conversation.contact.address) ?? conversation.contact
            guard settings.shouldDeliverIncomingNotification(for: contact) else { continue }
            let candidate = contact.address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard contactsManager.isValidKaspaAddress(candidate) else { continue }
            addresses.insert(candidate.lowercased())
        }
        return Array(addresses)
    }

    /// Generate a random alias for a new conversation
    func generateAlias() -> String {
        // Generate 6 random bytes and convert to hex (12 characters)
        var bytes = [UInt8](repeating: 0, count: 6)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            // Fallback: use UUID bytes for non-security-critical alias
            let uuid = UUID()
            return withUnsafeBytes(of: uuid.uuid) { Data($0).prefix(6).map { String(format: "%02x", $0) }.joined() }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    func generateConversationId() -> String {
        let uuid = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        return String(uuid.prefix(12)).lowercased()
    }

    func updateWalletBalanceIfNeeded(address: String, utxos: [UTXO]) {
        WalletManager.shared.updateBalanceIfCurrentWallet(address: address, utxos: utxos)
    }

    /// Split UTXOs so that handshake gets a minimal covering set and self-stash can use the rest
    func splitUtxosForHandshake(_ utxos: [UTXO]) -> ([UTXO], [UTXO]) {
        guard utxos.count > 1 else {
            return (utxos, [])
        }

        // Reserve the smallest UTXO for self-stash if possible; the handshake takes the largest
        // of the rest first, so it needs as few inputs as possible.
        let sortedAsc = utxos.sorted { $0.amount < $1.amount }
        let remaining = Array(sortedAsc.dropFirst().reversed())

        let target: UInt64 = KasiaTransactionBuilder.handshakeAmount + 50_000 // padding for fee
        var selected: [UTXO] = []
        var total: UInt64 = 0
        for utxo in remaining {
            selected.append(utxo)
            let (nextTotal, overflow) = total.addingReportingOverflow(utxo.amount)
            if overflow {
                AppLog.log("[ChatService] Overflow while splitting handshake UTXOs; falling back to full set")
                return (utxos, [])
            }
            total = nextTotal
            if total >= target {
                break
            }
        }

        if total >= target {
            let handshakeIds = Set(selected.map { "\($0.outpoint.transactionId):\($0.outpoint.index)" })
            let stashUtxos = utxos.filter { !handshakeIds.contains("\($0.outpoint.transactionId):\($0.outpoint.index)") }
            return (selected, stashUtxos)
        } else {
            // Not enough without reserved; fall back to all UTXOs (stash later)
            return (utxos, [])
        }
    }

    func connectRpcIfNeeded(timeout: TimeInterval = 30.0) async throws {
        let rpcManager = NodePoolService.shared
        if rpcManager.isConnected {
            return
        }

        let settings = currentSettings

        // Use gRPC manager for connection with timeout
        AppLog.log("[ChatService] Connecting via RPC manager (timeout: %.1fs)...", timeout)

        // Race between connection and timeout
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await rpcManager.connect(network: settings.networkType)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw KasiaError.networkError("RPC connection timeout")
            }

            // Wait for first to complete (either success or timeout)
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    func fetchCachedUtxos(for address: String) async throws -> [UTXO] {
        if let timestamp = cachedUtxosTimestamp,
           Date().timeIntervalSince(timestamp) < utxoCacheInterval,
           !cachedUtxos.isEmpty {
            return cachedUtxos
        }

        let utxos = await ripened(try await NodePoolService.shared.getUtxosByAddresses([address]))
        updateWalletBalanceIfNeeded(address: address, utxos: utxos)
        cachedUtxos = utxos
        cachedUtxosTimestamp = Date()
        return utxos
    }

    /// Fetch UTXOs with automatic fallback - tries gRPC if connected, otherwise uses REST API
    /// This is useful for fee estimation where we don't want to block waiting for gRPC connection
    func fetchUtxosWithFallback(for address: String) async throws -> [UTXO] {
        // Check cache first
        if let timestamp = cachedUtxosTimestamp,
           Date().timeIntervalSince(timestamp) < utxoCacheInterval,
           !cachedUtxos.isEmpty {
            return cachedUtxos
        }

        // getUtxosByAddresses already has REST fallback built in
        let utxos = await ripened(try await NodePoolService.shared.getUtxosByAddresses([address]))
        updateWalletBalanceIfNeeded(address: address, utxos: utxos)
        cachedUtxos = utxos
        cachedUtxosTimestamp = Date()
        return utxos
    }

    func splitUtxosForSelfStash(_ utxos: [UTXO]) -> ([UTXO], [UTXO]) {
        guard let first = utxos.first else { return ([], []) }
        return ([first], Array(utxos.dropFirst()))
    }

    func sendOrQueueSelfStash(
        contactAddress: String,
        ourAlias: String,
        theirAlias: String?,
        isResponse: Bool,
        walletAddress: String,
        privateKey: Data,
        utxos: [UTXO],
        handshakeTx: KaspaRpcTransaction?,
        handshakeTxId: String?,
        senderScriptPubKey: Data?
    ) async {
        guard !utxos.isEmpty else {
            // Try to build from handshake change if possible
            if let handshakeTx = handshakeTx,
               let senderScriptPubKey = senderScriptPubKey,
               let change = changeUtxo(from: handshakeTx, txId: handshakeTxId, senderScript: senderScriptPubKey) {
                await submitSelfStashTx(
                    contactAddress: contactAddress,
                    ourAlias: ourAlias,
                    theirAlias: theirAlias,
                    isResponse: isResponse,
                    walletAddress: walletAddress,
                    privateKey: privateKey,
                    utxos: [change],
                    allowOrphan: true
                )
                return
            }

            queueSelfStash(contactAddress: contactAddress, ourAlias: ourAlias, theirAlias: theirAlias, isResponse: isResponse, owner: walletAddress)
            return
        }
        await submitSelfStashTx(
            contactAddress: contactAddress,
            ourAlias: ourAlias,
            theirAlias: theirAlias,
            isResponse: isResponse,
            walletAddress: walletAddress,
            privateKey: privateKey,
            utxos: utxos,
            allowOrphan: false
        )
    }

    func queueSelfStash(contactAddress: String, ourAlias: String, theirAlias: String?, isResponse: Bool, owner: String) {
        // stamped with its account: the queue is one key (audit 2026-12-10-5 L3)
        let job = PendingSelfStash(partnerAddress: contactAddress, ourAlias: ourAlias, theirAlias: theirAlias, isResponse: isResponse, owner: owner)
        pendingSelfStash.append(job)
        savePendingSelfStash()
        AppLog.log("%@", "[ChatService] Queued self-stash for \(contactAddress.suffix(10))")
    }

    // MARK: - Contact notes for chats without a handshake

    /// A chat that never had a handshake (deterministic aliases) leaves nothing on chain that a
    /// fresh import of the seed could find it by: its messages carry aliases derived from both
    /// keys, and an alias cannot be turned back into an address. So the first time you message
    /// such a contact, a contact-only `saved_handshake` note is written - the partner's address,
    /// encrypted to yourself, in a transaction to yourself - and `fetchSavedHandshakes` on the
    /// new device turns it back into the chat. Once per contact, and only after a complete
    /// read-back of the notes already on chain, so it never writes one that exists.
    func ensureContactStash(for contactAddress: String, flushQueuedStashes: Bool = true) {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress,
              contactAddress != wallet else { return }
        loadContactStashStateIfNeeded(wallet: wallet)
        guard contactStashIndexComplete,
              !contactStashKnownAddresses.contains(contactAddress),
              !pendingSelfStash.contains(where: { $0.partnerAddress == contactAddress && ($0.owner == nil || $0.owner == wallet) }),
              needsContactStash(contactAddress) else { return }
        let job = PendingSelfStash(partnerAddress: contactAddress, ourAlias: "", theirAlias: nil, isResponse: false, contactOnly: true, owner: wallet)
        pendingSelfStash.append(job)
        savePendingSelfStash()
        AppLog.log("%@", "[ChatService] Queued contact note for \(contactAddress.suffix(10))")
        if flushQueuedStashes { Task { [weak self] in await self?.attemptPendingSelfStashSends() } }
    }

    /// Only chats with no handshake need one: a handshake chat is found again by its handshake
    /// (and already writes its own note). Deterministic-only routing and no handshake message.
    private func needsContactStash(_ contactAddress: String) -> Bool {
        // A chat counts as deterministic-only when its only "legacy" aliases are its own deterministic ones: older builds
        // put those there on the first message sent, made the chat hybrid and so never wrote its note
        guard let state = routingStates[contactAddress],
              state.mode == .deterministicOnly || !state.hasRealLegacyAliases else { return false }
        if let conversation = conversations.first(where: { $0.contact.address == contactAddress }),
           conversation.messages.contains(where: { $0.messageType == .handshake }) {
            return false
        }
        return true
    }

    /// Old chats, from before notes were written for them: every chat without a handshake that
    /// you have sent a message in and that has no note gets one. Runs after each complete
    /// read-back (`fetchSavedHandshakes`); a chat already noted or queued is skipped, so it only
    /// ever writes what is missing. Each note is its own small transaction through the pending
    /// queue, which sends as many as there are spare coins and keeps the rest for the next sync.
    func backfillContactStashes() {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress else { return }
        loadContactStashStateIfNeeded(wallet: wallet)
        guard contactStashIndexComplete else { return }
        for conversation in conversations {
            let address = conversation.contact.address
            let hasSent = conversation.contact.hasSentOutgoingMessage
                || contactsManager.getContact(byAddress: address)?.hasSentOutgoingMessage == true
                || conversation.messages.contains(where: { $0.isOutgoing })
            guard hasSent else { continue }
            ensureContactStash(for: address, flushQueuedStashes: false)
        }
        // One send pass for the whole batch, not one per queued note.
        Task { [weak self] in await self?.attemptPendingSelfStashSends() }
    }

    /// Records that `contactAddress` has (or is getting) a note, for `wallet`: the account that sent it,
    /// never whichever is signed in once the send returns (audit 2026-12-10-5 L3).
    func noteContactStashed(_ contactAddress: String, wallet: String) {
        guard !contactAddress.isEmpty, WalletManager.shared.currentWallet?.publicAddress == wallet else { return }
        loadContactStashStateIfNeeded(wallet: wallet)
        guard contactStashKnownAddresses.insert(contactAddress).inserted else { return }
        saveContactStashState(wallet: wallet)
    }

    /// Called by `fetchSavedHandshakes` with every contact a note was read back for, and whether
    /// the read-back covered the whole history (a full scan).
    func recordContactStashes(_ addresses: Set<String>, completeScan: Bool, wallet: String) {
        loadContactStashStateIfNeeded(wallet: wallet)
        let before = contactStashKnownAddresses.count
        contactStashKnownAddresses.formUnion(addresses.filter { !$0.isEmpty })
        let becameComplete = completeScan && !contactStashIndexComplete
        if becameComplete { contactStashIndexComplete = true }
        if contactStashKnownAddresses.count != before || becameComplete {
            saveContactStashState(wallet: wallet)
        }
    }

    func loadContactStashStateIfNeeded(wallet: String) {
        guard contactStashStateWallet != wallet else { return }
        contactStashStateWallet = wallet
        let known = userDefaults.stringArray(forKey: "kachat_contact_stash_known_\(wallet)") ?? []
        contactStashKnownAddresses = Set(known)
        contactStashIndexComplete = userDefaults.bool(forKey: "kachat_contact_stash_complete_\(wallet)")
    }

    private func saveContactStashState(wallet: String) {
        userDefaults.set(Array(contactStashKnownAddresses), forKey: "kachat_contact_stash_known_\(wallet)")
        userDefaults.set(contactStashIndexComplete, forKey: "kachat_contact_stash_complete_\(wallet)")
    }

    /// Delete Account: the wallet's Message Requests and blocked list, its contact-note index
    /// (with their copies in memory), held payments, scan marks and import baseline.
    func removeAllData(forWallet wallet: String) {
        userDefaults.removeObject(forKey: chatRequestsKey(wallet))
        chatRequestCache.removeValue(forKey: wallet.lowercased())
        userDefaults.removeObject(forKey: "kachat_contact_stash_known_\(wallet)")
        userDefaults.removeObject(forKey: "kachat_contact_stash_complete_\(wallet)")
        if contactStashStateWallet == wallet {
            contactStashStateWallet = nil
            contactStashKnownAddresses = []
            contactStashIndexComplete = false
        }
        removeFetchingData(forWallet: wallet)
        removeWalletImportBaseline(forWallet: wallet)
        removeHistoryReadThrough(forWallet: wallet)
        removeUsedAddressCache(for: wallet) // audit 2026-12-10-3 L17
    }

    func submitSelfStashTx(
        contactAddress: String,
        ourAlias: String,
        theirAlias: String?,
        isResponse: Bool,
        walletAddress: String,
        privateKey: Data,
        utxos: [UTXO],
        allowOrphan: Bool
    ) async {
        do {
            let stashTx = try KasiaTransactionBuilder.buildHandshakeSelfStashTx(
                from: walletAddress,
                partnerAddress: contactAddress,
                ourAlias: ourAlias,
                theirAlias: theirAlias,
                isResponse: isResponse,
                senderPrivateKey: privateKey,
                utxos: utxos
            )
            let txId = try await NodePoolService.shared.submitTransaction(stashTx, allowOrphan: allowOrphan)
            recordPlainSend(stashTx, spent: utxos, txId: nil, changeScriptPubKey: nil)
            AppLog.log("%@", "[ChatService] Self-stash handshake submitted: \(txId.txId.prefix(12))…")
        } catch {
            AppLog.log("%@", "[ChatService] Failed to submit self-stash handshake tx: \(error.localizedDescription)")
            queueSelfStash(contactAddress: contactAddress, ourAlias: ourAlias, theirAlias: theirAlias, isResponse: isResponse, owner: walletAddress)
        }
    }

    func changeUtxo(from handshakeTx: KaspaRpcTransaction, txId: String?, senderScript: Data) -> UTXO? {
        guard let txId = txId else { return nil }
        for (idx, output) in handshakeTx.outputs.enumerated() {
            if output.scriptPublicKey.script == senderScript, output.value > 0 {
                return UTXO(
                    address: "",
                    outpoint: UTXO.Outpoint(transactionId: txId, index: UInt32(idx)),
                    amount: output.value,
                    scriptPublicKey: senderScript,
                    blockDaaScore: 0,
                    isCoinbase: false
                )
            }
        }
        return nil
    }

    /// Attempt to send any queued self-stash handshake transactions using current UTXOs
    func attemptPendingSelfStashSends() async {
        guard let wallet = WalletManager.shared.currentWallet,
              let privateKey = WalletManager.shared.getPrivateKey(),
              !pendingSelfStash.isEmpty,
              !isFlushingSelfStash else { return }
        // One pass at a time: two overlapping passes read the same queue, and the second could
        // spend the first one's fresh change on the same note - a duplicate and a second fee.
        isFlushingSelfStash = true
        defer { isFlushingSelfStash = false }

        do {
            let rpcManager = NodePoolService.shared
            if !rpcManager.isConnected {
                let settings = currentSettings
                try await rpcManager.connect(network: settings.networkType)
            }

            let utxos = await self.ripened(try await rpcManager.getUtxosByAddresses([wallet.publicAddress]))
            updateWalletBalanceIfNeeded(address: wallet.publicAddress, utxos: utxos)
            // Confirmed coins this app hasn't just spent: a reserved one is already in a mempool.
            let usable = unreservedUtxos(utxos.filter { $0.blockDaaScore > 0 && !$0.isCoinbase })
            guard !usable.isEmpty else { return }

            var remaining = usable
            var succeeded: [PendingSelfStash] = []

            // Only this account's jobs; one saved before jobs carried an owner is taken as this
            // account's (audit 2026-12-10-5 L3).
            for job in pendingSelfStash where job.owner == nil || job.owner == wallet.publicAddress {
                guard !remaining.isEmpty else { break }
                guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { break }
                let (first, rest) = splitUtxosForSelfStash(remaining)
                remaining = rest
                do {
                    let stashTx = job.contactOnly == true
                        ? try KasiaTransactionBuilder.buildContactSelfStashTx(
                            from: wallet.publicAddress,
                            partnerAddress: job.partnerAddress,
                            senderPrivateKey: privateKey,
                            utxos: first
                        )
                        : try KasiaTransactionBuilder.buildHandshakeSelfStashTx(
                            from: wallet.publicAddress,
                            partnerAddress: job.partnerAddress,
                            ourAlias: job.ourAlias,
                            theirAlias: job.theirAlias,
                            isResponse: job.isResponse,
                            senderPrivateKey: privateKey,
                            utxos: first
                        )
                    let (txId, endpoint) = try await rpcManager.submitTransaction(stashTx, allowOrphan: false)
                    recordPlainSend(stashTx, spent: first, txId: nil, changeScriptPubKey: nil)
                    AppLog.log("[ChatService] Self-stash submitted: \(txId.prefix(12))… via \(endpoint)")
                    succeeded.append(job)
                    // Noted only once it is actually on its way: the queue does not survive a
                    // wallet switch, and a note marked at queue time would never be written.
                    noteContactStashed(job.partnerAddress, wallet: wallet.publicAddress)
                } catch {
                    AppLog.log("%@", "[ChatService] Pending self-stash failed: \(error.localizedDescription)")
                }
            }

            if !succeeded.isEmpty {
                pendingSelfStash.removeAll { job in
                    succeeded.contains(where: { $0.id == job.id })
                }
                savePendingSelfStash()
            }
        } catch {
            AppLog.log("%@", "[ChatService] attemptPendingSelfStashSends error: \(error.localizedDescription)")
        }
    }

    /// Update a pending message with the real transaction ID
    @discardableResult
    func updatePendingMessage(_ pendingTxId: String, withRealTxId txId: String, contactAddress: String) -> Bool {
        if let convIndex = conversations.firstIndex(where: { $0.contact.address == contactAddress }) {
            if updatePendingMessage(in: convIndex, pendingTxId: pendingTxId, withRealTxId: txId) {
                removePendingOutgoingGlobally(pendingTxId)
                dropFailedTwins(contactAddress: conversations[convIndex].contact.address)
                return true
            }
        }

        if let convIndex = conversations.firstIndex(where: { conversation in
            conversation.messages.contains(where: { $0.txId == pendingTxId })
        }) {
            if updatePendingMessage(in: convIndex, pendingTxId: pendingTxId, withRealTxId: txId) {
                removePendingOutgoingGlobally(pendingTxId)
                dropFailedTwins(contactAddress: conversations[convIndex].contact.address)
                return true
            }
        }

        return false
    }

    @discardableResult
    func updatePendingMessage(in convIndex: Int, pendingTxId: String, withRealTxId txId: String) -> Bool {
        updateConversation(at: convIndex) { conversation in
            guard let msgIndex = conversation.messages.firstIndex(where: { $0.txId == pendingTxId }) else { return }
            let oldMessage = conversation.messages[msgIndex]
            if pendingTxId != txId {
                conversation.messages.removeAll(where: { $0.txId == txId })
            }
            let newMessage = ChatMessage(
                id: oldMessage.id,
                txId: txId,
                senderAddress: oldMessage.senderAddress,
                receiverAddress: oldMessage.receiverAddress,
                content: oldMessage.content,
                timestamp: oldMessage.timestamp,
                blockTime: oldMessage.blockTime,
                acceptingBlock: "mempool",
                isOutgoing: oldMessage.isOutgoing,
                messageType: oldMessage.messageType,
                deliveryStatus: .sent
            )
            conversation.messages[msgIndex] = newMessage
        }

        return true
    }

    /// Mark a pending message as failed (keeps it in the conversation for retry)
    /// A send whose outcome is unknown (`SendOutcomeUnknownError`): the row takes the
    /// transaction's own id and `.warning` ("Not confirmed", no Retry), and nothing retries it.
    /// Its delivered copy, read back under that id, replaces it as Sent.
    func markSendUnconfirmed(contactAddress: String, pendingTxId: String, pendingMessageId: UUID?, messageType: ChatMessage.MessageType, txId: String) {
        let messageId = pendingMessageId ?? resolveMessageIdForPending(contactAddress: contactAddress, pendingTxId: pendingTxId)
        if let messageId {
            _ = updatePendingMessageById(messageId, newTxId: txId, contactAddress: contactAddress, deliveryStatus: .warning)
        }
        markOutgoingAttemptSubmitted(
            messageId: messageId,
            pendingTxId: pendingTxId,
            contactAddress: contactAddress,
            messageType: messageType,
            txId: txId
        )
        clearNoInputRetryState(for: pendingTxId)
    }

    func markPendingMessageFailed(_ pendingTxId: String, contactAddress: String) {
        if let convIndex = conversations.firstIndex(where: { $0.contact.address == contactAddress }) {
            updateConversation(at: convIndex) { conversation in
                if let msgIndex = conversation.messages.firstIndex(where: { $0.txId == pendingTxId }) {
                    let oldMessage = conversation.messages[msgIndex]
                    let updatedMessage = ChatMessage(
                        id: oldMessage.id,
                        txId: oldMessage.txId,
                        senderAddress: oldMessage.senderAddress,
                        receiverAddress: oldMessage.receiverAddress,
                        content: oldMessage.content,
                        timestamp: oldMessage.timestamp,
                        blockTime: oldMessage.blockTime,
                        acceptingBlock: oldMessage.acceptingBlock,
                        isOutgoing: oldMessage.isOutgoing,
                        messageType: oldMessage.messageType,
                        deliveryStatus: .failed
                    )
                    conversation.messages[msgIndex] = updatedMessage
                }
            }
        }
        markOutgoingAttemptFailed(messageId: resolveMessageIdForPending(contactAddress: contactAddress, pendingTxId: pendingTxId), pendingTxId: pendingTxId)
        removePendingOutgoing(contactAddress: contactAddress, pendingTxId: pendingTxId)
        clearNoInputRetryState(for: pendingTxId)
        // its copy may already be here
        dropFailedTwins(contactAddress: contactAddress)
    }

    func resetPendingMessage(_ pendingTxId: String, contactAddress: String) {
        // a copy read back is matched to this try, not only to when the message was written
        outgoingTriedAt[pendingTxId] = Date()
        if let convIndex = conversations.firstIndex(where: { $0.contact.address == contactAddress }) {
            updateConversation(at: convIndex) { conversation in
                if let msgIndex = conversation.messages.firstIndex(where: { $0.txId == pendingTxId }) {
                    let oldMessage = conversation.messages[msgIndex]
                    let updatedMessage = ChatMessage(
                        id: oldMessage.id,
                        txId: oldMessage.txId,
                        senderAddress: oldMessage.senderAddress,
                        receiverAddress: oldMessage.receiverAddress,
                        content: oldMessage.content,
                        timestamp: oldMessage.timestamp,
                        blockTime: oldMessage.blockTime,
                        acceptingBlock: oldMessage.acceptingBlock,
                        isOutgoing: oldMessage.isOutgoing,
                        messageType: oldMessage.messageType,
                        deliveryStatus: .pending
                    )
                    conversation.messages[msgIndex] = updatedMessage
                }
            }
        }
        if let convIndex = conversations.firstIndex(where: { $0.contact.address == contactAddress }) {
            let pending = conversations[convIndex].messages.first(where: { $0.txId == pendingTxId })
            if let pending {
                enqueuePendingOutgoing(contactAddress: contactAddress, pendingTxId: pendingTxId, messageType: pending.messageType, timestamp: pending.timestamp)
            }
        }
    }

    /// How far apart a Failed row's send and a copy read back may be for the copy to be that send.
    nonisolated static let failedRowTakeoverWindowMs: Int64 = 5 * 60 * 1000

    func updateOutgoingPendingMessageIfMatch(
        contactAddress: String,
        newTxId: String,
        content: String,
        messageType: ChatMessage.MessageType,
        copyTimeMs: UInt64? = nil
    ) -> Bool {
        guard let convIndex = conversations.firstIndex(where: { $0.contact.address == contactAddress }) else {
            return false
        }

        let triedAt = outgoingTriedAt
        var didUpdate = false
        updateConversation(at: convIndex) { conversation in
            if let existingIndex = conversation.messages.firstIndex(where: { $0.txId == newTxId }) {
                let existing = conversation.messages[existingIndex]
                if existing.isOutgoing && existing.deliveryStatus != .sent {
                    let updated = ChatMessage(
                        id: existing.id,
                        txId: existing.txId,
                        senderAddress: existing.senderAddress,
                        receiverAddress: existing.receiverAddress,
                        content: existing.content,
                        timestamp: existing.timestamp,
                        blockTime: existing.blockTime,
                        acceptingBlock: existing.acceptingBlock ?? "mempool",
                        isOutgoing: existing.isOutgoing,
                        messageType: existing.messageType,
                        deliveryStatus: .sent
                    )
                    conversation.messages[existingIndex] = updated
                }
                didUpdate = true
                return
            }

            // Pending rows are never matched by content (duplicates are allowed): promotion is
            // by queue order. A Failed row has no place in that queue, and the seed reads sent
            // messages now, so its own copy is known by its content. A live send of the same
            // text is the likelier source and goes first. No match inserts a new row.
            // Only a copy sent close to the Failed row's own time (audit 2026-11-29 C3): an old
            // identical message read back from history, or sent from another device, turned an
            // unrelated Failed one into Sent. A copy with no time yet (the mempool) is new.
            let copyMs: Int64 = copyTimeMs.flatMap { $0 > 0 ? Int64(clamping: $0) : nil }
                ?? Int64(Date().timeIntervalSince1970 * 1000)
            func sentNear(_ row: ChatMessage) -> Bool {
                let times = [row.timestamp, triedAt[row.txId]].compactMap { $0 }
                return times.contains { abs(copyMs - Int64($0.timeIntervalSince1970 * 1000)) <= Self.failedRowTakeoverWindowMs }
            }
            guard !content.isEmpty,
                  !conversation.messages.contains(where: {
                      $0.isOutgoing && $0.deliveryStatus == .pending && $0.messageType == messageType && $0.content == content
                  }),
                  let failed = conversation.messages
                      .filter({ $0.isOutgoing && $0.deliveryStatus == .failed && $0.messageType == messageType && $0.content == content && sentNear($0) })
                      .sorted(by: Self.isMessageOrderedBefore)
                      .first,
                  let failedIndex = conversation.messages.firstIndex(where: { $0.id == failed.id }) else { return }
            conversation.messages[failedIndex] = ChatMessage(
                id: failed.id,
                txId: newTxId,
                senderAddress: failed.senderAddress,
                receiverAddress: failed.receiverAddress,
                content: failed.content,
                timestamp: failed.timestamp,
                blockTime: failed.blockTime,
                acceptingBlock: failed.acceptingBlock ?? "mempool",
                isOutgoing: failed.isOutgoing,
                messageType: failed.messageType,
                deliveryStatus: .sent
            )
            didUpdate = true
        }

        return didUpdate
    }

    @discardableResult
    /// A Not confirmed row (`markSendUnconfirmed`) whose transaction has now been read back from
    /// the network becomes Sent. Its own content stays: the copy read back may be a placeholder.
    func settleUnconfirmedSend(txId: String, contactAddress: String) -> Bool {
        guard let index = conversations.firstIndex(where: { $0.contact.address == contactAddress }),
              let msgIndex = conversations[index].messages.firstIndex(where: {
                  $0.txId == txId && $0.isOutgoing && $0.deliveryStatus == .warning
              }) else { return false }
        let existing = conversations[index].messages[msgIndex]
        updateConversation(at: index) { conversation in
            conversation.messages[msgIndex] = ChatMessage(
                id: existing.id,
                txId: existing.txId,
                senderAddress: existing.senderAddress,
                receiverAddress: existing.receiverAddress,
                content: existing.content,
                timestamp: existing.timestamp,
                blockTime: existing.blockTime,
                acceptingBlock: existing.acceptingBlock ?? "mempool",
                isOutgoing: true,
                messageType: existing.messageType,
                deliveryStatus: .sent
            )
        }
        saveMessages()
        dropFailedTwins(contactAddress: contactAddress)
        sendOwedSpendingNoticeIfAny(txId: txId, contactAddress: contactAddress)
        return true
    }

    /// `deliveryStatus`: `.sent` normally, `.warning` for a send whose outcome is unknown.
    func updatePendingMessageById(
        _ messageId: UUID,
        newTxId: String,
        contactAddress: String? = nil,
        deliveryStatus: ChatMessage.DeliveryStatus = .sent
    ) -> Bool {
        let targetIndex: Int?
        if let contactAddress,
           let index = conversations.firstIndex(where: { $0.contact.address == contactAddress }) {
            targetIndex = index
        } else {
            targetIndex = conversations.firstIndex(where: { conversation in
                conversation.messages.contains(where: { $0.id == messageId })
            })
        }

        guard let convIndex = targetIndex else { return false }

        var didUpdate = false
        var oldPendingTxId: String?
        updateConversation(at: convIndex) { conversation in
            guard let msgIndex = conversation.messages.firstIndex(where: { $0.id == messageId }) else { return }
            let oldMessage = conversation.messages[msgIndex]
            oldPendingTxId = oldMessage.txId
            if oldMessage.txId != newTxId {
                conversation.messages.removeAll(where: { $0.txId == newTxId })
            }
            let newMessage = ChatMessage(
                id: oldMessage.id,
                txId: newTxId,
                senderAddress: oldMessage.senderAddress,
                receiverAddress: oldMessage.receiverAddress,
                content: oldMessage.content,
                timestamp: oldMessage.timestamp,
                blockTime: oldMessage.blockTime,
                acceptingBlock: deliveryStatus == .sent ? "mempool" : oldMessage.acceptingBlock,
                isOutgoing: oldMessage.isOutgoing,
                messageType: oldMessage.messageType,
                deliveryStatus: deliveryStatus
            )
            conversation.messages[msgIndex] = newMessage
            didUpdate = true
        }

        guard didUpdate, let oldPendingTxId else { return false }
        removePendingOutgoingGlobally(oldPendingTxId)
        outgoingTriedAt[oldPendingTxId] = nil
        if deliveryStatus == .sent { dropFailedTwins(contactAddress: conversations[convIndex].contact.address) }
        return true
    }

    /// `content`: the copy's readable text, nil when it can't be read; with it, only a pending row
    /// of the same text sent near the copy's time is taken (audit 2026-12-10-3 M4).
    func updateOldestPendingOutgoingMessage(
        contactAddress: String,
        newTxId: String,
        messageType: ChatMessage.MessageType,
        content: String? = nil,
        copyTimeMs: UInt64? = nil
    ) -> Bool {
        guard let convIndex = conversations.firstIndex(where: { $0.contact.address == contactAddress }) else {
            return false
        }

        var didUpdate = false
        var oldPendingTxId: String?
        updateConversation(at: convIndex) { conversation in
            // Pending rows only. A Not confirmed row already carries its own transaction id: only
            // its own copy settles it (`settleUnconfirmedSend`). A Failed row is settled by its
            // content (`updateOutgoingPendingMessageIfMatch`), never by being the oldest: this
            // used to turn it into Sent on another message's transaction.
            let candidates = conversation.messages
                .filter {
                    $0.isOutgoing && $0.deliveryStatus == .pending && $0.messageType == messageType
                        && Self.pendingRow($0, matchesCopy: content, copyTimeMs: copyTimeMs)
                }
                .sorted(by: Self.isMessageOrderedBefore)
            guard let candidate = candidates.first,
                  let msgIndex = conversation.messages.firstIndex(where: { $0.id == candidate.id }) else { return }

            if candidate.txId != newTxId {
                conversation.messages.removeAll(where: { $0.txId == newTxId })
            }
            oldPendingTxId = candidate.txId
            let newMessage = ChatMessage(
                id: candidate.id,
                txId: newTxId,
                senderAddress: candidate.senderAddress,
                receiverAddress: candidate.receiverAddress,
                content: candidate.content,
                timestamp: candidate.timestamp,
                blockTime: candidate.blockTime,
                acceptingBlock: candidate.acceptingBlock ?? "mempool",
                isOutgoing: candidate.isOutgoing,
                messageType: candidate.messageType,
                deliveryStatus: .sent
            )
            conversation.messages[msgIndex] = newMessage
            didUpdate = true
        }

        guard didUpdate, let oldPendingTxId else { return false }
        removePendingOutgoing(contactAddress: contactAddress, pendingTxId: oldPendingTxId)
        return true
    }

    /// A payment read back that matched no pending row by time (the phone's clock off by more than
    /// `pendingTakeoverWindowMs`): taken over by the one pending payment of the same amount in that
    /// chat, never when there are two (audit 2026-12-10-4 L1).
    func takeOverOnlyPendingPayment(contactAddress: String, newTxId: String, copyContent: String) -> Bool {
        guard let conversation = conversations.first(where: { $0.contact.address == contactAddress }) else { return false }
        func amountKey(_ content: String) -> String {
            if let sompi = parseKasAmountFromPaymentContent(content) { return "sompi:\(sompi)" }
            // not an English line: the text before the memo, as this phone wrote both
            let head = content.components(separatedBy: " — ").first ?? content
            return "text:\(head.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        let wanted = amountKey(copyContent)
        let pendingPayments = conversation.messages.filter {
            $0.isOutgoing && $0.deliveryStatus == .pending && $0.messageType == .payment && $0.txId != newTxId
        }
        let sameAmount = pendingPayments.filter { amountKey($0.content) == wanted }
        guard sameAmount.count == 1, let only = sameAmount.first else { return false }
        return updatePendingMessage(only.txId, withRealTxId: newTxId, contactAddress: contactAddress)
    }

    func markConversationAsRead(_ conversation: Conversation) async {
        Self.clearDeliveredNotifications(threadIdentifier: conversation.contact.address)
        // the account this chat is read in: a switch during the store read leaves the other account's chats as they are
        // (audit 2026-12-08-3 L10)
        let owner = WalletManager.shared.currentWallet?.publicAddress
        let chat = UnreadReactions.Place.chat(conversation.contact.address)
        let seenReactions = UnreadReactions.shared.txIds(chat)
        if conversations.contains(where: { $0.id == conversation.id }) {
            // Use both in-memory window and persistent store cursor so pagination does not
            // block read marker advancement.
            let lastInMemoryIncoming = conversation.messages
                .filter { !$0.isOutgoing }
                .max(by: { $0.blockTime < $1.blockTime })
            let storeCursor = await messageStore.fetchLatestIncomingCursor(contactAddress: conversation.contact.address)
            let inMemoryBlockTime = Int64(clamping: lastInMemoryIncoming?.blockTime ?? 0) // audit 2026-12-10-3 L4
            let storeBlockTime = storeCursor?.blockTime ?? 0

            // Found again after the await: the list can reorder or shrink meanwhile, and an index
            // kept across it could clear another chat's unread count.
            guard WalletManager.shared.currentWallet?.publicAddress == owner,
                  let index = conversations.firstIndex(where: { $0.contact.address == conversation.contact.address }) else { return }
            UnreadReactions.shared.read(chat, only: seenReactions)
            let targetBlockTime = max(inMemoryBlockTime, storeBlockTime)
            // one that came in during the store read wasn't seen: it stays unread (audit 2026-12-17-2)
            let seen = Set(conversation.messages.map(\.txId))
            let cameIn = conversations[index].messages.filter {
                !$0.isOutgoing && !seen.contains($0.txId) && Int64(clamping: $0.blockTime) > targetBlockTime
            }.count + UnreadReactions.shared.count(chat)
            updateConversation(at: index, persist: false) { updated in
                updated.unreadCount = cameIn
            }
            // Persist unread reset immediately so reloads cannot resurrect
            // a stale unread badge when the read cursor does not advance.
            messageStore.updateConversationUnread(contactAddress: conversation.contact.address, unreadCount: cameIn)

            // Persist the read position (debounced)
            if targetBlockTime > 0 {
                // Keep the in-memory read cursor current so a later full re-sync doesn't re-mark
                // these just-read messages as unread (see `readCursorByAddress`).
                readCursorByAddress[conversation.contact.address] = max(readCursorByAddress[conversation.contact.address] ?? 0, targetBlockTime)
                let targetTxId: String?
                if storeBlockTime > inMemoryBlockTime {
                    targetTxId = storeCursor?.txId
                } else {
                    targetTxId = lastInMemoryIncoming?.txId
                }
                AppLog.log(
                    "[ChatService] Marking conversation %@ as read at blockTime=%lld (inMemory=%lld, store=%lld)",
                    String(conversation.contact.address.suffix(8)),
                    targetBlockTime,
                    inMemoryBlockTime,
                    storeBlockTime
                )
                // Awaited (not fire-and-forget) so this function's caller only returns once the
                // read cursor is durably on disk - otherwise a force-quit landing between "read
                // the chat" and the still-in-flight Core Data save could lose it, and a whole
                // batch of already-read messages would come back as unread on next launch.
                await ReadStatusSyncManager.shared.markAsReadAndWait(
                    contactAddress: conversation.contact.address,
                    lastReadTxId: targetTxId,
                    lastReadBlockTime: UInt64(targetBlockTime)
                )
            }
        }
    }

    /// Manually flags a whole conversation as unread again (chat list swipe/bulk action) - the
    /// counterpart to `markConversationAsRead`. Sets a nominal unread count of 1 rather than
    /// recomputing an exact unseen-message tally, matching how "mark as unread" works in other
    /// mail/chat apps: a manual triage flag for the badge, not a literal count. Doesn't touch the
    /// `lastReadTxId`/`lastReadBlockTime` read cursor - that cursor drives push-reliability/backfill
    /// bookkeeping, a separate concern from this local, user-initiated triage flag.
    func markConversationAsUnread(_ conversation: Conversation) {
        guard let index = conversations.firstIndex(where: { $0.id == conversation.id }),
              conversation.unreadCount == 0 else { return }
        updateConversation(at: index, persist: false) { updated in
            updated.unreadCount = 1
        }
        messageStore.updateConversationUnread(contactAddress: conversation.contact.address, unreadCount: 1)
    }

    /// Bulk "Mark as Read" for multi-selected conversations in the chat list.
    func markConversationsAsRead(_ conversations: [Conversation]) async {
        for conversation in conversations where conversation.unreadCount > 0 {
            await markConversationAsRead(conversation)
        }
    }

    /// Bulk "Mark as Unread" for multi-selected conversations in the chat list.
    func markConversationsAsUnread(_ conversations: [Conversation]) {
        for conversation in conversations where conversation.unreadCount == 0 {
            markConversationAsUnread(conversation)
        }
    }

    // MARK: - Private Methods

    /// Check the Kasia indexer for a handshake matching the given txId
    /// Used as fallback when the Kaspa REST API doesn't return the transaction payload
}

/// Response of `GET /addresses/{address}/transactions-count` on the Kaspa REST API — the
/// one-integer body backing `spendingAddressUsedState`. Extra fields (e.g. `limit_exceeded`
/// on newer servers) are ignored by the decoder.
private struct KaspaAddressTransactionsCountResponse: Decodable {
    let total: Int
}

/// Messages deleted on this device (Select, then Delete), per account, for 1:1 chats and groups.
/// Deleting only removes the local copy; the chain still has the message, so every sync, the open
/// chat's poll and a chat archive import would bring it back without this list. Every way a
/// message gets added checks it (`ChatService.addMessageToConversation`, the archive import,
/// `GroupChatService`'s incoming message). Device-local like the delete itself, and removed with
/// the account (`WalletManager.removeLocalData`).
@MainActor
enum DeletedMessageLog {
    enum Kind: String { case chat, group }

    /// Oldest dropped first past this: a delete thousands of deletes ago may come back.
    private static let limit = 20_000
    private static var cache: [String: (order: [String], ids: Set<String>)] = [:]

    private static func key(_ kind: Kind, wallet: String) -> String {
        "kachat_deleted_\(kind.rawValue)_messages_v1.\(wallet.lowercased())"
    }

    private static func entry(_ kind: Kind, wallet: String) -> (key: String, order: [String], ids: Set<String>) {
        let key = key(kind, wallet: wallet)
        if let cached = cache[key] { return (key, cached.order, cached.ids) }
        let order = UserDefaults.standard.stringArray(forKey: key) ?? []
        let ids = Set(order)
        cache[key] = (order, ids)
        return (key, order, ids)
    }

    static func all(_ kind: Kind) -> Set<String> {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress else { return [] }
        return entry(kind, wallet: wallet).ids
    }

    static func contains(_ txId: String, kind: Kind) -> Bool {
        guard !txId.isEmpty, let wallet = WalletManager.shared.currentWallet?.publicAddress else { return false }
        return entry(kind, wallet: wallet).ids.contains(txId)
    }

    static func add(_ txIds: Set<String>, kind: Kind) {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress else { return }
        var (key, order, ids) = entry(kind, wallet: wallet)
        for txId in txIds where !txId.isEmpty && !ids.contains(txId) {
            order.append(txId)
            ids.insert(txId)
        }
        if order.count > limit {
            let dropped = order.prefix(order.count - limit)
            ids.subtract(dropped)
            order.removeFirst(dropped.count)
        }
        cache[key] = (order, ids)
        UserDefaults.standard.set(order, forKey: key)
    }

    /// Delete Account: the account's lists go with it.
    static func forget(wallet: String) {
        for kind in [Kind.chat, .group] {
            let key = key(kind, wallet: wallet)
            cache.removeValue(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

/// The post a KaPosts tip is for (KAPOSTS_INDEXER.md 5.11): its txid and its author's pubkey.
struct KaPostTip: Equatable {
    let postId: String
    let authorPubkey: String
}

/// Which chat payments are KaPost tips (`kchat:1:tip:`), and the post each one tipped: the chat
/// card says "Received tip" / "Sent tip" and opens that post. Filled when a tip is sent, by the
/// notification extension when a tip's push comes (App Group `kapost_tips_v1`, keep the two in
/// step), and otherwise by reading the payment's transaction once (`resolve`). Not-a-tip answers
/// are remembered too, so each payment is read at most once.
@MainActor
final class KaPostTipLedger: ObservableObject {
    static let shared = KaPostTipLedger()
    static let sharedKey = "kapost_tips_v1"
    private static let notTipKey = "kapost_tips_none_v1"
    private static let limit = 2000

    /// Bumped when an answer lands, so cards re-render.
    @Published private(set) var revision = 0
    private var notTip: Set<String>
    private var resolving: Set<String> = []

    private init() {
        notTip = Set(UserDefaults.standard.stringArray(forKey: Self.notTipKey) ?? [])
        // The notification extension files tips while K is in the background: read them again
        // when it comes back.
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // cards re-read only when the extension filed something meanwhile: every foreground redrew every
                // payment card (audit 2026-12-10 L9)
                let loaded = (self.defaults?.dictionary(forKey: Self.sharedKey) as? [String: String]) ?? [:]
                guard loaded != self.tipsCache else { return }
                self.tipsCache = loaded
                self.revision += 1
            }
        }
    }

    private let defaults = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier)

    /// The App Group's tips, held in memory: every payment card asks on every draw, and reading
    /// them bridged the whole dictionary (up to 2,000 entries) each time.
    private var tipsCache: [String: String]?

    private var tips: [String: String] {
        if let tipsCache { return tipsCache }
        let loaded = (defaults?.dictionary(forKey: Self.sharedKey) as? [String: String]) ?? [:]
        tipsCache = loaded
        return loaded
    }
    private var notTipSaveScheduled = false

    /// Every payment known to be a tip, lowercased.
    var txIds: Set<String> { Set(tips.keys) }

    /// The tipped post's txid, when this payment is a known tip.
    func postId(for txId: String) -> String? {
        tips[txId.lowercased()]
    }

    func record(txId: String, postId: String) {
        let key = txId.lowercased()
        guard !key.isEmpty, !postId.isEmpty else { return }
        // Read from the App Group, not the cache: the notification extension files tips there
        // while K is open, and writing back a stale copy erased them (audit 2026-11-24 #15).
        var all = (defaults?.dictionary(forKey: Self.sharedKey) as? [String: String]) ?? [:]
        guard all[key] != postId.lowercased() else {
            tipsCache = all
            return
        }
        all[key] = postId.lowercased()
        // Over the limit: others go, never the tip just filed.
        if all.count > Self.limit {
            for other in all.keys where other != key {
                all[other] = nil
                if all.count <= Self.limit { break }
            }
        }
        defaults?.set(all, forKey: Self.sharedKey)
        tipsCache = all
        revision += 1
    }

    /// Reads the payment's transaction once to learn whether it is a tip; the card re-renders
    /// when it is. Pending sends (no txid yet) are skipped.
    func resolve(txId: String) {
        Task { _ = await tipPostId(txId: txId) }
    }

    /// The tipped post's txid, reading the payment's transaction when it isn't known yet; nil
    /// for a payment that isn't a tip (or can't be read right now).
    enum TipAnswer: Equatable { case tip(String), notTip, unknown }

    /// `tipPostId` that tells "not a tip" from "couldn't read it" (audit 2026-12-07-4 L6).
    func tipAnswer(txId: String) async -> TipAnswer {
        let key = txId.lowercased()
        guard key.count == 64 else { return .notTip }
        if let post = await tipPostId(txId: key) { return .tip(post) }
        return notTip.contains(key) ? .notTip : .unknown
    }

    func tipPostId(txId: String) async -> String? {
        let key = txId.lowercased()
        if let known = tips[key] { return known }
        guard key.count == 64, !notTip.contains(key), !resolving.contains(key) else { return nil }
        resolving.insert(key)
        let tx = await ChatService.shared.fetchKaspaTransaction(txId: key)
        resolving.remove(key)
        guard let tx else { return nil }  // not readable now: asked again next time
        if let payloadHex = tx.payload,
           let data = Data(hexString: payloadHex),
           let parts = ChatService.tipParts(data) {
            record(txId: key, postId: parts.postId)
            return parts.postId.lowercased()
        }
        notTip.insert(key)
        // saved once for a burst of answers (a chat's cards resolve together as it scrolls), not
        // rewritten whole for each one
        if !notTipSaveScheduled {
            notTipSaveScheduled = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self else { return }
                self.notTipSaveScheduled = false
                var list = Array(self.notTip)
                if list.count > Self.limit { list = Array(list.suffix(Self.limit)) }
                UserDefaults.standard.set(list, forKey: Self.notTipKey)
            }
        }
        return nil
    }

    /// Delete Account.
    func clear() {
        defaults?.removeObject(forKey: Self.sharedKey)
        UserDefaults.standard.removeObject(forKey: Self.notTipKey)
        tipsCache = nil
        notTip = []
        revision += 1
    }
}

/// A background task held while a multi-part photo or voice note sends, ended exactly once:
/// by `end()` or by iOS's expiry, whichever comes first (audit 2026-12-06 M7).
@MainActor
final class MediaPartsBackgroundTask {
    private var id: UIBackgroundTaskIdentifier = .invalid

    /// `onExpiry` runs when iOS ends the time first, before the task is ended.
    init(name: String, onExpiry: (@MainActor () -> Void)? = nil) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            onExpiry?()
            self?.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}


/// The fee a 1:1 message's first try was sent with, by its pending id, so each retry pays the same (audit 2026-12-08-2 M2).
@MainActor
enum OutgoingMessageFees {
    private static var byPending: [String: UInt64] = [:]
    private static var scaleByPending: [String: Double] = [:]

    /// The fee to send with: the one given (remembered), else the one remembered for this pending id.
    static func fee(_ given: UInt64?, for pendingTxId: String) -> UInt64? {
        guard let given else { return byPending[pendingTxId] }
        // room made before it goes in, never by dropping it (audit 2026-12-08-3 L2)
        if byPending[pendingTxId] == nil, byPending.count >= 500 { byPending.remove(at: byPending.startIndex) }
        byPending[pendingTxId] = given
        return given
    }

    /// The speed to price with: the one given (remembered when faster than Normal), else the one remembered.
    static func scale(_ given: Double, for pendingTxId: String) -> Double {
        guard given > 1.0001 else { return scaleByPending[pendingTxId] ?? given }
        if scaleByPending[pendingTxId] == nil, scaleByPending.count >= 500 { scaleByPending.remove(at: scaleByPending.startIndex) }
        scaleByPending[pendingTxId] = given
        return given
    }

    /// It went: nothing to keep for a retry (audit 2026-12-08-3 L2).
    static func forget(_ pendingTxId: String) {
        byPending[pendingTxId] = nil
        scaleByPending[pendingTxId] = nil
    }
}


/// Whether the last coin read that could tell had a node answer: screens that would say "Checking…" for the whole outage
/// say no node answered instead (audit 2026-12-08-2 L23). Publishes only on a change.
@MainActor
final class NodeAnswerWatch: ObservableObject {
    static let shared = NodeAnswerWatch()
    @Published private(set) var noNode = false

    func noted(nodeAnswered: Bool) {
        if noNode == nodeAnswered { noNode = !nodeAnswered }
    }

    /// "Checking…", or why it can't be checked.
    static var checking: String {
        shared.noNode ? ChatService.noNodeAnsweredMessage : AppLocalization.string("Checking…")
    }
}
