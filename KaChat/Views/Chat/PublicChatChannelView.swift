import SwiftUI
import AVFoundation

/// A single public chat channel's message stream + compose bar.
/// Public and unencrypted - anyone who has joined the same channel name can read and
/// post here. Reuses iOS's existing row/compose visual language rather than mirroring
/// Android's screen design, while matching its feature set (replies, per-message actions,
/// avatar actions, delivery status, date dividers, scroll-to-bottom).
struct PublicChatChannelView: View {
    let channelName: String

    @EnvironmentObject var publicChatService: PublicChatService
    @EnvironmentObject var contactsManager: ContactsManager
    @EnvironmentObject var walletManager: WalletManager
    /// The funding card's Buy Kaspa flow is open: the card stays until it closes.
    @ObservedObject private var buyKaspaFlow = BuyKaspaFlowPresence.shared
    /// The funding banner's QR is up: the banner stays (L21).
    @ObservedObject private var fundingQR = ChatFundingQRPresence.shared
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    // A sender's `.kachat` name landing redraws their rows through `contactsManager`: the registry sends
    // ContactsManager's objectWillChange when identities change (once per burst, a second
    // after it starts). Observing the registry itself redrew the room on every one of its flags.
    /// The same recorder as groups' (stop, listen, send), with public chats' limits.
    @StateObject private var recorder = VoiceNoteRecorder(policy: VoiceNotePolicy.publicChat)
    /// Translations: each row gets its own state as values from here, so a translation redraws
    /// only its row (audit 2026-11-27 C8).
    @ObservedObject private var translation = PostTranslationService.shared

    /// Voice notes go on chain, so the payload cap is the length cap.
    private var effectiveMaxRecordingDuration: TimeInterval { VoiceNotePolicy.publicChat.maxSeconds }

    private func startVoiceMessage() {
        // access off: say so and how to turn it on, as groups do (audit 2026-12-05 M4)
        if MediaAccess.microphone.isDenied {
            deniedMediaAccess = .microphone
            return
        }
        recorder.start()
    }

    @State private var deniedMediaAccess: MediaAccess?

