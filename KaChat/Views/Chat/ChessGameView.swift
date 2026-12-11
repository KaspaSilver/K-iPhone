import SwiftUI
import Combine

/// Full-screen interactive chess board, opened by tapping a chess card in a 1:1 chat
/// (`MessageBubbleView.chessBubble`). Board state is entirely derived from the conversation's
/// messages (see `ChessGameService.summarize`) - re-derived fresh from `chatService.conversations`
/// on every render, so a new move arriving while this view is open updates it automatically, the
/// same way any other message-driven view in this app stays live.
struct ChessGameView: View {
    let gameId: String
    let contact: Contact

    @EnvironmentObject var chatService: ChatService
    @EnvironmentObject var walletManager: WalletManager
    @Environment(\.dismiss) private var dismiss

    @State private var selectedSquare: ChessSquare?
    @State private var pendingPromotionMove: ChessMove?
    @State private var showResignConfirm = false
    @State private var isSending = false
    @State private var error: String?
    @FocusState private var isComposerFocused: Bool

    // `summary`/`chatMessages` used to be computed properties re-derived from `messages` on every
    // access - fine for the board alone (state changes were infrequent, one per square tap), but
    // once a text composer was added, typing put `chatDraft` on this same view's `@State`, and
    // *every keystroke* re-evaluated `body`, which re-ran `ChessGameService.summarize` (a full
    // game replay) and a JSON-sniffing filter+sort over the whole conversation - on every
    // character. Caching them here, refreshed only via `.task(id: messagesDigest)` (which only
    // re-fires when the underlying messages actually change), fixes that regardless of what else
    // on this view re-renders.
    @State private var summary: ChessGameSummary?
    @State private var chatMessages: [ChatMessage] = []

    // MARK: Timed-game clock state
    //
    // Casual async-chat clock semantics: my clock runs ONLY while this board is open on my
    // device AND it's my turn AND the game is in progress. Closing the board (or backgrounding
    // the app) pauses it - the opponent may be offline for hours, so the clock measures thinking
    // time at the board, not wall time. The opponent's chip just shows the last-known value from
    // their most recent move's `clockMs`; their actual thinking happens on their device.

    /// Open-board thinking milliseconds for my current turn banked before the stretch now
    /// running (`clockRunStart`). Saved to `ChessClockStore` when the clock stops and every 5 s
    /// while it runs, so a force-quit mid-think refunds at most a few seconds.
    @State private var turnBankedMs: Int64 = 0
    /// When the clock's current running stretch began; nil whenever it isn't running. The
    /// elapsed time is worked out from this date, so nothing ticks to keep it: the chips draw
    /// themselves on their own timeline (`ChessClockChip`). It was a 5x/s timer writing state
    /// (the whole board redrew) and UserDefaults, in untimed games too (audit 2026-11-25 B14).
    @State private var clockRunStart: Date?
    /// The board is on screen: closing it pauses my clock.
    @State private var isBoardVisible = false
    /// Guards the automatic timeout resignation so flagging only ever sends one `chess_resign`.
    @State private var didSendTimeoutResign = false
    @Environment(\.scenePhase) private var scenePhase

    private var myAddress: String? {
        walletManager.currentWallet?.publicAddress
    }

    /// Deduped the same way `ChatDetailView.rebuildMessageSnapshotIfNeeded` dedupes the main chat -
    /// the underlying store can legitimately hold more than one `ChatMessage` for what's really a
    /// single logical message (a local pending/placeholder entry plus the confirmed on-chain
    /// version, or "Sent via another device" placeholders resolving to real content later).
    /// `ChatDetailView` already handles this for the main thread; this view was reading the raw,
    /// undeduped list directly, which showed as duplicate rows in the mini chat history -
    /// especially noticeable for voice messages, which always go through that pending->confirmed
    /// transition.
    private var messages: [ChatMessage] {
        let source = chatService.conversations.first(where: { $0.contact.address == contact.address })?.messages ?? []
        let sorted = source.sorted(by: isMessageOrderedBefore)
        var byId: [UUID: ChatMessage] = [:]
        for message in sorted {
            if let existing = byId[message.id] {
                if shouldPrefer(message, over: existing) {
                    byId[message.id] = message
                }
            } else {
                byId[message.id] = message
            }
        }
        var byTxId: [String: ChatMessage] = [:]
        for message in byId.values {
            let key = message.txId.isEmpty ? message.id.uuidString : message.txId
            if let existing = byTxId[key] {
                if shouldPrefer(message, over: existing) {
                    byTxId[key] = message
                }
            } else {
                byTxId[key] = message
            }
        }
        return byTxId.values.sorted(by: isMessageOrderedBefore)
    }

    private func isMessageOrderedBefore(_ lhs: ChatMessage, _ rhs: ChatMessage) -> Bool {
        if lhs.blockTime != rhs.blockTime { return lhs.blockTime < rhs.blockTime }
        if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
        if lhs.id != rhs.id { return lhs.id.uuidString < rhs.id.uuidString }
        return lhs.txId < rhs.txId
    }

