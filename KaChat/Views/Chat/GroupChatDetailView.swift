import SwiftUI
import Photos
import PhotosUI
import AVFoundation

/// `@mention` support for group chat - no protocol/wire-format change: a mention is embedded in
/// the plaintext as `@{fullKaspaAddress}` (unambiguous - real addresses always carry a
/// `kaspa:`/`kaspatest:` prefix, so this can't collide with someone typing a literal "@word"),
/// swapped for the mentioned member's resolved display name only at render time. This is why
/// composing shows a friendly `@Alice` while typing but the text actually sent/encrypted embeds
/// her address - `GroupChatDetailView.encodeMentions` does that swap right before send, `decodeForDisplay` reverses
/// it for every place a group message's content is shown.
enum GroupMentionCodec {
    static func decodeForDisplay(_ text: String, members: [GroupMember], resolveDisplayName: (String) -> String) -> String {
        // Every mention is "@kaspa:..." / "@kaspatest:...". The rows read this ten-odd times per
        // draw, often for a photo or voice note's base64: one scan, not a name lookup and a full
        // replace per member.
        guard text.contains("@kaspa") else { return text }
        var result = text
        for member in members {
            let name = resolveDisplayName(member.address)
            guard !name.isEmpty else { continue }
            result = result.replacingOccurrences(of: "@\(member.address)", with: "@\(name)")
        }
        return result
    }

    static func mentions(_ address: String, in text: String) -> Bool {
        text.contains("@\(address)")
    }
}

/// Group chat thread view - mirrors 1:1 chat's look (avatars, "+" send-mode menu, photo/audio
/// bubbles via the same `MediaFile`/`LazyImageBubble`/`LazyAudioBubble` components
/// `MessageBubbleView.swift` uses) with two deliberate differences: no in-thread payments (the
/// group protocol has no shared-wallet/escrow concept - "Pay in Kaspa" isn't in the "+" menu
/// here), and audio recording uses `VoiceNoteRecorder`'s simpler engine, without 1:1's
/// payment-integrated fee-estimation machinery.
struct GroupChatDetailView: View {
    /// Hoisted out of the body chain - an inline service call in .onChange tipped the
    /// compiler's type-check budget for this (large) body expression.
    private var currentGroupUnreadCount: Int {
        groupChatService.unreadCount(for: group)
    }