    /// The composer's text, held by reference so a keystroke doesn't redraw the whole chat
    /// (see KaChat's `ChatDetailView.messageText`): `messageText` setter redraws, typing doesn't.
    @State private var composerBox = ComposerTextBox()
    @State private var composerHasText = false
    @State private var composerRevision = 0
    @State private var composerHeight: CGFloat = 0
    /// The account the draft was loaded for, as groups' (audit 2026-12-10-2 M12).
    @State private var draftOwnerAddress: String?
    @State private var draftSaver = ComposerDraftSaver()
    private var messageText: String {
        get { composerBox.text }
        nonmutating set {
            composerBox.text = newValue
            composerHasText = !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            composerRevision &+= 1
            saveDraftSoon()
        }
    }
    private var draftKey: String { "room:\(PublicChatChannelName.normalize(channelName))" }
    /// Saved as it's typed, so a background kill keeps it; only for the account it was typed in (audit 2026-12-10-2 M12).
    private func saveDraftSoon() {
        guard let owner = draftOwnerAddress else { return }
        let box = composerBox
        let key = draftKey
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
            }
        )
    }
    @State private var isLoadingOlder = false
    /// The first loaded message before "Load earlier messages", to stay put once older rows land.
    @State private var keepInPlaceAfterOlderLoad: String?
    @State private var isMessageFocused = false
    @State private var showDesktopEmojiPicker = false
    @State private var emojiInsertionRequest: ComposerTextView.TextInsertionRequest?
    /// The @token being typed (nil: none), for the mention suggestions (2026-11-24).
    @State private var mentionQuery: String?
    /// Someone found by looking the typed username up, who may be in no message or contact here.
    @State private var lookedUpMention: MentionCandidate?
    /// The room's senders for the @ list, by reference so filling it doesn't redraw (audit 2026-12-10-2 L13).
    @State private var mentionSenders = RoomMentionSenders()
    @State private var isSending = false
    @State private var toastMessage: String?
    /// Message whose reactor list is on screen.
    @State private var reactionsSheetTarget: ReactionsSheetTarget?
    /// The sender whose avatar was tapped; non-nil shows `senderChoices` in the panel.
    @State private var senderSheetTarget: SenderSheetTarget?
    /// Your own message picked for Delete for Everyone, waiting for the confirmation.
    @State private var deleteTarget: PublicChatMessage?
    /// Messages whose Delete for Everyone is on its way: not offered again, and dimmed (audit 2026-12-10-4 M8).
    @State private var deletingMessageIds: Set<String> = []
    private struct SenderSheetTarget: Identifiable {
        let address: String
        let isOwnMessage: Bool
        /// The message whose avatar was tapped, for Report.
        let message: PublicChatMessage
        var id: String { address }
    }
    /// A report that couldn't go to Mail; non-nil shows `contentReportFallback`.
    @State private var unsentReport: ContentReport?
    @State private var toastToken = UUID()
    /// Send Kaspa from a member's menu: the send screen with their address filled in.
    @State private var sendTarget: SendTarget?
    /// View Profile on someone else's avatar (owner, 2026-12-01): their User Info, as a group's
    /// member does. A contact made for looking only, saved once something on it is saved.
    /// The sheet is keyed by the address (`profileTarget`), not the contact: saving adds a
    /// contact with a new id, which would close and reopen a sheet keyed by the contact.
    /// `profileContact` outlives the sheet's close, so it never goes blank while it slides away
    /// (audit 2026-12-01 L12).
    @State private var profileTarget: SendTarget?
    @State private var profileContact: Contact?
    private struct SendTarget: Identifiable {
        let address: String
        var id: String { address }
    }
    @State private var isBottomAnchorVisible = true
    /// Whether the list has been on screen before: coming back from another tab (a profile opened
    /// from here, owner 2026-11-25) keeps the reader where they were, and only someone who was
    /// at the newest message is taken to the newest again.
    @State private var listHasAppeared = false
    @State private var wasAtBottomWhenHidden = true
    @State private var bottomAnchorVisibilityWorkItem: DispatchWorkItem?
    @State private var feeEstimateSompi: UInt64?
    @State private var isEstimatingFee = false
    @State private var feeEstimateLength: Int?
    @State private var feeEstimateTask: Task<Void, Never>?
    /// User-set fee, from tapping the fee pill - see KaChat's ChatDetailView.feeOverrideSompi's doc comment.
    @State private var feeOverrideSompi: UInt64?
    @State private var feeEditorText = ""
    /// The Network Fee panel under the composer, the keyboard's size (owner, 2026-12-08, as in 1:1 and groups).
    @State private var showFeePanel = false
    @State private var feePanelEditing = false
    @State private var messageFeeTier: WithdrawFeeTier = .normal
    /// The text's fee as estimated with no fee of its own: what Fast and Priority multiply.
    @State private var messageBaseFeeSompi: UInt64?
    /// A voice note's speed: every part pays its own fee times this.
    @State private var voiceFeeScale: Double = 1
    /// A text's speed, priced from the message when it goes (audit 2026-12-08 M6); a typed fee is `feeOverrideSompi`.
    @State private var textFeeScale: Double = 1
    /// A speed or typed fee waiting for "Use a High Fee?" (M4, L1).
    @State private var pendingHighScale: Double?
    /// The text fee already said yes to: Send doesn't ask again (audit 2026-12-08-3 M1). The question came from Send:
    /// "Use It" sends.
    @State private var acceptedTextScale: Double?
    /// The text Send was tapped with while a speed's estimate was still being worked out (audit 2026-12-08-6 M2).
    @State private var sendAfterEstimateText: String?
    @State private var highFeeFromSend = false

    /// No speed names what's set: none is lit (audit 2026-12-08-3 L6).
    private var feeIsCustom: Bool {
        let scale = isVoiceNoteActive ? voiceFeeScale : (feeOverrideSompi == nil ? textFeeScale : 0)
        return !WithdrawFeeTier.allCases.contains { abs(Double($0.multiplier) - scale) < 0.001 }
    }
    @State private var pendingHighFeeSompi: UInt64?
    @State private var showFeeTooHigh = false
    @State private var feePanelSnapshot: (tier: WithdrawFeeTier, override: UInt64?, text: Double, voice: Double)?
    /// Tap-a-reply-quote-to-jump-to-original - mirrors KaChat's `ChatDetailView`/KaChat's `GroupChatDetailView`'s
    /// identical pair. `PublicChatMessage.id` is already the wire txId, unlike 1:1/group's `UUID`
    /// row ids, so this stays a `String` throughout.
    @State private var pendingJumpToTxId: String?
    /// Opened at a message the search found: straight there, no ride past the ones between.
    @State private var jumpLandsAtOnce = false
    /// Set by a tap on the header band, consumed inside the `ScrollViewReader` (which is where
    /// the proxy lives). Mirrors how `pendingJumpToTxId` reaches the same place.
    @State private var pendingJumpToStart = false
    /// The latest `settleAtBottom` run; a newer one (or nil) retires the older one's passes.
    @State private var bottomSettleToken: UUID?
    @State private var showRoomInfo = false
    @State private var showOwnRoomExplainer = false
    /// The bell in the top-right corner: the room's notifications, in the app's panel.
    @State private var showNotifySheet = false
    @State private var highlightedMessageID: String?
    /// Which message (if any) currently has its double-tap quick-reaction bar open - mirrors
    /// group chat's identical KaChat's `GroupChatDetailView.activeQuickReactionMessageId`, except public chat
    /// row ids are the wire txId `String` rather than a local `UUID`.
    @State private var activeQuickReactionMessageId: String?
    /// The message whose full emoji picker is open. Owned by the SCREEN, not by the reaction bar.
    @State private var emojiPickerTarget: IdentifiedTxId?

    private var myAddress: String? {
        walletManager.currentWallet?.publicAddress
    }

    private func emojiPickerSheet(targetTxId: String) -> some View {
        EmojiReactionPicker { emoji in
            togglePublicChatReaction(targetTxId: targetTxId, emoji: emoji)
        }
    }

    /// Adds the reaction, or removes it when it is the one already on this message from us -
    /// the same toggle the quick bar performs.
    private func togglePublicChatReaction(targetTxId: String, emoji: String) {
        let reactions = publicChatService.reactions(forChannel: channelName)[targetTxId] ?? []
        let mine = reactions.first { $0.reactorAddress == myAddress }
        let action = mine?.emoji == emoji ? "remove" : "add"
        Task {
            try? await publicChatService.sendPublicChatReaction(
                channel: channelName,
                targetTxId: targetTxId,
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

    // Split into four expressions rather than one 14-modifier chain. The type checker solves a
    // view's whole modifier chain as a SINGLE expression, and this one had grown past what it
    // will spend on that ("unable to type-check this expression in reasonable time"). Same split,
    // for the same reason, as KaChat's ChatListView's.
    var body: some View {
        chrome
        .modifier(TakesMessageJump(isHere: { $0 == .room(PublicChatChannelName.normalize(channelName)) }, go: goToFoundMessage))
        .onAppear {
            publicChatService.acquire(channelName)
            draftOwnerAddress = walletManager.currentWallet?.publicAddress.lowercased()
            // What was typed here last time, exactly as 1:1 chats do.
            if messageText.isEmpty {
                let saved = ChatService.shared.draft(for: draftKey)
                if !saved.isEmpty {
                    messageText = saved
                    scheduleFeeEstimate(for: saved)
                }
            }
        }
        .onDisappear {
            // read before the bottom marker's own (delayed) disappear clears it
            wasAtBottomWhenHidden = isBottomAnchorVisible
            draftSaver.cancel()
            // only for the account it was typed in, as groups' (audit 2026-12-10-2 M12)
            if let draftOwnerAddress, draftOwnerAddress == walletManager.currentWallet?.publicAddress.lowercased() {
                ChatService.shared.setDraft(messageText, for: draftKey)
            }
            // Leaving the room mid-recording: nothing is sent, the file goes, and the audio
            // session is given back.
            if isVoiceNoteActive { recorder.cancel() }
            // a voice note playing here stops with the room (audit 2026-12-10-2 L13)
            PublicChatMultipartAudioPlayer.stopAllPlayback()
            publicChatService.release(channelName)
        }
        .task {
            // What the translation service can serve, so Translate is offered only for a
            // language pair that can succeed. No-op after the first answer.
            PostTranslationService.shared.refreshSupportedLanguages()
        }
        .onChange(of: recorder.state) { state in
            switch state {
            case .failed(let message):
                showToast(message)
                feeEstimateSompi = nil
            case .recording:
                updateRecordingFeeEstimate(elapsedSeconds: 0)
            case .idle:
                feeEstimateSompi = nil
            case .ready:
                // the exact fee of the parts it goes as
                if let sizes = recorder.readyPartSizes {
                    feeEstimateSompi = publicChatService.estimatePublicChatVoiceFee(channel: channelName, partSizes: sizes)
                }
            case .encoding:
                break
            }
        }
    }

    /// Toasts, sheets and the fee alert.
    private var chrome: some View {
        navigation
        .toast(message: toastMessage, style: .success)
        .mediaAccessAlert($deniedMediaAccess)
        .contentReportFallback($unsentReport)
        // Extracted, like the group screen's: inline, these inside an already-long modifier
        // chain are the kind of expression the type checker gives up on.
        .panelQuestion(senderPanelTitle, note: senderSheetTarget?.address ?? "", isPresented: senderPanelShown,
                       choices: senderChoices(for: senderSheetTarget))
        .panelQuestion(notifyPanelTitle, note: notifyPanelNote, isPresented: $showNotifySheet, choices: notifyChoices)
        // a route elsewhere closes this room's sheets (audit 2026-12-10-2 M6)
        .closesOnRoute {
            emojiPickerTarget = nil; reactionsSheetTarget = nil; showOwnRoomExplainer = false
            sendTarget = nil; profileTarget = nil
        }
        .sheet(item: $emojiPickerTarget) { target in
            emojiPickerSheet(targetTxId: target.id)
        }
        .sheet(item: $reactionsSheetTarget) { target in
            ReactionsSheet(
                entries: (publicChatService.reactions(forChannel: channelName)[target.txId] ?? [])
                    .map { ReactionsSheet.Entry(emoji: $0.emoji, reactorAddress: $0.reactorAddress) },
                myAddress: myAddress ?? "",
                displayName: { displayName(for: $0) },
                avatarURL: { _ in nil }
            )
        }
        // the app's panel (L18; a system alert before)
        .panelQuestion("Delete for Everyone?",
                       note: "It goes from this room for everyone using K. It stays on the Kaspa network, where anyone reading the chain can still find it. Deleting costs a small network fee.",
                       isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
                       choices: deleteForEveryoneChoices)
        // the fee panel's watchers
        .onChange(of: isMessageFocused) { focused in
            if focused, showFeePanel { showFeePanel = false }
        }
        .onChange(of: feeEstimateSompi) { estimate in
            if feeOverrideSompi == nil, !isVoiceNoteActive, let estimate { messageBaseFeeSompi = estimate }
        }
        // the estimate a waiting Send needed is in (M2)
        .onChange(of: isEstimatingFee) { estimating in
            guard !estimating, let tapped = sendAfterEstimateText else { return }
            sendAfterEstimateText = nil
            guard messageText.trimmingCharacters(in: .whitespacesAndNewlines) == tapped, textFeeScale > 1.0001 else { return }
            if feeEstimateSompi != nil {
                DispatchQueue.main.async { send() }
            } else {
                showToast(AppLocalization.string("Couldn't reach the network. Try again in a moment."))
            }
        }
        .onChange(of: isVoiceNoteActive) { _ in
            voiceFeeScale = 1
            textFeeScale = 1
            messageFeeTier = .normal
        }
        // the app's panel, never a system alert (audit 2026-12-08-4 L28)
        .feeTooHighNotice(isPresented: $showFeeTooHigh, onDismiss: { syncFeeTier() })
        .highFeeQuestion(isPresented: pendingHighScale != nil || pendingHighFeeSompi != nil,
                         note: KaspaUnit.label(String(format: AppLocalization.string("%@ KAS is much more than the network needs to send a message."), locale: AppLocalization.locale, formatKasExact(pendingHighFeeSompi ?? FeeSpeed.scaled(speedBaseSompi ?? 0, pendingHighScale ?? 1)))),
                         onUse: {
                             let fromSend = highFeeFromSend
                             highFeeFromSend = false
                             if let scale = pendingHighScale {
                                 setScale(scale)
                                 // a text's fee said yes to isn't asked about again, and from Send it goes (audit 2026-12-08-3 M1);
                                 // by its speed, so an estimate landing meanwhile doesn't ask again (2026-12-08-4 L30)
                                 if !isVoiceNoteActive { acceptedTextScale = scale }
                             } else if let sompi = pendingHighFeeSompi { applyFeeOverride(sompi) }
                             pendingHighScale = nil
                             pendingHighFeeSompi = nil
                             syncFeeTier()
                             if fromSend { DispatchQueue.main.async { send() } }
                         },
                         onCancel: {
                             highFeeFromSend = false
                             pendingHighScale = nil
                             pendingHighFeeSompi = nil
                             syncFeeTier()
                         })
    }

    private var roomNotifyEnabled: Bool {
        let normalized = PublicChatChannelName.normalize(channelName)
        return publicChatService.channels.first { $0.channelName == normalized }?.notifyEnabled ?? false
    }

    /// The panel behind the bell (owner, 2026-12-05; a half sheet before): what notifications do in
    /// this room, and the switch, Cancel last.
    private var notifyPanelTitle: String { "#\(PublicChatChannelName.normalize(channelName))" }

    private var notifyPanelNote: String {
        guard showNotifySheet else { return "" }
        let isTracked = PublicChatService.isIndexerTracked(channelName)
        return roomNotifyEnabled
            ? (isTracked ? "You're notified of new messages here, even when the app is closed."
                         : "You're notified of new messages here while the app is open.")
            : "New messages here don't notify you. The room still updates when you open it."
    }

    private var notifyChoices: [FloatingActionMenu.Item] {
        guard showNotifySheet else { return [] }
        let isTracked = PublicChatService.isIndexerTracked(channelName)
        let on = roomNotifyEnabled
        return [
            .init(title: on ? "Turn Off Notifications" : "Turn On Notifications",
                  hint: on
                      ? "No notification for new messages in this room."
                      : (isTracked ? "Notifies you of new messages, even when the app is closed."
                                   : "Notifies you of new messages while the app is open."),
                  icon: on ? "bell.slash" : "bell", showsHint: true) {
                publicChatService.setNotifyEnabled(!on, forChannel: channelName)
                Haptics.selection()
            },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ]
    }

    /// Title, toolbar and everything this room can push or present onto.
    private var navigation: some View {
        conversation
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(activeReply != nil)
        .background(SwipeBackEnabler(enabled: activeReply != nil))
        .toolbar {
            if activeReply != nil {
                ToolbarItem(placement: .navigationBarTrailing) { ReplyCloseButton(action: closeReply) }
            } else {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                // A room you made yourself: what "public" does and does not mean here. Rooms the
                // indexer tracks keep their history there, so they need no such warning.
                if !PublicChatService.isIndexerTracked(channelName) {
                    Button {
                        showOwnRoomExplainer = true
                    } label: {
                        Image(systemName: "info.circle")
                    }
                    .accessibilityLabel("About this room")
                }
                // This room's notifications, one tap away - the same switch the Public Chats
                // list offers in its room menu.
                Button {
                    showNotifySheet = true
                } label: {
                    Image(systemName: roomNotifyEnabled ? "bell.fill" : "bell.slash")
                }
                .accessibilityLabel(roomNotifyEnabled ? "Notifications on" : "Notifications off")
            }
            }
        }
        .sheet(isPresented: $showOwnRoomExplainer) {
            VStack(alignment: .leading, spacing: 14) {
                Text("About this room")
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 24)
                Text("No one can see your messages in here unless they are also active in the room at the same time.")
                Text("If you want messages to persist and be seen by anyone who joins, you need to run your own indexer and have users add it to the room.")
                Spacer(minLength: 0)
            }
            .font(.body)
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .fittedSheetDetent(estimate: 280)
            .presentationDragIndicator(.visible)
        }
        // Empty, because the name is drawn by `roomTitleChip` in the list's top inset now - same
        // arrangement as 1:1 and group threads.
        .navigationTitle("")
        .navigationDestination(isPresented: $showRoomInfo) {
            PublicChatRoomInfoView(channelName: channelName)
        }
        .sheet(item: $sendTarget) { target in
            NavigationStack {
                WithdrawKaspaView(fromAddress: myAddress ?? "", availableBalanceSompi: nil, prefillAddress: target.address)
            }
        }
        .sheet(item: $profileTarget) { target in
            NavigationStack {
                ChatInfoView(
                    contact: Binding(
                        get: {
                            if let shown = profileContact, shown.address == target.address { return shown }
                            return contactsManager.getContact(byAddress: target.address)
                                ?? Contact(address: target.address, isAutoAdded: true)
                        },
                        set: { profileContact = $0 }
                    )
                )
            }
        }
    }

    /// The message list with the compose bar held above the keyboard.
    private var conversation: some View {
        messageList
            // the message being replied to, over the blurred room (owner, 2026-12-25)
            .replyMode(activeReply, id: \.id, date: { Date(timeIntervalSince1970: Double($0.blockTime) / 1000) }, inset: 16, raise: shouldShowFeeBubble ? 26 : 0, onClose: closeReply) {
                messageRow($0, voiceNote: publicChatService.voiceNotes(forChannel: channelName).notesByAnchorId[$0.id])
            }
            // The room's name rides above the list as a pinned inset rather than as a navigation
            // bar title, which is what 1:1 and group threads already do - so all three headers
            // are now the same piece of furniture. It also gives the band either side of the name
            // somewhere to live: tapping there jumps to the first message in the room.
            .safeAreaInset(edge: .top, spacing: 0) {
                // Icon and name open Room Info; the space either side jumps to the first
                // message.
                VStack(spacing: 0) {
                roomTitleChip
                    .chatHeaderTapBand(
                        onChip: { showRoomInfo = true },
                        onBand: { jumpToRoomStart() }
                    )
                    // Reaches up into the navigation bar's row so the icon sits level with the
                    // back button. Bounded at -52 for the same reason as the other two: the inset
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
            // Hosting the compose bar as a real `safeAreaInset` (rather than a floating ZStack
            // overlay with a manually-tracked keyboard offset) is what guarantees it always sits
            // flush above the keyboard on every device - this is the mechanism SwiftUI itself
            // uses for keyboard avoidance, so there's no custom math to get wrong. See
            // KaChat's ChatDetailView's identical fix for why the old floating approach left a gap.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    composeBar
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
                .padding(.bottom, 2)
            }
    }

    /// The room's name as one tappable chip into Room Info - the same piece 1:1 and group threads
    /// put at the top of their own lists. Its own view, not spelled out inline: doing that here
    /// pushed this file past the type checker's budget once already.
    private var roomTitleChip: some View {
        PublicChatRoomTitleChip(channelName: channelName) { showRoomInfo = true }
    }

    /// Jumps to the oldest message loaded, from a tap on the header band (Load earlier messages
    /// is there). The scroll itself has to happen where the proxy is, hence the pending flag.
    private func jumpToRoomStart() {
        guard !publicChatService.messages(forChannel: channelName).isEmpty else { return }
        Haptics.impact(.light)
        pendingJumpToStart = true
    }

    @State private var arrivals = ChatArrivals()

    private var messageList: some View {
        let messages = publicChatService.messages(forChannel: channelName)
        // A long voice note is one bubble at its first part; its other parts aren't drawn.
        let voiceNotes = publicChatService.voiceNotes(forChannel: channelName)
        let shownMessages = voiceNotes.hiddenIds.isEmpty
            ? messages
            : messages.filter { !voiceNotes.hiddenIds.contains($0.id) }
        return Group {
            if messages.isEmpty {
                emptyState
            } else {
                ScrollViewReader { proxy in
                    ZStack(alignment: .bottomTrailing) {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                // Landing marker for the header's "jump to the first message" tap.
                                Color.clear
                                    .frame(height: 1)
                                    .id("top_anchor")
                                // The room holds its newest window in memory; this widens it.
                                if publicChatService.hasOlderMessages(forChannel: channelName) {
                                    Button {
                                        guard !isLoadingOlder else { return }
                                        isLoadingOlder = true
                                        keepInPlaceAfterOlderLoad = messages.first?.id
                                        bottomSettleToken = nil
                                        let countBefore = messages.count
                                        Task {
                                            let loaded = await publicChatService.loadOlderMessages(forChannel: channelName)
                                            isLoadingOlder = false
                                            if !loaded { showToast("Couldn't load more") }
                                            // Nothing older came: no count change will clear the
                                            // anchor, which would keep new messages from scrolling.
                                            if publicChatService.messages(forChannel: channelName).count == countBefore {
                                                keepInPlaceAfterOlderLoad = nil
                                            }
                                        }
                                    } label: {
                                        HStack(spacing: 6) {
                                            if isLoadingOlder { ProgressView().controlSize(.small) }
                                            Text(isLoadingOlder ? "Loading…" : "Load earlier messages")
                                        }
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(.accentColor)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                    }
                                    .buttonStyle(.plain)
                                }
                                let _ = arrivals.see(shownMessages.suffix(12).map { ($0.id, $0.senderAddress != myAddress) })
                                ForEach(Array(shownMessages.enumerated()), id: \.element.id) { index, message in
                                    if shouldShowDateDivider(at: index, in: shownMessages) {
                                        dateDivider(for: message.blockTime)
                                    }
                                    messageRow(message, voiceNote: voiceNotes.notesByAnchorId[message.id])
                                        .sentFlight(id: message.id, time: message.blockTime, isOutgoing: message.senderAddress == myAddress, arrivals: arrivals)
                                }
                                // Debounced rather than setting `isBottomAnchorVisible` directly:
                                // this 1pt marker can appear/disappear many times per second
                                // during a fast scroll/fling as it crosses the lazy-loaded
                                // viewport edge, and since it drives an `.animation(value:)` below,
                                // each flip was re-triggering a full transition rapid-fire enough
                                // to pin the main thread and freeze the app.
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
                            .padding(.horizontal)
                            .padding(.vertical, 8)
                        }
                        // A reader's own scroll retires the settle passes at once: they pulled a
                        // reader flicking up in the first second back down (owner, 2026-11-28).
                        .modifier(OnUserScroll { bottomSettleToken = nil })
                        .onChange(of: messages.count) { _ in
                            // `messages` is still the list from before the change in here
                            let newest = publicChatService.messages(forChannel: channelName).last
                            // Older messages arriving at the top must not throw the reader to
                            // the bottom: keep the message that was first in view where it was.
                            if let anchor = keepInPlaceAfterOlderLoad {
                                keepInPlaceAfterOlderLoad = nil
                                proxy.scrollTo(anchor, anchor: .top)
                            } else if newest.map({ $0.senderAddress == myAddress && $0.id.hasPrefix("pending_") }) == true {
                                // just sent: its flight moves the list
                            } else if isBottomAnchorVisible, arrivals.hasNew {
                                SendFlight.shared.arrive { scrollToBottom(using: proxy, animated: true) }
                            } else if isBottomAnchorVisible {
                                // History paging in above a freshly opened room: someone at the
                                // bottom stays there instead of being left in the history.
                                scrollToBottom(using: proxy, animated: false)
                                settleAtBottom(using: proxy)
                            }
                        }
                        // To the bottom only when the NEWEST message changed. This was on the
                        // count, so every history page a freshly opened room paged in (older
                        // rows, landing at the top) ran an animated scroll to the bottom -
                        // stutter while the room filled, and a reader scrolled up into that
                        // history kept being thrown back down.
                        .onChange(of: messages.last?.id) { _ in
                            guard keepInPlaceAfterOlderLoad == nil else { return }
                            // Someone reading further up stays where they are; your own message
                            // still brings you down to it.
                            let newest = publicChatService.messages(forChannel: channelName).last
                            let isOwn = newest != nil && newest?.senderAddress == myAddress
                            guard isBottomAnchorVisible || isOwn else { return }
                            if isOwn, newest?.id.hasPrefix("pending_") == true {
                                SendFlight.shared.land { scrollToBottom(using: proxy, animated: true) }
                            } else if isOwn, let time = newest?.blockTime, SendFlight.shared.hasJustFlown(time) {
                                // only its id changed, as it went out
                            } else if arrivals.hasNew {
                                SendFlight.shared.arrive { scrollToBottom(using: proxy, animated: true) }
                            } else {
                                scrollToBottom(using: proxy, animated: true)
                            }
                        }
                        .onChange(of: pendingJumpToTxId) { id in
                            guard let id else { return }
                            bottomSettleToken = nil
                            jumpToReplyOriginal(id: id, in: messages, using: proxy, animated: !jumpLandsAtOnce)
                            pendingJumpToTxId = nil
                            jumpLandsAtOnce = false
                        }
                        .onChange(of: pendingJumpToStart) { jump in
                            guard jump else { return }
                            pendingJumpToStart = false
                            bottomSettleToken = nil
                            // Not animated: see KaChat's `ChatDetailView.jumpToChatStart` for why a long
                            // animated ride across a whole history is worse than landing.
                            proxy.scrollTo("top_anchor", anchor: .top)
                        }
                        .onAppear {
                            defer { listHasAppeared = true }
                            if takeJumpRoute(in: messages) { return }
                            guard !listHasAppeared || wasAtBottomWhenHidden else { return }
                            scrollToBottom(using: proxy, animated: false)
                            settleAtBottom(using: proxy)
                        }
                        // a mention in Profile's bell for this room, while it's already open
                        .onReceive(NotificationCenter.default.publisher(for: .openPublicChat)) { _ in
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                _ = takeJumpRoute(in: publicChatService.messages(forChannel: channelName))
                            }
                        }
                        // Tapping into the composer scrolls to the newest message rather than
                        // letting the keyboard rise over wherever you happened to be reading.
                        // You opened the composer to reply to the room as it stands now.
                        .onChange(of: isMessageFocused) { focused in
                            // a reply to something further up leaves the room where it is
                            guard focused, activeReply == nil || isBottomAnchorVisible else { return }
                            // A turn later: the keyboard is still animating up, and the list has
                            // not been resized yet, so scrolling now lands short of the bottom.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                scrollToBottom(using: proxy, animated: true)
                            }
                        }
                        // Same interactive drag-down keyboard dismissal as KaChat's ChatDetailView - the
                        // room's keyboard had no way down other than sending a message.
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
                            // quick-reaction bar is open - mirrors 1:1/group chat's identical gesture.
                            TapGesture().onEnded {
                                if activeQuickReactionMessageId != nil {
                                    activeQuickReactionMessageId = nil
                                }
                            }
                        )

                        if !isBottomAnchorVisible, activeReply == nil {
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
                            .padding(.bottom, 12)
                            .transition(.opacity.combined(with: .scale(scale: 0.8)))
                            .animation(.easeInOut(duration: 0.2), value: isBottomAnchorVisible)
                        }
                    }
                }
            }
        }
    }

    /// Tap-a-reply-quote-to-jump-to-original, when it's among the messages loaded.
    private func jumpToReplyOriginal(id rawId: String, in messages: [PublicChatMessage], using proxy: ScrollViewProxy,
                                     animated: Bool = true) {
        // A reply to a hidden part of a long voice note goes to the note's one bubble.
        let id = publicChatService.voiceNotes(forChannel: channelName).anchorIdByPartId[rawId] ?? rawId
        guard messages.contains(where: { $0.id == id }) else {
            showToast("Original message not available.")
            return
        }
        if animated {
            withAnimation { proxy.scrollTo(id, anchor: .center) }
        } else {
            proxy.scrollTo(id, anchor: .center)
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

    /// Opened from a message the search found. It's on this phone, so the room goes back to it from its own store, however
    /// old it is: paging the indexer to it was slow, and the room's first read then hid it (audit 2026-12-26 M6).
    @MainActor
    private func goToFoundMessage(_ id: String) async {
        let isLoaded = { publicChatService.messages(forChannel: channelName).contains { $0.id == id } }
        guard await TakesMessageJump.wait(3, until: { publicChatService.isViewing(channel: channelName) }) else { return }
        _ = await publicChatService.showHeldMessage(id, inChannel: channelName)
        _ = await TakesMessageJump.wait(1, until: isLoaded)
        // the push over, and the rows there
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard !Task.isCancelled else { return }
        jumpLandsAtOnce = true
        pendingJumpToTxId = id
    }

    private func goToMention(_ id: String) async {
        let isLoaded = { publicChatService.messages(forChannel: channelName).contains { $0.id == id } }
        guard await TakesMessageJump.wait(3, until: { publicChatService.isViewing(channel: channelName) }) else { return }
        _ = await publicChatService.showHeldMessage(id, inChannel: channelName)
        guard await TakesMessageJump.wait(4, until: isLoaded) else { return }
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard publicChatService.isViewing(channel: channelName) else { return }
        jumpLandsAtOnce = true
        pendingJumpToTxId = id
    }

    /// A mention tapped in Profile's bell for this room (`PublicChatJumpRoute`): to that message,
    /// once the list has laid out. False when there's none for this room.
    private func takeJumpRoute(in messages: [PublicChatMessage]) -> Bool {
        guard let route = PublicChatJumpRoute.pending,
              PublicChatChannelName.normalize(route.channel) == PublicChatChannelName.normalize(channelName) else { return false }
        PublicChatJumpRoute.pending = nil
        // not in the loaded window: the room opens as usual, then goes to it from this phone's own copy, or once it's in (audit
        // 2026-12-28: it stayed at the bottom)
        guard messages.contains(where: { $0.id == route.txId }) else {
            Task { await goToMention(route.txId) }
            return false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { pendingJumpToTxId = route.txId }
        return true
    }

    /// The first scroll to the bottom runs while the lazy rows are still being measured, so a
    /// room opened for the first time landed a few messages short of the newest (audit
    /// 2026-11-27 T1). A few more unanimated scrolls in the next second finish the job, unless
    /// something else has taken the scroll meanwhile: a jump, older messages loading or the
    /// composer. One second is short enough not to fight a reader scrolling up.
    private func settleAtBottom(using proxy: ScrollViewProxy) {
        let token = UUID()
        bottomSettleToken = token
        for delay in [0.25, 0.6, 1.1] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard bottomSettleToken == token, keepInPlaceAfterOlderLoad == nil,
                      pendingJumpToTxId == nil, !pendingJumpToStart, highlightedMessageID == nil,
                      !isMessageFocused else { return }
                proxy.scrollTo("bottom_anchor", anchor: .bottom)
            }
        }
    }

    private func scrollToBottom(using proxy: ScrollViewProxy, animated: Bool) {
        DispatchQueue.main.async {
            if animated {
                withAnimation { proxy.scrollTo("bottom_anchor", anchor: .bottom) }
            } else {
                proxy.scrollTo("bottom_anchor", anchor: .bottom)
            }
        }
    }

    private func shouldShowDateDivider(at index: Int, in messages: [PublicChatMessage]) -> Bool {
        guard index > 0 else { return true }
        let previous = Date(timeIntervalSince1970: Double(messages[index - 1].blockTime) / 1000)
        let current = Date(timeIntervalSince1970: Double(messages[index].blockTime) / 1000)
        return !Calendar.current.isDate(previous, inSameDayAs: current)
    }

    private func dateDivider(for blockTime: Int64) -> some View {
        let date = Date(timeIntervalSince1970: Double(blockTime) / 1000)
        return HStack {
            Spacer()
            Text(formatDateDivider(date))
                .font(.caption2)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Color(UIColor.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Spacer()
        }
        .padding(.vertical, 8)
    }

    private func formatDateDivider(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return AppLocalization.string("Today") }
        if calendar.isDateInYesterday(date) { return AppLocalization.string("Yesterday") }
        return SharedFormatting.chatDayLabel(date)
    }

    /// Reply text -> the underlying content, or voice-message placeholder if applicable.
    private func displayContent(for message: PublicChatMessage) -> (text: String, replyQuote: MessageReplyContent?) {
        if let reply = MessageReplyCodec.parse(message.content) {
            return (reply.text, reply)
        }
        return (message.content, nil)
    }

    private func replyQuote(for message: PublicChatMessage) -> MessageReplyContent? {
        MessageReplyCodec.parse(message.content)
    }

    /// What a reply's quote shows (audit #18). The sender and text a reply envelope carries are
    /// whatever its author typed, so they could put any words in anyone's mouth: the quote is
    /// drawn from the quoted message itself, found by `replyToId` among the room's loaded
    /// messages (with its edit, if it has one). When that message isn't loaded, the quote names
    /// nobody: "Original message not loaded" over the text the reply claims.
    private func replyQuoteDisplay(for reply: MessageReplyContent) -> PublicChatReplyQuoteDisplay {
        guard let original = publicChatService.message(id: reply.replyToId, inChannel: channelName) else {
            return PublicChatReplyQuoteDisplay(
                senderName: nil,
                preview: KaPostsMarkdown.strippingBidiControls(reply.shownPreview)
            )
        }
        let edit = publicChatService.edits(forChannel: channelName)[original.id]
        let editedText: String? = edit.flatMap { snapshot -> String? in
            snapshot.deliveryStatus == .failed ? nil : MessageEditCodec.apply(snapshot.text, to: original.content)
        }
        let content: String = editedText ?? original.content
        let sender = original.senderAddress == myAddress
            ? AppLocalization.string("You")
            : displayName(for: original.senderAddress)
        let preview = String(MessageReplyCodec.previewText(for: content).prefix(MessageReplyCodec.previewMaxLength * 2))
        return PublicChatReplyQuoteDisplay(
            senderName: sender,
            preview: KaPostsMarkdown.strippingBidiControls(preview)
        )
    }

    private func displayName(for address: String) -> String {
        // The app's one rule (ContactsManager.displayName): your name for them, else their
        // .kachat name on testnet (KNS elsewhere), else the short address.
        contactsManager.displayName(for: address)
    }

    /// One message row. Its own function because the initializer takes twenty arguments,
    /// ten of them closures, and inside `messageList` it sat five containers deep - one
    /// expression the type checker would not finish ("unable to type-check this expression
    /// in reasonable time").
    /// The row as its bubble shows it: a long voice note with one status for all its parts, an
    /// edit with the edit's send state.
    private func shownStatusMessage(_ message: PublicChatMessage, voiceNote: PublicChatVoiceNote?, editFailed: Bool, editWarning: Bool) -> PublicChatMessage {
        if let voiceNote { return message.replacingDeliveryStatus(voiceNote.deliveryStatus) }
        if editFailed { return message.replacingDeliveryStatus(.failed) }
        if editWarning { return message.replacingDeliveryStatus(.unconfirmed) }
        return message
    }

    /// Retry on a row: a long voice note resends only its failed parts, in order.
    private func makeRetryAction(for message: PublicChatMessage, voiceNote: PublicChatVoiceNote?, editFailed: Bool) -> () -> Void {
        if let voiceNote {
            let failed = voiceNote.failedParts
            return { publicChatService.retryPublicChatVoiceParts(failed) }
        }
        if editFailed { return { retryEdit(of: message) } }
        return { publicChatService.retryPublicChat(message) }
    }

    /// A long voice note's parts as its bubble plays them.
    private func makeVoiceNoteInput(for note: PublicChatVoiceNote) -> PublicChatVoiceNoteInput {
        // Just the parts' text: the bubble's player decodes the audio off the main thread.
        PublicChatVoiceNoteInput(
            count: note.count,
            partContents: note.parts.map(\.content)
        )
    }

    @ViewBuilder
    private func messageRow(_ message: PublicChatMessage, voiceNote: PublicChatVoiceNote? = nil) -> some View {
        // An edited message reads with its newest text; the row itself is untouched. A failed
        // edit (only an older build left one in the store) never reached the chain.
        let storedEdit: MessageEditSnapshot? = publicChatService.edits(forChannel: channelName)[message.id]
        let edit: MessageEditSnapshot? = storedEdit?.deliveryStatus == .failed ? nil : storedEdit
        let message = edit.map { message.replacingContent(MessageEditCodec.apply($0.text, to: message.content)) } ?? message
        let failedEditText = publicChatService.failedEditText(forChannel: channelName, targetTxId: message.id)
        // The bubble carries the edit's send state; `message` keeps the row's own for the actions.
        let shownMessage: PublicChatMessage = shownStatusMessage(message, voiceNote: voiceNote, editFailed: failedEditText != nil, editWarning: edit?.deliveryStatus == .warning)
        let retryAction: () -> Void = makeRetryAction(for: message, voiceNote: voiceNote, editFailed: failedEditText != nil)
        let voiceNoteInput: PublicChatVoiceNoteInput? = voiceNote.map { makeVoiceNoteInput(for: $0) }
        let canEdit = message.senderAddress == myAddress && message.deliveryStatus == .sent && MessageEditCodec.isEditable(message.content)
        let messageReplyQuote = replyQuote(for: message)
        // Hoisted out of the initializer with explicit types. A ternary producing an OPTIONAL
        // CLOSURE, and a dictionary subscript defaulted with ??, are both expensive to infer,
        // and inside a 20-argument call they were what tipped this expression over the type
        // checker's budget.
        let jumpToReply: (() -> Void)? = messageReplyQuote == nil ? nil : {
            pendingJumpToTxId = messageReplyQuote?.replyToId
        }
        let messageReactions: [GroupStore.ReactionSnapshot] =
            publicChatService.reactions(forChannel: channelName)[message.id] ?? []
        let replyDisplay: PublicChatReplyQuoteDisplay? = messageReplyQuote.map { replyQuoteDisplay(for: $0) }
        let rowTranslationKey = PublicChatMessageRow.translationKey(for: shownMessage, replyQuote: messageReplyQuote)
        PublicChatMessageRow(
            message: shownMessage,
            isOwnMessage: message.senderAddress == myAddress,
            avatarURLString: nil,
            displayName: displayName(for: message.senderAddress),
            replyQuote: messageReplyQuote,
            replyQuoteDisplay: replyDisplay,
            onViewProfile: { viewProfile(message.senderAddress) },
            onCopyAddress: {
                UIPasteboard.general.string = message.senderAddress
                showToast(message.senderAddress.addressCopiedToastText)
            },
            onHideSender: { publicChatService.hideSender(message.senderAddress, inChannel: channelName) },
            onReport: { reportMessage(message) },
            onAvatarTap: {
                senderSheetTarget = SenderSheetTarget(
                    address: message.senderAddress,
                    isOwnMessage: message.senderAddress == myAddress,
                    message: message
                )
            },
            // not one still Sending or Failed: a reply names its transaction, and it has none yet (audit 2026-12-26)
            onReply: message.id.hasPrefix("pending_") ? nil : { publicChatService.startReplyTo(message) },
            onCopyMessage: {
                UIPasteboard.general.string = displayContent(for: message).text
                showToast("Message copied.")
            },
            onRetry: retryAction,
            onJumpToReply: jumpToReply,
            reactions: messageReactions,
            myReactorAddress: myAddress ?? "",
            onRetryReaction: { reaction in
                Task {
                    try? await publicChatService.retryPublicChatReaction(
                        channel: channelName,
                        targetTxId: reaction.targetTxId,
                        emoji: reaction.emoji,
                        action: reaction.failedAction ?? "add"
                    )
                }
            },
            onShowReactions: { reactionsSheetTarget = ReactionsSheetTarget(txId: message.id) },
            onReact: { emoji in
                let existing = publicChatService.reactions(forChannel: channelName)[message.id]?
                    .first { $0.reactorAddress == myAddress }
                let action = existing?.emoji == emoji ? "remove" : "add"
                Task {
                    try? await publicChatService.sendPublicChatReaction(
                        channel: channelName,
                        targetTxId: message.id,
                        emoji: emoji,
                        action: action
                    )
                }
            },
            onMoreReactions: { emojiPickerTarget = IdentifiedTxId(id: message.id) },
            activeQuickReactionMessageId: $activeQuickReactionMessageId,
            isQuickReactionBarShown: activeQuickReactionMessageId == message.id,
            isEdited: edit != nil,
            translationState: translation.state(for: rowTranslationKey),
            showsOriginalText: translation.isShowingOriginal(rowTranslationKey),
            translationLanguages: translation.supportedLanguages,
            detectionRevision: translation.detectionRevision,
            onEdit: canEdit ? { beginEdit(message) } : nil,
            // your own delivered message (a long voice note is several, so not that)
            onDelete: (message.senderAddress == myAddress && message.deliveryStatus == .sent && voiceNote == nil
                       && !deletingMessageIds.contains(message.id))
                ? { deleteTarget = message } : nil,
            voiceNote: voiceNoteInput
        )
        // Compared on its data (see `PublicChatMessageRow.==`): its closures made every row
        // look changed to SwiftUI, so every keystroke, fee estimate, poll and avatar load in the
        // room re-ran the body of every visible row.
        .equatable()
        // slid to the right, as in iMessage (owner, 2026-12-25)
        .replySlide(id: message.id, isAway: activeReply?.id == message.id,
                    onReply: message.id.hasPrefix("pending_") || publicChatService.editTarget(inChannel: channelName) != nil ? nil : { publicChatService.startReplyTo(message) })
        // a delete on its way (M8)
        .opacity(deletingMessageIds.contains(message.id) ? 0.45 : 1)
        .id(message.id)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(highlightedMessageID == message.id ? Color.accentColor.opacity(0.18) : Color.clear)
        )
    }

    /// When this screen first showed the empty room, for the loading spinner's limit.
    @State private var emptyShownAt = Date()
    @State private var retryingHistory = false

    /// An empty room: a spinner until its indexer first answers, "Couldn't load" with a retry
    /// when that indexer isn't answering, else "No messages yet" (audit 2026-12-10-5 M9: loading
    /// and an outage both read as an empty room). The service's outage flag isn't published, so
    /// this asks again every few seconds while it shows.
    private var emptyState: some View {
        TimelineView(.periodic(from: .now, by: 3)) { context in
            let source = publicChatService.roomHistorySource(channel: channelName)
            let fetched = publicChatService.indexerFetchedChannels
                .contains(PublicChatChannelName.normalize(channelName))
            VStack(spacing: 16) {
                Spacer()
                if source.indexed, source.unreachable || (!fetched && context.date.timeIntervalSince(emptyShownAt) > 30) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.scaled(size: 48))
                        .foregroundColor(.secondary)
                    Text("Couldn't load this room's history.")
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    Button {
                        guard !retryingHistory else { return }
                        retryingHistory = true
                        emptyShownAt = Date()
                        Task {
                            await publicChatService.refreshFromIndexerNow(channel: channelName)
                            retryingHistory = false
                        }
                    } label: {
                        if retryingHistory {
                            ProgressView()
                        } else {
                            Text("Try Again")
                                .font(.subheadline.weight(.bold))
                                .foregroundColor(.accentColor)
                        }
                    }
                    .buttonStyle(.plain)
                } else if source.indexed, !fetched {
                    ProgressView()
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.scaled(size: 48))
                        .foregroundColor(.secondary)
                    Text("No messages yet")
                        .font(.headline)
                    Text("Be the first to post in #\(channelName).")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .padding()
        }
        .onAppear { emptyShownAt = Date() }
    }

    /// People to @ in this room: those who wrote here lately, your contacts, and anyone whose
    /// username was looked up - only people with a username (owner, 2026-11-24), never you.
    private func roomMentionCandidates(_ query: String) -> [MentionCandidate] {
        let me = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        let typed = KachatNames.Codec.normalize(query)
        var seen = Set<String>()
        var out: [MentionCandidate] = []
        func consider(_ address: String, handle: String? = nil) {
            let key = address.lowercased()
            // each person once, named or not (their name is looked up as they're considered)
            guard key != me, seen.insert(key).inserted,
                  let handle = handle ?? UsernameMention.handleLookingUpOnlyUncached(for: address) else { return }
            if typed.isEmpty || KachatNames.Codec.normalize(handle).hasPrefix(typed) {
                out.append(MentionCandidate(address: address, handle: handle))
            }
        }
        if let lookedUpMention { consider(lookedUpMention.address, handle: lookedUpMention.handle) }
        // everyone who has written in this room (newest first), then your contacts; built once per room change, not per
        // keystroke, and stopping at 50 (audit 2026-12-10-2 L13)
        for address in roomMentionSenders() {
            if out.count >= 50 { break }
            consider(address)
        }
        if out.count < 50 {
            for contact in ContactsManager.shared.activeContacts {
                if out.count >= 50 { break }
                consider(contact.address)
            }
        }
        return Array(out.prefix(50))
    }

    /// The room's distinct senders, newest first, at most 200: kept until the room's messages change (audit 2026-12-10-2
    /// L13).
    private func roomMentionSenders() -> [String] {
        let messages = publicChatService.messages(forChannel: channelName)
        let key = "\(channelName)|\(messages.count)|\(messages.first?.id ?? "")|\(messages.last?.id ?? "")"
        if mentionSenders.key == key { return mentionSenders.addresses }
        var seen = Set<String>()
        var addresses: [String] = []
        for message in messages.reversed() {
            if seen.insert(message.senderAddress.lowercased()).inserted {
                addresses.append(message.senderAddress)
                if addresses.count >= 200 { break }
            }
        }
        mentionSenders.key = key
        mentionSenders.addresses = addresses
        return addresses
    }

    private var composeBar: some View {
        VStack(spacing: 8) {
            if MentionsFeature.enabled, let mentionQuery {
                MentionSuggestionList(source: { roomMentionCandidates(mentionQuery) }) { candidate in
                    emojiInsertionRequest = ComposerTextView.TextInsertionRequest(
                        id: UUID(), text: "@\(candidate.handle) ", replacesMentionToken: true
                    )
                    self.mentionQuery = nil
                }
                .task(id: mentionQuery) {
                    // anyone with a username, not only people seen here: look the typed name up
                    lookedUpMention = nil
                    let typed = KachatNames.Codec.normalize(mentionQuery)
                    guard typed.count >= 2, KachatNames.Codec.isValid(typed) else { return }
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    guard !Task.isCancelled,
                          let found = NameServicesClient.primary(of: await NameServicesClient.shared.resolveEverywhere(typed), typed: typed),
                          let address = found.address, !Task.isCancelled else { return }
                    lookedUpMention = MentionCandidate(address: address, handle: KachatNameLabel.display(KachatNames.Codec.normalize(found.fullName)))
                }
            }
            if let editing = publicChatService.editTarget(inChannel: channelName) {
                editBanner(for: editing)
                    // clear of the fee's pill, which rides over its bottom
                    .padding(.bottom, shouldShowFeeBubble ? 22 : 0)
            }
            ZStack(alignment: .topLeading) {
                if isVoiceNoteActive {
                    recordingBar
                } else {
                    HStack(spacing: 12) {
                        let _ = composerRevision
                        let _ = composerHeight
                        ComposerTextView(
                            text: composerTextBinding,
                            isFocused: $isMessageFocused,
                            onTextChange: { newValue in
                                scheduleFeeEstimate(for: newValue)
                                saveDraftSoon()
                            },
                            onHeightChange: { height in
                                if abs(height - composerHeight) > 0.5 { composerHeight = height }
                            },
                            onSubmit: { send() },
                            placeholder: activeReply == nil ? String(format: AppLocalization.string("Message #%@"), channelName)
                                : AppLocalization.string("Reply"),
                            insertionRequest: emojiInsertionRequest,
                            onInsertionHandled: { requestID in
                                if emojiInsertionRequest?.id == requestID {
                                    emojiInsertionRequest = nil
                                }
                            },
                            onMentionQuery: { mentionQuery = $0 }
                        )
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(glassBackground(cornerRadius: 20))

                        if EmojiInputSupport.shouldShowDesktopEmojiButton {
                            desktopEmojiButton
                        }

                        // Only a mic/voice-message icon here, matching 1:1 chat's look but
                        // deliberately without its photo picker - public chats don't support
                        // photo attachments (only text and voice messages).
                        sendOrRecordButton
                    }
                }

                if shouldShowFeeBubble {
                    feeBubble
                        .offset(x: 32, y: -26)
                        .transition(.opacity)
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .onChange(of: publicChatService.replyingTo) { reply in
            scheduleFeeEstimate(for: messageText, force: true)
            // the keyboard comes up with it
            if reply != nil, activeReply != nil { isMessageFocused = true }
        }
        .onChange(of: recorder.elapsedSeconds) { elapsed in
            if recorder.state == .recording { updateRecordingFeeEstimate(elapsedSeconds: elapsed) }
            // at the limit it stops into its preview, as in 1:1; it isn't sent
            guard elapsed >= effectiveMaxRecordingDuration, recorder.state == .recording else { return }
            recorder.stop()
        }
    }

    private var desktopEmojiButton: some View {
        Button {
            showDesktopEmojiPicker.toggle()
            isMessageFocused = true
        } label: {
            Image(systemName: "face.smiling")
                .font(.title3)
                .foregroundColor(.primary)
                .frame(width: 36, height: 36)
                .background(glassBackground(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Emoji picker"))
        .popover(isPresented: $showDesktopEmojiPicker, arrowEdge: .bottom) {
            DesktopEmojiPickerView { emoji in
                insertDesktopEmoji(emoji)
            }
        }
    }

    private func insertDesktopEmoji(_ emoji: String) {
        isMessageFocused = true
        emojiInsertionRequest = ComposerTextView.TextInsertionRequest(id: UUID(), text: emoji)
    }

    private var sendOrRecordButton: some View {
        Group {
            if !composerHasText {
                Button {
                    startVoiceMessage()
                } label: {
                    Image(systemName: "mic.fill")
                        .font(.title3)
                        .foregroundColor(.accentColor)
                        .frame(width: 44, height: 44)
                        .background(glassBackground(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Record voice message"))
            } else {
                Button {
                    send()
                } label: {
                    // the same send button as a 1:1 chat's (`ChatDetailView.sendButton`)
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title)
                        .foregroundColor(isSending ? .secondary : .accentColor)
                        .frame(width: 44, height: 44)
                        .background(glassBackground(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .disabled(isSending)
                .accessibilityLabel(Text("Send"))
            }
        }
    }

    private var shouldShowFeeBubble: Bool {
        // a voice note's fee always shows, whatever the setting (owner, 2026-12-08)
        if isVoiceNoteActive { return true }
        guard settingsViewModel.settings.showFeeEstimate else { return false }
        return composerHasText
    }

    private var feeBubble: some View {
        Group {
            if isEstimatingFee {
                KaspaUnit.text("fee: -------- KAS")
            } else if let fee = panelFeeSompi {
                Text(localizedFeeText(fee))
                    .underline(!isVoiceNoteActive || voiceFeeIsAdjustable)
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
            guard !isEstimatingFee, (feeOverrideSompi ?? feeEstimateSompi) != nil else { return }
            // a voice note only once it's ready to send
            if isVoiceNoteActive, !voiceFeeIsAdjustable { return }
            openFeePanel()
        }
    }

    // MARK: Fee panel (owner, 2026-12-08: as 1:1 and groups have it)

    private func openFeePanel() {
        feePanelSnapshot = (messageFeeTier, feeOverrideSompi, textFeeScale, voiceFeeScale)
        syncFeeTier()
        isMessageFocused = false
        feePanelEditing = false
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { showFeePanel = true }
        // VoiceOver moves to it (L30)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { UIAccessibility.post(notification: .screenChanged, argument: nil) }
    }

    private func closeFeePanel() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { showFeePanel = false }
    }

    private var voiceFeeIsAdjustable: Bool { recorder.state == .ready && feeEstimateSompi != nil }

    private var scaledVoiceFeeSompi: UInt64? {
        feeEstimateSompi.map { FeeSpeed.scaled($0, voiceFeeScale) }
    }

    private var panelBaseFeeSompi: UInt64? { isVoiceNoteActive ? feeEstimateSompi : messageBaseFeeSompi }

    private var panelFeeSompi: UInt64? {
        isVoiceNoteActive ? scaledVoiceFeeSompi : feeOverrideSompi ?? feeEstimateSompi.map { FeeSpeed.scaled($0, textFeeScale) }
    }

    private func applyFeeTier(_ tier: WithdrawFeeTier) {
        if !isVoiceNoteActive, feeOverrideSompi != nil {
            feeOverrideSompi = nil
            scheduleFeeEstimate(for: messageText, force: true)
        }
        askOrSetScale(Double(tier.multiplier))
    }

    private var speedBaseSompi: UInt64? {
        isVoiceNoteActive ? feeEstimateSompi : (messageBaseFeeSompi ?? (feeOverrideSompi == nil ? feeEstimateSompi : nil))
    }

    /// A speed, capped at Priority's; past 1 KAS (0.01 for a text) it asks first (audit 2026-12-08 M4).
    private func askOrSetScale(_ scale: Double) {
        let scale = FeeSpeed.clamp(scale)
        if let base = speedBaseSompi, scale > 1.0001,
           FeeSpeed.scaled(base, scale) > (isVoiceNoteActive ? MessageFeeLimit.maxSompi : MessageFeeLimit.warnSompi) {
            pendingHighScale = scale
            return
        }
        setScale(scale)
    }

    private func setScale(_ scale: Double) {
        if isVoiceNoteActive { voiceFeeScale = scale } else { textFeeScale = scale }
    }

    private func syncFeeTier() {
        let scale = isVoiceNoteActive ? voiceFeeScale : (feeOverrideSompi == nil ? textFeeScale : 0)
        if let tier = WithdrawFeeTier.allCases.first(where: { abs(Double($0.multiplier) - scale) < 0.001 }), tier != messageFeeTier {
            messageFeeTier = tier
        }
    }

    private func cancelFeePanel() {
        if let snap = feePanelSnapshot {
            feeOverrideSompi = snap.override
            textFeeScale = snap.text
            voiceFeeScale = snap.voice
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
                    if isVoiceNoteActive {
                        // the whole note's fee typed: every part pays its own share, never under the network's or past Priority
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
                            isEstimatingFee: isEstimatingFee,
                            feeText: panelFeeSompi.map { "\(KaspaUnit.plain($0)) \(KaspaUnit.symbol)" },
                            onStartEditing: {},
                            onCommit: {},
                            showsCoinControl: false,
                            onEditFee: {
                                guard let fee = panelFeeSompi else { return }
                                feeEditorText = KaspaUnit.plain(fee)
                                withAnimation { feePanelEditing = true }
                            },
                            isCustomFee: feeIsCustom,
                            alwaysFull: true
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

    /// A typed fee: refused above 1 KAS, asked about above 0.01 KAS, as in chats and groups (audit 2026-12-08 L1).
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

    private func localizedFeeText(_ feeSompi: UInt64) -> String {
        let template = KaspaUnit.label(AppLocalization.string("fee: %@ KAS"))
        return String(format: template, locale: AppLocalization.locale, formatKasExact(feeSompi))
    }

    /// While typing (`force` false): waits for a 0.6 s pause, and skips the estimate while the
    /// message is within 24 bytes of the last estimated length - the fee follows the size, and
    /// each estimate runs on the main thread. Replies and fee overrides force it.
    private func scheduleFeeEstimate(for text: String, force: Bool = false) {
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
        feeEstimateTask = Task {
            try? await Task.sleep(nanoseconds: force ? 200_000_000 : 600_000_000)
            guard !Task.isCancelled else { return }
            do {
                let estimate = try await publicChatService.estimatePublicChatFee(channel: channelName, content: trimmed, feeOverride: feeOverrideSompi)
                guard !Task.isCancelled else { return }
                feeEstimateSompi = estimate
                feeEstimateLength = length
                isEstimatingFee = false
            } catch {
                guard !Task.isCancelled else { return }
                // Transient estimation failures (UTXO fetch hiccup, node race with an in-flight
                // send) must never alarm the user mid-typing: keep showing the last good fee
                // (or the "--" placeholder if there never was one) and just stop the shimmer.
                isEstimatingFee = false
            }
        }
    }

    /// Live fee while a voice message is still being recorded: the parts a recording this long
    /// goes as (16 kbps CBR makes their sizes exact to a few bytes), each part's fee added up.
    private func updateRecordingFeeEstimate(elapsedSeconds: TimeInterval) {
        let partSizes = VoiceNotePolicy.estimatedPartSizes(forDuration: max(1, elapsedSeconds), path: VoiceNotePolicy.publicChat)
        isEstimatingFee = false
        feeEstimateSompi = publicChatService.estimatePublicChatVoiceFee(channel: channelName, partSizes: partSizes)
    }

    private var recordingBar: some View {
        HStack(spacing: 12) {
            // Laid out as KaChat's 1:1 recording bar: a ring filling toward the limit, the time
            // against it, the trash at the end.
            HStack {
                switch recorder.state {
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
                case .recording:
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
                    // after a call took the microphone: stopped where it got to, still there to stop and send (audit 2026-12-05 L11)
                    Text(verbatim: "\(AppLocalization.string(recorder.isInterrupted ? "Recording stopped" : "Recording...")) \(formatRecordingTime(recorder.elapsedSeconds)) / \(formatRecordingTime(effectiveMaxRecordingDuration))")
                        .monospacedDigit()
                default:
                    ProgressView()
                    Text("Encoding…")
                }
                Spacer()
                Button {
                    recorder.cancel()
                    feeEstimateSompi = nil
                } label: {
                    Image(systemName: "trash")
                        .foregroundColor(.red)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Discard"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(glassBackground(cornerRadius: 20))

            Button {
                switch recorder.state {
                case .recording: recorder.stop()
                case .ready: sendRecording()
                default: break
                }
            } label: {
                // while recording it stops, and once there's a preview it sends (as 1:1 and groups)
                Image(systemName: recorder.state == .recording ? "stop.circle.fill" : "arrow.up.circle.fill")
                    .font(.title)
                    .foregroundColor(recorder.state == .encoding ? .secondary : .accentColor)
                    .frame(width: 44, height: 44)
                    .background(glassBackground(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .disabled(recorder.state == .encoding)
            .opacity(recorder.state == .encoding ? 0.5 : 1.0)
            .accessibilityLabel(recorder.state == .recording ? Text("Stop Recording") : Text("Send Voice Message"))
        }
    }

    /// A voice note is being recorded, encoded or waiting to be sent.
    private var isVoiceNoteActive: Bool {
        switch recorder.state {
        case .recording, .encoding, .ready: return true
        case .idle, .failed: return false
        }
    }

    /// "02:50", as KaChat's recording bar shows it.
    private func formatRecordingTime(_ duration: TimeInterval) -> String {
        guard duration.isFinite, duration >= 0, duration < 360_000 else { return "--:--" }
        let totalSeconds = Int(duration.rounded())
        return String(format: "%02d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    private func sendRecording() {
        guard case .onChain(let parts) = recorder.takeRecording() else { return }
        // the speed picked in the fee panel, taken now
        let feeScale = voiceFeeScale
        Task {
            do {
                if parts.count > 1 {
                    // Longer than one part: tagged parts, one transaction each (2:50 at most).
                    try await publicChatService.sendPublicChatVoiceParts(channel: channelName, parts: parts, feeScale: feeScale)
                } else if let only = parts.first {
                    try await publicChatService.sendPublicChatAudio(channel: channelName, audioData: only, feeScale: feeScale)
                }
            } catch {
                showToast(String(format: AppLocalization.string("Failed to send voice message: %@"), UserFacingError.message(for: error)))
            }
        }
    }

    /// Long-press > Edit on one of the user's own text bubbles: the composer takes the message's
    /// current text under an "Editing message" banner until Send or the X.
    private func beginEdit(_ message: PublicChatMessage) {
        if publicChatService.editTarget(inChannel: channelName) == nil { TextBeforeEdit.keep(messageText, in: draftKey) }
        publicChatService.startEditing(message)
        messageText = MessageReplyCodec.unwrappedText(message.content)
        scheduleFeeEstimate(for: messageText, force: true)
    }

    private func bringBackTextBeforeEdit() {
        let typed = TextBeforeEdit.take(in: draftKey)
        guard !typed.isEmpty, messageText.isEmpty else { return }
        messageText = typed
        scheduleFeeEstimate(for: typed, force: true)
    }

    private func editBanner(for editing: PublicChatMessage) -> some View {
        let current = publicChatService.edits(forChannel: channelName)[editing.id].map { MessageEditCodec.apply($0.text, to: editing.content) } ?? editing.content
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
                publicChatService.cancelEditing()
                messageText = ""
                scheduleFeeEstimate(for: "")
                bringBackTextBeforeEdit()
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
        .padding(.horizontal)
        .padding(.top, 8)
    }

    /// The message a reply is being written to, as the screen shows it (`replyMode`).
    private var activeReply: PublicChatMessage? {
        publicChatService.editTarget(inChannel: channelName) == nil ? publicChatService.replyTarget(inChannel: channelName) : nil
    }

    private func closeReply() {
        publicChatService.cancelReply()
        isMessageFocused = false
    }

    private func send() {
        let trimmed = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, publicChatService.editTarget(inChannel: channelName) == nil || MessageEditCodec.fits(trimmed) else { return }
        // a speed with no current estimate: Send waits for it, so the question is about the real fee (M2)
        if publicChatService.editTarget(inChannel: channelName) == nil, feeOverrideSompi == nil, textFeeScale > 1.0001,
           isEstimatingFee || feeEstimateSompi == nil {
            sendAfterEstimateText = trimmed
            if !isEstimatingFee { scheduleFeeEstimate(for: messageText, force: true) }
            return
        }
        sendAfterEstimateText = nil
        // a speed whose fee grew past the limit with the text: asked now, at Send (audit 2026-12-08-2 M3)
        if publicChatService.editTarget(inChannel: channelName) == nil, feeOverrideSompi == nil, textFeeScale > 1.0001,
           let base = feeEstimateSompi, FeeSpeed.scaled(base, textFeeScale) > MessageFeeLimit.warnSompi,
           textFeeScale > (acceptedTextScale ?? 0) + 0.0001 {
            pendingHighScale = textFeeScale
            highFeeFromSend = true
            textFeeScale = 1
            return
        }
        acceptedTextScale = nil
        if publicChatService.editTarget(inChannel: channelName) == nil { SendFlight.shared.expect() }
        messageText = ""
        isSending = true
        let feeOverride = feeOverrideSompi
        let feeScale = textFeeScale
        feeEstimateSompi = nil
        feeOverrideSompi = nil
        textFeeScale = 1
        messageFeeTier = .normal
        // Editing: the composer's text replaces the message being edited - one edit
        // transaction, no new row.
        if let editing = publicChatService.editTarget(inChannel: channelName) {
            Task {
                do {
                    try await publicChatService.sendPublicChatEdit(channel: channelName, targetTxId: editing.id, text: trimmed)
                } catch {
                    showEditFailure(error)
                }
                isSending = false
                // once it has gone, never with the tap: a second tap would send it
                bringBackTextBeforeEdit()
            }
            return
        }
        let shown: PublicChatService.ShownPublicChat
        do {
            // in the room with this very tap, drawn once with the emptied text field
            guard let message = try publicChatService.showPublicChat(channel: channelName, content: trimmed) else {
                isSending = false
                return
            }
            shown = message
        } catch {
            showToast(String(format: AppLocalization.string("Failed to send: %@"), UserFacingError.message(for: error)))
            isSending = false
            return
        }
        Task {
            do {
                try await publicChatService.sendShownPublicChat(shown, feeOverride: feeOverride, feeScale: feeScale)
            } catch {
                showToast(String(format: AppLocalization.string("Failed to send: %@"), UserFacingError.message(for: error)))
            }
            isSending = false
        }
    }

    private func retryEdit(of message: PublicChatMessage) {
        Task {
            do {
                try await publicChatService.retryFailedEdit(channel: channelName, targetTxId: message.id)
            } catch {
                showEditFailure(error)
            }
        }
    }

    private func showEditFailure(_ error: Error) {
        // Not "Failed": it may well have gone through.
        if error is SendOutcomeUnknownError {
            showToast(UserFacingError.message(for: error))
        } else {
            showToast(String(format: AppLocalization.string("Failed to edit: %@"), UserFacingError.message(for: error)))
        }
    }

    /// Delete for Everyone's choices, the message captured as it is now: picking one clears `deleteTarget`
    /// before its action runs.
    private var deleteForEveryoneChoices: [FloatingActionMenu.Item] {
        let target = deleteTarget
        return [
            .init(title: "Delete", icon: "trash", isDestructive: true) {
                guard let target, !deletingMessageIds.contains(target.id) else { return }
                deletingMessageIds.insert(target.id)
                Task {
                    defer { deletingMessageIds.remove(target.id) }
                    do {
                        try await publicChatService.deletePublicChatMessage(target)
                    } catch is SendOutcomeUnknownError {
                        // it may have gone out: say so, never "try again" (M8)
                        showToast(SendOutcomeUnknownError.message)
                    } catch {
                        showToast(AppLocalization.string("Couldn't delete the message. Try again."))
                    }
                }
            },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ]
    }

    private func showToast(_ message: String) {
        let token = UUID()
        toastToken = token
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

    /// Reporting (App Store guideline 1.2, `ContentReport`): the message's id, room, sender and text.
    private func reportMessage(_ message: PublicChatMessage) {
        let report = ContentReport(body: """
        I want to report this public chat message.

        Room: #\(channelName)
        Message: \(message.id)
        Sender: \(message.senderAddress)
        Text: \(String(displayContent(for: message).text.prefix(500)))

        What is wrong with it:

        """)
        report.send {
            // Let the panel that offered this finish closing before the alert goes up.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { unsentReport = report }
        }
    }

    /// What a tapped avatar offers (owner, 2026-12-05: the app's panel; a half sheet before), each
    /// with a line saying what it does, Cancel last. The name and address are its title.
    private func senderChoices(for target: SenderSheetTarget?) -> [FloatingActionMenu.Item] {
        guard let target else { return [] }
        let address = target.address
        var items: [FloatingActionMenu.Item] = [
            .init(title: "View Profile", hint: "Their profile, .kachat name and address.", icon: "person.crop.circle",
                  showsHint: true) { viewProfile(address) },
        ]
        if !target.isOwnMessage {
            items.append(.init(title: "Send Kaspa", hint: "Send Kaspa to their address.", icon: "k.circle",
                               image: "KaspaLogo", showsHint: true) { sendTarget = SendTarget(address: address) })
        }
        items.append(.init(title: "Copy Address", hint: "Copy their Kaspa address.", icon: "doc.on.doc", showsHint: true) {
            UIPasteboard.general.string = address
            showToast(address.addressCopiedToastText)
        })
        if !target.isOwnMessage {
            items.append(.init(title: "Hide User", hint: "Stop seeing their messages in this room. Undo it in Room Info.",
                               icon: "eye.slash", isDestructive: true, showsHint: true) {
                publicChatService.hideSender(address, inChannel: channelName)
            })
            items.append(.init(title: "Report",
                               hint: "Report abusive or objectionable content. Opens an email with this message attached.",
                               icon: "flag", isDestructive: true, showsHint: true) { reportMessage(target.message) })
            // A built String isn't a key: formatted from one (audit 2026-11-24 #38).
            items.append(.init(title: String(format: AppLocalization.string("Block %@"), displayName(for: address)),
                               hint: "Hides their chat, posts and room messages, and stops them interacting with you.",
                               icon: "hand.raised", isDestructive: true, showsHint: true) {
                KaPostsModerationStore.shared.block(address)
                showToast("Blocked. Undo it in Settings > Chats & Posts > Blocked.")
            })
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

    /// Someone else's User Info (`ChatInfoView`), over the room. Your own avatar opens the dock's
    /// Profile tab, as your own @ does everywhere.
    private func viewProfile(_ address: String) {
        if address == myAddress {
            KaPostsDeepLink.openProfile(address: address)
            return
        }
        profileContact = contactsManager.getContact(byAddress: address)
            ?? Contact(address: address, isAutoAdded: true)
        profileTarget = SendTarget(address: address)
    }
}

/// The room's `#name` in the navigation bar, as the button that opens Room Info.
/// The room's header chip: an icon over a name capsule, matching KaChat's `ChatDetailView`'s and
/// KaChat's `GroupChatDetailView`'s chips measure for measure. A room has no photo, so the circle carries
/// the same glyph the room list uses rather than an avatar.
private struct PublicChatRoomTitleChip: View {
    let channelName: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: -5) {
                ZStack {
                    Circle().fill(Color.accentColor.opacity(0.2))
                    Image(systemName: "number")
                        .font(.scaled(size: 24, weight: .semibold))
                        .foregroundColor(.accentColor)
                }
                .frame(width: 60, height: 60)
                // Drawn over the capsule, which tucks under it - the negative spacing is what
                // makes the two read as one piece rather than a stack.
                .zIndex(1)

                HStack(spacing: 4) {
                    // bidi controls stripped, as in the Chats list (audit #22)
                    Text(verbatim: "#" + KaPostsMarkdown.strippingBidiControls(channelName))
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
                // actually show through it, a hairline edge to keep it legible against a light
                // bubble, and a soft shadow so it reads as sitting above the thread.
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
        .accessibilityLabel(Text("Room info for #\(channelName)"))
    }
}

/// A reply's quote as its bubble draws it (`PublicChatChannelView.replyQuoteDisplay`): the
/// quoted message's sender and text when it's loaded; otherwise no sender (nil) and the text the
/// reply claims, shown as unverified.
struct PublicChatReplyQuoteDisplay: Equatable {
    let senderName: String?
    let preview: String
}

private struct PublicChatMessageRow: View, Equatable {
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    /// Translation from the long-press menu - the KaPosts service, reused as-is. Not observed:
    /// this message's own state comes in as values (`translationState`, `showsOriginalText`), so
    /// one translation redraws its row, not every row in the room (audit 2026-11-27 C8).
    private var translation: PostTranslationService { .shared }
    let message: PublicChatMessage
    let isOwnMessage: Bool
    let avatarURLString: String?
    let displayName: String
    let replyQuote: MessageReplyContent?
    /// What the quote shows: the quoted message's sender and text, not the reply's claim.
    let replyQuoteDisplay: PublicChatReplyQuoteDisplay?
    let onViewProfile: () -> Void
    let onCopyAddress: () -> Void
    let onHideSender: () -> Void
    let onReport: () -> Void
    /// Tapping the avatar. The parent presents the sender half sheet (see
    /// `PublicChatChannelView.senderSheet`); the row itself no longer owns a menu.
    let onAvatarTap: () -> Void
    let onReply: (() -> Void)?
    let onCopyMessage: () -> Void
    let onRetry: () -> Void
    /// Tapping the reply quote (if any) jumps to and highlights the original message - nil when
    /// `replyQuote` is nil, since there's nothing to jump to.
    var onJumpToReply: (() -> Void)?
    /// This message's current reactions (one per reactor), for the pill shown on its corner -
    /// same `GroupStore.ReactionSnapshot` shape group bubbles use (see `PublicChatStore.fetchReactions`).
    var reactions: [GroupStore.ReactionSnapshot] = []
    /// The local wallet's address, used to find *my* reaction among `reactions` so the pill can
    /// show my reaction's status (pending → nothing, sent → green check, failed → red error + Retry).
    var myReactorAddress: String = ""
    /// Retries the local user's failed reaction on this message (nil disables the reaction Retry).
    var onRetryReaction: ((GroupStore.ReactionSnapshot) -> Void)? = nil
    /// Opens the list of who reacted to this message. Offered from the long-press menu only when
    /// there are reactions to show.
    var onShowReactions: (() -> Void)? = nil
    /// Sends/toggles a reaction on this message - nil disables the double-tap quick-reaction bar
    /// entirely (matches group chat's `GroupMessageBubbleRow.onReact`).
    var onReact: ((String) -> Void)?
    /// Asks the SCREEN to open the full emoji picker - see `QuickReactionBarView.onMore`.
    var onMoreReactions: (() -> Void)?
    /// Shared across every bubble in the room (not per-bubble `@State`) - mirrors group chat's
    /// identical binding, keyed by the public chat row's `String` txId.
    var activeQuickReactionMessageId: Binding<String?> = .constant(nil)
    /// Whether the quick-reaction bar is on THIS row, as a value so `==` can see it change.
    var isQuickReactionBarShown: Bool = false
    /// The text shown is an edit of what was sent (the parent swapped `content`); a small
    /// "edited" chip sits on the bubble. `onEdit` is offered on the user's own text bubbles only.
    var isEdited: Bool = false
    /// This message's translation (`PostTranslationService.state(for: translationKey)`).
    var translationState: PostTranslationService.State? = nil
    /// The reader flipped this translation back to the original.
    var showsOriginalText = false
    /// What the service translates, which decides whether Translate is offered.
    var translationLanguages: PostTranslationService.SupportedLanguages? = nil
    /// Moves when languages detected in the background land, so the Translate link appears.
    var detectionRevision = 0
    var onEdit: (() -> Void)? = nil
    /// Delete for Everyone, on the user's own delivered messages.
    var onDelete: (() -> Void)? = nil
    /// The parts of the long voice note this row stands for (it is the note's first part), or
    /// nil for any other message. The bubble plays them as one recording.
    var voiceNote: PublicChatVoiceNoteInput? = nil

    @State private var showFullText = false
    /// The link whose choices are up: a tap or a hold on it lifts the message with Open Link and
    /// Copy Link, as in every chat (owner, 2026-12-06).
    @State private var linkMenuURL: URL?

    private var showQuickReactionBar: Bool { isQuickReactionBarShown }

    /// Everything the row draws from. The closures are left out on purpose - they are rebuilt
    /// on every parent pass and never compare equal, which is what made SwiftUI re-render every
    /// row on every room update - but whether each optional action EXISTS is compared, since
    /// that changes what the row offers. Observed state inside the row (settings) still
    /// refreshes it on its own; its translation comes in as values.
    static func == (lhs: PublicChatMessageRow, rhs: PublicChatMessageRow) -> Bool {
        lhs.message == rhs.message
            && lhs.isOwnMessage == rhs.isOwnMessage
            && lhs.avatarURLString == rhs.avatarURLString
            && lhs.displayName == rhs.displayName
            && lhs.replyQuote == rhs.replyQuote
            && lhs.replyQuoteDisplay == rhs.replyQuoteDisplay
            && lhs.reactions == rhs.reactions
            && lhs.myReactorAddress == rhs.myReactorAddress
            && lhs.isQuickReactionBarShown == rhs.isQuickReactionBarShown
            && lhs.isEdited == rhs.isEdited
            && lhs.translationState == rhs.translationState
            && lhs.showsOriginalText == rhs.showsOriginalText
            && lhs.translationLanguages == rhs.translationLanguages
            && lhs.detectionRevision == rhs.detectionRevision
            && lhs.voiceNote == rhs.voiceNote
            && (lhs.onEdit == nil) == (rhs.onEdit == nil)
            && (lhs.onDelete == nil) == (rhs.onDelete == nil)
            && (lhs.onJumpToReply == nil) == (rhs.onJumpToReply == nil)
            && (lhs.onShowReactions == nil) == (rhs.onShowReactions == nil)
            && (lhs.onReact == nil) == (rhs.onReact == nil)
            && (lhs.onRetryReaction == nil) == (rhs.onRetryReaction == nil)
    }

    /// The local user's own reaction on this message, if any - only our own reactions ever carry
    /// a pending/failed status, so this uniquely finds the one needing the status icon + Retry.
    private var localReaction: GroupStore.ReactionSnapshot? {
        reactions.first { $0.reactorAddress == myReactorAddress }
    }

    /// The reaction pill. Its status is `localReaction`'s, except the green "sent" checkmark is
    /// dropped once the reaction is older than 10 minutes - it's a recent confirmation, not a
    /// permanent badge (pending/failed are always shown). Matches
    /// `GroupMessageBubbleRow.pillReactionStatus`. A fresh check redraws only this pill, once, when
    /// it runs out (audit 2026-11-27: a minute clock on the screen redrew the whole room every
    /// minute, in the background too).
    @ViewBuilder
    private var reactionPill: some View {
        let emojis = reactions.map { $0.emoji }
        if let localReaction, localReaction.deliveryStatus == .sent {
            let expiry = Date(timeIntervalSince1970: Double(localReaction.blockTime) / 1000 + 600)
            if expiry > Date() {
                TimelineView(.explicit([expiry.addingTimeInterval(0.5)])) { _ in
                    ReactionPillView(emojis: emojis, localReactionStatus: Date() < expiry ? .sent : nil)
                }
            } else {
                ReactionPillView(emojis: emojis, localReactionStatus: nil)
            }
        } else {
            ReactionPillView(emojis: emojis, localReactionStatus: localReaction?.deliveryStatus)
        }
    }

    /// See `MessageBubbleView.inlineTextTruncationThreshold`'s doc comment - public chat rooms are
    /// public/unencrypted, so a huge wall of text (e.g. stray base64) landing here is if anything
    /// more likely than in a private chat.
    private static let inlineTextTruncationThreshold = 2_000
    private static let truncatedPreviewLength = 500

    private var displayText: String {
        replyQuote?.text ?? message.content
    }

    /// Per message AND per text: an edit changes the text, and a translation of the old text
    /// must not show over the new one. States live in memory only, so `hashValue` being
    /// per-launch does not matter.
    private var translationKey: String {
        Self.translationKey(for: message, replyQuote: replyQuote)
    }

    /// The key the room looks the row's translation up by (the same text as `displayText`).
    static func translationKey(for message: PublicChatMessage, replyQuote: MessageReplyContent?) -> String {
        "publicchat:\(message.id):\((replyQuote?.text ?? message.content).hashValue)"
    }

    /// The text the bubble draws: the translation while one is showing, otherwise the message.
    /// Everything that decides WHAT the message is (voice, links, length) still reads
    /// `displayText`, the original.
    private var shownText: String {
        // Every way a room's body is drawn reads this one (see `strippingBidiControls`).
        let text: String
        if case .translated(let translated, _)? = translationState, !showsOriginalText {
            text = translated
        } else {
            text = displayText
        }
        return KaPostsMarkdown.strippingBidiControls(text)
    }

    /// Worth offering Translate: someone else's plain text message, confidently in a language
    /// other than the reader's. Voice notes and KaChat link cards have nothing to translate.
    private var canTranslate: Bool {
        !isOwnMessage
            && displayText.first != "{"
            && internalLink == nil
            // never detects on the main thread: rows scrolled into view fast stuttered
            && translation.canOfferWithoutWaiting(for: displayText)
    }

    private func translate() {
        // No txid: the service caches by KaPost id and checks the text against its own copy of
        // the post, which a public chat message is not. Sent as bare text, translated, not cached.
        translation.translate(key: translationKey, text: displayText, postId: nil)
    }

    private var voicePayload: VoiceMessageSniff.Payload? {
        VoiceMessageSniff.decode(displayText)
    }

    /// The swipe-to-reveal time and its offset are drawn by the parent around this row (see
    /// `PublicChatChannelView.messageRow`), so a drag does not re-render the row every frame.
    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if !isOwnMessage {
                avatarButton
            } else {
                Spacer(minLength: 40)
            }

            VStack(alignment: isOwnMessage ? .trailing : .leading, spacing: 3) {
                // Sits directly above the bubble in normal layout flow, same as 1:1/group
                // chat - an `.overlay` with a manual offset gets cropped by the ScrollView's
                // own clipping instead of rendering cleanly above the row.
                if showQuickReactionBar, let onReact {
                    QuickReactionBarView(
                        emojis: settingsViewModel.settings.effectiveQuickReactionEmojis,
                        onReact: { emoji in
                            onReact(emoji)
                            activeQuickReactionMessageId.wrappedValue = nil
                        },
                        onReply: onReply.map { reply in {
                            reply()
                            activeQuickReactionMessageId.wrappedValue = nil
                        } },
                        onMore: {
                            // Close the bar and hand off in one go: the screen owns the
                            // picker, so it survives this bar going away.
                            activeQuickReactionMessageId.wrappedValue = nil
                            onMoreReactions?()
                        }
                    )
                    .frame(maxWidth: .infinity, alignment: isOwnMessage ? .trailing : .leading)
                }

                Text(verbatim: isOwnMessage ? AppLocalization.string("You") : displayName)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(.accentColor)

                if let replyQuoteDisplay {
                    replyQuoteView(replyQuoteDisplay)
                }

                bubble

                translationStatus

                trailingLinkPreview

                // The time under every message, exactly as in a 1:1 chat, and under your own the
                // status after it: "Sending", "Sent" with the green check, "Failed · Tap to retry".
                MessageTimeLine(date: Date(timeIntervalSince1970: Double(message.blockTime) / 1000), showsDay: true) {
                    if isOwnMessage {
                        deliveryStatus
                    }
                }

                // A reaction (not the message) that failed to send - shown for reactions on
                // any message (yours or another sender's), matching group chat.
                if let localReaction, localReaction.deliveryStatus == .failed {
                    Text("Retry")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.red)
                        .contentShape(Rectangle())
                        .onTapGesture { onRetryReaction?(localReaction) }
                }
            }

            if isOwnMessage {
                avatarButton
            } else {
                Spacer(minLength: 40)
            }
        }
    }

    /// The sender's avatar. Tapping it opens the sender half sheet presented by the parent (see
    /// `PublicChatChannelView.senderSheet`). This was a popup `Menu` of bare labels; the sheet
    /// has room to say what each option does, and one sheet serves every row.
    private var avatarButton: some View {
        Button(action: onAvatarTap) {
            KNSAvatarView(
                avatarURLString: avatarURLString,
                fallbackText: displayName,
                size: 32,
                // the sender's .kachat avatar - yours on your own messages too
                contactAddress: message.senderAddress
            )
        }
        .buttonStyle(.plain)
    }

    private func replyQuoteView(_ quote: PublicChatReplyQuoteDisplay) -> some View {
        VStack(alignment: isOwnMessage ? .trailing : .leading, spacing: 2) {
            if let senderName = quote.senderName {
                Text(verbatim: senderName)
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundColor(.accentColor)
            } else {
                // The quoted message isn't here to check: nobody is named.
                Text(AppLocalization.string("Original message not loaded"))
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundColor(.secondary)
            }
            Text(verbatim: quote.preview)
                .font(.caption)
                .italic(quote.senderName == nil)
                .foregroundColor(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(isOwnMessage ? .trailing : .leading)
        }
        .padding(8)
        .background(Color(UIColor.tertiarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: 240, alignment: isOwnMessage ? .trailing : .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            onJumpToReply?()
        }
    }

    /// The first link in the message, if any - offered as "Open Link"/"Copy Link" entries in the
    /// same long-press menu as the rest of the message's actions.
    private var firstLink: URL? {
        MessageTextRenderPlan.firstHTTPLink(in: displayText)
    }

    /// Someone else's message that @'s you by your username.
    private var mentionsMe: Bool {
        // not a voice note's JSON (hashed and scanned for nothing on every redraw)
        MentionsFeature.enabled && !isOwnMessage && displayText.first != "{" && UsernameMention.mentionsMe(shownText)
    }

    @ViewBuilder
    private func bubbleContent(voicePayload: VoiceMessageSniff.Payload?) -> some View {
        if let voiceNote {
            PublicChatVoiceNoteBubble(input: voiceNote, isOwnMessage: isOwnMessage)
        } else if voicePayload != nil {
            // A one-part note plays as a long one with a single part: the same bubble, with the
            // waveform and its scrubber, as in 1:1 chats (owner, 2026-11-25).
            PublicChatVoiceNoteBubble(
                input: PublicChatVoiceNoteInput(count: 1, partContents: [displayText]),
                isOwnMessage: isOwnMessage
            )
        } else if shownText.utf8.count > Self.inlineTextTruncationThreshold {
            truncatedTextContent
        } else if MentionsFeature.enabled, let mentioned = UsernameMention.attributed(shownText, isOutgoing: isOwnMessage) {
            // @usernames styled and tappable: a tap opens that person's profile (2026-11-24)
            Text(mentioned)
                .foregroundColor(isOwnMessage ? .white : .primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .environment(\.openURL, OpenURLAction { url in
                    if UsernameMention.handle(url: url) { return .handled }
                    // a link beside the @username: its choices, as a tap on any link, once it's
                    // clear the tap wasn't the start of a double-tap (audit 2026-12-06 L18)
                    UsernameMention.LinkTapDelay.schedule { linkMenuURL = url }
                    return .handled
                })
        } else if MessageTextRenderPlan.prefersUIKitTextView(shownText) {
            LinkifiedMessageTextView(
                text: shownText,
                isOutgoing: isOwnMessage,
                isSingleEmojiOnly: false,
                onLinkLongPress: { linkMenuURL = $0 },
                onLinkDoubleTap: onReact != nil ? { activeQuickReactionMessageId.wrappedValue = message.id } : {}
            )
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        } else {
            Text(shownText)
                .foregroundColor(isOwnMessage ? .white : .primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
        }
    }

    private var truncatedTextContent: some View {
        Button {
            showFullText = true
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(shownText.prefix(Self.truncatedPreviewLength)) + "…")
                    .foregroundColor(isOwnMessage ? .white : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Show More")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(isOwnMessage ? Color.white.opacity(0.85) : Color.accentColor)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showFullText) {
            FullMessageTextView(text: shownText) {
                onCopyMessage()
            }
        }
    }

    /// The trailing preview card for a link embedded in a longer text message - rendered below
    /// the text bubble, exactly like 1:1/group bubbles. (A message that is NOTHING but a link is
    /// handled inside `bubble` instead: the card replaces the text bubble entirely.) The
    /// `{`-prefix guard skips JSON envelopes (voice payloads etc.) without paying their decode.
    @ViewBuilder
    private var trailingLinkPreview: some View {
        if displayText.first != "{",
           internalLink == nil,
           !MessageTextRenderPlan.isEntirelyLink(displayText),
           let linkURL = Self.firstExplicitHTTPLink(in: displayText),
           previews(linkURL) {
            LinkPreviewCardView(
                url: linkURL,
                txId: message.id,
                onDoubleTap: onReact != nil ? { activeQuickReactionMessageId.wrappedValue = message.id } : nil,
                onReply: onReply,
                isOutgoing: isOwnMessage
            )
        }
    }

    /// Rooms follow KaPost's preview rules (owner's call, 2026-11-18): a link previews, by itself
    /// with no tap, only when it is KaChat's own site or a popular site on the allowed list with no
    /// adult words in it (`KaPostLinkPreviewPolicy`), whoever sent it (owner, 2026-12-25).
    /// Any other link stays plain text in the bubble, so an unknown server is never contacted.
    private func previews(_ url: URL) -> Bool {
        KaChatSiteLink.isSiteLink(url) || KaPostLinkPreviewPolicy.allows(url)
    }

    /// The first web link the sender wrote out as one - starting `http://`, `https://` or `www.` -
    /// the same "explicit link" rule as posts: a bare "x.com" in a sentence is text the data
    /// detector happens to read as a link, and it never previews. Cached per text.
    static func firstExplicitHTTPLink(in text: String) -> URL? {
        let key = text as NSString
        if let cached = explicitLinkCache.object(forKey: key) { return cached.url }
        var found: URL?
        if let detector = SharedDetectors.link {
            let range = NSRange(location: 0, length: key.length)
            detector.enumerateMatches(in: text, options: [], range: range) { match, _, stop in
                guard let match, let url = match.url,
                      let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
                let written = key.substring(with: match.range).lowercased()
                guard written.hasPrefix("http://") || written.hasPrefix("https://") || written.hasPrefix("www.") else { return }
                found = url
                stop.pointee = true
            }
        }
        explicitLinkCache.setObject(ExplicitLinkBox(found), forKey: key)
        return found
    }

    private final class ExplicitLinkBox {
        let url: URL?
        init(_ url: URL?) { self.url = url }
    }

    private static let explicitLinkCache: NSCache<NSString, ExplicitLinkBox> = {
        let cache = NSCache<NSString, ExplicitLinkBox>()
        cache.countLimit = 500
        return cache
    }()

    /// A link into KaChat itself inside this row's text, if any - see
    /// `MessageBubbleView.internalLink` (same rule, same cache).
    private var internalLink: KaChatInternalLink.Match? {
        guard displayText.first != "{" else { return nil }
        return KaChatInternalLink.match(in: displayText)
    }


    private var bubble: some View {
        // Computed once here rather than letting `bubbleContent` and this context menu each call
        // the (uncached) `VoiceMessageSniff.decode` independently - that decode does a full
        // JSONSerialization parse + base64 decode of the whole audio payload, so evaluating it
        // twice per row doubled that cost on every render.
        let voicePayload = self.voicePayload
        // Message is nothing but a link - the preview card replaces the plain-text bubble
        // entirely (matches iMessage and group/1:1 chat) instead of showing both. `fallbackText`
        // keeps the raw link visible/tappable if no preview data is ever found.
        // A message that is nothing but a KaChat-internal link gets the native card instead,
        // claimed here before the generic (network-scraping) one below.
        let matchedInternalLink = self.internalLink
        // The card is the WHOLE message, even when the link arrived with text around it -
        // KaPosts' own share text quotes the post above the link, so keeping the bubble drew the
        // post twice. Copy and the full-text dialog still carry everything.
        let loneInternalLink: KaChatInternalLink.Match? = (voicePayload == nil
            && displayText.utf8.count <= Self.inlineTextTruncationThreshold)
            ? matchedInternalLink
            : nil
        let loneLinkURL: URL? = (voicePayload == nil
            && matchedInternalLink == nil
            && displayText.utf8.count <= Self.inlineTextTruncationThreshold
            && MessageTextRenderPlan.isEntirelyLink(displayText))
            ? Self.firstExplicitHTTPLink(in: displayText).flatMap { previews($0) ? $0 : nil }
            : nil
        return Group {
            if let loneInternalLink {
                KaChatInternalLinkCardView(
                    match: loneInternalLink,
                    txId: message.id,
                    onDoubleTap: onReact != nil ? { activeQuickReactionMessageId.wrappedValue = message.id } : nil
                )
            } else if let loneLinkURL {
                // allowed by `previews` above, so it loads by itself
                LinkPreviewCardView(
                    url: loneLinkURL,
                    txId: message.id,
                    fallbackText: displayText,
                    onDoubleTap: onReact != nil ? { activeQuickReactionMessageId.wrappedValue = message.id } : nil,
                    onReply: onReply,
                    isOutgoing: isOwnMessage
                )
            } else {
                bubbleContent(voicePayload: voicePayload)
                    .background(isOwnMessage ? OutgoingBubble.color : Color(UIColor.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    // a message that @'s you by your username stands out (2026-11-24)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(Color.accentColor, lineWidth: mentionsMe ? 1.5 : 0)
                    )
                    // Only the plain bubble gets this menu - `LinkPreviewCardView` carries its
                    // own (Open Link / Copy Link / View in Explorer), and stacking a second
                    // long-press menu on top of it would fight it. Matches group bubbles.
                    // Extracted: this menu's branches inside `bubble`'s already-long
                    // chain is what the type checker gives up on.
                    .messageActions(link: $linkMenuURL, linkActions: { url in
                        var actions: [MessageAction] = [.openLink { KaChatLinkRouter.openAnywhere(url) }]
                        // never a Nextcloud share's address, as the message menu (audit 2026-12-06 L16)
                        if LinkPreviewService.nextcloudShareEndpoints(for: url) == nil {
                            actions.append(.copyLink { UIPasteboard.general.string = url.absoluteString })
                        }
                        // Reply, as 1:1 and groups have it (audit 2026-12-06 L15)
                        if let onReply { actions.append(.reply(onReply)) }
                        return actions
                    }, linkText: voicePayload == nil ? displayText : nil) {
                        bubbleActions(voicePayload: voicePayload)
                    }
            }
        }
            // Overlays are attached HERE - to the content-hugging Group, BEFORE the
            // `.frame(maxWidth: 280)` below - exactly like 1:1's `MessageBubbleView` and group
            // chat anchor theirs to the bubble itself. That frame EXPANDS to fill up to 280pt
            // regardless of how narrow the bubble is, so anything overlaid after it anchors to
            // the frame's screen-side corner and visibly floats away from a short bubble.
            .overlay(alignment: isOwnMessage ? .topLeading : .topTrailing) {
                if isEdited {
                    Text("edited")
                        .font(.scaled(size: 10))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color(.systemBackground)))
                        .offset(y: -8)
                }
            }
            .overlay(alignment: isOwnMessage ? .bottomLeading : .bottomTrailing) {
                if !reactions.isEmpty {
                    reactionPill
                        .offset(y: 10)
                }
            }
            // The pill is an overlay (no layout footprint) offset ~10pt below the bubble, so
            // reserve that space when reactions exist - otherwise it overlaps the next message.
            .padding(.bottom, reactions.isEmpty ? 0 : 16)
            .frame(maxWidth: 280, alignment: isOwnMessage ? .trailing : .leading)
            .tint(.accentColor)
            // `.simultaneousGesture` rather than `.onTapGesture(count: 2)`: the latter is a
            // discrete, exclusive gesture that a Button descendant (the truncated-text preview's
            // "Show More" tap target) would always win the race against, since a Button's tap
            // fires immediately on touch-up. Matches the fix already applied to the private-chat
            // text bubble/image bubble for the same reason.
            // Double-tap opens the quick-reaction bar (reactions + a reply shortcut) instead of
            // jumping straight into reply mode - matching 1:1/group bubbles' identical change.
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                UsernameMention.LinkTapDelay.noteDoubleTap()
                if onReact != nil {
                    activeQuickReactionMessageId.wrappedValue = message.id
                } else {
                    onReply?()
                }
            })
    }

    /// The long-press menu on a plain text bubble. Its own @ViewBuilder rather than inline:
    /// `bubble` is a long chain already, and the type checker solves a view expression whole.
    ///
    /// `voicePayload` is passed in, not read off `self`: `bubble` computes it once into a local
    /// that shadows the property, because the decode is a full JSON parse + base64 of the audio.
    private func bubbleActions(voicePayload: VoiceMessageSniff.Payload?) -> [MessageAction] {
        // Reply was reachable only by double-tapping into the quick-reaction bar,
        // which is not where anyone looks for it. Android has had it here all
        // along.
        var actions: [MessageAction] = onReply.map { [.reply($0)] } ?? []
        if let onEdit { actions.append(.edit(onEdit)) }
        if let firstLink {
            actions.append(.openLink {
                // Internal KaChat links open in-app rather than in Safari - see
                // `LinkifiedMessageTextView.Coordinator.handleTap`.
                KaChatLinkRouter.openAnywhere(firstLink)
            })
            // Not for a Nextcloud share: the link is the address of someone's file, and the
            // preview card already refuses to hand it out - same rule here, same classifier.
            if LinkPreviewService.nextcloudShareEndpoints(for: firstLink) == nil {
                actions.append(.copyLink { UIPasteboard.general.string = firstLink.absoluteString })
            }
        }
        if voicePayload == nil {
            actions.append(.copyMessage { onCopyMessage() })
        }
        if !isOwnMessage {
            actions.append(.report { onReport() })
        }
        if let onDelete, voicePayload == nil {
            actions.append(.deleteForEveryone(onDelete))
        }
        switch translationState {
        case .translated:
            if showsOriginalText {
                actions.append(.showTranslation { translation.showTranslation(key: translationKey) })
            } else {
                actions.append(.showOriginal { translation.showOriginal(key: translationKey) })
            }
        case .translating, .unavailable:
            break
        case .none, .failed:
            if voicePayload == nil, canTranslate {
                actions.append(.translate(into: PostTranslationService.readerLanguageName) { translate() })
            }
        }
        if let url = settingsViewModel.settings.kaspaExplorer.txURL(for: message.id) {
            actions.append(.explorer(url))
        }
        if isOwnMessage && message.deliveryStatus == .failed {
            actions.append(.retry(onRetry))
        }
        // The pill on the bubble shows WHICH emoji are on the message; it has no
        // room to say how many or from whom. This does.
        if !reactions.isEmpty, let onShowReactions {
            actions.append(.reactions(count: reactions.count, onShowReactions))
        }
        return actions
    }

    /// The line under a bubble, the same words KaPosts uses: "Translate" under someone else's
    /// message in another language (owner, 2026-11-24: as KaPost's "Translate post", not only in
    /// the long-press menu), then "Translating...", "Translated from Spanish - Show original", or
    /// why it could not be.
    @ViewBuilder
    private var translationStatus: some View {
        switch translationState {
        case .none:
            if voicePayload == nil, canTranslate {
                translationLink("Translate") { translate() }
            }
        case .translating:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Translating...")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        case .translated(_, let sourceName):
            if showsOriginalText {
                translationLink("Show translation") { translation.showTranslation(key: translationKey) }
            } else {
                HStack(spacing: 4) {
                    Text("Translated from \(sourceName)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("-")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    translationLink("Show original") { translation.showOriginal(key: translationKey) }
                }
            }
        case .failed:
            // A dropped connection or a server briefly away: tapping again is the fix.
            translationLink("Translation unavailable - try again") { translate() }
        case .unavailable(let reason):
            // The service's own reasons are English keys; a server message falls through as is.
            Text(AppLocalization.string(reason))
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private func translationLink(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundColor(.accentColor)
        }
        .buttonStyle(.plain)
    }

    private var deliveryStatus: some View {
        let status: DeliveryStatusLabel.Status
        switch message.deliveryStatus {
        case .failed: status = .failed
        case .pending: status = .pending
        case .sent: status = .sent
        case .unconfirmed: status = .unconfirmed
        }
        return DeliveryStatusLabel(status: status, retry: message.deliveryStatus == .failed ? onRetry : nil)
    }
}

#Preview {
    NavigationStack {
        PublicChatChannelView(channelName: "kaspa")
            .environmentObject(PublicChatService.shared)
            .environmentObject(ContactsManager.shared)
            .environmentObject(ChatService.shared)
            .environmentObject(WalletManager.shared)
    }
}

/// Calls `action` when the person starts dragging or flicking the scroll view (iOS 18 and later;
/// earlier, nothing).
private struct OnUserScroll: ViewModifier {
    let action: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollPhaseChange { _, phase in
                if phase == .interacting { action() }
            }
        } else {
            content
        }
    }
}

/// The distinct senders a room's @ suggestions walk, kept by reference until the room's messages change (audit
/// 2026-12-10-2 L13).
final class RoomMentionSenders {
    var key = ""
    var addresses: [String] = []
}