    private func shouldPrefer(_ candidate: ChatMessage, over existing: ChatMessage) -> Bool {
        let existingPlaceholder = isPlaceholderContent(existing.content)
        let candidatePlaceholder = isPlaceholderContent(candidate.content)
        if existingPlaceholder != candidatePlaceholder {
            return !candidatePlaceholder
        }
        if existing.deliveryStatus != candidate.deliveryStatus,
           candidate.deliveryStatus.priority != existing.deliveryStatus.priority {
            return candidate.deliveryStatus.priority > existing.deliveryStatus.priority
        }
        return isMessageOrderedBefore(existing, candidate)
    }

    private func isPlaceholderContent(_ content: String) -> Bool {
        ChatService.isPlaceholderContent(content)
    }

    /// Cheap-relative-to-a-full-replay digest driving `.task(id:)` below - still O(N), but just a
    /// hash combine per message rather than a full chess-engine replay or a JSON parse attempt
    /// per message, and (post composer-extraction) it's no longer evaluated on every keystroke.
    private var messagesDigest: Int {
        var hasher = Hasher()
        hasher.combine(messages.count)
        for message in messages {
            hasher.combine(message.id)
            hasher.combine(message.txId)
            hasher.combine(message.deliveryStatus)
            // A placeholder resolving to its real text keeps its id and txId.
            hasher.combine(message.content)
        }
        return hasher.finalize()
    }

    private func refreshCache() {
        guard let myAddress else {
            summary = nil
            chatMessages = []
            return
        }
        // A running stretch is saved against the turn it belongs to before the summary moves on.
        if clockRunStart != nil {
            persistClock()
            clockRunStart = nil
        }
        summary = ChessGameService.summarize(gameId: gameId, in: messages, myAddress: myAddress, contactAddress: contact.address)
        if let summary, summary.timeControl != nil {
            if summary.status.isGameOver {
                // Finished timed games leave no clock record behind.
                ChessClockStore.clear(gameId: gameId)
                turnBankedMs = 0
            } else {
                // (Re)load the persisted thinking time for the turn identified by the current
                // move count - a stale record from an earlier turn reads back as 0, which is
                // exactly the reset-on-new-move behavior the clock needs.
                turnBankedMs = ChessClockStore.elapsedMs(gameId: gameId, moveCount: summary.moveHistory.count)
            }
        }
        syncClock()
        // Cross-device "Sent via another device" placeholders are hidden from every display
        // surface (see `ChatMessage.isSentPlaceholder`) - the dedup in `messages` only drops a
        // placeholder when its real twin (same txId) is present, so an unresolved one would
        // otherwise render here as a literal placeholder bubble.
        let nonChessMessages: [ChatMessage] = messages.filter { message in
            !message.isSentPlaceholder &&
                ChessCodec.parseAny(MessageReplyCodec.unwrappedText(message.content)) == nil
        }
        chatMessages = nonChessMessages.sorted { $0.timestamp < $1.timestamp }
    }

    private var myColor: ChessColor? {
        guard let myAddress, let summary else { return nil }
        return summary.color(for: myAddress)
    }

    private var isMyTurn: Bool {
        guard let summary, let myColor, summary.status == .inProgress else { return false }
        return summary.board.sideToMove == myColor
    }

    /// Cumulative wins/losses against this contact, across every chess game ever played with
    /// them (not just the current one) - see `ChessGameService.record`.
    private var winLossRecord: (wins: Int, losses: Int) {
        guard let myAddress else { return (0, 0) }
        return ChessGameService.record(in: messages, myAddress: myAddress, contactAddress: contact.address)
    }

    /// The `ChatMessage` behind the most recent action in this game, whichever it was (invite/
    /// move/response/resign) - `ChessGameSummary.lastMessageTxId` already identifies it by txId.
    private var lastActionMessage: ChatMessage? {
        guard let summary else { return nil }
        return messages.first { $0.txId == summary.lastMessageTxId }
    }

    /// Drives the "Sent"/"Retry" indicator under the turn status - only shown right after *I*
    /// made the most recent move (not after an invite/response/resign, and not when the most
    /// recent action was the opponent's move, which has no local delivery status to report).
    private var lastMoveSendStatus: ChatMessage.DeliveryStatus? {
        guard let lastActionMessage, lastActionMessage.isOutgoing,
              case .move = ChessCodec.parseAny(MessageReplyCodec.unwrappedText(lastActionMessage.content)) else {
            return nil
        }
        return lastActionMessage.deliveryStatus
    }

    private var legalDestinations: [ChessSquare] {
        guard let selectedSquare, let summary else { return [] }
        return ChessEngine.legalMoves(from: selectedSquare, board: summary.board).map { $0.to }
    }

    private static let coordinateLabelSize: CGFloat = 18
    private static let chatHistoryMinHeight: CGFloat = 96

    // MARK: Timed-game clock derivation

    private var timeControl: ChessTimeControl? {
        summary?.timeControl
    }

    /// My side's authoritative base clock: the `clockMs` from my own most recent move (increment
    /// already included), or the initial allotment before my first move. nil when untimed.
    private var myBaseClockMs: Int64? {
        guard let summary, let myColor else { return nil }
        return myColor == .white ? summary.whiteClockMs : summary.blackClockMs
    }