    let group: GroupChat
    var onDeleted: (() -> Void)? = nil
    @EnvironmentObject var groupChatService: GroupChatService
    @EnvironmentObject var walletManager: WalletManager
    /// The funding card's Buy Kaspa flow is open: the card stays until it closes.
    @ObservedObject private var buyKaspaFlow = BuyKaspaFlowPresence.shared
    /// The funding banner's QR is up: the banner stays (L21).
    @ObservedObject private var fundingQR = ChatFundingQRPresence.shared
    @EnvironmentObject var contactsManager: ContactsManager
    /// Not observed: the group screen only keeps its draft there, and observing it redrew the
    /// whole group thread on every 1:1 sync and sweep.
    private var chatService: ChatService { ChatService.shared }
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    /// The composer's text, held by reference so a keystroke doesn't redraw the whole chat
    /// (see `ChatDetailView.messageText`): `draft` setter redraws, typing doesn't.
    @State private var composerBox = ComposerTextBox()
    @State private var composerHasText = false
    /// The payment request in the text being typed, previewed above the field.
    @State private var composerPaymentRequest: PaymentRequest?
    @State private var composerRevision = 0
    @State private var composerHeight: CGFloat = 0
    /// The account the draft was loaded for, so leaving after an account switch doesn't file
    /// this group's draft under the new account (audit 2026-11-24 #16).
    @State private var draftOwnerAddress: String?
    @State private var draftSaver = ComposerDraftSaver()
    private var draft: String {
        get { composerBox.text }
        nonmutating set {
            composerBox.text = newValue
            composerHasText = !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            syncComposerPaymentRequest(newValue)
            composerRevision &+= 1
            saveDraftSoon()
        }
    }
    /// The draft is saved as it's typed, not only on leaving, so a background kill keeps it; only for the account it was
    /// typed in (audit 2026-12-10-2 M12).
    private func saveDraftSoon() {
        guard let owner = draftOwnerAddress else { return }
        let box = composerBox
        let key = "group:\(group.id)"
        draftSaver.schedule {
            guard owner == WalletManager.shared.currentWallet?.publicAddress.lowercased() else { return }
            // already waited here: written now, not after a second wait (audit 2026-12-10-5 L7)
            ChatService.shared.setDraft(box.text, for: key, immediate: true)
        }
    }
    private var composerTextBinding: Binding<String> {
        Binding(
            get: { composerBox.text },
            set: { newValue in
                composerBox.text = newValue
                let has = !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if has != composerHasText { composerHasText = has }
                syncComposerPaymentRequest(newValue)
            }
        )
    }
    /// Only when the request itself changes, like `composerHasText`, so typing stays cheap.
    private func syncComposerPaymentRequest(_ text: String) {
        let request = PaymentRequest.found(in: text)
        if request != composerPaymentRequest { composerPaymentRequest = request }
    }
    private func removeComposerPaymentRequest() {
        guard let link = KaChatInternalLink.match(in: draft)?.matchedText else { return }
        let remaining = draft.replacingOccurrences(of: link, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        draft = remaining
        scheduleTextFeeEstimate(for: remaining)
    }
    @State private var reactiveReadMarkPending = false
    @State private var showInfo = false
    /// Local-only multi-select for deleting individual messages (never the whole group - see
    /// `GroupChatInfoView`'s delete for that) - toggled from the toolbar's "Select" button.
    @State private var isSelectingMessages = false
    @State private var selectedMessageIDs: Set<String> = []
    @State private var showDeleteMessagesConfirmation = false
    @State private var errorMessage: String?
    @State private var toastMessage: String?
    /// Message whose reactor list is on screen, by txId.
    @State private var reactionsSheetTarget: ReactionsSheetTarget?
    /// Mirrors `ChatDetailView.toastStyle` - the Nextcloud upload-failure toast renders as an
    /// error, everything else keeps the success look the modifier previously hardcoded.
    @State private var toastStyle: ToastStyle = .success
    @State private var toastToken = UUID()
    // Plain @State (not @FocusState) - ComposerTextView takes a normal `Binding<Bool>` for focus
    // itself (matching 1:1's identical `isMessageFocused`), it doesn't use the
    // `.focused()` modifier that @FocusState's own binding type is specifically for.
    @State private var isComposerFocused = false
    @State private var scrollViewReference = ScrollViewReference()
    @Environment(\.dismiss) private var dismiss

    /// Tap-a-reply-quote-to-jump-to-original - mirrors `ChatDetailView`'s
    /// identical pair. `pendingJumpToTxId` is set from inside a message row (no `ScrollViewProxy`
    /// in scope there) and consumed by an `.onChange` inside the `ScrollViewReader` closure, which
    /// does have the proxy.
    @State private var pendingJumpToTxId: String?
    /// Which message (if any) currently has its double-tap quick-reaction bar open - mirrors 1:1
    /// chat's identical `ChatDetailView.activeQuickReactionMessageId`.
    @State private var activeQuickReactionMessageId: UUID?
    /// This screen, to `GroupChatService`: only it closes the group it opened.
    @State private var viewerId = UUID()
    /// The message whose full emoji picker is open. Owned by the SCREEN, not by the reaction bar.
    @State private var emojiPickerTarget: IdentifiedTxId?
    @State private var highlightedMessageID: UUID?

    /// Scroll-to-bottom floating button, matching 1:1's identical debounced-visibility
    /// pattern - shown once the bottom of the thread scrolls out of view.
    @State private var isBottomAnchorVisible = true
    @State private var bottomAnchorVisibilityWorkItem: DispatchWorkItem?

    /// Guards the initial scroll-to-bottom settle: the ScrollView is kept hidden (`opacity`) and
    /// `.onChange(of: messages.count)`'s own scroll is suppressed until this flips true, so a
    /// group history that loads in multiple async batches on cold open can't have its
    /// scroll-to-bottom calls race/interrupt each other and leave the thread resting somewhere
    /// other than the bottom (see `positionInitialViewport`).
    @State private var initialViewportPositioned = false
    /// Mirrors 1:1's identical flag: `displayedMessages` returns [] until this flips true in
    /// `.onAppear`, so the FIRST render pass is an empty list (content size ~0) and the whole
    /// window then fills in ONE update. `.defaultScrollAnchor(.bottom)` pins the bottom natively on
    /// that single 0->N content-size change (its designed behavior, and why 1:1 opens correctly) -
    /// versus rendering everything on the first pass, where the anchor + imperative scrolls race
    /// the LazyVStack's still-estimated row heights and the viewport lands in empty space.
    @State private var initialLayoutReady = false
    /// Bounded render window over the full in-memory history, mirroring 1:1's `displayedMessages`.
    /// Rendering the ENTIRE history in the LazyVStack made `.defaultScrollAnchor(.bottom)` re-resolve
    /// the resting offset against a large, momentarily-wrong estimated content height on every
    /// re-render (each keystroke/reply/reaction), snapping the viewport up. 0 = use the initial
    /// window; grows by a page when the user scrolls to the oldest rendered message.
    @State private var loadedGroupMessageCount = 0
    private let groupMessagePageSize = 40
    /// True only for the brief window while older history is being prepended (scroll-up load) -
    /// the ONE case that still needs `.defaultScrollAnchor(.bottom)`'s auto-pinning. At all other
    /// times after the initial open the anchor is `.top` (inert), because a standing `.bottom`
    /// anchor re-resolves the offset on every tiny compose-bar size change (fee label appearing,
    /// per-keystroke field re-measure), producing random upward jumps while typing. Explicit
    /// scrolls (open positioning, new-message scrollToBottom, keyboard pin) own bottom-pinning.
    @State private var isGrowingHistoryWindow = false

    /// Ticks once a minute while the thread is open, purely so expiring system lines disappear
    /// on their own rather than on the next unrelated redraw.
    @State private var systemLineClock = Date()

    // Avatar menu destinations - "View Profile"/"Open Chat"/"Pay in Kaspa" for a tapped member,
    // the same avatarButton pattern as 1:1.
    @State private var openContact: Contact?
    @State private var openContactInPaymentMode = false
    @State private var profileContact: Contact?

    @State private var photoPickerItem: PhotosPickerItem?
    /// The photo / voice note was sent "via Nextcloud" from the "+" panel; everything else goes
    /// on chain. Mirrors ChatDetailView.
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
    /// error and the choices (audit 2026-12-10-5 M10).
    @State private var nextcloudVoiceFailure: String?
    /// That note's upload is running.
    @State private var isUploadingVoice = false
    @State private var showPhotoPicker = false
    @State private var showCamera = false
    /// Camera or microphone access is off: `mediaAccessAlert` explains it and opens Settings.
    @State private var deniedMediaAccess: MediaAccess?
    @State private var pendingPhotoImage: UIImage?
    /// The exact bytes the pending photo was attached from (picker/camera/paste), kept so
    /// a photo sent via Nextcloud can upload the untouched original (HEIC/PNG/JPEG, full
    /// resolution) instead of a re-encode of the decoded UIImage. Cleared with the pending
    /// photo - mirrors `ChatDetailView.pendingPhotoOriginalData` exactly.
    @State private var pendingPhotoOriginalData: Data?
    @State private var isSendingPhoto = false
    /// The pending photo or video's Nextcloud upload, running while it waits in the composer.
    /// Mirrors `ChatDetailView.nextcloudStaged`.
    @State private var nextcloudStaged: NextcloudStagedMedia?
    @State private var nextcloudUploadTask: Task<Void, Never>?
    @State private var showNextcloudPicker = false
    /// The composer's + panel (`PanelMenuOverlay` draws it). Held, not observed.
    @State private var plusPanel = PanelMenu()
    /// The sender whose avatar was tapped; non-nil shows `senderChoices` in the panel.
    @State private var senderSheetTarget: SenderSheetTarget?
    private struct SenderSheetTarget: Identifiable {
        let address: String
        let isOwnMessage: Bool
        var id: String { address }
    }
    /// With a Nextcloud server linked, the "+" panel's Camera / Photo / Voice Message rows ask
    /// on chain or via Nextcloud, and File appears. Mirrors 1:1 chat's `ChatDetailView`.
    @ObservedObject private var nextcloudService = NextcloudService.shared
    @StateObject private var recorder = VoiceNoteRecorder()

    /// Nextcloud-uploaded voice notes aren't payload-bound - only the server carries them - so
    /// a "Record via Nextcloud" note runs to the app-wide Nextcloud ceiling, mirroring
    /// `ChatDetailView.effectiveMaxRecordingDuration`.
    private var effectiveMaxRecordingDuration: TimeInterval {
        // On chain: up to 1:50, as parts of at most 9.8 s (`VoiceNotePolicy.group`).
        voiceViaNextcloud ? ComposerMediaLimits.nextcloudVoiceSeconds : VoiceNoteRecorder.maxOnChainDuration
    }

    private var photoViaNextcloud: Bool { nextcloudPhotoRequested && nextcloudService.isConnected }
    private var voiceViaNextcloud: Bool { nextcloudVoiceRequested && nextcloudService.isConnected }

    /// `@mention` inline autocomplete - see `GroupMentionCodec`'s doc comment for the wire
    /// format. `mentionQuery` is the text typed after an unclosed "@" at the cursor (reported by
    /// `ComposerTextView.onMentionQuery`), driving `mentionSuggestions`'s visibility/filtering;
    /// nil means the cursor isn't currently in a mention context.
    @State private var mentionQuery: String?
    @State private var mentionInsertionRequest: ComposerTextView.TextInsertionRequest?
    /// Widest row's measured width in the current `mentionSuggestions` list - see that view's doc
    /// comment for why this is measured explicitly rather than relying on child views to just not
    /// ask for more width than they need.
    @State private var mentionListWidth: CGFloat?

    // Live "fee: N KAS" preview above the composer - matches 1:1's identical bubble.
    @State private var feeEstimateSompi: UInt64?
    @State private var isEstimatingFee = false
    @State private var feeEstimateLength: Int?
    @State private var feeEstimateTask: Task<Void, Never>?
    /// User-set fee, from tapping the fee pill - see ChatDetailView.feeOverrideSompi's doc comment.
    @State private var feeOverrideSompi: UInt64?
    @State private var showFeeTooHigh = false
    @State private var pendingHighFeeSompi: UInt64?
    /// The Network Fee panel under the composer, the keyboard's size (owner, 2026-12-08, as in a 1:1 chat): the speeds and
    /// Edit for a text's, a voice note's or an on-chain photo's fee.
    @State private var showFeePanel = false
    @State private var feePanelEditing = false
    @State private var messageFeeTier: WithdrawFeeTier = .normal
    /// The text's fee as estimated with no fee of its own: what Fast and Priority multiply.
    @State private var messageBaseFeeSompi: UInt64?
    /// A voice note's speed: every part pays its own fee times this.
    @State private var voiceFeeScale: Double = 1
    /// A text's speed, priced from the sealed message when it goes (audit 2026-12-08 M6); a typed fee is `feeOverrideSompi`.
    @State private var textFeeScale: Double = 1
    /// A speed waiting for "Use a High Fee?": a voice note's or photo's past 1 KAS, a text's past 0.01 KAS (M4).
    @State private var pendingHighScale: Double?
    /// The text fee already said yes to: Send doesn't ask again (audit 2026-12-08-3 M1). The question came from Send:
    /// "Use It" sends.
    @State private var acceptedTextScale: Double?
    /// The text Send was tapped with while a speed's estimate was still being worked out: it goes once the estimate is
    /// in, so "Use a High Fee?" is asked about the real fee (audit 2026-12-08-6 M2, as 1:1's).
    @State private var sendAfterEstimateText: String?
    @State private var highFeeFromSend = false

    /// No speed names what's set (a typed fee, Edit spread over parts): none is lit (audit 2026-12-08-3 L6).
    private var feeIsCustom: Bool {
        let scale = photoFeeIsAdjustable ? photoFeeScale : (isVoiceNoteActive ? voiceFeeScale : (feeOverrideSompi == nil ? textFeeScale : 0))
        return !WithdrawFeeTier.allCases.contains { abs(Double($0.multiplier) - scale) < 0.001 }
    }
    /// What the fee panel found when it opened: Cancel puts it back (L3).
    @State private var feePanelSnapshot: (tier: WithdrawFeeTier, override: UInt64?, text: Double, voice: Double, photo: Double)?
    /// The on-chain photo's quality (asked as soon as it's picked) and speed, shown in pills over it.
    @State private var pendingPhotoTier: PhotoTier?
    @State private var photoFeeScale: Double = 1
    @State private var sendAfterQuality = false
    @State private var feeEditorText = ""

    /// Send on an on-chain photo: High / Medium / Low (`PhotoQualitySheet`, `PhotoTier` with the
    /// group budgets - the `gcomm` payload carries the photo's frame as hex).
    @State private var showPhotoQualitySheet = false
    @State private var photoTierData: [PhotoTier: Data] = [:]
    @State private var photoTierImageID: ObjectIdentifier?
    /// No quality could be made: the fee pill says so instead of waiting forever (audit 2026-12-10-6 B8).
    @State private var photoTierFailed = false
    @State private var photoTierTask: Task<Void, Never>?

    private var myAddress: String? { walletManager.currentWallet?.publicAddress }

    private func emojiPickerSheet(targetTxId: String) -> some View {
        EmojiReactionPicker { emoji in
            toggleGroupReaction(targetTxId: targetTxId, emoji: emoji)
        }
    }

    /// Adds the reaction, or removes it when it is the one already on this message from us -
    /// the same toggle the quick bar performs.
    private func toggleGroupReaction(targetTxId: String, emoji: String) {
        let reactions: [GroupStore.ReactionSnapshot] =
            groupChatService.reactionsByGroupId[group.id]?[targetTxId] ?? []
        let mine = reactions.first { $0.reactorAddress == myAddress }
        let action = mine?.emoji == emoji ? "remove" : "add"
        Task {
            try? await groupChatService.sendGroupReaction(
                targetTxId: targetTxId,
                groupId: group.id,
                emoji: emoji,
                action: action
            )
        }
    }

    /// Zero-balance compose gate - same trigger as 1:1 chat (confirmed 0 KAS only, never on an
    /// unknown/still-loading balance). See `WalletManager.hasConfirmedZeroChattingBalance`.
    private var isChattingBalanceZero: Bool {
        walletManager.hasConfirmedZeroChattingBalance
    }

    /// Cheap fingerprint of everything `messages` derives from.
    ///
    /// O(1) over the raw array: no allocation, no comparator, no Calendar, and no walk. Computing
    /// this per body evaluation costs a fraction of what rebuilding the pipeline does, and it is
    /// what lets the pipeline be skipped when nothing it depends on actually moved - which, while
    /// you are typing, is every single keystroke. The previous shape hashed every message in the
    /// thread on every body pass, which on a long group thread was itself the per-keystroke cost
    /// it existed to avoid.
    ///
    /// The array is append-only in chronological order, so an append moves the count and the
    /// tail. Deliberately includes the tail's deliveryStatus and the newest pending message's
    /// status: a message going pending -> sent mutates an element without changing the count,
    /// and a key that missed it would freeze the checkmarks. Pending messages sit at the tail
    /// (they are appended as you send), so only the last few elements are searched for one -
    /// a bounded scan, where searching the whole thread would be the walk this replaces.
    private var messagesFingerprint: Int {
        var hasher = Hasher()
        let raw = groupChatService.groupMessages[group.id] ?? []
        hasher.combine(raw.count)
        if let last = raw.last {
            hasher.combine(last.txId)
            hasher.combine(last.blockTime)
            hasher.combine(last.deliveryStatus)
        }
        if let pending = raw.suffix(16).last(where: { $0.deliveryStatus != .sent }) {
            hasher.combine(pending.txId)
            hasher.combine(pending.deliveryStatus)
        }
        // A long voice note's parts settle one by one, not only at the tail.
        for message in raw.suffix(VoicePartTag.maxParts * 2) where message.deliveryStatus != .sent {
            hasher.combine(message.txId)
            hasher.combine(message.deliveryStatus)
        }
        hasher.combine(groupChatService.hiddenMemberAddresses(for: group.id).count)
        hasher.combine(systemLineClock)
        return hasher.finalize()
    }

    /// The thread as the view reads it: `computedMessages`, cached by `rebuildTimelineIfNeeded`.
    /// It was the computed property itself, and `body` reads it through `onChange(of:
    /// messages.count)`, the row appear handlers and `displayedMessages` - so every body pass (a
    /// keystroke, any service publish) filtered and sorted the whole group history, several
    /// times over. Now that happens only when `timelineCacheKey` moves.
    @State private var cachedMessages: [GroupMessage] = []
    /// Long voice notes' parts (MESSAGING.md, "Long voice notes (multi-part)"), keyed by
    /// (group, sender, voicePart.id): each note shows as one row, its earliest part; the other
    /// parts are left out of `cachedMessages`.
    @State private var cachedVoiceGroups = VoicePartGrouping.Result<GroupMessage>()
    /// `cachedMessages` by txId, for reply quotes: built on the first quote drawn after a change
    /// (audit 2026-12-10-3 M2). A box, so filling it from `body` changes no state.
    private final class ReplyOriginalIndex {
        var byTxId: [String: GroupMessage] = [:]
        var isStale = true
        /// Originals already asked of the store (`GroupChatService.loadStoredOriginal`).
        var storeLookups = Set<String>()
    }
    @State private var replyOriginalIndex = ReplyOriginalIndex()
    /// Moves when a quoted original was found in the store, to draw its quote again.
    @State private var replyOriginalStoreTick = 0

    private var messages: [GroupMessage] { cachedMessages }
    @State private var arrivals = ChatArrivals()

    private var computedMessages: [GroupMessage] {
        let hidden = groupChatService.hiddenMemberAddresses(for: group.id)
        // `systemLineClock` is only read so this recomputes on the minute tick below - without
        // it a membership line inserted while you are looking at the thread would sit there
        // until something else happened to invalidate the view.
        let now = systemLineClock
        return (groupChatService.groupMessages[group.id] ?? [])
            .filter { message in
                // Membership/rename/photo lines are news only while they are recent.
                if GroupChatService.isExpiredSystemMessage(message, now: now) { return false }
                guard let sender = message.senderAddress else { return true }
                return !hidden.contains(sender)
            }
            .sorted { $0.timestamp < $1.timestamp }
    }

    /// Newest slice of `messages` actually rendered. A bounded window keeps the LazyVStack's content
    /// height stable across re-renders so `.defaultScrollAnchor(.bottom)` doesn't snap the viewport
    /// up on typing/reply/react (see `loadedGroupMessageCount`). The newest message is always in the
    /// window, so "open pinned to bottom" and "new message scrolls to bottom" are unaffected; older
    /// history loads as the window grows on scroll-up, and `.bottom` keeps the bottom pinned as those
    /// older rows prepend, so growing never jumps either.
    private var displayedMessages: [GroupMessage] {
        renderWindow(of: messages)
    }

    private func renderWindow(of all: [GroupMessage]) -> [GroupMessage] {
        guard initialLayoutReady else { return [] }
        let window = loadedGroupMessageCount <= 0 ? groupMessagePageSize * 3 : loadedGroupMessageCount
        guard all.count > window else { return all }
        return Array(all.suffix(window))
    }


    private enum GroupTimelineItem: Identifiable {
        case daySeparator(Date)
        case message(GroupMessage)

        /// A value, not a string, as `ChatTimelineItem.ID` (audit 2026-11-27 C10).
        var id: ChatTimelineItem.ID {
            switch self {
            case .daySeparator(let day):
                return .day(Int(day.timeIntervalSince1970))
            case .message(let message):
                return .message(message.id)
            }
        }
    }

    /// Day-separator grouping, mirroring `ChatTimelineLayout` - not shared with it directly since
    /// that's typed to `[ChatMessage]`, not `[GroupMessage]`.
    /// Rebuilt on every body evaluation - a keystroke in the composer, a reaction landing, an
    /// incoming message - so what it costs per message is what the whole thread costs per frame.
    ///
    /// It used to call `Calendar.startOfDay` AND `isDate(_:inSameDayAs:)` for EVERY message,
    /// every time. Calendar arithmetic is not cheap (timezone and DST resolution per call), and
    /// a few hundred messages meant a few hundred of them per frame while typing.
    ///
    /// Messages are in ascending order, so the day only has to be resolved when one falls outside
    /// the current day's half-open range: O(distinct days) Calendar calls instead of O(messages),
    /// which for a normal thread is one or two per frame rather than hundreds. Same output.
    /// The rendered timeline, rebuilt only when its inputs actually change.
    ///
    /// It used to be a computed property, so a keystroke in the composer re-ran the whole
    /// pipeline: filter every message in the group, SORT every message in the group, then walk
    /// the window building day separators - all on the main thread, between one character and the
    /// next. Now `body` reads cached state and the rebuild is driven by `messagesFingerprint`.
    @State private var cachedTimelineItems: [GroupTimelineItem] = []
    @State private var cachedTimelineKey: TimelineCacheKey?

    private struct TimelineCacheKey: Equatable {
        let fingerprint: Int
        let window: Int
        let ready: Bool
    }

    private var timelineCacheKey: TimelineCacheKey {
        TimelineCacheKey(
            fingerprint: messagesFingerprint,
            window: loadedGroupMessageCount,
            ready: initialLayoutReady
        )
    }

    private func rebuildTimelineIfNeeded() {
        let key = timelineCacheKey
        guard key != cachedTimelineKey else { return }
        let contentMoved = cachedTimelineKey?.fingerprint != key.fingerprint
        cachedTimelineKey = key
        // Filtered and sorted once here, then read by everything else from the cache. A page
        // loaded at the top (the window grew, the content didn't) only re-slices it: it used to
        // filter and sort the whole history again for every page (audit 2026-11-27 C3).
        if contentMoved {
            let visible = computedMessages
            let voiceGroups = VoicePartGrouping.group(visible)
            cachedVoiceGroups = voiceGroups
            cachedMessages = voiceGroups.hiddenIds.isEmpty ? visible : visible.filter { !voiceGroups.hiddenIds.contains($0.id) }
            replyOriginalIndex.isStale = true
        }
        cachedTimelineItems = buildTimelineItems(from: renderWindow(of: cachedMessages))
    }

    private func buildTimelineItems(from displayed: [GroupMessage]) -> [GroupTimelineItem] {
        var items: [GroupTimelineItem] = []
        items.reserveCapacity(displayed.count + 8)
        let calendar = Calendar.autoupdatingCurrent
        var currentDayStart: Date?
        var currentDayEnd: Date?
        for message in displayed {
            let timestamp = message.timestamp
            if let start = currentDayStart, let end = currentDayEnd, timestamp >= start, timestamp < end {
                items.append(.message(message))
                continue
            }
            let dayStart = calendar.startOfDay(for: timestamp)
            // `date(byAdding:)` rather than +86400: a DST day is 23 or 25 hours long, and the
            // half-open range has to match the calendar's own idea of the boundary.
            let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
            currentDayStart = dayStart
            currentDayEnd = dayEnd
            items.append(.daySeparator(dayStart))
            items.append(.message(message))
        }
        return items
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    ScrollViewIntrospector { scrollView in
                        if scrollViewReference.scrollView !== scrollView {
                            scrollViewReference.scrollView = scrollView
                        }
                    }
                    .frame(height: 0)
                    .allowsHitTesting(false)

                    LazyVStack(alignment: .leading, spacing: 8) {
                        // Landing marker for the header's "jump to the first message" tap. A
                        // plain marker with no onAppear side effects, unlike 1:1's identically
                        // named anchor, which also drives that thread's top pagination.
                        Color.clear
                            .frame(height: 1)
                            .id("top_anchor")
                        let _ = arrivals.see(messages.suffix(12).map { ($0.txId, !$0.isOutgoing && $0.senderAddress != GroupChatService.systemSender) })
                        ForEach(cachedTimelineItems) { item in
                            switch item {
                            case .daySeparator(let day):
                                daySeparator(day)
                            case .message(let message):
                                if message.senderAddress == GroupChatService.systemSender {
                                    // iMessage-style membership line — centered, no bubble/avatar,
                                    // each address as that person's current name.
                                    Text(verbatim: GroupSystemLine.display(message.content) { contactsManager.displayName(for: $0) })
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .multilineTextAlignment(.center)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 4)
                                        .id(message.id)
                                } else {
                                groupMessageRow(message)
                                    .sentFlight(id: message.txId, time: Int64(message.timestamp.timeIntervalSince1970 * 1000), isOutgoing: message.isOutgoing, arrivals: arrivals)
                                    .id(message.id)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12)
                                            .fill(highlightedMessageID == message.id ? Color.accentColor.opacity(0.18) : Color.clear)
                                    )
                                    .onAppear {
                                        // Reached the oldest rendered message - grow the window so
                                        // older history loads on scroll-up. `.defaultScrollAnchor(.bottom)`
                                        // keeps the bottom pinned as the older rows prepend, so no jump.
                                        // Gated on initialViewportPositioned (mirroring 1:1's prefetch
                                        // gate): during the initial layout pass the LazyVStack briefly
                                        // realizes the TOP rows before the viewport is scrolled to the
                                        // bottom, and growing the window then cascades (each growth
                                        // re-triggers this) and fights the initial scroll-to-bottom,
                                        // leaving the thread open scrolled to the top.
                                        if initialViewportPositioned,
                                           message.id == displayedMessages.first?.id,
                                           displayedMessages.count < messages.count {
                                            // Re-arm the bottom anchor just for the prepend so the
                                            // viewport stays pinned while older rows load, then
                                            // drop back to the inert .top anchor.
                                            isGrowingHistoryWindow = true
                                            loadedGroupMessageCount = min(displayedMessages.count + groupMessagePageSize, messages.count)
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                                isGrowingHistoryWindow = false
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        // Debounced rather than setting `isBottomAnchorVisible` directly: this 1pt marker can appear/disappear rapidly
                        // during a fast scroll/fling right at the lazy-loaded viewport edge.
                        Color.clear
                            .frame(height: 1)
                            .id("bottom_anchor")
                            .onAppear {
                                bottomAnchorVisibilityWorkItem?.cancel()
                                let workItem = DispatchWorkItem { isBottomAnchorVisible = true }
                                bottomAnchorVisibilityWorkItem = workItem
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: workItem)
                            }
                            .onDisappear {
                                bottomAnchorVisibilityWorkItem?.cancel()
                                let workItem = DispatchWorkItem { isBottomAnchorVisible = false }
                                bottomAnchorVisibilityWorkItem = workItem
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: workItem)
                            }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }
                .defaultScrollAnchorCompat(!initialViewportPositioned || isGrowingHistoryWindow ? .bottom : .top)
                .opacity(initialViewportPositioned ? 1 : 0)
                .onChange(of: pendingJumpToTxId) { txId in
                    guard let txId else { return }
                    jumpToReplyOriginal(txId: txId, using: proxy)
                    pendingJumpToTxId = nil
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
                .simultaneousGesture(
                    // Tapping anywhere in the message list dismisses whichever bubble's
                    // quick-reaction bar is open - mirrors 1:1 chat's identical gesture.
                    TapGesture().onEnded {
                        if activeQuickReactionMessageId != nil {
                            activeQuickReactionMessageId = nil
                        }
                    }
                )
                .onChange(of: messages.count) { _ in
                    // Not yet revealed (e.g. the async-decrypted messages just arrived after an
                    // empty first appear) - do the initial bottom-positioning now that content
                    // exists, then reveal. This is what prevents the black-screen-until-swipe.
                    guard initialViewportPositioned else {
                        positionInitialViewport(using: proxy)
                        return
                    }
                    // Only auto-scroll for the user's OWN new message, or when they're already at the
                    // bottom. Previously this scrolled unconditionally on any count change, yanking the
                    // user away from older messages they were reading whenever a new message arrived.
                    // Matches 1:1 chat's gated behavior.
                    if let last = messages.last, last.isOutgoing, last.txId.hasPrefix("pending_") {
                        landNearBottomIfFar(using: proxy)
                        SendFlight.shared.land { scrollToBottom(using: proxy, animated: true) }
                    } else if messages.last?.isOutgoing == true || isBottomAnchorVisible {
                        let scroll = { scrollToBottom(using: proxy, animated: true) }
                        if arrivals.hasNew { SendFlight.shared.arrive(otherwise: scroll) } else { scroll() }
                    }
                    // Reactive read-marking, same as ChatDetailView: a notification tap can
                    // open this group before its messages have loaded (cold start /
                    // mid-catch-up), making the one-shot .task mark a no-op and leaving the
                    // badge stuck. Message arrivals are exactly when unread can bump.
                    // DEBOUNCED: catch-up sync delivers messages one by one - marking read per
                    // arrival (badge update + delivered-notification sweep each time) stormed
                    // the main thread on resume. One mark after the burst quiets down.
                    // Only while K is in front (audit 2026-11-29): with Notification Center,
                    // Control Center or the app switcher up, or K in the background, a new
                    // message lost its unread and notification unseen. didBecomeActive below
                    // marks it once K is in front again.
                    if currentGroupUnreadCount > 0, !reactiveReadMarkPending,
                       UIApplication.shared.applicationState == .active {
                        reactiveReadMarkPending = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            reactiveReadMarkPending = false
                            if currentGroupUnreadCount > 0,
                               UIApplication.shared.applicationState == .active {
                                groupChatService.markGroupAsRead(group.id)
                            }
                        }
                    }
                }
                .onChange(of: isComposerFocused) { focused in
                    if focused {
                        pinToBottomThroughKeyboardTransition()
                        // Final correction once the keyboard has fully settled: the UIKit offset
                        // math in the pin uses contentSize, which can still contain ESTIMATED row
                        // heights shortly after open - overshooting and scrolling the messages out
                        // of view. Landing on the bottom anchor via SwiftUI resolves the TRUE
                        // bottom against realized layout, so the thread ends exactly at the latest
                        // message regardless of estimates. Cross-version safe.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            if isComposerFocused {
                                scrollToBottom(using: proxy, animated: false)
                            }
                        }
                    }
                }
                .onAppear {
                    // Flip AFTER the first (empty-list) render pass has been described: the flag
                    // change triggers the single fill update the bottom anchor pins against.
                    initialLayoutReady = true
                    positionInitialViewport(using: proxy)
                    // Fallback: a genuinely-empty group (or one whose decrypt never triggers a
                    // count change) would otherwise stay hidden forever - reveal it after a beat.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        if !initialViewportPositioned { initialViewportPositioned = true }
                    }
                }
                .onChange(of: initialLayoutReady) { _ in
                    positionInitialViewport(using: proxy)
                }
                // The header rides above the list as a pinned inset, not as a toolbar item: a
                // 46pt photo over a name capsule is far taller than a principal item is given,
                // which is what kept the group header cramped to a 28pt thumbnail while 1:1
                // showed a proper one. Same mechanism, same measurements as ChatDetailView.
                .safeAreaInset(edge: .top, spacing: 0) {
                    // Photo and name open Group Info; the space either side jumps to the
                    // first message.
                    VStack(spacing: 0) {
                    groupTitleChip
                    .chatHeaderTapBand(
                        onChip: { showInfo = true },
                        onBand: { jumpToGroupStart(using: proxy) }
                    )
                        // Reaches up into the navigation bar's row so the photo sits level with
                        // the back button. Bounded at -52 for the same reason as 1:1: the inset
                        // is measured from BELOW the safe area, so it can never reach the notch.
                        .padding(.top, -52)
                        .padding(.bottom, 2)
                        // Nothing on the Chatting Address: the banner under the header, as in 1:1
                        // (owner, 2026-12-05); it stays while its Buy flow is open
                        if isChattingBalanceZero || buyKaspaFlow.isOpen || fundingQR.isOpen {
                            ChatFundingBanner()
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .animation(.easeInOut(duration: 0.25), value: isChattingBalanceZero)
                }
                // Host the compose bar as a real safeAreaInset ON the ScrollView (the mechanism
                // SwiftUI itself uses for keyboard avoidance), rather than as a sibling below the
                // ScrollView in the outer VStack. On iOS 18 the sibling layout let SwiftUI animate
                // the whole container's safe-area inset, producing the keyboard/screen shake - this
                // matches 1:1 chat's ChatDetailView fix exactly.
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        bottomComposeArea
                            .disabled(isChattingBalanceZero)
                            .allowsHitTesting(!isChattingBalanceZero)
                            .grayscale(isChattingBalanceZero ? 1 : 0)
                            .opacity(isChattingBalanceZero ? 0.45 : 1)
                        if showFeePanel {
                            feePanel
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .animation(.easeInOut(duration: 0.25), value: isChattingBalanceZero)
                    .animation(.spring(response: 0.35, dampingFraction: 0.9), value: showFeePanel)
                }

                if !isBottomAnchorVisible && !showFeePanel {
                    Button {
                        Haptics.impact(.light)
                        scrollToBottom(using: proxy, animated: true)
                    } label: {
                        Circle()
                            .fill(.regularMaterial)
                            .overlay(
                                Circle().stroke(KPalette.hairline, lineWidth: 0.8)
                            )
                            .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
                            .frame(width: 36, height: 36)
                            .overlay(
                                Image(systemName: "chevron.down")
                                    .font(.scaled(size: 14, weight: .semibold))
                                    .foregroundColor(.primary)
                            )
                    }
                    .accessibilityLabel(AppLocalization.string("Go to the newest message"))  // (audit 2026-12-10-3 L11)
                    .padding(.trailing, 12)
                    // Clear the compose bar (now hosted in the ScrollView's bottom safeAreaInset, so
                    // this button's ZStack extends down behind it): ~76pt for the composer, plus an
                    // allowance when the reply banner + mention row are stacked above it too.
                    .padding(.bottom, 76 + (groupChatService.reply(in: group.id) != nil ? 60 : 0))
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    .animation(.easeInOut(duration: 0.2), value: isBottomAnchorVisible)
                    .animation(.easeInOut(duration: 0.2), value: groupChatService.reply(in: group.id) != nil)
                }
                }
            }
        }
        // Empty: the pinned header carries the name, and a duplicate inline title underneath it
        // would be the same text twice.
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // No info button: tapping the header opens Group Info, exactly as it does in a 1:1 chat.
            // The bell (owner, 2026-11-24): Silence or Unsilence this group, the Chats list's swipe.
            if !isSelectingMessages {
                ToolbarItem(placement: .navigationBarTrailing) {
                    let silent = groupChatService.silentNotifications(for: group.id)
                    Button {
                        groupChatService.setSilentNotifications(!silent, for: group.id)
                        Haptics.selection()
                        showToast(AppLocalization.string(silent ? "Notifications on." : "Group silenced."), style: .success)
                    } label: {
                        Image(systemName: silent ? "bell.slash" : "bell.fill")
                    }
                    .accessibilityLabel(Text(silent ? "Notifications off" : "Notifications on"))
                    .accessibilityHint(Text(silent ? "Unsilence" : "Silence"))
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
        // the app's panel, never a system alert, as 1:1's (audit 2026-12-10-6 UI4)
        .panelQuestion(deleteMessagesAlertTitle,
                       note: "This only deletes the message from this device - other members still have their own copy, and the encrypted transaction remains permanently on the Kaspa blockchain, visible to anyone but unreadable without your keys. This cannot be undone.",
                       isPresented: $showDeleteMessagesConfirmation, choices: [
            .init(title: "Delete", icon: "trash", isDestructive: true) { deleteSelectedMessages() },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ])
        // Body extracted to a method with an explicit return type: inline, the nested
        // optional-chained dictionary lookup inside a closure inside this already-long modifier
        // chain pushed the type checker past its budget and it failed the whole expression.
        .panelQuestion(pendingPhotoIsGIF ? "GIF Quality" : "Photo Quality", note: "", isPresented: $showPhotoQualitySheet,
                       // each at the speed picked (audit 2026-12-08 L6)
                       choices: PhotoQualitySheet.choices(fees: photoTierFees.mapValues { FeeSpeed.scaled($0, photoFeeScale) }) { photoQualityPicked($0) })
        .panelQuestion(senderPanelTitle, note: senderSheetTarget?.address ?? "", isPresented: senderPanelShown,
                       choices: senderChoices(for: senderSheetTarget))
        // a route elsewhere closes these (audit 2026-12-08-5 L13)
        // User Info and the Photos picker too (audit 2026-12-10-2 M6)
        .closesOnRoute {
            emojiPickerTarget = nil; reactionsSheetTarget = nil; showInfo = false; showCamera = false; showNextcloudPicker = false
            profileContact = nil; showPhotoPicker = false
        }
        .sheet(item: $emojiPickerTarget) { target in
            emojiPickerSheet(targetTxId: target.id)
        }
        .sheet(item: $reactionsSheetTarget) { target in
            ReactionsSheet(
                entries: (groupChatService.reactionsByGroupId[group.id]?[target.txId] ?? [])
                    .map { ReactionsSheet.Entry(emoji: $0.emoji, reactorAddress: $0.reactorAddress) },
                myAddress: myAddress ?? "",
                displayName: { displayName(for: $0) },
                avatarURL: { _ in nil }
            )
        }
        .sheet(isPresented: $showInfo) {
            GroupChatInfoView(group: group, onDeleted: {
                dismiss()
                onDeleted?()
            })
        }
        .navigationDestination(isPresented: Binding(
            get: { openContact != nil },
            set: { if !$0 { openContact = nil } }
        )) {
            if let openContact {
                ChatDetailView(contact: openContact, startInPaymentMode: openContactInPaymentMode)
            } else {
                EmptyView()
            }
        }
        .sheet(isPresented: Binding(
            get: { profileContact != nil },
            set: { if !$0 { profileContact = nil } }
        )) {
            if let contact = profileContact {
                NavigationStack {
                    ChatInfoView(
                        contact: Binding(
                            get: { profileContact ?? contact },
                            set: { profileContact = $0 }
                        )
                    )
                }
            }
        }
        // Expired membership lines disappear on their own while the thread is open, and are
        // pruned from the store so they never accumulate.
        .task(id: group.id) {
            while !Task.isCancelled {
                // The thread is rebuilt only when a line actually ran out, and not while the app
                // isn't active (audit 2026-11-27): the bare minute tick redrew the whole thread
                // every minute, in the background too.
                if UIApplication.shared.applicationState == .active {
                    let anyExpired = (groupChatService.groupMessages[group.id] ?? [])
                        .contains { GroupChatService.isExpiredSystemMessage($0) }
                    if anyExpired {
                        groupChatService.pruneExpiredSystemMessages(for: group.id)
                        systemLineClock = Date()
                    }
                }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
        // Rebuilt here rather than in `body`: writing @State during a view update is undefined
        // behaviour, and the whole point of the cache is to stop doing work during updates.
        //
        // `task(id:)` rather than `onChange(of:)` + a separate first-run `task`, because the key
        // is three independent things - the messages fingerprint, the render window, the
        // layout-ready flag - and on a cold open all three move inside the same frame. An
        // onChange fired once per move, rebuilding the whole timeline two or three times in that
        // one frame (SwiftUI says so out loud: "action tried to update multiple times per
        // frame"), which is real main-thread work at the worst possible moment on a long history.
        // `task(id:)` cancels the pending run when the key moves again, so several changes in a
        // frame collapse into a single rebuild against the final key. It also subsumes the
        // first-run `task`, since it runs on appear as well.
        //
        // The rebuild lands a turn later than it used to. Nothing waits on it: the open-position
        // path guards on `displayedMessages` and is re-invoked by its own onChange, and
        // `scrollToBottom` carries a retry for exactly this kind of timing.
        .task(id: timelineCacheKey) { rebuildTimelineIfNeeded() }
        .task {
            // What was typed here last time, exactly as 1:1 chats do.
            draftOwnerAddress = walletManager.currentWallet?.publicAddress.lowercased()
            if draft.isEmpty {
                let saved = chatService.draft(for: "group:\(group.id)")
                if !saved.isEmpty { draft = saved }
            }
            groupChatService.loadMessages(for: group.id)
            groupChatService.enterGroup(group.id, viewer: viewerId)
            groupChatService.markGroupAsRead(group.id)
        }
        // What arrived while K wasn't in front is read once it is, if this group is still the
        // one open (audit 2026-11-29).
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            guard groupChatService.activeGroupId == group.id, currentGroupUnreadCount > 0 else { return }
            groupChatService.markGroupAsRead(group.id)
        }
        .onDisappear {
            draftSaver.cancel()
            // Only for the account it was typed in: after a switch it would land in the new
            // account's drafts (audit 2026-11-24 #16).
            if let draftOwnerAddress,
               draftOwnerAddress == walletManager.currentWallet?.publicAddress.lowercased() {
                chatService.setDraft(draft, for: "group:\(group.id)")
            }
            groupChatService.exitGroup(group.id, viewer: viewerId)
            // Leaving ends a recording, as in 1:1: the mic must not stay on behind another
            // screen, and the temp files go with it.
            recorder.cancel()
            feeEstimateSompi = nil
            // Voice-note playback is owned per bubble; the thread going away is what ends it.
            LazyAudioBubble.stopAllPlayback()
        }
        .onChange(of: recorder.state) { state in
            if case .failed(let message) = state {
                errorMessage = message
            }
            // the note it was about is gone (thrown away, sent, a new one) (M10)
            if state != .ready { nextcloudVoiceFailure = nil }
            // Stopped and encoded: the fee of the parts it will actually go as.
            if state == .ready, let sizes = recorder.readyPartSizes {
                var total: UInt64 = 0
                for rawBytes in sizes {
                    guard let fee = groupChatService.estimateGroupVoiceFee(rawBytes: rawBytes) else { return }
                    total &+= fee
                }
                feeEstimateSompi = total
            }
        }
        .overlay { PanelMenuOverlay(menu: plusPanel) }
        .toast(message: toastMessage, style: toastStyle)
        // the fee panel's watchers
        .onChange(of: isComposerFocused) { focused in
            if focused, showFeePanel { showFeePanel = false }
        }
        .onChange(of: feeEstimateSompi) { estimate in
            if feeOverrideSompi == nil, !isVoiceNoteActive, pendingPhotoImage == nil, let estimate { messageBaseFeeSompi = estimate }
        }
        // the estimate a waiting Send needed is in: it goes with the text it was tapped with, else quietly not (M2)
        .onChange(of: isEstimatingFee) { estimating in
            guard !estimating, let tapped = sendAfterEstimateText else { return }
            sendAfterEstimateText = nil
            guard draft.trimmingCharacters(in: .whitespacesAndNewlines) == tapped, textFeeScale > 1.0001 else { return }
            if feeEstimateSompi != nil {
                DispatchQueue.main.async { send() }
            } else {
                errorMessage = AppLocalization.string("Couldn't reach the network. Try again in a moment.")
            }
        }
        .onChange(of: isVoiceNoteActive) { _ in
            voiceFeeScale = 1
            textFeeScale = 1
            messageFeeTier = .normal
        }
        // the quality question gone without a pick: a later pick doesn't send at once (L3)
        .onChange(of: showPhotoQualitySheet) { shown in
            if !shown { DispatchQueue.main.async { sendAfterQuality = false } }
        }
        // a photo picked to go on chain: its quality now (owner, 2026-12-08)
        .onChange(of: pendingPhotoImage.map(ObjectIdentifier.init)) { id in
            if id != nil, !photoViaNextcloud { askPhotoQuality() }
        }
        // the app's panel, never a system alert (audit 2026-12-08-4 L28)
        .feeTooHighNotice(isPresented: $showFeeTooHigh)
        // a speed past the limit (audit 2026-12-08 M4)
        .highFeeQuestion(isPresented: pendingHighScale != nil,
                         note: KaspaUnit.label(String(format: AppLocalization.string("%@ KAS is much more than the network needs to send a message."), locale: AppLocalization.locale, formatKasExact(FeeSpeed.scaled(speedBaseSompi ?? 0, pendingHighScale ?? 1)))),
                         onUse: {
                             let fromSend = highFeeFromSend
                             highFeeFromSend = false
                             if let scale = pendingHighScale {
                                 setScale(scale)
                                 // a text's fee said yes to isn't asked about again, and from Send it goes (audit 2026-12-08-3 M1);
                                 // by its speed, so an estimate landing meanwhile doesn't ask again (2026-12-08-4 L30)
                                 if !photoFeeIsAdjustable, !isVoiceNoteActive { acceptedTextScale = scale }
                             }
                             pendingHighScale = nil
                             syncFeeTier()
                             if fromSend { DispatchQueue.main.async { send() } }
                         },
                         onCancel: {
                             highFeeFromSend = false
                             pendingHighScale = nil
                             syncFeeTier()
                         })
        .highFeeQuestion(isPresented: pendingHighFeeSompi != nil,
                         note: KaspaUnit.label(String(format: AppLocalization.string("%@ KAS is much more than the network needs to send a message."), locale: AppLocalization.locale, formatKasExact(pendingHighFeeSompi ?? 0))),
                         onUse: {
                             if let sompi = pendingHighFeeSompi { applyFeeOverride(sompi) }
                             pendingHighFeeSompi = nil
                             syncFeeTier()
                         },
                         onCancel: {
                             pendingHighFeeSompi = nil
                             syncFeeTier()
                         })
    }

    // MARK: - Compose bar

    /// Long-press > Edit on one of the user's own text bubbles: the composer takes the message's
    /// current text (mentions shown as names, as when typing) under an "Editing message" banner.
    private func beginEdit(_ message: GroupMessage) {
        groupChatService.startEditing(message)
        draft = GroupMentionCodec.decodeForDisplay(MessageReplyCodec.unwrappedText(message.content), members: group.members, resolveDisplayName: displayName(for:))
    }

    private func editBanner(for editing: GroupMessage) -> some View {
        let current = groupChatService.editsByGroupId[group.id]?[editing.txId].map { MessageEditCodec.apply($0.text, to: editing.content) } ?? editing.content
        return HStack(spacing: 8) {
            Image(systemName: "pencil")
                .font(.caption)
                .foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text("Editing message")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(.accentColor)
                Text(GroupMentionCodec.decodeForDisplay(MessageReplyCodec.previewText(for: MessageReplyCodec.unwrappedText(current)), members: group.members, resolveDisplayName: displayName(for:)))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                groupChatService.cancelEditing()
                draft = ""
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
    }

    private func replyBanner(for reply: GroupMessage) -> some View {
        let replyQuote = MessageReplyCodec.parse(reply.content)
        let previewText = replyQuote?.text ?? reply.content
        return HStack(spacing: 8) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .font(.caption)
                .foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text("Replying to \(replyDisplayName(for: reply.senderAddress ?? ""))")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(.accentColor)
                Text(GroupMentionCodec.decodeForDisplay(MessageReplyCodec.previewText(for: previewText), members: group.members, resolveDisplayName: displayName(for:)))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                groupChatService.cancelReply()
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
    }

    /// Everything that sits above the keyboard - error, reply banner, mention suggestions, and the
    /// compose bar - hosted together in the ScrollView's bottom `safeAreaInset` (see the body) so
    /// keyboard avoidance is driven by SwiftUI's own inset mechanism instead of animating the whole
    /// outer container (the iOS-18 shake fix, matching 1:1 chat).
    private var bottomComposeArea: some View {
        VStack(spacing: 0) {
            if let errorMessage {
                Text(verbatim: AppLocalization.string(errorMessage))
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(.horizontal)
            }
            if let editing = groupChatService.editing(in: group.id) {
                editBanner(for: editing)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            } else if let reply = groupChatService.reply(in: group.id) {
                replyBanner(for: reply)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }
            mentionSuggestions
            if let composerPaymentRequest, pendingPhotoImage == nil {
                ComposerPaymentRequestPreview(request: composerPaymentRequest, onRemove: removeComposerPaymentRequest)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, shouldShowFeeBubble ? 22 : 0)
            }
            composeBar
        }
    }

    private var composeBar: some View {
        ZStack(alignment: .topLeading) {
            Group {
                if let pendingPhotoImage {
                    photoPreviewRow(pendingPhotoImage)
                } else if isVoiceNoteActive {
                    recordingRow
                } else {
                    textRow
                }
            }

            if shouldShowFeeBubble {
                HStack(spacing: 6) {
                    if photoFeeIsAdjustable {
                        // the photo's quality and fee, each a tap to change (owner, 2026-12-08)
                        photoQualityPill
                        photoFeePill
                    } else {
                        feeBubble
                    }
                }
                .offset(x: 32, y: -26)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .onChange(of: recorder.elapsedSeconds) { elapsed in
            updateRecordingFeeEstimate(elapsedSeconds: elapsed)
        }
        .mediaAccessAlert($deniedMediaAccess)
        .fullScreenCover(isPresented: $showCamera) {
            CameraCaptureView(
                onCapture: { data in
                    showCamera = false
                    // downsampled, not the camera's full bitmap (audit 2026-12-10-3 M9)
                    guard let image = ChatImageAttachmentLoader.image(from: data) else {
                        nextcloudPhotoRequested = false
                        errorMessage = "Couldn't load that photo. Please try another."
                        return
                    }
                    isComposerFocused = false
                    pendingPhotoImage = image
                    pendingPhotoOriginalData = data
                    schedulePhotoFeeEstimate()
                    if photoViaNextcloud { startNextcloudPhotoUpload(for: image) }
                },
                onCancel: {
                    showCamera = false
                    nextcloudPhotoRequested = false
                },
                // Video mode only exists on "Take Photo via Nextcloud" - there is no on-chain
                // path that fits a video. Mirrors 1:1 chat exactly.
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

    // MARK: - Nextcloud staged media (uploads while it waits in the composer)

    /// A video picked or recorded "via Nextcloud" waits in the composer like a photo and starts
    /// uploading right away; it used to send on its own. Mirrors `ChatDetailView.stageNextcloudVideo`.
    private func stageNextcloudVideo(_ fileURL: URL) {
        errorMessage = nil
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
                    errorMessage = "Couldn't load that video. Please try another."
                }
                return
            }
            let thumbnail = await VideoThumbnail.image(for: fileURL)
            let filename = "video_\(Self.mediaTimestampFormatter.string(from: Date())).\(ext)"
            await MainActor.run {
                guard canAcceptImageAttachment else { return }
                isComposerFocused = false
                pendingPhotoImage = thumbnail ?? UIImage(systemName: "video.fill")
                pendingPhotoOriginalData = nil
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

    /// Uploads the staged media while it sits in the composer; send spins until the share link
    /// is back. A failed photo goes on chain when sent; a failed video is dropped. Mirrors
    /// `ChatDetailView.startNextcloudUpload`.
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
                await MainActor.run {
                    guard nextcloudStaged?.id == staged.id else { return }
                    nextcloudStaged?.phase = .ready(shareURL)
                }
            } catch {
                guard !Task.isCancelled else { return }
                AppLog.log("[GroupChatDetailView] Nextcloud %@ upload failed: %@",
                           kind == .video ? "video" : "photo", error.localizedDescription)
                await MainActor.run {
                    guard nextcloudStaged?.id == staged.id else { return }
                    if kind == .video {
                        clearPendingPhoto()
                        errorMessage = UserFacingError.message(for: error)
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

    /// Drops the pending photo or video and cancels its upload if one is running.
    private func clearPendingPhoto() {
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
        nextcloudPhotoRequested = false
        feeEstimateSompi = nil
    }

    /// Stages a picked file's share link in the composer instead of auto-sending — the user
    /// reviews it in the input bubble and taps send themselves. Mirrors
    /// `ChatDetailView.stageNextcloudLink`.
    private func stageNextcloudLink(_ url: URL) {
        errorMessage = nil
        draft = draft.isEmpty ? url.absoluteString : draft + " " + url.absoluteString
        isComposerFocused = true
    }

    private func takePhoto(viaNextcloud: Bool = false) {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            errorMessage = "Camera not available on this device."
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

    // MARK: - Fee estimation

    /// Show Fee Estimate covers text. A photo or voice message on chain costs enough more that
    /// its fee always shows.
    private var shouldShowFeeBubble: Bool {
        let setting = settingsViewModel.settings.showFeeEstimate
        // a photo's or a voice note's fee always shows, whatever the setting (owner, 2026-12-08)
        if isVoiceNoteActive || pendingPhotoImage != nil { return true }
        return setting && composerHasText
    }

    private var feeBubble: some View {
        Group {
            if isEstimatingFee {
                KaspaUnit.text("fee: -------- KAS")
            } else if let fee = isVoiceNoteActive ? scaledVoiceFeeSompi : (feeIsAdjustable ? panelFeeSompi : nil) ?? feeEstimateSompi {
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
            if voiceFeeIsAdjustable, !isEstimatingFee {
                openFeePanel()
                return
            }
            guard feeIsAdjustable, !isEstimatingFee, ((feeIsAdjustable ? feeOverrideSompi : nil) ?? feeEstimateSompi) != nil else { return }
            openFeePanel()
        }
    }

    // MARK: Fee panel (owner, 2026-12-08: as a 1:1 chat's)

    private func openFeePanel() {
        feePanelSnapshot = (messageFeeTier, feeOverrideSompi, textFeeScale, voiceFeeScale, photoFeeScale)
        syncFeeTier()
        isComposerFocused = false
        feePanelEditing = false
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { showFeePanel = true }
        // VoiceOver moves to it (L30)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { UIAccessibility.post(notification: .screenChanged, argument: nil) }
    }

    private func closeFeePanel() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { showFeePanel = false }
    }

    /// A voice note recorded and ready, with its fee known.
    private var voiceFeeIsAdjustable: Bool { recorder.state == .ready && feeEstimateSompi != nil }

    private var scaledVoiceFeeSompi: UInt64? {
        feeEstimateSompi.map { FeeSpeed.scaled($0, voiceFeeScale) }
    }

    /// The photo in the composer goes on chain: its quality and fee pills, and the panel is its.
    private var photoFeeIsAdjustable: Bool { pendingPhotoImage != nil && pendingPhotoGoesOnChain }

    private var photoBaseFeeSompi: UInt64? { pendingPhotoTier.flatMap { photoTierFees[$0] } }

    private var scaledPhotoFeeSompi: UInt64? {
        photoBaseFeeSompi.map { FeeSpeed.scaled($0, photoFeeScale) }
    }

    /// What the panel is about, and its fee now.
    private var panelBaseFeeSompi: UInt64? {
        if photoFeeIsAdjustable { return photoBaseFeeSompi }
        if isVoiceNoteActive { return feeEstimateSompi }
        return messageBaseFeeSompi
    }

    private var panelFeeSompi: UInt64? {
        if photoFeeIsAdjustable { return scaledPhotoFeeSompi }
        if isVoiceNoteActive { return scaledVoiceFeeSompi }
        return feeOverrideSompi ?? feeEstimateSompi.map { FeeSpeed.scaled($0, textFeeScale) }
    }

    private func applyFeeTier(_ tier: WithdrawFeeTier) {
        // a typed fee goes with a speed picked
        if !photoFeeIsAdjustable, !isVoiceNoteActive, feeOverrideSompi != nil {
            feeOverrideSompi = nil
            scheduleTextFeeEstimate(for: draft, force: true)
        }
        askOrSetScale(Double(tier.multiplier))
    }

    /// The base the panel's speed multiplies: the photo's, the voice note's or the text's.
    private var speedBaseSompi: UInt64? {
        if photoFeeIsAdjustable { return photoBaseFeeSompi }
        if isVoiceNoteActive { return feeEstimateSompi }
        // the message's own estimate: a typed fee is what the estimate holds while it's set (M1)
        return messageBaseFeeSompi ?? (feeOverrideSompi == nil ? feeEstimateSompi : nil)
    }

    /// A speed, capped at Priority's; one costing more than 1 KAS (0.01 for a text) asks first (audit 2026-12-08 M4).
    private func askOrSetScale(_ scale: Double) {
        let scale = FeeSpeed.clamp(scale)
        if let base = speedBaseSompi, scale > 1.0001 {
            let total = FeeSpeed.scaled(base, scale)
            let limit = (photoFeeIsAdjustable || isVoiceNoteActive) ? MessageFeeLimit.maxSompi : MessageFeeLimit.warnSompi
            if total > limit {
                pendingHighScale = scale
                return
            }
        }
        setScale(scale)
    }

    private func setScale(_ scale: Double) {
        if photoFeeIsAdjustable { photoFeeScale = scale }
        else if isVoiceNoteActive { voiceFeeScale = scale }
        else { textFeeScale = scale }
    }

    /// The speed lit in the panel, from what's set (L3).
    private func syncFeeTier() {
        let scale = photoFeeIsAdjustable ? photoFeeScale : (isVoiceNoteActive ? voiceFeeScale : (feeOverrideSompi == nil ? textFeeScale : 0))
        if let tier = WithdrawFeeTier.allCases.first(where: { abs(Double($0.multiplier) - scale) < 0.001 }), tier != messageFeeTier {
            messageFeeTier = tier
        }
    }

    private func cancelFeePanel() {
        if let snap = feePanelSnapshot {
            feeOverrideSompi = snap.override
            textFeeScale = snap.text
            voiceFeeScale = snap.voice
            photoFeeScale = snap.photo
            messageFeeTier = snap.tier
        }
        feePanelSnapshot = nil
        closeFeePanel()
    }

    private var feePanel: some View {
        ZStack {
            if feePanelEditing {
                SendFeeEditorScreen(draft: $feeEditorText, minimumSompi: panelBaseFeeSompi,
                                    onCancel: { withAnimation { feePanelEditing = false } }, compact: true) { typed in
                    if photoFeeIsAdjustable || isVoiceNoteActive {
                        // the whole fee typed: every transaction pays its own share, never under the network's or past Priority
                        if let base = panelBaseFeeSompi, base > 0 { askOrSetScale(Double(typed) / Double(base)) }
                    } else {
                        feeEditorText = KaspaUnit.plain(typed)
                        commitFeeOverride()
                    }
                    syncFeeTier()
                    withAnimation { feePanelEditing = false }
                }
                .transition(.move(edge: .trailing))
            } else {
                SendStepScreen(title: Text("Network Fee"), onCancel: cancelFeePanel, continueTitle: "Done",
                               canContinue: true, compact: true, onContinue: closeFeePanel) {
                    ScrollView {
                        SendFeeControls(
                            feeTier: Binding(get: { messageFeeTier }, set: { tier in
                                // a tap applies it; setting it from code never does (audit 2026-12-08-2 M1, L3)
                                messageFeeTier = tier
                                applyFeeTier(tier)
                            }),
                            isEditingFee: .constant(false),
                            customFeeText: .constant(""),
                            isEstimatingFee: photoFeeIsAdjustable ? photoBaseFeeSompi == nil : isEstimatingFee,
                            feeText: panelFeeSompi.map { "\(KaspaUnit.plain($0)) \(KaspaUnit.symbol)" },
                            onStartEditing: {},
                            onCommit: {},
                            showsCoinControl: false,
                            onEditFee: {
                                guard let fee = panelFeeSompi else { return }
                                feeEditorText = KaspaUnit.plain(fee)
                                withAnimation { feePanelEditing = true }
                            },
                            isCustomFee: feeIsCustom
                        )
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                    }
                }
                .transition(.move(edge: .leading))
            }
        }
        // fixed heights: very large text would cut Done off (audit 2026-12-08-2 L30)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .frame(height: KeyboardHeightMemory.panelHeight)
        .clipped()
        .background(Color(.systemBackground).ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Divider() }
        .task { KeyboardHeightMemory.start() }
    }

    // MARK: Photo quality and fee pills (owner, 2026-12-08)

    private func askPhotoQuality() {
        pendingPhotoTier = .low
        photoFeeScale = 1
        messageFeeTier = .normal
        preparePhotoTiers()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            if pendingPhotoImage != nil, pendingPhotoGoesOnChain, !isSendingPhoto { showPhotoQualitySheet = true }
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
            guard !isSendingPhoto else { return }
            preparePhotoTiers()
            showPhotoQualitySheet = true
        }
        .accessibilityAddTraits(.isButton)
    }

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
            // no shimmer once it failed (B8)
            if scaledPhotoFeeSompi == nil, !photoPrepFailed {
                FeeShimmerOverlay()
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .allowsHitTesting(false)
            }
        }
        .onTapGesture {
            guard scaledPhotoFeeSompi != nil, !isSendingPhoto else { return }
            openFeePanel()
        }
        .accessibilityAddTraits(.isButton)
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
        // a typed fee replaces the speed only once it's accepted (audit 2026-12-08-2 L2)
        textFeeScale = 1
        scheduleTextFeeEstimate(for: draft, force: true)
    }

    /// A custom fee applies to text only: voice notes and photos price their own parts, so in
    /// those modes the pill shows their estimate and can't be tapped.
    private var feeIsAdjustable: Bool {
        !isVoiceNoteActive && pendingPhotoImage == nil
    }

    private func localizedFeeText(_ feeSompi: UInt64) -> String {
        let template = KaspaUnit.label(AppLocalization.string("fee: %@ KAS"))
        return String(format: template, locale: AppLocalization.locale, formatKasExact(feeSompi))
    }

    /// While typing (`force` false): waits for a 0.6 s pause, and skips the estimate while the
    /// message is within 24 bytes of the last estimated length - the fee follows the size, and
    /// each estimate runs on the main thread. Replies and fee overrides force it.
    private func scheduleTextFeeEstimate(for text: String, force: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            feeEstimateTask?.cancel()
            feeEstimateLength = nil
            if feeEstimateSompi != nil { feeEstimateSompi = nil }
            if isEstimatingFee { isEstimatingFee = false }
            return
        }
        let length = trimmed.utf8.count
        if !force, feeEstimateSompi != nil, let last = feeEstimateLength, abs(length - last) < 24 {
            return
        }
        feeEstimateTask?.cancel()
        if !isEstimatingFee { isEstimatingFee = true }
        let estimatedText = encodeMentions(trimmed)
        feeEstimateTask = Task {
            try? await Task.sleep(nanoseconds: force ? 200_000_000 : 600_000_000)
            guard !Task.isCancelled else { return }
            do {
                let estimate = try await groupChatService.estimateGroupMessageFee(estimatedText, for: group.id, feeOverride: feeOverrideSompi)
                guard !Task.isCancelled else { return }
                feeEstimateSompi = estimate
                feeEstimateLength = length
                isEstimatingFee = false
            } catch {
                guard !Task.isCancelled else { return }
                feeEstimateSompi = nil
                isEstimatingFee = false
            }
        }
    }

    /// Representative raw-payload size of a Nextcloud `/s/TOKEN` share-link message - mirrors
    /// `ChatDetailView.nextcloudLinkPayloadSize` (the group envelope math on top of it is
    /// `estimateGroupMediaFee`'s, a slight overestimate for a plain text link, which is fine for
    /// a preview this small).
    private static let nextcloudLinkPayloadSize = 96

    private func schedulePhotoFeeEstimate() {
        feeEstimateTask?.cancel()
        isEstimatingFee = false
        // Via Nextcloud, the chain only carries the ~80-byte share link - the photo bytes live
        // on the server - so the fee shown is the link-message fee, not the envelope fee.
        // On chain, the quality sheet shows each tier's fee at Send; there is none to show yet.
        guard photoViaNextcloud else {
            feeEstimateSompi = nil
            return
        }
        feeEstimateSompi = groupChatService.estimateGroupMediaFee(rawBytes: Self.nextcloudLinkPayloadSize)
    }

    /// Raw encoded-Opus-bytes/sec estimate for `VoiceNoteRecorder`'s fixed 6kbps/48kHz
    /// config (bitrate/8 + WebM container overhead) - matches `ChatDetailView.estimateEncodedSize`'s
    /// identical heuristic for the same recorder settings.
    private func updateRecordingFeeEstimate(elapsedSeconds: TimeInterval) {
        guard recorder.state == .recording else { return }
        // Via Nextcloud, the recording uploads to the server and the chain only carries the
        // share link - the fee is the link-message fee regardless of recording length.
        if voiceViaNextcloud {
            feeEstimateSompi = groupChatService.estimateGroupMediaFee(rawBytes: Self.nextcloudLinkPayloadSize)
            isEstimatingFee = false
            return
        }
        // The sum over the parts the recording will go as, each in the binary media frame.
        var total: UInt64 = 0
        for rawBytes in VoiceNoteRecorder.estimatedPartSizes(forDuration: elapsedSeconds) {
            guard let fee = groupChatService.estimateGroupVoiceFee(rawBytes: rawBytes) else {
                feeEstimateSompi = nil
                isEstimatingFee = false
                return
            }
            total &+= fee
        }
        feeEstimateSompi = total
        isEstimatingFee = false
    }

    private var canAcceptImageAttachment: Bool {
        pendingPhotoImage == nil && !isSendingPhoto && !isVoiceNoteActive
    }

    /// Wired into `ComposerTextView.onPasteImageData` - see its doc comment on `textRow` for why
    /// this is needed here at all (Cmd+V on macOS).
    private func handlePastedImageData(_ data: Data) -> Bool {
        guard canAcceptImageAttachment else { return false }
        guard let image = ChatImageAttachmentLoader.image(from: data) else {
            errorMessage = "Couldn't load that photo. Please try a PNG, JPEG, or HEIF image."
            return false
        }
        pendingPhotoImage = image
        pendingPhotoOriginalData = data
        pendingPhotoIsGIF = !photoViaNextcloud && GIFPrep.isAnimated(data)
        isComposerFocused = false
        schedulePhotoFeeEstimate()
        if photoViaNextcloud { startNextcloudPhotoUpload(for: image) }
        return true
    }

    /// Members mentionable via the inline "@" autocomplete: those with a .kachat username
    /// (owner, 2026-11-24: you can @ someone only if they have one), whose username starts with
    /// what's typed after the "@", yourself left out.
    private func mentionCandidates(for query: String) -> [(member: GroupMember, domain: String)] {
        let me = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        let typed = KachatNames.Codec.normalize(query)
        return group.members
            .filter { $0.address.lowercased() != me }
            .compactMap { member in UsernameMention.handle(for: member.address).map { (member: member, domain: $0) } }
            .filter { typed.isEmpty || KachatNames.Codec.normalize($0.domain).hasPrefix(typed) }
            .sorted { $0.domain < $1.domain }
    }

    /// Safety cap on how many matches are considered at all, well above what anyone would
    /// realistically scroll through - `visibleMentionRows`/scrolling (below) is what actually
    /// bounds the on-screen list for a large group.
    private static let maxMentionSuggestions = 30
    /// More than this many matches and the list scrolls instead of growing taller.
    private static let visibleMentionRows = 5
    /// Approximate single-row height (subheadline text + 8pt vertical padding on each side) used
    /// to size the scroll viewport to exactly `visibleMentionRows` rows - doesn't need to be
    /// pixel-perfect, it's just clipping the scrollable area.
    private static let mentionRowHeight: CGFloat = 38
    /// Upper bound on the measured width below, so one absurdly long domain can't make the list
    /// span almost the whole screen.
    private static let maxMentionListWidth: CGFloat = 280

    @ViewBuilder
    private var mentionSuggestions: some View {
        if MentionsFeature.enabled, let mentionQuery {
            let candidates = Array(mentionCandidates(for: mentionQuery).prefix(Self.maxMentionSuggestions))
            if !candidates.isEmpty {
                // Width is measured explicitly via a PreferenceKey rather than just omitting
                // `frame(maxWidth: .infinity)` from each row - that alone wasn't enough, because
                // `Divider()` (used between rows below) *always* stretches to fill whatever width
                // its container is proposed, by design, regardless of its siblings' content. That
                // greedy child alone was enough to pull the whole VStack (and its background) back
                // out to the full proposed width even with the Text's own frame removed. Measuring
                // each row's actual rendered width via GeometryReader and explicitly constraining
                // the VStack to the widest one sidesteps that entirely - nothing inside can force a
                // wider layout than what was actually measured.
                let rows = VStack(alignment: .leading, spacing: 0) {
                    ForEach(candidates, id: \.member.id) { candidate in
                        Button {
                            mentionInsertionRequest = ComposerTextView.TextInsertionRequest(
                                id: UUID(),
                                text: "@\(candidate.domain) ",
                                replacesMentionToken: true
                            )
                            self.mentionQuery = nil
                        } label: {
                            Text(candidate.domain)
                                .font(.subheadline)
                                .foregroundColor(.primary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                                .background(
                                    GeometryReader { proxy in
                                        Color.clear.preference(key: MentionRowWidthKey.self, value: proxy.size.width)
                                    }
                                )
                        }
                        .buttonStyle(.plain)
                        if candidate.member.id != candidates.last?.member.id {
                            Divider()
                        }
                    }
                }
                .onPreferenceChange(MentionRowWidthKey.self) { mentionListWidth = $0 }

                // Deliberately no ScrollView/fixed frame(maxHeight:) for a short list - a
                // ScrollView sizes itself to fill up to its max height regardless of how little
                // content it holds, which left a large empty gap under e.g. a 2-row list. A plain
                // VStack hugs its actual content instead. Once there are more candidates than fit
                // in `visibleMentionRows` though, an *exact* (not max) height is handed to a real
                // ScrollView - exact, not max, so it isn't the same "grows to fill regardless of
                // content" trap, since here there's always guaranteed to be enough content to
                // fill it.
                Group {
                    if candidates.count > Self.visibleMentionRows {
                        ScrollView {
                            rows
                        }
                        .frame(height: Self.mentionRowHeight * CGFloat(Self.visibleMentionRows))
                    } else {
                        rows
                    }
                }
                .frame(width: mentionListWidth.map { min($0, Self.maxMentionListWidth) })
                .background(glassBackground(cornerRadius: 14))
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var textRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            HStack(alignment: .bottom, spacing: 4) {
                let _ = composerRevision
                let _ = composerHeight
                // ComposerTextView (not a plain TextField) so Cmd+V image paste works on macOS,
                // matching 1:1 - a plain TextField only ever intercepts text paste.
                ComposerTextView(
                    text: composerTextBinding,
                    isFocused: $isComposerFocused,
                    onTextChange: { newValue in
                        scheduleTextFeeEstimate(for: newValue)
                        saveDraftSoon()
                    },
                    onHeightChange: { height in
                        if abs(height - composerHeight) > 0.5 { composerHeight = height }
                    },
                    onSubmit: { send() },
                    placeholder: "Message",
                    insertionRequest: mentionInsertionRequest,
                    onInsertionHandled: { requestID in
                        if mentionInsertionRequest?.id == requestID {
                            mentionInsertionRequest = nil
                        }
                    },
                    onPasteImageData: handlePastedImageData,
                    onMentionQuery: { mentionQuery = $0 }
                )

                ComposerEmojiButton {
                    mentionInsertionRequest = ComposerTextView.TextInsertionRequest(id: UUID(), text: $0)
                }
            }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(glassBackground(cornerRadius: 20))

            if !composerHasText {
                plusMenu
            } else {
                // the same send button as a 1:1 chat's (`ChatDetailView.sendButton`)
                Button {
                    send()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title)
                        .foregroundColor(.accentColor)
                        .frame(width: 44, height: 44)
                        .background(glassBackground(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Send"))
            }
        }
    }

    /// The + panel's choices. Mirrors 1:1's, minus paying and chess (a group has no single recipient for
    /// either). Mentioning someone isn't here - type "@" in the composer instead, see `mentionSuggestions`.
    private var plusItems: [FloatingActionMenu.Item] {
        // Camera, Photo and Voice Message each ask on chain or via Nextcloud when a server is
        // connected (that choice replaced the "Send Media via Nextcloud" setting), and go
        // straight on chain when none is.
        var items: [FloatingActionMenu.Item] = [
            mediaItem(.camera, title: "Camera", hint: "Take a photo and send it to the group.", icon: "camera"),
            mediaItem(.photo, title: "Photo", hint: "Pick an image from your library and send it to the group.", icon: "photo"),
            // Always on chain: a GIF from your library, made to fit the quality you pick.
            .init(title: "GIF", hint: "Send an animated GIF from your library to the group.", icon: "play.rectangle.on.rectangle") {
                nextcloudPhotoRequested = false
                gifPickerRequested = true
                showPhotoPicker = true
            },
            mediaItem(.voice, title: "Voice Message", hint: "Record a voice message and send it to the group.", icon: "mic"),
        ]
        if nextcloudService.isConnected {
            items.append(.init(title: "File", hint: "Send any file from your Nextcloud. It shows as a preview.", icon: "doc") {
                showNextcloudPicker = true
            })
        }
        return items
    }

    /// Camera, Photo or Voice Message in the + panel: with Nextcloud connected, on chain or via
    /// Nextcloud is asked next in the same panel (owner, 2026-12-05; a half sheet before); without
    /// one, it goes straight on chain.
    private func mediaItem(_ kind: ComposerMediaKind, title: String, hint: String, icon: String) -> FloatingActionMenu.Item {
        guard nextcloudService.isConnected else {
            return .init(title: title, hint: hint, icon: icon) { startMedia(kind, viaNextcloud: false) }
        }
        return .init(title: title, hint: hint, icon: icon,
                     next: ComposerMediaRouteStep.choices(kind: kind, onChainVoiceSeconds: Int(VoiceNoteRecorder.maxOnChainDuration)) { viaNextcloud in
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
            showPhotoPicker = true
        case .voice:
            if MediaAccess.microphone.isDenied {
                deniedMediaAccess = .microphone
                return
            }
            feeEstimateSompi = nil
            nextcloudVoiceRequested = viaNextcloud
            recorder.start()
        }
    }

    /// What a tapped avatar offers (owner, 2026-12-05: the app's panel; a half sheet before), each
    /// with a line saying what it does, Cancel last (a tap outside). The name and address are its title.
    private func senderChoices(for target: SenderSheetTarget?) -> [FloatingActionMenu.Item] {
        guard let target else { return [] }
        let address = target.address
        let isMuted = groupChatService.mutedMemberAddresses(for: group.id).contains(address)
        var items: [FloatingActionMenu.Item] = [
            .init(title: "View Profile", hint: "Their profile, .kachat name and address.", icon: "person.crop.circle",
                  showsHint: true) { viewProfile(address) },
        ]
        if !target.isOwnMessage {
            items.append(.init(title: "Open Chat", hint: "Message them directly, one to one.", icon: "bubble.left.and.bubble.right",
                               showsHint: true) { openChat(with: address) })
            items.append(.init(title: "Send Kaspa", hint: "Open your chat with them in payment mode.", icon: "k.circle",
                               image: "KaspaLogo", showsHint: true) { openChat(with: address, paymentMode: true) })
        }
        items.append(.init(title: "Copy Address", hint: "Copy their Kaspa address.", icon: "doc.on.doc",
                           showsHint: true) { copyAddress(address) })
        if !target.isOwnMessage {
            items.append(.init(title: isMuted ? "Unmute User" : "Mute User",
                               hint: isMuted ? "Get notified for their messages again." : "Their messages still show, but never notify you.",
                               icon: isMuted ? "speaker.wave.2" : "speaker.slash", showsHint: true) { muteSender(address) })
            items.append(.init(title: "Hide User", hint: "Stop seeing their messages in this group. Undo it in Group Info.",
                               icon: "eye.slash", isDestructive: true, showsHint: true) { hideSender(address) })
        }
        items.append(.init(title: "Cancel", icon: "xmark", startsGroup: true))
        return items
    }

    private var senderPanelTitle: String {
        guard let target = senderSheetTarget else { return "" }
        return target.isOwnMessage ? AppLocalization.string("You") : displayName(for: target.address)
    }

    private var senderPanelShown: Binding<Bool> {
        Binding(get: { senderSheetTarget != nil }, set: { if !$0 { senderSheetTarget = nil } })
    }

    private var plusMenu: some View {
        Image(systemName: "plus")
            .font(.title3)
            .foregroundColor(.accentColor)
            .frame(width: 44, height: 44)
            .background(glassBackground(cornerRadius: 14))
            .contentShape(Rectangle())
        .accessibilityElement()
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Text("More options"))
        .panelMenuPress(plusPanel, placement: .above, onOpen: { isComposerFocused = false }) { plusItems }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $photoPickerItem,
            // Videos only go via Nextcloud - there is no on-chain path that fits one. GIF shows
            // only animated images, handed over as they are.
            matching: photoPickerFilter,
            preferredItemEncoding: gifPickerRequested ? .current : .automatic
        )
        .sheet(isPresented: $showNextcloudPicker) {
            NextcloudPickerView { url, _ in
                stageNextcloudLink(url)
            }
        }
        .onChange(of: photoPickerItem) { newItem in
            guard let newItem else { return }
            Task {
                defer { photoPickerItem = nil }
                if newItem.isMovie {
                    guard let movie = try? await newItem.loadTransferable(type: PickedMovieFile.self) else {
                        await MainActor.run {
                            nextcloudPhotoRequested = false
                            errorMessage = "Couldn't load that video. Please try another."
                        }
                        return
                    }
                    await MainActor.run {
                        stageNextcloudVideo(movie.url)
                    }
                    return
                }
                guard let data = try? await newItem.loadTransferable(type: Data.self),
                      let image = ChatImageAttachmentLoader.image(from: data) else {
                    await MainActor.run {
                        gifPickerRequested = false
                        errorMessage = "Couldn't load that photo. Please try another."
                    }
                    return
                }
                await MainActor.run {
                    defer { gifPickerRequested = false }
                    if gifPickerRequested, !GIFPrep.isAnimated(data) {
                        errorMessage = "That isn't an animated GIF. Please pick another."
                        return
                    }
                    isComposerFocused = false
                    // The route was chosen in the "+" panel before the picker opened.
                    pendingPhotoImage = image
                    pendingPhotoOriginalData = data
                    pendingPhotoIsGIF = !photoViaNextcloud && GIFPrep.isAnimated(data)
                    schedulePhotoFeeEstimate()
                    if photoViaNextcloud { startNextcloudPhotoUpload(for: image) }
                }
            }
        }
    }

    private func photoPreviewRow(_ image: UIImage) -> some View {
        HStack(spacing: 12) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 10))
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

            Group {
                if isSendingPhoto {
                    Text(nextcloudStaged?.kind == .video ? "Sending video…" : "Sending photo…")
                } else if let staged = nextcloudStaged {
                    switch staged.phase {
                    case .uploading:
                        Text("Uploading to Nextcloud…")
                    case .ready:
                        Text(staged.kind == .video ? "Video ready to send" : "Photo ready to send")
                    case .failed:
                        Text("Upload failed. Sends on chain.")
                    }
                } else {
                    Text("Photo ready to send")
                }
            }
            .font(.subheadline)
            .foregroundColor(.secondary)

            Spacer()

            Button {
                clearPendingPhoto()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel(Text("Remove Photo"))
            .disabled(isSendingPhoto)

            // Spins while the Nextcloud upload runs, not just while sending: the link has to be
            // back before there is anything to send.
            Button {
                if pendingPhotoGoesOnChain {
                    // On chain: at the quality and speed its pills show; none yet (a Nextcloud upload that failed), asked now
                    guard !isSendingPhoto else { return }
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
            } label: {
                if isSendingPhoto || nextcloudStaged?.isUploading == true {
                    ProgressView()
                        .frame(width: 30, height: 30)
                } else {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.scaled(size: 30))
                        .foregroundColor(.accentColor)
                }
            }
            .disabled(isSendingPhoto || nextcloudStaged?.isUploading == true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(glassBackground(cornerRadius: 20))
    }

    /// "mm:ss".
    private static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    /// A voice note is being recorded, encoded or waiting to be sent: the composer shows
    /// `recordingRow` in place of the text field.
    private var isVoiceNoteActive: Bool {
        switch recorder.state {
        case .recording, .encoding, .ready: return true
        case .idle, .failed: return false
        }
    }

    /// Built like 1:1's audio composer (`ChatDetailView`): the bar shows the ring and
    /// "Recording... 00:06 / 01:50", then "Encoding…", then the preview's play / pause and
    /// "Audio ready • 00:12", with the trash at its end; the button beside it stops the
    /// recording, then sends it.
    private var recordingRow: some View {
        VStack(spacing: 8) {
        if let failure = nextcloudVoiceFailure, recorder.state == .ready, !isUploadingVoice {
            nextcloudVoiceFailureNote(failure)
        }
        HStack(spacing: 8) {
            HStack {
                switch recorder.state {
                case .recording:
                    // A ring that fills toward the limit (1:50 on chain, 5:00 via Nextcloud).
                    ZStack {
                        Circle()
                            .stroke(Color.secondary.opacity(0.25), lineWidth: 3)
                        Circle()
                            .trim(from: 0, to: min(1, recorder.elapsedSeconds / max(1, effectiveMaxRecordingDuration)))
                            .stroke(Color.red, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .animation(.linear(duration: 1), value: recorder.elapsedSeconds)
                    }
                    .frame(width: 20, height: 20)
                    Text(verbatim: "\(AppLocalization.string(recorder.isInterrupted ? "Recording stopped" : "Recording...")) \(Self.clock(recorder.elapsedSeconds)) / \(Self.clock(effectiveMaxRecordingDuration))")
                        .monospacedDigit()
                case .ready:
                    Button {
                        recorder.togglePreview()
                    } label: {
                        Image(systemName: recorder.previewIsPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .foregroundColor(.accentColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(recorder.previewIsPlaying ? Text("Pause") : Text("Play"))
                    Text(verbatim: "\(AppLocalization.string("Audio ready")) • \(recorder.previewLabel)")
                        .monospacedDigit()
                default:
                    ProgressView()
                    Text("Encoding…")
                }
                Spacer()
                Button {
                    // The trash throws the recording away, at any stage.
                    recorder.cancel()
                    feeEstimateSompi = nil
                } label: {
                    Image(systemName: "trash")
                        .foregroundColor(.red)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Discard"))
                // not while its upload reads the recording
                .disabled(isUploadingVoice)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(glassBackground(cornerRadius: 20))

            Button {
                switch recorder.state {
                case .recording:
                    recorder.stop(viaNextcloud: voiceViaNextcloud)
                case .ready:
                    sendRecording()
                default:
                    break
                }
            } label: {
                // While recording its only job is "stop"; once there's a preview, it sends.
                if isUploadingVoice {
                    ProgressView()
                        .frame(width: 44, height: 44)
                        .background(glassBackground(cornerRadius: 14))
                } else {
                    Image(systemName: recorder.state == .recording ? "stop.circle.fill" : "arrow.up.circle.fill")
                        .font(.title)
                        .foregroundColor(recorder.state == .encoding ? .secondary : .accentColor)
                        .frame(width: 44, height: 44)
                        .background(glassBackground(cornerRadius: 14))
                }
            }
            .buttonStyle(.plain)
            .disabled(recorder.state == .encoding || isUploadingVoice)
            .opacity(recorder.state == .encoding ? 0.5 : 1.0)
            .accessibilityLabel(recorder.state == .recording ? Text("Stop Recording") : Text("Send Voice Message"))
        }
        }
        .onChange(of: recorder.elapsedSeconds) { elapsed in
            // At the limit the recording stops into its preview, as in 1:1; it isn't sent.
            guard elapsed >= effectiveMaxRecordingDuration, recorder.state == .recording else { return }
            recorder.stop(viaNextcloud: voiceViaNextcloud)
        }
    }

    /// Swaps any `@DisplayName` the user typed/picked for the machine-readable `@{address}` form
    /// - see `GroupMentionCodec`'s doc comment.
    private func encodeMentions(_ text: String) -> String {
        // Off until mentions are rebuilt on .kachat (see MentionsFeature): an "@name" typed
        // now is sent as the plain text it is.
        guard MentionsFeature.enabled else { return text }
        // Primary-KNS-only, matching what the autocomplete actually inserts (see
        // mentionCandidates(for:)) - not the general displayName(for:) fallback chain used for
        // *rendering* (decodeForDisplay), which stays permissive so historical mentions still
        // show something sensible. A member with no username is skipped.
        // Each member with a username: "@alice" or "@alice.kachat" (any case) becomes
        // "@<their address>", the group wire format. A name that isn't a member's stays text.
        var result = text
        let named = group.members.compactMap { member -> (name: String, address: String)? in
            guard let handle = UsernameMention.handle(for: member.address) else { return nil }
            return (KachatNames.Codec.normalize(handle), member.address)
        }
        // longest first, so "@alice2" isn't caught by "@alice"
        for entry in named.sorted(by: { $0.name.count > $1.name.count }) {
            let pattern = "@" + NSRegularExpression.escapedPattern(for: entry.name) + #"(\.kachat)?(?![A-Za-z0-9-])"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            result = regex.stringByReplacingMatches(
                in: result, range: NSRange(location: 0, length: (result as NSString).length),
                withTemplate: NSRegularExpression.escapedTemplate(for: "@" + entry.address)
            )
        }
        return result
    }

    private func send() {
        // the draft as typed ("@alice"), what an unsealed send gives back (audit 2026-12-10-4 L5)
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = encodeMentions(typed)
        guard !text.isEmpty else { return }
        // a speed with no current estimate (one being worked out, or none): Send waits for it (M2)
        if groupChatService.editing(in: group.id) == nil, feeOverrideSompi == nil, textFeeScale > 1.0001,
           isEstimatingFee || feeEstimateSompi == nil {
            sendAfterEstimateText = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            if !isEstimatingFee { scheduleTextFeeEstimate(for: draft, force: true) }
            return
        }
        sendAfterEstimateText = nil
        // a speed whose fee grew past the limit with the text: asked before anything is cleared, so the text stays (audit
        // 2026-12-08-2 M3, 2026-12-08-3 M2); one already said yes to isn't asked again (M1)
        if groupChatService.editing(in: group.id) == nil, feeOverrideSompi == nil, textFeeScale > 1.0001,
           let base = feeEstimateSompi, FeeSpeed.scaled(base, textFeeScale) > MessageFeeLimit.warnSompi,
           textFeeScale > (acceptedTextScale ?? 0) + 0.0001 {
            pendingHighScale = textFeeScale
            highFeeFromSend = true
            textFeeScale = 1
            return
        }
        acceptedTextScale = nil
        if groupChatService.editing(in: group.id) == nil { SendFlight.shared.expect() }
        draft = ""
        errorMessage = nil
        // Editing: the composer's text replaces the message being edited - one edit
        // transaction, no new bubble.
        if let editing = groupChatService.editing(in: group.id) {
            feeOverrideSompi = nil
            feeEstimateSompi = nil
            Task {
                do {
                    try await groupChatService.sendGroupEdit(targetTxId: editing.txId, groupId: group.id, text: text)
                } catch {
                    errorMessage = UserFacingError.message(for: error)
                }
            }
            return
        }
        let feeOverride = feeOverrideSompi
        let feeScale = textFeeScale
        feeOverrideSompi = nil
        textFeeScale = 1
        messageFeeTier = .normal
        feeEstimateSompi = nil
        let reply = groupChatService.takeReply(in: group.id)
        let shown: GroupMessage
        do {
            // in the chat with this very tap, drawn once with the emptied text field
            guard let message = try groupChatService.showGroupMessage(text, to: group.id, replyTo: reply) else { return rebuildTimelineIfNeeded() }
            shown = message
        } catch {
            errorMessage = UserFacingError.message(for: error)
            return
        }
        rebuildTimelineIfNeeded()
        Task {
            do {
                // its keys and sealing hold the main thread for a few frames: once the list has come to rest
                try await groupChatService.sendShownGroupMessage(shown, feeOverride: feeOverride, feeScale: feeScale, pause: 0.35)
            } catch {
                errorMessage = UserFacingError.message(for: error)
                // never sealed, so never sent: the text comes back to the composer (audit 2026-12-05 L9)
                if error is GroupChatService.NotSealedError, draft.isEmpty { draft = typed }
            }
        }
    }

    /// The pending photo goes on chain: no Nextcloud upload for it, or the upload failed.
    private var pendingPhotoGoesOnChain: Bool {
        guard let staged = nextcloudStaged else { return true }
        if case .failed = staged.phase { return true }
        return false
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
        let budgets = Dictionary(uniqueKeysWithValues: PhotoTier.allCases.map { ($0, $0.maxBytes(forGroup: true)) })
        let gifData = pendingPhotoIsGIF ? pendingPhotoOriginalData : nil
        photoTierTask = Task.detached(priority: .userInitiated) {
            let prepared: [Int: Data]?
            if let gifData {
                prepared = try? GIFPrep.prepareForTiers(gifData, budgets: Array(budgets.values))
            } else {
                prepared = try? ImagePrep.prepareJPEGForTiers(image, budgets: Array(budgets.values))
            }
            guard let results = prepared else {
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

    private var photoTierFees: [PhotoTier: UInt64] {
        photoTierData.mapValues { PhotoPolicy.estimatedFeeSompi(bytes: $0.count, forGroup: true) }
    }

    private func sendPendingPhoto(tier: PhotoTier = .low, feeScale: Double = 1) {
        guard let pendingPhotoImage, !isSendingPhoto, nextcloudStaged?.isUploading != true else { return }
        isSendingPhoto = true
        errorMessage = nil
        // whose it is: making it smaller can outlast the account (audit 2026-12-04 M9)
        let owner = walletManager.currentWallet?.publicAddress
        let reply = groupChatService.takeReply(in: group.id)
        // Out of the composer as soon as it's in the chat, not once the network has all of it.
        var isShown = false
        let shown: @MainActor () -> Void = {
            guard !isShown else { return }
            isShown = true
            clearPendingPhoto()
            isSendingPhoto = false
        }
        Task {
            // "Via Nextcloud": the upload ran while the photo or video waited in the composer
            // (`startNextcloudUpload`), and send stays disabled until it finishes. The share link
            // goes out as a normal group text message (members' link previews render it as media).
            // A photo whose upload failed falls through to the on-chain envelope below. Mirrors
            // `ChatDetailView.sendPendingPhotoAsync`.
            if let staged = nextcloudStaged {
                switch staged.phase {
                case .uploading:
                    await MainActor.run { self.isSendingPhoto = false }
                    return
                case .ready(let shareURL):
                    do {
                        try await groupChatService.sendGroupMessage(shareURL.absoluteString, to: group.id, replyTo: reply, owner: owner, onShown: shown)
                    } catch {
                        // The chain send itself failed - an on-chain image envelope would fail
                        // the same way, so surface the error instead of falling back.
                        await MainActor.run {
                            self.errorMessage = UserFacingError.message(for: error)
                            if !isShown { self.isSendingPhoto = false }
                        }
                    }
                    return
                case .failed:
                    break
                }
            }

            do {
                // The chosen tier's photo: compressed already for the sheet, else now (off the
                // main thread). Bigger than one transaction, it goes as a multi-part photo.
                let ready: Data? = await MainActor.run {
                    photoTierImageID == ObjectIdentifier(pendingPhotoImage) ? photoTierData[tier] : nil
                }
                let gifData: Data? = await MainActor.run { pendingPhotoIsGIF ? pendingPhotoOriginalData : nil }
                let imageData: Data
                if let ready {
                    imageData = ready
                } else if let gifData {
                    let budget = tier.maxBytes(forGroup: true)
                    guard let fitted = try await Task.detached(priority: .userInitiated, operation: {
                        try GIFPrep.prepareForTiers(gifData, budgets: [budget])[budget]
                    }).value else {
                        await MainActor.run {
                            self.errorMessage = AppLocalization.string("This GIF is too long for that quality. Pick a higher one, or a shorter GIF.")
                            self.isSendingPhoto = false
                        }
                        return
                    }
                    imageData = fitted
                } else {
                    imageData = try await Task.detached(priority: .userInitiated) {
                        try ImagePrep.prepareForTier(pendingPhotoImage, tier: tier, forGroup: true).data
                    }.value
                }
                try await groupChatService.sendGroupImage(
                    imageData,
                    to: group.id,
                    fileName: gifData != nil ? "animation.gif" : "photo.jpg",
                    mimeType: gifData != nil ? "image/gif" : "image/jpeg",
                    replyTo: reply,
                    owner: owner,
                    feeScale: feeScale,
                    onShown: shown
                )
            } catch {
                await MainActor.run {
                    self.errorMessage = UserFacingError.message(for: error)
                    if !isShown { self.isSendingPhoto = false }
                }
            }
        }
    }

    /// Sends the `.ready` voice note: on chain as its parts (MESSAGING.md, "Long voice notes";
    /// a note one part long is one untagged message), or via Nextcloud as a link. A failed
    /// upload keeps the note in the composer with Retry Upload and "Send the first 0:09 on
    /// chain" (audit 2026-12-10-5 M10: it went on chain cut short, without asking).
    private func sendRecording(onChainFallback: Bool = false) {
        if case .nextcloud(let originalPCMURL, let fallback) = recorder.readyRecording {
            if onChainFallback {
                sendTakenRecording(feeScale: 1)   // at Normal: its speed was checked against the link's fee (audit 2026-12-08-2 L1)
            } else {
                uploadNextcloudRecording(originalPCMURL: originalPCMURL, fallback: fallback)
            }
            return
        }
        sendTakenRecording(feeScale: voiceFeeScale)
    }

    /// Takes the `.ready` note and sends it on chain (a Nextcloud note as its one-part fallback).
    private func sendTakenRecording(feeScale: Double) {
        guard let recording = recorder.takeRecording() else { return }
        nextcloudVoiceRequested = false
        nextcloudVoiceFailure = nil
        feeEstimateSompi = nil
        let owner = walletManager.currentWallet?.publicAddress
        let reply = groupChatService.takeReply(in: group.id)
        Task {
            do {
                switch recording {
                case .onChain(let parts):
                    if parts.count > 1 {
                        try await groupChatService.sendGroupVoiceNoteParts(parts, to: group.id, mimeType: "audio/webm", owner: owner,
                                                                           feeScale: feeScale)
                    } else if let only = parts.first {
                        try await groupChatService.sendGroupAudio(only, to: group.id, fileName: "voice.webm", mimeType: "audio/webm",
                                                                  replyTo: reply, owner: owner, feeScale: feeScale)
                    }
                case .nextcloud(let originalPCMURL, let fallback):
                    // taken: the original is this send's to delete
                    try? FileManager.default.removeItem(at: originalPCMURL)
                    try await groupChatService.sendGroupAudio(fallback, to: group.id, fileName: "voice.webm", mimeType: "audio/webm",
                                                              replyTo: reply, owner: owner)
                }
            } catch {
                await MainActor.run { errorMessage = String(format: AppLocalization.string("Failed to send voice message: %@"), UserFacingError.message(for: error)) }
            }
        }
    }

    /// "Record via Nextcloud": uploads an AAC .m4a of the full-length recording and sends the
    /// public share link. The .m4a matters: the recipients' link-preview audio card streams
    /// through AVPlayer, which can't decode WebM/Opus. The note stays with the recorder until the
    /// upload worked. Mirrors `ChatDetailView.sendAudioAsync`.
    private func uploadNextcloudRecording(originalPCMURL: URL, fallback: Data) {
        guard !isUploadingVoice else { return }
        isUploadingVoice = true
        nextcloudVoiceFailure = nil
        let groupId = group.id
        Task {
            let shareURL: URL
            do {
                let m4aURL = try await exportRecordingAsM4A(originalPCMURL: originalPCMURL, webmData: fallback)
                // Deleted even when reading it throws.
                defer { try? FileManager.default.removeItem(at: m4aURL) }
                let m4aData = try Data(contentsOf: m4aURL)
                let stamp = Self.mediaTimestampFormatter.string(from: Date())
                shareURL = try await NextcloudService.shared.uploadMediaAndShare(
                    data: m4aData,
                    filename: "voice_\(stamp).m4a",
                    contentType: "audio/mp4"
                )
            } catch {
                AppLog.log("[GroupChatDetailView] Nextcloud audio upload failed: %@", error.localizedDescription)
                isUploadingVoice = false
                // still the note in the composer: kept, with the choices (M10)
                if group.id == groupId, recorder.state == .ready {
                    nextcloudVoiceFailure = UserFacingError.message(for: error)
                }
                return
            }
            isUploadingVoice = false
            // the note is gone (thrown away, or another chat's): nothing to send it for
            guard group.id == groupId, case .nextcloud(let taken, _)? = recorder.takeRecording() else { return }
            try? FileManager.default.removeItem(at: taken)
            nextcloudVoiceRequested = false
            feeEstimateSompi = nil
            let feeScale = voiceFeeScale
            let owner = walletManager.currentWallet?.publicAddress
            let reply = groupChatService.takeReply(in: groupId)
            do {
                try await groupChatService.sendGroupMessage(shareURL.absoluteString, to: groupId, replyTo: reply, owner: owner,
                                                            feeScale: feeScale)
            } catch {
                errorMessage = String(format: AppLocalization.string("Failed to send voice message: %@"), UserFacingError.message(for: error))
            }
        }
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
                    sendRecording()
                } label: {
                    Text("Retry Upload")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                Button {
                    sendRecording(onChainFallback: true)
                } label: {
                    Text(String(format: AppLocalization.string("Send the first %@ on chain"), Self.clock(recorder.fallbackSeconds)))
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

    // MARK: - Nextcloud media send helpers ("via Nextcloud" in the "+" panel)

    /// Human-sortable timestamp for uploaded media filenames (photo_20260811-101502.jpg) -
    /// duplicated from `ChatDetailView` (private there), matching this file's convention of
    /// small local copies over widened access.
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

    /// Magic-byte sniff so the uploaded file keeps an extension matching its actual container -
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
    /// stashed full-length original (never truncated by the payload cap) when it exists, else
    /// the WebM payload is decoded on the spot. Mirrors `ChatDetailView.exportRecordingAsM4A`,
    /// minus its preview-CAF branch (the group preview of a Nextcloud note is the original).
    private func exportRecordingAsM4A(originalPCMURL: URL?, webmData: Data) async throws -> URL {
        let pcmURL: URL
        let deletePCMAfter: Bool
        if let originalPCMURL, FileManager.default.fileExists(atPath: originalPCMURL.path) {
            pcmURL = originalPCMURL
            deletePCMAfter = false // sendRecording's defer owns the original, not here
        } else {
            pcmURL = try WebMOpusDecoder.decodeToPCMFile(data: webmData).url
            deletePCMAfter = true
        }
        defer {
            if deletePCMAfter { try? FileManager.default.removeItem(at: pcmURL) }
        }

        guard let export = AVAssetExportSession(asset: AVURLAsset(url: pcmURL),
                                                presetName: AVAssetExportPresetAppleM4A) else {
            throw KasiaError.networkError("Audio export is unavailable on this device.")
        }
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("kachat-group-voice-\(UUID().uuidString).m4a")
        export.outputURL = outputURL
        export.outputFileType = .m4a
        // AVAssetExportSession isn't Sendable, but this is safe: after exportAsynchronously
        // starts, the session is only touched from its own one-shot completion callback -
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

    private func openChat(with address: String, paymentMode: Bool = false) {
        guard address != myAddress else { return }
        let contact = contactsManager.getContact(byAddress: address)
            ?? contactsManager.getOrCreateContact(address: address)
        _ = chatService.getOrCreateConversation(for: contact)
        openContactInPaymentMode = paymentMode
        openContact = contact
    }

    private func viewProfile(_ address: String) {
        let contact = contactsManager.getContact(byAddress: address)
            ?? contactsManager.getOrCreateContact(address: address)
        profileContact = contact
    }

    private func copyAddress(_ address: String) {
        UIPasteboard.general.string = address
        showToast(address.addressCopiedToastText, style: .success)
    }

    private func hideSender(_ address: String) {
        groupChatService.hideMember(address, in: group.id)
        showToast("User hidden.", style: .success)
    }

    private func muteSender(_ address: String) {
        if groupChatService.mutedMemberAddresses(for: group.id).contains(address) {
            groupChatService.unmuteMember(address, in: group.id)
            showToast("User unmuted.", style: .success)
        } else {
            groupChatService.muteMember(address, in: group.id)
            showToast("User muted.", style: .success)
        }
    }

    /// Resolves a member's name the same way 1:1 does (contact alias, then KNS domain,
    /// then a generated fallback) - NOT `group.members[].displayName`, which is only a one-time
    /// snapshot taken when the roster was built/received (via `createGroup`'s local
    /// `contactsManager` lookup, or `applyRootPayload`'s wire payload, which carries no display
    /// names at all) and never updated afterward. That snapshot is why only whichever members
    /// happened to already be named contacts at that moment ever showed a real name - everyone
    /// else was stuck on their truncated address forever, even after adding/renaming them.
    private func displayName(for address: String) -> String {
        // The app's one rule (ContactsManager.displayName): your name for them, else their
        // .kachat name on testnet (KNS elsewhere), else the short address.
        contactsManager.displayName(for: address)
    }

    private func replyDisplayName(for address: String) -> String {
        address == myAddress ? AppLocalization.string("You") : displayName(for: address)
    }

    /// The message a reply quotes, as this group holds it (with its edit), or nil when it isn't
    /// loaded. The quote's sender and text come from here, never from the reply's envelope, which
    /// says whatever its author typed (audit 2026-12-10-3 M2).
    private func storedReplyOriginal(_ reply: MessageReplyContent) -> (sender: String, preview: String)? {
        guard !reply.replyToId.isEmpty else { return nil }
        let index = replyOriginalIndex
        if index.isStale {
            index.byTxId = Dictionary(cachedMessages.map { ($0.txId, $0) }, uniquingKeysWith: { first, _ in first })
            index.isStale = false
        }
        _ = replyOriginalStoreTick
        let groupId = group.id
        let replyToId = reply.replyToId
        guard let original = index.byTxId[replyToId]
                ?? groupChatService.storedOriginal(replyToId: replyToId, groupId: groupId) else {
            // not in memory: read the store once, and draw again if it's there
            if index.storeLookups.insert(replyToId).inserted {
                Task { @MainActor in
                    if await groupChatService.loadStoredOriginal(replyToId: replyToId, groupId: groupId) != nil {
                        replyOriginalStoreTick &+= 1
                    }
                }
            }
            return nil
        }
        // A hidden placeholder counts as not loaded: the quote stays neutral (audit 2026-12-10-4 M6).
        guard !ChatMessage.isHiddenPlaceholder(original.content) else { return nil }
        let edit = groupChatService.editsByGroupId[group.id]?[original.txId]
        let content = edit.map { MessageEditCodec.apply($0.text, to: original.content) } ?? original.content
        let sender: String
        if original.isOutgoing || original.senderAddress == myAddress {
            sender = AppLocalization.string("You")
        } else if let address = original.senderAddress {
            sender = displayName(for: address)
        } else {
            return nil
        }
        let preview = String(MessageReplyCodec.previewText(for: content).prefix(MessageReplyCodec.previewMaxLength * 2))
        return (sender, preview)
    }

    /// Settles the initial scroll position on cold open. A single fixed-delay retry (the previous
    /// approach) wasn't reliably enough for a large/slow-loading group history - the LazyVStack
    /// might still not have "bottom_anchor" materialized by the time it fires, silently leaving
    /// `scrollTo` a no-op and the thread resting wherever the ScrollView's default (top) landed
    /// it. This cascades through several increasing delays to keep correcting the position if a
    /// group's history arrives in more than one async batch shortly after opening (local cache,
    /// then a network catch-up merging in a few more messages).
    ///
    /// The ScrollView used to stay hidden (`opacity`, see `body`) until the *last* of these ran,
    /// unconditionally - so every cold open waited the full ~650ms before showing anything, even
    /// for a 3-message group with nothing left to correct. A later scroll-to-bottom correction is
    /// imperceptible even while visible (it's a sub-pixel-scale jump at most), whereas holding a
    /// black/blank screen for that long is not, so this now reveals right after the *first*
    /// attempt instead, while the rest keep running in the background as a safety net.
    /// Verbatim mirror of ChatDetailView's proven initial-open choreography: the list rendered
    /// EMPTY until `initialLayoutReady` (see its doc comment), the window then fills in one update
    /// with `.defaultScrollAnchor(.bottom)` doing the real bottom-pinning, and this runs a SINGLE
    /// deferred, animation-free scrollTo as a backstop before revealing. The previous multi-delay
    /// retry loop (0/0.15/0.35/0.65s) raced the LazyVStack's row realization - a late retry landed
    /// against estimated heights and stranded the viewport in empty space on open.
    private func positionInitialViewport(using proxy: ScrollViewProxy) {
        guard initialLayoutReady else { return }
        guard !initialViewportPositioned else { return }
        // Group messages are decrypted off the main actor and published asynchronously, so on first
        // appear this list can still be empty. Wait for content before positioning/revealing; the
        // onChange(of: messages.count) below re-invokes this the instant the decrypted messages
        // land, and the onAppear fallback reveals a genuinely-empty thread so it isn't blank forever.
        guard !displayedMessages.isEmpty else { return }
        DispatchQueue.main.async {
            var transaction = Transaction()
            transaction.animation = nil
            withTransaction(transaction) {
                proxy.scrollTo("bottom_anchor", anchor: .bottom)
            }
            initialViewportPositioned = true
        }
    }

    private func scrollToBottom(using proxy: ScrollViewProxy, animated: Bool, retryAfter: TimeInterval? = nil) {
        DispatchQueue.main.async {
            if animated {
                landNearBottomIfFar(using: proxy)
                withAnimation { proxy.scrollTo("bottom_anchor", anchor: .bottom) }
            } else {
                proxy.scrollTo("bottom_anchor", anchor: .bottom)
            }
        }
        // The very first call on cold open can land before the LazyVStack has actually laid out
        // "bottom_anchor" yet (a large group history takes a moment), which makes `scrollTo`
        // silently no-op - a retry a beat later (matching ChatDetailView's identical
        // `retryAfter` pattern) catches that case instead of leaving the thread open at the top.
        guard let retryAfter else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + retryAfter) {
            if animated {
                withAnimation { proxy.scrollTo("bottom_anchor", anchor: .bottom) }
            } else {
                proxy.scrollTo("bottom_anchor", anchor: .bottom)
            }
        }
    }

    /// Far from the newest message, lands a few rows short of it without animation, so the
    /// animated scroll covers the last screen only (audit 2026-11-27 C6, as the 1:1 chat).
    private func landNearBottomIfFar(using proxy: ScrollViewProxy) {
        guard let scrollView = scrollViewReference.scrollView else { return }
        let height = scrollView.bounds.height
        guard height > 0 else { return }
        let bottomOffset = scrollView.contentSize.height - height + scrollView.adjustedContentInset.bottom
        guard bottomOffset - scrollView.contentOffset.y > height * 3 else { return }
        let shown = displayedMessages
        guard shown.count > 8 else { return }
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            proxy.scrollTo(shown[shown.count - 8].id, anchor: .top)
        }
    }

    /// Drives the real `UIScrollView` directly instead of `ScrollViewProxy.scrollTo`, which
    /// doesn't reliably land while the keyboard-driven safe-area change is still settling -
    /// verbatim copy of `ChatDetailView`'s identical fix for the same problem there.
    private func pinToBottomThroughKeyboardTransition() {
        // Single settle-then-scroll instead of a 30 Hz snapping loop, to avoid fighting SwiftUI's
        // keyboard-driven safe-area animation (which shook the screen on iOS 18). Verbatim copy of
        // `ChatDetailView`'s fix - see there for the full rationale.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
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

    /// Group chat has no pagination (the full history is already in `messages`, unlike 1:1's
    /// windowed `displayedMessages`), so a jump either finds the target right away or it's
    /// genuinely gone (pruned/undelivered).
    private func jumpToReplyOriginal(txId originalTxId: String, using proxy: ScrollViewProxy) {
        // A reply to a later part of a long voice note lands on the note's one bubble.
        let txId = cachedVoiceGroups.anchorTxIdByTxId[originalTxId] ?? originalTxId
        let all = messages
        guard let targetIndex = all.firstIndex(where: { $0.txId == txId }) else {
            showToast("Original message not available.", style: .error)
            return
        }
        let target = all[targetIndex]
        // Ensure the target is inside the render window (it may be older than what's currently
        // shown) before scrolling to it - scrollTo only reaches rendered rows.
        let neededWindow = all.count - targetIndex
        if displayedMessages.count < neededWindow {
            loadedGroupMessageCount = min(neededWindow, all.count)
        }
        withAnimation {
            proxy.scrollTo(target.id, anchor: .center)
        }
        highlightedMessageID = target.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation(.easeOut(duration: 0.5)) {
                if highlightedMessageID == target.id {
                    highlightedMessageID = nil
                }
            }
        }
    }

    /// Resends the failed message in place (the same row; text, photo and audio alike). The
    /// service re-reads the live rows, marks them Sending at once, and ignores a second tap while
    /// a retry runs, so a double tap can't pay twice.
    private func retry(_ message: GroupMessage) {
        errorMessage = nil
        // A long voice note's Retry resends only its failed parts, in order.
        let failedParts = cachedVoiceGroups.groupsByAnchorId[message.id]?.failedOutgoingParts
        Task {
            do {
                if let failedParts {
                    try await groupChatService.retryGroupVoiceNoteParts(failedParts)
                    return
                }
                // In-place resend of the SAME failed message - does not create a new/duplicate one.
                try await groupChatService.retryGroupMessage(message)
            } catch {
                await MainActor.run { errorMessage = UserFacingError.message(for: error) }
            }
        }
    }

    private func showToast(_ message: String, style: ToastStyle) {
        let token = UUID()
        toastToken = token
        toastStyle = style
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }

    /// Group mirror of `ChatDetailView.chatTitleChip`: the group photo drawn over a glass name
    /// capsule that tucks under it, tapping through to Group Info. The negative spacing is what
    /// makes the two read as one piece rather than a stack.
    /// Jumps to the oldest message in the group, from a tap on the header band.
    ///
    /// A group's whole history is already in memory (it is decrypted in one pass by
    /// `loadMessages`); what stands in the way is the render window, which holds only the newest
    /// slice so the LazyVStack's content height stays stable while typing. Opening the window
    /// over everything is therefore the whole job. `isGrowingHistoryWindow` is deliberately NOT
    /// armed: it exists to pin the viewport to the BOTTOM while older rows prepend, which is the
    /// opposite of what this wants.
    ///
    /// The jump is not animated - see `ChatDetailView.jumpToChatStart` for why.
    private func jumpToGroupStart(using proxy: ScrollViewProxy) {
        let all = messages
        guard !all.isEmpty else { return }
        Haptics.impact(.light)
        loadedGroupMessageCount = all.count
        // A turn later: the rows just added to the window do not exist yet on this pass, so
        // scrolling now would resolve against the old content height.
        DispatchQueue.main.async {
            proxy.scrollTo("top_anchor", anchor: .top)
        }
    }

    private var groupTitleChip: some View {
        Button {
            showInfo = true
        } label: {
            VStack(spacing: -5) {
                Group {
                    if let hex = groupChatService.groupPhotos[group.id],
                       let img = GroupAvatar.decodedGroupPhoto(groupId: group.id, hex: hex, maxPixelSize: 180) {
                        Image(uiImage: img).resizable().scaledToFill()
                    } else {
                        ZStack {
                            Circle().fill(Color.accentColor.opacity(0.2))
                            Image(systemName: "person.3.fill")
                                .font(.scaled(size: 24))
                                .foregroundColor(.accentColor)
                        }
                    }
                }
                .frame(width: 60, height: 60)
                .clipShape(Circle())
                .zIndex(1)

                HStack(spacing: 4) {
                    Text(group.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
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
        .accessibilityLabel(Text("Group info for \(group.name)"))
    }

    /// "Today"/"Yesterday"/date pill between message groups - visually identical to 1:1 chat's
    /// `ChatDetailView.daySeparator(_:)`.
    /// Built as its own function (rather than inlined in the `ForEach`'s switch case) so the type
    /// checker isn't solving this already-huge multi-argument `GroupMessageBubbleRow` call
    /// *together* with the selection-overlay's conditional content in one expression - matches
    /// 1:1 chat's identical `messageRow`/`selectionOverlay` split in `ChatDetailView.swift`, which
    /// fixed the same "unable to type-check in reasonable time" once the overlay was added there.
    private func groupMessageRow(_ message: GroupMessage) -> some View {
        // An edited message reads with its newest text; the row itself is untouched.
        let edit = groupChatService.editsByGroupId[group.id]?[message.txId]
        let message = edit.map { message.replacingContent(MessageEditCodec.apply($0.text, to: message.content)) } ?? message
        let canEdit = message.isOutgoing && message.deliveryStatus == .sent && MessageEditCodec.isEditable(message.content)
        // The row standing for a whole long voice note: every part present, and the note's
        // combined status. Reply and react target this, its first part.
        let voiceGroup = cachedVoiceGroups.groupsByAnchorId[message.id]
        let reactions = groupChatService.reactionsByGroupId[group.id]?[message.txId] ?? []
        let replyOriginal = MessageReplyCodec.parse(message.content).flatMap { storedReplyOriginal($0) }
        let bubble = GroupMessageBubbleRow(
            message: voiceGroup?.displayMessage ?? message,
            autoLoadsLinkPreviews: GroupMessageBubbleRow.autoLoadsLinkPreviews(message),
            namesRevision: GroupDisplayNamesRevision.shared.value &+ KachatNamesRegistry.shared.identityRevision,
            group: group,
            avatarURLString: nil,
            senderDisplayName: message.senderAddress.map { $0 == myAddress ? AppLocalization.string("You") : displayName(for: $0) } ?? AppLocalization.string("Unknown"),
            myAvatarURLString: nil,
            replySenderDisplayName: replyOriginal?.sender,
            replyQuotePreview: replyOriginal?.preview,
            onCopy: showToast,
            onViewProfile: viewProfile,
            onOpenChat: { openChat(with: $0) },
            onPayInKaspa: { openChat(with: $0, paymentMode: true) },
            onCopyAddress: copyAddress,
            onHideSender: { hideSender($0) },
            onMuteSender: { muteSender($0) },
            onAvatarTap: { senderSheetTarget = SenderSheetTarget(address: $0, isOwnMessage: $0 == myAddress) },
            onRetry: { retry(message) },
            onReply: { groupChatService.startReplyTo(message) },
            onSelect: { enterSelectMode(with: message.txId) },
            reactions: reactions,
            myReactorAddress: myAddress ?? "",
            onRetryReaction: { reaction in
                Task {
                    try? await groupChatService.retryGroupReaction(targetTxId: reaction.targetTxId, groupId: group.id, emoji: reaction.emoji, action: reaction.failedAction ?? "add")
                }
            },
            onShowReactions: { reactionsSheetTarget = ReactionsSheetTarget(txId: message.txId) },
            onReact: { emoji in
                let existing = groupChatService.reactionsByGroupId[group.id]?[message.txId]?.first { $0.reactorAddress == myAddress }
                let action = existing?.emoji == emoji ? "remove" : "add"
                Task {
                    try? await groupChatService.sendGroupReaction(targetTxId: message.txId, groupId: group.id, emoji: emoji, action: action)
                }
            },
            onMoreReactions: { emojiPickerTarget = IdentifiedTxId(id: message.txId) },
            activeQuickReactionMessageId: $activeQuickReactionMessageId,
            showQuickReactionBar: activeQuickReactionMessageId == (voiceGroup?.displayMessage ?? message).id,
            shownReactionStatus: GroupMessageBubbleRow.reactionStatus(reactions, of: myAddress ?? ""),
            onJumpToReply: { pendingJumpToTxId = $0 },
            isEdited: edit != nil,
            onEdit: canEdit ? { beginEdit(message) } : nil,
            voiceParts: voiceGroup.flatMap { InlineFileSniff.isImage($0.anchor.content) ? nil : groupVoicePartsInput(for: $0) },
            photoParts: voiceGroup.flatMap { InlineFileSniff.isImage($0.anchor.content) ? groupPhotoPartsInput(for: $0) : nil }
        )
        .equatable()
        .allowsHitTesting(!isSelectingMessages)
        .padding(.leading, isSelectingMessages ? 28 : 0)

        return ZStack(alignment: .leading) {
            bubble
            groupSelectionOverlay(for: message.txId)
        }
    }

    /// The pieces of a long voice note's bubble: the parts present, in index order.
    /// Memoized per set of parts (`PartsInputMemo`): every redraw of the row parsed each part's
    /// envelope and decoded its bytes again (2026-11-25 smoothness sweep).
    private func groupVoicePartsInput(for group: GroupVoicePartGroup) -> VoiceNotePartsInput {
        PartsInputMemo.voice(count: group.count, txIds: group.parts.map { PartsInputMemo.stamp(txId: $0.txId, content: $0.content) }) { groupVoicePartsInputUncached(for: group) }
    }

    private func groupVoicePartsInputUncached(for group: GroupVoicePartGroup) -> VoiceNotePartsInput {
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
    private func groupPhotoPartsInput(for group: GroupVoicePartGroup) -> PhotoPartsInput {
        PartsInputMemo.photo(count: group.count, txIds: group.parts.map { PartsInputMemo.stamp(txId: $0.txId, content: $0.content) }) { groupPhotoPartsInputUncached(for: group) }
    }

    private func groupPhotoPartsInputUncached(for group: GroupVoicePartGroup) -> PhotoPartsInput {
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

    /// Entry point into select mode - triggered from a message's long-press "Select" menu item
    /// (not a toolbar button), pre-selecting whichever message was long-pressed.
    private func enterSelectMode(with txId: String) {
        isSelectingMessages = true
        selectedMessageIDs.insert(txId)
    }

    /// Pulled out of the `.alert(...)` call site as a plain computed property - an inline ternary
    /// nested inside string interpolation there was making the compiler unable to type-check the
    /// `.alert` expression in reasonable time (same fix as `ChatListView`'s bulk-delete alert).
    /// The selected messages, a long voice note with every part (UI4).
    private func deleteSelectedMessages() {
        var txIds = selectedMessageIDs
        for txId in selectedMessageIDs {
            if let members = cachedVoiceGroups.groupTxIdsByAnchorTxId[txId] { txIds.formUnion(members) }
        }
        groupChatService.deleteMessages(txIds, groupId: group.id)
        isSelectingMessages = false
        selectedMessageIDs = []
    }

    private var deleteMessagesAlertTitle: String {
        // One key per form, not an English "s" glued on (audit 2026-11-24 #34).
        let count = selectedMessageIDs.count
        return count == 1
            ? AppLocalization.string("Delete 1 Message?")
            : String(format: AppLocalization.string("Delete %lld Messages?"), count)
    }

    /// Selection-mode tap catcher + indicator, split out of `groupMessageRow` (see its own
    /// comment) - disables the bubble's own gestures while selecting.
    @ViewBuilder
    private func groupSelectionOverlay(for txId: String) -> some View {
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
}

private struct GroupMessageBubbleRow: View, Equatable {
    let message: GroupMessage

    /// Same rule as 1:1 chats (`ChatDetailView` passes `isAcceptedContact`): a link preview
    /// loads by itself only for your own messages and for senders you have accepted as
    /// contacts. Any group member's link auto-fetched, contacting their server from your phone
    /// (your IP address) without a tap; the rest stay tap-to-load.
    static func autoLoadsLinkPreviews(_ message: GroupMessage) -> Bool {
        if message.isOutgoing { return true }
        guard let sender = message.senderAddress,
              let contact = ContactsManager.shared.getContact(byAddress: sender) else { return false }
        return ContactsManager.shared.isAcceptedContact(contact)
    }
    let autoLoadsLinkPreviews: Bool
    /// Moves when a name the text may show does.
    let namesRevision: Int
    let group: GroupChat
    let avatarURLString: String?
    /// Resolved by `GroupChatDetailView` (which has live `contactsManager`/`knsService` access,
    /// and knows the wallet's own address for "You") - matches 1:1's identical
    /// pattern of resolving names in the parent rather than this row re-deriving them from the
    /// group roster's frozen `displayName` snapshot.
    let senderDisplayName: String
    /// Own avatar, shown on outgoing messages - `avatarButton` shows on both sides depending on
    /// `isOwnMessage`.
    let myAvatarURLString: String?
    /// The quoted message's sender as this group holds it, or nil when it isn't loaded: then the
    /// quote names nobody (audit 2026-12-10-3 M2).
    let replySenderDisplayName: String?
    /// The quoted message's own text when it's loaded; else the envelope's preview.
    var replyQuotePreview: String? = nil
    let onCopy: (String, ToastStyle) -> Void
    let onViewProfile: (String) -> Void
    let onOpenChat: (String) -> Void
    let onPayInKaspa: (String) -> Void
    let onCopyAddress: (String) -> Void
    let onHideSender: (String) -> Void
    let onMuteSender: (String) -> Void
    /// Tapping the avatar. The parent shows the sender's choices in the panel for this address (see
    /// `GroupChatDetailView.senderChoices`); the row itself no longer owns a menu.
    let onAvatarTap: (String) -> Void
    let onRetry: () -> Void
    let onReply: () -> Void
    /// Enters the chat's message multi-select mode with this message pre-selected - nil disables
    /// the "Select" context-menu action entirely (matches 1:1 chat's identical convention).
    var onSelect: (() -> Void)? = nil
    /// This message's current reactions (one per reactor), for the pill shown on its corner.
    var reactions: [GroupStore.ReactionSnapshot] = []
    /// The local wallet's address, used to find *my* reaction among `reactions` so the pill can show
    /// my reaction's status (pending → nothing, sent → green check, failed → red error + Retry).
    var myReactorAddress: String = ""
    /// Retries the local user's failed reaction on this message (nil disables the reaction Retry).
    var onRetryReaction: ((GroupStore.ReactionSnapshot) -> Void)? = nil
    /// Opens the list of who reacted. Offered from the long-press menu only when there are
    /// reactions to show.
    var onShowReactions: (() -> Void)? = nil
    /// Sends/toggles a reaction on this message - nil disables the double-tap quick-reaction bar
    /// entirely (matches 1:1 chat's `MessageBubbleView.onReact`).
    var onReact: ((String) -> Void)?
    /// Asks the SCREEN to open the full emoji picker - see `QuickReactionBarView.onMore`.
    var onMoreReactions: (() -> Void)?
    /// Shared across every bubble in the conversation (not per-bubble `@State`) - mirrors 1:1
    /// chat's identical `MessageBubbleView.activeQuickReactionMessageId` binding.
    var activeQuickReactionMessageId: Binding<UUID?> = .constant(nil)
    /// As values, so `==` sees them change.
    var showQuickReactionBar = false
    var shownReactionStatus: ChatMessage.DeliveryStatus? = nil

    /// As `MessageBubbleView`'s: the screen redraws for anything, and drew every bubble in view again with it.
    static func == (a: Self, b: Self) -> Bool {
        guard a.message == b.message, a.group == b.group, a.autoLoadsLinkPreviews == b.autoLoadsLinkPreviews, a.namesRevision == b.namesRevision else { return false }
        guard a.senderDisplayName == b.senderDisplayName, a.replySenderDisplayName == b.replySenderDisplayName,
              a.replyQuotePreview == b.replyQuotePreview, a.avatarURLString == b.avatarURLString,
              a.myAvatarURLString == b.myAvatarURLString, a.isEdited == b.isEdited, (a.onEdit == nil) == (b.onEdit == nil) else { return false }
        guard a.reactions == b.reactions, a.myReactorAddress == b.myReactorAddress, a.shownReactionStatus == b.shownReactionStatus,
              a.showQuickReactionBar == b.showQuickReactionBar else { return false }
        guard a.voiceParts?.signature == b.voiceParts?.signature, a.voiceParts?.count == b.voiceParts?.count,
              a.photoParts?.count == b.photoParts?.count, a.photoParts?.parts.count == b.photoParts?.parts.count else { return false }
        // a card for one of K's own links shows things from elsewhere. A photo or voice note (hundreds of KB) can't
        // hold one, so it isn't scanned on every compare (audit 2026-12-10 M14); a reply's envelope may double the text.
        let content = b.message.content
        guard content.utf8.count <= KaChatInternalLink.maxLinkTextBytes * 2 else { return true }
        return KaChatInternalLink.match(in: MessageReplyCodec.unwrappedText(content)) == nil
    }
    /// Called with the original message's txId when the reply quote (if any) is tapped -
    /// `GroupChatDetailView` scrolls to and highlights it.
    let onJumpToReply: (String) -> Void
    /// The text shown is an edit of what was sent (the parent swapped `content`); a small
    /// "edited" sits under the bubble. `onEdit` is offered on the user's own text bubbles only.
    var isEdited: Bool = false
    var onEdit: (() -> Void)? = nil
    /// Set on the row standing for a whole long voice note (its earliest part).
    var voiceParts: VoiceNotePartsInput? = nil
    /// Set on the row standing for a whole multi-part photo (its earliest part).
    var photoParts: PhotoPartsInput? = nil

    @EnvironmentObject var settingsViewModel: SettingsViewModel
    // No `groupChatService` here: nothing in the row reads it, and observing it redrew every
    // visible row on each of the service's updates.
    // Nor `contactsManager`: the screen observes it and redraws the rows; the names the row
    // works out itself (mentions, system lines) redraw through `IdentityChangeTicker`, batched,
    // instead of every visible bubble on each contacts publish (audit 2026-11-27 C2).
    private var contactsManager: ContactsManager { .shared }
    @ObservedObject private var identityTicker = IdentityChangeTicker.shared
    /// Long-pressing a link surfaces this instead of the bubble's message sheet (the link
    /// recognizer fires first and the menu stands down - see `LinkLongPress`); matches 1:1
    /// chat's own `linkMenuURL`.
    @State private var linkMenuURL: URL?

    private static let bubbleColor = OutgoingBubble.color

    /// Same resolution as `GroupChatDetailView.displayName(for:)` - duplicated rather than
    /// threaded down as a closure, matching this file's existing pattern of each row/screen
    /// owning a small local copy (see `GroupChatInfoView`/`HiddenGroupMembersView`).
    private func resolveDisplayName(for address: String) -> String {
        // The app's one rule (ContactsManager.displayName): your name for them, else their
        // .kachat name on testnet (KNS elsewhere), else the short address.
        contactsManager.displayName(for: address)
    }

    private var senderName: String { senderDisplayName }

    private var shouldShowRetry: Bool {
        message.isOutgoing && message.deliveryStatus == .failed
    }

    /// The local user's own reaction on this message that failed to send, if any. Only our own
    /// reactions ever carry a `.failed` status, so this uniquely finds the reaction needing the
    /// error icon + Retry (works for reactions on incoming messages too).
    private var localReaction: GroupStore.ReactionSnapshot? {
        reactions.first { $0.reactorAddress == myReactorAddress }
    }

    /// Status to show on the reaction pill. Same as `localReaction`'s status, except the green
    /// "sent" checkmark is dropped once the reaction is older than 10 minutes - it's a recent
    /// confirmation, not a permanent badge (pending/failed are always shown).
    private var pillReactionStatus: ChatMessage.DeliveryStatus? { shownReactionStatus }

    static func reactionStatus(_ reactions: [GroupStore.ReactionSnapshot], of address: String) -> ChatMessage.DeliveryStatus? {
        guard let localReaction = reactions.first(where: { $0.reactorAddress == address }) else { return nil }
        guard localReaction.deliveryStatus == .sent else { return localReaction.deliveryStatus }
        let ageMs = Int64(Date().timeIntervalSince1970 * 1000) - localReaction.blockTime
        return ageMs < 600_000 ? .sent : nil
    }

    /// Parsed once per row - present only when `message.content` is a reply envelope (matches
    /// 1:1 chat's `MessageBubbleView.replyQuote`).
    private var replyQuote: MessageReplyContent? {
        MessageReplyCodec.parse(message.content)
    }

    /// The reply's own text, or the raw content when this isn't a reply - with any `@{address}`
    /// mentions swapped back to friendly `@DisplayName` form, see `GroupMentionCodec`.
    /// Read several times per draw: the mention decoding is remembered per message (it scanned
    /// the whole content each time, tens of KB for a photo or voice part).
    private static let displayMemo: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 1_000
        return cache
    }()

    /// The text itself and the names revision are in the key: an edit keeps the id (and often
    /// the length), and renames change the decoded names (audit
    /// 2026-11-24 #10).
    private var memoKey: String {
        let raw = replyQuote?.text ?? message.content
        return "\(group.id)|\(message.id.uuidString)|\(groupMemoContentStamp(raw))|\(group.members.count)|\(KachatNamesRegistry.shared.identityRevision)|\(GroupDisplayNamesRevision.shared.value)"
    }

    private var displayContent: String {
        let raw = replyQuote?.text ?? message.content
        let key = memoKey as NSString
        if let cached = Self.displayMemo.object(forKey: key) { return cached as String }
        let text = GroupMentionCodec.decodeForDisplay(raw, members: group.members, resolveDisplayName: resolveDisplayName(for:))
        Self.displayMemo.setObject(text as NSString, forKey: key)
        return text
    }

    /// A link back into KaChat (a shared profile or payment request) in this message.
    /// Same rule as 1:1 (`MessageBubbleView.internalLink`), and it has to be claimed BEFORE the
    /// generic link path: the universal-link form is an ordinary https URL, so without this a
    /// shared post would be scraped over the network like a stranger's link instead of
    /// previewing as the post it is.
    private var internalLink: KaChatInternalLink.Match? {
        KaChatInternalLink.match(in: displayContent)
    }


    /// Members actually @mentioned in this message (their `@address` token is present in the raw text).
    private var mentionedMembers: [GroupMember] {
        let raw = replyQuote?.text ?? message.content
        // a mention is "@kaspa:..." / "@kaspatest:...": most messages have none, and skip the
        // per-member search (2026-11-25 smoothness sweep)
        guard raw.contains("@kaspa") else { return [] }
        return group.members.filter { raw.contains("@\($0.address)") }
    }

    private final class AttributedBox {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    /// `mentionAttributedContent` per message, names revision and side: it sorted the members,
    /// rewrote the text, ran the link detector and walked it per member on every redraw.
    private static let mentionMemo: NSCache<NSString, AttributedBox> = {
        let cache = NSCache<NSString, AttributedBox>()
        cache.countLimit = 400
        return cache
    }()

    /// Label to show for a mention: the person's KNS domain (what the user asked to see), else the
    /// friendly display name. Read from the synchronous KNS cache.
    private func mentionLabel(for address: String) -> String {
        return resolveDisplayName(for: address)
    }

    /// Build the message text as an AttributedString where each @mention renders as the KNS domain,
    /// accent-coloured and TAPPABLE (a `kachat-mention://<address>` link the bubble's OpenURLAction
    /// resolves to a 1:1 chat).
    private func mentionAttributedContent() -> AttributedString {
        let key = "\(memoKey)|\(message.isOutgoing)" as NSString
        if let cached = Self.mentionMemo.object(forKey: key) { return cached.value }
        let built = buildMentionAttributedContent()
        Self.mentionMemo.setObject(AttributedBox(built), forKey: key)
        return built
    }

    private func buildMentionAttributedContent() -> AttributedString {
        // Swap each @address → @label (longest address first for safety), like decodeForDisplay.
        var display = replyQuote?.text ?? message.content
        for m in group.members.sorted(by: { $0.address.count > $1.address.count }) {
            let label = mentionLabel(for: m.address)
            guard !label.isEmpty else { continue }
            display = display.replacingOccurrences(of: "@\(m.address)", with: "@\(label)")
        }
        var attributed = AttributedString(display)
        // Keep any plain URLs tappable too.
        if let detector = SharedDetectors.link {
            let nsText = display as NSString
            for match in detector.matches(in: display, options: [], range: NSRange(location: 0, length: nsText.length)) {
                guard let url = match.url, let sr = Range(match.range, in: display),
                      KaChatInternalLink.parse(url) != nil || KaChatLinkRouter.isSafeExternalLink(url) else { continue }
                let startOffset = display.distance(from: display.startIndex, to: sr.lowerBound)
                let length = display.distance(from: sr.lowerBound, to: sr.upperBound)
                let start = attributed.index(attributed.startIndex, offsetByCharacters: startOffset)
                let end = attributed.index(start, offsetByCharacters: length)
                attributed[start..<end].link = url
                attributed[start..<end].underlineStyle = .single
            }
        }
        // Link each mention's @label run to its member address.
        for m in group.members {
            let label = mentionLabel(for: m.address)
            guard !label.isEmpty else { continue }
            let token = "@\(label)"
            let enc = m.address.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? m.address
            let url = URL(string: "kachat-mention://\(enc)")
            var searchStart = display.startIndex
            while let r = display.range(of: token, range: searchStart..<display.endIndex) {
                let startOffset = display.distance(from: display.startIndex, to: r.lowerBound)
                let length = display.distance(from: r.lowerBound, to: r.upperBound)
                let start = attributed.index(attributed.startIndex, offsetByCharacters: startOffset)
                let end = attributed.index(start, offsetByCharacters: length)
                attributed[start..<end].foregroundColor = message.isOutgoing ? .white : .accentColor
                attributed[start..<end].underlineStyle = .single
                if let url { attributed[start..<end].link = url }
                searchStart = r.upperBound
            }
        }
        return attributed
    }

    /// Parsed once per row - `nil` for a plain-text message, matching 1:1 chat's content-shape
    /// sniffing (`MediaFile.from`) rather than a stored message-type field.
    private var media: MediaFile? {
        MediaFile.from(displayContent, cacheKey: message.txId)
    }

    var body: some View {
        messageContent
    }

    private var messageContent: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if !message.isOutgoing {
                avatarButton
            } else {
                Spacer(minLength: 40)
            }

            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 2) {
                // Sits directly above the bubble in normal layout flow, same as 1:1 chat's
                // `MessageBubbleView` - an `.overlay` with a manual offset gets cropped by the
                // ScrollView's own clipping instead of rendering cleanly above the row.
                if showQuickReactionBar, let onReact {
                    QuickReactionBarView(
                        emojis: settingsViewModel.settings.effectiveQuickReactionEmojis,
                        onReact: { emoji in
                            onReact(emoji)
                            activeQuickReactionMessageId.wrappedValue = nil
                        },
                        onReply: {
                            onReply()
                            activeQuickReactionMessageId.wrappedValue = nil
                        },
                        onMore: {
                            // Close the bar and hand off in one go: the screen owns the picker,
                            // so it survives this bar going away.
                            activeQuickReactionMessageId.wrappedValue = nil
                            onMoreReactions?()
                        }
                    )
                    .frame(maxWidth: .infinity, alignment: message.isOutgoing ? .trailing : .leading)
                }

                Text(senderName)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 4)

                if let replyQuote {
                    replyQuoteView(replyQuote)
                }

                // Grouped separately from `replyQuote` above so the reaction pill's overlay
                // (attached to just this Group) anchors to the actual bubble's own corner -
                // attaching it to the whole VStack instead would size/position it against
                // whichever sibling is widest, which for a reply is usually the quote banner, not
                // the (often much narrower) bubble underneath it.
                Group {
                    if let photoParts {
                        // A multi-part photo: the joined image once every part is here, else a
                        // placeholder counting them in.
                        if let joined = photoParts.joinedMedia {
                            LazyImageBubble(
                                media: joined,
                                txId: message.txId,
                                shouldShowRetry: shouldShowRetry,
                                photosBlocked: false,
                                senderDisplayName: senderName,
                                onCopy: onCopy,
                                onRetry: shouldShowRetry ? { onRetry() } : nil,
                                onReply: onReply,
                                onDoubleTap: onReact != nil ? { activeQuickReactionMessageId.wrappedValue = message.id } : nil,
                                onSelect: onSelect,
                                imageCacheKey: photoParts.imageCacheKey
                            )
                        } else {
                            PhotoPartsPlaceholderBubble(
                                input: photoParts,
                                isOutgoing: message.isOutgoing,
                                onRetry: shouldShowRetry ? { onRetry() } : nil,
                                onReply: onReply,
                                onSelect: onSelect
                            )
                            .simultaneousGesture(TapGesture(count: 2).onEnded { activeQuickReactionMessageId.wrappedValue = message.id })
                        }
                    } else if let media, media.isImage {
                        LazyImageBubble(
                            media: media,
                            txId: message.txId,
                            shouldShowRetry: shouldShowRetry,
                            photosBlocked: false,
                            senderDisplayName: senderName,
                            onCopy: onCopy,
                            onRetry: shouldShowRetry ? { onRetry() } : nil,
                            onReply: onReply,
                            onDoubleTap: onReact != nil ? { activeQuickReactionMessageId.wrappedValue = message.id } : nil,
                            onSelect: onSelect
                        )
                    } else if let voiceParts, !voiceParts.parts.isEmpty {
                        LazyMultipartAudioBubble(
                            input: voiceParts,
                            isOutgoing: message.isOutgoing,
                            txId: message.txId,
                            onRetry: shouldShowRetry ? { onRetry() } : nil,
                            onReply: onReply,
                            onSelect: onSelect
                        )
                        .simultaneousGesture(TapGesture(count: 2).onEnded { activeQuickReactionMessageId.wrappedValue = message.id })
                    } else if let media, media.isAudio, let data = media.fileData(cacheKey: message.txId) {
                        LazyAudioBubble(
                            data: data,
                            mimeType: media.mimeType,
                            isOutgoing: message.isOutgoing,
                            fileName: media.name,
                            txId: message.txId,
                            onCopy: onCopy,
                            onRetry: shouldShowRetry ? { onRetry() } : nil,
                            onReply: onReply,
                            onSelect: onSelect
                        )
                        .simultaneousGesture(TapGesture(count: 2).onEnded { activeQuickReactionMessageId.wrappedValue = message.id })
                    } else if let internalLink {
                        // A link into KaChat: the card IS the message, exactly as in 1:1 chats -
                        // text around the link is not drawn.
                        KaChatInternalLinkCardView(
                            match: internalLink,
                            txId: message.txId,
                            onSelect: onSelect,
                            onDoubleTap: onReact != nil ? { activeQuickReactionMessageId.wrappedValue = message.id } : nil
                        )
                    } else if internalLink == nil, let linkURL = MessageTextRenderPlan.firstHTTPLink(in: displayContent), MessageTextRenderPlan.isEntirelyLink(displayContent) {
                        // Message is nothing but a link - the preview card replaces the plain-text
                        // bubble entirely (matches iMessage) instead of showing both. `fallbackText`
                        // keeps the raw link visible/tappable if no preview data is ever found,
                        // rather than the message rendering as nothing at all.
                        LinkPreviewCardView(url: linkURL, txId: message.txId, fallbackText: displayContent, onSelect: onSelect, onDoubleTap: onReact != nil ? { activeQuickReactionMessageId.wrappedValue = message.id } : nil, onReply: onReply, isOutgoing: message.isOutgoing, autoFetch: autoLoadsLinkPreviews)
                    } else {
                        Group {
                            if !mentionedMembers.isEmpty {
                                // Clickable KNS-domain @mentions → open a 1:1 chat with that person.
                                Text(mentionAttributedContent())
                                    .font(.body)
                                    .foregroundColor(message.isOutgoing ? .white : .primary)
                                    .environment(\.openURL, OpenURLAction { url in
                                        if url.scheme == "kachat-mention" {
                                            let full = url.absoluteString
                                            let enc = full.hasPrefix("kachat-mention://") ? String(full.dropFirst("kachat-mention://".count)) : (url.host ?? "")
                                            let addr = enc.removingPercentEncoding ?? enc
                                            if !addr.isEmpty { onOpenChat(addr) }
                                            return .handled
                                        }
                                        // a link: its choices, as a tap on any link, once it's clear
                                        // the tap wasn't the start of a double-tap (audit 2026-12-06 L18)
                                        UsernameMention.LinkTapDelay.schedule { linkMenuURL = url }
                                        return .handled
                                    })
                            } else if MessageTextRenderPlan.prefersUIKitTextView(displayContent) {
                                LinkifiedMessageTextView(
                                    text: displayContent,
                                    isOutgoing: message.isOutgoing,
                                    isSingleEmojiOnly: false,
                                    onLinkLongPress: { url in
                                        linkMenuURL = url
                                    },
                                    onLinkDoubleTap: onReact != nil ? { activeQuickReactionMessageId.wrappedValue = message.id } : {}
                                )
                            } else {
                                Text(displayContent)
                                    .font(.body)
                                    .foregroundColor(message.isOutgoing ? .white : .primary)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(message.isOutgoing ? Self.bubbleColor : Color(.systemGray5))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .simultaneousGesture(TapGesture(count: 2).onEnded {
                            UsernameMention.LinkTapDelay.noteDoubleTap()
                            activeQuickReactionMessageId.wrappedValue = message.id
                        })
                        .messageActions(link: $linkMenuURL, linkActions: { url in
                            var actions: [MessageAction] = [.openLink { KaChatLinkRouter.openAnywhere(url, fromChat: true) }]
                            // never a Nextcloud share's address, as the message menu (audit 2026-12-06 L16)
                            if LinkPreviewService.nextcloudShareEndpoints(for: url) == nil {
                                actions.append(.copyLink {
                                    onCopy(url.absoluteString, .success)
                                    UIPasteboard.general.string = url.absoluteString
                                })
                            }
                            actions.append(.reply(onReply))
                            return actions
                        }, linkText: displayContent) {
                            var actions: [MessageAction] = [.reply(onReply)]
                            if let onEdit { actions.append(.edit(onEdit)) }
                            actions.append(.copyMessage {
                                onCopy(displayContent, .success)
                                UIPasteboard.general.string = displayContent
                            })
                            if let url = settingsViewModel.settings.kaspaExplorer.txURL(for: message.txId) {
                                actions.append(.explorer(url))
                            }
                            // The pill shows WHICH emoji are on the bubble; it has no room to
                            // say how many or from whom. In a group that is the interesting
                            // question.
                            if !reactions.isEmpty, let onShowReactions {
                                actions.append(.reactions(count: reactions.count, onShowReactions))
                            }
                            if shouldShowRetry { actions.append(.retry(onRetry)) }
                            if let onSelect { actions.append(.select(onSelect)) }
                            return actions
                        }
                        .tint(.accentColor)
                    }
                }
                .overlay(alignment: message.isOutgoing ? .bottomLeading : .bottomTrailing) {
                    if !reactions.isEmpty {
                        ReactionPillView(emojis: reactions.map { $0.emoji }, localReactionStatus: pillReactionStatus)
                            .offset(y: 10)
                    }
                }
                // Reserve the overlay pill's ~10pt overhang so it doesn't overlap the next message.
                .padding(.bottom, reactions.isEmpty ? 0 : 16)

                if media == nil,
                   internalLink == nil,
                   !MessageTextRenderPlan.isEntirelyLink(displayContent),
                   let linkURL = MessageTextRenderPlan.firstHTTPLink(in: displayContent) {
                    LinkPreviewCardView(url: linkURL, txId: message.txId, onSelect: onSelect, onDoubleTap: onReact != nil ? { activeQuickReactionMessageId.wrappedValue = message.id } : nil, onReply: onReply, isOutgoing: message.isOutgoing, autoFetch: autoLoadsLinkPreviews)
                }

                // The time under every message, and your own messages' status after it. The
                // failed label is itself the retry button (DeliveryStatusLabel).
                MessageTimeLine(date: message.timestamp) {
                    if message.isOutgoing {
                        statusIcon
                    }
                }

                if isEdited {
                    Text("edited")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                // A reaction (not the message) that failed to send - shown for reactions on any
                // message (yours or another member's), unlike the message-status row above.
                if let localReaction, localReaction.deliveryStatus == .failed {
                    Text("Retry")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.red)
                        .contentShape(Rectangle())
                        .onTapGesture { onRetryReaction?(localReaction) }
                }
            }

            if message.isOutgoing {
                avatarButton
            } else {
                Spacer(minLength: 40)
            }
        }
    }

    /// Quoted-original preview shown above a reply's own bubble - tapping it jumps to and
    /// highlights the original message, matching 1:1 chat's identical tap behavior.
    private func replyQuoteView(_ reply: MessageReplyContent) -> some View {
        VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 2) {
            // The stored original's sender, or nobody: never the name the envelope claims
            // (audit 2026-12-10-3 M2, as rooms do).
            if let replySenderDisplayName {
                Text(verbatim: replySenderDisplayName)
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundColor(.accentColor)
            } else {
                Text(AppLocalization.string("Original message not loaded"))
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundColor(.secondary)
            }
            Text(GroupMentionCodec.decodeForDisplay(replyQuotePreview ?? reply.shownPreview, members: group.members, resolveDisplayName: resolveDisplayName(for:)))
                .font(.caption)
                .italic(replySenderDisplayName == nil)
                .foregroundColor(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(message.isOutgoing ? .trailing : .leading)
        }
        .padding(8)
        .background(Color(UIColor.tertiarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: 240, alignment: message.isOutgoing ? .trailing : .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            onJumpToReply(reply.replyToId)
        }
    }

    /// The sender's avatar. Tapping it opens the sender half sheet - View Profile / Open Chat /
    /// Pay in Kaspa / Copy Address / Mute / Hide - presented by the parent. This was a popup `Menu` of bare labels; the sheet has room to
    /// say what each option does, and one sheet serves every row.
    private var avatarButton: some View {
        Button {
            if let address = message.senderAddress { onAvatarTap(address) }
        } label: {
            KNSAvatarView(
                avatarURLString: message.isOutgoing ? myAvatarURLString : avatarURLString,
                fallbackText: senderName,
                size: 32,
                // your own messages show your own (.kachat) avatar too
                contactAddress: message.isOutgoing ? (message.senderAddress ?? WalletManager.shared.currentWallet?.publicAddress) : message.senderAddress
            )
        }
        .buttonStyle(.plain)
    }

    private var statusIcon: some View {
        let status = DeliveryStatusLabel.Status(message.deliveryStatus, isOutgoing: message.isOutgoing)
        return DeliveryStatusLabel(status: status, retry: message.deliveryStatus == .failed ? onRetry : nil)
    }
}

/// Group membership. Kept intentionally minimal - member add/remove is a natural next step once
/// this is in front of you. No invite-link/join flow - every member is added directly by the
/// admin (see `GroupChatService`'s file doc for why the invite beacon was removed).
struct GroupChatInfoView: View {
    let group: GroupChat
    @EnvironmentObject var groupChatService: GroupChatService
    @EnvironmentObject var contactsManager: ContactsManager
    @EnvironmentObject var walletManager: WalletManager
    @Environment(\.dismiss) private var dismiss
    @State private var showDeleteConfirmation = false
    @State private var profileContact: Contact?
    @State private var showHiddenMembers = false
    @State private var showRename = false
    @State private var renameText = ""
    @State private var renameError: String?
    /// The name is a field in the header while renaming: in place, never a pop-up (audit 2026-12-10-6 L). A rename is
    /// paid for, so ending it asks about the fee first (`showRename`).
    @State private var renamingInPlace = false
    @FocusState private var renameFocused: Bool
    /// The fee question was answered (Save, Cancel or a tap outside). Put back unanswered (another panel was up), the
    /// field opens again with what was typed, never dropped (audit 2026-12-10-7).
    @State private var renameAnswered = false
    @State private var resendMessage: String?
    @State private var showAddMembers = false
    // Members list is a collapsed-by-default dropdown; per-member actions confirm first.
    @State private var membersExpanded = false
    @State private var memberToResend: GroupMember?
    @State private var memberToRemove: GroupMember?
    @State private var showResendAllConfirm = false
    @State private var groupPhotoPickerItem: PhotosPickerItem?
    @State private var pendingPhotoHex: String?
    @State private var showRemovePhotoConfirm = false
    @State private var groupPhotoError: String?
    /// Members whose removal is under way: their trash is off and shows progress (audit 2026-12-10-4 M9).
    @State private var removingMembers: Set<String> = []
    /// A removal's own result, never under "Resend Invites" (M9).
    @State private var removeMemberError: String?
    @State private var removeMemberDone: String?
    /// Whether the group's keys went out the quantum-safe way (`GroupChatService.isQuantumSafe`), read on appear and when
    /// the groups change, not in every body (it reads the Keychain).
    @State private var groupIsQuantumSafe = false
    @State private var showQuantumSafeInfo = false

    /// The admin-set group photo, downsampled and cached (3x the 76 pt header), or nil.
    private var groupPhotoImage: UIImage? {
        guard let hex = groupChatService.groupPhotos[group.id] else { return nil }
        return GroupAvatar.decodedGroupPhoto(groupId: group.id, hex: hex, maxPixelSize: 228)
    }

    /// Circular group avatar (photo when set, else the name's initial), with an edit badge for admins.
    private var groupHeaderAvatar: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let img = groupPhotoImage {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    ZStack {
                        Circle().fill(Color.accentColor.opacity(0.2))
                        Text(String(group.name.prefix(1)).uppercased())
                            .font(.scaled(size: 32, weight: .semibold))
                            .foregroundColor(.accentColor)
                    }
                }
            }
            .frame(width: 76, height: 76)
            .clipShape(Circle())
            if group.isAdmin {
                Image(systemName: "pencil.circle.fill")
                    .font(.scaled(size: 22))
                    .foregroundColor(.accentColor)
                    .background(Circle().fill(Color(.systemBackground)))
            }
        }
    }
    var onDeleted: (() -> Void)?

    /// Re-broadcast the current group root to a single member (or all when address is nil), then
    /// surface the result in an alert. Admin-only (guarded again in the service).
    private func resendInvites(to address: String?) {
        Task {
            do {
                if let address { try await groupChatService.resendInvite(to: address, groupId: group.id) }
                else { try await groupChatService.resendInvites(group.id) }
                await MainActor.run { resendMessage = AppLocalization.string(address == nil ? "Invites resent to all members." : "Invite resent.") }
            } catch {
                await MainActor.run { resendMessage = UserFacingError.message(for: error) }
            }
        }
    }

    /// Remove one member (admin), rotating the group key so they can't decrypt future messages.
    private func removeMember(_ member: GroupMember) {
        let address = member.address
        guard !removingMembers.contains(address) else { return }
        removingMembers.insert(address)
        let name = displayName(for: address)
        Task { @MainActor in
            defer { removingMembers.remove(address) }
            do {
                try await groupChatService.removeMember(member, from: group.id)
                removeMemberDone = String(format: AppLocalization.string("%@ was removed from the group chat"), name)
            } catch {
                removeMemberError = UserFacingError.message(for: error)
            }
        }
    }

    private var myAddress: String? { walletManager.currentWallet?.publicAddress }

    /// Other members (excludes self) — the fan-out count for admin control sends.
    private var otherMemberCount: Int { group.members.filter { $0.address != myAddress }.count }

    /// A short " Estimated network fee ≈ X KAS across N transactions." line for a confirm dialog.
    private func groupFeeSuffix(controlTx: Int, photoTx: Int = 0) -> String {
        let n = controlTx + photoTx
        let kas = groupChatService.estimateGroupActionFeeKas(groupId: group.id, controlTx: controlTx, photoTx: photoTx)
        return Self.feeSuffix(transactions: n, kas: kas)
    }

    /// Fee suffix for setting a NEW photo (estimated from its own size, not the stored one).
    private func groupPhotoFeeSuffix(hexLength: Int) -> String {
        let n = otherMemberCount
        let kas = n > 0 ? groupChatService.estimateGroupPhotoFeeKas(hexLength: hexLength, txCount: n) : nil
        return Self.feeSuffix(transactions: n, kas: kas)
    }

    /// The fee line under a group action's question, translated, one key per form (it was
    /// English with a glued "s", inside otherwise translated dialogs; audit 2026-11-24 #33/#34).
    static func feeSuffix(transactions n: Int, kas: String?) -> String {
        let line: String
        if let kas {
            line = n == 1
                ? String(format: AppLocalization.string("Estimated network fee ≈ %@ %@ across 1 transaction."), kas, KaspaUnit.symbol)
                : String(format: AppLocalization.string("Estimated network fee ≈ %@ %@ across %lld transactions."), kas, KaspaUnit.symbol, n)
        } else {
            line = n == 1
                ? AppLocalization.string("(1 network transaction.)")
                : String(format: AppLocalization.string("(%lld network transactions.)"), n)
        }
        return "\n\n" + line
    }

    /// Same resolution 1:1 and the message list use (contact alias, then KNS domain, then
    /// a generated fallback) - not `member.displayName`, which is only a one-time snapshot from
    /// when the roster was built/received and never updated afterward (see `GroupChatDetailView.
    /// displayName(for:)`'s identical doc comment). Applied uniformly to every member, including
    /// the current user's own row, rather than special-casing "You" here the way message bubbles
    /// do - this screen is about who someone *is*, not who sent a given message.
    private func displayName(for address: String) -> String {
        // The app's one rule (ContactsManager.displayName): your name for them, else their
        // .kachat name on testnet (KNS elsewhere), else the short address.
        contactsManager.displayName(for: address)
    }

    /// Header section: avatar (tappable PhotosPicker for admins), name, member count, remove-photo.
    /// Extracted from `body` so the Form's big expression stays type-checkable.
    private var groupHeaderSection: some View {
        Section {
            VStack(spacing: 8) {
                if group.isAdmin {
                    PhotosPicker(selection: $groupPhotoPickerItem, matching: .images) { groupHeaderAvatar }
                        .buttonStyle(.plain)
                } else {
                    groupHeaderAvatar
                }
                if renamingInPlace {
                    InlineRenameField(placeholder: group.name, draft: $renameText, focused: $renameFocused,
                                      font: .title3.weight(.semibold)) { finishRenameInPlace() }
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                } else {
                    Text(group.name)
                        .font(.title3).fontWeight(.semibold)
                }
                // "1 member", not "1 members" (audit 2026-12-10-3 L12)
                Text(verbatim: String(format: AppLocalization.string("%lld member%@"), Int64(group.members.count), pluralS(group.members.count)))
                    .font(.caption).foregroundColor(.secondary)
                // On the photo being set, not drawn, so an admin can still remove one that won't decode.
                if group.isAdmin && groupChatService.groupPhotos[group.id] != nil {
                    Button("Remove photo", role: .destructive) {
                        showRemovePhotoConfirm = true
                    }
                    .font(.caption)
                }
            }
            .frame(maxWidth: .infinity)
            .listRowBackground(Color.clear)
        }
    }

    /// Explicitly typed bindings keep the inline `Binding(get:set:)` closures out of the
    /// modifier chain, which is what was pushing the type-checker past its budget.
    /// Remove member's question, for the member as it is now.
    private var removeMemberNote: String {
        let afterN = max(0, otherMemberCount - 1)
        let hasPhoto = groupChatService.groupPhotos[group.id] != nil
        return String(format: AppLocalization.string("Remove %@ from the group chat? A fresh group key is issued to everyone who stays.%@"),
                      memberName(memberToRemove), groupFeeSuffix(controlTx: 2 * afterN + 1, photoTx: hasPhoto ? afterN : 0))
    }

    /// The member captured now: picking a choice clears `memberToRemove` before its action runs.
    private var removeMemberChoices: [FloatingActionMenu.Item] {
        let member = memberToRemove
        return [
            .init(title: "Yes", icon: "person.badge.minus", isDestructive: true) { if let member { removeMember(member) } },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ]
    }

    private var isRemoveMemberPresented: Binding<Bool> {
        Binding(get: { memberToRemove != nil }, set: { if !$0 { memberToRemove = nil } })
    }

    /// The photo captured now: picking a choice clears `pendingPhotoHex` before its action runs.
    private var setPhotoChoices: [FloatingActionMenu.Item] {
        let hex = pendingPhotoHex
        return [
            .init(title: "Send", icon: "photo") { if let hex { sendGroupPhoto(hex) } },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ]
    }

    /// Admin picked a new group photo: shrink to a ~10 KB JPEG and broadcast it via gctl_photo.
    private func handleGroupPhotoSelection(_ newItem: PhotosPickerItem?) {
        guard let newItem else { return }
        Task {
            do {
                guard let data = try await newItem.loadTransferable(type: Data.self),
                      let image = ChatImageAttachmentLoader.downsampledImage(from: data, maxPixel: ImagePrep.chatMaxDimension) else { return }
                let jpeg = try ImagePrep.prepareJPEGForChatMessage(image, targetBytes: 10_000)
                // Stash the compressed photo and confirm (with the estimated fee) before sending.
                await MainActor.run { pendingPhotoHex = jpeg.hexString }
            } catch {
                await MainActor.run { groupPhotoError = UserFacingError.message(for: error) }
            }
            await MainActor.run { groupPhotoPickerItem = nil }
        }
    }

    // The info screen is assembled in layers, each a separately type-checked expression:
    // form -> sheets -> member alerts -> admin alerts -> navigation chrome. Keeping the whole
    // Form + ~10 presentation modifiers in one `body` expression pushed Swift's type-checker
    // past its budget ("unable to type-check this expression in reasonable time").
    var body: some View {
        NavigationStack {
            infoFormWithAdminAlerts
                .navigationTitle("Group Info")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }

    // MARK: Layer 1 - the Form

    private var infoForm: some View {
        Form {
            // Group header: avatar + name at the very top, showing what the group currently is.
            groupHeaderSection

            Section {
                DisclosureGroup(isExpanded: $membersExpanded) {
                    ForEach(group.members) { member in
                        memberRow(member)
                    }
                } label: {
                    Text("Members (\(group.members.count))")
                }
            }

            // QUANTUM_SAFE_CHATS.md section 9: a group turns quantum-safe by itself once every member has updated K
            Section {
                Button { showQuantumSafeInfo = true } label: {
                    LabeledContent {
                        Text(groupIsQuantumSafe ? "Quantum-Safe" : "Standard")
                            .multilineTextAlignment(.trailing)
                    } label: {
                        Text("Encryption").foregroundColor(.primary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } footer: {
                if !groupIsQuantumSafe {
                    Text("Becomes quantum-safe by itself once every member has updated K.")
                }
            }
            .onAppear { groupIsQuantumSafe = groupChatService.isQuantumSafe(group.id) }
            .onReceive(groupChatService.$groups) { _ in groupIsQuantumSafe = groupChatService.isQuantumSafe(group.id) }
            .sheet(isPresented: $showQuantumSafeInfo) {
                NavigationStack { QuantumSafeChatsView(showsDone: true) }
            }

            Section {
                Button {
                    showHiddenMembers = true
                } label: {
                    Label("Hidden Users", systemImage: "eye.slash")
                }
            }

            Section {
                Button {
                    Task { await groupChatService.forceRefresh(groupId: group.id) }
                } label: {
                    Label("Refresh Messages", systemImage: "arrow.clockwise")
                }
                .disabled(groupChatService.refreshingGroupIds.contains(group.id))

                Toggle("Silent Group Chat", isOn: silentBinding)
                if MentionsFeature.enabled {
                    Toggle("Only Notify if I'm Mentioned", isOn: mentionsOnlyBinding)
                        // Silent already means "never", so the finer rule underneath it is moot.
                        .disabled(groupChatService.silentNotifications(for: group.id))
                }
            }

            if group.isAdmin {
                Section {
                    Button {
                        renameText = group.name
                        renameError = nil
                        renamingInPlace = true
                        DispatchQueue.main.async { renameFocused = true }
                    } label: {
                        Label("Rename Group", systemImage: "pencil")
                    }
                    Button {
                        showResendAllConfirm = true
                    } label: {
                        Label("Resend invites to all", systemImage: "arrow.clockwise")
                    }
                    Button {
                        showAddMembers = true
                    } label: {
                        Label("Add Members", systemImage: "person.badge.plus")
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    showDeleteConfirmation = true
                } label: {
                    Label("Delete Group", systemImage: "trash")
                }
            }
        }
    }

    /// One member row: avatar, name, Admin tag, and (for admins) resend/remove buttons.
    private func memberRow(_ member: GroupMember) -> some View {
        let memberLabel = displayName(for: member.address)
        return HStack(spacing: 12) {
            KNSAvatarView(
                avatarURLString: nil,
                fallbackText: memberLabel,
                size: 32,
                contactAddress: member.address
            )
            Text(memberLabel)
                .foregroundColor(.primary)
            Spacer()
            if member.isAdmin {
                Text("Admin")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            switch GroupChatService.shared.inviteStatus(of: member.address, in: group.id) {
            case "invited":
                Text("Invited")
                    .font(.caption)
                    .foregroundColor(.secondary)
            case "declined":
                Text("Declined")
                    .font(.caption)
                    .foregroundColor(.red)
            default:
                EmptyView()
            }
            // A membership change still owes them the group's current key (a kill or an outage
            // midway): said here, with Resend (audit 2026-12-10-5 M5).
            let notDelivered = group.isAdmin && member.address != myAddress
                && groupChatService.undeliveredMembers(in: group.id).contains(member.address)
            if notDelivered {
                Text("Not delivered")
                    .font(.caption)
                    .foregroundColor(.orange)
            }
            // Admin-only per-member actions (visible buttons, each confirmed first),
            // matching Android/desktop. .borderless so each taps independently of the row.
            if group.isAdmin && member.address != myAddress {
                // Named for VoiceOver and given a 44 pt target: icon only, they were ~20 pt
                // and unnamed (audit 2026-11-24 #39).
                if notDelivered {
                    Button { memberToResend = member } label: {
                        Text("Resend")
                            .font(.caption.weight(.bold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .tint(.accentColor)
                    .accessibilityLabel(Text("Resend invite"))
                } else {
                    Button { memberToResend = member } label: {
                        Image(systemName: "arrow.clockwise")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .tint(.accentColor)
                    .accessibilityLabel(Text("Resend invite"))
                }
                if removingMembers.contains(member.address) {
                    // the key rotation is on its way (M9)
                    ProgressView()
                        .frame(width: 44, height: 44)
                        .accessibilityLabel(Text("Removing…"))
                } else {
                    Button { memberToRemove = member } label: {
                        Image(systemName: "trash")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .tint(.red)
                    .disabled(!removingMembers.isEmpty)
                    .accessibilityLabel(Text("Remove member"))
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            profileContact = contactsManager.getContact(byAddress: member.address)
                ?? contactsManager.getOrCreateContact(address: member.address)
        }
    }

    // MARK: Layer 2 - sheets

    private var infoFormWithSheets: some View {
        infoForm
            .sheet(isPresented: isProfilePresented) {
                if let contact = profileContact {
                    NavigationStack {
                        ChatInfoView(
                            contact: profileContactBinding(fallback: contact)
                        )
                    }
                }
            }
            .fullScreenCover(isPresented: Binding(
                get: { groupChatService.refreshProgress?.groupId == group.id },
                set: { if !$0 { groupChatService.clearRefreshProgress() } }
            )) {
                GroupRefreshProgressModal(groupId: group.id)
            }
            // a route elsewhere closes these (audit 2026-12-08-5 L13)
            // the member profile too (audit 2026-12-10-2 M6)
            .closesOnRoute { showHiddenMembers = false; showAddMembers = false; profileContact = nil; showQuantumSafeInfo = false }
            .sheet(isPresented: $showHiddenMembers) {
                NavigationStack {
                    HiddenGroupMembersView(group: group)
                }
            }
            .sheet(isPresented: $showAddMembers) {
                NavigationStack {
                    AddGroupMembersView(group: group)
                }
            }
    }

    // MARK: Layer 3 - member alerts

    private var infoFormWithMemberAlerts: some View {
        infoFormWithSheets
            // already translated where it's set
            .panelNotice("Resend Invites", $resendMessage)
            // the app's panel, never a system alert (audit 2026-12-10-4 L6)
            .panelQuestion("Resend invite",
                           note: String(format: AppLocalization.string("Resend the group invite to %@?%@"),
                                        memberName(memberToResend), groupFeeSuffix(controlTx: 1)),
                           isPresented: isResendMemberPresented, choices: resendMemberChoices)
            // the app's panel (L18; a system alert before)
            .panelQuestion("Remove member", note: removeMemberNote, isPresented: isRemoveMemberPresented, choices: removeMemberChoices)
            .panelQuestion("Resend invites to all", note: resendAllNote, isPresented: $showResendAllConfirm, choices: [
                .init(title: "Send", icon: "arrow.clockwise") { resendInvites(to: nil) },
                .init(title: "Cancel", icon: "xmark", startsGroup: true),
            ])
            // a removal's own result (M9)
            .panelNotice("Couldn't remove", $removeMemberError)
            .panelNotice("Remove member", $removeMemberDone)
    }

    private var resendAllNote: String {
        let hasPhoto = groupChatService.groupPhotos[group.id] != nil
        return String(format: AppLocalization.string("Resend the group invite to every member? Use this if someone didn't receive the group.%@"),
                      groupFeeSuffix(controlTx: otherMemberCount + 1, photoTx: hasPhoto ? otherMemberCount : 0))
    }

    /// The member captured now: picking a choice clears `memberToResend` before its action runs.
    private var resendMemberChoices: [FloatingActionMenu.Item] {
        let member = memberToResend
        return [
            .init(title: "Send", icon: "arrow.clockwise") { if let member { resendInvites(to: member.address) } },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ]
    }

    /// Sends the group photo (or "" to remove it) and says when it didn't reach everyone (audit 2026-12-10-4 L5).
    private func sendGroupPhoto(_ hex: String) {
        Task { @MainActor in
            do { try await groupChatService.setGroupPhoto(group.id, photoHex: hex) }
            catch { groupPhotoError = UserFacingError.message(for: error) }
        }
    }

    // MARK: Layer 4 - admin alerts (photo, rename, delete)

    private var infoFormWithAdminAlerts: some View {
        infoFormWithMemberAlerts
            .panelNotice("Group photo", $groupPhotoError)
            .onChange(of: groupPhotoPickerItem) { newItem in
                handleGroupPhotoSelection(newItem)
            }
            // the keyboard going away ends the rename, as every in-place rename (L)
            .onChange(of: renameFocused) { focused in
                if !focused, renamingInPlace { finishRenameInPlace() }
            }
            // the new name costs a fee per member: asked in the app's panel (audit 2026-12-10-6 L)
            .panelQuestion("Rename Group",
                           note: String(format: AppLocalization.string("Every member will see the new name.%@"),
                                        groupFeeSuffix(controlTx: otherMemberCount + 1)),
                           isPresented: renameQuestionBinding, choices: [
                .init(title: "Save", icon: "checkmark") { renameAnswered = true; saveRename() },
                .init(title: "Cancel", icon: "xmark", startsGroup: true) { renameAnswered = true },
            ])
            // the app's panel, never a system alert (L6)
            .panelQuestion("Set group photo",
                           note: String(format: AppLocalization.string("Set this as the group photo for everyone?%@"),
                                        groupPhotoFeeSuffix(hexLength: pendingPhotoHex?.count ?? 0)),
                           isPresented: Binding(get: { pendingPhotoHex != nil }, set: { if !$0 { pendingPhotoHex = nil } }),
                           choices: setPhotoChoices)
            .panelQuestion("Remove group photo",
                           note: String(format: AppLocalization.string("Remove the group photo for everyone?%@"),
                                        groupFeeSuffix(controlTx: otherMemberCount)),
                           isPresented: $showRemovePhotoConfirm, choices: [
                .init(title: "Remove", icon: "trash", isDestructive: true) { sendGroupPhoto("") },
                .init(title: "Cancel", icon: "xmark", startsGroup: true),
            ])
            .panelNotice("Couldn't Rename Group", $renameError)  // (audit 2026-12-10-6 UI4)
            .panelQuestion(String(format: AppLocalization.string("Delete \"%@\""), group.name),
                           note: "This removes the group and its messages from this device. This cannot be undone, and other members won't be notified.",
                           isPresented: $showDeleteConfirmation, choices: [
                .init(title: "Delete", icon: "trash", isDestructive: true) {
                    groupChatService.deleteGroup(group.id)
                    dismiss()
                    onDeleted?()
                },
                .init(title: "Cancel", icon: "xmark", startsGroup: true),
            ])
    }

    // MARK: Typed bindings + small helpers (kept out of the view expressions on purpose)

    private var silentBinding: Binding<Bool> {
        Binding(
            get: { groupChatService.silentNotifications(for: group.id) },
            set: { groupChatService.setSilentNotifications($0, for: group.id) }
        )
    }

    private var mentionsOnlyBinding: Binding<Bool> {
        Binding(
            get: { groupChatService.mentionsOnlyNotifications(for: group.id) },
            set: { groupChatService.setMentionsOnlyNotifications($0, for: group.id) }
        )
    }

    private var isProfilePresented: Binding<Bool> {
        Binding(get: { profileContact != nil }, set: { if !$0 { profileContact = nil } })
    }

    private func profileContactBinding(fallback contact: Contact) -> Binding<Contact> {
        Binding(get: { profileContact ?? contact }, set: { profileContact = $0 })
    }

    private var isResendMemberPresented: Binding<Bool> {
        Binding(get: { memberToResend != nil }, set: { if !$0 { memberToResend = nil } })
    }

    /// The field closes; a new name (not empty, not the same) asks about the fee before it's sent.
    private func finishRenameInPlace() {
        guard renamingInPlace else { return }
        renamingInPlace = false
        renameFocused = false
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = groupChatService.groups.first(where: { $0.id == group.id })?.name ?? group.name
        guard !trimmed.isEmpty, trimmed != current else { return }
        renameAnswered = false
        showRename = true
    }

    /// `showRename`, with a question put back unanswered (refused while another panel is up, or the screen hidden)
    /// reopening the field with the typed name (audit 2026-12-10-7).
    private var renameQuestionBinding: Binding<Bool> {
        Binding(get: { showRename }, set: { shown in
            showRename = shown
            guard !shown else { return }
            // a pick sets its flag before the panel puts the binding back; checked a turn later, as `highFeeQuestion`
            DispatchQueue.main.async {
                guard !renameAnswered, !showRename, !renamingInPlace else { return }
                renameAnswered = true
                renamingInPlace = true
                DispatchQueue.main.async { renameFocused = true }
            }
        })
    }

    private func memberName(_ member: GroupMember?) -> String {
        member.map { displayName(for: $0.address) } ?? "this member"
    }

    private func saveRename() {
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        // the same name pays N+1 fees for nothing (audit 2026-12-10-4 L5)
        let current = groupChatService.groups.first(where: { $0.id == group.id })?.name ?? group.name
        guard !trimmed.isEmpty, trimmed != current else { return }
        Task {
            do {
                try await groupChatService.renameGroup(group.id, to: trimmed)
            } catch {
                renameError = UserFacingError.message(for: error)
            }
        }
    }
}

/// Eye-toggle screen for a group's hidden members - lists everyone currently hidden (see
/// `GroupChatService.groupHiddenMembers`) with a one-tap unhide, scoped to one group.
private struct HiddenGroupMembersView: View {
    let group: GroupChat
    @EnvironmentObject var groupChatService: GroupChatService
    @EnvironmentObject var contactsManager: ContactsManager
    @Environment(\.dismiss) private var dismiss

    private func displayName(for address: String) -> String {
        // The app's one rule (ContactsManager.displayName): your name for them, else their
        // .kachat name on testnet (KNS elsewhere), else the short address.
        contactsManager.displayName(for: address)
    }

    var body: some View {
        Form {
            let hidden = Array(groupChatService.hiddenMemberAddresses(for: group.id))
            if hidden.isEmpty {
                Section {
                    Text("No hidden users in this group.")
                        .foregroundColor(.secondary)
                }
            } else {
                Section("Hidden Users") {
                    ForEach(hidden, id: \.self) { address in
                        HStack(spacing: 12) {
                            KNSAvatarView(
                                avatarURLString: nil,
                                fallbackText: displayName(for: address),
                                size: 32,
                                contactAddress: address
                            )
                            Text(displayName(for: address))
                            Spacer()
                            Button("Unhide") {
                                groupChatService.unhideMember(address, in: group.id)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Hidden Users")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("Done") { dismiss() }
            }
        }
    }
}

/// Admin-only "Add Members" sheet: pick contacts who aren't already in the group and add them.
/// Each add rotates the group epoch and redistributes the new root to the whole roster (see
/// `GroupChatService.addMember`), so new members only see messages from when they join onward.
private struct AddGroupMembersView: View {
    let group: GroupChat
    @EnvironmentObject var groupChatService: GroupChatService
    @EnvironmentObject var contactsManager: ContactsManager
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var selectedAddresses: Set<String> = []
    @State private var isAdding = false
    /// "Add members?" in the app's panel (owner, 2026-12-05; a half sheet before).
    @State private var showAddConfirm = false
    /// The steps of adding, on their own half sheet (owner, 2026-11-24).
    @State private var addProgress: GroupActionProgress?
    @State private var addedAll = false
    /// Address a typed username resolved to, and the name it resolved as.
    @State private var resolvedDomainAddress: String?
    @State private var resolvedDomainName: String?
    @State private var domainNotFound: String?
    @State private var isResolvingDomain = false

    /// A group invite is encrypted to the invitee's public key, which is decoded from their
    /// address - no handshake, no prior chat, nothing but the address. Restricting this sheet to
    /// saved contacts made it look like a handshake was required to invite someone, when the only
    /// thing actually missing was somewhere to type the address.
    private var typedAddress: String? {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        let candidate = KaspaAddress.isValidOnActiveNetwork(query) ? query : resolvedDomainAddress
        guard let candidate, KaspaAddress.isValidOnActiveNetwork(candidate) else { return nil }
        guard candidate != WalletManager.shared.currentWallet?.publicAddress else { return nil }
        guard !group.members.contains(where: { $0.address == candidate }) else { return nil }
        // Already listed below as a contact, so offering it twice would just be confusing.
        guard !candidates.contains(where: { $0.address == candidate }) else { return nil }
        return candidate
    }

    /// Resolves a typed name in the background on every service, .kachat first (the ending
    /// typed, else .kachat only (the others wait under Other domains)). Anything that is already an address, or too short
    /// to be a name, is left alone.
    private func resolveTypedDomain() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        resolvedDomainAddress = nil
        resolvedDomainName = nil
        domainNotFound = nil
        guard !query.isEmpty,
              !ContactsManager.shared.isValidKaspaAddress(query),
              NameServicesClient.looksLikeName(query),
              query.count >= 2 else {
            isResolvingDomain = false
            return
        }
        isResolvingDomain = true
        Task {
            // debounce typing: the search box changes on every keystroke
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == query else { return }
            let results = await NameServicesClient.shared.resolveEverywhere(query)
            await MainActor.run {
                // The field may have moved on while the lookup was in flight.
                guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == query else { return }
                isResolvingDomain = false
                if let primary = NameServicesClient.primary(of: results, typed: query) {
                    selectResolution(primary)
                } else if !candidates.isEmpty {
                    // it matched contacts by name: not a failed lookup
                } else {
                    domainNotFound = NameServicesClient.notFoundMessage(typed: query, results: results)
                }
            }
        }
    }

    private func selectResolution(_ resolution: NameResolution) {
        // A name service's answer must be a valid address on this network (NameResolution drops
        // others too; checked again here, where it becomes the address used).
        guard let address = resolution.address, KaspaAddress.isValidOnActiveNetwork(address) else { return }
        resolvedDomainAddress = address
        resolvedDomainName = resolution.display
        domainNotFound = nil
    }

    /// What "Add members" asks: how many, then what it costs (already localized).
    private var addConfirmNote: String {
        guard showAddConfirm else { return "" }
        let k = selectedAddresses.count
        let message = k == 1
            ? AppLocalization.string("Add 1 member to the group?")
            : String(format: AppLocalization.string("Add %lld members to the group?"), k)
        let feeLine = addFeeSuffix().trimmingCharacters(in: .whitespacesAndNewlines)
        return feeLine.isEmpty ? message : message + "\n\n" + feeLine
    }

    /// Estimated total fee for adding the selected members (each add rotates the group key).
    private func addFeeSuffix() -> String {
        let k = selectedAddresses.count
        let myAddr = WalletManager.shared.currentWallet?.publicAddress
        let finalOthers = group.members.filter { $0.address != myAddr }.count + k
        let hasPhoto = groupChatService.groupPhotos[group.id] != nil
        let controlTx = k * (2 * finalOthers + 1)
        let photoTx = hasPhoto ? k * finalOthers : 0
        let n = controlTx + photoTx
        let kas = groupChatService.estimateGroupActionFeeKas(groupId: group.id, controlTx: controlTx, photoTx: photoTx)
        return GroupChatInfoView.feeSuffix(transactions: n, kas: kas)
    }

    /// Contacts not already in the group, filtered by the search box (name or address).
    private var candidates: [Contact] {
        let existing = Set(group.members.map { $0.address })
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = contactsManager.activeContacts
            .filter { !existing.contains($0.address) }
            .sorted { contactsManager.displayName(for: $0).localizedCaseInsensitiveCompare(contactsManager.displayName(for: $1)) == .orderedAscending }
        guard !query.isEmpty else { return all }
        return all.filter { contactsManager.displayName(for: $0).lowercased().contains(query) || $0.address.lowercased().contains(query) }
    }

    /// Adds each picked person in turn. Each add rotates the group key and sends it to every
    /// member, so the sheet shows who is being added and which member the new key is going to.
    /// More picked than the group has room for (audit 2026-12-17-2): creation's cap holds for adds
    /// too, as a member's phone refuses a roster past its own limit.
    private var overMemberCap: Bool {
        let members = groupChatService.groups.first { $0.id == group.id }?.members ?? group.members
        return members.filter { !$0.isAdmin }.count + selectedAddresses.count > GroupChatService.maxGroupMembers
    }

    private func addSelected() {
        let addresses = Array(selectedAddresses)
        guard !addresses.isEmpty, !overMemberCap else { return }
        isAdding = true
        let steps = addresses.map { address -> GroupActionProgress.Step in
            let name = contactsManager.getContact(byAddress: address).map { contactsManager.displayName(for: $0) }
                ?? Contact.generateDefaultAlias(from: address)
            return .init(id: address, title: String(format: AppLocalization.string("Adding %@"), name))
        }
        let progress = GroupActionProgress(
            headline: addresses.count == 1
                ? AppLocalization.string("Adding 1 member")
                : String(format: AppLocalization.string("Adding %lld members"), addresses.count),
            steps: steps
        )
        addProgress = progress
        Task { @MainActor in
            var failures = 0
            for address in addresses {
                let contact = contactsManager.getContact(byAddress: address)
                    ?? contactsManager.getOrCreateContact(address: address)
                progress.set(address, .working)
                // the members the new key goes to, counted as it goes
                let myAddress = WalletManager.shared.currentWallet?.publicAddress
                let total = (groupChatService.groups.first { $0.id == group.id }?.members ?? group.members)
                    .filter { $0.address != myAddress }.count + 1
                var sent = 0
                do {
                    try await groupChatService.addMember(contact, to: group.id) { _, phase in
                        if case .started = phase {
                            sent += 1
                            progress.setDetail(address, String(format: AppLocalization.string("Sending the new group key: %lld of %lld"), min(sent, total), total))
                        }
                    }
                    progress.set(address, .done)
                } catch let photo as GroupPhotoNotDelivered {
                    // added, and the key went out: only the photo missed some members (audit 2026-12-10-5 L5)
                    progress.set(address, .done)
                    progress.setDetail(address, photo.localizedDescription)
                } catch {
                    failures += 1
                    progress.set(address, .failed(UserFacingError.message(for: error)))
                }
            }
            isAdding = false
            addedAll = failures == 0
            progress.finish()
        }
    }

    var body: some View {
        Form {
            Section {
                TextField("Search contacts, or an address or username", text: $searchText)
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .onChange(of: searchText) { _ in resolveTypedDomain() }
                if isResolvingDomain {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Looking up username...").font(.caption).foregroundColor(.secondary)
                    }
                } else if let resolvedDomainAddress, let resolvedDomainName {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Resolved: \(resolvedDomainName)", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundColor(.green)
                        Text(verbatim: resolvedDomainAddress)
                            .font(.caption2.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else if let domainNotFound {
                    Label(domainNotFound, systemImage: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(.red)
                }
                if let typedAddress {
                    Button {
                        if selectedAddresses.contains(typedAddress) { selectedAddresses.remove(typedAddress) }
                        else { selectedAddresses.insert(typedAddress) }
                    } label: {
                        HStack(spacing: 12) {
                            // Who this is - avatar and KNS domain - the same card as create-chat.
                            AddressResolutionCard(address: typedAddress, domain: resolvedDomainAddress == typedAddress ? resolvedDomainName : nil)
                            Image(systemName: selectedAddresses.contains(typedAddress) ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(selectedAddresses.contains(typedAddress) ? .accentColor : .secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            Section {
                if contactsManager.activeContacts.isEmpty {
                    Text("You have no contacts yet. Paste an address or a username above to invite someone.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if candidates.isEmpty {
                    Group {
                        if searchText.isEmpty {
                            Text("Everyone in your contacts is already in this group.")
                        } else {
                            Text("No contacts match your search. Paste an address or a username to invite someone new.")
                        }
                    }
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(candidates, id: \.address) { contact in
                        Button {
                            if selectedAddresses.contains(contact.address) { selectedAddresses.remove(contact.address) }
                            else { selectedAddresses.insert(contact.address) }
                        } label: {
                            HStack(spacing: 12) {
                                KNSAvatarView(avatarURLString: nil, fallbackText: contactsManager.displayName(for: contact), size: 32, contactAddress: contact.address)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(contactsManager.displayName(for: contact)).foregroundColor(.primary).lineLimit(1)
                                    Text(Contact.generateDefaultAlias(from: contact.address))
                                        .font(.caption).foregroundColor(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: selectedAddresses.contains(contact.address) ? "checkmark.circle.fill" : "circle")
                                    .foregroundColor(selectedAddresses.contains(contact.address) ? .accentColor : .secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if overMemberCap {
                        Text("A group can't have more than 50 members.")
                            .foregroundColor(.red)
                    }
                    Text("New members can read messages from the moment they're added, not earlier history.")
                }
            }
        }
        .navigationTitle("Add Members")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                if isAdding {
                    ProgressView()
                } else {
                    Button(selectedAddresses.isEmpty ? "Add" : "Add (\(selectedAddresses.count))") {
                        showAddConfirm = true
                    }
                    .disabled(selectedAddresses.isEmpty || overMemberCap)
                }
            }
        }
        // The app's panel (owner, 2026-12-05; a half sheet from 2026-11-24), then the progress of
        // every add on its half sheet.
        .panelQuestion("Add members", note: addConfirmNote, isPresented: $showAddConfirm, choices: [
            .init(title: "Add", icon: "person.badge.plus") { addSelected() },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ])
        .sheet(item: $addProgress) { progress in
            GroupActionProgressSheet(progress: progress) {
                addProgress = nil
                if addedAll { dismiss() }
            }
        }
    }
}

private extension View {
    /// Matches ChatDetailView's identical compat wrapper (file-private there, so duplicated here
    /// rather than shared) - has the ScrollView start already anchored to the bottom on its very
    /// first layout pass on iOS 17+, instead of relying purely on an imperative `scrollTo` racing
    /// against the LazyVStack's own layout.
    @ViewBuilder
    func defaultScrollAnchorCompat(_ anchor: UnitPoint) -> some View {
        if #available(iOS 18.0, *) {
            // short content at the top, as ChatDetailView's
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

/// Reports the widest measured row width up the view tree - see `mentionSuggestions`'s doc
/// comment for why this explicit measurement is needed instead of just sizing-to-content.
private struct MentionRowWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}


// MARK: - Group refresh progress

/// Blocking progress for "Refresh Messages", mirroring the chat-history restore modal.
///
/// The repair walks the invite stream, then every epoch key, then each member's message stream
/// from the very beginning - which takes real time on a long-lived group. A bare spinner in a
/// settings row gave no sign any of that was happening, which is why the button read as doing
/// nothing even when it worked.
private struct GroupRefreshProgressModal: View {
    let groupId: String
    @EnvironmentObject var groupChatService: GroupChatService

    var body: some View {
        ZStack {
            Color(.systemGroupedBackground)
                .ignoresSafeArea()

            VStack(spacing: 18) {
                if case .finished(let recovered, let rejections) = groupChatService.refreshProgress?.phase {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.scaled(size: 38, weight: .medium))
                        .foregroundColor(.green)
                    Text("Refresh complete")
                        .font(.headline)
                    Text(recovered > 0
                         ? "Recovered \(recovered) message\(pluralS(recovered)) this device had not been able to read."
                         : "No new messages were recovered.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    // Says WHICH wall the repair hit, so "nothing recovered" is diagnosable
                    // rather than just disappointing.
                    if !rejections.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            if rejections.noRootForEpoch > 0 {
                                Text("\(rejections.noRootForEpoch) message\(pluralS(rejections.noRootForEpoch)) from an epoch this device holds no key for")
                            }
                            if rejections.senderNotInRoster > 0 {
                                Text("\(rejections.senderNotInRoster) from someone no longer in the group")
                            }
                            if rejections.decryptFailed > 0 {
                                Text("\(rejections.decryptFailed) that failed to decrypt")
                            }
                            if rejections.epochRootsArchived > 0 {
                                Text("Recovered \(rejections.epochRootsArchived) older epoch key\(pluralS(rejections.epochRootsArchived))")
                            }
                        }
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 2)
                    }
                    Button("Done") { groupChatService.clearRefreshProgress() }
                        .buttonStyle(.borderedProminent)
                        .padding(.top, 4)
                } else {
                    ProgressView()
                        .controlSize(.large)
                    Text("Rebuilding this group")
                        .font(.headline)
                    Text(verbatim: groupChatService.refreshProgress?.phase.label ?? AppLocalization.string("Starting"))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    Text("Re-reading the whole group from the chain, the same way importing your 12 or 24 words does. Leaving now would stop it partway.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 2)
                }
            }
            .padding(28)
            .frame(maxWidth: 340)
            .background(groupRefreshGlassBackground(cornerRadius: 24))
            .padding(.horizontal, 24)
        }
        .interactiveDismissDisabled(true)
    }
}

private func groupRefreshGlassBackground(cornerRadius: CGFloat) -> some View {
    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .fill(.regularMaterial)
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(KPalette.hairline, lineWidth: 0.8)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
}
