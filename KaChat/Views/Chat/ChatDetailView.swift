import SwiftUI
import AVFoundation
import AVFAudio
import Photos
import PhotosUI
import CoreImage.CIFilterBuiltins
#if canImport(YbridOpus)
import YbridOpus
#endif

/// Holds a weak reference to the raw `UIScrollView` backing a SwiftUI `ScrollView`, resolved via
/// `ScrollViewIntrospector` below - shared by `ChatDetailView` and `GroupChatDetailView` (each
/// keeps its own instance) since both need to drive the real scroll view directly during a
/// keyboard-focus transition, where `ScrollViewProxy.scrollTo` alone doesn't reliably land.
final class ScrollViewReference {
    weak var scrollView: UIScrollView? {
        didSet {
            guard scrollView !== oldValue else { return }
            observeContentSize()
        }
    }

    private var contentSizeObservation: NSKeyValueObservation?

    /// Keeps a chat pinned to its bottom while the content under it grows - a long message still
    /// laying out, a link preview or a photo arriving a moment after its row. Without it the row
    /// grew while the arrival's scroll animation was in flight: the animation landed short, then
    /// the list was shoved up in steps. Only when the reader was at the bottom just before the
    /// growth and isn't touching the list; anyone reading history above is never moved.
    private func observeContentSize() {
        contentSizeObservation = scrollView?.observe(\.contentSize, options: [.old, .new]) { scrollView, change in
            guard let old = change.oldValue, let new = change.newValue, new.height > old.height else { return }
            DispatchQueue.main.async {
                guard !scrollView.isTracking, !scrollView.isDragging, !scrollView.isDecelerating else { return }
                let insetBottom = scrollView.adjustedContentInset.bottom
                let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height - insetBottom
                // measured against the size BEFORE the growth: was the reader at the end then?
                guard old.height - visibleBottom <= 24 else { return }
                let minOffsetY = -scrollView.adjustedContentInset.top
                let maxOffsetY = max(minOffsetY, scrollView.contentSize.height - scrollView.bounds.height + insetBottom)
                if maxOffsetY - scrollView.contentOffset.y > 0.5 {
                    scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: maxOffsetY), animated: false)
                }
            }
        }
    }
}

struct ChatDetailView: View {
    private struct PrependViewportSnapshot {
        let contentHeight: CGFloat
        let offsetY: CGFloat
    }

    @State private var contact: Contact
    @State private var showChatInfo = false
    @State private var photosUnlockTick = 0
    /// Local-only multi-select for deleting individual messages (never the whole conversation -
    /// see `deleteConversation` for that) - toggled from the toolbar's "Select" button.
    @State private var isSelectingMessages = false
    @State private var selectedMessageIDs: Set<String> = []
    @State private var showDeleteMessagesConfirmation = false
    @State private var reactiveReadMarkPending = false
    @State private var toastMessage: String?
    /// Message whose reactor list is on screen, by txId.
    @State private var reactionsSheetTarget: ReactionsSheetTarget?
    @State private var toastToken = UUID()
    @State private var toastStyle: ToastStyle = .success

    @EnvironmentObject var chatService: ChatService
    @EnvironmentObject var walletManager: WalletManager
    /// The funding card's Buy Kaspa flow is open: the card stays until it closes.
    @ObservedObject private var buyKaspaFlow = BuyKaspaFlowPresence.shared
    /// The funding banner's QR is up: the banner stays (L21).
    @ObservedObject private var fundingQR = ChatFundingQRPresence.shared
    @EnvironmentObject var contactsManager: ContactsManager
    /// Closes the chat after a Message Request is rejected.
    @Environment(\.dismiss) private var dismiss
    /// Pushed (a back button to stand in for), not the iPad split view's detail pane.
    @Environment(\.isPresented) private var isPushed
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    @ObservedObject private var priceModel = KasPriceModel.shared
    /// A gift request's card follows its answer (Send a Gift, then Gifted).
    /// The owner's answers to gift requests, for their cards: publishes only when one changes (audit 2026-12-07 L7).
    @ObservedObject private var giftCards = GiftRequestCards.shared
    /// Your own gift request's countdown, on its message in this chat.
    @ObservedObject private var giftCountdown = GiftRequestCountdown.shared
    /// The request a Send a Gift opened the Send KAS sheet for: marked Gifted once that payment goes out.
    @State private var giftingRequestId: String?
    @StateObject private var fiatAmountState = KaspaFiatAmountState()

    private var myAddress: String? {
        walletManager.currentWallet?.publicAddress
    }

    /// True only when the chatting-address balance is a CONFIRMED zero - see
    /// `WalletManager.hasConfirmedZeroChattingBalance` (shared with group chats).
    /// An unknown/still-loading balance never triggers the gate; it
    /// tears down reactively the moment any refresh/UTXO push reports funds.
    private var isChattingBalanceZero: Bool {
        walletManager.hasConfirmedZeroChattingBalance
    }

    init(contact: Contact, startInPaymentMode: Bool = false) {
        _contact = State(initialValue: contact)
        _openPaymentOnAppear = State(initialValue: startInPaymentMode)
    }

    /// The composer text. Setting it (send, draft, reply edit) redraws the screen; typing
    /// writes `composerBox` directly through `composerTextBinding` and doesn't.
    private var messageText: String {
        get { composerBox.text }
        nonmutating set {
            composerBox.text = newValue
            composerHasText = Self.hasContent(newValue)
            syncComposerPaymentRequest(newValue)
            composerRevision &+= 1
        }
    }

    private static func hasContent(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// What the text view writes on every keystroke: the box, plus `composerHasText` only when
    /// it flips.
    private var composerTextBinding: Binding<String> {
        Binding(
            get: { composerBox.text },
            set: { newValue in
                composerBox.text = newValue
                let has = Self.hasContent(newValue)
                if has != composerHasText { composerHasText = has }
                syncComposerPaymentRequest(newValue)
                if paymentStaged { stagedMemoChanged(newValue) }
            }
        )
    }

    /// Only when the request itself changes, like `composerHasText`, so typing stays cheap.
    private func syncComposerPaymentRequest(_ text: String) {
        let request = PaymentRequest.found(in: text)
        if request != composerPaymentRequest { composerPaymentRequest = request }
    }

    private func removeComposerPaymentRequest() {
        guard let link = KaChatInternalLink.match(in: messageText)?.matchedText else { return }
        let remaining = messageText.replacingOccurrences(of: link, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        messageText = remaining
        scheduleFeeEstimate(for: remaining)
        if inputMode == .message {
            if !paymentStaged { chatService.setDraft(remaining, for: contact.address) }
        }
    }

    /// The composer's text lives in a box, not in `@State`: a keystroke then redraws only what
    /// depends on it - the send button vs +, the fee bubble (`composerHasText`) and the
    /// composer's height - not the whole conversation, which made typing lag. Code that sets
    /// the text goes through `messageText`, which redraws so the text view picks it up.
    @State private var composerBox = ComposerTextBox()
    @State private var composerHasText = false
    /// The payment request in the text being typed, previewed above the field.
    @State private var composerPaymentRequest: PaymentRequest?
    @State private var composerRevision = 0
    @State private var composerHeight: CGFloat = 0
    @State private var isSending = false
    /// A payment going out: its own flag, so a message's Retry ending can't turn its Send back on (audit 2026-12-08-2 H1).
    @State private var isSendingPayment = false
    /// This payment's steps are the full-height sheet (a Message Requests chat), fixed when they open: the chat being
    /// accepted by the gift mustn't move them into the panel mid-send (audit 2026-12-08-2 M7).
    @State private var paymentInFullSheet = false
    /// A gift sent from that sheet: the chat is accepted once the sheet closes.
    /// The chat a gift from Message Requests went to: accepted when its sheet closes, whichever chat shows then (audit
    /// 2026-12-08-3 M6).
    @State private var acceptAfterFullSheet: String?
    @State private var error: String?
    @State private var didInitialScroll = false
    @State private var initialLayoutReady = false
    @State private var loadedMessageCount = 0
    @State private var messagePageSize = 40
    @State private var totalStoredMessages = 0
    @State private var normalizedMessages: [ChatMessage] = []
    /// Rebuilt only when `normalizedMessages` actually changes (see `rebuildMessageSnapshotIfNeeded`),
    /// not on every render - `messageRow` looks this up instead of calling `ChessGameService.summarize`
    /// itself, which replays the whole game and was previously being re-run for every visible chess
    /// row on every keystroke (any `@State` change on this view re-invokes `body`, and `messageRow`
    /// is a plain function inlined into it, not an independently-diffed `View`).
    @State private var chessSummaryCache: [String: ChessGameSummary] = [:]
    /// The composer's + panel (`PanelMenuOverlay` draws it). Held, not observed.
    @State private var plusPanel = PanelMenu()
    /// The + panel's dollar balance look-up is running (not observed: the panel is drawn again when it ends).
    @State private var dollarLookup = DollarBalanceLookup()
    /// Send Dollars' pick: the token's send sheet, to this chat
    @State private var dollarSendToken: WalletToken?
    /// + > Send > kUSDT in a chat (owner, 2026-12-08): its steps in the keyboard-sized panel, as Send Kaspa's.
    @State private var tokenPanel: WalletToken?
    /// + > Send > Kaspa Gift in a chat: its steps in the same panel; the gift's link goes into the message field.
    @State private var giftPanelShown = false
    /// The open gift panel's guard: set when the chat closes it, read for a send running (audit 2026-12-08-5 H1, M3, M4).
    @State private var giftGuard = GiftSendGuard()
    /// A gift's link that came while the composer held something else (a staged payment, a kUSDT card, an edit): added
    /// once it's free, never as a memo or into an edit (M3).
    @State private var giftHold = ChatGiftLinkHold()
    private var pendingGiftLink: (chat: String, url: String)? {
        get { giftHold.pending }
        nonmutating set { giftHold.pending = newValue }
    }
    /// A kUSDT transfer built on its Review, waiting in the message bubble as a card; the Send arrow sends it.
    /// One per chat (audit 2026-12-08-6 L2): staging in one chat never replaces another's, a lost answer's above all.
    @State private var stagedTokens: [String: StagedTokenSend] = [:]
    @State private var isSendingToken = false
    /// Which kUSDT panel is up: a new one each time it opens (L3).
    @State private var tokenPanelID = UUID()

    struct StagedTokenSend {
        /// The chat it was built in: shown and sent only there (audit 2026-12-08-4 H3).
        let chat: String
        let token: WalletToken
        var prepared: KusdtTransfer.Prepared
        /// Its last send's answer was lost: Send goes again with this very transaction, never a rebuilt one (it can't pay
        /// twice).
        var outcomeUnknown = false
        /// The node refused it (a coin spent since by another send): built again before the next Send (L2).
        var needsRebuild = false
    }
    @State private var previousMessagesCount = 0
    @State private var lastMessageSnapshotDigest: Int?
    @State private var snapshotRebuildTask: Task<Void, Never>?
    /// Bumped wherever `normalizedMessages` is assigned, so `DerivedMessagesCache`'s key follows
    /// it exactly rather than trusting the digest (a forced rebuild can rewrite it unchanged).
    @State private var normalizedMessagesVersion = 0

    /// Memoized derived stages of the thread - `messages`, `displayedMessages` and
    /// `displayedTimelineItems` - keyed on exactly the inputs that change them.
    ///
    /// These were computed properties, each recomputed from scratch on every read, and `body`
    /// read them four to seven times per pass: the ForEach, three `onChange` keys and the
    /// pagination spinner. Every composer keystroke re-evaluates `body`, so after "jump to chat start" on a long history
    /// that was tens of thousands of struct copies and thousands of `uuidString` allocations per
    /// frame - the "scrolling old history stutters, then freezes" shape.
    ///
    /// A reference type on purpose. SwiftUI forbids changing `@State` values during `body`, but
    /// the value held here is the box itself, which never changes; memoizing inside it is the
    /// standard shape for this. Keying on the inputs (rather than refreshing from `onChange`)
    /// matters because several functions set `loadedMessageCount` and then read
    /// `displayedMessages` synchronously to anchor the viewport - an `onChange` refresh would
    /// hand them the previous window for one pass, and the viewport would jump.
    private final class DerivedMessagesCache {
        struct Key: Equatable {
            let snapshotVersion: Int
            let initialLayoutReady: Bool
            let loadedMessageCount: Int
            let initialWindowSize: Int
        }
        var key: Key?
        var messages: [ChatMessage] = []
        var lastRebuildAt = Date.distantPast
        var sourceCount = 0
        var lastImmediateId: UUID?
        var displayedMessages: [ChatMessage] = []
        var timelineItems: [ChatTimelineItem] = []
        var photosUnlockDate: Date?
        /// Long voice notes' parts (MESSAGING.md, "Long voice notes (multi-part)"): each shows as
        /// one row, its earliest part; the other parts are left out of `messages`.
        var voiceGroups = VoicePartGrouping.Result<ChatMessage>()
        var voiceGroupsVersion: Int?
        /// The chat's messages by txId, for reply quotes: built on the first quote drawn after a
        /// change (audit 2026-12-10-3 M2).
        var byTxId: [String: ChatMessage] = [:]
        var byTxIdVersion: Int?
        /// Originals already asked of the store (`ChatService.loadStoredOriginal`).
        var storeLookups = Set<String>()
    }
    /// Moves when a quoted original was found in the store, to draw its quote again.
    @State private var replyOriginalStoreTick = 0
    @State private var derivedCache = DerivedMessagesCache()
    @State private var hasOutgoingHandshakeMessage = false
    @State private var hasIncomingHandshakeMessage = false
    /// "Genuine" = a real message either side actually sent (contextual/audio/payment), not a
    /// handshake and not a failed send. Both flags true == the relationship is established and
    /// the handshake banner has nothing left to warn about.
    @State private var hasGenuineIncomingMessage = false
    @State private var hasGenuineOutgoingMessage = false
    /// Quantum-safe (QuantumSafeViews.swift): the chat has its key (the header's shield), and the first message sealed
    /// that way, which the line "Messages from here on are quantum-safe" sits above.
    @State private var chatIsQuantumSafe = false
    @State private var quantumSafeStartId: UUID?
    @State private var showQuantumSafeInfo = false
    @State private var isLoadingOlderMessages = false
    /// True while "jump to the first message" is pulling the rest of the stored history in, so a
    /// second tap on the header cannot start the sweep again underneath the first.
    @State private var isJumpingToChatStart = false
    /// The payment bubble that was tapped, driving its details half sheet (amount, memo, View in
    /// Explorer, Copy Transaction ID). It replaced the sent-confirmation sheet after a send.
    @State private var paymentDetailMessage: ChatMessage?
    /// The oldest message in the data model as of the last count change, so the window
    /// re-derivation below can tell HEAD growth (a background prefetch of older history, which
    /// must stay hidden) from TAIL growth (a message arriving, which must be rendered). nil means
    /// "not established yet" and is treated as tail growth, matching the old behaviour.
    @State private var previousFirstMessageId: UUID?
    @State private var lastOlderPageRequestAt: Date = .distantPast
    @State private var topVisibleMessageId: UUID?
    @State private var isBottomAnchorVisible = false
    @State private var isTopAnchorVisible = false
    /// Measured live from `replyBanner`'s own layout (rather than a guessed constant) so the
    /// scroll-to-bottom button's offset above it stays accurate regardless of how many lines the
    /// quoted preview text wraps to - previously a fixed offset, which left the button sitting on
    /// top of the reply banner's own Cancel (X) button whenever a reply was active.
    @State private var replyBannerHeight: CGFloat = 0
    @State private var bottomAnchorVisibilityWorkItem: DispatchWorkItem?
    @State private var topAnchorVisibilityWorkItem: DispatchWorkItem?
    @State private var isUserInteractingWithScroll = false
    @State private var scrollInteractionResetWorkItem: DispatchWorkItem?
    @State private var lastAutoBottomScrollAt: Date = .distantPast
    @State private var newMessagesWhileScrolledUp = 0
    /// While true the ScrollView's default anchor is re-armed to `.bottom` so a history prepend
    /// (window growth at the head) keeps the viewport pinned through the reflow; the rest of the
    /// time the anchor sits at the inert `.top`, so tail appends from the 2s open-chat poll and
    /// the live mirror can never shift a reader who is scrolled up. Mirrors
    /// `GroupChatDetailView.isGrowingHistoryWindow`.
    @State private var isGrowingHistoryWindow = false
    @State private var historyGrowthAnchorReleaseWorkItem: DispatchWorkItem?
    /// The first message currently rendered by the suffix window. `onChange(of: messages.count)`
    /// re-derives `loadedMessageCount` from this id, so the rendered window's START stays pinned
    /// to the same message across data-model changes: new tail messages extend the window
    /// downward (below the viewport, no reflow above), while background prefetch of OLDER pages
    /// stays hidden backlog instead of silently prepending rendered rows.
    @State private var renderedWindowStartMessageId: UUID?
    /// txId (or id fallback) of the newest message the tail-change handler has already acted on.
    /// Snapshot rebuilds can swap the tail's in-memory identity (txId dedup replacing the
    /// optimistic local copy with the store copy) without any new message arriving; keying on
    /// txId keeps replacements from scrolling or bumping the badge.
    @State private var lastSeenTailMessageKey: String?
    @State private var lastHandledTailCount = 0
    @State private var hasLoadedCurrentTopPage = false
    @State private var isPrefetchingOlderMessages = false
    @State private var lastOlderPrefetchAt: Date = .distantPast
    @State private var initialViewportPositioned = false
    @State private var initialScrollAnchorMessageId: UUID?
    @State private var scrollViewReference = ScrollViewReference()
    @State private var pendingPrependViewportSnapshot: PrependViewportSnapshot?
    @State private var storedCountTask: Task<Void, Never>?
    @State private var isRespondingHandshake = false
    @State private var showRejectRequestConfirm = false
    /// Whether the indexer files first-contact messages (NO_HANDSHAKE_MESSAGING.md) - if not,
    /// the old handshake banner and "Send Handshake" stay as the way to reach a stranger.
    @State private var inboxSupported = false
    @State private var feeEstimateSompi: UInt64?
    @State private var isEstimatingFee = false
    /// The message length (bytes) the shown estimate is for (see `scheduleFeeEstimate`).
    @State private var feeEstimateLength: Int?
    @State private var feeEstimateTask: Task<Void, Never>?
    /// User-set fee, from tapping the fee pill - overrides the live estimate for both display
    /// and the actual send, cleared once that send completes (matches Android's `feeRateOverride`
    /// reset-on-send, though Android's is rate-based; this is a flat sompi total - see
    /// KasiaTransactionBuilder.selectUtxosForContextualMessage's `feeOverride` param).
    @State private var feeOverrideSompi: UInt64?
    /// The current recording's encode: the trash cancels it and clears the token, and a result
    /// for any other token is discarded.
    @State private var recordingEncodeTask: Task<Void, Never>?
    @State private var recordingEncodeToken: UUID?
    @State private var showFeeTooHigh = false
    @State private var pendingHighFeeSompi: UInt64?
    @State private var feeEditorText = ""
    /// Tap-a-reply-quote-to-jump-to-original - mirrors `GroupChatDetailView`'s
    /// identical pair. `pendingJumpToTxId` is set from inside a message
    /// row (no `ScrollViewProxy` in scope there) and consumed by an `.onChange` inside the
    /// `ScrollViewReader` closure, which does have the proxy.
    @State private var pendingJumpToTxId: String?
    /// Which message (if any) currently has its double-tap quick-reaction bar open - shared
    /// across all rows (not per-bubble state) so a single tap-anywhere-to-dismiss gesture on the
    /// message list can close it regardless of which row it belongs to.
    @State private var activeQuickReactionMessageId: UUID?
    /// The message whose full emoji picker is open. Owned by the SCREEN, not by the reaction bar -
    /// see `QuickReactionBarView.onMore`.
    @State private var emojiPickerTarget: IdentifiedTxId?
    @State private var highlightedMessageID: UUID?
    @State private var inputMode: InputMode = .message
    @State private var amountText = ""
    /// The "Send KAS" sheet (amount, encrypted memo, slide to send). It replaced the composer's
    /// old payment mode; every way into a payment (the "+" panel, "Pay in Kaspa" elsewhere in
    /// the app, the audio bar's Send KAS) opens it.
    @State private var showPaymentSheet = false
    /// Review tapped: the payment waits in the composer as a card (owner, 2026-12-08), the text typed with it its memo,
    /// its fee in the pill (tap for the speed), the card a tap away from UTXO Selection; Send sends it.
    @State private var paymentStaged = false
    @State private var stagedMemoTask: Task<Void, Never>?
    /// A message's fee speed, picked in the panel the fee pill opens (owner, 2026-12-08): Normal is the estimate, Fast and
    /// Priority 2x and 5x it, set as the message's fee.
    @State private var messageFeeTier: WithdrawFeeTier = .normal
    /// The message's fee as estimated with no fee of its own: what the speeds multiply and Edit's minimum.
    @State private var messageBaseFeeSompi: UInt64?
    /// A voice note's speed (owner, 2026-12-08, for a fee market): every part pays its own fee times this.
    @State private var voiceFeeScale: Double = 1
    /// A text's speed: its own fee times this, priced when it's sent (audit 2026-12-08 M6); a typed fee is `feeOverrideSompi`.
    @State private var textFeeScale: Double = 1
    /// What the fee panel found when it opened: Cancel puts it back (audit 2026-12-08 L3).
    @State private var feePanelSnapshot: (tier: WithdrawFeeTier, override: UInt64?, text: Double, voice: Double, photo: Double)?
    /// A faster speed for a voice note or photo whose whole fee passes 1 KAS, waiting for "Use a High Fee?" (M4).
    @State private var pendingHighScale: Double?
    /// Opened with `startInPaymentMode`: presented once the push has landed, not mid-transition.
    @State private var openPaymentOnAppear = false
    /// The payment's memo, encrypted to the recipient with the payment (shown in its bubble).
    @State private var paymentNote = ""
    @State private var paymentFeeSompi: UInt64?
    /// The fee this payment pays at the chosen speed (network fee, extra and any change too
    /// small to keep), from an estimate made with that extra; nil until it is known.
    @State private var paymentBuiltFeeSompi: UInt64?
    /// From a spending address: what the separate chat notice costs the chatting address.
    @State private var paymentNoticeFeeSompi: UInt64?
    @State private var isEstimatingPaymentFee = false
    @State private var paymentFeeTask: Task<Void, Never>?
    @State private var paymentError: String?
    /// Where this payment comes from (the sheet's From): the chatting address, or one picked
    /// under Choose an Address. Back to the chatting address each time the sheet opens.
    @State private var paymentFrom: SendSource = .chatting
    /// The From address's balance (the amount's Available), loaded by the sheet.
    @State private var paymentFromBalanceSompi: UInt64?
    /// The From balance couldn't be read from a node: said so with Try Again, never a spinner for good (audit 2026-12-10-4 L5).
    @State private var paymentFromBalanceFailed = false
    @State private var paymentFromBalanceRetry = 0
    /// The From step's Choose an Address is on (its list shows), before or after a pick.
    @State private var paymentChoosingFrom = false
    /// Fee speed and a custom fee, and coin control - the same controls as every Send Kaspa
    /// screen (`SendFeeControls`). The extra over the base fee goes to `sendPayment`.
    @State private var paymentFeeTier: WithdrawFeeTier = .normal
    @State private var paymentCustomExtraFeeSompi: UInt64?
    @State private var isEditingPaymentFee = false
    @State private var paymentCustomFeeText = ""
    @State private var paymentManualUtxos: [UTXO]?
    @State private var showPaymentCoinControl = false
    /// The Send KAS sheet's step (amount, review, fee editor) and which way the last move went,
    /// so the next step slides in from the right (forward) or the left (back).
    @State private var paymentStep: PaymentStep = .from
    @State private var paymentStepForward = true
    /// The amount is Max: a From, fee, coin or memo change works it out again.
    @State private var paymentUsedMax = false
    @State private var isEstimatingPaymentMax = false
    /// The fee estimate failed: the swipe waits, and Try Again works it out again.
    @State private var paymentFeeError: String?
    /// A quantum source's coins one transaction can't carry (audit 2026-12-01 M2).
    @State private var paymentCoinsLeftBehind = 0
    /// The running Max: a late answer for an older speed, From or coin pick is dropped.
    @State private var paymentMaxRequest = UUID()
    /// The amount Max set when it was capped at one transaction's coins (the note shows while
    /// the amount is still that).
    @State private var paymentCappedMaxText: String?
    /// The fee being typed on the fee editor, in KAS.
    @State private var paymentFeeDraft = ""
    @State private var recordedAudioURL: URL?
    /// Every part of the encoded on-chain recording, in order; `recordedAudioURL` is the first.
    /// One part for a note of up to 14.5 s, up to 12 for a long note (MESSAGING.md, "Long voice
    /// notes (multi-part)").
    @State private var recordedAudioPartURLs: [URL] = []
    @State private var recordedAudioPreviewURL: URL?
    @State private var isRecording = false
    @State private var recorder: AVAudioRecorder?
    @State private var recordingTimer: Timer?
    @State private var recordingDuration: TimeInterval = 0
    @State private var recordingFeeSompi: UInt64?
    /// Untouched copy of the recorder's full-length PCM, kept only in Nextcloud mode — the
    /// on-chain WebM/Opus encode truncates to the ~13KB payload cap (≈9s), and exporting the
    /// M4A from that would silently re-cap a long Nextcloud recording.
    @State private var nextcloudOriginalRecordingURL: URL?
    @State private var recordingFeeTask: Task<Void, Never>?
    @State private var previewPlayer: AVAudioPlayer?
    @State private var previewIsPlaying = false
    /// The note's length; while the preview plays, `VoicePreviewReadyLabel` draws the running
    /// clock itself, so the whole chat doesn't redraw for it.
    @State private var previewLabel = "--:--"
    @State private var isEncodingAudio = false
    @State private var recorderDelegate = AudioRecorderDelegate()
    @State private var composerAudio = ComposerAudioSession()
    @State private var photoPickerItem: PhotosPickerItem?
    @State private var showPhotoPickerFromMenu = false
    /// The photo / voice note in the composer was sent "via Nextcloud" from the "+" panel.
    /// Everything else (on-chain rows, paste, drop, share extension) goes on chain. Cleared when
    /// the attachment is sent or discarded.
    @State private var nextcloudPhotoRequested = false
    /// The "+" panel's GIF: the picker shows only animated images (`GIFPrep`).
    @State private var gifPickerRequested = false
    /// The pending photo is an animated GIF going on chain: its tiers are GIFs, not JPEGs.
    @State private var pendingPhotoIsGIF = false

    /// GIF: only animated images. Videos only go via Nextcloud: no on-chain path fits one.
    private var photoPickerFilter: PHPickerFilter {
        if gifPickerRequested { return .playbackStyle(PHAsset.PlaybackStyle.imageAnimated) }
        return nextcloudPhotoRequested ? .any(of: [.images, .videos]) : .images
    }
    @State private var nextcloudVoiceRequested = false
    /// A "via Nextcloud" voice note whose upload failed: it stays in the composer with this
    /// error, Retry Upload and "Send the first … on chain" (audit 2026-12-10-5 M10).
    @State private var nextcloudVoiceFailure: String?
    /// "Send the first … on chain" was picked for that note.
    @State private var voiceOnChainChosen = false
    @State private var showNextcloudPicker = false
    /// The + panel's Send > Kaspa Gift: a gift's own steps, ending on its QR code and link (owner, 2026-12-07).
    @State private var showGiftSheet = false
    /// With a Nextcloud server linked, the "+" panel's Camera / Photo / Voice Message rows ask
    /// on chain or via Nextcloud, and File appears.
    @ObservedObject private var nextcloudService = NextcloudService.shared
    @State private var showCamera = false
    /// Camera or microphone access is off: `mediaAccessAlert` explains it and opens Settings.
    @State private var deniedMediaAccess: MediaAccess?
    @State private var pendingPhotoImage: UIImage?
    /// The exact bytes the pending photo was attached from (picker/camera/paste/drop), kept so
    /// a photo sent via Nextcloud can upload the untouched original (HEIC/PNG/JPEG, full
    /// resolution) instead of a re-encode of the decoded UIImage. Cleared with the pending photo.
    @State private var pendingPhotoOriginalData: Data?
    @State private var isCompressingPhoto = false
    /// Send on an on-chain photo: High / Medium / Low (`PhotoQualitySheet`).
    @State private var showPhotoQualitySheet = false
    /// The on-chain photo's quality, asked as soon as it's picked and shown in a pill over it (owner, 2026-12-08).
    @State private var pendingPhotoTier: PhotoTier?
    /// Its speed, from the fee pill's panel: every transaction pays its own fee times this.
    @State private var photoFeeScale: Double = 1
    /// Send tapped with no quality yet (a Nextcloud upload that failed): the photo goes once one is picked.
    @State private var sendAfterQuality = false
    /// The pending photo compressed for each tier, as the sheet works it out; and for which image.
    @State private var photoTierData: [PhotoTier: Data] = [:]
    @State private var photoTierImageID: ObjectIdentifier?
    /// The photo couldn't be made small enough for any quality: the fee pill says so and stops waiting; remove the photo
    /// or tap its quality to try again (audit 2026-12-10-6 B8).
    @State private var photoTierFailed = false
    @State private var photoTierTask: Task<Void, Never>?
    /// The pending photo or video's Nextcloud upload, running while it waits in the composer
    /// (see `startNextcloudUpload`). Nil for an on-chain photo.
    @State private var nextcloudStaged: NextcloudStagedMedia?
    @State private var nextcloudUploadTask: Task<Void, Never>?
    @State private var hasPerformedInitialSetup = false
    @State private var isImageDropTarget = false
    @State private var isMessageFocused = false
    /// The Back button that drops the focus and goes back in one tap (T3): only while the message
    /// box has focus, so the system Back (and its swipe) is there the rest of the time.
    private var backStandsIn: Bool {
        isPushed && isMessageFocused
    }
    @State private var showDesktopEmojiPicker = false
    @State private var emojiInsertionRequest: ComposerTextView.TextInsertionRequest?
    @State private var viewportResetTrigger = UUID()
    /// The Send KAS sheet's confirmation: set once the payment went out, shown by the swipe-up
    /// send screen until Done.
    @State private var sentPayment: SentTransaction?
    /// This screen, to `ChatService`: only it closes the chat it opened.
    @State private var viewerId = UUID()
    @State private var activeChessGameId: String?

    /// On-chain voice notes: 16 kbps, parts of at most 14.5 s, up to 170 s (2:50) - as long as
    /// 1 KAS of fees allows (`VoiceNotePolicy.oneToOne`, MESSAGING.md "Long voice notes"). A note
    /// of one part's length or less is one ordinary message.
    private let voicePolicy = VoiceNotePolicy.oneToOne
    private var maxRecordingDuration: TimeInterval { voicePolicy.maxSeconds }

    /// Nextcloud-uploaded voice notes aren't payload-bound - only the server carries them - so
    /// a "Record via Nextcloud" note runs to the app-wide Nextcloud ceiling.
    private var effectiveMaxRecordingDuration: TimeInterval {
        voiceViaNextcloud ? ComposerMediaLimits.nextcloudVoiceSeconds : maxRecordingDuration
    }

    /// The pending photo / voice note goes via Nextcloud: chosen in the "+" panel, and the server
    /// is still connected.
    private var photoViaNextcloud: Bool { nextcloudPhotoRequested && nextcloudService.isConnected }

    /// The pending photo goes on chain: no Nextcloud upload for it, or the upload failed. Then
    /// Send asks for a quality first (`PhotoQualitySheet`).
    private var pendingPhotoGoesOnChain: Bool {
        guard let staged = nextcloudStaged else { return true }
        if case .failed = staged.phase { return true }
        return false
    }
    private var voiceViaNextcloud: Bool { nextcloudVoiceRequested && nextcloudService.isConnected }
    /// Hard ceiling for one part's WebM file: one transaction carries it with margin at
    /// 2 grams of transient mass per payload byte.
    private var maxAudioBytes: Int { voicePolicy.maxBytes }
    /// 16 kbps CBR in 60 ms Opus frames (`VoiceNotePolicy`, where the part and fee math is).
    /// Every decoder in use takes 60 ms packets: ours decodes into a 120 ms buffer, Android
    /// plays through MediaPlayer and Desktop through the browser's <audio>/decodeAudioData.
    private let opusBitrate: Int32 = VoiceNotePolicy.bitrate
    private let opusFrameMs: Int = VoiceNotePolicy.frameMs
    private let opusSampleRate: Double = 48_000

    private var conversation: Conversation? {
        chatService.conversations.first { $0.contact.address == contact.address }
    }

    /// A chat with your own address — never gated by a handshake (it's you).
    private var isSelfChat: Bool {
        contact.address == WalletManager.shared.currentWallet?.publicAddress
    }

    /// A chat someone else started that you haven't accepted: the whole thread is readable, and
    /// Accept / Reject replace the composer (NO_HANDSHAKE_MESSAGING.md).
    /// Set by Message Requests: what Accept does after accepting (close the sheet, open the chat in Chats).
    @Environment(\.requestAccepted) private var requestAccepted

    private var isRequest: Bool {
        conversation.map { chatService.isMessageRequest($0) } ?? false
    }

    private var isPrivate: Bool {
        chatService.isPrivateChat(contact.address)
    }

    /// A Private chat until they've written back: they aren't notified, and see your messages
    /// once they start a private chat with your address too.
    private var shouldShowPrivateNotice: Bool {
        hasPerformedInitialSetup && isPrivate && !isSelfChat && !hasGenuineIncomingMessage && !isDeclined
    }

    private var messages: [ChatMessage] { derived().messages }
    @State private var arrivals = ChatArrivals()

    private func computeMessages() -> [ChatMessage] {
        // "📤 Sent via another device" placeholders never render: they carry no readable
        // content (an outgoing tx from another device whose text hasn't synced), and showing
        // them added noise without information. The records stay in the store, so when an
        // archive restore later delivers the real text the message appears with content.
        // A request is read in full: Message Requests is the gate now, not a hidden thread.
        // Messages this account can't decrypt are hidden the same way (isHiddenPlaceholder).
        return normalizedMessages.filter { !$0.isHiddenPlaceholder }
    }

    /// The memoized stages, recomputed together only when one of their inputs has changed since
    /// the last read. See `DerivedMessagesCache`.
    private func derived() -> DerivedMessagesCache {
        let key = DerivedMessagesCache.Key(
            snapshotVersion: normalizedMessagesVersion,
            initialLayoutReady: initialLayoutReady,
            loadedMessageCount: loadedMessageCount,
            initialWindowSize: initialMessageWindowSize()
        )
        let cache = derivedCache
        if cache.key != key {
            // A page loaded at the top only moves the window: the filtered thread and the photo
            // rule stay as they are, and only the slice and its timeline are made again (audit
            // 2026-11-27 C3: each page filtered the whole history, three times more for the
            // photo rule while no date was stored).
            if cache.key?.snapshotVersion != key.snapshotVersion {
                let visible = computeMessages()
                if cache.voiceGroupsVersion != normalizedMessagesVersion {
                    cache.voiceGroups = VoicePartGrouping.group(visible)
                    cache.voiceGroupsVersion = normalizedMessagesVersion
                }
                let hidden = cache.voiceGroups.hiddenIds
                cache.messages = hidden.isEmpty ? visible : visible.filter { !hidden.contains($0.id) }
                cache.photosUnlockDate = contactsManager.photosUnlockDate(for: contact.address, messages: cache.messages)
            }
            cache.displayedMessages = computeDisplayedMessages(from: cache.messages)
            cache.timelineItems = ChatTimelineLayout.items(for: cache.displayedMessages)
            cache.key = key
        }
        return cache
    }

    /// Drives the toolbar's quick-access chess icon - nil hides it entirely. Reuses
    /// `chessSummaryCache` (already rebuilt whenever `messages` changes, see
    /// `rebuildMessageSnapshotIfNeeded`) instead of re-scanning, so this stays cheap even though
    /// it's read on every toolbar re-render.
    private var activeChessGame: ChessGameSummary? {
        chessSummaryCache.values.first { !$0.status.isGameOver }
    }

    /// An empty bot chat, on an account with Kaspa to send a message with.
    private func shouldShowBotPrompt(_ conversation: Conversation?) -> Bool {
        KaChatBot.isBot(contact.address)
            && hasPerformedInitialSetup
            && (conversation?.messages.isEmpty ?? true)
            && (walletManager.currentWallet?.balanceSompi ?? 0) > 0
    }

    private var botPrompt: some View {
        Text("Say anything to the bot to get started.")
            .font(.footnote.weight(.medium))
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(.regularMaterial))
            .allowsHitTesting(false)
    }

    /// Holds incoming photos behind Tap to View until `ContactsManager.photosUnlockDate`. The tick redraws the chat
    /// the moment that passes with the chat open.
    private var incomingPhotosBlocked: Bool {
        _ = photosUnlockTick
        guard let date = derived().photosUnlockDate else { return true }
        return Date() < date
    }

    private var shouldShowTopPaginationSpinner: Bool {
        isLoadingOlderMessages && initialViewportPositioned && !displayedMessages.isEmpty
    }

    private func messageSnapshotDigest(for source: [ChatMessage]) -> Int {
        var hasher = Hasher()
        hasher.combine(source.count)
        for message in source {
            hasher.combine(message.id)
            hasher.combine(message.txId)
            hasher.combine(message.timestamp.timeIntervalSinceReferenceDate)
            hasher.combine(message.blockTime)
            hasher.combine(message.deliveryStatus.rawValue)
            hasher.combine(message.isOutgoing)
        }
        return hasher.finalize()
    }

    /// At once for a message of one's own, or one that comes by itself: waiting showed as lag between Send and the bubble's
    /// flight (owner, 2026-12-04). A burst (a sync catching up) is put together.
    private func scheduleMessageSnapshotRebuild(from changed: [ChatMessage]? = nil) {
        snapshotRebuildTask?.cancel()
        let last = (changed ?? conversation?.messages ?? []).last
        let isOwnNew = last.map { $0.isOutgoing && $0.txId.hasPrefix("pending_") && abs($0.timestamp.timeIntervalSinceNow) < 1 } == true
            && last?.id != derivedCache.lastImmediateId
        let count = (changed ?? conversation?.messages ?? []).count
        // only a status (Sent): once the bubble it belongs to has landed
        if !isOwnNew, count == derivedCache.sourceCount, !SendFlight.shared.isResting {
            snapshotRebuildTask = Task { @MainActor in
                await SendFlight.shared.rest()
                guard !Task.isCancelled else { return }
                rebuildMessageSnapshotIfNeeded(force: false)
            }
            return
        }
        if isOwnNew || Date().timeIntervalSince(derivedCache.lastRebuildAt) > 0.4 {
            if isOwnNew { derivedCache.lastImmediateId = last?.id }
            rebuildMessageSnapshotIfNeeded(force: false, from: changed)
            return
        }
        snapshotRebuildTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 90_000_000)
            guard !Task.isCancelled else { return }
            rebuildMessageSnapshotIfNeeded(force: false)
        }
    }

    private func rebuildMessageSnapshotIfNeeded(force: Bool, from changed: [ChatMessage]? = nil) {
        let source = changed ?? conversation?.messages ?? []
        let digest = messageSnapshotDigest(for: source)
        if !force, lastMessageSnapshotDigest == digest {
            return
        }
        lastMessageSnapshotDigest = digest
        derivedCache.lastRebuildAt = Date()
        derivedCache.sourceCount = source.count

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
        let deduped = byTxId.values.sorted(by: isMessageOrderedBefore)
        let before = derivedCache.messages
        normalizedMessages = deduped
        normalizedMessagesVersion &+= 1
        // The window grows with the new message in this same redraw. Left to the count's change, the chat was drawn twice for
        // each message, the first time with its topmost row gone.
        if initialViewportPositioned, loadedMessageCount > 0, messages.count > before.count, !before.isEmpty,
           let startId = renderedWindowStartMessageId, let start = messages.firstIndex(where: { $0.id == startId }) {
            loadedMessageCount = min(max(messages.count - start, messagePageSize), max(messages.count, messagePageSize))
        }

        if let myAddress {
            // Only messages holding a chess type's bytes are unwrapped and parsed, and each game
            // is summarized over those alone (`summarize` skips everything else anyway): this
            // decoded every message of the history on every rebuild (audit 2026-11-27 C1).
            let chessMessages = deduped.filter { PayloadSniff.containsASCII($0.content, PayloadSniff.chessType) }
            let gameIds = Set(chessMessages.compactMap { ChessCodec.parseAny(MessageReplyCodec.unwrappedText($0.content))?.gameId })
            if gameIds.isEmpty {
                if !chessSummaryCache.isEmpty { chessSummaryCache = [:] }
            } else {
                var updated: [String: ChessGameSummary] = [:]
                for gameId in gameIds {
                    updated[gameId] = ChessGameService.summarize(gameId: gameId, in: chessMessages, myAddress: myAddress, contactAddress: contact.address)
                }
                chessSummaryCache = updated
            }
        } else if !chessSummaryCache.isEmpty {
            chessSummaryCache = [:]
        }

        hasOutgoingHandshakeMessage = deduped.contains {
            $0.messageType == .handshake && $0.isOutgoing && $0.deliveryStatus != .failed
        }
        hasIncomingHandshakeMessage = deduped.contains {
            $0.messageType == .handshake && !$0.isOutgoing && $0.deliveryStatus != .failed
        }
        hasGenuineIncomingMessage = deduped.contains {
            !$0.isOutgoing && $0.messageType != .handshake && $0.deliveryStatus != .failed
        }
        hasGenuineOutgoingMessage = deduped.contains {
            $0.isOutgoing && $0.messageType != .handshake && $0.deliveryStatus != .failed
        }
        updateQuantumSafeState(deduped)
    }

    /// Whether the chat is quantum-safe, and its first message sealed that way (`QuantumSafeLedger`).
    private func updateQuantumSafeState(_ messages: [ChatMessage]) {
        let protected = !QuantumSafeChatKeyStore.shared.keys(with: contact.address).isEmpty
        if chatIsQuantumSafe != protected { chatIsQuantumSafe = protected }
        let start = protected ? messages.first(where: { !$0.isHiddenPlaceholder && QuantumSafeLedger.shared.contains($0.txId) })?.id : nil
        if quantumSafeStartId != start { quantumSafeStartId = start }
    }

    private func isMessageOrderedBefore(_ lhs: ChatMessage, _ rhs: ChatMessage) -> Bool {
        if lhs.blockTime != rhs.blockTime {
            return lhs.blockTime < rhs.blockTime
        }
        if lhs.timestamp != rhs.timestamp {
            return lhs.timestamp < rhs.timestamp
        }
        if lhs.id != rhs.id {
            return lhs.id.uuidString < rhs.id.uuidString
        }
        return lhs.txId < rhs.txId
    }

    private var displayedMessages: [ChatMessage] { derived().displayedMessages }

    private func computeDisplayedMessages(from messages: [ChatMessage]) -> [ChatMessage] {
        guard initialLayoutReady else { return [] }
        guard !messages.isEmpty else { return [] }
        if loadedMessageCount <= 0 {
            return Array(messages.suffix(min(initialMessageWindowSize(), messages.count)))
        }
        return Array(messages.suffix(min(loadedMessageCount, messages.count)))
    }

    private var displayedTimelineItems: [ChatTimelineItem] { derived().timelineItems }

    private func shouldPrefer(_ candidate: ChatMessage, over existing: ChatMessage) -> Bool {
        let existingPlaceholder = isPlaceholderContent(existing.content)
        let candidatePlaceholder = isPlaceholderContent(candidate.content)
        if existingPlaceholder != candidatePlaceholder {
            return !candidatePlaceholder
        }
        if existing.deliveryStatus != candidate.deliveryStatus {
            if candidate.deliveryStatus.priority != existing.deliveryStatus.priority {
                return candidate.deliveryStatus.priority > existing.deliveryStatus.priority
            }
        }
        return isMessageOrderedBefore(existing, candidate)
    }

    private func isPlaceholderContent(_ content: String) -> Bool {
        ChatService.isPlaceholderContent(content)
    }

    private var isDeclined: Bool {
        chatService.isConversationDeclined(contact.address)
    }

    /// Cross-platform semantics (matches desktop's `relationshipState == "established"`): both
    /// sides have exchanged at least one genuine, non-handshake message. Until then the recipient
    /// may never see what we send, which is exactly what `handshakeNoticeBanner` explains.
    private var hasEstablishedRelationship: Bool {
        hasGenuineIncomingMessage && hasGenuineOutgoingMessage
    }

    /// Shown from the moment a 1:1 chat opens - deliberately NOT gated on having typed or sent
    /// anything - and retired once the relationship is established OR a handshake FROM them
    /// exists: their handshake (whether accepting ours or initiating their own) proves their
    /// side has the conversation and can see what we send, so waiting for a genuine reply made
    /// the banner outlive a completed handshake. A sent-but-unanswered handshake keeps it up.
    /// Group threads route through `GroupChatDetailView`, so everything here is already 1:1.
    private var shouldShowHandshakeNotice: Bool {
        // `hasPerformedInitialSetup` only defers the decision past the first frame (the message
        // snapshot that feeds the relationship flags is built in `onAppear`), so an established
        // chat never flashes the banner on open.
        // Only where first contact still needs a handshake: an indexer without inbox lookups, and
        // never in a Private chat (which deliberately has no first-contact signal at all).
        hasPerformedInitialSetup && !inboxSupported && !isPrivate
            && !hasEstablishedRelationship && !hasIncomingHandshakeMessage && !isDeclined
    }

    /// The screen and its sheets. Split from `body`, whose single modifier chain got too long for
    /// the type checker.
    private var chatScreenCore: some View {
        // looked up once per pass, not at each read: `conversation` is a search of every chat (audit 2026-12-10 L9)
        let shownConversation = conversation
        let showsRequest = shownConversation.map { chatService.isMessageRequest($0) } ?? false
        let showsBotPrompt = shouldShowBotPrompt(shownConversation)
        return ZStack {
            // Messages
            ScrollViewReader { proxy in
                ScrollView {
                        ScrollViewIntrospector { scrollView in
                            if scrollViewReference.scrollView !== scrollView {
                                scrollViewReference.scrollView = scrollView
                            }
                        }
                        .frame(height: 0)
                        .allowsHitTesting(false)

                        LazyVStack(spacing: 8) {
                            // Debounced rather than setting `isTopAnchorVisible` directly: this
                            // 1pt marker can appear/disappear many times per second during a fast
                            // scroll/fling as it crosses the lazy-loaded viewport edge, and each
                            // flip was cascading into pagination retries and (for the bottom
                            // anchor below) a full animated transition - rapid-fire enough to pin
                            // the main thread and freeze the app. Coalescing to the settled state
                            // keeps pagination/animation responsive without the storm.
                            Color.clear
                                .frame(height: 1)
                                .id("top_anchor")
                                .onAppear {
                                    topAnchorVisibilityWorkItem?.cancel()
                                    let workItem = DispatchWorkItem {
                                        isTopAnchorVisible = true
                                        triggerTopPaginationIfNeeded(using: proxy)
                                    }
                                    topAnchorVisibilityWorkItem = workItem
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: workItem)
                                }
                                .onDisappear {
                                    topAnchorVisibilityWorkItem?.cancel()
                                    let workItem = DispatchWorkItem {
                                        isTopAnchorVisible = false
                                        hasLoadedCurrentTopPage = false
                                    }
                                    topAnchorVisibilityWorkItem = workItem
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: workItem)
                                }
                            // `displayedTimelineItems` (see `ChatTimelineLayout`) already computes
                            // `displayedMessages` exactly once internally, so day separators are
                            // resolved up front rather than re-checked per row.
                            let _ = arrivals.see(displayedMessages.suffix(12).map { ($0.txId, !$0.isOutgoing) })
                            ForEach(displayedTimelineItems) { item in
                                switch item {
                                case .daySeparator(let day):
                                    daySeparator(day)
                                case .message(let index, let message):
                                    if message.id == quantumSafeStartId {
                                        QuantumSafeStartLine { showQuantumSafeInfo = true }
                                    }
                                    messageRow(message)
                                        .sentFlight(id: message.txId, time: Int64(message.timestamp.timeIntervalSince1970 * 1000), isOutgoing: message.isOutgoing, arrivals: arrivals)
                                        .id(message.id)
                                        .background(
                                            RoundedRectangle(cornerRadius: 12)
                                                .fill(highlightedMessageID == message.id ? Color.accentColor.opacity(0.18) : Color.clear)
                                        )
                                        .onAppear {
                                            if index == 0 {
                                                topVisibleMessageId = message.id
                                                triggerTopPaginationIfNeeded(using: proxy)
                                            }
                                            if initialViewportPositioned, index <= nearTopPrefetchThresholdIndex() {
                                                scheduleOlderPrefetchIfNeeded()
                                            }
                                        }
                                        .onDisappear {
                                            if index == 0, topVisibleMessageId == message.id {
                                                topVisibleMessageId = nil
                                                hasLoadedCurrentTopPage = false
                                            }
                                        }
                                }
                            }
                            Color.clear
                                .frame(height: 1)
                                .id("bottom_anchor")
                                .onAppear {
                                    bottomAnchorVisibilityWorkItem?.cancel()
                                    let workItem = DispatchWorkItem {
                                        isBottomAnchorVisible = true
                                    }
                                    bottomAnchorVisibilityWorkItem = workItem
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: workItem)
                                }
                                .onDisappear {
                                    bottomAnchorVisibilityWorkItem?.cancel()
                                    let workItem = DispatchWorkItem {
                                        isBottomAnchorVisible = false
                                    }
                                    bottomAnchorVisibilityWorkItem = workItem
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: workItem)
                                }
                        }
                        .padding(.horizontal)
                        .padding(.top)
                    }
                    // .bottom ONLY while the initial viewport is being positioned or a history
                    // prepend is reflowing - the rest of the time the anchor sits at the inert
                    // .top. A permanently-armed .bottom default anchor (the previous state; the
                    // condition was always .bottom in practice) makes iOS 17+ re-anchor the
                    // viewport bottom-relative on EVERY content size change, so each message the
                    // 2s open-chat poll or live mirror appended shifted a scrolled-up reader's
                    // rows by the new row's height - the up/down yanking while reading history.
                    // Mirrors GroupChatDetailView's identical conditional anchor.
                    .defaultScrollAnchorCompat(!initialViewportPositioned || isGrowingHistoryWindow ? .bottom : .top)
                    .opacity(initialViewportPositioned ? 1 : 0)
                    .overlay {
                        if showsBotPrompt {
                            botPrompt
                        }
                    }
                    // The header rides above the list as a pinned inset, not as a toolbar item:
                    // a 64pt avatar over a name capsule is far taller than a principal item is
                    // given, which is what was drawing it clipped in the first place.
                    .safeAreaInset(edge: .top, spacing: 0) {
                        // Pulled up into the navigation bar's own row, so the avatar sits level
                        // with the back button and the connection dot rather than starting below
                        // them. The negative top padding is what closes that gap - the bar's
                        // height is fixed, so the header has to reach up into it.
                        // Avatar and name open User Info; the space either side jumps to the
                        // first message.
                        VStack(spacing: 0) {
                        chatTitleChip
                        .chatHeaderTapBand(
                            onChip: { showChatInfo = true },
                            onBand: { jumpToChatStart(using: proxy) }
                        )
                            // Reaches up into the navigation bar's row so the avatar sits level
                            // with the back button. Bounded at -52: the inset is measured from
                            // BELOW the safe area, so it can never reach the notch no matter the
                            // device - going further would only eat into the bar's own buttons.
                            .padding(.top, -52)
                            .padding(.bottom, 2)
                            // Nothing on the Chatting Address (owner, 2026-12-05): a slim banner under
                            // the header, never a card over the chat; it stays while its Buy flow or QR is open
                            if !showsRequest, isChattingBalanceZero || buyKaspaFlow.isOpen || fundingQR.isOpen {
                                ChatFundingBanner()
                                    .transition(.move(edge: .top).combined(with: .opacity))
                            }
                        }
                        .animation(.easeInOut(duration: 0.25), value: isChattingBalanceZero)
                    }
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        // Hosting the compose bar as a real `safeAreaInset` (rather than a
                        // floating ZStack overlay with a manually-tracked keyboard offset) is
                        // what guarantees it always sits flush above the keyboard on every
                        // device - this is the mechanism SwiftUI itself uses for keyboard
                        // avoidance, so there's no custom math to get wrong.
                        VStack(spacing: 0) {
                            if showsRequest {
                                // Someone wrote first: read it all, then Accept or Reject.
                                messageRequestBar
                            } else {
                                if shouldShowHandshakeNotice {
                                    // Pinned above the composer (not scrolled away inside the
                                    // message list) so it's visible the instant the chat opens,
                                    // for as long as the relationship isn't established.
                                    handshakeNoticeBanner
                                        .transition(.opacity)
                                }
                                if shouldShowPrivateNotice {
                                    privateChatNotice
                                        .transition(.opacity)
                                }
                                // a payment from a spending address can wait here with nothing on the Chatting Address: it
                                // stays usable (audit 2026-12-08 M7)
                                let composerLocked = isChattingBalanceZero && !paymentStaged && stagedTokenHere == nil
                                inputBar
                                    .disabled(composerLocked)
                                    .allowsHitTesting(!composerLocked)
                                    .grayscale(composerLocked ? 1 : 0)
                                    .opacity(composerLocked ? 0.45 : 1)
                            }
                            // Send KAS, where the keyboard would be (owner, 2026-12-08: not a full-screen sheet); a Message
                            // Requests chat keeps the full sheet, its Review won't fit here (audit 2026-12-08 M10)
                            if showPaymentSheet, !paymentInFullSheet {
                                paymentPanel
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                            }
                            // Send kUSDT and Kaspa Gift, the same way (owner, 2026-12-08)
                            if let token = tokenPanel {
                                tokenSendPanel(token)
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                            }
                            if giftPanelShown {
                                giftPanel
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                            }
                        }
                        .animation(.spring(response: 0.35, dampingFraction: 0.9), value: tokenPanel?.id)
                        .animation(.spring(response: 0.35, dampingFraction: 0.9), value: giftPanelShown)
                        .animation(.spring(response: 0.35, dampingFraction: 0.9), value: stagedTokenHere?.prepared.txid)
                        .animation(.spring(response: 0.35, dampingFraction: 0.9), value: showPaymentSheet)
                        .animation(.spring(response: 0.35, dampingFraction: 0.9), value: paymentStaged)
                        // the payment's state is watched whether its steps show or it waits in the composer
                        .background { paymentObservers }
                        .animation(.easeInOut(duration: 0.25), value: isChattingBalanceZero)
                        .animation(.easeInOut(duration: 0.25), value: shouldShowHandshakeNotice)
                        .padding(.bottom, 2)
                    }
                    .overlay(alignment: .top) {
                        if shouldShowTopPaginationSpinner {
                            ProgressView()
                                .controlSize(.small)
                                .padding(.top, 8)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) { scrollToBottomButton(using: proxy) }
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
                    .onChange(of: pendingJumpToTxId) { txId in
                        guard let txId else { return }
                        jumpToReplyOriginal(txId: txId, using: proxy)
                        pendingJumpToTxId = nil
                    }
                    .onAppear {
                        positionInitialViewport(using: proxy)
                    }
                    .onChange(of: initialLayoutReady) { _ in
                        positionInitialViewport(using: proxy)
                    }
                    .onChange(of: displayedMessages.count) { _ in
                        positionInitialViewport(using: proxy)
                        scheduleOlderPrefetchIfNeeded()
                    }
                    .onChange(of: viewportResetTrigger) { _ in
                        positionInitialViewport(using: proxy)
                    }
                    .onChange(of: messages.last?.id) { _ in
                        let tail = messages.last
                        let tailKey = tail.map { $0.txId.isEmpty ? $0.id.uuidString : $0.txId }
                        let newCount = messages.count
                        let grew = newCount > lastHandledTailCount
                        lastHandledTailCount = newCount
                        guard didInitialScroll else {
                            // First population: positionInitialViewport already jumps to the
                            // bottom instantly (unanimated), so only seed the trackers here.
                            didInitialScroll = true
                            lastSeenTailMessageKey = tailKey
                            return
                        }
                        // Keyed on txId (not in-memory id): snapshot rebuilds can swap the tail's
                        // identity when txId dedup replaces the optimistic local copy with the
                        // store/indexer copy, and that replacement must never scroll or bump the
                        // badge. Requiring growth means deletes never scroll either.
                        let isNewTailMessage = grew && tailKey != lastSeenTailMessageKey
                        lastSeenTailMessageKey = tailKey
                        guard isNewTailMessage, let tail else { return }
                        if tail.isOutgoing && tail.txId.hasPrefix("pending_") {
                            // A send initiated on THIS device: every local send path (message,
                            // audio, payment, handshake) inserts its optimistic row with a
                            // provisional "pending_" txId before broadcast, and provisional ids
                            // never travel through sync or the shared archive (phantom scrub) -
                            // so this is exactly "you just hit send here", and sending implies
                            // returning to now. An own message mirrored in from another device
                            // arrives under its real txId and falls through to the same
                            // near-bottom gate as incoming messages, so it never yanks the
                            // viewport while you're reading history.
                            lastAutoBottomScrollAt = Date()
                            landNearBottomIfFar(using: proxy)
                            SendFlight.shared.land { scrollToBottom(using: proxy, animated: true) }
                        } else if shouldAutoScrollForArrival() {
                            let now = Date()
                            if now.timeIntervalSince(lastAutoBottomScrollAt) > 0.12 {
                                lastAutoBottomScrollAt = now
                                let scroll = { scrollToBottom(using: proxy, animated: true) }
                                if arrivals.hasNew { SendFlight.shared.arrive(otherwise: scroll) } else { scroll() }
                            }
                        } else {
                            newMessagesWhileScrolledUp += 1
                        }
                    }
                    .onChange(of: isBottomAnchorVisible) { visible in
                        if visible {
                            newMessagesWhileScrolledUp = 0
                            hasLoadedCurrentTopPage = false
                        }
                    }
                    .onChange(of: isMessageFocused) { focused in
                        // typing a message puts the keyboard back where Send KAS was (not while one is going out)
                        if focused, showPaymentSheet, !isSendingPayment { showPaymentSheet = false }
                        // never under a gift still going out (audit 2026-12-08-5 M3)
                        if focused {
                            tokenPanel = nil
                            // a gift going out keeps its panel, and the keyboard never stacks over it (audit 2026-12-08-6 L4)
                            if giftGuard.isSending, giftPanelShown {
                                isMessageFocused = false
                                return
                            }
                            closeGiftPanel()
                        }
                        if focused {
                            pinToBottomThroughKeyboardTransition()
                        }
                    }
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { _ in
                                markUserScrollInteractionBegan()
                            }
                            .onEnded { _ in
                                markUserScrollInteractionEndedSoon()
                            }
                    )
                    .simultaneousGesture(
                        // Tapping anywhere in the message list dismisses whichever bubble's
                        // quick-reaction bar is currently open, same as tapping outside a menu
                        // elsewhere in this app dismisses it - runs alongside (not instead of)
                        // whatever else that tap does, since this is a `simultaneousGesture`.
                        TapGesture().onEnded {
                            if activeQuickReactionMessageId != nil {
                                activeQuickReactionMessageId = nil
                            }
                        }
                    )
            }
        }
        .onDrop(
            of: ChatImageAttachmentLoader.supportedDropTypeIdentifiers,
            isTargeted: $isImageDropTarget,
            perform: handleImageDrop
        )
        .overlay { PanelMenuOverlay(menu: plusPanel) }
        .toast(message: toastMessage, style: toastStyle)
        .task {
            KeyboardHeightMemory.start()
            inboxSupported = await chatService.inboxSupported()
        }
        .task(id: contact.address) {
            // its gift requests' answers, for their cards
            if GiftRequestChat.hasAny { GiftRequestManager.shared.load() }
        }
        // Reactive read-marking: the once-at-appear mark silently no-ops when a notification
        // tap opens this chat BEFORE the conversation has loaded (cold start / mid-catch-up),
        // leaving the badge stuck. Whenever unread is nonzero while this chat is open, clear
        // it - covers late loads, catch-up bumps, and store reloads alike.
        .onChange(of: shownConversation?.unreadCount ?? 0) { count in
            // DEBOUNCED: catch-up sync can bump unread once per arriving message - marking
            // read per bump (store fetch + read-status write + notification sweep each
            // time) stormed the main thread into a ~1min hang on resume. One mark after the
            // burst quiets down.
            // Only while K is in front (audit 2026-11-29): with Notification Center, Control
            // Center or the app switcher up (.inactive) or K in the background, a message that
            // arrived lost its unread and its notification without anyone seeing it. The
            // didBecomeActive mark below catches up once K is in front again.
            guard count > 0, conversation != nil, !reactiveReadMarkPending,
                  UIApplication.shared.applicationState == .active else { return }
            reactiveReadMarkPending = true
            Task {
                try? await Task.sleep(nanoseconds: 600_000_000)
                reactiveReadMarkPending = false
                guard UIApplication.shared.applicationState == .active else { return }
                if let current = conversation, current.unreadCount > 0 {
                    await chatService.markConversationAsRead(current)
                }
            }
        }
        // What arrived while K wasn't in front is read once it is, if this chat is still the
        // one open (audit 2026-11-29). A chat left under another tab isn't the active one.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            guard chatService.activeConversationAddress == contact.address,
                  let current = conversation, current.unreadCount > 0 else { return }
            Task { await chatService.markConversationAsRead(current) }
        }
        .navigationBarTitleDisplayMode(.inline)
        // While the message box has focus, the system Back's first tap only dropped the focus and
        // a second one went back (audit 2026-11-27 T3). Its stand-in does both in one tap.
        .navigationBarBackButtonHidden(backStandsIn)
        // Hiding the system Back also turned off the edge swipe back, so a chat couldn't be left
        // by swiping while typing (owner, 2026-11-28): it's turned back on for that time.
        .background(SwipeBackEnabler(enabled: backStandsIn))
        .toolbar {
            if backStandsIn {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        // the keyboard goes now, not on the next runloop: popping with it up
                        // leaves its area as a black band over the list (see onDisappear)
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        isMessageFocused = false
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.backward")
                            .fontWeight(.semibold)
                    }
                    .accessibilityLabel(Text("Back"))
                }
            }
            // This chat's notifications, one tap away (owner, 2026-11-24): the same Silence the
            // Chats list's swipe sets (the contact's notification override at Off).
            if !isSelectingMessages {
                ToolbarItem(placement: .navigationBarTrailing) {
                    let silent = isChatSilenced
                    Button {
                        toggleChatSilence()
                    } label: {
                        Image(systemName: silent ? "bell.slash" : "bell.fill")
                    }
                    .accessibilityLabel(Text(silent ? "Notifications off" : "Notifications on"))
                    .accessibilityHint(Text(silent ? "Unsilence" : "Silence"))
                }
            }
            if let activeChessGame, !isSelectingMessages {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        activeChessGameId = activeChessGame.gameId
                    } label: {
                        ChessTabIcon.view(side: 14)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color.secondary.opacity(0.15)))
                    }
                    .accessibilityLabel(Text("Open active chess game"))
                }
            }
            // Entry point into select mode is a message's long-press "Select" menu item (see
            // `enterSelectMode(with:)`), not a toolbar button - this only ever shows Cancel/Delete
            // once already selecting.
            if isSelectingMessages {
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 16) {
                        Button("Cancel") {
                            isSelectingMessages = false
                            selectedMessageIDs = []
                        }
                        Button {
                            showDeleteMessagesConfirmation = true
                        } label: {
                            Image(systemName: "trash")
                        }
                        .foregroundColor(.red)
                        .accessibilityLabel(Text("Delete"))
                        .disabled(selectedMessageIDs.isEmpty)
                    }
                }
            }
        }
        // the app's panel, never a system alert (audit 2026-12-10-4 L6)
        .panelQuestion(deleteMessagesAlertTitle,
                       note: "This only deletes the message from this device - the recipient still has their own copy, and the encrypted transaction remains permanently on the Kaspa blockchain, visible to anyone but unreadable without your keys. This cannot be undone.",
                       isPresented: $showDeleteMessagesConfirmation, choices: [
            .init(title: "Delete", icon: "trash", isDestructive: true) {
                // A long voice note goes with every part.
                chatService.deleteMessages(expandedForVoiceNotes(selectedMessageIDs), from: contact)
                isSelectingMessages = false
                selectedMessageIDs = []
            },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ])
        // a Message Requests chat's Send a Gift: the full-height sheet, as before (audit 2026-12-08 M10)
        .sheet(isPresented: Binding(get: { showPaymentSheet && paymentInFullSheet }, set: { if !$0 { showPaymentSheet = false } }),
               onDismiss: {
                   paymentInFullSheet = false
                   // UTXO Selection belonged to the sheet: it never comes up over the chat afterwards (audit 2026-12-08-3 M5)
                   showPaymentCoinControl = false
                   if let address = acceptAfterFullSheet {
                       acceptAfterFullSheet = nil
                       chatService.acceptChat(address)
                       // opened from Message Requests: on to the chat in Chats, as Accept does (audit 2026-12-10-4 L5)
                       requestAccepted?(address)
                   }
               }) {
            paymentSheet
                .presentationDetents([.large])
                .sendKaspaSheetSizing()
                .interactiveDismissDisabled(isSendingPayment)
                .highFeeQuestion(isPresented: pendingHighPaymentFee != nil && showPaymentSheet && paymentInFullSheet,
                                 note: AppLocalization.string("This is much more than the network needs."),
                                 onUse: usePendingPaymentFee,
                                 onCancel: { pendingHighPaymentFee = nil })
                // UTXO Selection from the sheet's Review: presented by the sheet itself, the only place it can come up
                // (audit 2026-12-08-3 M5)
                .sheet(isPresented: $showPaymentCoinControl) {
                    if let from = try? chatService.paymentFundingSourceAddress(spendingIndex: paymentFrom.spendingIndex) {
                        CoinControlView(fromAddress: from, initialSelection: paymentManualUtxos) { selection in
                            paymentManualUtxos = selection
                        }
                    }
                }
        }
        // the Send KAS steps sit under the composer now, keyboard-sized (owner, 2026-12-08): nothing works out a fee once
        // it's gone
        .onChange(of: showPaymentSheet) { shown in
            if !shown, !paymentStaged { paymentFeeTask?.cancel() }
            // the panel gone: its fee question with it (L36)
            if !shown { pendingHighPaymentFee = nil }
        }
        // a route elsewhere closes the chat's sheets (audit 2026-12-08-5 L13); never one that can't be swiped away
        .closesOnRoute {
            dollarSendToken = nil; paymentDetailMessage = nil; reactionsSheetTarget = nil; showChatInfo = false
            emojiPickerTarget = nil; showCamera = false; showNextcloudPicker = false; showGiftSheet = false
            showPhotoPickerFromMenu = false  // the menu's Photos picker too (audit 2026-12-10-2 M6)
            if paymentInFullSheet, !isSendingPayment { showPaymentSheet = false }
        }
        .sheet(item: $dollarSendToken) { token in
            // the account this chat belongs to: a late report after a switch is dropped (R5)
            let owner = WalletManager.shared.currentWallet?.publicAddress
            // who it goes to, now: the report can come minutes later, after this screen moved to another chat (audit
            // 2026-12-08-2 M6)
            let recipient = contact
            TokenSendView(token: token, chatRecipient: recipient.address,
                          name: contactsManager.displayName(for: recipient)) { txId, index, amount in
                // the bubble here, and the notice that puts it in their chat too
                chatService.recordTokenPayment(to: recipient, token: token, txId: txId, index: index, amount: amount,
                                               owner: owner)
            }
        }
        .sheet(item: $paymentDetailMessage) { message in
            paymentDetailSheet(for: message)
        }
        .panelQuestion(pendingPhotoIsGIF ? "GIF Quality" : "Photo Quality", note: "", isPresented: $showPhotoQualitySheet,
                       // each at the speed picked, as it will be paid (audit 2026-12-08 L6)
                       choices: PhotoQualitySheet.choices(fees: photoTierFees.mapValues { FeeSpeed.scaled($0, photoFeeScale) }) { photoQualityPicked($0) })
        .sheet(item: $reactionsSheetTarget) { target in
            // In a 1:1 chat there are only ever two people, so the name is either yours or
            // theirs - no roster lookup needed.
            ReactionsSheet(
                entries: (chatService.reactionsByTxId[target.txId] ?? [])
                    .map { ReactionsSheet.Entry(emoji: $0.emoji, reactorAddress: $0.reactorAddress) },
                myAddress: walletManager.currentWallet?.publicAddress ?? "",
                displayName: { _ in contactsManager.displayName(for: contact) },
                avatarURL: { _ in nil }
            )
        }
        .sheet(isPresented: $showChatInfo) {
            ChatInfoView(contact: $contact)
                .environmentObject(contactsManager)
        }
        .fullScreenCover(isPresented: Binding(
            get: { activeChessGameId != nil },
            set: { if !$0 { activeChessGameId = nil } }
        )) {
            if let activeChessGameId {
                ChessGameView(gameId: activeChessGameId, contact: contact)
                    .environmentObject(chatService)
                    .environmentObject(walletManager)
            }
        }
    }

    var body: some View {
        chatScreenCore
        // the app's panel, never a system alert (audit 2026-12-10-6 UI4)
        .panelNotice("Failed to Send", sendErrorNotice)
        // the app's panel, never a system alert (audit 2026-12-08-4 L28)
        .feeTooHighNotice(isPresented: $showFeeTooHigh)
        .highFeeQuestion(isPresented: pendingHighFeeSompi != nil, note: KaspaUnit.label(String(format: AppLocalization.string("%@ KAS is much more than the network needs to send a message."), locale: AppLocalization.locale, formatKasExact(pendingHighFeeSompi ?? 0))),
                         onUse: highFeeUse, onCancel: highFeeCancel)
        // a typed payment fee past 1 KAS: over the whole chat, never inside the clipped panel (audit 2026-12-08-5 L36)
        // inside Message Requests' full sheet it's that sheet's own, never under it (audit 2026-12-08-6 L1)
        .highFeeQuestion(isPresented: pendingHighPaymentFee != nil && showPaymentSheet && !paymentInFullSheet,
                         note: AppLocalization.string("This is much more than the network needs."),
                         onUse: usePendingPaymentFee,
                         onCancel: { pendingHighPaymentFee = nil })
        // a voice note's or photo's speed past 1 KAS in all (audit 2026-12-08 M4)
        .highFeeQuestion(isPresented: pendingHighScale != nil,
                         note: KaspaUnit.label(String(format: AppLocalization.string("%@ KAS is much more than the network needs to send a message."), locale: AppLocalization.locale, formatKasExact(FeeSpeed.scaled((photoFeeIsAdjustable ? photoBaseFeeSompi : recordingFeeSompi) ?? 0, pendingHighScale ?? 1)))),
                         onUse: {
                             if let scale = pendingHighScale { setMediaScale(scale) }
                             syncMessageFeeTier()
                             pendingHighScale = nil
                         },
                         onCancel: {
                             pendingHighScale = nil
                             syncMessageFeeTier()
                         })
        .onChange(of: amountText) { newValue in
            schedulePaymentFee(for: newValue)
        }
        .onChange(of: paymentNote) { _ in
            schedulePaymentFee(for: amountText)
        }
        .onChange(of: paymentFrom) { _ in
            // Coin control and a custom fee belong to the address they were set for.
            paymentManualUtxos = nil
            paymentCustomExtraFeeSompi = nil
            schedulePaymentFee(for: amountText)
        }
        .onAppear {
            if openPaymentOnAppear {
                openPaymentOnAppear = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { openPaymentSheet() }
            }
            if !hasPerformedInitialSetup {
                // Full setup on first appearance (fresh navigation push)
                initialLayoutReady = false
                topVisibleMessageId = nil
                isBottomAnchorVisible = false
                isTopAnchorVisible = false
                isUserInteractingWithScroll = false
                scrollInteractionResetWorkItem?.cancel()
                lastAutoBottomScrollAt = .distantPast
                hasLoadedCurrentTopPage = false
                newMessagesWhileScrolledUp = 0
                isPrefetchingOlderMessages = false
                lastOlderPrefetchAt = .distantPast
                initialViewportPositioned = false
                initialScrollAnchorMessageId = nil
                pendingPrependViewportSnapshot = nil
                historyGrowthAnchorReleaseWorkItem?.cancel()
                isGrowingHistoryWindow = false
                renderedWindowStartMessageId = nil
                lastSeenTailMessageKey = nil
                lastHandledTailCount = 0
                rebuildMessageSnapshotIfNeeded(force: true)
                configureInitialMessageWindow()
                initialLayoutReady = true
                didInitialScroll = false
                hasPerformedInitialSetup = true
            }
            chatService.enterConversation(for: contact.address, viewer: viewerId)
            if messageText.isEmpty {
                messageText = chatService.draft(for: contact.address)
            }
            // a gift link that came while this chat wasn't in view goes in now (audit 2026-12-08-6 M1)
            giftHold.onScreen = true
            DispatchQueue.main.async { placePendingGiftLink() }
            attachPendingShareImageIfAvailable(for: contact.address)
            previousMessagesCount = messages.count
            // Mark conversation as read once when view appears
            if let conversation = conversation {
                Task {
                    await chatService.markConversationAsRead(conversation)
                }
            }
            Task {
                await contactsManager.refreshBalance(for: contact.address)
            }
        }
        // As the chats change, not after the redraw that brings it: each change drew the chat twice.
        // The one trigger for a rebuild once laid out (audit 2026-12-10 L9: the onChange below scheduled it a second
        // time). A chat swapped in place rebuilds itself at once.
        .onReceive(chatService.$conversations) { changed in
            guard initialLayoutReady else { return }
            let now = changed.first(where: { $0.contact.address == contact.address })?.messages
            guard now != conversation?.messages else { return }
            scheduleMessageSnapshotRebuild(from: now ?? [])
        }
        // Only until the first layout; after it the value is a constant nil, so no message list is compared per pass.
        .onChange(of: initialLayoutReady ? nil : conversation?.messages) { _ in
            guard !initialLayoutReady else { return }
            scheduleMessageSnapshotRebuild()
            configureInitialMessageWindow()
            initialLayoutReady = true
        }
        // Extracted, like the group screen's: inline, this closure inside an already-long
        // modifier chain is the kind of expression the type checker gives up on.
        .sheet(item: $emojiPickerTarget) { target in
            emojiPickerSheet(targetTxId: target.id)
        }
        .onDisappear {
            // a gift finishing after this goes into the chat's draft, never a screen nobody sees (audit 2026-12-08-6 M1)
            giftHold.onScreen = false
            // Take the keyboard down before this view goes. Popping with it still up leaves its
            // area behind as a black band over the chat list underneath.
            isMessageFocused = false
            // Not while the chess board is going up over this chat. A full-screen cover makes
            // this view disappear, and leaving here stopped the 2s open-chat poll for as long as
            // the board was open - the opponent's move then arrived only if push or the UTXO
            // subscription happened to carry it, and until then both boards sat on "Waiting on
            // opponent". It also queued the chat's memory trim, which on a long game could drop
            // the invite the board is built from. The board re-enters the conversation itself,
            // and this view re-enters on appear when the board closes.
            if activeChessGameId == nil {
                chatService.leaveConversation(viewer: viewerId)
            }
            chatService.cancelReply()
            cancelRecording()
            // Voice-note playback is owned per bubble; the thread going away is what ends it.
            LazyAudioBubble.stopAllPlayback()
            snapshotRebuildTask?.cancel()
            storedCountTask?.cancel()
            scrollInteractionResetWorkItem?.cancel()
            pendingPrependViewportSnapshot = nil
            // Do NOT reset viewport/scroll state here — @State is destroyed
            // automatically on navigation pop, and on tab switches we want
            // to preserve the scroll position and loaded message count.
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification), perform: handleRecordingInterruption)
        .onChange(of: chatService.replyingTo) { newValue in
            scheduleFeeEstimate(for: messageText, force: true)
            if newValue == nil {
                replyBannerHeight = 0
            }
        }
        .task(id: derived().photosUnlockDate) {
            guard let date = derived().photosUnlockDate else { return }
            contactsManager.storePhotosUnlockDate(date, for: contact.address)
            let wait = date.timeIntervalSinceNow
            guard wait > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            photosUnlockTick &+= 1
        }
        // A group or a room opens over this one: its chess board closes first, or this chat stayed marked as
        // the one being read (`onDisappear`; audit 2026-12-03 M17).
        .onReceive(NotificationCenter.default.publisher(for: .openGroup)) { _ in activeChessGameId = nil }
        .onReceive(NotificationCenter.default.publisher(for: .openPublicChat)) { _ in activeChessGameId = nil }
        .onReceive(NotificationCenter.default.publisher(for: .openChat)) { notification in
            guard let targetAddress = notification.userInfo?["contactAddress"] as? String else { return }
            // inside Message Requests: another chat never swaps in here; the sheet closes and Chats opens it (audit
            // 2026-12-08-4 M7)
            if requestAccepted != nil, targetAddress.lowercased() != contact.address.lowercased() { return }
            if targetAddress == contact.address {
                // Share-sheet handoff into the chat that's already open: refresh the composer
                // pre-fill in place (the draft was just written by the share intake) and attach
                // any staged shared image.
                let draft = chatService.draft(for: contact.address)
                if !draft.isEmpty && draft != messageText {
                    messageText = draft
                }
                attachPendingShareImageIfAvailable(for: contact.address)
                chatService.pendingChatNavigation = nil
                return
            }
            let startInPaymentMode = notification.userInfo?["paymentMode"] as? Bool ?? false
            // Find the target contact
            let target: Contact?
            if let c = contactsManager.contacts.first(where: { $0.address == targetAddress }) {
                target = c
            } else if let conv = chatService.conversations.first(where: { $0.contact.address == targetAddress }) {
                target = conv.contact
            } else {
                target = nil
            }
            guard let newContact = target else { return }
            // a sheet that can't be swiped away (a funding send in kUSDT's panel, a send under way) is never torn down by a
            // swap; the chat waits as the route's pending one (audit 2026-12-08-5 L5)
            guard TabSheets.canClose else {
                // opened once the send is over, unless the person went elsewhere meanwhile (audit 2026-12-08-6 M9)
                let info = notification.userInfo
                TabSheets.whenFree("openChat") { NotificationCenter.default.post(name: .openChat, object: nil, userInfo: info) }
                return
            }
            // Dismiss any active sheet/fullScreenCover before swapping contacts - this view
            // instance is reused in place (no `.id()`, to preserve scroll position) rather than
            // torn down and rebuilt, so a still-presented modal whose content is scoped to the
            // OLD contact (chess chief among them - its gameId won't exist in the new contact's
            // conversation, so `ChessGameView` would spin on a `nil` summary forever) would
            // otherwise stay stuck on screen, silently swallowing this navigation.
            activeChessGameId = nil
            showChatInfo = false
            showCamera = false
            showPaymentSheet = false
            // the memo went with the payment: never the next chat's draft (audit 2026-12-08 M9)
            if paymentStaged { messageText = "" }
            paymentStaged = false
            // the last chat's text fee and speed stay with it (audit 2026-12-08 L8)
            feeOverrideSompi = nil
            textFeeScale = 1
            messageFeeTier = .normal
            messageBaseFeeSompi = nil
            // a high-fee question was about the chat before: never answered for this one (audit 2026-12-08-4 M5)
            pendingHighFeeSompi = nil
            pendingHighTextScale = nil
            highFeeFromSend = false
            acceptedTextScale = nil
            sendAfterEstimate = false
            sendAfterEstimateText = nil
            pendingHighPaymentFee = nil
            giftingRequestId = nil
            dollarSendToken = nil
            // kUSDT and gift panels were for the person before; a staged kUSDT card stays with its own chat (audit
            // 2026-12-08-5 L1), shown only there
            tokenPanel = nil
            closeGiftPanel()
            // a gift link held for the chat before goes into its draft, once that's saved below (audit 2026-12-08-6 L3)
            let heldGiftLink = pendingGiftLink
            pendingGiftLink = nil
            showPhotoQualitySheet = false
            paymentDetailMessage = nil
            plusPanel.close()
            isSelectingMessages = false
            selectedMessageIDs = []
            // What was waiting in the composer was for the person before: a photo left there
            // went to the next one on Send (audit 2026-12-03 H1).
            cancelPendingPhoto()
            // Tear down current conversation (same as onDisappear)
            if chatService.editing(in: contact.address) == nil {
                chatService.setDraft(messageText, for: contact.address)
            } else {
                chatService.clearDraft(for: contact.address)
                chatService.cancelEditing()
            }
            if let heldGiftLink { ChatGiftLinkHold.appendToDraft(heldGiftLink.url, chat: heldGiftLink.chat) }
            // a picker still up would hand its photo to the next person (audit 2026-12-04 M10)
            showPhotoPickerFromMenu = false
            showNextcloudPicker = false
            showGiftSheet = false
            chatService.cancelReply()
            chatService.leaveConversation(viewer: viewerId)
            cancelRecording()
            snapshotRebuildTask?.cancel()
            storedCountTask?.cancel()
            feeEstimateTask?.cancel()
            recordingFeeTask?.cancel()
            scrollInteractionResetWorkItem?.cancel()
            pendingPrependViewportSnapshot = nil
            clearFeeEstimationState()
            chatService.pendingChatNavigation = nil
            // Swap contact in-place and rebuild synchronously.
            // initialViewportPositioned is set to false so
            // positionInitialViewport will scroll and reveal content.
            // viewportResetTrigger fires onChange inside ScrollViewReader
            // to call positionInitialViewport with the proxy.
            contact = newContact
            messageText = ""
            inputMode = .message
            amountText = ""
            fiatAmountState.reset()
            if startInPaymentMode {
                // After the sheets dismissed above have gone.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { openPaymentSheet() }
            }
            initialViewportPositioned = false
            didInitialScroll = false
            topVisibleMessageId = nil
            isBottomAnchorVisible = true
            isTopAnchorVisible = false
            isUserInteractingWithScroll = false
            lastAutoBottomScrollAt = .distantPast
            hasLoadedCurrentTopPage = false
            newMessagesWhileScrolledUp = 0
            isPrefetchingOlderMessages = false
            lastOlderPrefetchAt = .distantPast
            initialScrollAnchorMessageId = nil
            lastMessageSnapshotDigest = nil
            totalStoredMessages = 0
            historyGrowthAnchorReleaseWorkItem?.cancel()
            isGrowingHistoryWindow = false
            renderedWindowStartMessageId = nil
            lastSeenTailMessageKey = nil
            lastHandledTailCount = 0
            rebuildMessageSnapshotIfNeeded(force: true)
            configureInitialMessageWindow()
            previousMessagesCount = messages.count
            previousFirstMessageId = messages.first?.id
            chatService.enterConversation(for: newContact.address, viewer: viewerId)
            messageText = chatService.draft(for: newContact.address)
            attachPendingShareImageIfAvailable(for: newContact.address)
            if let conv = chatService.conversations.first(where: { $0.contact.address == newContact.address }) {
                Task {
                    await chatService.markConversationAsRead(conv)
                }
            }
            viewportResetTrigger = UUID()
            Task {
                await contactsManager.refreshBalance(for: newContact.address)
            }
        }
        .onChange(of: messages.count) { newCount in
            let oldCount = previousMessagesCount
            previousMessagesCount = newCount
            let newFirstId = messages.first?.id
            let headGrew = previousFirstMessageId != nil && newFirstId != previousFirstMessageId
            previousFirstMessageId = newFirstId
            // A delete shrinks the array without moving the tail id; clamp the tail-change
            // handler's growth tracker so the NEXT genuine arrival still registers as growth.
            if newCount < lastHandledTailCount {
                lastHandledTailCount = newCount
            }
            totalStoredMessages = max(totalStoredMessages, messages.count)
            if initialViewportPositioned, newCount > oldCount {
                // Pin the rendered window's START to the same message across data-model growth.
                // The previous grow-by-delta treated EVERY count increase as tail growth, so a
                // background prefetch of OLDER history (which is supposed to stay hidden
                // backlog) silently prepended its whole page into the rendered window with no
                // viewport restore - and, because the backlog then never accumulated, prefetch
                // kept fetching page after page while the user was scrolled up, reflowing the
                // rows they were reading in a loop. Re-deriving loadedMessageCount from the
                // pinned start id handles both directions correctly: tail arrivals extend the
                // window downward (newest message always rendered), head prepends stay hidden.
                if let startId = renderedWindowStartMessageId,
                   let startIndex = messages.firstIndex(where: { $0.id == startId }) {
                    loadedMessageCount = min(
                        max(messages.count - startIndex, messagePageSize),
                        messages.count
                    )
                } else if !headGrew {
                    // Start id unknown or replaced by dedup - fall back to grow-by-delta so the
                    // tail stays covered, then re-pin below.
                    loadedMessageCount = min(
                        max(loadedMessageCount + (newCount - oldCount), messagePageSize),
                        max(newCount, messagePageSize)
                    )
                }
                // else: the growth was at the HEAD and the pin is gone, so there is nothing to
                // derive a window from. Leaving `loadedMessageCount` alone keeps the prefetched
                // page as hidden backlog, which is what it is for.
                //
                // Growing by the delta here instead - which is what this did - prepended a whole
                // page of older history into the RENDERED window, with no viewport snapshot and
                // no `armHistoryGrowthAnchor()`. Every other head growth in this file arms that
                // anchor first (scroll-up pagination, jump-to-reply) precisely because the inert
                // `.top` default anchor holds the top of the content still, so an unarmed prepend
                // pushes the rows being read downward and throws the viewport toward the start of
                // the conversation. That is the "scrolling history randomly jumps to the top"
                // report: not one jump, but one per prefetched page while reading upward.
            }
            if loadedMessageCount == 0 {
                configureInitialMessageWindow()
            } else {
                loadedMessageCount = min(max(loadedMessageCount, messagePageSize), max(messages.count, messagePageSize))
                rememberRenderedWindowStart()
                refreshStoredMessageCountAsync()
            }
        }
    }

    // The high-fee alert and the recording interruption live outside `body`: inline, the body's
    // modifier chain got too long for the type checker.
    private func highFeeUse() {
            let fromSend = highFeeFromSend
            highFeeFromSend = false
            if let scale = pendingHighTextScale {
                // a speed asked about: the scale, priced when it goes (M6), and that fee isn't asked about again (M1)
                textFeeScale = scale
                // by its speed, so an estimate landing meanwhile doesn't ask again (audit 2026-12-08-4 L30)
                acceptedTextScale = scale
                if fromSend { DispatchQueue.main.async { sendMessage() } }
            } else if let sompi = pendingHighFeeSompi {
                applyFeeOverride(sompi)
                // a typed fee replaces the speed only once it's accepted (audit 2026-12-08-2 L2)
                textFeeScale = 1
            }
            pendingHighFeeSompi = nil
            pendingHighTextScale = nil
            syncMessageFeeTier()
    }

    private func highFeeCancel() {
        highFeeFromSend = false
        pendingHighFeeSompi = nil
        pendingHighTextScale = nil
        syncMessageFeeTier()
    }

    /// A call or Siri pauses the recorder (the clock reads currentTime, so it pauses too).
    /// Resume when iOS says so; otherwise Stop keeps what was captured.
    /// A call or Siri also stops the preview: the player was paused under it, and the button
    /// still showed it playing (audit 2026-11-25 M5).
    private func handleRecordingInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
        if AVAudioSession.InterruptionType(rawValue: raw) == .began {
            if previewIsPlaying { stopPreview() }
            return
        }
        guard AVAudioSession.InterruptionType(rawValue: raw) == .ended,
              let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt,
              AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume),
              isRecording, let recorder, !recorder.isRecording else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        recorder.record()
    }

    /// The scroll-to-bottom button, with the count of messages that arrived while scrolled up.
    /// Outside `body`: inline, the body got too long for the type checker.
    @ViewBuilder
    private func scrollToBottomButton(using proxy: ScrollViewProxy) -> some View {
        // not over the Send KAS or fee panel, where it took the keypad's taps (audit 2026-12-08 L12)
        if !isBottomAnchorVisible && initialViewportPositioned && !showPaymentSheet && !stagedPaymentShown && !stagedTokenShown
            && tokenPanel == nil && !giftPanelShown {
            Button {
                Haptics.impact(.light)
                scrollToBottom(using: proxy, animated: true)
            } label: {
                ZStack(alignment: .topTrailing) {
                    Circle()
                        .fill(.regularMaterial)
                        .overlay(
                            Circle()
                                .stroke(KPalette.hairline, lineWidth: 0.8)
                        )
                        .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
                        .frame(width: 36, height: 36)
                        .overlay(
                            Image(systemName: "chevron.down")
                                .font(.scaled(size: 14, weight: .semibold))
                                .foregroundColor(.primary)
                        )

                    if newMessagesWhileScrolledUp > 0 {
                        Text("\(min(newMessagesWhileScrolledUp, 99))")
                            .font(.scaled(size: 11, weight: .bold))
                            .foregroundColor(.black) // black on the accent (audit 2026-12-10-6 UI3)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor))
                            .offset(x: 6, y: -6)
                    }
                }
            }
            // named for VoiceOver, with what came in meanwhile (audit 2026-12-10-3 L11)
            .accessibilityLabel(AppLocalization.string("Go to the newest message"))
            .accessibilityValue(newMessagesWhileScrolledUp > 0
                ? String(format: AppLocalization.string("%lld unread"), Int64(min(newMessagesWhileScrolledUp, 99)))
                : "")
            .padding(.trailing, 12)
            // Base 76pt clears the composer alone; when a reply is active, the
            // reply banner sits above the composer too, so its live-measured
            // height (+ the input bar's own 8pt VStack spacing) is added on top -
            // otherwise this button sits directly on the reply banner's Cancel (X).
            .padding(.bottom, 76 + (chatService.reply(in: contact.address) != nil || chatService.editing(in: contact.address) != nil ? replyBannerHeight + 8 : 0))
            .transition(.opacity.combined(with: .scale(scale: 0.8)))
            .animation(.easeInOut(duration: 0.2), value: isBottomAnchorVisible)
            .animation(.easeInOut(duration: 0.2), value: chatService.reply(in: contact.address) != nil || chatService.editing(in: contact.address) != nil)
        }
    }

    private func initialMessageWindowSize() -> Int {
        let rowsPerScreen = max(12, Int(UIScreen.main.bounds.height / 68.0))
        return max(24, Int(Double(rowsPerScreen) * 1.5))
    }

    private func configuredMessagePageSize() -> Int {
        let base = max(20, Int(UIScreen.main.bounds.height / 68.0))
        // Larger page to reduce visible pagination churn while scrolling older history.
        return max(24, Int(ceil(Double(base) * 1.3)))
    }

    private func olderHistoryBatchSize() -> Int {
        // One page per trigger. Three pages at once (the previous burst) meant a 120-row
        // prepend, whose measurement ran over several frames and stuttered the fling; the
        // hidden backlog (prefetched pages, see prefetchOlderMessagesIfNeeded) is what keeps
        // the next trigger free of a store read.
        max(messagePageSize, 1)
    }

    private func nearTopPrefetchThresholdIndex() -> Int {
        let count = displayedMessages.count
        guard count > 0 else { return 0 }
        return min(max(12, Int(Double(messagePageSize) * 0.9)), count - 1)
    }

    /// Always opens at the bottom (most recent message) rather than resuming at the first unread
    /// message - anchoring to a read cursor meant a new message arriving mid-conversation could
    /// silently open the chat scrolled up into older history instead of showing the newest
    /// content immediately, which was more confusing than helpful.
    private func configureInitialMessageWindow() {
        messagePageSize = configuredMessagePageSize()
        let targetWindow = max(initialMessageWindowSize(), messagePageSize)
        loadedMessageCount = min(messages.count, targetWindow)
        rememberRenderedWindowStart()
        initialScrollAnchorMessageId = nil
        totalStoredMessages = max(totalStoredMessages, messages.count)
        refreshStoredMessageCountAsync()
    }

    private func positionInitialViewport(using proxy: ScrollViewProxy) {
        guard initialLayoutReady else { return }
        guard !initialViewportPositioned else { return }
        guard !displayedMessages.isEmpty else { return }

        let targetMessageId: UUID? = {
            if let anchorMessageId = initialScrollAnchorMessageId,
               displayedMessages.contains(where: { $0.id == anchorMessageId }) {
                return anchorMessageId
            }
            return nil
        }()
        let anchor: UnitPoint = targetMessageId == nil ? .bottom : .top

        DispatchQueue.main.async {
            var transaction = Transaction()
            transaction.animation = nil
            withTransaction(transaction) {
                if let targetMessageId {
                    proxy.scrollTo(targetMessageId, anchor: anchor)
                } else {
                    proxy.scrollTo("bottom_anchor", anchor: anchor)
                }
            }
            hasLoadedCurrentTopPage = false
            initialViewportPositioned = true
            // The chat is at its newest message now: seed the tail trackers here, so the next
            // message to arrive is new and scrolls in (or counts on the badge). They were only
            // seeded by the first tail change, so the first message after opening a chat with
            // history was taken for the initial load and landed below the screen unseen - the
            // tapped notification's own message, which arrives a moment after the chat opens.
            if !didInitialScroll {
                let tail = messages.last
                lastSeenTailMessageKey = tail.map { $0.txId.isEmpty ? $0.id.uuidString : $0.txId }
                lastHandledTailCount = messages.count
                didInitialScroll = true
            }
        }
    }

    private func triggerTopPaginationIfNeeded(using proxy: ScrollViewProxy) {
        guard initialViewportPositioned else { return }
        guard isTopAnchorVisible else { return }
        guard !hasLoadedCurrentTopPage else { return }
        hasLoadedCurrentTopPage = true
        let started = loadMoreMessagesPage(using: proxy)
        if !started {
            hasLoadedCurrentTopPage = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                triggerTopPaginationIfNeeded(using: proxy)
            }
        }
    }

    private func markUserScrollInteractionBegan() {
        // Called on every touch move of a scroll: write the state only when it changes, so the
        // drag doesn't redraw the chat screen on every frame.
        if scrollInteractionResetWorkItem != nil {
            scrollInteractionResetWorkItem?.cancel()
            scrollInteractionResetWorkItem = nil
        }
        if !isUserInteractingWithScroll { isUserInteractingWithScroll = true }
    }

    private func markUserScrollInteractionEndedSoon() {
        scrollInteractionResetWorkItem?.cancel()
        let workItem = DispatchWorkItem {
            isUserInteractingWithScroll = false
        }
        scrollInteractionResetWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: workItem)
    }

    /// Re-pins `renderedWindowStartMessageId` to the first message of the current suffix window.
    /// Derived from `messages` directly (not `displayedMessages`) so it also works before
    /// `initialLayoutReady`.
    private func rememberRenderedWindowStart() {
        guard loadedMessageCount > 0, !messages.isEmpty else {
            renderedWindowStartMessageId = nil
            return
        }
        let startIndex = max(0, messages.count - loadedMessageCount)
        renderedWindowStartMessageId = messages[startIndex].id
    }

    /// Re-arms the `.bottom` default anchor for the duration of a history-window growth so the
    /// prepend reflow keeps the viewport pinned (SwiftUI holds the bottom-relative offset), then
    /// releases back to the inert `.top`. The release is a cancellable work item so back-to-back
    /// pagination bursts keep the anchor armed continuously instead of dropping it mid-growth.
    private func armHistoryGrowthAnchor() {
        historyGrowthAnchorReleaseWorkItem?.cancel()
        isGrowingHistoryWindow = true
        let workItem = DispatchWorkItem {
            isGrowingHistoryWindow = false
        }
        historyGrowthAnchorReleaseWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
    }

    /// Whether the reader's viewport bottom is within about one bubble row of the newest content.
    /// Read straight off the introspected UIScrollView, so at tail-arrival time this measures the
    /// PRE-insert baseline (the new row hasn't been laid out yet) - a reader pinned to the end
    /// keeps passing this gate through a multi-message catch-up batch.
    private func isNearBottomOfContent() -> Bool {
        guard let scrollView = scrollViewReference.scrollView else {
            // No geometry yet - fall back to the debounced bottom-anchor marker.
            return isBottomAnchorVisible
        }
        let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height
            - scrollView.adjustedContentInset.bottom
        let distanceFromBottom = scrollView.contentSize.height - visibleBottom
        return distanceFromBottom <= 120
    }

    /// At-bottom gate for an ARRIVING message (incoming, or an own message mirrored in from
    /// another device): auto-scroll only when the reader is effectively at the end and not
    /// actively touching the list. A reading position anywhere above stays rock-solid; the
    /// scroll-to-latest button badge picks the message up instead.
    private func shouldAutoScrollForArrival() -> Bool {
        guard !isUserInteractingWithScroll else { return false }
        if let scrollView = scrollViewReference.scrollView,
           scrollView.isTracking || scrollView.isDragging {
            return false
        }
        // Mid-flight of a just-fired auto-scroll animation the geometry briefly reads as
        // not-at-bottom; treat the burst as still pinned so catch-up batches keep following.
        if Date().timeIntervalSince(lastAutoBottomScrollAt) < 0.8 { return true }
        return isNearBottomOfContent()
    }

    private func refreshStoredMessageCountAsync() {
        storedCountTask?.cancel()
        let contactAddress = contact.address
        storedCountTask = Task(priority: .utility) {
            let storedCount = await chatService.storedMessageCountAsync(for: contactAddress)
            guard !Task.isCancelled else { return }
            totalStoredMessages = max(storedCount, messages.count)
        }
    }

    private func capturePrependViewportSnapshot() {
        guard let scrollView = scrollViewReference.scrollView else { return }
        pendingPrependViewportSnapshot = PrependViewportSnapshot(
            contentHeight: scrollView.contentSize.height,
            offsetY: scrollView.contentOffset.y
        )
    }

    private func restoreViewportFromPrependSnapshotIfPossible() -> Bool {
        guard let snapshot = pendingPrependViewportSnapshot else { return false }
        guard let scrollView = scrollViewReference.scrollView else { return false }

        // Runs during a drag or a fling too (a73ef06d): a delta-adjusted offset keeps UIKit's
        // momentum, where dropping the snapshot and trusting the re-armed bottom anchor
        // (armHistoryGrowthAnchor) raced it and lost the reading position. Whether the anchor
        // and this restore can both move the list in the same frame under the finger is open
        // (smoothness audit 2026-11-27 C11, not reproduced).
        let deltaHeight = scrollView.contentSize.height - snapshot.contentHeight
        // Wait for layout/content size to settle.
        guard abs(deltaHeight) > 0.5 else { return false }

        let minOffsetY = -scrollView.adjustedContentInset.top
        let maxOffsetY = max(
            minOffsetY,
            scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        )
        let targetOffsetY = min(max(snapshot.offsetY + deltaHeight, minOffsetY), maxOffsetY)
        if abs(scrollView.contentOffset.y - targetOffsetY) > 0.5 {
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: targetOffsetY), animated: false)
        }
        pendingPrependViewportSnapshot = nil
        return true
    }

    /// Puts the reader back exactly where they were after older rows were added above them.
    ///
    /// Works from the scroll view's own numbers (content height before and after, offset before)
    /// so it is exact to the point, and keeps checking for up to half a second because a big
    /// prepend into a LazyVStack grows the content over several frames, not one.
    ///
    /// There is deliberately NO fallback that scrolls to a message. The old one scrolled to
    /// `topVisibleMessageId`, which is the FIRST row of the rendered window (it is set from the
    /// row at index 0), not the row the reader was looking at - so whenever the exact restore
    /// gave up, the list snapped to the top of everything loaded. That was the "randomly
    /// spawn at the very top" while scrolling up. If the numbers never settle, leaving the
    /// offset alone is always better than that.
    private func restoreViewportAfterPrepend(
        using proxy: ScrollViewProxy,
        fallbackAnchorMessageId: UUID?,
        attemptsLeft: Int = 30
    ) {
        DispatchQueue.main.async {
            if restoreViewportFromPrependSnapshotIfPossible() {
                return
            }
            guard attemptsLeft > 0 else {
                pendingPrependViewportSnapshot = nil
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) {
                restoreViewportAfterPrepend(
                    using: proxy,
                    fallbackAnchorMessageId: fallbackAnchorMessageId,
                    attemptsLeft: attemptsLeft - 1
                )
            }
        }
    }

    @discardableResult
    private func loadMoreMessagesPage(using proxy: ScrollViewProxy) -> Bool {
        let viewportAnchorMessageId = topVisibleMessageId ?? displayedMessages.first?.id
        let batchSize = olderHistoryBatchSize()
        if loadedMessageCount < messages.count {
            let now = Date()
            guard now.timeIntervalSince(lastOlderPageRequestAt) > 0.25 else { return false }
            lastOlderPageRequestAt = now
            capturePrependViewportSnapshot()
            armHistoryGrowthAnchor()
            loadedMessageCount = min(messages.count, loadedMessageCount + batchSize)
            rememberRenderedWindowStart()
            restoreViewportAfterPrepend(using: proxy, fallbackAnchorMessageId: viewportAnchorMessageId)
            hasLoadedCurrentTopPage = false
            if isTopAnchorVisible {
                triggerTopPaginationIfNeeded(using: proxy)
            }
            scheduleOlderPrefetchIfNeeded()
            return true
        }

        guard !isLoadingOlderMessages else { return false }
        let now = Date()
        guard now.timeIntervalSince(lastOlderPageRequestAt) > 0.08 else { return false }
        lastOlderPageRequestAt = now

        if totalStoredMessages <= messages.count {
            refreshStoredMessageCountAsync()
        }

        capturePrependViewportSnapshot()
        isLoadingOlderMessages = true
        Task { @MainActor in
            let loaded = await chatService.loadOlderMessagesPageAsync(for: contact.address, pageSize: batchSize)
            isLoadingOlderMessages = false

            if loaded > 0 {
                armHistoryGrowthAnchor()
                loadedMessageCount = min(messages.count, loadedMessageCount + loaded)
                rememberRenderedWindowStart()
                restoreViewportAfterPrepend(using: proxy, fallbackAnchorMessageId: viewportAnchorMessageId)
                hasLoadedCurrentTopPage = false
                if isTopAnchorVisible {
                    triggerTopPaginationIfNeeded(using: proxy)
                }
            } else {
                // Keep local upper bound in sync to avoid repeated no-op fetch attempts.
                totalStoredMessages = max(totalStoredMessages, messages.count)
                pendingPrependViewportSnapshot = nil
            }
            refreshStoredMessageCountAsync()
            scheduleOlderPrefetchIfNeeded()
        }
        return true
    }

    private func scheduleOlderPrefetchIfNeeded() {
        DispatchQueue.main.async {
            prefetchOlderMessagesIfNeeded()
        }
    }

    private func prefetchOlderMessagesIfNeeded() {
        guard initialViewportPositioned else { return }
        guard !isLoadingOlderMessages else { return }
        guard !isPrefetchingOlderMessages else { return }

        let batchSize = olderHistoryBatchSize()
        let hiddenBacklog = max(0, messages.count - loadedMessageCount)
        // Keep several pages hidden so a top-scroll trigger is a window move, never a store read.
        guard hiddenBacklog < (batchSize * 6) else { return }

        let now = Date()
        guard now.timeIntervalSince(lastOlderPrefetchAt) > 0.08 else { return }
        lastOlderPrefetchAt = now

        if totalStoredMessages <= messages.count {
            refreshStoredMessageCountAsync()
        }
        guard messages.count < totalStoredMessages else { return }

        isPrefetchingOlderMessages = true
        Task { @MainActor in
            _ = await chatService.loadOlderMessagesPageAsync(for: contact.address, pageSize: batchSize)
            isPrefetchingOlderMessages = false
            refreshStoredMessageCountAsync()
        }
    }

    private enum InputMode {
        case message
        case audio

        var icon: String {
            switch self {
            case .message: return "arrow.up.circle.fill"
            case .audio: return "mic.circle.fill"
            }
        }
    }

    // MARK: - New-chat handshake notice

    /// Accept / Reject, in place of the composer while the chat is a Message Request.
    private var messageRequestBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Button(role: .destructive) {
                    showRejectRequestConfirm = true
                } label: {
                    Text("Reject")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                Button {
                    Haptics.success()
                    chatService.acceptChat(contact.address)
                    // opened from Message Requests: on to the chat in Chats
                    requestAccepted?(contact.address)
                } label: {
                    Text("Accept")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(glassBackground(cornerRadius: 0).ignoresSafeArea(edges: .bottom))
        // the app's panel (L18; a system alert before)
        .panelQuestion("Reject this request?",
                       note: "Their messages are deleted from this device, and this address can't reach you again until you write to them.",
                       isPresented: $showRejectRequestConfirm, choices: [
            .init(title: "Reject", icon: "hand.raised", isDestructive: true) {
                chatService.rejectChat(contact)
                dismiss()
            },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ])
    }

    /// A Private chat that hasn't heard back yet: why the other person isn't notified.
    private var privateChatNotice: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 1)
            Text("Private chat - nothing links you two on chain, so \(contactsManager.displayName(for: contact)) isn't notified. They'll see your messages once they start a private chat with your address too.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(glassBackground(cornerRadius: 12))
        .padding(.horizontal)
        .padding(.bottom, shouldShowComposerHelperRow ? 22 : 4)
    }

    /// Copy is byte-identical to desktop's banner - keep the two in sync if either changes. The
    /// last sentence is the privacy caveat: a handshake is a direct on-chain transaction between
    /// the two chatting addresses, publicly linking them, unlike ordinary aliased traffic.
    private var handshakeNoticeBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "hand.wave")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 1)
                KaspaUnit.text("The recipient won't see your messages until they message you or you ping them with a handshake. Handshakes cost 0.2 KAS and are returned to you if they accept. You lose privacy if you ping them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                handshakeNoticeSendButton
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(glassBackground(cornerRadius: 12))
        .padding(.horizontal)
        // The fee/available pills float ~26pt above the composer's own top edge; this clearance
        // keeps them off the banner instead of letting them sit on its text.
        .padding(.bottom, shouldShowComposerHelperRow ? 22 : 4)
    }

    /// Shortcut to the exact same action as the "+" menu's "Send Handshake" row - `sendHandshake()`
    /// -> `ChatService.sendHandshake(to:isResponse:)`, which owns the whole send/fee flow and
    /// surfaces failures through this view's `error` alert. No extra confirmation here: that path
    /// doesn't show one, and adding a second prompt would diverge from the menu entry.
    private var handshakeNoticeSendButton: some View {
        Button {
            sendHandshake()
        } label: {
            HStack(spacing: 6) {
                if isRespondingHandshake {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: hasUnansweredOutgoingHandshake ? "arrow.clockwise" : "hand.wave.fill")
                        .font(.caption2)
                }
                // Says what already happened once the request is out, so the unchanged banner
                // (it stays up until they reply) can't read as "the tap did nothing".
                Text(hasUnansweredOutgoingHandshake ? "Handshake sent - send again" : "Send Handshake")
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
            .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 0.8))
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
        .disabled(!canSendRequestToCommunicate)
        .opacity(canSendRequestToCommunicate ? 1 : 0.55)
    }

    // MARK: - Unified Input Bar (handles all handshake states)

    private var inputBar: some View {
        VStack(spacing: 8) {
            if let editing = chatService.editing(in: contact.address) {
                editBanner(for: editing)
            } else if let reply = chatService.reply(in: contact.address) {
                replyBanner(for: reply)
            }
            if let composerPaymentRequest {
                ComposerPaymentRequestPreview(request: composerPaymentRequest, onRemove: removeComposerPaymentRequest)
                    .padding(.bottom, shouldShowComposerHelperRow ? 22 : 4)
            }
            ZStack(alignment: .topLeading) {
                HStack(spacing: 12) {
                    inputFieldWithState

                    if shouldShowDesktopEmojiButton {
                        desktopEmojiButton
                    }

                    sendButtonArea
                }

                if shouldShowComposerHelperRow && !isDeclined {
                    // One compact row, width-constrained so it can NEVER overflow the screen
                    // edge (the old free-floating .offset(x:) row let a third pill clip off
                    // narrow screens). The fee pill keeps its natural size (layoutPriority);
                    // the available pill absorbs any squeeze by tail-truncating its text. The
                    // fresh-address indicator lives INSIDE the available pill now (small accent
                    // arrow) instead of being a third pill.
                    HStack(spacing: 6) {
                        if let stagedToken = stagedTokenHere, stagedTokenShown {
                            stagedTokenFeePill(stagedToken)
                                .layoutPriority(1)
                        } else if stagedPaymentShown {
                            stagedPaymentFeePill
                                .layoutPriority(1)
                        } else if photoFeeIsAdjustable {
                            // the photo's quality and its fee, each a tap to change (owner, 2026-12-08)
                            photoQualityPill
                            photoFeePill
                                .layoutPriority(1)
                        } else if shouldShowFeeBubble {
                            feeBubble
                                .layoutPriority(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 32)
                    .padding(.trailing, 12)
                    .offset(y: -26)
                    .transition(.opacity)
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .overlay {
            if isImageDropTarget && canAcceptImageAttachment {
                RoundedRectangle(cornerRadius: 24)
                    .strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 1.5)
                    .padding(.horizontal, 8)
                    .allowsHitTesting(false)
            }
        }
        .background(pendingPhotoReturnShortcutButton)
        .mediaAccessAlert($deniedMediaAccess)
        .fullScreenCover(isPresented: $showCamera) {
            CameraCaptureView(
                onCapture: { data in
                    showCamera = false
                    if !attachImageData(data) { nextcloudPhotoRequested = false }
                },
                onCancel: {
                    showCamera = false
                    nextcloudPhotoRequested = false
                },
                // Video mode only exists on "Take Photo via Nextcloud" - there is no on-chain
                // path that fits a video.
                onCaptureVideo: photoViaNextcloud
                    ? { fileURL in
                        showCamera = false
                        stageNextcloudVideo(fileURL)
                    }
                    : nil
            )
            .ignoresSafeArea()
        }
    }

    /// Pre-seeds the link-preview cache with what we just uploaded — the sender's own bubble
    /// renders the media card instantly with zero network, no probe round trip needed (we
    /// KNOW the kind/name/size; only recipients have to discover them).
    private func seedNextcloudPreview(for shareURL: URL, kind: NextcloudMediaKind, title: String, byteSize: Int) async {
        guard let endpoints = LinkPreviewService.nextcloudShareEndpoints(for: shareURL) else { return }
        await LinkPreviewService.shared.seed(LinkPreviewData(
            url: shareURL,
            title: title,
            description: nil,
            imageURLString: endpoints.previewURL.absoluteString,
            siteName: shareURL.host.map { "Nextcloud · \($0)" } ?? "Nextcloud",
            nextcloudMedia: kind,
            mediaDownloadURLString: endpoints.downloadURL.absoluteString,
            mediaByteSize: Int64(byteSize)
        ))
    }

    // MARK: - Nextcloud staged media (uploads while it waits in the composer)

    /// A video picked or recorded "via Nextcloud" waits in the composer like a photo (its first
    /// frame as the thumbnail) and starts uploading right away. It used to send on its own the
    /// moment it was picked.
    private func stageNextcloudVideo(_ fileURL: URL) {
        // it stays with the person it was picked for (audit 2026-12-04 M10)
        let picked = contact.address
        Task {
            defer { try? FileManager.default.removeItem(at: fileURL) }
            let data: Data
            let ext: String
            let contentType: String
            do {
                // its location and other metadata out first: the share link is public (audit 2026-12-10-4 M5)
                guard let clean = await MediaLocationStrip.videoWithoutLocation(fileURL) else { throw CocoaError(.fileReadUnknown) }
                defer { try? FileManager.default.removeItem(at: clean.url) }
                let cleanURL = clean.url
                data = try await Task.detached { try Data(contentsOf: cleanURL) }.value
                // the name and type of the file as cleaned, not as picked (audit 2026-12-10-5 L1)
                ext = clean.ext
                contentType = clean.contentType
            } catch {
                await MainActor.run {
                    nextcloudPhotoRequested = false
                    self.error = "Couldn't load that video. Please try another."
                }
                return
            }
            let thumbnail = await VideoThumbnail.image(for: fileURL)
            let filename = "video_\(Self.mediaTimestampFormatter.string(from: Date())).\(ext)"
            await MainActor.run {
                guard contact.address == picked, canAcceptImageAttachment else { return }
                pendingPhotoImage = thumbnail ?? UIImage(systemName: "video.fill")
                pendingPhotoOriginalData = nil
                isMessageFocused = false
                schedulePhotoFeeEstimate()
                startNextcloudUpload(kind: .video, data: data, filename: filename, contentType: contentType)
            }
        }
    }

    /// A photo staged "via Nextcloud" starts uploading its best-quality bytes right away.
    private func startNextcloudPhotoUpload(for image: UIImage) {
        guard let upload = nextcloudPhotoUpload(for: image) else {
            nextcloudStaged = NextcloudStagedMedia(kind: .image, phase: .failed)
            nextcloudPhotoRequested = false
            schedulePhotoFeeEstimate()
            showToast("Nextcloud upload failed. Send puts the photo on chain instead.", style: .error)
            return
        }
        startNextcloudUpload(kind: .image, data: upload.data, filename: upload.filename, contentType: upload.contentType)
    }

    /// Uploads the staged media while it sits in the composer; the send button spins until the
    /// share link is back, and a tap then sends it (`sendPendingPhotoAsync`). A photo that fails
    /// to upload goes on chain when sent; a video that fails is dropped, as nothing else carries
    /// one. Removing the pending media cancels the upload.
    private func startNextcloudUpload(kind: NextcloudStagedMedia.Kind, data: Data, filename: String, contentType: String) {
        nextcloudUploadTask?.cancel()
        let staged = NextcloudStagedMedia(kind: kind)
        nextcloudStaged = staged
        nextcloudUploadTask = Task {
            // a GIF whose location couldn't be removed: not uploaded, and said so (audit 2026-12-10-5 L1)
            var gifNotCleaned = false
            do {
                // a photo's GPS out before it goes to a public link (M5); a video was cleaned when staged
                var data = data, filename = filename, contentType = contentType
                if kind == .image {
                    let (raw, name, type) = (data, filename, contentType)
                    guard let clean = await Task.detached(priority: .userInitiated, operation: {
                        MediaLocationStrip.shareablePhoto(raw, filename: name, contentType: type)
                    }).value else {
                        gifNotCleaned = MediaLocationStrip.isGIF(raw)
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    try Task.checkCancellation()
                    (data, filename, contentType) = (clean.data, clean.filename, clean.contentType)
                }
                let shareURL = try await NextcloudService.shared.uploadMediaAndShare(
                    data: data,
                    filename: filename,
                    contentType: contentType
                )
                await seedNextcloudPreview(for: shareURL, kind: kind == .video ? .video : .image, title: filename, byteSize: data.count)
                await MainActor.run {
                    guard nextcloudStaged?.id == staged.id else { return }
                    nextcloudStaged?.phase = .ready(shareURL)
                }
            } catch {
                guard !Task.isCancelled else { return }
                AppLog.log("[ChatDetailView] Nextcloud %@ upload failed: %@",
                           kind == .video ? "video" : "photo", error.localizedDescription)
                await MainActor.run {
                    guard nextcloudStaged?.id == staged.id else { return }
                    if kind == .video {
                        cancelPendingPhoto()
                        self.error = displayErrorMessage(error)
                    } else {
                        nextcloudStaged?.phase = .failed
                        nextcloudPhotoRequested = false
                        schedulePhotoFeeEstimate()
                        showToast(gifNotCleaned
                                  ? AppLocalization.string("This GIF's location couldn't be removed, so it wasn't uploaded. Send puts it on chain instead.")
                                  : AppLocalization.string("Nextcloud upload failed. Send puts the photo on chain instead."),
                                  style: .error)
                    }
                }
            }
        }
    }

    private func takePhoto(viaNextcloud: Bool = false) {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            self.error = "Camera not available on this device."
            return
        }
        if MediaAccess.camera.isDenied {
            deniedMediaAccess = .camera
            return
        }
        Task { @MainActor in
            // A fresh Don't Allow just closes: they've only now said no.
            guard await MediaAccess.camera.request() else { return }
            nextcloudPhotoRequested = viaNextcloud
            showCamera = true
        }
    }

    @ViewBuilder
    private var pendingPhotoReturnShortcutButton: some View {
        if shouldInstallPendingPhotoReturnShortcut {
            Button {
                handleSend()
            } label: {
                Color.clear
                    .frame(width: 1, height: 1)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: [])
            .accessibilityHidden(true)
        }
    }

    private var shouldInstallPendingPhotoReturnShortcut: Bool {
        ChatSendKeyboardShortcutPolicy.shouldInstallReturnShortcut(
            hasPendingPhoto: pendingPhotoImage != nil,
            isSending: isSending,
            isCompressingPhoto: isCompressingPhoto,
            isDeclined: isDeclined
        )
    }

    private var inputFieldWithState: some View {
        Group {
            if isDeclined {
                disabledTextField(placeholder: AppLocalization.string("Conversation declined"))
            } else {
                inputField
            }
        }
    }

    private func disabledTextField(placeholder: String) -> some View {
        Text(placeholder)
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(glassBackground(cornerRadius: 20).opacity(0.7))
    }

    private var sendButtonArea: some View {
        Group {
            if isDeclined {
                EmptyView()
            } else if stagedTokenShown {
                // the kUSDT waiting above goes; what's typed follows as a message
                sendButton(tapAction: { sendStagedToken() }, isDisabled: isSendingToken)
            } else if stagedPaymentShown {
                // Send sends the payment waiting above, with the text as its memo; never while a photo or voice note is
                // what the composer shows (audit 2026-12-08 H2)
                sendButton(
                    tapAction: { sendStagedPayment() },
                    // a fee that couldn't be worked out leaves Send on, so its tap says why (L12)
                    isDisabled: isSendingPayment || isEstimatingPaymentFee || isEstimatingPaymentMax
                        || (paymentTotalFeeSompi == nil && paymentFeeError == nil)
                )
            } else if inputMode == .message && pendingPhotoImage == nil && !composerHasText {
                composerPlusMenu
            } else {
                sendButton(
                    tapAction: { handleSend() },
                    isDisabled: !canSend
                )
            }
        }
    }

    /// Entry point for every "other than a plain text message" thing you can send — matches
    /// Android 3.0's "+" composer menu (Pay in Kaspa / Photo / Audio Message / Send Handshake),
    /// replacing the old row of always-visible quick-action pills + a separate standalone photo
    /// button that used to clutter this same spot.
    /// The chat's title: avatar and name as one tappable chip into User Info.
    ///
    /// It was a VStack - a 36pt avatar with the name underneath - which is taller than the
    /// navigation bar gives a principal item, so the avatar was drawn clipped at the top and
    /// only settled once the bar re-laid out. Side by side fits the bar's height, which lets the
    /// avatar be BIGGER rather than smaller, and the glass capsule is what says "this is a
    /// button" - iMessage's header has the same affordance.
    private var chatTitleChip: some View {
        Button {
            showChatInfo = true
        } label: {
            VStack(spacing: -5) {
                KNSAvatarView(
                    avatarURLString: nil,
                    fallbackText: contactsManager.displayName(for: contact),
                    size: 60,
                    contactAddress: contact.address
                )
                // Drawn over the capsule, which tucks under it - the negative spacing is what
                // makes the two read as one piece rather than a stack.
                .zIndex(1)

                HStack(spacing: 4) {
                    Text(contactsManager.displayName(for: contact))
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if chatIsQuantumSafe {
                        Image(systemName: "lock.shield.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.accentColor)
                            .accessibilityLabel(Text("Quantum-Safe"))
                    }
                    Image(systemName: "chevron.forward")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary.opacity(0.6))
                }
                // Messages' header (owner, 2026-11-24): a slim pill tucked just under a big photo
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 8)
                // iMessage's floating pill: a thin material so the messages scrolling underneath
                // actually show through it (the scroll view extends under this inset, so there IS
                // live content to blur), a hairline edge to keep it legible against a light
                // bubble, and a soft shadow so it reads as sitting above the thread rather than
                // painted onto the bar.
                .background(
                    Capsule()
                        .fill(.ultraThinMaterial)
                        .overlay(Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
                        .shadow(color: Color.black.opacity(0.10), radius: 6, x: 0, y: 2)
                )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(ChatHeaderChipButtonStyle())
        .simultaneousGesture(TapGesture().onEnded { Haptics.selection() })
        .accessibilityLabel(Text("Chat info for \(contactsManager.displayName(for: contact))"))
        // a message newly marked quantum-safe, or a chat key that came in
        .onReceive(NotificationCenter.default.publisher(for: .quantumSafeLedgerChanged)) { _ in
            updateQuantumSafeState(normalizedMessages)
        }
        .onReceive(NotificationCenter.default.publisher(for: .quantumSafeChatKeyLearned)) { _ in
            updateQuantumSafeState(normalizedMessages)
        }
        .sheet(isPresented: $showQuantumSafeInfo) {
            NavigationStack { QuantumSafeChatsView(showsDone: true) }
        }
        .closesOnRoute { showQuantumSafeInfo = false }
    }

    private var composerPlusMenu: some View {
        // Same size as the group chat's + and the composer's other 44pt buttons.
        Image(systemName: "plus")
            .font(.title3)
            .foregroundColor(.accentColor)
            .frame(width: 44, height: 44)
            .background(glassBackground(cornerRadius: 14))
            .contentShape(Rectangle())
        .accessibilityElement()
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Text("More options"))
        // the app's panel, over the composer, as every other + (owner, 2026-12-02; a half sheet before)
        .panelMenuPress(plusPanel, placement: .above, onOpen: {
            isMessageFocused = false
            lookUpDollarBalances()
            lookUpKaspaTotal()
        }) { plusItems }
        .photosPicker(
            isPresented: $showPhotoPickerFromMenu,
            selection: $photoPickerItem,
            // Videos only go via Nextcloud - there is no on-chain path that fits one. GIF shows
            // only animated images, handed over as they are.
            matching: photoPickerFilter,
            preferredItemEncoding: gifPickerRequested ? .current : .automatic
        )
        .sheet(isPresented: $showNextcloudPicker) {
            NextcloudPickerView { url, file in
                stageNextcloudLink(url, file: file)
            }
        }
        .sheet(isPresented: $showGiftSheet) {
            if let wallet = walletManager.currentWallet {
                WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: wallet.balanceSompi, isGift: true)
            }
        }
        .onChange(of: photoPickerItem) { newItem in
            guard let newItem else { return }
            let picked = contact.address
            Task {
                defer { photoPickerItem = nil }
                if newItem.isMovie {
                    guard let movie = try? await newItem.loadTransferable(type: PickedMovieFile.self) else {
                        await MainActor.run {
                            nextcloudPhotoRequested = false
                            self.error = "Couldn't load that video. Please try another."
                        }
                        return
                    }
                    await MainActor.run {
                        guard contact.address == picked else {
                            try? FileManager.default.removeItem(at: movie.url)
                            return
                        }
                        stageNextcloudVideo(movie.url)
                    }
                    return
                }
                guard let data = try? await newItem.loadTransferable(type: Data.self) else {
                    await MainActor.run {
                        gifPickerRequested = false
                        self.error = "Couldn't load that photo. Please try another."
                    }
                    return
                }
                await MainActor.run {
                    defer { gifPickerRequested = false }
                    guard contact.address == picked else { return }
                    if gifPickerRequested, !GIFPrep.isAnimated(data) {
                        self.error = "That isn't an animated GIF. Please pick another."
                        return
                    }
                    // The route was chosen in the "+" panel before the picker opened.
                    if !attachImageData(data) { nextcloudPhotoRequested = false }
                }
            }
        }
    }

    /// Camera, Photo or Voice Message in the + panel: with Nextcloud connected, on chain or via
    /// Nextcloud is asked next in the same panel (owner, 2026-12-05; a half sheet before); without
    /// one, it goes straight on chain.
    private func mediaItem(_ kind: ComposerMediaKind, title: String, hint: String, icon: String) -> FloatingActionMenu.Item {
        guard nextcloudService.isConnected else {
            return .init(title: title, hint: hint, icon: icon) { startMedia(kind, viaNextcloud: false) }
        }
        return .init(title: title, hint: hint, icon: icon,
                     next: ComposerMediaRouteStep.choices(kind: kind, onChainVoiceSeconds: Int(maxRecordingDuration)) { viaNextcloud in
                         startMedia(kind, viaNextcloud: viaNextcloud)
                     })
    }

    private func startMedia(_ kind: ComposerMediaKind, viaNextcloud: Bool) {
        switch kind {
        case .camera:
            takePhoto(viaNextcloud: viaNextcloud)
        case .photo:
            nextcloudPhotoRequested = viaNextcloud
            gifPickerRequested = false
            showPhotoPickerFromMenu = true
        case .voice:
            if MediaAccess.microphone.isDenied {
                deniedMediaAccess = .microphone
                return
            }
            switchMode(.audio)
            startRecording(viaNextcloud: viaNextcloud)
        }
    }

    /// Send Dollars' next step in the + panel (owner, 2026-12-05; `DollarTokenChooser`'s half sheet
    /// before): which stablecoin, each with its balance. kUSDT only today.
    private var dollarItems: [FloatingActionMenu.Item] {
        let wallet = TokenWallet.shared
        return wallet.tokens.filter(\.isDollarStable).map { token -> FloatingActionMenu.Item in
            // the live balance; "Checking…" until the look-up the + started has answered (M10)
            let balance = wallet.balance(of: token).map { TokenAmount.amount($0, token: token) }
                ?? (dollarLookup.isRunning || wallet.isDiscovering || wallet.isRefreshing ? "Checking…" : "--")
            return .init(title: token.symbol, hint: balance, icon: "dollarsign", token: token, showsHint: true, key: "token:\(token.id)") {
                // Discover, as the half sheet did on opening (every address through 20 past the
                // last); the From step waits on it. One that ran in the last 5 minutes counts.
                Task { @MainActor in await TokenWallet.shared.discoverIfStale(of: token, maxAge: 300) }
                // under the composer, keyboard-sized (owner, 2026-12-08); a Message Requests chat has no composer, so its
                // own sheet
                if isRequest { dollarSendToken = token } else { openTokenPanel(token) }
            }
        }
    }

    /// The account's Kaspa for the + panel's Kaspa row: what `lookUpDollarBalances` read, "Checking…" while it reads,
    /// "--" when it couldn't.
    private var kaspaTotalText: String {
        if let total = dollarLookup.kaspaTotal { return KaspaUnit.groupedAmount(total) }
        return dollarLookup.isReadingKaspa ? AppLocalization.string("Checking…") : "--"
    }

    /// The account's Kaspa (the Chatting Address and every spending address, in one read), for the + panel.
    private func lookUpKaspaTotal() {
        guard !dollarLookup.isReadingKaspa, let wallet = walletManager.currentWallet else { return }
        // read at most every 30 s: each open read every address's coins (audit 2026-12-08 L17)
        if dollarLookup.kaspaTotal != nil, let at = dollarLookup.kaspaTotalAt, Date().timeIntervalSince(at) < 30 { return }
        let lookup = dollarLookup
        let panel = plusPanel
        let view = self
        let account = wallet.publicAddress
        lookup.isReadingKaspa = true
        Task { @MainActor in
            defer { lookup.isReadingKaspa = false }
            let addresses = [account] + WalletManager.shared.allSpendingAddresses()
            // a failed read leaves the last figure (or "--"), never 0
            // nor an empty answer only the REST API gave (audit 2026-12-08-6 L19)
            if let read = try? await NodePoolService.shared.getUtxosByAddressesSourced(addresses),
               !(read.fromRest && read.utxos.isEmpty),
               WalletManager.shared.currentWallet?.publicAddress == account {
                lookup.kaspaTotal = read.utxos.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
                lookup.kaspaTotalFor = account
                lookup.kaspaTotalAt = Date()
            }
            panel.refresh(view.plusItems)
        }
    }

    /// The + panel opened: Discover for each dollar token, as `DollarTokenChooser` did on opening (one that
    /// ran in the last 5 minutes counts), and the panel's Send Dollars rows are drawn again with what it
    /// found (M10: they copied the balance once, before anything had looked kUSDT up, and read "--").
    private func lookUpDollarBalances() {
        guard !KaChatBot.isBot(contact.address) else { return }
        let tokens = TokenWallet.shared.tokens.filter(\.isDollarStable)
        guard !tokens.isEmpty, !dollarLookup.isRunning else { return }
        dollarLookup.isRunning = true
        let lookup = dollarLookup
        let panel = plusPanel
        let view = self
        Task { @MainActor in
            for token in tokens { await TokenWallet.shared.discoverIfStale(of: token, maxAge: 300) }
            lookup.isRunning = false
            panel.refresh(view.plusItems)
        }
    }

    /// Play Chess' time controls, in the + panel itself (owner, 2026-12-03; a half sheet before).
    private var chessItems: [FloatingActionMenu.Item] {
        [
            .init(title: "3 | 2 Blitz", hint: "Three minutes each, plus two seconds a move.", icon: "timer", startsGroup: true, showsHint: true) {
                startChessGame(timeControl: ChessTimeControl(minutes: 3, incSeconds: 2))
            },
            .init(title: "2 | 1 Bullet", hint: "Two minutes each, plus one second a move.", icon: "timer", showsHint: true) {
                startChessGame(timeControl: ChessTimeControl(minutes: 2, incSeconds: 1))
            },
            .init(title: "1 | 1 Bullet", hint: "One minute each, plus one second a move.", icon: "timer", showsHint: true) {
                startChessGame(timeControl: ChessTimeControl(minutes: 1, incSeconds: 1))
            },
            // Omits the tc fields entirely, which is the exact legacy wire shape - casual games
            // with older contacts stay byte-compatible.
            .init(title: "Casual", hint: "No timer.", icon: "", isChess: true, showsHint: true) {
                startChessGame(timeControl: nil)
            },
        ]
    }

    /// The + panel's choices.
    private var plusItems: [FloatingActionMenu.Item] {
        // Pay first: the Kaspa logo left the input bubble, so this is the way into payment mode. "Send" asks next, in
        // the panel, Kaspa or a Kaspa Gift, as Wallet's Send does (owner, 2026-12-07). A bot only takes text and Kaspa.
        let sendKaspa = FloatingActionMenu.Item(title: "Send Kaspa", hint: "Send Kaspa to this contact.", icon: "k.circle",
                                                image: "KaspaLogo") { openPaymentSheet() }
        guard !KaChatBot.isBot(contact.address) else { return [sendKaspa] }
        // One Send, with the Kaspa and kUSDT logos: what to send is picked next (owner, 2026-12-08: Send Dollars folded in)
        let sendChoices: [FloatingActionMenu.Item] =
            // under it, the account's whole Kaspa (Chatting Address and every spending address), as kUSDT shows its
            // total (owner, 2026-12-08)
            [.init(title: "Kaspa", hint: kaspaTotalText, icon: "k.circle", startsGroup: true, image: "KaspaLogo",
                   showsHint: true, key: "kaspa") { openPaymentSheet() }]
            + dollarItems
            + [.init(title: "Kaspa Gift", hint: "A QR code or link anyone can open. Yours again if they don't.", icon: "gift.fill",
                     showsHint: true) { openGiftSheet() }]
        var items: [FloatingActionMenu.Item] = [
            .init(title: "Send", hint: "Send Kaspa, kUSDT or a Kaspa Gift.", icon: "k.circle", showsAssetLogos: true, next: sendChoices),
        ]
        // Camera, Photo and Voice Message each ask on chain or via Nextcloud when a server is
        // connected (that choice replaced the "Send Media via Nextcloud" setting), and go
        // straight on chain when none is.
        items.append(mediaItem(.camera, title: "Camera", hint: "Take a photo and send it.", icon: "camera"))
        items.append(mediaItem(.photo, title: "Photo", hint: "Pick an image from your library and send it.", icon: "photo"))
        // Always on chain: a GIF from your library, made to fit the quality you pick.
        items.append(.init(title: "GIF", hint: "Send an animated GIF from your library.", icon: "play.rectangle.on.rectangle") {
            nextcloudPhotoRequested = false
            gifPickerRequested = true
            showPhotoPickerFromMenu = true
        })
        items.append(mediaItem(.voice, title: "Voice Message", hint: "Record a voice message and send it.", icon: "mic"))
        if nextcloudService.isConnected {
            items.append(.init(title: "File", hint: "Send any file from your Nextcloud. It shows as a preview.", icon: "doc") {
                showNextcloudPicker = true
            })
        }
        items.append(.init(title: "Play Chess", hint: "Invite this contact to a game on chain.", icon: "", isChess: true,
                           next: chessItems, nextNote: "Timed games count down only while the board is open on your turn."))
        // Only where first contact still needs one: an indexer without inbox lookups.
        if canSendRequestToCommunicate && !inboxSupported {
            // Says what already happened once a request is out, matching the dedicated button above
            // the composer, so a second tap reads as a deliberate re-send.
            items.append(.init(title: hasUnansweredOutgoingHandshake ? "Handshake sent - send again" : "Send Handshake",
                               hint: "Asks to open an encrypted conversation.", icon: "hand.wave") {
                sendHandshake()
            })
        }
        return items
    }

    private var shouldShowDesktopEmojiButton: Bool {
        !isDeclined
            && inputMode == .message
            && pendingPhotoImage == nil
            && EmojiInputSupport.shouldShowDesktopEmojiButton
    }

    private var desktopEmojiButton: some View {
        Button {
            showDesktopEmojiPicker.toggle()
            isMessageFocused = true
        } label: {
            Image(systemName: "face.smiling")
                .font(.title3)
                .foregroundColor(.primary)
                .frame(width: 44, height: 44)
                .background(glassBackground(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Emoji picker"))
        .popover(isPresented: $showDesktopEmojiPicker, arrowEdge: .bottom) {
            DesktopEmojiPickerView { emoji in
                insertDesktopEmoji(emoji)
            }
        }
    }

    /// A handshake we sent that they have not answered - no handshake back, no genuine message
    /// back. Their answer (either kind) makes the option available again.
    private var hasUnansweredOutgoingHandshake: Bool {
        hasOutgoingHandshakeMessage && !hasIncomingHandshakeMessage && !hasGenuineIncomingMessage
    }

    /// Available in the "+" menu even once the handshake exchange has completed - unlike Android,
    /// which hides it at that point - because a fresh ping is a legitimate thing to send an
    /// established contact.
    ///
    /// What it will NOT do is send a second one while the first is still unanswered. A handshake
    /// costs 0.2 KAS, and the notice banner deliberately stays up until they reply, so the screen
    /// looks identical before and after a send: tapping again (reasonably, since nothing appeared
    /// to happen) simply spent another 0.2 KAS. The button now says the request is out instead.
    /// A handshake can always be sent again while it is unanswered.
    ///
    /// This used to be blocked once one was out. But a handshake is a transaction, and
    /// transactions get dropped, arrive at a wallet that was not listening, or land while the
    /// other person is reinstalling - and the only recovery the app offered was to wait
    /// indefinitely for a reply that was never coming. The button says "Handshake sent" so the
    /// state is still visible; it just is not a dead end any more.
    ///
    /// The only thing still held is a send already in flight, which is about not submitting the
    /// same transaction twice, not about rationing attempts.
    private var canSendRequestToCommunicate: Bool {
        // Never for a chat with yourself: a handshake is a request to open an encrypted
        // conversation WITH SOMEONE, and there is nobody on the other side of your own chatting
        // address to accept it. Reachable after importing the same wallet on a second device,
        // where your own address is among the contacts.
        !isRespondingHandshake && contact.address != walletManager.currentWallet?.publicAddress
    }

    private func sendButton(tapAction: @escaping () -> Void, isDisabled: Bool) -> some View {
        Button(action: tapAction) {
            sendButtonLabel
                .frame(width: 44, height: 44)
                .background(glassBackground(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1.0)
        .accessibilityLabel(sendButtonAccessibilityLabel)
    }

    /// What the send button does right now, for VoiceOver: the icon alone said nothing
    /// (audit 2026-11-24 #32). Same branches as `sendButtonArea` and `currentButtonIcon`.
    private var sendButtonAccessibilityLabel: Text {
        if inputMode == .audio {
            if isRecording { return Text("Stop Recording") }
            if recordedAudioPreviewURL != nil { return Text("Send Voice Message") }
            return Text("Record voice message")
        }
        return Text("Send")
    }

    private var sendButtonLabel: some View {
        Group {
            if isSendActionBusy {
                ProgressView()
                    .font(.title)
            } else {
                Image(systemName: currentButtonIcon)
                    .font(.title)
                    .foregroundColor(currentButtonEnabled ? .accentColor : .secondary)
            }
        }
    }

    private var currentButtonIcon: String {
        if inputMode == .audio {
            // While recording, this button's only job is "stop early" - in case the full
            // ~10s auto-cutoff is more than the user wants. Once there's a finished preview,
            // it's a real send action, so it should read as send, not still show a mic.
            if isRecording {
                return "stop.circle.fill"
            }
            if recordedAudioPreviewURL != nil {
                return "arrow.up.circle.fill"
            }
        }
        return inputMode.icon
    }

    private var currentButtonEnabled: Bool {
        return canSend
    }

    private var isSendActionBusy: Bool {
        if isRespondingHandshake {
            return true
        }
        if isSending && inputMode != .message {
            return true
        }
        // A pending photo or video: spinning while its Nextcloud upload runs and while it sends.
        if inputMode == .message && pendingPhotoImage != nil
            && (isCompressingPhoto || nextcloudStaged?.isUploading == true) {
            return true
        }
        return false
    }

    private var canSend: Bool {
        switch inputMode {
        case .message:
            // A pending photo isn't cleared from state until its send actually finishes (unlike
            // text, which clears `messageText` immediately), so without this the button stays
            // tappable for the whole compress+upload window and a second tap starts a fully
            // concurrent duplicate send of the same photo.
            if pendingPhotoImage != nil {
                return !isSending && !isCompressingPhoto && nextcloudStaged?.isUploading != true
            }
            return true
        case .audio:
            return !isSending
        }
    }

    private var canAcceptImageAttachment: Bool {
        !isDeclined
            // a payment waiting in the bubble: no photo over it, or Send would pay instead (audit 2026-12-08 H2)
            && !paymentStaged
            && stagedTokenHere == nil
            && inputMode == .message
            && pendingPhotoImage == nil
            && !isCompressingPhoto
            && !isSending
    }

    // MARK: - Handshake Actions

    private func sendHandshake() {
        // the person on screen now: the chat can be swapped for another while this runs
        let contact = contact
        Task { @MainActor in
            isRespondingHandshake = true
            defer { isRespondingHandshake = false }
            do {
                try await chatService.sendHandshake(to: contact, isResponse: false)
            } catch {
                self.error = displayErrorMessage(error)
            }
        }
    }

    private func sendMessage() {
        // the person on screen now: the chat can be swapped for another while this runs
        let contact = contact
        let text = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        // Editing: the composer's text replaces the message being edited - one edit
        // transaction, no new bubble.
        if let editing = chatService.editing(in: contact.address) {
            messageText = ""
            chatService.clearDraft(for: contact.address)
            Task {
                do {
                    try await chatService.sendEdit(to: contact, target: editing, text: text)
                } catch {
                    let errorMsg = error.localizedDescription
                    AppLog.log("[ChatDetailView] Edit failed: %@", errorMsg)
                    await MainActor.run {
                        self.error = displayErrorMessage(error)
                    }
                }
            }
            return
        }

        if text == "!!HANDSHAKE!!" {
            messageText = ""
            chatService.clearDraft(for: contact.address)
            sendHandshake()
            return
        }

        // a speed whose fee grew past the limit with the text: asked now, at Send (audit 2026-12-08-2 M3)
        // a speed with no current estimate (one being worked out, or none): Send waits for it, so the question is asked
        // about the real fee (audit 2026-12-08-4 L18)
        if feeOverrideSompi == nil, textFeeScale > 1.0001, isEstimatingFee || feeEstimateSompi == nil {
            sendAfterEstimate = true
            sendAfterEstimateText = text
            if !isEstimatingFee { scheduleFeeEstimate(for: messageText, force: true) }
            return
        }
        // one already said yes to isn't asked again, and "Use It" then sends (audit 2026-12-08-3 M1)
        if feeOverrideSompi == nil, textFeeScale > 1.0001, let base = feeEstimateSompi,
           FeeSpeed.scaled(base, textFeeScale) > MessageFeeLimit.warnSompi,
           textFeeScale > (acceptedTextScale ?? 0) + 0.0001 {
            pendingHighTextScale = textFeeScale
            pendingHighFeeSompi = FeeSpeed.scaled(base, textFeeScale)
            highFeeFromSend = true
            textFeeScale = 1
            return
        }
        acceptedTextScale = nil
        SendFlight.shared.expect()
        messageText = ""
        chatService.clearDraft(for: contact.address)
        let feeOverride = feeOverrideSompi
        let feeScale = textFeeScale
        feeEstimateSompi = nil
        feeOverrideSompi = nil
        textFeeScale = 1
        messageFeeTier = .normal
        isEstimatingFee = false
        let reply = chatService.takeReply(in: contact.address)

        let shown: ChatService.ShownMessage
        do {
            // in the chat with this very tap, drawn once with the emptied text field
            guard let message = try chatService.showMessage(to: contact, content: text, replyTo: reply) else { return rebuildMessageSnapshotIfNeeded(force: false) }
            shown = message
        } catch {
            self.error = displayErrorMessage(error)
            return
        }
        rebuildMessageSnapshotIfNeeded(force: false)
        Task {
            do {
                try await chatService.sendShownMessage(shown, feeOverride: feeOverride, feeScale: feeScale)
            } catch {
                let errorMsg = error.localizedDescription
                AppLog.log("[ChatDetailView] Send message failed: %@", errorMsg)
                await MainActor.run {
                    self.error = displayErrorMessage(error)
                }
            }
        }
    }

    /// Sends a just-created Nextcloud share link as a normal text message — the recipient's
    /// link-preview feature renders it as tappable media. Same send path and error handling as
    /// a typed message; the link is tiny, so no fee override machinery is needed.
    /// Stages a picked file's share link in the composer instead of auto-sending — the user
    /// reviews it in the input bubble and taps send themselves. The link-preview cache is
    /// seeded from the picker's own metadata so the bubble renders its media card instantly
    /// once sent.
    private func stageNextcloudLink(_ url: URL, file: NextcloudFile) {
        let kind: NextcloudMediaKind
        if file.isImage {
            kind = .image
        } else if file.isVideo {
            kind = .video
        } else {
            switch (file.name as NSString).pathExtension.lowercased() {
            case "mp3", "m4a", "aac", "wav", "flac", "ogg", "opus": kind = .audio
            case "pdf": kind = .pdf
            default: kind = .file
            }
        }
        if let size = file.size {
            Task { await seedNextcloudPreview(for: url, kind: kind, title: file.name, byteSize: Int(size)) }
        }
        switchMode(.message)
        messageText = messageText.isEmpty ? url.absoluteString : messageText + " " + url.absoluteString
        isMessageFocused = true
    }

    private var inputField: some View {
        Group {
            switch inputMode {
            case .message:
                if let pendingPhotoImage {
                    pendingPhotoRow(pendingPhotoImage)
                } else {
                    // Read so a programmatic change (`messageText = ...`) redraws this and
                    // the text view picks the new text up.
                    let _ = composerRevision
                    let _ = composerHeight
                    VStack(alignment: .leading, spacing: 8) {
                    // a payment waiting to go sits inside the bubble, over its memo (owner, 2026-12-08)
                    if paymentStaged {
                        stagedPaymentCard
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    if let stagedToken = stagedTokenHere {
                        stagedTokenCard(stagedToken)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    HStack(alignment: .bottom, spacing: 4) {
                        ComposerTextView(
                            text: composerTextBinding,
                            isFocused: $isMessageFocused,
                            onTextChange: { newValue in
                                // a staged payment's memo isn't a message: no message fee for it (audit 2026-12-08 L9)
                                if !paymentStaged { scheduleFeeEstimate(for: newValue) }
                                // a staged payment's memo is never a message draft (audit 2026-12-08 M9)
                                if inputMode == .message, !paymentStaged {
                                    chatService.setDraft(newValue, for: contact.address)
                                }
                            },
                            // A new line grows the composer: the one keystroke-driven redraw.
                            onHeightChange: { height in
                                if abs(height - composerHeight) > 0.5 { composerHeight = height }
                            },
                            onSubmit: { handleSend() },
                            insertionRequest: emojiInsertionRequest,
                            onInsertionHandled: { requestID in
                                if emojiInsertionRequest?.id == requestID {
                                    emojiInsertionRequest = nil
                                }
                            },
                            onPasteImageData: handlePastedImageData
                        )

                        // The Mac has its own picker button beside the field.
                        if !EmojiInputSupport.shouldShowDesktopEmojiButton {
                            ComposerEmojiButton {
                                emojiInsertionRequest = ComposerTextView.TextInsertionRequest(id: UUID(), text: $0)
                            }
                        }
                    }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, paymentStaged || stagedTokenHere != nil ? 10 : 8)
                    .padding(.bottom, 8)
                    .background(glassBackground(cornerRadius: 20))
                }
            case .audio:
                VStack(spacing: 8) {
                if let failure = nextcloudVoiceFailure, !isSending, !isRecording, !isEncodingAudio,
                   recordedAudioURL != nil {
                    nextcloudVoiceFailureNote(failure)
                }
                HStack {
                    if isRecording {
                        // A ring that fills toward the limit (2:50 on chain, 5:00 via Nextcloud).
                        ZStack {
                            Circle()
                                .stroke(Color.secondary.opacity(0.25), lineWidth: 3)
                            Circle()
                                .trim(from: 0, to: min(1, recordingDuration / max(1, effectiveMaxRecordingDuration)))
                                .stroke(Color.red, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .animation(.linear(duration: 1), value: recordingDuration)
                        }
                        .frame(width: 20, height: 20)
                        Text(verbatim: "\(AppLocalization.string("Recording...")) \(formatDuration(recordingDuration)) / \(formatDuration(effectiveMaxRecordingDuration))")
                            .monospacedDigit()
                        Spacer()
                        Button {
                            // Back to texting: switching modes throws the recording away.
                            switchMode(.message)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                                .accessibilityLabel(Text("Discard"))
                        }
                    } else if isEncodingAudio {
                        ProgressView()
                        Text("Encoding…")
                        Spacer()
                        Button {
                            // Back to texting: switching modes throws the recording away.
                            switchMode(.message)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                                .accessibilityLabel(Text("Discard"))
                        }
                    } else if recordedAudioPreviewURL != nil {
                        Button {
                            togglePreviewPlayback()
                        } label: {
                            Image(systemName: previewIsPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .foregroundColor(.accentColor)
                                .accessibilityLabel(previewIsPlaying ? Text("Pause") : Text("Play"))
                        }
                        VoicePreviewReadyLabel(player: previewIsPlaying ? previewPlayer : nil, idleLabel: previewLabel)
                        Spacer()
                        Button {
                            // Back to texting: switching modes throws the recording away.
                            switchMode(.message)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                                .accessibilityLabel(Text("Discard"))
                        }
                    } else {
                        Text("Tap send to record")
                            .foregroundColor(.secondary)
                        Spacer()
                        Button {
                            switchMode(.message)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                                .accessibilityLabel(Text("Discard"))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(glassBackground(cornerRadius: 20))
                }
            }
        }
    }

    /// How much of the note "Send the first … on chain" sends: the one part encoded for it.
    private var voiceOnChainFallbackLength: String {
        formatDuration(min(recordingDuration, voicePolicy.partSeconds))
    }

    /// A failed Nextcloud upload of a voice note: what went wrong, Retry Upload, and the on-chain
    /// choice with how much of the note it keeps (audit 2026-12-10-5 M10).
    private func nextcloudVoiceFailureNote(_ failure: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Nextcloud upload failed.")
                .font(.subheadline.weight(.semibold))
            Text(failure)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    Task { await sendAudioAsync() }
                } label: {
                    Text("Retry Upload")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                Button {
                    voiceOnChainChosen = true
                    Task { await sendAudioAsync() }
                } label: {
                    Text(String(format: AppLocalization.string("Send the first %@ on chain"), voiceOnChainFallbackLength))
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(glassBackground(cornerRadius: 16))
    }

    private func pendingPhotoRow(_ image: UIImage) -> some View {
        HStack(spacing: 10) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    if nextcloudStaged?.kind == .video {
                        Image(systemName: "play.fill")
                            .font(.caption)
                            .foregroundColor(.white)
                            .shadow(radius: 2)
                    } else if pendingPhotoIsGIF {
                        GIFBadge()
                    }
                }
                .accessibilityHidden(true)

            if isCompressingPhoto {
                ProgressView()
                Text("Sending…")
                    .foregroundColor(.secondary)
            } else if let staged = nextcloudStaged {
                switch staged.phase {
                case .uploading:
                    ProgressView()
                    Text("Uploading to Nextcloud…")
                        .foregroundColor(.secondary)
                case .ready:
                    Image(systemName: "checkmark.icloud")
                        .foregroundColor(.accentColor)
                    Text(staged.kind == .video ? "Video" : "Photo")
                        .foregroundColor(.primary)
                case .failed:
                    Image(systemName: "exclamationmark.icloud")
                        .foregroundColor(.orange)
                    Text("Upload failed. Sends on chain.")
                        .foregroundColor(.secondary)
                }
            } else {
                Text("Photo")
                    .foregroundColor(.primary)
            }

            Spacer()

            Button {
                cancelPendingPhoto()
            } label: {
                Image(systemName: "trash")
                    .foregroundColor(.red)
                    .accessibilityLabel(Text("Discard"))
            }
            .disabled(isCompressingPhoto)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(glassBackground(cornerRadius: 20))
    }

    private var feeBubble: some View {
        HStack(spacing: 6) {
            if isEstimatingFee {
                KaspaUnit.text("fee: -------- KAS")
            } else if let fee = inputMode == .audio ? scaledVoiceFeeSompi
                        : (feeIsAdjustable ? currentMessageFeeSompi : nil) ?? feeEstimateSompi ?? recordingFeeSompi {
                Text(localizedFeeText(fee))
                    .underline(feeIsAdjustable || voiceFeeIsAdjustable)
            } else {
                KaspaUnit.text("fee: -- KAS")
            }
        }
        .font(.caption2)
        .foregroundColor(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(glassBackground(cornerRadius: 14))
        .overlay {
            if isEstimatingFee {
                FeeShimmerOverlay()
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .allowsHitTesting(false)
            }
        }
        .allowsHitTesting(true)
        .onTapGesture {
            // a voice note ready to send: its speed, as a message's (owner, 2026-12-08)
            if voiceFeeIsAdjustable, !isEstimatingFee, scaledVoiceFeeSompi != nil {
                openMessageFeePanel()
                return
            }
            guard feeIsAdjustable, !isEstimatingFee, let currentFee = (feeIsAdjustable ? feeOverrideSompi : nil) ?? feeEstimateSompi ?? recordingFeeSompi else { return }
            feeEditorText = KaspaUnit.plain(currentFee)
            openMessageFeePanel()
        }
    }

    // MARK: A message's fee, in the panel (owner, 2026-12-08: as a payment's)

    private func openMessageFeePanel() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { UIAccessibility.post(notification: .screenChanged, argument: nil) }
        snapshotFeePanel()
        syncMessageFeeTier()
        isMessageFocused = false
        paymentStepForward = true
        paymentStep = .messageFee
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { showPaymentSheet = true }
    }

    /// The message's fee as the pill shows it (a voice note's, scaled by its speed).
    private var currentMessageFeeSompi: UInt64? {
        if photoFeeIsAdjustable { return scaledPhotoFeeSompi }
        if inputMode == .audio { return scaledVoiceFeeSompi }
        return feeOverrideSompi ?? feeEstimateSompi.map { FeeSpeed.scaled($0, textFeeScale) }
    }

    /// A voice note recorded and ready (not being recorded or encoded), with its fee known.
    private var voiceFeeIsAdjustable: Bool {
        inputMode == .audio && !isRecording && !isEncodingAudio && recordingFeeSompi != nil
    }

    /// A one-transaction voice note's (or its Nextcloud link's) own fee at a faster speed; nil at Normal.
    private var voiceFeeOverride: UInt64? {
        voiceFeeScale > 1.0001 ? scaledVoiceFeeSompi : nil
    }

    /// The whole voice note's fee at its speed.
    private var scaledVoiceFeeSompi: UInt64? {
        recordingFeeSompi.map { FeeSpeed.scaled($0, voiceFeeScale) }
    }

    /// A speed picked: Normal drops the message's own fee, Fast and Priority set the estimate times theirs (within the
    /// message fee's limits, `commitFeeOverride`).
    private func applyMessageFeeTier(_ tier: WithdrawFeeTier) {
        let scale = Double(tier.multiplier)
        if photoFeeIsAdjustable || inputMode == .audio {
            applyMediaScale(scale)
            return
        }
        // the message's own fee, never a typed one still held in the estimate (audit 2026-12-08-2 M1)
        let ownFee = messageBaseFeeSompi ?? (feeOverrideSompi == nil ? feeEstimateSompi : nil)
        // a text's speed is a scale, priced from the real text when it goes (M6); a typed fee goes
        if feeOverrideSompi != nil {
            feeOverrideSompi = nil
            scheduleFeeEstimate(for: messageText, force: true)
        }
        if let base = ownFee, FeeSpeed.scaled(base, scale) > MessageFeeLimit.warnSompi, scale > 1 {
            // asked first, as a typed fee is
            pendingHighFeeSompi = FeeSpeed.scaled(base, scale)
            pendingHighTextScale = scale
            return
        }
        textFeeScale = scale
    }

    @State private var pendingHighTextScale: Double?
    /// Send waits for the fee estimate a speed needs (audit 2026-12-08-4 L18).
    @State private var sendAfterEstimate = false
    /// The text Send was tapped with while it waited: anything else in the composer by then is never sent for it (audit
    /// 2026-12-08-5 M5).
    @State private var sendAfterEstimateText: String?

    /// The waiting Send goes, only with the text it was tapped with, in a free composer (M5).
    private func fireSendAfterEstimate() {
        let tapped = sendAfterEstimateText
        sendAfterEstimate = false
        sendAfterEstimateText = nil
        guard let tapped, messageText.trimmingCharacters(in: .whitespacesAndNewlines) == tapped,
              !paymentStaged, stagedTokenHere == nil, chatService.editing(in: contact.address) == nil else { return }
        sendMessage()
    }
    /// The text fee the person already said yes to: Send doesn't ask about it again (audit 2026-12-08-3 M1).
    @State private var acceptedTextScale: Double?
    /// The question came from Send: "Use It" sends.
    @State private var highFeeFromSend = false

    /// Nothing the speeds name is set (a fee typed, or Edit spread over a note's parts): none is lit (audit 2026-12-08-3 L6).
    private var messageFeeIsCustom: Bool {
        let scale: Double
        if photoFeeIsAdjustable { scale = photoFeeScale }
        else if inputMode == .audio { scale = voiceFeeScale }
        else { scale = feeOverrideSompi == nil ? textFeeScale : 0 }
        return !WithdrawFeeTier.allCases.contains { abs(Double($0.multiplier) - scale) < 0.001 }
    }

    /// A voice note's or photo's speed, capped at Priority's; above 1 KAS in all it asks first (M4).
    private func applyMediaScale(_ scale: Double) {
        let scale = FeeSpeed.clamp(scale)
        let base = photoFeeIsAdjustable ? photoBaseFeeSompi : recordingFeeSompi
        if let base, FeeSpeed.needsConfirm(baseSompi: base, scale: scale) {
            pendingHighScale = scale
            return
        }
        setMediaScale(scale)
    }

    private func setMediaScale(_ scale: Double) {
        if photoFeeIsAdjustable { photoFeeScale = scale } else { voiceFeeScale = scale }
    }

    /// The speed the panel shows, from what's set: a refused question or a typed fee never leaves the wrong one lit.
    private func syncMessageFeeTier() {
        let scale: Double
        if photoFeeIsAdjustable { scale = photoFeeScale }
        else if inputMode == .audio { scale = voiceFeeScale }
        else { scale = feeOverrideSompi == nil ? textFeeScale : 0 }
        let tier = WithdrawFeeTier.allCases.first { abs(Double($0.multiplier) - scale) < 0.001 }
        if let tier, tier != messageFeeTier { messageFeeTier = tier }
    }

    private func snapshotFeePanel() {
        feePanelSnapshot = (messageFeeTier, feeOverrideSompi, textFeeScale, voiceFeeScale, photoFeeScale)
    }

    /// Cancel: what was set before the panel opened (L3).
    private func cancelMessageFeePanel() {
        if let snap = feePanelSnapshot {
            feeOverrideSompi = snap.override
            textFeeScale = snap.text
            voiceFeeScale = snap.voice
            photoFeeScale = snap.photo
            messageFeeTier = snap.tier
            scheduleFeeEstimate(for: messageText, force: true)
        }
        feePanelSnapshot = nil
        closeStagedPanel()
    }

    private var messageFeeStep: some View {
        SendStepScreen(title: Text("Network Fee"), onCancel: cancelMessageFeePanel, continueTitle: "Done",
                       canContinue: true, compact: true, onContinue: closeStagedPanel) {
            ScrollView {
                SendFeeControls(
                    feeTier: Binding(get: { messageFeeTier }, set: { tier in
                        // a tap applies it; setting it from code (a refused question, Cancel) never does (audit 2026-12-08-2 M1, L3)
                        messageFeeTier = tier
                        applyMessageFeeTier(tier)
                    }),
                    isEditingFee: .constant(false),
                    customFeeText: .constant(""),
                    isEstimatingFee: photoFeeIsAdjustable ? photoBaseFeeSompi == nil : isEstimatingFee,
                    feeText: currentMessageFeeSompi.map { "\(KaspaUnit.plain($0)) \(KaspaUnit.symbol)" },
                    onStartEditing: {},
                    onCommit: {},
                    showsCoinControl: false,
                    onEditFee: {
                        guard let fee = currentMessageFeeSompi else { return }
                        feeEditorText = KaspaUnit.plain(fee)
                        goToPaymentStep(.messageFeeEdit)
                    },
                    isCustomFee: messageFeeIsCustom
                )
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }
        }

    }

    private var messageFeeEditStep: some View {
        SendFeeEditorScreen(draft: $feeEditorText,
                            minimumSompi: photoFeeIsAdjustable ? photoBaseFeeSompi
                                : (inputMode == .audio ? recordingFeeSompi : messageBaseFeeSompi),
                            onCancel: { goToPaymentStep(.messageFee) }, compact: true) { typed in
            if photoFeeIsAdjustable || inputMode == .audio {
                // the whole fee typed: every transaction pays its own share, never under the network's or past Priority (M4)
                if let base = photoFeeIsAdjustable ? photoBaseFeeSompi : recordingFeeSompi, base > 0 {
                    applyMediaScale(Double(typed) / Double(base))
                }
            } else {
                feeEditorText = KaspaUnit.plain(typed)
                commitFeeOverride()
            }
            syncMessageFeeTier()
            goToPaymentStep(.messageFee)
        }
    }


    // MARK: - Payment details sheet

    /// A tapped payment bubble: what moved (amount, direction, memo, when), and the transaction -
    /// View in Explorer and Copy Transaction ID. A payment still waiting to go on chain has no
    /// transaction yet, so it says so instead.
    private func paymentDetailSheet(for message: ChatMessage) -> some View {
        let parts = MessageBubbleView.paymentCardParts(for: message)
        let isOnChain = !message.txId.hasPrefix("pending_")
            && message.deliveryStatus != .pending
            && message.deliveryStatus != .failed
        let explorerURL = isOnChain ? settingsViewModel.settings.kaspaExplorer.txURL(for: message.txId) : nil
        return VStack(spacing: 12) {
            VStack(spacing: 6) {
                if let token = parts?.token {
                    TokenIcon(token: token, size: 40)
                } else {
                    Image("KaspaLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 40, height: 40)
                }
                Text(message.isOutgoing ? "Sent" : "Received")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.secondary)
                if let parts {
                    Text(verbatim: parts.amountWithUnit)
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    if let note = parts.note {
                        Text(note)
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                    }
                } else {
                    Text(message.content)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                }
                Text(verbatim: message.timestamp.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppLocalization.locale)))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.top, 24)
            .padding(.bottom, 4)

            // out, and not in a block yet (owner, 2026-12-17)
            if let slow = SlowSends.shared.peek(message.txId), slow.startedAt.timeIntervalSinceNow < -10 {
                ActionSheetRow(
                    title: "Raise the Fee",
                    subtitle: "This payment is still waiting. A higher fee sends it sooner.",
                    systemImage: "hourglass"
                ) {
                    paymentDetailMessage = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { SlowSends.open(slow.id) }
                }
            }
            if let explorerURL {
                ActionSheetRow(
                    title: "View in Explorer",
                    subtitle: "Opens this transaction in the block explorer.",
                    systemImage: "safari"
                ) {
                    paymentDetailMessage = nil
                    KaChatLinkRouter.openAnywhere(explorerURL)
                }
                ActionSheetRow(
                    title: "Copy Transaction ID",
                    subtitle: "Copies the transaction ID to your clipboard.",
                    systemImage: "doc.on.doc"
                ) {
                    UIPasteboard.general.string = message.txId
                    paymentDetailMessage = nil
                    showToast(AppLocalization.string("Transaction ID copied"), style: .success)
                }
            } else {
                Text("This payment isn't on chain yet.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Send KAS sheet

    /// Longest memo a payment carries. It rides encrypted in the payment payload and shows in
    /// the payment bubble, so it stays note-sized.
    private static let maxPaymentMemoLength = 140

    private var paymentAmountSompi: UInt64 {
        parseAmountSompi(amountText.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func openGiftSheet() {
        isMessageFocused = false
        // under the composer (owner, 2026-12-08); a Message Requests chat keeps the sheet
        if isRequest {
            showGiftSheet = true
            return
        }
        showPaymentSheet = false
        tokenPanel = nil
        // the gift's link goes in the message field, which a staged payment uses as its memo: the payment gives way, its
        // memo back as text (audit 2026-12-08-4 M6)
        if paymentStaged, !isSendingPayment { cancelStagedPayment() }
        guard !paymentStaged else { return }
        guard !giftGuard.isSending else { return giftStillSending() }
        giftGuard = GiftSendGuard()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { giftPanelShown = true }
    }

    /// "Use a High Fee?" said yes to for a typed payment fee.
    private func usePendingPaymentFee() {
        if let typed = pendingHighPaymentFee, let base = paymentFeeSompi {
            paymentCustomExtraFeeSompi = typed > base ? typed - base : 0
            goToPaymentStep(paymentStaged ? .feeOptions : .review)
        }
        pendingHighPaymentFee = nil
    }

    /// A choice that waits for the gift going out says so, never a tap that does nothing (audit 2026-12-08-6 L5).
    private func giftStillSending() {
        Haptics.error()
        showToast(AppLocalization.string("A gift is still going out. Try again in a moment."), style: .error)
    }

    /// The gift panel goes: its guard says so to a send still running, which then reports to the chat (H1, M4).
    private func closeGiftPanel() {
        giftGuard.cancelled = true
        giftPanelShown = false
    }

    /// The gift's link into the composer, or held until the composer is free of a payment, a kUSDT card or an edit (M3).
    private func placeGiftLink(_ url: String, chat: String) {
        guard contact.address == chat else {
            ChatGiftLinkHold.appendToDraft(url, chat: chat)
            // the chat on screen is another: said where the link went (audit 2026-12-08-6 L5)
            if giftHold.onScreen { showToast(AppLocalization.string("Your gift's link is waiting in the chat you made it in.")) }
            return
        }
        // held while this chat isn't in view (it goes in on appear, or into the draft if the screen is gone; audit
        // 2026-12-08-6 M1), or while a Send waits for its estimate with the text it was tapped with (L9)
        guard giftHold.onScreen, !sendAfterEstimate, !paymentStaged, stagedTokenHere == nil,
              chatService.editing(in: contact.address) == nil else {
            pendingGiftLink = (chat, url)
            return
        }
        let typed = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        messageText = typed.isEmpty ? url : typed + "\n" + url
        composerRevision &+= 1
        chatService.setDraft(messageText, for: contact.address)
        scheduleFeeEstimate(for: messageText)
    }

    /// A held gift link, once the composer is free.
    private func placePendingGiftLink() {
        guard let pending = pendingGiftLink, pending.chat == contact.address, giftHold.onScreen, !sendAfterEstimate,
              !paymentStaged, stagedTokenHere == nil,
              chatService.editing(in: contact.address) == nil else { return }
        pendingGiftLink = nil
        placeGiftLink(pending.url, chat: pending.chat)
    }

    private func openTokenPanel(_ token: WalletToken) {
        // never over a gift still going out: its panel stays until it's done (M3)
        guard !isSendingToken else { return }
        guard !giftGuard.isSending else { return giftStillSending() }
        isMessageFocused = false
        showPaymentSheet = false
        closeGiftPanel()
        tokenPanelID = UUID()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { tokenPanel = token }
    }

    /// Send kUSDT's steps under the composer. Review hands the built transfer to the composer as a card.
    private func tokenSendPanel(_ token: WalletToken) -> some View {
        TokenSendView(token: token, chatStage: contact.address, name: contactsManager.displayName(for: contact),
                      // only this panel's: a build from one cancelled before stages nothing and closes nothing (audit
                      // 2026-12-08-5 L3)
                      onStage: { [panel = tokenPanelID] prepared in
                          guard panel == tokenPanelID else { return }
                          stageToken(token, prepared)
                      },
                      onClose: { [panel = tokenPanelID] in
                          guard panel == tokenPanelID else { return }
                          withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { tokenPanel = nil }
                      })
            .id("\(contact.address)|\(token.id)")
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            // a little over the keyboard's height, as the gift's (owner, 2026-12-08)
            .frame(height: KeyboardHeightMemory.panelHeight + 48)
            .clipped()
            .background(Color(.systemBackground).ignoresSafeArea(edges: .bottom))
            .overlay(alignment: .top) { Divider() }
    }

    /// Kaspa Gift's steps under the composer. Once it's made, its link goes into the message field to be sent here.
    @ViewBuilder
    private var giftPanel: some View {
        if let wallet = walletManager.currentWallet {
            let chat = contact.address
            WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: wallet.balanceSompi, isGift: true,
                              inlineChat: true,
                              onGiftLink: { link in
                                  // the chat on screen is another now: the link waits as the gift's chat's draft (audit
                                  // 2026-12-08-4 H2); held while the composer holds something else (2026-12-08-5 M3)
                                  guard let url = link.url?.absoluteString else { return }
                                  placeGiftLink(url, chat: chat)
                              },
                              onClose: { withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { closeGiftPanel() } },
                              giftGuard: giftGuard,
                              onGiftNotice: { showToast($0, style: .error) })
                .id(contact.address)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                // a row taller than Send Kaspa's: From and Expires sit over the keypad (owner, 2026-12-08)
                .frame(height: KeyboardHeightMemory.panelHeight + 48)
                .clipped()
                .background(Color(.systemBackground).ignoresSafeArea(edges: .bottom))
                .overlay(alignment: .top) { Divider() }
        }
    }

    /// kUSDT built on its Review: a card in the message bubble; a staged Kaspa payment gives way to it.
    private func stageToken(_ token: WalletToken, _ prepared: KusdtTransfer.Prepared) {
        // only for the chat on screen, from a panel still open: a build that finished after Cancel or a swap is dropped
        // (audit 2026-12-08-4 M8)
        guard tokenPanel != nil, !isSendingToken, prepared.recipient.lowercased() == contact.address.lowercased() else { return }
        // never over this chat's card whose answer was lost: Send resends that one first (audit 2026-12-08-6 L2)
        if stagedTokenHere?.outcomeUnknown == true {
            showToast(AppLocalization.string("Not confirmed: the network didn't answer. It may still go through. Tap Send again to resend the same transaction, so it can't be paid twice."), style: .error)
            return
        }
        if paymentStaged { cancelStagedPayment() }
        stagedTokens[contact.address.lowercased()] = StagedTokenSend(chat: contact.address.lowercased(), token: token, prepared: prepared)
    }

    /// The Send arrow with kUSDT staged: the transfer goes (built again if it waited past two minutes, never paying more),
    /// the chat gets its bubble and notice, and anything typed goes after it as a message.
    private func sendStagedToken() {
        guard var staged = stagedTokenHere, !isSendingToken,
              // the chat it was built in, paying that person (H3)
              staged.chat == contact.address.lowercased(), staged.prepared.recipient.lowercased() == staged.chat else { return }
        let recipient = contact
        let chatKey = staged.chat
        let owner = walletManager.currentWallet?.publicAddress
        isSendingToken = true
        isMessageFocused = false
        Task { @MainActor in
            defer { isSendingToken = false }
            if !staged.outcomeUnknown, staged.needsRebuild || Date().timeIntervalSince(staged.prepared.preparedAt) > 120 {
                let built = staged.prepared
                do {
                    var rebuilt = try await KusdtTransfer.prepare(holding: built.holding, coins: TokenWallet.shared.coins(of: built.holding),
                                                                  recipient: built.recipient, amount: built.amount)
                    rebuilt.recipientLabel = built.recipientLabel
                    guard walletManager.currentWallet?.publicAddress == owner else { return }
                    // only what the card showed: a costlier rebuild waits for a look (Kaspa sends refuse this too)
                    if rebuilt.fee > built.fee || rebuilt.kasToRecipient != built.kasToRecipient || rebuilt.feeFromTokenKas != built.feeFromTokenKas {
                        if stagedTokens[chatKey]?.prepared.txid == built.txid {
                            stagedTokens[chatKey]?.prepared = rebuilt
                            stagedTokens[chatKey]?.needsRebuild = false
                        }
                        showToast(AppLocalization.string("This send changed while it waited. Nothing was sent: check it and tap Send again."), style: .error)
                        return
                    }
                    staged.prepared = rebuilt
                    staged.needsRebuild = false
                    if stagedTokens[chatKey]?.prepared.txid == built.txid { stagedTokens[chatKey] = staged }
                } catch {
                    showToast(UserFacingError.message(for: error), style: .error)
                    return
                }
            }
            let prepared = staged.prepared
            do {
                let txid = try await KusdtTransfer.send(prepared)
                // the recipient's coin is output 0; recorded under the account that sent it (R5)
                chatService.recordTokenPayment(to: recipient, token: staged.token, txId: txid, index: 0, amount: prepared.amount, owner: owner)
                Haptics.success()
                if stagedTokens[chatKey]?.prepared.txid == prepared.txid { stagedTokens[chatKey] = nil }
                // anything typed beside it goes now, as a message, in this chat only
                // never a staged payment's memo (audit 2026-12-08-5 M5)
                if contact.address == recipient.address, !paymentStaged, chatService.editing(in: contact.address) == nil,
                   !messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    sendMessage()
                }
            } catch is SendOutcomeUnknownError {
                // It may have landed: Send goes again with this same transaction, and the chat gets its bubble if it did
                if stagedTokens[chatKey]?.prepared.txid == prepared.txid { stagedTokens[chatKey]?.outcomeUnknown = true }
                let token = staged.token, txid = prepared.txid, amount = prepared.amount
                Task { @MainActor in
                    for _ in 0..<18 {
                        // on the foreground beat, not a timer of its own (audit 2026-12-08-5 L39)
                        await ForegroundBeat.sleepUntilNextBeat(offset: 1.7)
                        guard owner != nil, WalletManager.shared.currentWallet?.publicAddress == owner else { return }
                        if let tx = await ChatService.shared.fetchFullTransaction(txId: txid, resolvePrevious: false), tx.isAccepted == true {
                            guard WalletManager.shared.currentWallet?.publicAddress == owner else { return }
                            ChatService.shared.recordTokenPayment(to: recipient, token: token, txId: txid, index: 0, amount: amount, owner: owner)
                            if stagedTokens[chatKey]?.prepared.txid == txid { stagedTokens[chatKey] = nil }
                            return
                        }
                    }
                }
                showToast(AppLocalization.string("Not confirmed: the network didn't answer. It may still go through. Tap Send again to resend the same transaction, so it can't be paid twice."), style: .error)
            } catch {
                Haptics.error()
                // a coin it spends went to another send meanwhile: built again on the next Send, never paying more (L2)
                if ChatService.shared.shouldRetrySendError(error), stagedTokens[chatKey]?.prepared.txid == prepared.txid {
                    stagedTokens[chatKey]?.needsRebuild = true
                }
                showToast(UserFacingError.message(for: error), style: .error)
            }
        }
    }

    /// The kUSDT waiting in the composer: its amount, where it leaves from and the KAS that goes with it, and an X.
    private func stagedTokenCard(_ staged: StagedTokenSend) -> some View {
        HStack(spacing: 12) {
            TokenIcon(token: staged.token, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: TokenAmount.amount(staged.prepared.amount, token: staged.token))
                    .font(.headline.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                HStack(spacing: 4) {
                    Text("From")
                    Text(verbatim: staged.prepared.holding.label)
                    Text(verbatim: "·")
                    Text("Goes With It")
                    Text(verbatim: KaspaUnit.amount(staged.prepared.kasToRecipient))
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            }
            // read as one, with who it goes to (L5)
            .accessibilityElement(children: .combine)
            .accessibilityHint(Text(verbatim: contactsManager.displayName(for: contact)))
            Spacer(minLength: 8)
            if isSendingToken {
                ProgressView().controlSize(.small)
            } else if !staged.outcomeUnknown {
                // no X on one whose answer was lost: it may have gone (audit 2026-12-08-6 L2)
                Button {
                    Haptics.impact(.light)
                    stagedTokens[staged.chat] = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Cancel"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(KPalette.subtleFill))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.accentColor.opacity(0.4), lineWidth: 1))
        // its text one element, its X its own: a double-tap never cancels it (audit 2026-12-08-4 L5)
        .accessibilityElement(children: .contain)
    }

    /// The staged kUSDT's network fee, beside the field (it's the transfer's own, worked out when it was built).
    private func stagedTokenFeePill(_ staged: StagedTokenSend) -> some View {
        Text(localizedFeeText(staged.prepared.fee))
            .font(.caption)
            .foregroundColor(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(glassBackground(cornerRadius: 12).opacity(0.7))
    }

    /// kUSDT waits in the composer and the composer shows text (not a photo or a recording).
    private var stagedTokenShown: Bool {
        // only in the chat it was built in (H3)
        stagedTokenHere != nil && inputMode == .message && pendingPhotoImage == nil
    }

    /// The staged kUSDT, if it's this chat's.
    private var stagedTokenHere: StagedTokenSend? {
        stagedTokens[contact.address.lowercased()]
    }

    private func openPaymentSheet() {
        // a payment still going out: the next waits for it, never wiping it as if sent (audit 2026-12-08-2 M8)
        guard !isSendingPayment else { return }
        // never over a gift still going out: its panel stays until it's done, and its link never becomes this payment's
        // memo (audit 2026-12-08-5 M3)
        guard !giftGuard.isSending else { return giftStillSending() }
        // one panel at a time under the composer
        tokenPanel = nil
        closeGiftPanel()
        paymentInFullSheet = isRequest
        acceptAfterFullSheet = nil
        paymentStaged = false
        // a Max still being worked out for the last payment never writes into this one (audit 2026-12-08 L9)
        paymentMaxRequest = UUID()
        stagedMemoTask?.cancel()
        giftingRequestId = nil
        isMessageFocused = false
        amountText = ""
        fiatAmountState.reset()
        paymentNote = ""
        paymentError = nil
        paymentFrom = .chatting
        paymentFeeTier = .normal
        paymentCustomExtraFeeSompi = nil
        isEditingPaymentFee = false
        paymentManualUtxos = nil
        paymentFeeSompi = nil
        paymentNoticeFeeSompi = nil
        paymentFeeError = nil
        paymentCappedMaxText = nil
        isEstimatingPaymentFee = false
        sentPayment = nil
        paymentStep = .from
        paymentStepForward = true
        paymentChoosingFrom = false
        paymentUsedMax = false
        isEstimatingPaymentMax = false
        showPaymentSheet = true
    }

    private func submitPayment() {
        let amountSompi = paymentAmountSompi
        guard amountSompi > 0, !isSendingPayment else { return }
        paymentError = nil
        // The memo field can still hold the keyboard: drop it for the send.
        dismissSystemKeyboard()
        // An amount under the network dust limit (0.10000001 KAS) is not asked about again: the
        // form already says in orange that it may fail, and the swipe is deliberate. A dialog
        // here would stop the send the swipe screen is already showing.
        executePayment(amountSompi: amountSompi)
    }

    /// The Send KAS sheet's steps, as in Send Kaspa: where it leaves from, how much (on the app's
    /// own keypad), then a review where the memo, the fee speed and coin control can change before
    /// swiping up to send, and the fee editor behind the review's Edit. The recipient is this
    /// chat, so there is no To step: From comes first.
    private enum PaymentStep: Int { case from, amount, review, fee, feeOptions, coins, messageFee, messageFeeEdit }

    private func goToPaymentStep(_ next: PaymentStep) {
        dismissSystemKeyboard()
        paymentStepForward = next.rawValue > paymentStep.rawValue
        // The leaving step re-renders with the new direction before it animates out.
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { paymentStep = next }
        }
    }

    private var paymentStepTransition: AnyTransition {
        .asymmetric(insertion: .move(edge: paymentStepForward ? .trailing : .leading),
                    removal: .move(edge: paymentStepForward ? .leading : .trailing))
    }

    /// The amount is more than the From address holds.
    private var paymentExceedsBalance: Bool {
        guard let balance = paymentFromBalanceSompi, paymentAmountSompi > 0 else { return false }
        return paymentAmountSompi > balance
    }

    /// "Send KAS": the swipe-up send screen Send Kaspa uses (from KaChat Wallet), in steps - swipe
    /// the review's bar up about a third of the way to send, so a payment can't go out on a stray touch. The
    /// screen then runs the BlockDAG while it goes out and shows Sent, or Failed with Try Again.
    private var paymentSheet: some View {
        ZStack {
            switch paymentStep {
            case .from:
                paymentFromStep.transition(paymentStepTransition)
            case .amount:
                paymentAmountStep.transition(paymentStepTransition)
            case .review:
                paymentReviewStep.transition(paymentStepTransition)
            case .fee:
                paymentFeeStep.transition(paymentStepTransition)
            case .feeOptions:
                paymentFeeOptionsStep.transition(paymentStepTransition)
            case .coins:
                paymentCoinsStep.transition(paymentStepTransition)
            case .messageFee:
                messageFeeStep.transition(paymentStepTransition)
            case .messageFeeEdit:
                messageFeeEditStep.transition(paymentStepTransition)
            }
        }
    }

    /// The payment's watchers, on an empty view behind the composer: they run whether its steps show or it waits in the
    /// composer as a card.
    private var paymentObservers: some View {
        Color.clear
            .frame(width: 0, height: 0)
        // the From address's balance: the amount's Available and its check
            // only while a payment is in progress: every chat open read the coins (audit 2026-12-08 L11)
            .task(id: "\(paymentFrom.address ?? "")|\(paymentFlowActive)|\(paymentFromBalanceRetry)") {
                guard paymentFlowActive else { return }
                paymentFromBalanceSompi = nil
                paymentFromBalanceFailed = false
                guard let address = paymentFrom.address else { return }
                // A failed read says nothing about the balance: left unknown, not shown as 0; nor does an empty answer from the
                // REST API alone (audit 2026-12-08-5 L37)
                let read = try? await NodePoolService.shared.getUtxosByAddressesSourced([address])
                guard !Task.isCancelled else { return }
                guard let read, !(read.fromRest && read.utxos.isEmpty) else {
                    paymentFromBalanceFailed = true
                    return
                }
                paymentFromBalanceSompi = read.utxos.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            }
            .onChange(of: paymentFeeTier) { _ in
                paymentCustomExtraFeeSompi = nil
                isEditingPaymentFee = false
                // a bigger extra can take another coin or leave no change worth keeping
                schedulePaymentFee(for: amountText)
                if paymentUsedMax { setPaymentMax() }
            }
            .onChange(of: paymentCustomExtraFeeSompi) { _ in
                schedulePaymentFee(for: amountText)
                if paymentUsedMax { setPaymentMax() }
            }
            .onChange(of: paymentFrom) { _ in
                if paymentUsedMax { setPaymentMax() }
            }
            .onChange(of: paymentNote) { _ in
                // the memo rides in the payment, so it changes what Max leaves for the fee
                if paymentUsedMax { setPaymentMax() }
            }
            .onChange(of: paymentManualUtxos?.map { "\($0.outpoint.transactionId):\($0.outpoint.index)" } ?? []) { _ in
                schedulePaymentFee(for: amountText)
                if paymentUsedMax { setPaymentMax() }
            }
            // a held gift link once the composer is free (audit 2026-12-08-5 M3)
            .onChange(of: paymentStaged) { staged in if !staged { DispatchQueue.main.async { placePendingGiftLink() } } }
            .onChange(of: stagedTokenHere == nil) { gone in if gone { DispatchQueue.main.async { placePendingGiftLink() } } }
            .onChange(of: messageText.isEmpty) { empty in if empty { DispatchQueue.main.async { placePendingGiftLink() } } }
            // an edit ended (cancelled with the field already empty too), or a waiting Send went (audit 2026-12-08-6 L3, L9)
            .onChange(of: chatService.editing(in: contact.address) == nil) { free in if free { DispatchQueue.main.async { placePendingGiftLink() } } }
            .onChange(of: sendAfterEstimate) { waiting in if !waiting { DispatchQueue.main.async { placePendingGiftLink() } } }
            // the quality question gone without a pick: a later pick from the pill doesn't send at once (audit 2026-12-08 L3)
            .onChange(of: showPhotoQualitySheet) { shown in
                if !shown { DispatchQueue.main.async { sendAfterQuality = false } }
            }
            // the message's own estimate (no fee of its own): what Fast and Priority multiply
            .onChange(of: feeEstimateSompi) { estimate in
                if feeOverrideSompi == nil, let estimate { messageBaseFeeSompi = estimate }
                // Send waited for this estimate (L18)
                if sendAfterEstimate, estimate != nil, !isEstimatingFee {
                    DispatchQueue.main.async { fireSendAfterEstimate() }
                }
            }
            .onChange(of: isEstimatingFee) { estimating in
                if !estimating, sendAfterEstimate, feeEstimateSompi != nil {
                    DispatchQueue.main.async { fireSendAfterEstimate() }
                } else if !estimating, sendAfterEstimate {
                    // no estimate came: said so, never a tap that does nothing (audit 2026-12-08-5 M5); quietly when the
                    // text changed meanwhile (2026-12-08-6 L13)
                    let changed = messageText.trimmingCharacters(in: .whitespacesAndNewlines) != sendAfterEstimateText
                    sendAfterEstimate = false
                    sendAfterEstimateText = nil
                    if changed { return }
                    showToast(AppLocalization.string("Couldn't reach the network. Try again in a moment."), style: .error)
                }
            }
            // the voice note sent or thrown away: the next one starts at Normal
            .onChange(of: recordingFeeSompi == nil) { gone in
                if gone { voiceFeeScale = 1 }
            }
            .onChange(of: inputMode) { _ in
                messageFeeTier = .normal
                voiceFeeScale = 1
                textFeeScale = 1
                // a Send waiting for its speed's estimate was for the text mode (audit 2026-12-08-6 L13)
                sendAfterEstimate = false
                sendAfterEstimateText = nil
            }
            // from the chat; the full sheet presents its own (audit 2026-12-08-2 L7)
            .sheet(isPresented: Binding(get: { showPaymentCoinControl && !paymentInFullSheet },
                                        set: { if !$0 { showPaymentCoinControl = false } })) {
                if let from = try? chatService.paymentFundingSourceAddress(spendingIndex: paymentFrom.spendingIndex) {
                    CoinControlView(fromAddress: from, initialSelection: paymentManualUtxos) { selection in
                        paymentManualUtxos = selection
                    }
                }
            }
    }

    // MARK: Staged in the composer (owner, 2026-12-08)

    /// Review: the panel goes and the payment waits in the composer, its fee worked out with what's typed as its memo.
    private func stagePayment() {
        guard !isSendingPayment else { return }
        // one card at a time: a staged kUSDT gives way
        // one card at a time here: this chat's staged kUSDT gives way, never one waiting to be resent (its answer was lost)
        // or another chat's (audit 2026-12-08-5 L1)
        if !isSendingToken, let here = stagedTokenHere, !here.outcomeUnknown { stagedTokens[here.chat] = nil }
        // never beside one whose answer was lost: Send would resend that one, not this payment (audit 2026-12-08-6 L2)
        guard stagedTokenHere == nil else {
            showToast(AppLocalization.string("Not confirmed: the network didn't answer. It may still go through. Tap Send again to resend the same transaction, so it can't be paid twice."), style: .error)
            return
        }
        paymentStaged = true
        paymentNote = String(messageText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxPaymentMemoLength))
        paymentError = nil
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { showPaymentSheet = false }
        schedulePaymentFee(for: amountText)
    }

    /// The card's X: nothing is sent, the text stays.
    private func cancelStagedPayment() {
        paymentStaged = false
        // what's typed is a message again: saved and priced as one; no Max still being worked out writes back (L10)
        paymentMaxRequest = UUID()
        paymentUsedMax = false
        stagedMemoTask?.cancel()
        chatService.setDraft(messageText, for: contact.address)
        scheduleFeeEstimate(for: messageText, force: true)
        paymentFeeTask?.cancel()
        isEstimatingPaymentFee = false
        amountText = ""
        fiatAmountState.reset()
        paymentNote = ""
        paymentManualUtxos = nil
        paymentError = nil
    }

    /// What's typed is the memo: the fee is worked out again with it (it rides in the payment), once typing pauses; the
    /// watchers on `paymentNote` re-price it and Max (audit 2026-12-08 L9: three paths ran on every key).
    private func stagedMemoChanged(_ text: String, now: Bool = false) {
        let memo = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxPaymentMemoLength))
        let wasWaiting = stagedMemoTask != nil
        stagedMemoTask?.cancel()
        stagedMemoTask = nil
        guard memo != paymentNote else {
            // typed back to what's priced: the wait the last key started ends
            if wasWaiting { schedulePaymentFee(for: amountText) }
            return
        }
        if now {
            paymentNote = memo
            return
        }
        // Send waits for it: the pill shows the fee of the memo that goes
        isEstimatingPaymentFee = true
        stagedMemoTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, paymentStaged else { return }
            stagedMemoTask = nil
            paymentNote = memo
        }
    }

    /// The fee pill tapped: its speeds and Edit, in the panel.
    private func openStagedFeeOptions() {
        guard paymentStaged, !isSendingPayment else { return }
        isMessageFocused = false
        paymentStepForward = true
        paymentStep = .feeOptions
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { showPaymentSheet = true }
    }

    /// The card tapped: UTXO Selection, in the panel.
    private func openStagedCoins() {
        guard paymentStaged, !isSendingPayment, (paymentFrom.spendingIndex ?? -1) < WalletManager.quantumIndexBase else { return }
        isMessageFocused = false
        paymentStepForward = true
        paymentStep = .coins
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { showPaymentSheet = true }
    }

    private func closeStagedPanel() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { showPaymentSheet = false }
    }

    /// Send: the payment with the text as its memo, the fee the pill shows.
    private func sendStagedPayment() {
        guard paymentStaged, !isSendingPayment else { return }
        let typed = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typed.count <= Self.maxPaymentMemoLength else {
            showToast(String(format: AppLocalization.string("A payment's memo can be at most %lld characters."),
                             locale: AppLocalization.locale, Int64(Self.maxPaymentMemoLength)), style: .error)
            return
        }
        if typed != paymentNote { stagedMemoChanged(typed, now: true); return }
        guard paymentAmountSompi > 0, !isEstimatingPaymentFee, !isEstimatingPaymentMax, paymentFeeError == nil,
              paymentTotalFeeSompi != nil else {
            // a failed estimate is worked out again, else this card could never be sent (audit 2026-12-10-4 M10)
            if let paymentFeeError {
                showToast(paymentFeeError, style: .error)
                if !isEstimatingPaymentFee { schedulePaymentFee(for: amountText) }
            }
            return
        }
        isMessageFocused = false
        executePayment(amountSompi: paymentAmountSompi)
    }

    /// The payment waiting in the composer: its amount, where it leaves from, and an X. A tap opens UTXO Selection.
    private var stagedPaymentCard: some View {
        VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 12) {
            Image("KaspaLogo").resizable().scaledToFit().frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(KaspaUnit.plain(paymentAmountSompi)) \(KaspaUnit.symbol)")
                    .font(.headline.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                HStack(spacing: 4) {
                    Text("From")
                    Text(verbatim: paymentSourceTitle)
                    if paymentManualUtxos != nil {
                        Text(verbatim: "·")
                        Text("UTXO Selection")
                    }
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 8)
            if isSendingPayment {
                ProgressView().controlSize(.small)
            } else {
                Button(action: cancelStagedPayment) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Cancel"))
            }
        }
            stagedPaymentWarnings
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(KPalette.subtleFill))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.accentColor.opacity(0.4), lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture(perform: openStagedCoins)
        // a button for VoiceOver where the tap does something: never for a quantum source (audit 2026-12-08-2 L12)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits((paymentFrom.spendingIndex ?? -1) < WalletManager.quantumIndexBase ? .isButton : [])
        .accessibilityHint((paymentFrom.spendingIndex ?? -1) < WalletManager.quantumIndexBase ? Text("UTXO Selection") : Text(""))
    }

    /// What the Review said before sending, under the staged card (audit 2026-12-08 M8): the notice the Chatting Address
    /// pays, or that it can't; coins a quantum source leaves behind; Max capped at what one transaction carries; dust.
    @ViewBuilder
    private var stagedPaymentWarnings: some View {
        if paymentFrom != .chatting, !walletManager.hasConfirmedZeroChattingBalance, let noticeFee = paymentNoticeFeeSompi {
            Text(verbatim: KaspaUnit.label(String(format: AppLocalization.string("Your chatting address also pays %@ KAS to tell %@ about this payment."),
                                                  KaspaUnit.plain(noticeFee), contactsManager.displayName(for: contact))))
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if paymentFrom != .chatting, walletManager.hasConfirmedZeroChattingBalance {
            Text(String(format: AppLocalization.string("Your chatting address has no KAS to tell %@ about this payment, so they see it as a payment from an unknown address, without the memo. K tells them once your chatting address has some KAS."),
                        contactsManager.displayName(for: contact)))
                .font(.caption)
                .foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if paymentCoinsLeftBehind > 0 {
            Text(String(format: AppLocalization.string("This address holds more coins than one transaction can spend: %lld stay behind the key this send puts on chain. Send them on in another transaction right after."),
                        locale: AppLocalization.locale, Int64(paymentCoinsLeftBehind)))
                .font(.caption)
                .foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let paymentCappedMaxText, paymentCappedMaxText == amountText {
            Text(String(format: AppLocalization.string("Max is what one transaction can carry: its largest %d coins. Compound UTXOs combines the rest."),
                        locale: AppLocalization.locale, KasiaTransactionBuilder.maxInputsPerTransaction))
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if paymentAmountSompi > 0 && paymentAmountSompi < 10_000_001 {
            KaspaUnit.text("Sending less than 0.1 KAS may fail due to the network dust protection limit.")
                .font(.caption)
                .foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The staged payment's fee, as the message fee pill: tap for its speeds.
    private var stagedPaymentFeePill: some View {
        HStack(spacing: 6) {
            if isEstimatingPaymentFee || isEstimatingPaymentMax {
                KaspaUnit.text("fee: -------- KAS")
            } else if let fee = paymentTotalFeeSompi {
                Text(localizedFeeText(fee)).underline()
            } else {
                KaspaUnit.text("fee: -- KAS")
            }
        }
        .font(.caption2)
        .foregroundColor(paymentFeeError == nil ? .secondary : .red)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(glassBackground(cornerRadius: 14))
        .overlay {
            if isEstimatingPaymentFee || isEstimatingPaymentMax {
                FeeShimmerOverlay()
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .allowsHitTesting(false)
            }
        }
        .onTapGesture(perform: openStagedFeeOptions)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(Text("Network Fee"))
    }

    /// A speed tapped drops a typed fee, the lit one too: with a fee of one's own none is lit (audit 2026-12-08-4 L19).
    private var paymentTierBinding: Binding<WithdrawFeeTier> {
        Binding(get: { paymentFeeTier }, set: { tier in
            paymentCustomExtraFeeSompi = nil
            isEditingPaymentFee = false
            paymentFeeTier = tier
        })
    }

    /// The staged payment's speeds and Edit, in the panel (the pill tapped).
    private var paymentFeeOptionsStep: some View {
        SendStepScreen(title: Text("Network Fee"), onCancel: closeStagedPanel, continueTitle: "Done",
                       canContinue: true, compact: true, onContinue: closeStagedPanel) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    SendFeeControls(
                        feeTier: paymentTierBinding,
                        isEditingFee: $isEditingPaymentFee,
                        customFeeText: $paymentCustomFeeText,
                        isEstimatingFee: isEstimatingPaymentFee,
                        feeText: paymentTotalFeeSompi.map { "\(KaspaUnit.plain($0)) \(KaspaUnit.symbol)" },
                        onStartEditing: {
                            guard let total = paymentTotalFeeSompi else { return }
                            paymentCustomFeeText = KaspaUnit.plain(total)
                            isEditingPaymentFee = true
                        },
                        onCommit: commitPaymentCustomFee,
                        showsCoinControl: false,
                        coinControlSummary: coinControlSummary(paymentManualUtxos),
                        onCoinControl: {},
                        onEditFee: openPaymentFeeEditor,
                        isCustomFee: paymentCustomExtraFeeSompi != nil
                    )
                    if let message = paymentFeeError {
                        Text(message)
                            .font(.footnote)
                            .foregroundColor(.red)
                        // M10
                        Button("Try Again") { schedulePaymentFee(for: amountText) }
                            .font(.footnote.weight(.semibold))
                            .disabled(isEstimatingPaymentFee)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }
        }
    }

    /// UTXO Selection for the staged payment, in the panel (the card tapped).
    @ViewBuilder
    private var paymentCoinsStep: some View {
        if let from = try? chatService.paymentFundingSourceAddress(spendingIndex: paymentFrom.spendingIndex) {
            CoinControlView(fromAddress: from, initialSelection: paymentManualUtxos, onClose: closeStagedPanel) { selection in
                paymentManualUtxos = selection
            }
        } else {
            SendStepScreen(title: Text("UTXO Selection"), onCancel: closeStagedPanel, continueTitle: "Done",
                           canContinue: true, compact: true, onContinue: closeStagedPanel) { EmptyView() }
        }
    }

    /// The Send KAS steps under the composer, the keyboard's size: the last keyboard height seen, less the home
    /// indicator's strip, which its background fills.
    private var paymentPanel: some View {
        paymentSheet
            // the slim steps have fixed heights: very large text would push Continue out of the frame (audit 2026-12-08 L10)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            // a little over the keyboard's height, as the gift's (owner, 2026-12-08)
            .frame(height: KeyboardHeightMemory.panelHeight + 48)
            .clipped()
            .background(Color(.systemBackground).ignoresSafeArea(edges: .bottom))
            .overlay(alignment: .top) { Divider() }
    }

    private var paymentScreenTitle: Text {
        Text(verbatim: KaspaUnit.label(AppLocalization.string("Send KAS")))
    }

    // MARK: Step 1 - From

    /// "Where are you sending from?": the Chatting Address, or Choose an Address with your
    /// addresses listed right here (no sheet). The first step: Cancel sits at the bottom.
    private var paymentFromStep: some View {
        SendStepScreen(title: paymentScreenTitle, onCancel: { showPaymentSheet = false },
                       canContinue: !(paymentChoosingFrom && paymentFrom == .chatting), compact: !paymentInFullSheet) {
            goToPaymentStep(.amount)
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Where are you sending from?")
                        .font(.subheadline.weight(.semibold))
                    HStack(spacing: 10) {
                        SelectablePill(title: "Chatting Address", selected: !paymentChoosingFrom) {
                            paymentChoosingFrom = false
                            paymentFrom = .chatting
                        }
                        SelectablePill(title: "Choose an Address", selected: paymentChoosingFrom) {
                            paymentChoosingFrom = true
                        }
                    }
                    if paymentChoosingFrom {
                        Text("Pick which of your addresses the Kaspa leaves from.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                        OwnAddressList(selected: paymentFrom == .chatting ? nil : paymentFrom.address) { picked in
                            paymentFrom = picked
                            // the chatting address picked from the list: back on its own pill
                            if picked == .chatting { paymentChoosingFrom = false }
                        }
                    } else if let address = paymentFrom.address {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Chatting Address")
                                    .font(.subheadline.weight(.semibold))
                                Text(verbatim: "\(address.prefix(14))...\(address.suffix(6))")
                                    .font(.caption.monospaced())
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if let balance = paymentFromBalanceSompi {
                                Text(verbatim: "\(KaspaUnit.plain(balance)) \(KaspaUnit.symbol)")
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                            } else if paymentFromBalanceFailed {
                                Button("Try Again") { paymentFromBalanceRetry &+= 1 }
                                    .font(.subheadline.weight(.semibold))
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        }
                        .padding(14)
                        .background(sendKaspaGlass(cornerRadius: 16))
                        if paymentFromBalanceFailed {
                            Text(verbatim: ChatService.noNodeAnsweredMessage)
                                .font(.footnote)
                                .foregroundColor(.red)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 16)
            }
        }
    }

    // MARK: Step 2 - Amount

    private var paymentAmountStep: some View {
        SendStepScreen(title: paymentScreenTitle, onBack: { goToPaymentStep(.from) },
                       onCancel: { showPaymentSheet = false },
                       continueTitle: "Review",
                       canContinue: paymentAmountSompi > 0 && !paymentExceedsBalance && !isEstimatingPaymentMax,
                       compact: !paymentInFullSheet) {
            // into the composer as a card (owner, 2026-12-08); a request has no composer, so its Review stays
            if paymentInFullSheet { goToPaymentStep(.review) } else { stagePayment() }
        } content: {
            VStack(spacing: 0) {
                KaspaKeypadAmountEntry(
                    fiatAmountState: fiatAmountState,
                    onAmountChange: { amountText = $0 },
                    isEstimatingMax: isEstimatingPaymentMax,
                    footnote: paymentAmountFootnote,
                    footnoteIsError: paymentExceedsBalance,
                    onMax: setPaymentMax,
                    onKeyTyped: {
                        // a Max still being worked out is dropped: what's typed wins
                        paymentMaxRequest = UUID()
                        isEstimatingPaymentMax = false
                        paymentUsedMax = false
                        paymentError = nil
                    },
                    compact: !paymentInFullSheet
                )
            }
        }
    }

    /// Under the typed amount: that it's more than the From address holds, else what's available.
    private var paymentAmountFootnote: String? {
        if paymentExceedsBalance { return AppLocalization.string("This is more than the address you're sending from holds.") }
        guard let balance = paymentFromBalanceSompi else { return nil }
        return KaspaUnit.label(String(format: AppLocalization.string("Available: %@ KAS"),
                                      locale: AppLocalization.locale, KaspaUnit.plain(balance)))
    }

    // MARK: Step 3 - Review

    private var paymentReviewStep: some View {
        SwipeUpToSendScrollView(
            screenTitle: "Review",
            onCancel: { showPaymentSheet = false },
            onBack: { goToPaymentStep(.amount) },
            title: "Swipe up to Send",
            isBusy: isSendingPayment,
            // not while Max or the fee is still being worked out: the Review would show a fee
            // other than the one sent
            isEnabled: paymentAmountSompi > 0 && !paymentExceedsBalance && !isEstimatingPaymentMax && !isEstimatingPaymentFee
                && paymentFeeError == nil,
            amountSompi: paymentAmountSompi,
            recipient: contactsManager.displayName(for: contact),
            sent: sentPayment,
            failureMessage: paymentError,
            onDone: {
                sentPayment = nil
                showPaymentSheet = false
            },
            action: submitPayment
        ) {
            VStack(spacing: 18) {
                paymentReviewAmount
                    .padding(.top, 8)

                VStack(alignment: .leading, spacing: 14) {
                    // both sides with their picture, name and full address, as Send Kaspa's Review
                    // (owner, 2026-12-01)
                    SendReviewParty(label: "To", address: contact.address,
                                    name: contactsManager.displayName(for: contact), isRecipient: true)
                    Divider()
                    if let address = try? chatService.paymentFundingSourceAddress(spendingIndex: paymentFrom.spendingIndex) {
                        SendReviewParty(label: "From", address: address, fallbackName: paymentSourceTitle)
                    } else {
                        paymentReviewRow("From") {
                            Text(verbatim: paymentSourceTitle).fontWeight(.semibold)
                        }
                    }
                    Divider()
                    paymentReviewRow("Total") {
                        if paymentAmountSompi > 0, let fee = paymentTotalFeeSompi {
                            Text(verbatim: "\(KaspaUnit.plain(paymentAmountSompi + fee)) \(KaspaUnit.symbol)")
                                .fontWeight(.semibold)
                                .monospacedDigit()
                        } else if isEstimatingPaymentFee || isEstimatingPaymentMax {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(verbatim: "—").foregroundColor(.secondary)
                        }
                    }
                }
                .font(.subheadline)
                .padding(14)
                .background(sendKaspaGlass(cornerRadius: 20))

                paymentMemoField

                // From a spending address the chatting address tells them about it (a small
                // message fee); an empty one can't, until it has some KAS (IOS-086)
                if paymentFrom != .chatting, !walletManager.hasConfirmedZeroChattingBalance,
                   let noticeFee = paymentNoticeFeeSompi {
                    Text(verbatim: KaspaUnit.label(String(format: AppLocalization.string("Your chatting address also pays %@ KAS to tell %@ about this payment."),
                                                          KaspaUnit.plain(noticeFee), contactsManager.displayName(for: contact))))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if paymentFrom != .chatting, walletManager.hasConfirmedZeroChattingBalance {
                    Label(String(format: AppLocalization.string("Your chatting address has no KAS to tell %@ about this payment, so they see it as a payment from an unknown address, without the memo. K tells them once your chatting address has some KAS."),
                                 contactsManager.displayName(for: contact)),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundColor(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                // The only things that can still change: the memo, the fee and the coins it spends.
                SendFeeControls(
                    feeTier: paymentTierBinding,
                    isEditingFee: $isEditingPaymentFee,
                    customFeeText: $paymentCustomFeeText,
                    isEstimatingFee: isEstimatingPaymentFee,
                    feeText: paymentTotalFeeSompi.map { "\(KaspaUnit.plain($0)) \(KaspaUnit.symbol)" },
                    onStartEditing: {
                        guard let total = paymentTotalFeeSompi else { return }
                        paymentCustomFeeText = KaspaUnit.plain(total)
                        isEditingPaymentFee = true
                    },
                    onCommit: commitPaymentCustomFee,
                    // A quantum source spends every coin it has (M2), so there's nothing to pick.
                    showsCoinControl: (paymentFrom.spendingIndex ?? -1) < WalletManager.quantumIndexBase,
                    coinControlSummary: coinControlSummary(paymentManualUtxos),
                    onCoinControl: { showPaymentCoinControl = true },
                    onEditFee: openPaymentFeeEditor,
                    isCustomFee: paymentCustomExtraFeeSompi != nil
                )

                if paymentCoinsLeftBehind > 0 {
                    Text(String(format: AppLocalization.string("This address holds more coins than one transaction can spend: %lld stay behind the key this send puts on chain. Send them on in another transaction right after."),
                                locale: AppLocalization.locale, Int64(paymentCoinsLeftBehind)))
                        .font(.footnote)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let message = paymentError ?? paymentFeeError {
                    Text(message)
                        .font(.footnote)
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                    // A failed estimate holds the swipe: never for good. An older send error shown above it no
                    // longer hides Try Again or the estimate's own error (audit 2026-12-10-4 L5).
                    if let paymentFeeError {
                        if paymentError != nil, paymentFeeError != paymentError {
                            Text(paymentFeeError)
                                .font(.footnote)
                                .foregroundColor(.red)
                                .multilineTextAlignment(.center)
                        }
                        Button("Try Again") {
                            paymentError = nil
                            schedulePaymentFee(for: amountText)
                        }
                        .font(.footnote.weight(.semibold))
                        .disabled(isEstimatingPaymentFee)
                    }
                } else if let paymentCappedMaxText, paymentCappedMaxText == amountText {
                    // Why Max isn't the whole balance: one transaction spends at most
                    // `maxInputsPerTransaction` coins, and this address holds more.
                    Text(String(format: AppLocalization.string("Max is what one transaction can carry: its largest %d coins. Compound UTXOs combines the rest."),
                                locale: AppLocalization.locale, KasiaTransactionBuilder.maxInputsPerTransaction))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                } else if paymentAmountSompi > 0 && paymentAmountSompi < 10_000_001 {
                    KaspaUnit.text("Sending less than 0.1 KAS may fail due to the network dust protection limit.")
                        .font(.footnote)
                        .foregroundColor(.orange)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    /// The amount being sent, big, with its value in your currency under it.
    private var paymentReviewAmount: some View {
        VStack(spacing: 6) {
            Text("You're sending")
                .font(.subheadline)
                .foregroundColor(.secondary)
            Text(verbatim: "\(KaspaUnit.plain(paymentAmountSompi)) \(KaspaUnit.symbol)")
                .font(.system(size: 40, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            if let price = priceModel.currentPriceUsd, price > 0 {
                Text(verbatim: formatFiatAmount(Double(paymentAmountSompi) / 100_000_000.0 * price,
                                                currency: priceModel.currentCurrency))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func paymentReviewRow<Value: View>(_ label: LocalizedStringKey, @ViewBuilder value: () -> Value) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .foregroundColor(.secondary)
            Spacer(minLength: 12)
            value()
                .multilineTextAlignment(.trailing)
        }
    }

    private var paymentSourceTitle: String {
        switch paymentFrom {
        case .chatting: return AppLocalization.string("Chatting Address")
        case .spending(_, _, let label): return label
        }
    }

    // MARK: Network fee (from the review)

    /// The fee editor: the whole fee typed on the keypad, Confirm back to the review.
    private var paymentFeeStep: some View {
        SendFeeEditorScreen(draft: $paymentFeeDraft, minimumSompi: paymentFeeSompi,
                            onCancel: { goToPaymentStep(paymentStaged ? .feeOptions : .review) }, compact: !paymentInFullSheet) { typed in
            // never under the network's minimum
            guard let base = paymentFeeSompi else { return }
            // past 1 KAS it asks first: Send is one tap now, no swipe (audit 2026-12-08-3 L7)
            if typed > MessageFeeLimit.maxSompi {
                pendingHighPaymentFee = typed
                return
            }
            paymentCustomExtraFeeSompi = typed > base ? typed - base : 0
            goToPaymentStep(paymentStaged ? .feeOptions : .review)
        }

    }

    /// A typed payment fee past 1 KAS, waiting for "Use a High Fee?" (audit 2026-12-08-3 L7).
    @State private var pendingHighPaymentFee: UInt64?

    private func openPaymentFeeEditor() {
        guard let total = paymentTotalFeeSompi else { return }
        paymentFeeDraft = KaspaUnit.plain(total)
        goToPaymentStep(.fee)
    }

    /// The extra over the base fee: a custom fee, else what the speed adds (Fast 2x, Priority 5x).
    private var paymentExtraFeeSompi: UInt64 {
        guard let base = paymentFeeSompi else { return 0 }
        if let paymentCustomExtraFeeSompi { return paymentCustomExtraFeeSompi }
        return base * (paymentFeeTier.multiplier - 1)
    }

    private var paymentTotalFeeSompi: UInt64? {
        guard paymentFeeSompi != nil else { return nil }
        return paymentBuiltFeeSompi
    }

    /// A typed total fee below the base is raised to it (a transaction can't go out under it).
    private func commitPaymentCustomFee() {
        defer { isEditingPaymentFee = false }
        guard let base = paymentFeeSompi, let total = KaspaUnit.sompi(fromUserText: paymentCustomFeeText) else { return }
        paymentCustomExtraFeeSompi = total > base ? total - base : 0
    }

    /// Max: everything the From address can send after the fee. The memo rides in the payment,
    /// so it is priced in. A custom fee counts even before an amount is typed, and so does the
    /// speed: its extra is a multiple of the base fee, which needs an amount - with none yet, the
    /// max send itself is priced first. Without that, Max on Fast left too little for the fee it
    /// then charged.
    private func setPaymentMax() {
        paymentUsedMax = true
        isEstimatingPaymentMax = true
        paymentError = nil
        let request = UUID()
        paymentMaxRequest = request
        let note = paymentNote.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = paymentFrom.spendingIndex
        let manual = paymentManualUtxos
        let customExtra = paymentCustomExtraFeeSompi
        let multiplier = paymentFeeTier.multiplier
        Task {
            do {
                // The speed's extra is priced from what Max sends (every coin), never from the
                // typed amount's fee: that one coin's fee is far smaller, and the send charges
                // the extra on the sweep's.
                var extra = customExtra ?? 0
                if customExtra == nil, multiplier > 1 {
                    let provisional = try await chatService.estimateMaxPaymentAmount(
                        to: contact, note: note, sourceSpendingIndex: source, manualUtxos: manual, extraFeeSompi: 0
                    )
                    let base = try await chatService.estimatePaymentFee(
                        to: contact, amountSompi: provisional.amountSompi, note: note, sourceSpendingIndex: source, manualUtxos: manual
                    )
                    extra = base.networkFee * (multiplier - 1)
                }
                let result = try await chatService.estimateMaxPaymentAmount(
                    to: contact,
                    note: note,
                    sourceSpendingIndex: source,
                    manualUtxos: manual,
                    extraFeeSompi: extra
                )
                await MainActor.run {
                    guard paymentMaxRequest == request else { return }
                    amountText = fiatAmountState.setMaxSompi(result.amountSompi, priceInCurrency: priceModel.currentPriceUsd)
                    paymentCappedMaxText = result.cappedAtInputLimit ? amountText : nil
                    isEstimatingPaymentMax = false
                }
            } catch {
                AppLog.log("[ChatDetail] Max calculation failed: %@", error.localizedDescription)
                await MainActor.run {
                    guard paymentMaxRequest == request else { return }
                    isEstimatingPaymentMax = false
                    showToast(displayErrorMessage(error), style: .error)
                }
            }
        }
    }

    private var paymentMemoField: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "lock.fill")
                .font(.subheadline)
                .foregroundColor(.secondary)
            TextField("Add a memo (encrypted)", text: $paymentNote, axis: .vertical)
                .lineLimit(1...3)
                .onChange(of: paymentNote) { newValue in
                    if newValue.count > Self.maxPaymentMemoLength {
                        paymentNote = String(newValue.prefix(Self.maxPaymentMemoLength))
                    }
                }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(glassBackground(cornerRadius: 22))
    }

    private func clearFeeEstimationState() {
        feeEstimateTask?.cancel()
        recordingFeeTask?.cancel()
        feeEstimateSompi = nil
        recordingFeeSompi = nil
        isEstimatingFee = false
    }

    private func switchMode(_ mode: InputMode) {
        // Check if keyboard is currently open
        let wasKeyboardOpen = isMessageFocused

        feeEstimateSompi = nil
        isEstimatingFee = false
        if mode != .message { messageText = "" }
        if mode != .audio {
            cancelRecording()
        }

        // Transfer focus to keep keyboard open when switching between message and payment.
        // This must land in the same SwiftUI update pass as the `inputMode` change below -
        // deferring it to a later run-loop turn leaves a gap where the old field has already
        // resigned (removed from the view hierarchy) but the new one hasn't requested focus
        // yet, which drops the tab bar into view and blanks the content behind it before the
        // new keyboard slides back up from scratch.
        if wasKeyboardOpen {
            switch mode {
            case .message:
                isMessageFocused = true
            case .audio:
                // Close keyboard for audio mode
                isMessageFocused = false
            }
        }

        inputMode = mode
    }

    private func handleSend() {
        // Return (on Mac) with a payment staged sends the payment, its memo with it, never the memo as a message (audit
        // 2026-12-08 M9)
        if stagedTokenShown {
            sendStagedToken()
            return
        }
        if stagedPaymentShown {
            sendStagedPayment()
            return
        }
        switch inputMode {
        case .message:
            if pendingPhotoImage != nil {
                if pendingPhotoGoesOnChain {
                    // On chain: at the quality and speed its pills show; none yet (a Nextcloud upload that failed), asked now
                    guard !isSending, !isCompressingPhoto else { return }
                    if let tier = pendingPhotoTier {
                        sendPendingPhoto(tier: tier, feeScale: photoFeeScale)
                    } else {
                        preparePhotoTiers()
                        sendAfterQuality = true
                        showPhotoQualitySheet = true
                    }
                } else {
                    sendPendingPhoto()
                }
            } else {
                sendMessage()
            }
        case .audio:
            if isRecording {
                stopRecording()
            } else if isEncodingAudio {
                return
            } else if recordedAudioPreviewURL != nil {
                if recordedAudioURL == nil {
                    error = "Audio encoding failed. Please record again."
                    return
                }
                sendAudio()
            } else {
                // Recording again after discarding one keeps the route chosen in the "+" panel.
                startRecording(viaNextcloud: nextcloudVoiceRequested)
            }
        }
    }

    private func executePayment(amountSompi: UInt64) {
        // the person on screen now: the chat can be swapped for another while this runs
        let contact = contact
        // one send at a time: a second swipe must never build a second transaction
        guard !isSendingPayment else { return }
        let extraFee = paymentExtraFeeSompi
        let manualUtxos = paymentManualUtxos
        // what the Review showed: a send rebuilt at the swipe that would pay more doesn't go
        let expectedFee = paymentTotalFeeSompi
        // the request Send a Gift opened this for, and who it's for, as the send starts: a chat swapped in place or a
        // second sheet can't change which request it answers (audit 2026-12-07 M8)
        let giftFor = giftingRequestId
        let paidTo = contact.address.lowercased()
        let paidToAddress = contact.address
        isSendingPayment = true
        Task {
            do {
                let note = paymentNote.trimmingCharacters(in: .whitespacesAndNewlines)
                // nil means DEFERRED (no confirmed inputs yet) - the retry timer owns it; either
                // way the payment bubble is already in the chat.
                let inFullSheet = paymentInFullSheet
                let txId = try await chatService.sendPayment(
                    to: contact,
                    amountSompi: amountSompi,
                    note: note,
                    extraFeeSompi: extraFee,
                    sourceSpendingIndex: paymentFrom.spendingIndex,
                    manualUtxos: manualUtxos,
                    expectedFeeSompi: expectedFee,
                    acceptsChat: !inFullSheet
                )
                await MainActor.run {
                    // the chat swapped for another meanwhile: what's on screen is that chat's, untouched (audit 2026-12-08 L8)
                    let stillHere = self.contact.address.lowercased() == paidTo
                    if stillHere {
                        amountText = ""
                        fiatAmountState.reset()
                        paymentNote = ""
                        paymentFeeSompi = nil
                        paymentNoticeFeeSompi = nil
                        isEstimatingPaymentFee = false
                    }
                    // Gifted only for the request Send a Gift opened this for, from that person, once a transaction went
                    // out: not any payment to them, and not a deferred one that may still fail (audit 2026-12-07 M8)
                    if let giftFor, let txId, !txId.isEmpty,
                       let request = GiftRequestManager.shared.waiting.first(where: { $0.id == giftFor }),
                       request.address.lowercased() == paidTo {
                        GiftRequestManager.shared.answer(request.id, .gifted(sompi: amountSompi, txId: txId))
                    }
                    if giftingRequestId == giftFor { giftingRequestId = nil }
                    // accepted once its sheet closes (M7): this chat, captured; its sheet already gone (the chat swapped),
                    // at once (audit 2026-12-08-3 M6)
                    if inFullSheet {
                        if stillHere, showPaymentSheet, paymentInFullSheet { acceptAfterFullSheet = paidToAddress }
                        else { chatService.acceptChat(paidToAddress) }
                    }
                    guard stillHere else { return }
                    // sent from the composer: the card and its memo go, the bubble is in the chat
                    if paymentStaged {
                        paymentStaged = false
                        paymentManualUtxos = nil
                        paymentMaxRequest = UUID()
                        // the memo went; anything typed since stays (audit 2026-12-08-2 L9)
                        if messageText.trimmingCharacters(in: .whitespacesAndNewlines) == note {
                            messageText = ""
                            chatService.clearDraft(for: contact.address)
                        } else {
                            chatService.setDraft(messageText, for: contact.address)
                        }
                        showPaymentSheet = false
                        Haptics.success()
                        return
                    }
                    if let txId, !txId.isEmpty {
                        // The swipe-up screen shows Sent with the transaction until Done (it
                        // plays the success haptic itself).
                        sentPayment = SentTransaction(
                            txId: txId,
                            amountSompi: amountSompi,
                            recipient: contactsManager.displayName(for: contact)
                        )
                    } else {
                        // Deferred (no confirmed inputs yet): no transaction to show, and the
                        // payment bubble is already in the chat - the retry timer sends it.
                        Haptics.success()
                        showPaymentSheet = false
                    }
                }
            } catch {
                await MainActor.run {
                    // Shown under "Failed" on the swipe-up screen (which plays the error
                    // haptic), and on the form after Try Again.
                    // another chat on screen now: its own state, untouched (audit 2026-12-08 L8)
                    guard self.contact.address.lowercased() == paidTo else { return }
                    self.paymentError = displayErrorMessage(error)
                    // from the composer: said there, the card stays to try again
                    if paymentStaged { showToast(self.paymentError ?? "", style: .error) }
                    // nothing went out; Try Again goes back to a Review with the fee of today's coins
                    if error is SendFeeChangedError { schedulePaymentFee(for: amountText) }
                }
            }
            await MainActor.run {
                isSendingPayment = false
            }
        }
    }

    private func emojiPickerSheet(targetTxId: String) -> some View {
        EmojiReactionPicker { emoji in
            toggleReaction(targetTxId: targetTxId, emoji: emoji)
        }
    }

    /// Adds the reaction, or removes it when it is the one already on this message from us -
    /// the same toggle the quick bar performs.
    private func toggleReaction(targetTxId: String, emoji: String) {
        let myAddress = walletManager.currentWallet?.publicAddress ?? ""
        let reactions = chatService.reactionsByTxId[targetTxId] ?? []
        let mine = reactions.first { $0.reactorAddress == myAddress }
        let action = mine?.emoji == emoji ? "remove" : "add"
        Task {
            await sendReactionShowingErrors(targetTxId: targetTxId, emoji: emoji, action: action)
        }
    }

    /// Every reaction send, with its failure said out loud. The pill already turns red with a
    /// Retry, but the error itself was swallowed (`try?`), so a reaction that failed instantly
    /// every time gave no clue why - the same toast a failed copy or send uses shows the reason.
    private func sendReactionShowingErrors(targetTxId: String, emoji: String, action: String, isRetry: Bool = false) async {
        do {
            if isRetry {
                try await chatService.retryReaction(to: contact, targetTxId: targetTxId, emoji: emoji, action: action)
            } else {
                try await chatService.sendReaction(to: contact, targetTxId: targetTxId, emoji: emoji, action: action)
            }
        } catch {
            showToast(UserFacingError.message(for: error), style: .error)
        }
    }

    private func pinToBottomThroughKeyboardTransition() {
        // Re-pin only when the reader is already at (or near) the bottom, measured BEFORE the
        // keyboard rises - focusing the composer while scrolled up reading history must not
        // yank the viewport; the keyboard just rises over the list and the position stays.
        guard isBottomAnchorVisible || isNearBottomOfContent() else { return }
        // Keeps the chat pinned to the bottom when the composer gains focus and the keyboard rises.
        // A previous version snapped `contentOffset` at 30 Hz for 1.2 s, which fought SwiftUI's
        // keyboard-driven safe-area animation frame-by-frame and produced a sustained screen shake
        // on iOS 18 (it fires more intermediate inset updates during the transition). Instead scroll
        // to the bottom once, after the keyboard-raise animation has settled, so the OS animation
        // and our scroll never disagree. `scrollViewReference` is the raw UIScrollView because
        // `ScrollViewProxy.scrollTo` doesn't reliably land mid-transition.
        DispatchQueue.main.asyncAfter(deadline: .now() + keyboardPinSettleDelay) {
            guard let scrollView = scrollViewReference.scrollView else { return }
            // Never jam contentOffset while the finger owns the scroll or a fling is live. The
            // keyboard-raise window is exactly when a reader may be flicking the list, and a
            // programmatic scroll into a live gesture is what leaves the keyboard transition
            // half-finished - the state that strands the safe-area inset and parks the composer
            // mid-screen. The other offset writers on this screen already carry this check.
            guard !scrollView.isTracking, !scrollView.isDragging, !scrollView.isDecelerating else { return }
            let minOffsetY = -scrollView.adjustedContentInset.top
            let maxOffsetY = max(
                minOffsetY,
                scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
            )
            if abs(scrollView.contentOffset.y - maxOffsetY) > 0.5 {
                scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: maxOffsetY), animated: true)
            }
        }
    }

    /// Delay before the one-shot keyboard bottom-pin, chosen to land just after the keyboard-raise
    /// / safe-area animation settles (~0.25s) so the pin never overlaps and shakes the transition.
    private var keyboardPinSettleDelay: TimeInterval { 0.35 }

    /// Tap-a-reply-quote-to-jump-to-original. `displayedMessages` is a suffix window of `messages`
    /// (see `loadedMessageCount`) - if the target isn't currently windowed in, grow the window to
    /// include it before scrolling, rather than requiring the user to manually paginate up first.
    private func jumpToReplyOriginal(txId originalTxId: String, using proxy: ScrollViewProxy) {
        // A reply to a later part of a long voice note (another client shows the parts apart)
        // lands on the note's one bubble.
        let txId = derived().voiceGroups.anchorTxIdByTxId[originalTxId] ?? originalTxId
        if let target = displayedMessages.first(where: { $0.txId == txId }) {
            scrollAndHighlight(target.id, using: proxy)
            return
        }
        guard let targetIndex = messages.firstIndex(where: { $0.txId == txId }) else {
            // Not on this device. The reply that was tapped names the original, so the service
            // can go and get it (see `recoverMissingReplyOriginal`) rather than just say no; the
            // quote works once the fetch lands.
            if !DeletedMessageLog.contains(txId, kind: .chat), !GiftRequestChat.contains(txId),
               let reply = messages.last(where: { MessageReplyCodec.parse($0.content)?.replyToId == txId }) {
                chatService.recoverMissingReplyOriginal(
                    replyToId: txId, replyBlockTime: reply.blockTime,
                    contactAddress: contact.address, force: true
                )
                showToast("Original message isn't on this device yet - fetching it.", style: .error)
            } else {
                showToast("Original message not available.", style: .error)
            }
            return
        }
        let target = messages[targetIndex]
        armHistoryGrowthAnchor()
        // Open the window over the original plus a little history above it, so the target is
        // not the very first rendered row (the top anchor would fire pagination on arrival).
        loadedMessageCount = max(loadedMessageCount, min(messages.count, messages.count - targetIndex + 30))
        rememberRenderedWindowStart()
        // A turn later, once the rows exist - and NOT animated. Animating a scroll across
        // hundreds or thousands of rows the LazyVStack has only just been handed lays every one
        // of them out mid-flight; on a long chat that froze the app for seconds (the same
        // reason `jumpToChatStart` lands without animation).
        DispatchQueue.main.async {
            scrollAndHighlight(target.id, using: proxy, animated: false)
        }
    }

    private func scrollAndHighlight(_ id: UUID, using proxy: ScrollViewProxy, animated: Bool = true) {
        if animated {
            withAnimation {
                proxy.scrollTo(id, anchor: .center)
            }
        } else {
            var transaction = Transaction()
            transaction.animation = nil
            withTransaction(transaction) {
                proxy.scrollTo(id, anchor: .center)
            }
        }
        highlightedMessageID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation(.easeOut(duration: 0.5)) {
                if highlightedMessageID == id {
                    highlightedMessageID = nil
                }
            }
        }
    }

    private func scrollToBottom(
        using proxy: ScrollViewProxy,
        animated: Bool,
        retryAfter: TimeInterval? = nil
    ) {
        DispatchQueue.main.async {
            if animated {
                landNearBottomIfFar(using: proxy)
                withAnimation {
                    proxy.scrollTo("bottom_anchor", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("bottom_anchor", anchor: .bottom)
            }
        }

        guard let retryAfter else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + retryAfter) {
            if animated {
                withAnimation {
                    proxy.scrollTo("bottom_anchor", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("bottom_anchor", anchor: .bottom)
            }
        }
    }

    /// Far from the newest message (after "jump to start" or a long scroll up), lands a few rows
    /// short of it without animation, so the animated scroll that follows covers the last screen
    /// only: animating through every row of a large window froze the chat (audit 2026-11-27 C6).
    static let farFromBottomScreens: CGFloat = 3

    private func landNearBottomIfFar(using proxy: ScrollViewProxy) {
        guard let scrollView = scrollViewReference.scrollView else { return }
        let height = scrollView.bounds.height
        guard height > 0 else { return }
        let bottomOffset = scrollView.contentSize.height - height + scrollView.adjustedContentInset.bottom
        guard bottomOffset - scrollView.contentOffset.y > height * Self.farFromBottomScreens else { return }
        let shown = displayedMessages
        guard shown.count > 8 else { return }
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            proxy.scrollTo(shown[shown.count - 8].id, anchor: .top)
        }
    }

    /// Jumps to the oldest message in the conversation, from a tap on the header band.
    ///
    /// Two things stand between the viewport and message one, and both have to be undone. The
    /// thread only holds a page of history in memory at a time (`loadOlderMessagesPageAsync`
    /// walks backwards through the store), and the LazyVStack only renders a window over what IS
    /// in memory (`loadedMessageCount`). So: pull the remaining pages in, open the window over all
    /// of them, and only then scroll. Scrolling first would land on whatever the oldest RENDERED
    /// message happened to be, which is the bug this is meant to avoid.
    ///
    /// The jump is deliberately not animated. Animating a scroll across thousands of rows the
    /// LazyVStack has only just been handed produces a long stuttering ride to somewhere
    /// approximate; landing immediately is both faster and more accurate.
    private func jumpToChatStart(using proxy: ScrollViewProxy) {
        guard !isJumpingToChatStart else { return }
        guard !messages.isEmpty else { return }
        // Not while the list is moving. The header band sits over the top of the scrolling
        // content, and tapping the screen to arrest a fling is an ordinary reflex - that tap
        // must not be read as "take me to the beginning of the conversation".
        if let scrollView = scrollViewReference.scrollView,
           scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating {
            return
        }
        isJumpingToChatStart = true
        Haptics.impact(.light)
        Task { @MainActor in
            // Reuses the existing top-pagination spinner, and its guard keeps the scroll-up
            // pagination path from fetching the same pages underneath this sweep.
            isLoadingOlderMessages = true
            // Bounded purely so a store that keeps answering can never spin here forever; a page
            // that returns nothing is the real terminating condition.
            var pagesLeft = 200
            while pagesLeft > 0 {
                pagesLeft -= 1
                let loaded = await chatService.loadOlderMessagesPageAsync(
                    for: contact.address, pageSize: 500
                )
                if loaded == 0 { break }
            }
            isLoadingOlderMessages = false
            loadedMessageCount = messages.count
            rememberRenderedWindowStart()
            refreshStoredMessageCountAsync()
            isJumpingToChatStart = false
            // A turn later: the rows just added to the window do not exist yet on this pass, so
            // scrolling now would resolve against the old content height.
            DispatchQueue.main.async {
                proxy.scrollTo("top_anchor", anchor: .top)
            }
        }
    }

    /// The owner's card for a request nobody answered yet.
    private func giftCardWaits(_ card: GiftRequestChat.Card?) -> Bool {
        if case .waiting = card { return true }
        return false
    }

    @ViewBuilder
    private func messageRow(_ message: ChatMessage) -> some View {
        // An edited message reads with its newest text; the row itself is untouched.
        let edit = chatService.editsByTxId[message.txId]
        let message = edit.map { message.replacingContent(MessageEditCodec.apply($0.text, to: message.content)) } ?? message
        let replyQuote = MessageReplyCodec.parse(message.content)
        let replyOriginal = replyQuote.flatMap { storedReplyOriginal($0) }
        let senderAddress = message.isOutgoing ? myAddress : contact.address
        let chessEnvelope = ChessCodec.parseAny(MessageReplyCodec.unwrappedText(message.content))
        let chessSummary = chessEnvelope.flatMap { chessSummaryCache[$0.gameId] }
        // Equivalent to ChessGameService.isLatestChessMessage(message, in: messages), but reuses
        // the cached summary's lastMessageTxId (set during the same replay) instead of a fresh
        // O(N) scan over every message per row per render.
        let isLatestChess = chessEnvelope != nil && message.txId == chessSummary?.lastMessageTxId

        // Built as its own statement (rather than inline inside the ZStack below) so the type
        // checker isn't solving this already-huge multi-argument call *together* with the
        // selection-overlay's conditional content in one expression - that combination is what
        // triggered "unable to type-check in reasonable time" once the overlay was added. Further
        // split from its own trailing modifiers (a second statement below) for the same reason -
        // the combined call-plus-modifiers was still too much for the checker on its own.
        // The row standing for a whole long voice note: every part present, and the note's
        // combined status. Reply and react target this, its first part.
        // A multi-part photo is grouped the same way (its `mediaPart` tag).
        let voiceGroup = derived().voiceGroups.groupsByAnchorId[message.id]
        let groupIsPhoto = voiceGroup.map { InlineFileSniff.isImage($0.anchor.content) } ?? false
        let voiceParts = groupIsPhoto ? nil : voiceGroup.map(voicePartsInput(for:))
        let photoParts = groupIsPhoto ? voiceGroup.map(photoPartsInput(for:)) : nil
        let bubbleMessage = voiceGroup?.displayMessage ?? message
        let giftCard = GiftRequestChat.card(for: message)
        let rawBubble = MessageBubbleView(
            message: bubbleMessage,
            onCopy: showToast,
            onRetry: retryOutgoingMessage,
            onRetryReaction: { reaction in
                Task {
                    await sendReactionShowingErrors(targetTxId: reaction.targetTxId, emoji: reaction.emoji, action: reaction.failedAction ?? "add", isRetry: true)
                }
            },
            // No Accept/Decline bubble: an incoming handshake (old clients, Kasia) is just the
            // first line of a Message Request, accepted or rejected from its bar.
            onAcceptHandshake: nil,
            onDeclineHandshake: nil,
            replyQuote: replyQuote,
            replySenderDisplayName: replyOriginal?.sender,
            replyQuotePreview: replyOriginal?.preview,
            // K's own rows (gift requests, notes) are this phone's only: nothing to quote, react to or edit on chain
            // (audit 2026-12-07-3 L6)
            onReply: giftCard == nil ? { chatService.startReplyTo(message, in: contact.address) } : nil,
            onSelect: { enterSelectMode(with: message.txId) },
            reactions: chatService.reactionsByTxId[message.txId] ?? [],
            myReactorAddress: walletManager.currentWallet?.publicAddress ?? "",
            onShowReactions: { reactionsSheetTarget = ReactionsSheetTarget(txId: message.txId) },
            onReact: giftCard != nil ? nil : { emoji in
                let myAddress = walletManager.currentWallet?.publicAddress ?? ""
                let existing = chatService.reactionsByTxId[message.txId]?.first { $0.reactorAddress == myAddress }
                let action = existing?.emoji == emoji ? "remove" : "add"
                Task {
                    await sendReactionShowingErrors(targetTxId: message.txId, emoji: emoji, action: action)
                }
            },
            onMoreReactions: { emojiPickerTarget = IdentifiedTxId(id: message.txId) },
            isEdited: edit != nil,
            onEdit: (message.isOutgoing && message.messageType == .contextual && message.deliveryStatus == .sent
                     && MessageEditCodec.isEditable(message.content) && chessEnvelope == nil && giftCard == nil)
                ? { beginEdit(message) } : nil,
            activeQuickReactionMessageId: $activeQuickReactionMessageId,
            onJumpToReply: replyQuote != nil ? { pendingJumpToTxId = replyQuote?.replyToId } : nil,
            avatarURLString: nil,
            avatarDisplayName: replyDisplayName(for: senderAddress ?? contact.address),
            photosBlocked: incomingPhotosBlocked,
            linkPreviewsAutoLoad: contactsManager.isAcceptedContact(contact),
            chessEnvelope: chessEnvelope,
            chessSummary: chessSummary,
            isLatestChessMessage: isLatestChess,
            onRespondToChessInvite: (chessEnvelope != nil && !message.isOutgoing)
                ? { accepted in respondToChessInvite(gameId: chessEnvelope!.gameId, accepted: accepted) }
                : nil,
            onOpenChessGame: chessEnvelope != nil ? { activeChessGameId = chessEnvelope!.gameId } : nil,
            // A KaPost tip's card opens the post it tipped; any other payment its details.
            onOpenPayment: message.messageType == .payment ? {
                if let postId = KaPostTipLedger.shared.postId(for: message.txId) {
                    KaChatLinkRouter.open(.kaPost(txId: postId), fromChat: true)
                } else {
                    paymentDetailMessage = message
                }
            } : nil,
            voiceParts: voiceParts,
            photoParts: photoParts,
            giftRequest: giftCard,
            onGift: giftCardWaits(giftCard) ? {
                let id = message.txId
                openPaymentSheet()
                giftingRequestId = id
            } : nil,
            // Ignore, on the card itself: the request lists are gone (audit 2026-12-07 M5)
            onIgnoreGift: giftCardWaits(giftCard) ? {
                let id = message.txId
                withAnimation(.easeOut(duration: 0.2)) { GiftRequestManager.shared.answer(id, .ignored) }
            } : nil,
            quantumSafe: chatIsQuantumSafe && QuantumSafeLedger.shared.contains(bubbleMessage.txId),
            onQuantumSafeInfo: { showQuantumSafeInfo = true }
        )
        let bubble = rawBubble
            .equatable()
            .allowsHitTesting(!isSelectingMessages)
            .padding(.leading, isSelectingMessages ? 28 : 0)

        ZStack(alignment: .leading) {
            bubble
            selectionOverlay(for: message.txId)
        }
    }

    /// The pieces of a long voice note's bubble: the parts present, in index order.
    /// Memoized per set of parts (`PartsInputMemo`): every redraw of the row parsed each part's
    /// envelope and decoded its bytes again (2026-11-25 smoothness sweep).
    private func voicePartsInput(for group: VoicePartGroup) -> VoiceNotePartsInput {
        PartsInputMemo.voice(count: group.count, txIds: group.parts.map { PartsInputMemo.stamp(txId: $0.txId, content: $0.content) }) { voicePartsInputUncached(for: group) }
    }

    private func voicePartsInputUncached(for group: VoicePartGroup) -> VoiceNotePartsInput {
        var pieces: [VoiceNotePartsInput.Piece] = []
        for part in group.parts {
            guard let media = MediaFile.from(part.content, cacheKey: part.txId),
                  media.isAudio,
                  let tag = media.voicePart,
                  let data = media.fileData(cacheKey: part.txId) else { continue }
            pieces.append(VoiceNotePartsInput.Piece(index: tag.index, txId: part.txId, data: data, mimeType: media.mimeType))
        }
        return VoiceNotePartsInput(count: group.count, parts: pieces)
    }

    /// The chunks of a multi-part photo's bubble: the parts present, in index order.
    /// Memoized per set of parts (`PartsInputMemo`): every redraw of the row parsed each part's
    /// envelope and decoded its bytes again (2026-11-25 smoothness sweep).
    private func photoPartsInput(for group: VoicePartGroup) -> PhotoPartsInput {
        PartsInputMemo.photo(count: group.count, txIds: group.parts.map { PartsInputMemo.stamp(txId: $0.txId, content: $0.content) }) { photoPartsInputUncached(for: group) }
    }

    private func photoPartsInputUncached(for group: VoicePartGroup) -> PhotoPartsInput {
        var pieces: [PhotoPartsInput.Piece] = []
        var mimeType = "image/jpeg"
        for part in group.parts {
            guard let media = MediaFile.from(part.content, cacheKey: part.txId),
                  media.isImage,
                  let tag = media.mediaPart,
                  let data = media.fileData(cacheKey: part.txId) else { continue }
            mimeType = media.mimeType
            pieces.append(PhotoPartsInput.Piece(index: tag.index, data: data))
        }
        return PhotoPartsInput(count: group.count, parts: pieces, mimeType: mimeType, anchorTxId: group.anchor.txId)
    }

    /// Every message a selection stands for: a long voice note's row brings all its parts.
    private func expandedForVoiceNotes(_ txIds: Set<String>) -> Set<String> {
        let groups = derived().voiceGroups.groupTxIdsByAnchorTxId
        var expanded = txIds
        for txId in txIds {
            if let members = groups[txId] { expanded.formUnion(members) }
        }
        return expanded
    }

    /// Selection-mode tap catcher + indicator, split out of `messageRow` (see its own comment) -
    /// disables the bubble's own gestures (link taps, double-tap-to-react, long-press menu) while
    /// selecting, since those would otherwise fire alongside/instead of toggling selection.
    ///
    /// Entry point into select mode - triggered from a message's long-press "Select" menu item
    /// (not a toolbar button), pre-selecting whichever message was long-pressed.
    private func enterSelectMode(with txId: String) {
        isSelectingMessages = true
        selectedMessageIDs.insert(txId)
    }

    /// Pulled out of the `.alert(...)` call site as a plain computed property - an inline ternary
    /// nested inside string interpolation there was making the compiler unable to type-check the
    /// `.alert` expression in reasonable time (same fix as `ChatListView`'s bulk-delete alert).
    private var deleteMessagesAlertTitle: String {
        // One key per form, not an English "s" glued on (audit 2026-11-24 #34).
        let count = selectedMessageIDs.count
        return count == 1
            ? AppLocalization.string("Delete 1 Message?")
            : String(format: AppLocalization.string("Delete %lld Messages?"), count)
    }

    @ViewBuilder
    private func selectionOverlay(for txId: String) -> some View {
        if isSelectingMessages {
            HStack(spacing: 8) {
                Image(systemName: selectedMessageIDs.contains(txId) ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(selectedMessageIDs.contains(txId) ? .accentColor : .secondary)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                if selectedMessageIDs.contains(txId) {
                    selectedMessageIDs.remove(txId)
                } else {
                    selectedMessageIDs.insert(txId)
                }
            }
        }
    }

    private func respondToChessInvite(gameId: String, accepted: Bool) {
        // the person on screen now: the chat can be swapped for another while this runs
        let contact = contact
        Task {
            try? await ChessGameService.respond(gameId: gameId, accepted: accepted, to: contact)
        }
    }

    /// Starting a new game always supersedes whichever one is currently active against this
    /// contact - only one active chess game per contact is allowed, so an existing in-progress/
    /// pending-response game is auto-resigned first rather than left orphaned alongside a second
    /// one. Uses `ChessGameService.activeGame` (not `chessSummaryCache`) so this check is correct
    /// even if the cache hasn't rebuilt since the very latest message yet.
    private func startChessGame(timeControl: ChessTimeControl?) {
        // the person on screen now: the chat can be swapped for another while this runs
        let contact = contact
        Task {
            if let myAddress = walletManager.currentWallet?.publicAddress,
               let existing = ChessGameService.activeGame(in: messages, myAddress: myAddress, contactAddress: contact.address) {
                try? await ChessGameService.resign(gameId: existing.gameId, to: contact)
            }
            try? await ChessGameService.startGame(with: contact, timeControl: timeControl)
        }
    }

    /// "You" for our own address, else the contact's alias: a 1:1 chat only ever has two
    /// possible senders.
    private func replyDisplayName(for address: String) -> String {
        if address == walletManager.currentWallet?.publicAddress {
            return AppLocalization.string("You")
        }
        return contactsManager.displayName(for: address)
    }

    /// The message a reply quotes, as this chat holds it (with its edit), or nil when it isn't
    /// loaded. The quote's sender and text come from here, never from the reply's envelope, which
    /// says whatever its author typed (audit 2026-12-10-3 M2).
    private func storedReplyOriginal(_ reply: MessageReplyContent) -> (sender: String, preview: String)? {
        let cache = derivedCache
        if cache.byTxIdVersion != normalizedMessagesVersion {
            cache.byTxId = Dictionary(normalizedMessages.map { ($0.txId, $0) }, uniquingKeysWith: { first, _ in first })
            cache.byTxIdVersion = normalizedMessagesVersion
        }
        guard !reply.replyToId.isEmpty else { return nil }
        _ = replyOriginalStoreTick
        let address = contact.address
        let replyToId = reply.replyToId
        guard let original = cache.byTxId[replyToId]
                ?? chatService.storedOriginal(replyToId: replyToId, contactAddress: address) else {
            // not in memory: read the store once, and draw again if it's there
            if cache.storeLookups.insert(replyToId).inserted {
                Task { @MainActor in
                    if await chatService.loadStoredOriginal(replyToId: replyToId, contactAddress: address) != nil {
                        replyOriginalStoreTick &+= 1
                    }
                }
            }
            return nil
        }
        // A hidden placeholder (sent elsewhere, unreadable) is as good as not loaded: the quote stays
        // neutral (audit 2026-12-10-4 M6). A payment quotes its readable text, not the stored one.
        guard !original.isHiddenPlaceholder else { return nil }
        let content = chatService.editsByTxId[original.txId].map { MessageEditCodec.apply($0.text, to: original.content) }
            ?? original.readableContent
        let sender = original.isOutgoing ? AppLocalization.string("You") : contactsManager.displayName(for: contact.address)
        let preview = String(MessageReplyCodec.previewText(for: content).prefix(MessageReplyCodec.previewMaxLength * 2))
        return (sender, preview)
    }

    /// Long-press > Edit on one of the user's own text bubbles: the composer takes the message's
    /// current text and the banner says what is being edited until Send or the X.
    private func beginEdit(_ message: ChatMessage) {
        chatService.startEditing(message, in: contact.address)
        messageText = MessageReplyCodec.unwrappedText(message.content)
    }

    private func editBanner(for editing: ChatMessage) -> some View {
        // `editing` is the row as sent; what the user sees (and edits) is its newest text.
        let current = chatService.editsByTxId[editing.txId].map { MessageEditCodec.apply($0.text, to: editing.content) } ?? editing.content
        return HStack(spacing: 8) {
            Image(systemName: "pencil")
                .font(.caption)
                .foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text("Editing message")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(.accentColor)
                Text(MessageReplyCodec.previewText(for: MessageReplyCodec.unwrappedText(current)))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                chatService.cancelEditing()
                messageText = ""
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel(Text("Cancel"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(UIColor.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { replyBannerHeight = proxy.size.height }
                    .onChange(of: proxy.size.height) { replyBannerHeight = $0 }
            }
        )
    }

    private func replyBanner(for reply: ChatMessage) -> some View {
        let replyQuote = MessageReplyCodec.parse(reply.content)
        let previewText = replyQuote?.text ?? reply.content
        return HStack(spacing: 8) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .font(.caption)
                .foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text("Replying to \(replyDisplayName(for: reply.senderAddress))")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(.accentColor)
                Text(MessageReplyCodec.previewText(for: previewText))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                chatService.cancelReply()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel(Text("Cancel"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(UIColor.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { replyBannerHeight = proxy.size.height }
                    .onChange(of: proxy.size.height) { replyBannerHeight = $0 }
            }
        )
    }

    private func daySeparator(_ day: Date) -> some View {
        let isToday = MessageDaySeparatorFormatter.isToday(day)
        let label = MessageDaySeparatorFormatter.label(for: day)
        return HStack {
            Spacer(minLength: 0)
            Text(label)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundStyle(isToday ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background {
                    Capsule()
                        .fill(isToday ? Color.accentColor.opacity(0.12) : Color(.systemGray6))
                }
                .overlay {
                    Capsule()
                        .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
                }
                .accessibilityLabel(label)
            Spacer(minLength: 0)
        }
        .padding(.top, 10)
        .padding(.bottom, 2)
    }

    private func retryOutgoingMessage(_ message: ChatMessage) {
        guard message.isOutgoing else { return }
        // A long voice note's Retry resends only its failed parts, in order.
        let failedParts = derived().voiceGroups.groupsByAnchorId[message.id]?.parts
            .filter { $0.isOutgoing && $0.deliveryStatus == .failed }
        // never while something else is going out (audit 2026-12-08-2 H1)
        guard !isSending, !isSendingPayment else { return }
        Task { @MainActor in
            isSending = true
            defer { isSending = false }
            do {
                if let failedParts {
                    try await chatService.retryVoiceNoteParts(failedParts, contact: contact)
                    return
                }
                try await chatService.retryOutgoingMessage(message, contact: contact)
            } catch {
                self.error = displayErrorMessage(error)
            }
        }
    }

    /// Show Fee Estimate covers text. A photo or voice message on chain costs enough more that
    /// its fee always shows.
    private var shouldShowFeeBubble: Bool {
        let setting = settingsViewModel.settings.showFeeEstimate
        switch inputMode {
        case .message:
            // a photo's or a voice note's fee always shows, whatever the setting (owner, 2026-12-08)
            if pendingPhotoImage != nil { return true }
            return setting && composerHasText
        case .audio:
            guard isRecording || isEncodingAudio || recordedAudioPreviewURL != nil else { return false }
            return true
        }
    }

    private var shouldShowComposerHelperRow: Bool {
        shouldShowFeeBubble || stagedPaymentShown || stagedTokenShown
    }

    /// A payment is in progress: its steps (not the message fee panel's) or one staged (audit 2026-12-08-2 L8).
    private var paymentFlowActive: Bool {
        paymentStaged || (showPaymentSheet && paymentStep != .messageFee && paymentStep != .messageFeeEdit)
    }

    /// The staged payment is what the composer shows: text mode with no photo over it (audit 2026-12-08 H2).
    private var stagedPaymentShown: Bool {
        paymentStaged && inputMode == .message && pendingPhotoImage == nil
    }

    /// Fee pill Save. Above MessageFeeLimit.maxSompi it refuses; above warnSompi it asks first.
    /// Below the network minimum the builder raises it.
    private func commitFeeOverride() {
        guard let sompi = KaspaUnit.sompi(fromUserText: feeEditorText), sompi > 0 else { return }
        if sompi > MessageFeeLimit.maxSompi {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showFeeTooHigh = true }
            return
        }
        if sompi > MessageFeeLimit.warnSompi {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { pendingHighFeeSompi = sompi }
            return
        }
        applyFeeOverride(sompi)
    }

    private func applyFeeOverride(_ sompi: UInt64) {
        feeOverrideSompi = sompi
        textFeeScale = 1
        scheduleFeeEstimate(for: messageText, force: true)
    }

    /// A custom fee applies to text only: voice notes and photos price their own parts, so in
    /// those modes the pill shows their estimate and can't be tapped.
    private var feeIsAdjustable: Bool {
        inputMode == .message && pendingPhotoImage == nil
    }

    /// Re-estimates the message fee. While typing (`force` false) it waits for a 0.6 s pause and
    /// skips the estimate entirely while the message is within 24 bytes of the last estimated
    /// length - the fee follows the size, and each estimate (key, encryption, coin selection)
    /// runs on the main thread. A reply, fee override or mode change forces it.
    private func scheduleFeeEstimate(for text: String, force: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            // nothing left to send: a waiting Send gives up quietly (audit 2026-12-08-6 L13)
            sendAfterEstimate = false
            sendAfterEstimateText = nil
            feeEstimateTask?.cancel()
            feeEstimateLength = nil
            if feeEstimateSompi != nil { feeEstimateSompi = nil }
            if isEstimatingFee { isEstimatingFee = false }
            return
        }

        guard inputMode == .message else { return }

        let length = trimmed.utf8.count
        if !force, feeEstimateSompi != nil, let last = feeEstimateLength, abs(length - last) < 24 {
            return
        }

        feeEstimateTask?.cancel()
        if !isEstimatingFee { isEstimatingFee = true }
        feeEstimateTask = Task {
            try? await Task.sleep(nanoseconds: force ? 200_000_000 : 600_000_000)
            if Task.isCancelled { return }
            do {
                let estimate = try await chatService.estimateMessageFee(to: contact, content: trimmed, feeOverride: feeOverrideSompi)
                if Task.isCancelled { return }
                await MainActor.run {
                    feeEstimateSompi = estimate
                    feeEstimateLength = length
                    isEstimatingFee = false
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    feeEstimateSompi = nil
                    isEstimatingFee = false
                }
            }
        }
    }

    /// Rough live estimate for a picked-but-not-yet-compressed photo, matching Android's
    /// formula - the real send always measures the actual compressed bytes.
    private func schedulePhotoFeeEstimate() {
        feeEstimateTask?.cancel()
        guard let wallet = walletManager.currentWallet,
              let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: wallet.publicAddress) else {
            feeEstimateSompi = nil
            isEstimatingFee = false
            return
        }
        // Via Nextcloud, the chain only carries the ~80-byte share link — the photo bytes live
        // on the server — so the fee shown is the link-message fee, not the envelope fee.
        // On chain, the quality sheet shows each tier's fee at Send; there is none to show yet.
        guard photoViaNextcloud else {
            feeEstimateSompi = nil
            isEstimatingFee = false
            return
        }
        let payloadSize = Self.nextcloudLinkPayloadSize
        feeEstimateSompi = KasiaTransactionBuilder.estimateContextualMessageFee(
            payload: Data(count: payloadSize),
            inputCount: 1,
            senderScriptPubKey: senderScriptPubKey
        )
        isEstimatingFee = false
    }

    /// Representative encrypted-payload size of a Nextcloud `/s/TOKEN` share-link message.
    private static let nextcloudLinkPayloadSize = 96

    private func schedulePaymentFee(for text: String) {
        paymentFeeTask?.cancel()
        guard paymentFlowActive else { return }

        let normalized = text.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespacesAndNewlines)
        let amountSompi = parseAmountSompi(normalized)
        guard amountSompi > 0 else {
            paymentFeeSompi = nil
            paymentBuiltFeeSompi = nil
            paymentNoticeFeeSompi = nil
            paymentFeeError = nil
            isEstimatingPaymentFee = false
            return
        }
        let note = paymentNote.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = paymentFrom.spendingIndex
        let manual = paymentManualUtxos
        let customExtra = paymentCustomExtraFeeSompi
        let multiplier = paymentFeeTier.multiplier

        isEstimatingPaymentFee = true
        paymentFeeTask = Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if Task.isCancelled { return }
            // The Normal fee is the base the speeds multiply (and the editor's minimum). With the
            // extra in, the estimate builds the same shape the send will. Either failing holds
            // the swipe with the error: never a silent fall back to a fee nobody saw.
            do {
                let base = try await chatService.estimatePaymentFee(to: contact, amountSompi: amountSompi, note: note, sourceSpendingIndex: source, manualUtxos: manual)
                if Task.isCancelled { return }
                var paid = base
                let extra = customExtra ?? base.networkFee * (multiplier - 1)
                if extra > 0 {
                    paid = try await chatService.estimatePaymentFee(to: contact, amountSompi: amountSompi, note: note, sourceSpendingIndex: source, manualUtxos: manual, extraFeeSompi: extra)
                    if Task.isCancelled { return }
                }
                // Its own transaction from the chatting address: shown, never part of the fee
                // the send is checked against.
                let noticeFee = source == nil
                    ? nil
                    : await chatService.estimatePaymentNoticeFee(to: contact, amountSompi: amountSompi, memo: note)
                if Task.isCancelled { return }
                await MainActor.run {
                    paymentFeeSompi = base.networkFee
                    paymentBuiltFeeSompi = paid.networkFee + paid.foldedChange
                    paymentNoticeFeeSompi = noticeFee
                    paymentCoinsLeftBehind = paid.coinsLeftBehind
                    paymentFeeError = nil
                    isEstimatingPaymentFee = false
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    paymentFeeSompi = nil
                    paymentNoticeFeeSompi = nil
                    paymentBuiltFeeSompi = nil
                    paymentCoinsLeftBehind = 0
                    paymentFeeError = UserFacingError.message(for: error)
                    isEstimatingPaymentFee = false
                }
            }
        }
    }

    private func startRecording(viaNextcloud: Bool = false) {
        nextcloudVoiceRequested = viaNextcloud
        if MediaAccess.microphone.isDenied {
            deniedMediaAccess = .microphone
            return
        }
        Task {
            // A fresh Don't Allow just stops: they've only now said no.
            guard await MediaAccess.microphone.request() else { return }

            let session = AVAudioSession.sharedInstance()
            do {
                try await MainActor.run {
                    // Any voice note playing stops, and none starts until the session is given
                    // back (`releaseRecordingSession`).
                    VoicePlaybackCoordinator.shared.recordingWillStart()
                    composerAudio.holdsRecordingSession = true
                    try session.setPreferredSampleRate(opusSampleRate)
                    try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
                    try session.setActive(true)
                }

                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("kasia-audio-\(UUID().uuidString).caf")
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: opusSampleRate,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsFloatKey: false
                ]

                let recorder = try AVAudioRecorder(url: url, settings: settings)
                recorder.delegate = recorderDelegate
                recorderDelegate.onFinish = { recorder, success in
                    Task { @MainActor in
                        // However the recorder stopped, the microphone is done with the session
                        // (unless a newer recording already holds it).
                        if self.recorder == nil || self.recorder === recorder {
                            self.releaseRecordingSession()
                        }
                        if !success {
                            self.isEncodingAudio = false
                            self.error = "Recording failed. Please try again."
                            return
                        }
                        self.recordedAudioPreviewURL = recorder.url
                        self.isRecording = false
                        self.recorder = nil
                    }
                    if success {
                        Task { @MainActor in
                            // The trash (or leaving) while Encoding... clears the token and
                            // cancels this task, so a late result can't bring the note back.
                            let token = UUID()
                            self.recordingEncodeToken = token
                            self.recordingEncodeTask?.cancel()
                            self.recordingEncodeTask = Task {
                                try? await Task.sleep(nanoseconds: 200_000_000)
                                guard await MainActor.run(body: { self.recordingEncodeToken == token }) else { return }
                                await encodeRecording(from: recorder.url, token: token)
                                await MainActor.run {
                                    guard self.recordingEncodeToken == token else { return }
                                    preparePreview()
                                    updateRecordingFee()
                                }
                            }
                        }
                    }
                }
                recorder.prepareToRecord()
                recorder.record()

                await MainActor.run {
                    if let previewURL = self.recordedAudioPreviewURL {
                        secureDeleteTempFile(previewURL)
                    }
                    self.recordingEncodeToken = nil
                    self.recordingEncodeTask?.cancel()
                    self.recordingEncodeTask = nil
                    self.discardEncodedAudio()
                    self.recordingFeeTask?.cancel()
                    self.recorder = recorder
                    self.isRecording = true
                    self.recordedAudioURL = nil
                    self.recordedAudioPreviewURL = nil
                    if let stale = self.nextcloudOriginalRecordingURL {
                        self.secureDeleteTempFile(stale)
                        self.nextcloudOriginalRecordingURL = nil
                    }
                    self.isEncodingAudio = false
                    self.recordingDuration = 0
                    self.nextcloudVoiceFailure = nil
                    self.voiceOnChainChosen = false
                    self.feeEstimateSompi = nil
                    self.recordingFeeSompi = nil
                    self.isEstimatingFee = true
                    startRecordingTimer()
                    stopPreview()
                    previewLabel = "--:--"
                }
            } catch {
                await MainActor.run {
                    releaseRecordingSession()
                    self.error = String(format: AppLocalization.string("Failed to start recording: %@"), UserFacingError.message(for: error))
                }
            }
        }
    }

    private func stopRecording() {
        // read before stop(): a stopped recorder's currentTime is 0
        let captured = recorder?.isRecording == true ? recorder?.currentTime : nil
        recorder?.stop()
        releaseRecordingSession()
        recordingTimer?.invalidate()
        recordingTimer = nil
        if let captured, captured > 0 {
            recordingDuration = min(captured, effectiveMaxRecordingDuration)
        }
        isRecording = false
    }

    private func cancelRecording() {
        // Before stop(): a finish callback must not start an encode for a discarded note.
        recorderDelegate.onFinish = nil
        recordingEncodeToken = nil
        recordingEncodeTask?.cancel()
        recordingEncodeTask = nil
        recorder?.stop()
        releaseRecordingSession()
        recordingTimer?.invalidate()
        recordingTimer = nil
        if let url = recorder?.url {
            secureDeleteTempFile(url)
        }
        if let url = recordedAudioPreviewURL {
            secureDeleteTempFile(url)
        }
        discardEncodedAudio()
        if let originalURL = nextcloudOriginalRecordingURL {
            secureDeleteTempFile(originalURL)
            nextcloudOriginalRecordingURL = nil
        }
        recorder = nil
        recordedAudioURL = nil
        recordedAudioPreviewURL = nil
        isRecording = false
        isEncodingAudio = false
        recorderDelegate.onFinish = nil
        recordingDuration = 0
        nextcloudVoiceFailure = nil
        voiceOnChainChosen = false
        recordingFeeTask?.cancel()
        recordingFeeSompi = nil
        isEstimatingFee = false
        feeEstimateSompi = nil
        stopPreview()
        previewLabel = "--:--"
    }

    private func cancelPendingPhoto() {
        photoTierTask?.cancel()
        photoTierTask = nil
        photoTierData = [:]
        photoTierImageID = nil
        photoTierFailed = false
        nextcloudUploadTask?.cancel()
        nextcloudUploadTask = nil
        nextcloudStaged = nil
        pendingPhotoImage = nil
        pendingPhotoOriginalData = nil
        pendingPhotoIsGIF = false
        pendingPhotoTier = nil
        photoFeeScale = 1
        sendAfterQuality = false
        messageFeeTier = .normal
        gifPickerRequested = false
        photoPickerItem = nil
        nextcloudPhotoRequested = false
        feeEstimateSompi = nil
        isEstimatingFee = false
    }

    /// Attaches an image staged by the Share Extension handoff (see
    /// `ChatService.pendingShareImage(for:)`) as the composer's pending photo. Leaves the image
    /// staged when the composer can't take an attachment right now (e.g. another photo pending);
    /// it will be retried the next time this chat appears.
    private func attachPendingShareImageIfAvailable(for address: String) {
        guard canAcceptImageAttachment,
              let data = chatService.pendingShareImage(for: address) else { return }
        chatService.clearPendingShareImage(for: address)
        _ = attachImageData(data)
    }

    @discardableResult
    private func attachImageData(_ data: Data) -> Bool {
        guard canAcceptImageAttachment else { return false }
        guard let image = ChatImageAttachmentLoader.image(from: data) else {
            self.error = "Couldn't load that photo. Please try a PNG, JPEG, or HEIF image."
            return false
        }

        pendingPhotoImage = image
        pendingPhotoOriginalData = data
        // A GIF (picked, pasted or dropped) goes on chain as a GIF; via Nextcloud it uploads as is.
        pendingPhotoIsGIF = !photoViaNextcloud && GIFPrep.isAnimated(data)
        isMessageFocused = false
        schedulePhotoFeeEstimate()
        if photoViaNextcloud {
            startNextcloudPhotoUpload(for: image)
        } else {
            // on chain: its quality now, then it waits in the bubble (owner, 2026-12-08)
            askPhotoQuality()
        }
        return true
    }

    private func handlePastedImageData(_ data: Data) -> Bool {
        attachImageData(data)
    }

    private func insertDesktopEmoji(_ emoji: String) {
        isMessageFocused = true
        emojiInsertionRequest = ComposerTextView.TextInsertionRequest(id: UUID(), text: emoji)
    }

    private func handleImageDrop(_ providers: [NSItemProvider]) -> Bool {
        guard canAcceptImageAttachment,
              let provider = providers.first(where: { ChatImageAttachmentLoader.canLoadImage(from: $0) }) else {
            return false
        }

        let picked = contact.address
        Task {
            do {
                let data = try await ChatImageAttachmentLoader.loadImageData(from: provider)
                await MainActor.run {
                    guard contact.address == picked else { return }
                    _ = attachImageData(data)
                }
            } catch {
                await MainActor.run {
                    self.error = "Couldn't load that photo. Please try a PNG, JPEG, or HEIF image."
                }
            }
        }
        return true
    }

    private func sendPendingPhoto(tier: PhotoTier = .low, feeScale: Double = 1) {
        Task { await sendPendingPhotoAsync(tier: tier, feeScale: feeScale) }
    }

    /// A photo going on chain: its quality now, before anything else (Low until one is picked).
    private func askPhotoQuality() {
        pendingPhotoTier = .low
        photoFeeScale = 1
        messageFeeTier = .normal
        preparePhotoTiers()
        // once the photo picker has gone
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            // never over a send already going (audit 2026-12-08 L6)
            if pendingPhotoImage != nil, pendingPhotoGoesOnChain, !isSending, !isCompressingPhoto { showPhotoQualitySheet = true }
        }
    }

    private func photoQualityPicked(_ tier: PhotoTier) {
        pendingPhotoTier = tier
        // a speed picked before: asked again when the new quality's fee passes the limit (audit 2026-12-08-2 M3)
        if photoFeeScale > 1.0001, let base = photoTierFees[tier], FeeSpeed.needsConfirm(baseSompi: base, scale: photoFeeScale) {
            pendingHighScale = photoFeeScale
            photoFeeScale = 1
            sendAfterQuality = false
            return
        }
        if sendAfterQuality {
            sendAfterQuality = false
            sendPendingPhoto(tier: tier, feeScale: photoFeeScale)
        }
    }

    /// The on-chain photo's fee at its quality, before its speed; nil while its quality is being prepared.
    private var photoBaseFeeSompi: UInt64? {
        pendingPhotoTier.flatMap { photoTierFees[$0] }
    }

    private var scaledPhotoFeeSompi: UInt64? {
        photoBaseFeeSompi.map { FeeSpeed.scaled($0, photoFeeScale) }
    }

    /// The photo in the bubble goes on chain: its quality and fee pills show, and the fee panel is its.
    private var photoFeeIsAdjustable: Bool {
        inputMode == .message && pendingPhotoImage != nil && pendingPhotoGoesOnChain
    }

    /// The quality pill: tap to pick again.
    private var photoQualityPill: some View {
        HStack(spacing: 4) {
            Text(LocalizedStringKey((pendingPhotoTier ?? .low).title))
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .bold))
        }
        .font(.caption2.weight(.semibold))
        .foregroundColor(.accentColor)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(glassBackground(cornerRadius: 14))
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isSending, !isCompressingPhoto else { return }
            preparePhotoTiers()
            showPhotoQualitySheet = true
        }
        .accessibilityAddTraits(.isButton)
    }

    /// The photo's fee at its quality and speed: tap for the speed.
    /// The photo in the composer now is the one that failed (B8).
    private var photoPrepFailed: Bool {
        photoTierFailed && photoTierImageID != nil && photoTierImageID == pendingPhotoImage.map { ObjectIdentifier($0) }
    }

    private var photoFeePill: some View {
        HStack(spacing: 6) {
            if let fee = scaledPhotoFeeSompi {
                Text(localizedFeeText(fee)).underline()
            } else if photoPrepFailed {
                Text("Couldn't prepare this photo.").foregroundColor(.red)
            } else {
                KaspaUnit.text("fee: -------- KAS")
            }
        }
        .font(.caption2)
        .foregroundColor(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(glassBackground(cornerRadius: 14))
        .overlay {
            // no shimmer once it failed: nothing is coming (B8)
            if scaledPhotoFeeSompi == nil, !photoPrepFailed {
                FeeShimmerOverlay()
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .allowsHitTesting(false)
            }
        }
        .onTapGesture {
            guard scaledPhotoFeeSompi != nil, !isSending, !isCompressingPhoto else { return }
            openMessageFeePanel()
        }
        .accessibilityAddTraits(.isButton)
    }

    /// Compresses the pending photo for every tier off the main thread, so the quality sheet can
    /// show each one's real fee. Kept for the send that follows; once per photo.
    private func preparePhotoTiers() {
        guard let image = pendingPhotoImage else { return }
        let imageID = ObjectIdentifier(image)
        // a failed photo tries again (its quality pill, B8)
        guard photoTierImageID != imageID || photoTierFailed else { return }
        photoTierTask?.cancel()
        photoTierImageID = imageID
        photoTierData = [:]
        photoTierFailed = false
        let budgets = Dictionary(uniqueKeysWithValues: PhotoTier.allCases.map { ($0, $0.maxBytes(forGroup: false)) })
        let gifData = pendingPhotoIsGIF ? pendingPhotoOriginalData : nil
        photoTierTask = Task.detached(priority: .userInitiated) {
            let prepared: [Int: Data]?
            if let gifData {
                prepared = try? GIFPrep.prepareForTiers(gifData, budgets: Array(budgets.values))
            } else {
                prepared = try? ImagePrep.prepareJPEGForTiers(image, budgets: Array(budgets.values))
            }
            guard let results = prepared else {
                // said on the fee pill, never a shimmer forever (B8)
                await MainActor.run {
                    guard photoTierImageID == imageID, !Task.isCancelled else { return }
                    photoTierFailed = true
                }
                return
            }
            await MainActor.run {
                guard photoTierImageID == imageID, !Task.isCancelled else { return }
                var byTier: [PhotoTier: Data] = [:]
                for (tier, budget) in budgets { byTier[tier] = results[budget] }
                photoTierData = byTier
            }
        }
    }

    /// The fee each tier's compressed photo will cost, for the quality sheet.
    private var photoTierFees: [PhotoTier: UInt64] {
        photoTierData.mapValues { PhotoPolicy.estimatedFeeSompi(bytes: $0.count, forGroup: false) }
    }

    private func sendPendingPhotoAsync(tier: PhotoTier = .low, feeScale: Double = 1) async {
        // the person on screen now: the chat can be swapped for another while this runs
        let contact = contact
        // Guards against double-send: the button stays tappable during the compress+upload
        // window (see `canSend`), and `pendingPhotoImage` itself isn't cleared until the send
        // actually finishes, so without this a second tap mid-send would start a second,
        // fully concurrent send of the same photo.
        guard let image = pendingPhotoImage, !isSending, !isCompressingPhoto else { return }
        // another chat's own photo stays
        func clearSentPhoto() { if self.contact.address == contact.address { cancelPendingPhoto() } }
        // and whose it is: making it smaller can outlast the account (audit 2026-12-04 M9)
        let owner = walletManager.currentWallet?.publicAddress
        let reply = chatService.takeReply(in: contact.address)
        isCompressingPhoto = true
        isSending = true
        // Out of the composer as soon as it's in the chat, not once the network has all of it: by then another may be in there.
        var isShown = false
        let shown: @MainActor () -> Void = {
            guard !isShown else { return }
            isShown = true
            clearSentPhoto()
            isCompressingPhoto = false
            isSending = false
        }
        defer {
            if !isShown {
                isCompressingPhoto = false
                isSending = false
            }
        }

        // "Via Nextcloud": the upload ran while the photo or video waited in the composer
        // (`startNextcloudUpload`), and send stays disabled until it finishes. The share link goes
        // out as a normal text message (the recipient's link preview renders it as media). A photo
        // whose upload failed falls through to the on-chain envelope below.
        if let staged = nextcloudStaged {
            switch staged.phase {
            case .uploading:
                return
            case .ready(let shareURL):
                do {
                    try await chatService.sendMessage(to: contact, content: shareURL.absoluteString, feeOverride: nil, replyTo: reply, owner: owner, onShown: shown)
                } catch {
                    // The chain send itself failed; an on-chain image envelope would fail the
                    // same way, so surface the error instead of falling back.
                    await MainActor.run {
                        self.error = displayErrorMessage(error)
                    }
                }
                return
            case .failed:
                break
            }
        }

        do {
            // On chain, the chosen tier's photo: compressed already for the sheet, else now (off
            // the main thread). Bigger than one transaction, it goes as a multi-part photo.
            let imageData: Data
            let gifData = pendingPhotoIsGIF ? pendingPhotoOriginalData : nil
            if photoTierImageID == ObjectIdentifier(image), let ready = photoTierData[tier] {
                imageData = ready
            } else if let gifData {
                let budget = tier.maxBytes(forGroup: false)
                guard let fitted = try await Task.detached(priority: .userInitiated, operation: {
                    try GIFPrep.prepareForTiers(gifData, budgets: [budget])[budget]
                }).value else {
                    await MainActor.run {
                        self.error = AppLocalization.string("This GIF is too long for that quality. Pick a higher one, or a shorter GIF.")
                    }
                    return
                }
                imageData = fitted
            } else {
                imageData = try await Task.detached(priority: .userInitiated) {
                    try ImagePrep.prepareForTier(image, tier: tier, forGroup: false).data
                }.value
            }
            try await chatService.sendImage(
                to: contact,
                imageData: imageData,
                fileName: gifData != nil ? "animation.gif" : "photo.jpg",
                mimeType: gifData != nil ? "image/gif" : "image/jpeg",
                replyTo: reply,
                owner: owner,
                feeScale: feeScale,
                onShown: shown
            )
        } catch let partsError as MediaPartsSendError {
            // A multi-part photo already in the chat, its unsent parts on Retry: clear it here so
            // a second Send can't pay for the whole photo again.
            await MainActor.run {
                shown()
                self.error = displayErrorMessage(partsError.underlying) + "\n\n"
                    + AppLocalization.string("Tap Retry on the photo to send the rest.")
            }
        } catch {
            await MainActor.run {
                self.error = displayErrorMessage(error)
            }
        }
    }

    private func sendAudio() {
        Task { await sendAudioAsync() }
    }

    private func preparePreview() {
        guard let audioURL = recordedAudioURL else { return }
        stopPreview()

        // Nextcloud mode: preview the full-length original — that's what actually uploads.
        // The WebM decode below reflects only the payload-capped on-chain encode (~9s), which
        // would make a long recording sound truncated in preview while sending fine.
        if voiceViaNextcloud,
           let originalURL = nextcloudOriginalRecordingURL,
           FileManager.default.fileExists(atPath: originalURL.path) {
            do {
                if let oldPreview = recordedAudioPreviewURL, oldPreview != originalURL {
                    secureDeleteTempFile(oldPreview)
                }
                recordedAudioPreviewURL = originalURL
                let player = try AVAudioPlayer(contentsOf: originalURL, fileTypeHint: AVFileType.caf.rawValue)
                previewPlayer = player
                previewLabel = formatDuration(player.duration)
                return
            } catch {
                // Original unreadable for some reason — fall through to the WebM-decode preview.
            }
        }

        do {
            // Decode WebM/Opus to CAF for preview playback (same quality as recipient will hear)
            let decoded: (url: URL, duration: TimeInterval)
            if recordedAudioPartURLs.count > 1 {
                // A long note: every part, joined as the recipient's bubble plays it.
                let datas = try recordedAudioPartURLs.map { try Data(contentsOf: $0) }
                let parts = try WebMOpusDecoder.decodePartsToPCMFile(parts: datas)
                decoded = (parts.url, parts.duration)
                VoiceNoteInfoCache.prime(datas, preview: parts.url, duration: parts.duration, waveform: parts.waveform)
            } else {
                let audioData = try Data(contentsOf: audioURL)
                decoded = try decodeWebMForPreview(data: audioData)
                VoiceNoteInfoCache.prime([audioData], preview: decoded.url, duration: decoded.duration)
            }

            // Clean up old preview file (never the stashed Nextcloud original — the upload
            // path still needs it).
            if let oldPreview = recordedAudioPreviewURL, oldPreview != nextcloudOriginalRecordingURL {
                secureDeleteTempFile(oldPreview)
            }
            recordedAudioPreviewURL = decoded.url

            let player = try AVAudioPlayer(contentsOf: decoded.url, fileTypeHint: AVFileType.caf.rawValue)
            previewPlayer = player
            previewLabel = formatDuration(decoded.duration)
        } catch {
            previewLabel = "--:--"
        }
    }

    private func togglePreviewPlayback() {
        guard let url = recordedAudioPreviewURL else { return }

        if previewIsPlaying {
            stopPreview()
            return
        }

        do {
            if previewPlayer?.url != url {
                previewPlayer = try AVAudioPlayer(contentsOf: url, fileTypeHint: AVFileType.caf.rawValue)
            }
            guard let player = previewPlayer else { return }
            // The delegate says when it ends; the coordinator stops any other note and gives the
            // session back when the preview stops.
            player.delegate = composerAudio
            player.prepareToPlay()
            guard VoicePlaybackCoordinator.shared.willStart(composerAudio, stop: { stopPreview() }) else { return }
            // Set only once it plays; `stopPreview` clears it again (M4).
            composerAudio.onPreviewFinished = { stopPreview() }
            if !player.play() {
                composerAudio.onPreviewFinished = nil
                VoicePlaybackCoordinator.shared.didStop(composerAudio)
                self.error = "Failed to play audio."
                return
            }
            previewIsPlaying = true
        } catch {
            self.error = String(format: AppLocalization.string("Failed to play audio: %@"), UserFacingError.message(for: error))
        }
    }

    private func decodeWebMForPreview(data: Data) throws -> (url: URL, duration: TimeInterval) {
        let decoded = try WebMOpusDecoder.decodeToPCMFile(data: data)
        return (decoded.url, decoded.duration)
    }

    // MARK: - Nextcloud media send helpers ("via Nextcloud" in the "+" panel)

    /// Human-sortable timestamp for uploaded media filenames (photo_20260811-101502.jpg).
    private static let mediaTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    /// The best-quality photo bytes available for a Nextcloud upload: the exact original data
    /// the photo was attached from (untouched HEIC/PNG/JPEG at full resolution) when the
    /// composer still holds it, else a high-quality JPEG re-encode of the decoded image.
    /// Nil only if even the JPEG re-encode fails (caller treats that as an upload failure).
    private func nextcloudPhotoUpload(for image: UIImage) -> (data: Data, filename: String, contentType: String)? {
        let stamp = Self.mediaTimestampFormatter.string(from: Date())
        if let original = pendingPhotoOriginalData {
            let format = Self.sniffImageFormat(original)
            return (original, "photo_\(stamp).\(format.ext)", format.contentType)
        }
        guard let jpeg = image.jpegData(compressionQuality: 0.9) else { return nil }
        return (jpeg, "photo_\(stamp).jpg", "image/jpeg")
    }

    /// Magic-byte sniff so the uploaded file keeps an extension matching its actual container —
    /// Nextcloud derives the served Content-Type from the extension, and the recipient's media
    /// card branches on that Content-Type. Unknown formats default to .jpg: any image/* type
    /// still renders as an image card, and UIImage decodes from the real bytes regardless.
    private static func sniffImageFormat(_ data: Data) -> (ext: String, contentType: String) {
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return ("jpg", "image/jpeg") }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return ("png", "image/png") }
        if data.starts(with: [0x47, 0x49, 0x46, 0x38]) { return ("gif", "image/gif") }
        if data.count >= 12,
           data.prefix(4) == Data("RIFF".utf8),
           data[data.startIndex + 8 ..< data.startIndex + 12] == Data("WEBP".utf8) {
            return ("webp", "image/webp")
        }
        if data.count >= 12, data[data.startIndex + 4 ..< data.startIndex + 8] == Data("ftyp".utf8) {
            return ("heic", "image/heic")
        }
        return ("jpg", "image/jpeg")
    }

    /// Builds an AAC .m4a of the current recording for the Nextcloud upload. PCM source: the
    /// already-decoded preview CAF when it exists (decoded from the same Opus bytes the
    /// recipient would have heard), else the WebM payload is decoded again on the spot.
    private func exportRecordingAsM4A(webmData: Data) async throws -> URL {
        let pcmURL: URL
        let deletePCMAfter: Bool
        if let originalURL = nextcloudOriginalRecordingURL,
           FileManager.default.fileExists(atPath: originalURL.path) {
            // The pre-encode original: full length, never truncated by the payload cap.
            pcmURL = originalURL
            deletePCMAfter = false // cleaned up by the send/cancel paths, not here
        } else if let previewURL = recordedAudioPreviewURL, FileManager.default.fileExists(atPath: previewURL.path) {
            pcmURL = previewURL
            deletePCMAfter = false
        } else {
            pcmURL = try decodeWebMForPreview(data: webmData).url
            deletePCMAfter = true
        }
        defer {
            if deletePCMAfter { secureDeleteTempFile(pcmURL) }
        }

        guard let export = AVAssetExportSession(asset: AVURLAsset(url: pcmURL),
                                                presetName: AVAssetExportPresetAppleM4A) else {
            throw KasiaError.networkError("Audio export is unavailable on this device.")
        }
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("kachat-voice-\(UUID().uuidString).m4a")
        export.outputURL = outputURL
        export.outputFileType = .m4a
        // AVAssetExportSession isn't Sendable, but this is safe: after exportAsynchronously
        // starts, the session is only touched from its own one-shot completion callback —
        // `nonisolated(unsafe)` records that reasoning for the strict-concurrency checker.
        nonisolated(unsafe) let session = export
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            session.exportAsynchronously {
                if session.status == .completed {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: session.error
                        ?? KasiaError.networkError("Audio export failed."))
                }
            }
        }
        return outputURL
    }

    private func stopPreview() {
        // The finish callback captures this view, whose state holds `composerAudio`: dropped
        // here so the two don't keep each other alive after the chat closes (audit 2026-11-25 M4).
        composerAudio.onPreviewFinished = nil
        previewPlayer?.stop()
        previewPlayer = nil
        if previewIsPlaying { VoicePlaybackCoordinator.shared.didStop(composerAudio) }
        previewIsPlaying = false
    }

    /// Gives the session back once the microphone is done, so music another app was playing
    /// resumes (audit 2026-11-25 B8). Once per recording, however it ended.
    private func releaseRecordingSession() {
        guard composerAudio.holdsRecordingSession else { return }
        composerAudio.holdsRecordingSession = false
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(.soloAmbient)
        VoicePlaybackCoordinator.shared.recordingDidEnd()
    }

    /// Reads the recorder's own clock (`currentTime`: what was captured, so a call or Siri
    /// pausing capture pauses it too) four times a second, on the run loop's common modes: in
    /// the default mode the timer stopped while the chat scrolled, and a note ran past its length
    /// limit with the fee shown too low. The shown time and the fee move once a second.
    private func startRecordingTimer() {
        recordingTimer?.invalidate()
        // only without a recorder: count from now, on top of what's already shown
        let fallbackStart = Date().addingTimeInterval(-recordingDuration)
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
            // paused by a call or Siri: currentTime reads 0 then, so keep what's shown
            if let recorder, !recorder.isRecording { return }
            let current = recorder?.currentTime ?? Date().timeIntervalSince(fallbackStart)
            if current >= effectiveMaxRecordingDuration {
                recordingDuration = effectiveMaxRecordingDuration
                stopRecording()
                updateRecordingFee()
                return
            }
            let whole = current.rounded(.down)
            if whole != recordingDuration {
                recordingDuration = whole
                updateRecordingFee()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        recordingTimer = timer
    }

    /// The WebM size of each part a recording of `duration` makes, worked out from the layout
    /// `WebMOpusEncoder` writes (see `opusBitrate`): CBR makes it exact to a few bytes. Capped
    /// at `maxAudioBytes` per part, as the encoder is.
    private func estimatedPartSizes(forDuration duration: TimeInterval) -> [Int] {
        VoiceNoteLayout.partSizes(
            duration: min(duration, maxRecordingDuration),
            partSeconds: voicePolicy.partSeconds,
            maxParts: voiceViaNextcloud ? 1 : VoicePartTag.maxParts,
            bitrate: opusBitrate,
            frameMs: opusFrameMs,
            maxBytes: maxAudioBytes,
            sampleRate: opusSampleRate
        )
    }

    private func updateRecordingFee() {
        recordingFeeTask?.cancel()

        // Via Nextcloud, the recording uploads to the server and the chain only carries the
        // share link — the fee is the link-message fee regardless of recording length.
        if voiceViaNextcloud {
            if let wallet = walletManager.currentWallet,
               let senderScriptPubKey = KaspaAddress.scriptPublicKey(from: wallet.publicAddress) {
                recordingFeeSompi = KasiaTransactionBuilder.estimateContextualMessageFee(
                    payload: Data(count: Self.nextcloudLinkPayloadSize),
                    inputCount: 1,
                    senderScriptPubKey: senderScriptPubKey
                )
            }
            isEstimatingFee = false
            return
        }

        // During recording, estimate from the duration; after encoding, from the real parts.
        // A long note is the sum over its parts (no reply envelope on them); full parts are
        // the same size (CBR), so the first prices every full one and the last its own.
        var contents: [String] = []
        if !recordedAudioPartURLs.isEmpty || recordedAudioURL != nil {
            let urls = recordedAudioPartURLs.isEmpty ? [recordedAudioURL].compactMap { $0 } : recordedAudioPartURLs
            for (offset, url) in urls.enumerated() {
                guard let data = try? Data(contentsOf: url) else {
                    isEstimatingFee = false
                    return
                }
                let mime = mimeType(for: url)
                let tag = urls.count > 1 ? VoicePartTag(id: String(repeating: "0", count: 32), index: offset + 1, count: urls.count) : nil
                contents.append(MediaFileEnvelope.json(
                    name: tag?.fileName ?? url.lastPathComponent,
                    size: data.count,
                    mimeType: mime,
                    dataUrlContent: "data:\(mime);base64,\(data.base64EncodedString())",
                    voicePart: tag
                ))
            }
        } else if isRecording || isEncodingAudio {
            let sizes = estimatedPartSizes(forDuration: recordingDuration)
            for (offset, size) in sizes.enumerated() {
                let tag = sizes.count > 1 ? VoicePartTag(id: String(repeating: "0", count: 32), index: offset + 1, count: sizes.count) : nil
                // Real base64 of the right byte count, so the estimate takes the binary media
                // frame exactly as the send will.
                contents.append(MediaFileEnvelope.json(
                    name: tag?.fileName ?? "audio.webm",
                    size: size,
                    mimeType: "audio/webm",
                    dataUrlContent: "data:audio/webm;base64,\(Data(count: size).base64EncodedString())",
                    voicePart: tag
                ))
            }
        } else {
            return
        }
        guard let firstContent = contents.first else { return }
        let lastContent = contents.count > 1 ? contents.last : nil
        let fullParts = UInt64(max(0, contents.count - 1))

        isEstimatingFee = true
        recordingFeeTask = Task {
            do {
                let estimate: UInt64
                if let lastContent {
                    let full = try await chatService.estimateMessageFee(to: contact, content: firstContent, wrapReply: false)
                    let last = try await chatService.estimateMessageFee(to: contact, content: lastContent, wrapReply: false)
                    estimate = full.multipliedReportingOverflow(by: fullParts).partialValue &+ last
                } else {
                    // Same deterministic envelope the real send uses, so the estimate sizes the
                    // exact bytes that will go on the wire - see MediaFileEnvelope.
                    estimate = try await chatService.estimateMessageFee(to: contact, content: firstContent)
                }
                await MainActor.run {
                    self.recordingFeeSompi = estimate
                    self.feeEstimateSompi = estimate
                    self.isEstimatingFee = false
                }
            } catch {
                await MainActor.run {
                    self.recordingFeeSompi = nil
                    self.isEstimatingFee = false
                }
            }
        }
    }

    /// `token` is the recording's encode token: once the trash or a new recording replaces it,
    /// every result of this run is thrown away (its files deleted) instead of filling the composer.
    private func encodeRecording(from url: URL, token: UUID) async {
        func isCurrent() async -> Bool {
            await MainActor.run { self.recordingEncodeToken == token && !Task.isCancelled }
        }
        await MainActor.run {
            self.isEstimatingFee = true
            self.isEncodingAudio = true
        }
        await waitForRecordingFile(url)
        guard await isCurrent() else { return }
        // Nextcloud mode: stash the full-length original BEFORE the payload-capped encode —
        // the M4A upload exports from this copy so long recordings survive intact.
        if voiceViaNextcloud {
            let keepURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("kachat-voice-original-\(UUID().uuidString).caf")
            if (try? FileManager.default.copyItem(at: url, to: keepURL)) != nil {
                await MainActor.run {
                    guard self.recordingEncodeToken == token else {
                        secureDeleteTempFile(keepURL)
                        return
                    }
                    if let stale = nextcloudOriginalRecordingURL { secureDeleteTempFile(stale) }
                    nextcloudOriginalRecordingURL = keepURL
                }
            }
        }
        // On chain: parts of at most 14.5 s, up to 12 (a note that short is one file, sent
        // as before). Via Nextcloud only the fallback is encoded - one part, as before - since
        // the upload is made from the full-length original.
        let maxParts = voiceViaNextcloud ? 1 : VoicePartTag.maxParts
        func encodeParts() async throws -> [URL] {
            try await WebMOpusEncoder.encodeParts(
                pcmURL: url,
                outputDirectory: FileManager.default.temporaryDirectory,
                bitrate: opusBitrate,
                sampleRate: opusSampleRate,
                frameMs: opusFrameMs,
                partSeconds: voicePolicy.partSeconds,
                maxParts: maxParts,
                maxBytes: maxAudioBytes
            )
        }
        do {
            let partURLs: [URL]
            do {
                partURLs = try await encodeParts()
            } catch let error as WebMOpusEncodingError {
                #if canImport(YbridOpus) || OPUS_BRIDGE || OPUS_CATALYST
                if case .audioReadFailed = error {
                    try await Task.sleep(nanoseconds: 200_000_000)
                    partURLs = try await encodeParts()
                } else {
                    throw error
                }
                #else
                throw error
                #endif
            }
            await MainActor.run {
                guard self.recordingEncodeToken == token else {
                    partURLs.forEach { secureDeleteTempFile($0) }
                    return
                }
                self.recordedAudioPartURLs = partURLs
                self.recordedAudioURL = partURLs.first
                self.isEstimatingFee = false
                self.isEncodingAudio = false
            }
        } catch {
            await MainActor.run {
                // Thrown away meanwhile: no "Failed to encode" for a note the user deleted.
                guard self.recordingEncodeToken == token else { return }
                self.discardEncodedAudio()
                self.isEstimatingFee = false
                self.isEncodingAudio = false
                self.error = String(format: AppLocalization.string("Failed to encode audio: %@"), UserFacingError.message(for: error))
            }
        }
    }

    /// The encoded parts of a long note, in order; empty for a note that is a single file.
    private func readEncodedParts() throws -> [Data] {
        guard recordedAudioPartURLs.count > 1 else { return [] }
        return try recordedAudioPartURLs.map { try Data(contentsOf: $0) }
    }

    /// Deletes every encoded part of the current recording.
    private func discardEncodedAudio() {
        var urls = recordedAudioPartURLs
        if let first = recordedAudioURL, !urls.contains(first) { urls.append(first) }
        for url in urls { secureDeleteTempFile(url) }
        recordedAudioURL = nil
        recordedAudioPartURLs = []
    }

    private func waitForRecordingFile(_ url: URL) async {
        var lastSize: Int?
        for _ in 0..<5 {
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue,
               size > 0 {
                if let last = lastSize, last == size {
                    return
                }
                lastSize = size
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    private func mimeType(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "webm":
            return "audio/webm"
        case "ogg":
            return "audio/ogg"
        case "caf":
            return "audio/x-caf"
        default:
            return "audio/webm"
        }
    }

    private func localizedFeeText(_ feeSompi: UInt64) -> String {
        let template = KaspaUnit.label(AppLocalization.string("fee: %@ KAS"))
        return String(format: template, locale: AppLocalization.locale, formatKasExact(feeSompi))
    }

    private func parseAmountSompi(_ text: String) -> UInt64 {
        KaspaUnit.sompi(fromUserText: text) ?? 0
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        guard duration.isFinite else { return "--:--" }
        let totalSeconds = Int(duration.rounded())
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    @MainActor
    private func sendAudioAsync() async {
        // the person on screen now: the chat can be swapped for another while this runs
        let contact = contact
        /// Back to the normal text composer: staying in audio mode left the "tap send to record" bar up.
        func clearSentRecording() {
            // another chat's own recording stays
            guard self.contact.address == contact.address else { return }
            if let previewURL = recordedAudioPreviewURL { secureDeleteTempFile(previewURL) }
            // a note sent on chain after its upload failed still holds its full-length original (M10)
            if let originalURL = nextcloudOriginalRecordingURL {
                secureDeleteTempFile(originalURL)
                nextcloudOriginalRecordingURL = nil
            }
            nextcloudVoiceFailure = nil
            voiceOnChainChosen = false
            discardEncodedAudio()
            recordedAudioURL = nil
            recordedAudioPreviewURL = nil
            recordingFeeSompi = nil
            feeEstimateSompi = nil
            stopPreview()
            previewLabel = "--:--"
            switchMode(.message)
        }
        guard let url = recordedAudioURL else {
            self.error = "Audio is still being prepared. Please try again."
            return
        }

        let owner = walletManager.currentWallet?.publicAddress
        do {
            let payloadData = try Data(contentsOf: url)
            let mime = mimeType(for: url)

            // "Record via Nextcloud" (chosen in the "+" panel): upload an AAC .m4a of
            // the recording and send the public share link instead of the on-chain WebM/Opus
            // envelope. The .m4a re-export matters: the recipient's link-preview audio card
            // streams through AVPlayer, which cannot decode WebM/Opus, so uploading the
            // envelope bytes verbatim would produce an unplayable card. A failed upload keeps
            // the note in the composer with Retry Upload and "Send the first 0:14 on chain"
            // (audit 2026-12-10-5 M10: it went on chain cut short, without asking). An on-chain
            // voice note skips all of this.
            if voiceViaNextcloud, !voiceOnChainChosen {
                recordingFeeTask?.cancel()
                isSending = true
                nextcloudVoiceFailure = nil
                var shareURL: URL?
                do {
                    let m4aURL = try await exportRecordingAsM4A(webmData: payloadData)
                    let m4aData = try Data(contentsOf: m4aURL)
                    secureDeleteTempFile(m4aURL)
                    let stamp = Self.mediaTimestampFormatter.string(from: Date())
                    let voiceFilename = "voice_\(stamp).m4a"
                    shareURL = try await NextcloudService.shared.uploadMediaAndShare(
                        data: m4aData,
                        filename: voiceFilename,
                        contentType: "audio/mp4"
                    )
                    // the full-length original goes only once uploaded: Retry Upload needs it (M10)
                    if let originalURL = nextcloudOriginalRecordingURL {
                        secureDeleteTempFile(originalURL)
                        nextcloudOriginalRecordingURL = nil
                    }
                    if let shareURL {
                        await seedNextcloudPreview(for: shareURL, kind: .audio, title: voiceFilename, byteSize: m4aData.count)
                    }
                } catch {
                    AppLog.log("[ChatDetailView] Nextcloud audio upload failed: %@", error.localizedDescription)
                    isSending = false
                    // still this chat's note: kept, with the choices (M10)
                    if self.contact.address == contact.address, recordedAudioURL != nil {
                        nextcloudVoiceFailure = UserFacingError.message(for: error)
                    }
                    return
                }
                if let shareURL {
                    let reply = chatService.takeReply(in: contact.address)
                    do {
                        try await chatService.sendMessage(to: contact, content: shareURL.absoluteString, feeOverride: voiceFeeOverride,
                                                          replyTo: reply, owner: owner)
                        clearSentRecording()
                    } catch {
                        // The chain send itself failed — an on-chain audio envelope would fail
                        // the same way, so surface the error instead of falling back.
                        self.error = displayErrorMessage(error)
                    }
                    isSending = false
                    return
                }
                isSending = false
                return
            }
            // taken only now that the note goes on chain: a failed upload left it in place (M10)
            let reply = chatService.takeReply(in: contact.address)

            // A long note goes as its parts (MESSAGING.md, "Long voice notes (multi-part)"); one
            // of one part's length or less is a single ordinary message.
            let partDatas = try readEncodedParts()
            // the speed picked in the fee panel, taken now (the composer clears as it shows); a note going on chain
            // because its Nextcloud upload failed goes at Normal: its speed was checked against the link's fee (audit
            // 2026-12-08-2 L1)
            let feeScale = voiceViaNextcloud ? 1 : voiceFeeScale
            nextcloudVoiceFailure = nil
            recordingFeeTask?.cancel()
            isSending = true
            // out of the composer as soon as it's in the chat, as a photo
            var isShown = false
            let shown: @MainActor () -> Void = {
                guard !isShown else { return }
                isShown = true
                clearSentRecording()
                isSending = false
            }
            Task {
                do {
                    if partDatas.count > 1 {
                        try await chatService.sendVoiceNoteParts(to: contact, parts: partDatas, mimeType: mime, owner: owner,
                                                                 feeScale: feeScale, onShown: shown)
                    } else {
                        try await chatService.sendAudio(
                            to: contact,
                            audioData: payloadData,
                            fileName: url.lastPathComponent,
                            mimeType: mime,
                            replyTo: reply,
                            owner: owner,
                            feeScale: feeScale,
                            onShown: shown
                        )
                    }
                } catch let partsError as MediaPartsSendError {
                    // The note is already in the chat, its unsent parts marked Failed with
                    // Retry. Keeping it here would invite sending the whole note (and its fee)
                    // a second time, so clear the composer and point to Retry.
                    await MainActor.run {
                        shown()
                        self.error = displayErrorMessage(partsError.underlying) + "\n\n"
                            + AppLocalization.string("Tap Retry on the voice message to send the rest.")
                    }
                } catch {
                    await MainActor.run {
                        self.error = displayErrorMessage(error)
                    }
                }
                if !isShown { isSending = false }
            }
        } catch {
            self.error = String(format: AppLocalization.string("Failed to prepare audio: %@"), UserFacingError.message(for: error))
        }
    }

    /// Whether this chat is silenced: its contact's notification override is Off.
    private var isChatSilenced: Bool {
        (contactsManager.getContact(byAddress: contact.address) ?? contact).notificationModeOverride == .off
    }

    /// The header bell: Silence or Unsilence this chat, as the Chats list's swipe does.
    private func toggleChatSilence() {
        var updated = contactsManager.getContact(byAddress: contact.address) ?? contact
        let silence = updated.notificationModeOverride != .off
        updated.notificationModeOverride = silence ? .off : nil
        contactsManager.updateContact(updated)
        contact.notificationModeOverride = updated.notificationModeOverride
        Haptics.selection()
        showToast(AppLocalization.string(silence ? "Chat silenced." : "Notifications on."))
    }

    private func showToast(_ message: String, style: ToastStyle = .success) {
        let token = UUID()
        toastToken = token
        toastStyle = style
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }

    private func secureDeleteTempFile(_ url: URL?) {
        guard let url else { return }
        do {
            try secureDeleteFile(at: url)
        } catch {
            AppLog.log("[ChatDetailView] Secure delete failed for %@: %@", url.lastPathComponent, error.localizedDescription)
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func secureDeleteFile(at url: URL) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return }

        let resourceValues = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        if resourceValues.isRegularFile == true, let fileSize = resourceValues.fileSize, fileSize > 0 {
            let chunkSize = 64 * 1024
            let zeroChunk = Data(repeating: 0, count: chunkSize)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }

            try handle.seek(toOffset: 0)
            var remaining = fileSize
            while remaining > 0 {
                let bytesToWrite = min(remaining, chunkSize)
                if bytesToWrite == chunkSize {
                    try handle.write(contentsOf: zeroChunk)
                } else {
                    try handle.write(contentsOf: zeroChunk.prefix(bytesToWrite))
                }
                remaining -= bytesToWrite
            }
            try handle.synchronize()
        }

        try fileManager.removeItem(at: url)
    }

    private func displayErrorMessage(_ error: Error) -> String {
        UserFacingError.message(for: error)
    }

    /// "Failed to Send": the error, with the network hint when it fits (UI4).
    private var sendErrorNotice: Binding<String?> {
        Binding(get: {
            guard let error else { return nil }
            let text = AppLocalization.string(error)
            guard shouldShowRetryHint(for: error) else { return text }
            return text + "\n\n" + AppLocalization.string("Please check your network connection and try again.")
        }, set: { if $0 == nil { error = nil } })
    }

    private func shouldShowRetryHint(for message: String) -> Bool {
        // Must match `ChatService+Conversations.formatInsufficientBalanceError`'s own lookup
        // (`AppLocalization`, not `NSLocalizedString`) - that's the language `message` was
        // actually generated in, which isn't necessarily the device's system language.
        let template = KaspaUnit.label(AppLocalization.string(
            "Planned spend %@ KAS, but available balance %@ KAS is less than required."
        )).lowercased()
        let parts = template.components(separatedBy: "%@").filter { !$0.isEmpty }
        if parts.isEmpty { return true }

        let lowered = message.lowercased()
        var searchStart = lowered.startIndex
        for part in parts {
            guard let range = lowered.range(of: part, range: searchStart..<lowered.endIndex) else {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

}

private extension View {
    @ViewBuilder
    func defaultScrollAnchorCompat(_ anchor: UnitPoint) -> some View {
        if #available(iOS 18.0, *) {
            // A thread shorter than the screen always sits at the top. `defaultScrollAnchor(.bottom)`
            // alone also lines short content up with the bottom, through a huge top inset; a new
            // chat is empty until its first message, which then showed halfway down, under what
            // was left of that inset (owner, 2026-12-02).
            self.defaultScrollAnchor(anchor, for: .initialOffset)
                .defaultScrollAnchor(anchor, for: .sizeChanges)
                .defaultScrollAnchor(.top, for: .alignment)
        } else if #available(iOS 17.0, *) {
            self.defaultScrollAnchor(anchor)
        } else {
            self
        }
    }
}

struct ScrollViewIntrospector: UIViewRepresentable {
    let onResolve: (UIScrollView) -> Void

    func makeUIView(context: Context) -> ScrollViewIntrospectorView {
        let view = ScrollViewIntrospectorView()
        view.onResolve = onResolve
        return view
    }

    func updateUIView(_ uiView: ScrollViewIntrospectorView, context: Context) {
        uiView.onResolve = onResolve
        uiView.resolveIfNeeded()
    }
}

final class ScrollViewIntrospectorView: UIView {
    var onResolve: ((UIScrollView) -> Void)?
    private weak var resolvedScrollView: UIScrollView?

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        resolveIfNeeded()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        resolveIfNeeded()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        resolveIfNeeded()
    }

    func resolveIfNeeded() {
        var candidate: UIView? = self
        while let view = candidate {
            if let scrollView = view as? UIScrollView {
                guard scrollView !== resolvedScrollView else { return }
                resolvedScrollView = scrollView
                DispatchQueue.main.async { [weak self, weak scrollView] in
                    guard let self, let scrollView else { return }
                    self.onResolve?(scrollView)
                }
                return
            }
            candidate = view.superview
        }
    }
}

#if canImport(YbridOpus) || OPUS_BRIDGE || OPUS_CATALYST
private enum WebMOpusEncodingError: LocalizedError {
    case invalidFormat(String)
    case conversionFailed(String)
    case audioReadFailed(String)
    case encoderInitFailed(Int32)
    case encoderSettingFailed(Int32)
    case encoderFailed(Int32)
    case noSamples

    var errorDescription: String? {
        switch self {
        case .invalidFormat(let details):
            return String(format: AppLocalization.string("Unsupported audio format. %@"), details)
        case .conversionFailed(let details):
            return String(format: AppLocalization.string("Audio conversion failed. %@"), details)
        case .audioReadFailed(let details):
            return String(format: AppLocalization.string("Audio read failed. %@"), details)
        case .encoderInitFailed(let code):
            return String(format: AppLocalization.string("Opus encoder init failed (%@)."), String(describing: code))
        case .encoderSettingFailed(let code):
            return String(format: AppLocalization.string("Opus encoder setting failed (%@)."), String(describing: code))
        case .encoderFailed(let code):
            return String(format: AppLocalization.string("Opus encoding failed (%@)."), String(describing: code))
        case .noSamples:
            return AppLocalization.string("No audio samples to encode.")
        }
    }
}

struct WebMOpusEncoder {
    /// One WebM-Opus file of the whole recording at 20 ms frames, trimmed to `maxBytes` - the
    /// group voice note (`VoiceNoteRecorder`), unchanged.
    static func encode(pcmURL: URL, outputURL: URL, bitrate: Int32, sampleRate: Double, maxBytes: Int? = nil, frameMs: Int = 20) async throws {
        let pcmSamples = try await readFloatSamples(from: pcmURL, sampleRate: sampleRate)
        guard !pcmSamples.isEmpty else {
            throw WebMOpusEncodingError.noSamples
        }
        let webmData = try encodeRange(
            pcmSamples,
            range: 0..<pcmSamples.count,
            coverLookahead: false,
            bitrate: bitrate,
            sampleRate: sampleRate,
            frameMs: frameMs,
            maxBytes: maxBytes
        )
        try webmData.write(to: outputURL, options: .atomic)
    }

    /// A 1:1 on-chain recording as parts of at most `partSeconds` each (one file when it is that
    /// short), every part a complete WebM-Opus file of its own (MESSAGING.md, "Long voice notes
    /// (multi-part)"). Audio past `maxParts` parts is dropped, and so is a last scrap under
    /// 0.2 s after a full part (the tap that stopped the recording), which would otherwise cost
    /// a whole transaction.
    ///
    /// Each part's encoder is also fed the codec's look-ahead (312 samples at 48 kHz) from the
    /// next part, and its Info Duration says the part's real length: a reader that cuts each
    /// part's pre-skip and trims it to that duration joins the parts with no gap
    /// (`WebMOpusDecoder.decodePartsToPCMFile`). One that doesn't hears ~7 ms of overlap.
    static func encodeParts(
        pcmURL: URL,
        outputDirectory: URL,
        bitrate: Int32,
        sampleRate: Double,
        frameMs: Int,
        partSeconds: TimeInterval,
        maxParts: Int,
        maxBytes: Int
    ) async throws -> [URL] {
        let pcmSamples = try await readFloatSamples(from: pcmURL, sampleRate: sampleRate)
        guard !pcmSamples.isEmpty else {
            throw WebMOpusEncodingError.noSamples
        }
        let partSamples = max(1, Int(partSeconds * sampleRate))
        var total = min(pcmSamples.count, partSamples * max(1, maxParts))
        let remainder = total % partSamples
        if total > partSamples, remainder > 0, remainder < Int(0.2 * sampleRate) {
            total -= remainder
        }
        let token = UUID().uuidString
        var urls: [URL] = []
        do {
            for (offset, partStart) in stride(from: 0, to: total, by: partSamples).enumerated() {
                let range = partStart..<min(partStart + partSamples, total)
                let data = try encodeRange(
                    pcmSamples,
                    range: range,
                    coverLookahead: true,
                    bitrate: bitrate,
                    sampleRate: sampleRate,
                    frameMs: frameMs,
                    maxBytes: maxBytes
                )
                let name = offset == 0 ? "kasia-audio-\(token).webm" : "kasia-audio-\(token)-\(offset + 1).webm"
                let url = outputDirectory.appendingPathComponent(name)
                try data.write(to: url, options: .atomic)
                urls.append(url)
            }
        } catch {
            for url in urls { try? FileManager.default.removeItem(at: url) }
            throw error
        }
        return urls
    }

    /// Encodes `samples[range]` as one WebM-Opus file. With `coverLookahead`, the encoder also
    /// gets the codec's look-ahead past the range (the next samples, else silence), so the decoded
    /// output, after pre-skip, holds the whole range; the Info Duration is the range's length.
    private static func encodeRange(
        _ samples: [Float],
        range: Range<Int>,
        coverLookahead: Bool,
        bitrate: Int32,
        sampleRate: Double,
        frameMs: Int,
        maxBytes: Int?
    ) throws -> Data {
        guard !range.isEmpty else {
            throw WebMOpusEncodingError.noSamples
        }

        var opusError: Int32 = 0
        guard let encoder = opus_encoder_create(Int32(sampleRate), 1, OPUS_APPLICATION_VOIP, &opusError) else {
            throw WebMOpusEncodingError.encoderInitFailed(opusError)
        }
        defer { opus_encoder_destroy(encoder) }

        let bitrateStatus = opus_encoder_set_bitrate(encoder, bitrate)
        if bitrateStatus != OPUS_OK {
            throw WebMOpusEncodingError.encoderSettingFailed(bitrateStatus)
        }
        _ = opus_encoder_set_vbr(encoder, 0)

        var lookahead: Int32 = 0
        _ = opus_encoder_get_lookahead(encoder, &lookahead)

        // Pre-skip must be in 48kHz samples per RFC 7845
        let preSkip48k = UInt16(clamping: Int(Double(lookahead) * 48000.0 / sampleRate))
        let opusHead = makeOpusHead(
            channels: 1,
            preSkip: preSkip48k,
            sampleRate: UInt32(sampleRate),
            outputGain: 0
        )

        // The samples handed to the encoder: the range, plus the look-ahead when asked.
        let contentCount = range.count
        let extra = coverLookahead ? max(0, Int(lookahead)) : 0
        let available = min(samples.count, range.upperBound + extra) - range.lowerBound
        let totalFrames = contentCount + extra

        // 20 ms (groups, older notes) or 60 ms (1:1 on chain): both are Opus frame sizes.
        let frameSize = max(1, Int(sampleRate * Double(frameMs) / 1000.0))
        var offset = 0
        var frameBuffer = [Float](repeating: 0, count: frameSize)
        var outputBuffer = [UInt8](repeating: 0, count: 1500)
        var packets: [Data] = []

        while offset < totalFrames {
            let currentInput = min(frameSize, max(0, available - offset))
            frameBuffer.withUnsafeMutableBufferPointer { bufferPointer in
                if let base = bufferPointer.baseAddress {
                    memset(base, 0, frameSize * MemoryLayout<Float>.size)
                    if currentInput > 0 {
                        samples.withUnsafeBufferPointer { source in
                            if let sourceBase = source.baseAddress?.advanced(by: range.lowerBound + offset) {
                                memcpy(base, sourceBase, currentInput * MemoryLayout<Float>.size)
                            }
                        }
                    }
                }
            }

            let encodedSize = frameBuffer.withUnsafeBufferPointer { inputPointer in
                guard let baseAddress = inputPointer.baseAddress else {
                    return OPUS_BAD_ARG
                }
                return opus_encode_float(
                    encoder,
                    baseAddress,
                    Int32(frameSize),
                    &outputBuffer,
                    Int32(outputBuffer.count)
                )
            }
            if encodedSize < 0 {
                throw WebMOpusEncodingError.encoderFailed(encodedSize)
            }

            let packet = Data(outputBuffer[0..<Int(encodedSize)])
            packets.append(packet)
            offset += frameSize
        }

        let durationSeconds = Double(contentCount) / sampleRate
        let frameDurationMs = Int64((Double(frameSize) / sampleRate) * 1000.0)

        // The Info duration is what the packets actually hold - if the byte ceiling below ever
        // trims the tail, the header no longer claims the full recording.
        func keptDuration() -> Double {
            min(durationSeconds, Double(packets.count) * Double(frameDurationMs) / 1000.0)
        }
        var webmData = buildWebM(
            packets: packets,
            opusHead: opusHead,
            sampleRate: sampleRate,
            durationSeconds: keptDuration(),
            frameDurationMs: frameDurationMs
        )

        // The hard guard: never a file over `maxBytes`, whatever the codec did.
        if let maxBytes = maxBytes {
            while webmData.count > maxBytes, packets.count > 1 {
                packets.removeLast()
                webmData = buildWebM(
                    packets: packets,
                    opusHead: opusHead,
                    sampleRate: sampleRate,
                    durationSeconds: keptDuration(),
                    frameDurationMs: frameDurationMs
                )
            }
        }
        return webmData
    }

    private static func readFloatSamples(from url: URL, sampleRate: Double) async throws -> [Float] {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber,
           size.intValue == 0 {
            throw WebMOpusEncodingError.noSamples
        }

        let asset = AVAsset(url: url)
        let track: AVAssetTrack
        if #available(iOS 16.0, *) {
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard let first = tracks.first else {
                throw WebMOpusEncodingError.audioReadFailed("No audio track found.")
            }
            track = first
        } else {
            guard let first = asset.tracks(withMediaType: .audio).first else {
                throw WebMOpusEncodingError.audioReadFailed("No audio track found.")
            }
            track = first
        }
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw WebMOpusEncodingError.audioReadFailed(error.localizedDescription)
        }
        guard reader.canAdd(output) else {
            throw WebMOpusEncodingError.audioReadFailed("Unable to add reader output.")
        }
        reader.add(output)
        guard reader.startReading() else {
            let details = reader.error?.localizedDescription ?? "Reader start failed."
            throw WebMOpusEncodingError.audioReadFailed(details)
        }

        var samples = [Float]()
        while reader.status == .reading {
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            // Copied out, not read through the data pointer: a block buffer need not be one
            // contiguous run, and the pointer covers only the first piece.
            let count = CMBlockBufferGetDataLength(blockBuffer) / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            var chunk = [Float](repeating: 0, count: count)
            let status = chunk.withUnsafeMutableBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return kCMBlockBufferBadCustomBlockSourceErr }
                return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: raw.count, destination: base)
            }
            guard status == kCMBlockBufferNoErr else { continue }
            samples.append(contentsOf: chunk)
        }
        if reader.status == .failed {
            let details = reader.error?.localizedDescription ?? "Reader failed."
            throw WebMOpusEncodingError.audioReadFailed(details)
        }
        return samples
    }

    private static func makeOpusHead(channels: UInt8, preSkip: UInt16, sampleRate: UInt32, outputGain: Int16) -> Data {
        var data = Data()
        data.append(contentsOf: Array("OpusHead".utf8))
        data.append(1)
        data.append(channels)
        data.append(contentsOf: le16(preSkip))
        data.append(contentsOf: le32(sampleRate))
        data.append(contentsOf: le16(UInt16(bitPattern: outputGain)))
        data.append(0)
        return data
    }

    private static func le16(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xff), UInt8((value >> 8) & 0xff)]
    }

    private static func le32(_ value: UInt32) -> [UInt8] {
        [
            UInt8(value & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 24) & 0xff)
        ]
    }

    private static func buildWebM(
        packets: [Data],
        opusHead: Data,
        sampleRate: Double,
        durationSeconds: Double,
        frameDurationMs: Int64
    ) -> Data {
        let ebmlHeader = makeEBMLHeader()
        let info = makeInfo(durationSeconds: durationSeconds)
        let tracks = makeTracks(opusHead: opusHead, sampleRate: sampleRate, channels: 1)
        let clusters = makeClusters(packets: packets, frameDurationMs: frameDurationMs)

        var segmentPayload = Data()
        segmentPayload.append(info)
        segmentPayload.append(tracks)
        segmentPayload.append(clusters)

        var segment = Data()
        segment.append(contentsOf: [0x18, 0x53, 0x80, 0x67])
        segment.append(encodeVint(UInt64(segmentPayload.count)))
        segment.append(segmentPayload)

        var output = Data()
        output.append(ebmlHeader)
        output.append(segment)
        return output
    }

    private static func makeEBMLHeader() -> Data {
        let elements = [
            makeElement(id: [0x42, 0x86], uint: 1),
            makeElement(id: [0x42, 0xF7], uint: 1),
            makeElement(id: [0x42, 0xF2], uint: 4),
            makeElement(id: [0x42, 0xF3], uint: 8),
            makeElement(id: [0x42, 0x82], string: "webm"),
            makeElement(id: [0x42, 0x87], uint: 4),
            makeElement(id: [0x42, 0x85], uint: 2)
        ]
        return makeElement(id: [0x1A, 0x45, 0xDF, 0xA3], payload: join(elements))
    }

    private static func makeInfo(durationSeconds: Double) -> Data {
        let timecodeScale: UInt64 = 1_000_000
        let durationMs = durationSeconds * 1000.0
        let elements = [
            makeElement(id: [0x2A, 0xD7, 0xB1], uint: timecodeScale),
            makeElement(id: [0x44, 0x89], float: durationMs),
            makeElement(id: [0x4D, 0x80], string: "kasia-ios"),
            makeElement(id: [0x57, 0x41], string: "kasia-ios")
        ]
        return makeElement(id: [0x15, 0x49, 0xA9, 0x66], payload: join(elements))
    }

    private static func makeTracks(opusHead: Data, sampleRate: Double, channels: UInt8) -> Data {
        let trackUID = UInt64(UInt32.random(in: UInt32.min...UInt32.max))
        let audio = makeElement(
            id: [0xE1],
            payload: join([
                makeElement(id: [0xB5], float: sampleRate),
                makeElement(id: [0x9F], uint: UInt64(channels))
            ])
        )

        let entryElements = [
            makeElement(id: [0xD7], uint: 1),
            makeElement(id: [0x73, 0xC5], uint: trackUID),
            makeElement(id: [0x83], uint: 2),
            makeElement(id: [0x86], string: "A_OPUS"),
            makeElement(id: [0x63, 0xA2], payload: opusHead),
            audio
        ]
        let entry = makeElement(id: [0xAE], payload: join(entryElements))
        return makeElement(id: [0x16, 0x54, 0xAE, 0x6B], payload: entry)
    }

    private static func join(_ parts: [Data]) -> Data {
        var data = Data()
        data.reserveCapacity(parts.reduce(0) { $0 + $1.count })
        for part in parts {
            data.append(part)
        }
        return data
    }

    /// About a second of packets per Cluster. One Cluster per 20 ms packet (the old layout) put
    /// ~15 bytes of container around each 15-byte Opus packet - ~1.5 KB/s, so the 31 KB cap
    /// silently cut a 25 s note at ~20.6 s (measured by the Android session). Grouped, a packet
    /// costs ~21 bytes: 25 s is ~26.7 KB. Every decoder in use reads several SimpleBlocks per
    /// Cluster (ours walks them all in order; Android/Desktop use standard WebM players).
    private static func makeClusters(packets: [Data], frameDurationMs: Int64) -> Data {
        var clusters = Data()
        let perCluster = max(1, Int(1000 / max(frameDurationMs, 1)))
        var index = 0
        while index < packets.count {
            let end = min(index + perCluster, packets.count)
            clusters.append(makeCluster(
                timecodeMs: Int64(index) * frameDurationMs,
                packets: packets[index..<end],
                frameDurationMs: frameDurationMs
            ))
            index = end
        }
        return clusters
    }

    private static func makeCluster(timecodeMs: Int64, packets: ArraySlice<Data>, frameDurationMs: Int64) -> Data {
        var payload = makeElement(id: [0xE7], uint: UInt64(timecodeMs))
        for (offset, packet) in packets.enumerated() {
            // relative to the Cluster's timecode: at most ~1 s, well inside the signed 16 bits
            payload.append(makeSimpleBlock(packet: packet, relativeMs: Int16(clamping: Int64(offset) * frameDurationMs)))
        }
        return makeElement(id: [0x1F, 0x43, 0xB6, 0x75], payload: payload)
    }

    private static func makeSimpleBlock(packet: Data, relativeMs: Int16) -> Data {
        var block = Data()
        block.append(0x81) // Track number 1 (VINT)
        block.append(contentsOf: be16(relativeMs)) // Relative timecode
        block.append(0x80) // Flags: keyframe (every Opus packet decodes on its own); no lacing
        block.append(packet)
        return makeElement(id: [0xA3], payload: block)
    }

    private static func makeElement(id: [UInt8], payload: Data) -> Data {
        var data = Data(id)
        data.append(encodeVint(UInt64(payload.count)))
        data.append(payload)
        return data
    }

    private static func makeElement(id: [UInt8], uint: UInt64) -> Data {
        makeElement(id: id, payload: encodeUnsigned(uint))
    }

    private static func makeElement(id: [UInt8], float: Double) -> Data {
        makeElement(id: id, payload: encodeFloat64(float))
    }

    private static func makeElement(id: [UInt8], string: String) -> Data {
        makeElement(id: id, payload: Data(string.utf8))
    }

    private static func encodeUnsigned(_ value: UInt64) -> Data {
        var bytes = [UInt8]()
        var temp = value
        repeat {
            bytes.insert(UInt8(temp & 0xFF), at: 0)
            temp >>= 8
        } while temp > 0
        return Data(bytes)
    }

    private static func encodeFloat64(_ value: Double) -> Data {
        let bits = value.bitPattern
        return Data([
            UInt8((bits >> 56) & 0xFF),
            UInt8((bits >> 48) & 0xFF),
            UInt8((bits >> 40) & 0xFF),
            UInt8((bits >> 32) & 0xFF),
            UInt8((bits >> 24) & 0xFF),
            UInt8((bits >> 16) & 0xFF),
            UInt8((bits >> 8) & 0xFF),
            UInt8(bits & 0xFF)
        ])
    }

    private static func encodeVint(_ value: UInt64) -> Data {
        for length in 1...8 {
            let maxValue = (UInt64(1) << (7 * length)) - 1
            if value <= maxValue {
                var bytes = [UInt8](repeating: 0, count: length)
                var temp = value
                for i in 0..<length {
                    bytes[length - 1 - i] = UInt8(temp & 0xFF)
                    temp >>= 8
                }
                bytes[0] |= UInt8(1 << (8 - length))
                return Data(bytes)
            }
        }
        return unknownSize()
    }

    private static func unknownSize() -> Data {
        // EBML unknown size for length=8: 0x01 followed by 7x 0xFF.
        return Data([0x01] + Array(repeating: 0xFF, count: 7))
    }

    private static func be16(_ value: Int16) -> [UInt8] {
        let unsigned = UInt16(bitPattern: value)
        return [UInt8((unsigned >> 8) & 0xFF), UInt8(unsigned & 0xFF)]
    }
}
#else
private enum WebMOpusEncodingError: LocalizedError {
    case unsupportedPlatform

    var errorDescription: String? {
        AppLocalization.string("Audio encoding is not supported on this platform.")
    }
}

struct WebMOpusEncoder {
    static func encode(pcmURL: URL, outputURL: URL, bitrate: Int32, sampleRate: Double, maxBytes: Int? = nil, frameMs: Int = 20) async throws {
        throw WebMOpusEncodingError.unsupportedPlatform
    }

    static func encodeParts(
        pcmURL: URL,
        outputDirectory: URL,
        bitrate: Int32,
        sampleRate: Double,
        frameMs: Int,
        partSeconds: TimeInterval,
        maxParts: Int,
        maxBytes: Int
    ) async throws -> [URL] {
        throw WebMOpusEncodingError.unsupportedPlatform
    }
}
#endif

/// The 1:1 composer's audio handle. `VoicePlaybackCoordinator` needs an object to own the
/// preview's playback, and the preview player needs a delegate to say it ended; the view is a
/// struct, so it can be neither. It also remembers whether the recorder holds the session, so
/// every way a recording ends gives it back exactly once.
private final class ComposerAudioSession: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    var onPreviewFinished: (() -> Void)?
    var holdsRecordingSession = false

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in self?.onPreviewFinished?() }
    }
}

/// "Audio ready • 00:12", and "00:04/00:12" while the preview plays: its own small view on a
/// half-second timeline, so the running clock redraws only this label, not the whole chat
/// (it was a 3x/s `@State` write on ChatDetailView).
private struct VoicePreviewReadyLabel: View {
    /// The preview's player while it plays; nil when stopped.
    let player: AVAudioPlayer?
    let idleLabel: String

    var body: some View {
        if let player {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                Text(verbatim: "\(AppLocalization.string("Audio ready")) • \(Self.clock(player.currentTime))/\(Self.clock(player.duration))")
            }
        } else {
            Text(verbatim: "\(AppLocalization.string("Audio ready")) • \(idleLabel)")
        }
    }

    /// As ChatDetailView's `formatDuration`.
    private static func clock(_ duration: TimeInterval) -> String {
        guard duration.isFinite else { return "--:--" }
        let totalSeconds = Int(duration.rounded())
        return String(format: "%02d:%02d", totalSeconds / 60, totalSeconds % 60)
    }
}

private final class AudioRecorderDelegate: NSObject, AVAudioRecorderDelegate {
    var onFinish: ((AVAudioRecorder, Bool) -> Void)?

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        onFinish?(recorder, flag)
    }
}


#Preview {
    NavigationStack {
        ChatDetailView(contact: Contact(
            address: "kaspa:qr1234567890abcdef1234567890abcdef12345678",
            alias: "Alice"
        ))
        .environmentObject(ChatService.shared)
        .environmentObject(WalletManager.shared)
        .environmentObject(ContactsManager.shared)
        .environmentObject(SettingsViewModel())
    }
}

// MARK: - Chat Funding Banner

/// A chat with nothing on the Chatting Address (owner, 2026-12-05: the card over the composer gated
/// too much): a slim banner under the chat's header, so every message above stays in view and
/// tappable, with Show QR (the Chatting Address's full-screen QR, tap anywhere to copy) and Buy
/// Kaspa (landing on the Chatting Address). 1:1 chats, groups and public chats; the composer stays
/// off until there's Kaspa, and the banner goes by itself then.
/// The funding banner's full-screen QR is up: the banner (and so the QR) stays when Kaspa lands under it
/// (L21), as it does while its Buy flow is open.
@MainActor
final class ChatFundingQRPresence: ObservableObject {
    static let shared = ChatFundingQRPresence()
    @Published var isOpen = false
}

struct ChatFundingBanner: View {
    @ObservedObject private var walletManager = WalletManager.shared
    @State private var showQR = false
    @State private var showBuyKaspa = false

    var body: some View {
        VStack(spacing: 10) {
            Text("Fund your chatting address to start chatting")
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    Haptics.impact(.light)
                    showQR = true
                } label: {
                    Label("Show QR", systemImage: "qrcode")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.accentColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                        .background(Capsule().fill(Color.accentColor.opacity(0.16)))
                }
                .buttonStyle(.plain)
                // only where there's something to buy with, by App Store country (owner, 2026-12-15)
                if BuyKaspaFlow.offersBuying {
                    Button {
                        Haptics.impact(.light)
                        showBuyKaspa = true
                    } label: {
                        Label("Buy Kaspa", systemImage: "plus")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.black)
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)
                            .background(Capsule().fill(Color.accentColor))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.regularMaterial)
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(KPalette.hairline, lineWidth: 0.8))
        )
        .padding(.horizontal)
        .padding(.top, 4)
        .padding(.bottom, 6)
        .buyKaspaFlow(isPresented: $showBuyKaspa, toChatting: true)
        // a route elsewhere closes these (audit 2026-12-08-5 L13)
        .closesOnRoute { showQR = false }
        .fullScreenCover(isPresented: $showQR) {
            NavigationStack {
                Group {
                    if let address = walletManager.currentWallet?.publicAddress {
                        ChattingAddressQRView(address: address, balanceSompi: walletManager.currentWallet?.balanceSompi)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showQR = false }
                    }
                }
            }
            // however it goes (Done, or the chat itself closing)
            .onAppear { ChatFundingQRPresence.shared.isOpen = true }
            .onDisappear { ChatFundingQRPresence.shared.isOpen = false }
        }
    }
}

// MARK: - Shared Zero-Balance Funding Card

/// The zero-balance funding card - "fund your chatting address" title, QR of the chatting
/// address, and the address itself with a copy affordance. Shared by
/// the 1:1 chat gate (this file), `GroupChatDetailView`, and the sheet host
/// (`ZeroBalanceFundingSheetView` below). Lives in this file rather
/// than its own to avoid pbxproj churn - see the repo's dangling-reference history.
struct ZeroBalanceFundingCardView: View {
    let address: String?
    /// The headline; nil = "Fund your chatting address to start chatting".
    var title: String? = nil
    /// Called after the address hits the pasteboard so the host can show its own toast; when
    /// nil (sheet contexts without a toast helper) the copy icon flips to a checkmark instead.
    var onCopied: ((String) -> Void)? = nil

    @State private var qrImage: UIImage?
    @State private var showCopiedCheckmark = false
    /// Buy Kaspa (owner, 2026-11-26): the Wallet's Buy choices, landing on the Chatting Address.
    @State private var showBuyKaspa = false

    var body: some View {
        VStack(spacing: 14) {
            Group {
                if let title { Text(verbatim: title) } else { Text("Fund your chatting address to start chatting") }
            }
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if let qrImage {
                Image(uiImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 140, height: 140)
                    .padding(8)
                    // Solid white behind the QR keeps it scannable in dark mode, where the
                    // glass material alone would leave the light modules too dim.
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white))
                    // an edge on a white page (audit 2026-12-10-6 L)
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(KPalette.hairline, lineWidth: 1))
            }

            if let address {
                HStack(spacing: 8) {
                    Text(address)
                        .font(.caption2.monospaced())
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    Button {
                        UIPasteboard.general.string = address
                        Haptics.success()
                        if let onCopied {
                            onCopied(address)
                        } else {
                            showCopiedCheckmark = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                showCopiedCheckmark = false
                            }
                        }
                    } label: {
                        Image(systemName: showCopiedCheckmark ? "checkmark" : "doc.on.doc")
                            .font(.scaled(size: 14, weight: .semibold))
                            .foregroundColor(.accentColor)
                            .padding(6)
                            .background(cardGlassBackground(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Copy chatting address"))
                }
            }

            if BuyKaspaFlow.offersBuying {
                Button {
                    Haptics.impact(.light)
                    showBuyKaspa = true
                } label: {
                    Label("Buy Kaspa", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(Capsule().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(cardGlassBackground(cornerRadius: 20))
        .buyKaspaFlow(isPresented: $showBuyKaspa, toChatting: true)
        .task(id: address) {
            guard let address else {
                qrImage = nil
                return
            }
            qrImage = AddressReceiveView<EmptyView, EmptyView>.qrImage(for: address)
        }
    }

    /// Same glass treatment as the chat views' private `glassBackground` helpers.
    private func cardGlassBackground(cornerRadius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(.regularMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(KPalette.hairline, lineWidth: 0.8)
            )
            .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
    }
}

/// Sheet host for the funding card - used where the zero-balance gate intercepts an action
/// instead of locking an always-visible composer.
/// Auto-dismisses the moment the chatting balance reaches `dismissAtSompi` (any KAS by default).
/// Also the "not enough funds" popup of a profile save.
struct ZeroBalanceFundingSheetView: View {
    var title: String? = nil
    var dismissAtSompi: UInt64 = 1
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var walletManager = WalletManager.shared
    @ObservedObject private var buyKaspaFlow = BuyKaspaFlowPresence.shared

    private var funded: Bool {
        (walletManager.currentWallet?.balanceSompi ?? 0) >= dismissAtSompi
    }

    var body: some View {
        ScrollView {
            ZeroBalanceFundingCardView(address: walletManager.currentWallet?.publicAddress, title: title)
            .padding(.horizontal)
            .padding(.top, 20)
            .padding(.bottom, 16)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        // funded: closes, but never under its own Buy Kaspa flow (that would close the flow's
        // last screens); once the flow is done instead
        .onChange(of: walletManager.currentWallet?.balanceSompi) { _ in
            if funded, !buyKaspaFlow.isOpen { dismiss() }
        }
        .onChange(of: buyKaspaFlow.isOpen) { open in
            if !open, funded { dismiss() }
        }
    }
}

/// The chat composer's text, held by reference so typing doesn't redraw the conversation (see
/// `ChatDetailView.messageText`).
final class ComposerTextBox {
    var text = ""
}

/// Saves a group's or room's draft half a second after the last change, so a background kill doesn't lose it (audit
/// 2026-12-10-2 M12). Held by reference like `ComposerTextBox`, so typing doesn't redraw; the save reads the field when it
/// fires, so a send that emptied it saves the empty field.
final class ComposerDraftSaver {
    private var task: Task<Void, Never>?

    func schedule(_ save: @escaping @MainActor () -> Void) {
        task?.cancel()
        task = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            save()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

/// Keeps the navigation stack's edge swipe back working while a screen hides the system Back
/// (`navigationBarBackButtonHidden`), which otherwise turns the swipe off. While `enabled`, it
/// stands in as the swipe's delegate (allowing it whenever there's a screen to go back to);
/// otherwise UIKit's own delegate is put back.
struct SwipeBackEnabler: UIViewControllerRepresentable {
    let enabled: Bool

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.enabled = enabled
        controller.apply()
    }

    // Torn down without disappearing (rebuilt while typing): UIKit's delegate goes back, never
    // an empty weak one that lets the swipe start on the root screen (audit 2026-11-28 M8).
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.restore()
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var enabled = false
        private weak var savedDelegate: UIGestureRecognizerDelegate?
        private weak var installedOn: UIGestureRecognizer?

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent == nil { restore() } else { apply() }
        }

        deinit {
            if let pop = installedOn, pop.delegate === self { pop.delegate = savedDelegate }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            apply()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            restore()
        }

        func apply() {
            guard enabled else { restore(); return }
            guard let pop = navigationController?.interactivePopGestureRecognizer else { return }
            if pop.delegate !== self {
                restore()
                // another copy of this still installed: keep UIKit's own delegate, not that copy
                let current = pop.delegate
                savedDelegate = (current as? Controller)?.savedDelegate ?? current
                pop.delegate = self
                installedOn = pop
            }
            pop.isEnabled = true
        }

        /// Puts UIKit's delegate back, only if this one is still installed.
        func restore() {
            guard let pop = installedOn else { return }
            if pop.delegate === self { pop.delegate = savedDelegate }
            installedOn = nil
            savedDelegate = nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            // The keyboard stays up during the swipe: taking it down here flipped the screen back
            // to the system Back mid-swipe, which cancelled the swipe. It slides away with the
            // screen, and `onDisappear` drops the focus.
            // Never while a push or pop is still animating (the known way to freeze a stack).
            guard navigationController?.transitionCoordinator == nil else { return false }
            return (navigationController?.viewControllers.count ?? 0) > 1
        }

        // The list's scroll and the screen's other gestures wait for the edge swipe. Without
        // this the swipe started and then lost to them, so nothing moved.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy other: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}

/// Whether the chat's + panel is looking up the dollar balances (`lookUpDollarBalances`). A class, so
/// changing it redraws nothing.
@MainActor
final class DollarBalanceLookup {
    var isRunning = false
    /// The account's Kaspa as last read for the Kaspa row, and whose it is.
    var kaspaTotal: UInt64? {
        get { kaspaTotalFor == WalletManager.shared.currentWallet?.publicAddress ? storedKaspaTotal : nil }
        set { storedKaspaTotal = newValue }
    }
    var kaspaTotalFor: String?
    var kaspaTotalAt: Date?
    var isReadingKaspa = false
    private var storedKaspaTotal: UInt64?
}

private struct RequestAcceptedKey: EnvironmentKey {
    static let defaultValue: ((String) -> Void)? = nil
}

extension EnvironmentValues {
    /// A chat opened from Message Requests: called with its address once it's accepted.
    var requestAccepted: ((String) -> Void)? {
        get { self[RequestAcceptedKey.self] }
        set { self[RequestAcceptedKey.self] = newValue }
    }
}

/// The keyboard's last height, for the chat's Send KAS panel, which takes its place (owner, 2026-12-08).
@MainActor
enum KeyboardHeightMemory {
    private static var last: CGFloat?
    private static var observer: NSObjectProtocol?

    /// Starts listening, once.
    static func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil,
                                                          queue: .main) { note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, frame.height > 150 else { return }
            let height = frame.height
            Task { @MainActor in last = height }
        }
    }

    /// The panel's height above the home indicator: the keyboard's, or a phone's usual one until a keyboard was seen; never
    /// less than its slim steps need.
    static var panelHeight: CGFloat {
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)
        let bottom = window?.safeAreaInsets.bottom ?? 0
        let screen = window?.bounds.height ?? 800
        let keyboard = last ?? (screen >= 800 ? 336 : 260)
        // a little over the keyboard: Cancel and Continue sit under the keypad
        return max(330, keyboard - bottom + 30)
    }
}