    /// Opponent's last-known clock - frozen while it isn't their turn, and while it IS their
    /// turn it still just shows this last-known value (their thinking ticks down on their
    /// device, not speculatively here).
    private var opponentClockMs: Int64? {
        guard let summary else { return nil }
        let opponentColor = (myColor ?? .white).opposite
        return opponentColor == .white ? summary.whiteClockMs : summary.blackClockMs
    }

    /// My open-board thinking time this turn as of `date`: what's banked plus the stretch running.
    private func turnElapsedMs(at date: Date) -> Int64 {
        guard let start = clockRunStart else { return turnBankedMs }
        return turnBankedMs + max(0, Int64(date.timeIntervalSince(start) * 1000))
    }

    /// What my clock shows at `date`: base minus the open-board thinking time this turn.
    private func myRemainingMs(at date: Date) -> Int64? {
        guard let base = myBaseClockMs else { return nil }
        return max(base - turnElapsedMs(at: date), 0)
    }

    /// True while my clock should actually be counting down.
    private var isMyClockRunning: Bool {
        timeControl != nil && isMyTurn && !isSending && !didSendTimeoutResign
    }

    /// Runs only with the board on screen and the app in front: away-from-the-board time (the
    /// board closed, the app in the background) isn't thinking time.
    private var shouldClockRun: Bool {
        guard let summary, !summary.status.isGameOver else { return false }
        return isMyClockRunning && isBoardVisible && scenePhase == .active
    }

    /// Starts or stops the running stretch to match `shouldClockRun`; stopping banks and saves it.
    private func syncClock() {
        if shouldClockRun {
            if clockRunStart == nil { clockRunStart = Date() }
        } else if clockRunStart != nil {
            bankClock()
        }
    }

    private func bankClock() {
        turnBankedMs = turnElapsedMs(at: Date())
        clockRunStart = nil
        persistClock()
    }

    private func persistClock() {
        guard let summary, summary.timeControl != nil, !summary.status.isGameOver else { return }
        ChessClockStore.setElapsedMs(turnElapsedMs(at: Date()), gameId: gameId, moveCount: summary.moveHistory.count)
    }

    /// While my clock runs: saves the thinking time every 5 s and flags when it reaches zero,
    /// sleeping until then rather than ticking. Returns at once while the clock is stopped, so an
    /// untimed game never has one running.
    private func watchClock() async {
        guard clockRunStart != nil else { return }
        while !Task.isCancelled {
            guard let remaining = myRemainingMs(at: Date()) else { return }
            if remaining <= 0 {
                bankClock()
                sendTimeoutResign()
                return
            }
            try? await Task.sleep(nanoseconds: UInt64(min(remaining, 5_000)) * 1_000_000)
            guard !Task.isCancelled, clockRunStart != nil else { return }
            persistClock()
        }
    }

    /// Flagging: my clock hit zero on my turn. Sends a resign with reason "timeout"; the result
    /// then renders through the normal derived-state pipeline ("You lost on time"). A send that
    /// fails is tried again, a little later each time: dropped once, the opponent waited on a
    /// move that could never come. If every try fails, the clock starts again and flags anew.
    private func sendTimeoutResign() {
        guard !didSendTimeoutResign else { return }
        didSendTimeoutResign = true
        selectedSquare = nil
        Task { @MainActor in
            for delay: UInt64 in [0, 3, 10, 30] {
                if delay > 0 { try? await Task.sleep(nanoseconds: delay * 1_000_000_000) }
                do {
                    try await ChessGameService.resign(gameId: gameId, reason: "timeout", to: contact)
                    ChessClockStore.clear(gameId: gameId)
                    return
                } catch {
                    AppLog.log("[Chess] Timeout resign didn't send: %@", error.localizedDescription)
                }
            }
            didSendTimeoutResign = false
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                header
                if let summary {
                    capturedPiecesBar(summary)
                        .padding(.horizontal)
                    if summary.timeControl != nil {
                        ChessClockChip(
                            label: "Them",
                            isActive: summary.status == .inProgress && !isMyTurn,
                            startMs: opponentClockMs ?? 0,
                            runningSince: nil
                        )
                        .padding(.horizontal)
                    }
                    boardView(summary)
                        .padding(.horizontal)
                        // Wins the fight for vertical space against the chat history below it -
                        // the board should stay as large as the screen allows, with the history
                        // section (pinned to its `minHeight`) taking only what's left over.
                        .layoutPriority(1)
                    if summary.timeControl != nil {
                        ChessClockChip(
                            label: "You",
                            isActive: summary.status == .inProgress && isMyTurn,
                            startMs: myBaseClockMs.map { max($0 - turnBankedMs, 0) } ?? 0,
                            runningSince: clockRunStart
                        )
                        .padding(.horizontal)
                    }
                    Divider()
                    chatHistorySection
                } else {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
            }
            .padding(.top, 8)
            // Re-asserts (never clears) the active-conversation flag `ChatDetailView` already set
            // when it opened. Not on disappear: the chat under it does that itself as it comes back,
            // and a board closed by opening another chat marked the old one open again. Without this,
            // a move arriving while this board is on screen could still trigger a notification for
            // a game the user is already watching live, the same redundant-notification bug fixed
            // for Android's separate chess nav destination.
            .onAppear {
                chatService.enterConversation(for: contact.address)
                isBoardVisible = true
                syncClock()
            }
            .onDisappear {
                isBoardVisible = false
                syncClock()
            }
            .task(id: messagesDigest) {
                refreshCache()
            }
            .onChange(of: scenePhase) { _ in
                syncClock()
            }
            .onChange(of: isMyClockRunning) { _ in
                syncClock()
            }
            .task(id: clockRunStart) {
                await watchClock()
            }
            // Tapping anywhere outside the text field (board, header, captured-pieces bar) drops
            // focus - doesn't interfere with square-selection taps, which fire independently; it
            // just also clears the keyboard when one happens to be up.
            .onTapGesture {
                isComposerFocused = false
            }
            .navigationTitle("Chess")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    // Available whenever the game isn't over - including a still-pending
                    // invite, which the sender must be able to close (a resign on a pending
                    // game is already how starting a new game retires the previous one).
                    if let summary, !summary.status.isGameOver {
                        Button(summary.status == .pendingResponse ? "Cancel game" : "Resign", role: .destructive) {
                            showResignConfirm = true
                        }
                    }
                }
            }
            // Plain text under the toolbar's Resign button, not sharing its glass-pill background -
            // a shared VStack inside the ToolbarItem made the system draw one combined pill behind
            // both the button and the counter, which looked broken. An overlay on the content below
            // the nav bar keeps the counter visually "under Resign" without borrowing its chrome.
            .overlay(alignment: .topTrailing) {
                winLossCounter
                    .padding(.top, 4)
                    .padding(.trailing, 16)
            }
            // Real `safeAreaInset` (matching ChatDetailView's identical composer pattern) rather
            // than a floating overlay - guarantees the composer sits flush above the keyboard
            // without any manually-tracked keyboard-height math.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if summary != nil {
                    ChessChatComposer(contact: contact, error: $error, isFocused: $isComposerFocused)
                }
            }
            // the app's panel (owner, 2026-12-05; a system dialog and a half sheet before)
            .panelQuestion("Resign this game?", note: "", isPresented: $showResignConfirm, choices: [
                .init(title: "Resign", icon: "flag", isDestructive: true) { resign() },
                .init(title: "Cancel", icon: "xmark", startsGroup: true),
            ])
            // kept a sheet on purpose, for the pieces' drawings (as the bot and tournament games; M12)
            .sheet(item: $pendingPromotionMove) { move in
                promotionPicker(move)
            }
            .panelNotice("Something Went Wrong", $error)  // the app's panel (audit 2026-12-10-6 UI4)
        }
        // An Explorer link waits for the board to close instead of closing it (audit 2026-12-01 L17).
        .onAppear { GameCoverPresence.set("chess-1v1", up: true) }
        .onDisappear { GameCoverPresence.set("chess-1v1", up: false) }
    }

    @State private var arrivals = ChatArrivals()

    private var chatHistorySection: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    let _ = arrivals.see(chatMessages.suffix(12).map { ($0.txId, !$0.isOutgoing) })
                    ForEach(chatMessages, id: \.id) { message in
                        compactMessageRow(message)
                            .sentFlight(id: message.txId, time: Int64(message.timestamp.timeIntervalSince1970 * 1000), isOutgoing: message.isOutgoing, arrivals: arrivals)
                            .id(message.id)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
            }
            // `.immediately` rather than `.interactively`. An interactive dismissal drives the
                    // keyboard frame from the drag, so SwiftUI's keyboard safe-area inset is mid-
                    // animation for as long as the finger is down. Every one of these screens
                    // scrolls itself programmatically while that is happening - a poll delivering a
                    // message, the live mirror, the bottom-pin - and an interrupted interactive
                    // dismissal can leave the inset believing the keyboard is still partly up. The
                    // composer is a bottom `safeAreaInset`, so a stale inset parks it a keyboard's
                    // height above the bottom of the screen with the message list, which is NOT
                    // clipped to the safe area, still drawing underneath it. That is the broken
                    // layout reported on iPhone Pro Max, where the keyboard is tallest and the
                    // misplacement is largest.
                    .scrollDismissesKeyboard(.immediately)
            .frame(minHeight: Self.chatHistoryMinHeight)
            .onAppear {
                if let last = chatMessages.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
            .onChange(of: chatMessages.count) { _ in
                guard let last = chatMessages.last else { return }
                let scroll = { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                if last.isOutgoing, last.txId.hasPrefix("pending_") { SendFlight.shared.land(otherwise: scroll) } else { scroll() }
            }
        }
    }

    private func canRetry(_ message: ChatMessage) -> Bool {
        guard message.isOutgoing, message.deliveryStatus == .failed else { return false }
        return message.messageType != .payment
    }

    private func compactMessageRow(_ message: ChatMessage) -> some View {
        HStack(spacing: 4) {
            if message.isOutgoing { Spacer(minLength: 40) }
            if message.isOutgoing {
                if canRetry(message) {
                    // Tappable "Retry" next to the red error icon (the bubble's long-press retry
                    // stays too), matching the full-screen move-status row's Retry affordance.
                    HStack(spacing: 4) {
                        statusIcon(for: message)
                        Text("Retry")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.red)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        Haptics.impact(.medium)
                        retryMessage(message)
                    }
                } else {
                    statusIcon(for: message)
                }
            }
            Text(compactPreviewText(for: message))
                .font(.footnote)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                // your own: every chat's outgoing bubble, white text on its deep teal (audit 2026-12-10-6 UI3)
                .background(message.isOutgoing ? OutgoingBubble.color : Color(.systemGray5))
                .foregroundColor(message.isOutgoing ? .white : .primary)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .flies()
                .onLongPressGesture {
                    guard canRetry(message) else { return }
                    Haptics.impact(.medium)
                    retryMessage(message)
                }
            if !message.isOutgoing { Spacer(minLength: 40) }
        }
    }

    @ViewBuilder
    private func statusIcon(for message: ChatMessage) -> some View {
        switch message.deliveryStatus {
        case .sent:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption2)
                .foregroundColor(.green)
        case .pending:
            Image(systemName: "clock")
                .font(.caption2)
                .foregroundColor(.secondary)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.caption2)
                .foregroundColor(.red)
        case .warning:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.caption2)
                .foregroundColor(.orange)
        }
    }

    private func retryMessage(_ message: ChatMessage) {
        Task {
            do {
                try await chatService.retryOutgoingMessage(message, contact: contact)
            } catch {
                self.error = UserFacingError.message(for: error)
            }
        }
    }

    /// Condensed, text-only rendering for the mini history - unlike `MessageBubbleView`, non-text
    /// content (photos/voice/payments) collapses to a short label rather than fully rendering, to
    /// keep this secondary surface lightweight.
    private func compactPreviewText(for message: ChatMessage) -> String {
        switch message.messageType {
        // translated labels (audit 2026-11-24 #40)
        case .payment: return "💰 " + AppLocalization.string("Payment")
        case .handshake: return "👋 " + AppLocalization.string("Handshake")
        case .audio: return "🎤 " + AppLocalization.string("Voice message")
        case .contextual: break
        }
        let unwrapped = MessageReplyCodec.unwrappedText(message.content)
        // a gift link is what opens the gift: never shown in a list
        if let gift = KaspaGiftLink.preview(of: unwrapped) { return gift }
        let trimmed = unwrapped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
              let data = unwrapped.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["type"] as? String == "file",
              let mimeType = json["mimeType"] as? String else {
            return unwrapped
        }
        let mime = mimeType.lowercased()
        if mime.hasPrefix("image/") { return "📷 " + AppLocalization.string("Photo") }
        if mime.hasPrefix("video/") { return "🎬 " + AppLocalization.string("Video") }
        return "📎 " + AppLocalization.string("File")
    }


    /// "W" / "L" small labels over a "0 - 0"-style tally - toolbar-trailing, under the Resign
    /// button, always visible (not just mid-game) so the running record stays in view.
    private var winLossCounter: some View {
        let record = winLossRecord
        return HStack(alignment: .bottom, spacing: 4) {
            VStack(spacing: 1) {
                Text("W")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text("\(record.wins)")
                    .font(.caption)
                    .fontWeight(.bold)
            }
            Text("-")
                .font(.caption)
                .foregroundColor(.secondary)
            VStack(spacing: 1) {
                Text("L")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text("\(record.losses)")
                    .font(.caption)
                    .fontWeight(.bold)
            }
        }
    }

    private var header: some View {
        VStack(spacing: 4) {
            Text(ContactsManager.shared.displayName(for: contact))
                .font(.headline)
            if let summary {
                Text(summary.statusText)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundColor(summary.status.isGameOver ? .secondary : .accentColor)
            }
            if let lastMoveSendStatus {
                moveSendStatusRow(lastMoveSendStatus)
            }
        }
    }

    /// "Sent"/"Retry" indicator directly under the turn status, so the player has confirmation
    /// their move actually went through while in full-screen game mode (they can't see the normal
    /// chat transcript's own delivery-status ticks from here). Mirrors `statusIcon(for:)`'s
    /// existing sent/pending/failed icon language rather than inventing new iconography.
    @ViewBuilder
    private func moveSendStatusRow(_ status: ChatMessage.DeliveryStatus) -> some View {
        HStack(spacing: 4) {
            switch status {
            case .sent:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                Text("Sent")
            case .failed:
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundColor(.red)
                Text("Retry")
                    .foregroundColor(.red)
                    .fontWeight(.semibold)
            case .warning:
                // The move's outcome is unknown: it may have landed, so a resend right away could
                // play it twice. Once its transaction has had time to be read back, Play It Again
                // is offered: a move that never landed otherwise leaves both sides waiting for
                // good, and if both copies do land, replay drops the second as illegal.
                Image(systemName: "questionmark.circle")
                    .foregroundColor(.orange)
                Text("Not confirmed")
                    .foregroundColor(.orange)
                // one redraw when it unlocks, not a tick every 5 s (audit 2026-12-10 L9)
                TimelineView(.explicit([(lastActionMessage?.timestamp ?? Date())
                    .addingTimeInterval(Self.unconfirmedMoveReplayDelay + 0.5)])) { _ in
                    if canPlayUnconfirmedMoveAgain(at: Date()) {
                        Text("Play It Again")
                            .foregroundColor(.orange)
                            .fontWeight(.semibold)
                    }
                }
            case .pending:
                ProgressView()
                    .scaleEffect(0.7)
                Text("Sending…")
            }
        }
        .font(.caption)
        .foregroundColor(.secondary)
        .contentShape(Rectangle())
        .onTapGesture {
            guard let lastActionMessage else { return }
            if status == .failed {
                retryMessage(lastActionMessage)
            } else if status == .warning, canPlayUnconfirmedMoveAgain(at: Date()) {
                playUnconfirmedMoveAgain(lastActionMessage)
            }
        }
    }

    /// How long a Not confirmed move waits for its transaction to be read back before it can be
    /// sent again.
    private static let unconfirmedMoveReplayDelay: TimeInterval = 60

    private func canPlayUnconfirmedMoveAgain(at date: Date) -> Bool {
        guard !isSending, let lastActionMessage, lastActionMessage.deliveryStatus == .warning else { return false }
        return date.timeIntervalSince(lastActionMessage.timestamp) >= Self.unconfirmedMoveReplayDelay
    }

    /// A new transaction with the same move: `retryOutgoingMessage` refuses a Not confirmed row,
    /// which keeps a payment from going twice, and the row stays until its copy is read back.
    private func playUnconfirmedMoveAgain(_ message: ChatMessage) {
        guard !isSending else { return }
        isSending = true
        Task {
            do {
                try await chatService.sendMessage(to: contact, content: message.content)
            } catch {
                self.error = UserFacingError.message(for: error)
            }
            isSending = false
        }
    }

    private func boardView(_ summary: ChessGameSummary) -> some View {
        // Boards render from the local player's own perspective (their pieces at the bottom) -
        // defaults to white's orientation if this device somehow isn't a participant.
        let orientation = myColor ?? .white
        let ranks = orientation == .white ? Array((0..<8).reversed()) : Array(0..<8)
        let files = orientation == .white ? Array(0..<8) : Array((0..<8).reversed())

        return ZStack {
            GeometryReader { geo in
                let available = min(geo.size.width, geo.size.height) - Self.coordinateLabelSize * 2
                let boardSize = max(available, 0)
                let squareSize = boardSize / 8
                VStack(spacing: 0) {
                    fileLabelsRow(files, squareSize: squareSize)
                    HStack(spacing: 0) {
                        rankLabelsColumn(ranks, squareSize: squareSize)
                        VStack(spacing: 0) {
                            ForEach(ranks, id: \.self) { rank in
                                HStack(spacing: 0) {
                                    ForEach(files, id: \.self) { file in
                                        squareView(file: file, rank: rank, summary: summary, squareSize: squareSize)
                                    }
                                }
                            }
                        }
                        .frame(width: boardSize, height: boardSize)
                        rankLabelsColumn(ranks, squareSize: squareSize)
                    }
                    fileLabelsRow(files, squareSize: squareSize)
                }
                // A board reads the same in every language: a1 at white's bottom left, never
                // mirrored in Arabic, Persian or Hebrew (audit 2026-12-10-3 M8).
                .environment(\.layoutDirection, .leftToRight)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if !isMyTurn && summary.status == .inProgress {
                WaitingOnOpponentOverlay()
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }

    /// File letters (a-h) shown above and below the board, in the current orientation's order.
    private func fileLabelsRow(_ files: [Int], squareSize: CGFloat) -> some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: Self.coordinateLabelSize)
            ForEach(files, id: \.self) { file in
                Text(String(UnicodeScalar(97 + file)!))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .frame(width: squareSize)
            }
            Color.clear.frame(width: Self.coordinateLabelSize)
        }
        .frame(height: Self.coordinateLabelSize)
    }

    /// Rank numbers (1-8) shown to the left and right of the board, in the current orientation's order.
    private func rankLabelsColumn(_ ranks: [Int], squareSize: CGFloat) -> some View {
        VStack(spacing: 0) {
            ForEach(ranks, id: \.self) { rank in
                Text("\(rank + 1)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .frame(height: squareSize)
            }
        }
        .frame(width: Self.coordinateLabelSize)
    }

    /// Captured-pieces tray: pieces the opponent has taken from me on the leading edge, pieces
    /// I've taken from them on the trailing edge - mirrors how online chess UIs show each side's
    /// haul next to their own info.
    private func capturedPiecesBar(_ summary: ChessGameSummary) -> some View {
        let color = myColor ?? .white
        let takenFromMe = color == .white ? summary.capturedByBlack : summary.capturedByWhite
        let takenByMe = color == .white ? summary.capturedByWhite : summary.capturedByBlack
        return HStack(alignment: .top) {
            capturedGroup(pieces: takenFromMe, pieceColor: color, label: "They captured")
            Spacer()
            capturedGroup(pieces: takenByMe, pieceColor: color.opposite, label: "You captured")
        }
    }

    // A key, not a String: `Text(String)` skipped the translation (audit 2026-11-24 #40).
    private func capturedGroup(pieces: [ChessPieceType], pieceColor: ChessColor, label: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundColor(.secondary)
            HStack(spacing: 2) {
                if pieces.isEmpty {
                    Text("\u{2013}")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(Array(pieces.enumerated()), id: \.offset) { _, type in
                        ChessPieceGlyphView(piece: ChessPiece(type: type, color: pieceColor), fontSize: 16)
                    }
                }
            }
        }
    }

    private func squareView(file: Int, rank: Int, summary: ChessGameSummary, squareSize: CGFloat) -> some View {
        let square = ChessSquare(file: file, rank: rank)
        let isLight = !(file + rank).isMultiple(of: 2)
        let isSelected = selectedSquare == square
        let isLegalDestination = legalDestinations.contains(square)
        let lastMove = summary.moveHistory.last
        let isLastMoveSquare = lastMove.map { $0.from == square || $0.to == square } ?? false

        return ZStack {
            Rectangle().fill(isLight ? ChessBoardThumbnail.lightSquareColor : ChessBoardThumbnail.darkSquareColor)
            if isLastMoveSquare {
                Rectangle().fill(Color.yellow.opacity(0.35))
            }
            if isSelected {
                Rectangle().fill(Color.accentColor.opacity(0.35))
            }
            if let piece = summary.board.piece(at: square) {
                ChessPieceGlyphView(piece: piece, fontSize: squareSize * 0.7)
            }
            if isLegalDestination {
                Circle()
                    .fill(Color.accentColor.opacity(0.55))
                    .frame(width: squareSize * 0.3, height: squareSize * 0.3)
            }
        }
        .frame(width: squareSize, height: squareSize)
        .contentShape(Rectangle())
        .onTapGesture {
            handleTap(square: square, summary: summary)
        }
    }

    private func handleTap(square: ChessSquare, summary: ChessGameSummary) {
        // `didSendTimeoutResign` blocks the window between flagging and the resign message
        // landing back in the conversation (until then the derived state still says "my turn").
        guard isMyTurn, !isSending, !didSendTimeoutResign else { return }

        if let selectedSquare {
            if legalDestinations.contains(square) {
                let candidate = ChessMove(from: selectedSquare, to: square, promotion: nil)
                let movingPiece = summary.board.piece(at: selectedSquare)
                let backRank = movingPiece?.color == .white ? 7 : 0
                self.selectedSquare = nil
                if movingPiece?.type == .pawn, square.rank == backRank {
                    pendingPromotionMove = candidate
                } else {
                    send(candidate)
                }
                return
            }
            if let piece = summary.board.piece(at: square), piece.color == myColor {
                self.selectedSquare = square
            } else {
                self.selectedSquare = nil
            }
        } else if let piece = summary.board.piece(at: square), piece.color == myColor {
            self.selectedSquare = square
        }
    }

    /// The piece a pawn on the last rank becomes, drawn as the pieces (a swipe down: no move).
    private func promotionPicker(_ move: ChessMove) -> some View {
        VStack(spacing: 20) {
            Text("Promote pawn to:")
                .font(.headline)
            HStack(spacing: 24) {
                ForEach([ChessPieceType.queen, .rook, .bishop, .knight], id: \.self) { type in
                    Button {
                        pendingPromotionMove = nil
                        send(ChessMove(from: move.from, to: move.to, promotion: type))
                    } label: {
                        ChessPieceGlyphView(piece: ChessPiece(type: type, color: myColor ?? .white), fontSize: 40)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: ChessText.pieceName(type)))
                }
            }
        }
        .padding(30)
        .fittedSheetDetent(estimate: 180)
    }

    private func send(_ move: ChessMove) {
        isSending = true
        // Timed games: stamp the move with my remaining clock AFTER the move, increment already
        // added - the opponent's device (and my other devices) read their view of my clock
        // straight off this field. Untimed games send no clockMs, exactly the legacy shape.
        var clockMs: Int64?
        if let timeControl, let remaining = myRemainingMs(at: Date()) {
            clockMs = timeControl.clockMs(afterMoveWith: remaining)
        }
        // The move is made: my clock stops here (isSending keeps it stopped until it's out).
        if clockRunStart != nil { bankClock() }
        Task {
            do {
                try await ChessGameService.sendMove(move, gameId: gameId, clockMs: clockMs, to: contact)
            } catch {
                self.error = UserFacingError.message(for: error)
            }
            isSending = false
        }
    }

    /// Leaves the board only once the resignation is out. A failed one keeps the player here with
    /// the error (the game isn't over for the opponent), and its row offers Retry.
    private func resign() {
        guard !isSending else { return }
        isSending = true
        Task {
            do {
                try await ChessGameService.resign(gameId: gameId, to: contact)
                isSending = false
                dismiss()
            } catch {
                self.error = UserFacingError.message(for: error)
                isSending = false
            }
        }
    }
}

/// Extracted into its own `View` (rather than a computed property on `ChessGameView`, as it
/// started as) so its own `@State` - the text draft in particular - is its own independent
/// SwiftUI diffing/dependency unit. A computed property/function isn't: it's inlined directly
/// into whatever view calls it, so a `@State` change anywhere in that owning view (here, every
/// keystroke) forces the *whole* owning view's `body` to re-evaluate, not just the part that
/// actually depends on it - which was silently re-running a full chess-game replay and a
/// conversation-wide filter/sort on every character typed. Deliberately text + voice-note only -
/// no "+" menu, no photos/payments/another chess invite. This is a quick-chat surface for while a
/// game's in progress, not a full composer.
/// Text-only, deliberately - no mic, no "+" menu, no photos/payments/another chess invite. This
/// is a quick-chat surface for while a game's in progress, not a full composer.
private struct ChessChatComposer: View {
    let contact: Contact
    @Binding var error: String?
    var isFocused: FocusState<Bool>.Binding

    @EnvironmentObject private var chatService: ChatService
    @State private var draft = ""
    @State private var isSending = false

    var body: some View {
        HStack(spacing: 8) {
            TextField("Message", text: $draft, axis: .vertical)
                .focused(isFocused)
                .textFieldStyle(.plain)
                .lineLimit(1...4)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.systemGray6))
                .clipShape(RoundedRectangle(cornerRadius: 18))
            Button {
                sendChatMessage()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.scaled(size: 28))
                    .foregroundColor(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .secondary : .accentColor)
                    // a 44 pt target and a VoiceOver name, as the other composers' send buttons
                    // have (audit 2026-11-24 #39)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Send"))
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSending)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func sendChatMessage() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        isSending = true
        Task {
            do {
                try await chatService.sendMessage(to: contact, content: text)
            } catch {
                self.error = UserFacingError.message(for: error)
            }
            isSending = false
        }
    }
}

/// Overlay shown on the board while waiting for the opponent's move - the "..." cycles 1/2/3 dots
/// like a typing indicator rather than sitting static, so it reads as "still waiting" rather than
/// looking frozen/stuck. Self-contained `.task` loop starts/stops automatically as SwiftUI mounts/
/// unmounts this view (see `boardView`'s conditional inclusion), so nothing leaks a timer while
/// it isn't actually the opponent's turn.
struct WaitingOnOpponentOverlay: View {
    @State private var dotCount = 1

    var body: some View {
        Text(AppLocalization.string("Waiting on opponent") + String(repeating: ".", count: dotCount))
            .font(.subheadline)
            .fontWeight(.semibold)
            .foregroundColor(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    dotCount = dotCount % 3 + 1
                }
            }
    }
}

/// One clock chip row for a timed game - opponent's sits just above the board, mine just
/// below it, both trailing-aligned. The side to move gets the accent-emphasized chip; under
/// 20 seconds the chip tints red. Styled on the app's glassBackground idiom (regularMaterial
/// + hairline stroke + soft shadow) rather than a flat filled pill.
///
/// Its own view on its own timeline, so the running clock redraws this chip and nothing else:
/// once a second, just after the shown second changes, and every tenth under 10 seconds,
/// where the chip shows tenths.
private struct ChessClockChip: View {
    let label: LocalizedStringKey
    let isActive: Bool
    /// What the chip shows when `runningSince` began (or always, when it's nil).
    let startMs: Int64
    /// When the clock started running down from `startMs`; nil while it's stopped.
    let runningSince: Date?

    var body: some View {
        if let runningSince {
            // Lined up so each tick lands just after a whole second runs out.
            let anchor = runningSince.addingTimeInterval(Double(startMs % 1000) / 1000 - 0.999)
            TimelineView(.periodic(from: anchor, by: 1)) { context in
                let ms = remaining(at: context.date, since: runningSince)
                if ms > 0 && ms < 10_000 {
                    TimelineView(.periodic(from: context.date, by: 0.1)) { fine in
                        chip(ms: remaining(at: fine.date, since: runningSince))
                    }
                } else {
                    chip(ms: ms)
                }
            }
        } else {
            chip(ms: startMs)
        }
    }

    private func remaining(at date: Date, since start: Date) -> Int64 {
        max(startMs - max(0, Int64(date.timeIntervalSince(start) * 1000)), 0)
    }

    /// mm:ss, switching to tenths (0:09.4) under 10 seconds.
    private static func formatClock(_ ms: Int64) -> String {
        let clamped = max(ms, 0)
        if clamped < 10_000 {
            let tenths = clamped / 100
            return String(format: "0:%02d.%d", tenths / 10, tenths % 10)
        }
        let totalSeconds = clamped / 1000
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    private func chip(ms: Int64) -> some View {
        HStack {
            Spacer()
            HStack(spacing: 6) {
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.secondary)
                Image(systemName: "timer")
                    .font(.caption)
                Text(Self.formatClock(ms))
                    .font(.system(.callout, design: .monospaced).weight(isActive ? .bold : .semibold))
                    .monospacedDigit()
            }
            .foregroundColor(ms < 20_000 ? .red : (isActive ? .primary : .secondary))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(clockChipBackground(isActive: isActive, isLow: ms < 20_000))
        }
    }

    private func clockChipBackground(isActive: Bool, isLow: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let tint: Color = isLow ? Color.red.opacity(0.14) : (isActive ? Color.accentColor.opacity(0.12) : Color.clear)
        let stroke: Color = isLow ? Color.red.opacity(0.55) : (isActive ? Color.accentColor.opacity(0.6) : KPalette.hairline)
        return shape
            .fill(.regularMaterial)
            .overlay(shape.fill(tint))
            .overlay(shape.stroke(stroke, lineWidth: isActive ? 1.2 : 0.8))
            .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
    }
}
