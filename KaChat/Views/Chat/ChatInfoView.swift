import SwiftUI
import CoreImage
import UIKit

struct ChatInfoView: View {
    /// The one screen for anyone's profile: a 1:1 chat header, a group roster row and a public
    /// chat sender all open this, with the same title and the same rows.
    @Binding var contact: Contact
    /// Up over another sheet (the bell): closes that one, and this with it, when a row leaves for
    /// another tab. nil: this screen closes itself.
    var closeHost: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    /// Revealed values for the Aliases section's rows (nil while hidden behind dots).
    @State private var revealedReceivingAlias: String?
    @State private var revealedSendingAlias: String?

    @EnvironmentObject var contactsManager: ContactsManager
    @ObservedObject private var addressBook = AddressBookManager.shared
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    @EnvironmentObject var chatService: ChatService
    @EnvironmentObject var walletManager: WalletManager
    /// The address's `.kachat` identity (testnet): its label and its profile record - your own
    /// straight from the registry, anyone else's through the names indexer once one is connected.
    @ObservedObject private var kachatRegistry = KachatNamesRegistry.shared
    @ObservedObject private var socialImages = KachatSocialImageResolver.shared
    @State private var kachatLabel: String?
    @State private var kachatProfile: KachatNames.Profile?

    @State private var editedAlias: String = ""
    @State private var notificationModeOverride: ContactNotificationMode? = nil
    /// The name and notification choice as the screen opened with them: Save writes only when
    /// one of them changed, so looking at someone (a room member) and tapping Save never makes
    /// them a contact (audit 2026-12-01 M6).
    @State private var shownAlias: String = ""
    @State private var shownNotificationMode: ContactNotificationMode? = nil
    /// Why a save didn't happen (the add was refused: one of your own accounts), for the alert.
    @State private var saveRefusal: String?
    /// The same, when the Notifications choice couldn't be kept.
    @State private var notificationRefusal: String?
    @State private var asksToBlock = false
    private var isBlocked: Bool { chatService.isChatBlocked(contact.address) }
    private var blockTitle: String {
        String(format: AppLocalization.string("Block %@"), locale: AppLocalization.locale, contactsManager.displayName(for: contact))
    }
    /// Which section's half sheet is up.
    @State private var activeSheet: InfoSheet?

    private enum InfoSheet: String, Identifiable {
        case address, kachatNames, aliases, quantumSafe
        var id: String { rawValue }
    }
    /// The Notifications choice, in the app's panel beside its row (owner, 2026-12-05; a half
    /// sheet with a menu picker before). Held, not observed: `PanelMenuOverlay` draws it.
    @State private var notificationsMenu = PanelMenu()
    /// Where the Notifications row is, in the window: the panel grows out of it.
    @State private var notificationsCardFrame: CGRect = .zero
    /// Add to Contacts, or the Contacts entry, full screen.
    @State private var showAddressBookEditor = false
    @State private var showAvatarPreview = false
    @State private var showBannerPreview = false
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var toastStyle: ToastStyle = .success
    @State private var messageSent: Int = 0
    @State private var messageReceived: Int = 0
    @FocusState private var isEditing: Bool
    /// Their KaPost key (nil until found, or when they've never posted) and follow counts.
    @State private var kaPostsPubkey: String?
    @State private var followingCount: Int?
    @State private var followersCount: Int?
    @State private var followListKind: KaPostsFollowListView.Kind?

    /// A KaChat bot's User Info is only its name and its address: nobody to share or manage.
    private var isBot: Bool { KaChatBot.isBot(contact.address) }

    /// Your own User Info - reached from your own profile link. Shows who you are (name, avatar,
    /// KNS profile, address, domains, share) and none of the per-contact settings, which have
    /// nothing to act on when the person is you.
    private var isSelf: Bool {
        guard let mine = walletManager.currentWallet?.publicAddress.lowercased() else { return false }
        return mine == contact.address.lowercased()
    }

    private var messages: [ChatMessage] {
        chatService.conversations.first(where: { $0.contact.address == contact.address })?.messages ?? []
    }

    /// nil hides the "Chess Stats" row entirely - only shown once this contact has actually played
    /// at least one chess game (an always-visible "0W - 0L" on every contact who's never played
    /// would just be clutter). See `ChessGameService.record`.
    /// Counted once per change of the conversation (`chessRecordKey`), not in `body`: it parses
    /// every message, and this screen redraws on each ChatService update.
    @State private var chessRecord: ChessRecordValue?

    struct ChessRecordValue: Equatable {
        let wins: Int
        let losses: Int
    }

    private var chessRecordKey: String {
        let all = messages
        return "\(all.count)|\(all.last?.txId ?? "")"
    }

    private func computeChessRecord() -> ChessRecordValue? {
        guard let myAddress = walletManager.currentWallet?.publicAddress else { return nil }
        let hasChessHistory = messages.contains {
            if case .invite = ChessCodec.parseAny(MessageReplyCodec.unwrappedText($0.content)) { return true }
            return false
        }
        guard hasChessHistory else { return nil }
        let record = ChessGameService.record(in: messages, myAddress: myAddress, contactAddress: contact.address)
        return ChessRecordValue(wins: record.wins, losses: record.losses)
    }

    /// The `.kachat` profile's pieces, each looked up from its social link on this device. They
    /// come first; the KNS ones are the fallback.
    private var kachatAvatar: String? { socialImages.openedProfile(for: kachatProfile?.avatar, address: contact.address)?.avatar }
    private var kachatBanner: String? { socialImages.openedProfile(for: kachatProfile?.banner, address: contact.address)?.banner }
    private var kachatBio: String? { socialImages.openedProfile(for: kachatProfile?.bio, address: contact.address)?.bio }

    /// The address's active `.kachat` names, its primary (label) first.
    private var kachatNames: [String] {
        let names = kachatRegistry.cachedIdentity(for: contact.address)?.names ?? []
        guard let label = kachatLabel, names.contains(label) else { return names }
        return [label] + names.filter { $0 != label }
    }

    var body: some View {
        NavigationStack {
            Form {
                // Laid out as Profile's header (owner, 2026-11-26): banner, avatar with See All
                // Posts beside it, the name (still editable, pencil and Save), follow counts that
                // open the lists, the bio, then Add to Contact and Share.
                Section {
                    profileHeader
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }

                if isBot {
                    Section {
                        // the bot's link, copied: pasted in a chat or a post it's the bot's card (owner, 2026-12-10)
                        if let url = KaChatBot.bot(for: contact.address)?.shareURL {
                            infoCard("Share", systemImage: "square.and.arrow.up", opensMore: false) {
                                // the link alone (owner, 2026-12-10)
                                UIPasteboard.general.string = url.absoluteString
                                Haptics.success()
                                showToast(localized("Copied to clipboard"))
                            }
                        }
                        addressRows
                    }
                } else {
                    Section {
                        // Each section is a card that opens a half sheet. The form had grown to
                        // seven stacked sections - a QR, a domain list, alias reveals, system
                        // contact linking, two pickers and a stats block - which is a lot of screen
                        // to scroll past to reach any one of them.
                        // Straight into the 1:1 thread. This screen is also reached from a group
                        // roster, where the person may be someone you have
                        // never messaged - and the only route to them was backing out and finding
                        // them on the chat list.
                        if !isSelf {
                            infoCard(
                                "Open Chat",
                                systemImage: "bubble.left.and.bubble.right"
                            ) { openChatWithContact() }
                        }

                        addressRows

                        // On testnet: the address's .kachat names (its identity there, not KNS).
                        if KachatNamesService.isEnabled {
                            infoCard(
                                "Usernames",
                                systemImage: "at"
                            ) { activeSheet = .kachatNames }
                            .disabled(kachatNames.isEmpty)
                        }

                        // Per-contact settings: the chat's aliases, the Address Book entry and the
                        // notification choice. None of them has anything to act on in your own User
                        // Info.
                        if !isSelf {
                            infoCard(
                                "Aliases",
                                systemImage: "number"
                            ) { activeSheet = .aliases }

                            infoCard(
                                "Notifications",
                                systemImage: notificationModeOverride == .off ? "bell.slash" : "bell"
                            ) { openNotificationsMenu() }
                            .background(GeometryReader { geo in
                                Color.clear
                                    .onAppear { notificationsCardFrame = geo.frame(in: .global) }
                                    .onChange(of: geo.frame(in: .global)) { notificationsCardFrame = $0 }
                            })

                            // the one block: private messages, posts and rooms (audit 2026-12-28 M2)
                            infoCard(isBlocked ? "Unblock" : blockTitle, systemImage: "hand.raised", opensMore: false) {
                                if isBlocked {
                                    Haptics.impact(.light)
                                    chatService.unblock(contact.address)
                                } else {
                                    asksToBlock = true
                                }
                            }
                        }
                    }

                    if !isSelf {
                        infoSection
                    }
                }
            }
            .overlay { PanelMenuOverlay(menu: notificationsMenu) }
            .toast(message: toastMessage, style: toastStyle)
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .address: addressSheet
                case .kachatNames: kachatNamesSheet
                case .aliases: aliasesSheet
                case .quantumSafe: NavigationStack { QuantumSafeChatsView(showsDone: true) }
                }
            }
            .fullScreenCover(isPresented: $showAddressBookEditor) {
                AddressBookEntryEditor(
                    address: contact.address,
                    // the name in this screen's field, saved or just typed
                    presetName: editedAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? nil : editedAlias.trimmingCharacters(in: .whitespacesAndNewlines)
                ) { result in
                    // The editor gave them a name (or took it away) on the contact and the entry.
                    // Take it here too, or this screen's Save would write its older name back
                    // over both.
                    if let fresh = contactsManager.getContact(byAddress: contact.address) {
                        contact.alias = fresh.alias
                    }
                    editedAlias = contact.assignedName ?? addressBook.entry(for: contact.address)?.customName ?? ""
                    // saved there: nothing left for this screen's Save to write
                    shownAlias = editedAlias
                    switch result {
                    case .saved: showToast(localized("Saved to Contacts."))
                    case .removed: showToast(localized("Removed from Contacts."))
                    }
                }
            }
            .navigationDestination(isPresented: Binding(
                get: { followListKind != nil },
                set: { if !$0 { followListKind = nil } }
            )) {
                if let kind = followListKind {
                    KaPostsFollowListView(
                        kind: kind,
                        localFollowing: KaPostsFollowStore.shared.following,
                        // your own list when this is you (nil = the signed-in account's)
                        targetPubkey: isSelf ? nil : kaPostsPubkey,
                        onToggleFollow: { address, pubkey in
                            KaPostsView.toggleFollow(address: address, pubkey: pubkey) { text, _, isFailure in
                                showToast(text, style: isFailure ? .error : .success)
                            }
                        }
                    )
                    .environment(\.kaPostsBack, nil)
                }
            }
            .task(id: contact.address) { await loadFollowCounts() }
            .navigationTitle("User Info")
            .navigationBarTitleDisplayMode(.inline)
            .fullScreenCover(isPresented: $showBannerPreview) {
                KNSBannerFullscreenView(bannerURLString: kachatBanner, title: contactsManager.displayName(for: contact))
            }
            .fullScreenCover(isPresented: $showAvatarPreview) {
                KNSAvatarFullscreenView(
                    avatarURLString: kachatAvatar,
                    fallbackText: contactsManager.displayName(for: contact),
                    title: contactsManager.displayName(for: contact),
                    contactAddress: contact.address
                )
            }
            .toolbar {
                if isSelf {
                    // Nothing on your own User Info is editable, so nothing to save.
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            dismiss()
                        }
                    }
                    // only with something to save (owner, 2026-12-02)
                    if hasChanges {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") {
                                // stays open when the save was refused, so the alert can say why
                                if saveChanges() { dismiss() }
                            }
                        }
                    }
                }
            }
            .onAppear {
                // the name you gave them, wherever you gave it (the chat or the Address Book)
                editedAlias = contact.assignedName ?? addressBook.entry(for: contact.address)?.customName ?? ""
                notificationModeOverride = contact.notificationModeOverride
                shownAlias = editedAlias
                shownNotificationMode = notificationModeOverride
            }
            // the app's panel, never a system alert (audit 2026-12-10-6 UI4)
            .panelQuestion(blockTitle, note: "Hides their chat, posts and room messages, and stops them interacting with you.",
                           isPresented: $asksToBlock, choices: [
                .init(title: blockTitle, icon: "hand.raised", isDestructive: true) {
                    KaPostsModerationStore.shared.block(contact.address.lowercased())
                    showToast(localized("Blocked. Undo it in Settings > Chats & Posts > Blocked."))
                },
                .init(title: "Cancel", icon: "xmark", startsGroup: true),
            ])
            .panelNotice("Not Saved", $saveRefusal)
            .panelNotice("Not Saved", $notificationRefusal)
            .task {
                let stats = await MessageStore.shared.messageStats(contactAddress: contact.address)
                messageSent = stats.sent
                messageReceived = stats.received
            }
            .task(id: kachatRegistry.revision) { await loadKachatIdentity() }
            .task(id: chessRecordKey) {
                let record = computeChessRecord()
                if record != chessRecord { chessRecord = record }
            }
        }
    }

    /// The `.kachat` label and profile for this address (testnet only). Your own profile comes
    /// straight from the registry - the record you saved, even before any indexer has it.
    /// Someone else's comes from the names indexer; without one, only their label shows.
    private func loadKachatIdentity() async {
        guard KachatNamesService.isEnabled else {
            kachatLabel = nil
            kachatProfile = nil
            return
        }
        await kachatRegistry.refreshIfStale(maxAge: 300)
        let identity = try? await kachatRegistry.identity(address: contact.address)
        kachatLabel = identity?.label
        kachatProfile = (isSelf ? kachatRegistry.ownProfile(for: contact.address)?.profile : nil) ?? identity?.profile
    }

    private func formatAddress(_ address: String) -> String {
        guard address.count > 20 else { return address }
        let prefix = address.prefix(12)
        let suffix = address.suffix(8)
        return "\(prefix)...\(suffix)"
    }

    /// Copy Address, Show QR and View in Explorer, each its own row (owner, 2026-12-02).
    @ViewBuilder
    private var addressRows: some View {
        infoCard("Copy Address", systemImage: "doc.on.doc", opensMore: false) { copyAddress() }
        infoCard("Show QR", systemImage: "qrcode") { activeSheet = .address }
        if let url = settingsViewModel.settings.kaspaExplorer.addressURL(for: contact.address) {
            infoCard("View in Explorer", systemImage: "safari") { openURL(url) }
        }
    }

    private func copyAddress() {
        UIPasteboard.general.string = contact.address
        Haptics.success()
        showToast(contact.address.addressCopiedToastText)
    }

    /// Show QR: the QR screen everything else in K uses, as on their Posts profile (owner,
    /// 2026-12-02). Tap anywhere to copy.
    private var addressSheet: some View {
        NavigationStack {
            AddressReceiveView(
                title: contactsManager.displayName(for: contact),
                address: contact.address,
                addressLabel: AppLocalization.string("Chatting Address"),
                privacyNote: isSelf ? ReceiveNotes.chattingAddress : nil,
                notes: [ReceiveNotes.kaspaAndKusdt],
                icon: { KNSAvatarView(avatarURLString: kachatAvatar, fallbackText: "", size: 30, contactAddress: contact.address) }
            )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { activeSheet = nil }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    /// The address's `.kachat` names (testnet), its primary one marked.
    private var kachatNamesSheet: some View {
        NavigationStack {
            List {
                ForEach(kachatNames, id: \.self) { name in
                    HStack(spacing: 8) {
                        Text(verbatim: KachatNameLabel.display(name))
                            .lineLimit(1)
                        if name == kachatLabel {
                            Text("Primary")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.accentColor)
                        }
                        Spacer()
                        if !isSelf && !isBot {
                            setAsNameButton(for: name)
                        }
                    }
                    .contentShape(Rectangle())
                    .onLongPressGesture { copyProfileFieldValue("\(name).kachat", fieldName: "Domain") }
                }
            }
            .navigationTitle("Usernames")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    /// Set as Name: puts this .kachat name, bare ("alice", never the ending: owner, 2026-11-26),
    /// in this screen's name field. Nothing is saved until Save (top right); Cancel leaves their
    /// name as it was. Shown as set once it is what the field holds.
    @ViewBuilder
    private func setAsNameButton(for name: String) -> some View {
        let full = name
        if editedAlias.trimmingCharacters(in: .whitespacesAndNewlines) == full {
            Label("Their Name", systemImage: "checkmark")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
        } else {
            Button {
                Haptics.impact(.light)
                editedAlias = full
                activeSheet = nil
            } label: {
                Text("Set as Name")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.accentColor.opacity(0.15)))
            }
            .buttonStyle(.borderless)
        }
    }

    private var aliasesSheet: some View {
        NavigationStack {
            Form {
                // This conversation's deterministic pair aliases (DeterministicAlias, ECDH +
                // HKDF, 12 hex chars). Direction semantics match ChatService's routing state:
                // deriveMyAlias = deterministicMyAlias = incoming/watch (the alias messages
                // FROM this contact carry, what we watch for), deriveTheirAlias =
                // deterministicTheirAlias = outgoing/send (the alias OUR messages to them
                // carry). Hidden behind dots until tapped; keys are only touched on demand.
                Section {
                    aliasRow("Receiving alias", value: $revealedReceivingAlias) {
                        guard let key = walletManager.getPrivateKey() else { return nil }
                        return try? DeterministicAlias.deriveMyAlias(privateKey: key, theirAddress: contact.address)
                    }
                    aliasRow("Sending alias", value: $revealedSendingAlias) {
                        guard let key = walletManager.getPrivateKey() else { return nil }
                        return try? DeterministicAlias.deriveTheirAlias(privateKey: key, theirAddress: contact.address)
                    }
                } header: {
                    Text("Aliases")
                }
            }
            .navigationTitle("Aliases")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    /// Incoming Notifications for this person: the default, Off, No Sound or Sound, the one in
    /// effect checked. Takes effect as it's picked (`applyNotificationMode`).
    private func openNotificationsMenu() {
        let defaultTitle = String(format: AppLocalization.string("Default (%@)"), locale: AppLocalization.locale,
                                  settingsViewModel.settings.defaultIncomingNotificationMode.displayName)
        let choices: [(title: String, icon: String, mode: ContactNotificationMode?)] = [
            (defaultTitle, "gearshape", nil),
            ("Off", "bell.slash", .off),
            ("No Sound", "bell", .noSound),
            ("Sound", "speaker.wave.2", .sound),
        ]
        let items = choices.map { choice in
            FloatingActionMenu.Item(title: choice.title, icon: choice.icon) { applyNotificationMode(choice.mode) }
        }
        let selected = choices.first { $0.mode == notificationModeOverride }?.title
        Haptics.impact(.light)
        notificationsMenu.open(items, selected: selected, at: notificationsCardFrame, placement: .card)
    }

    private var infoSection: some View {
        Section("Info") {
            // whether this chat is quantum-safe (QuantumSafeViews.swift); a tap says how it works
            Button { activeSheet = .quantumSafe } label: {
                LabeledContent {
                    Text(verbatim: QuantumSafeChatStatus.of(contact.address).label)
                        .multilineTextAlignment(.trailing)
                } label: {
                    Text("Encryption").foregroundColor(.primary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            LabeledContent("Added") {
                Text(contact.addedAt, style: .date)
            }
            if let lastMessage = contact.lastMessageAt {
                LabeledContent("Last Message") {
                    if Date().timeIntervalSince(lastMessage) < 86_400 {
                        Text(lastMessage, style: .relative)
                    } else {
                        let days = max(1, Int(Date().timeIntervalSince(lastMessage) / 86_400))
                        Text("\(days) day\(pluralS(days)) ago")
                    }
                }
            }
            if let chessRecord {
                LabeledContent("Chess Stats") {
                    Text("\(chessRecord.wins)W - \(chessRecord.losses)L")
                }
            }
            HStack {
                StatItem(label: AppLocalization.string("Sent"), value: messageSent)
                Divider().frame(height: 32)
                StatItem(label: AppLocalization.string("Received"), value: messageReceived)
                Divider().frame(height: 32)
                StatItem(label: AppLocalization.string("Total"), value: messageSent + messageReceived)
            }
            .padding(.vertical, 4)
        }
    }

    /// One section, as a row that opens its half sheet. Title only - the contents belong in the
    /// sheet, and a trailing value on every row turned the list back into the dense screen the
    /// cards were meant to replace.
    private func infoCard(
        _ title: String,
        systemImage: String,
        opensMore: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.scaled(size: 16, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(width: 26)
                Text(LocalizedStringKey(title))
                    .foregroundColor(.primary)
                Spacer(minLength: 8)
                // not on a row that acts right here (Copy Address)
                if opensMore {
                    Image(systemName: "chevron.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Shares this person's profile link, the same link your own Profile shares:
    /// it previews with their name and avatar, opens a chat with them in KaChat, and offers the
    /// download to anyone without the app. The link alone, no text around it.
    @ViewBuilder
    // MARK: - Profile header

    private var profileHeader: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let kachatBanner {
                // full screen, as the avatar (owner, 2026-12-30)
                Button {
                    showBannerPreview = true
                } label: {
                    KNSBannerImageView(bannerURLString: kachatBanner, height: 140, cornerRadius: 14, fitsWidth: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Banner"))
            } else {
                LinearGradient(
                    colors: [Color.accentColor.opacity(0.55), Color.accentColor.opacity(0.15)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .frame(height: 120)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            HStack(alignment: .bottom) {
                Button {
                    showAvatarPreview = true
                } label: {
                    KNSAvatarView(
                        avatarURLString: kachatAvatar,
                        fallbackText: contactsManager.displayName(for: contact),
                        size: 76,
                        contactAddress: contact.address
                    )
                    .overlay(Circle().stroke(Color(uiColor: .systemGroupedBackground), lineWidth: 3))
                }
                .buttonStyle(.plain)
                .padding(.top, -38)
                Spacer(minLength: 12)
                // Posts switched off: no way into it from here (audit 2026-11-28 M2)
                if !isBot, KaPostsFeature.isEnabled {
                    Button {
                        Haptics.impact(.light)
                        openKaPostsProfile()
                    } label: {
                        GlassChipLabel(title: "See All Posts", systemImage: "newspaper")
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text("Opens their posts and replies."))
                }
            }
            .padding(.horizontal, 12)

            VStack(alignment: .leading, spacing: 6) {
                nameRow
                if !isBot, KaPostsFeature.isEnabled {
                    HStack(spacing: 16) {
                        followCountButton(followingCount, label: "Following", kind: .following)
                        followCountButton(followersCount, label: "Followers", kind: .followers)
                    }
                }
                if let kachatBio, !kachatBio.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ProfileBioText(bio: kachatBio)
                        .padding(.top, 2)
                    if let linktree = kachatProfile?.linktree, let url = URL(string: linktree) {
                        Link(destination: url) {
                            Label {
                                Text(verbatim: linktree.replacingOccurrences(of: "https://", with: ""))
                            } icon: {
                                Image(systemName: "link")
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                } else {
                    Text(formatAddress(contact.address))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                if !isBot {
                    HStack(spacing: 10) {
                        if !isSelf {
                            let saved = addressBook.entry(for: contact.address) != nil
                            Button {
                                showAddressBookEditor = true
                            } label: {
                                GlassChipLabel(
                                    title: saved ? "Edit Contact" : "Add as Contact",
                                    systemImage: saved ? "person.text.rectangle.fill" : "person.text.rectangle"
                                )
                            }
                            .buttonStyle(.plain)
                        }
                        if let url = KaChatInternalLink.profileShareURL(for: contact.address) {
                            ShareLink(
                                item: url,
                                preview: SharePreview(contactsManager.displayName(for: contact), image: Image("KaspaLogo"))
                            ) {
                                GlassChipLabel(title: "Share", systemImage: "square.and.arrow.up")
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("Share this profile"))
                        }
                    }
                    .padding(.top, 8)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)
        }
    }

    /// Your own name as it reads everywhere; anyone else's is the name you give them, typed here
    /// (the pencil focuses it) and kept by Save, with or without adding them to Contacts.
    @ViewBuilder
    private var nameRow: some View {
        if isSelf || isBot {
            // a bot keeps its own name
            Text(verbatim: isBot ? contactsManager.displayName(for: contact) : kachatLabel.map(KachatNameLabel.display) ?? contactsManager.displayName(for: contact))
                .font(.title3.weight(.bold))
                .lineLimit(1)
        } else {
            HStack(spacing: 4) {
                // The field is only as wide as the name, so the pencil sits right beside it
                // (owner, 2026-11-26): the hidden copy of the text sets the width, a long name
                // still truncates to the row.
                Text(verbatim: (editedAlias.isEmpty ? contactsManager.displayName(for: contact) : editedAlias) + " ")
                    .font(.title3.weight(.bold))
                    .lineLimit(1)
                    .hidden()
                    .overlay(alignment: .leading) {
                        // their name in full white until you type one of your own, as on Profile;
                        // gone while you edit, so the field is plainly empty to type in (owner,
                        // 2026-12-06: the address stayed there and read as text to delete)
                        TextField(
                            "",
                            text: $editedAlias,
                            prompt: Text(verbatim: isEditing ? "" : contactsManager.displayName(for: contact)).foregroundColor(.primary)
                        )
                        .font(.title3.weight(.bold))
                        .focused($isEditing)
                        .onChange(of: isEditing) { editing in
                            // a name that is only their address isn't one to edit around
                            guard editing, editedAlias.trimmingCharacters(in: .whitespaces).lowercased() == contact.address.lowercased() else { return }
                            editedAlias = ""
                        }
                    }
                    .layoutPriority(1)
                Button {
                    isEditing = true
                } label: {
                    Image(systemName: "pencil")
                        .font(.scaled(size: 15, weight: .semibold))
                        .foregroundColor(.accentColor)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Edit name"))
                Spacer(minLength: 0)
            }
        }
    }

    private func followCountButton(_ count: Int?, label: LocalizedStringKey, kind: KaPostsFollowListView.Kind) -> some View {
        Button {
            followListKind = kind
        } label: {
            HStack(spacing: 4) {
                Text("\(count ?? 0)")
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(.primary)
                Text(label)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
        .buttonStyle(.plain)
        // someone who never posted has no KaPost key, so no list to show
        .disabled(!isSelf && kaPostsPubkey == nil)
    }

    /// Their KaPost profile (posts and replies); yours is the Profile tab.
    private func openKaPostsProfile() {
        let address = contact.address
        leave()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            KaPostsDeepLink.openProfile(address: address)
        }
    }

    /// Closes for another tab: the sheet under this one too, if there is one.
    private func leave() {
        if let closeHost { closeHost() } else { dismiss() }
    }

    private func loadFollowCounts() async {
        // Posts off: the counts are hidden, so nothing is asked of its indexer (audit 2026-11-29)
        guard !isBot, KaPostsFeature.isEnabled else { return }
        let pubkey: String?
        if isSelf {
            pubkey = try? KaPostsAPIClient.shared.requesterPubkey()
            followingCount = KaPostsFollowStore.shared.following.count
        } else {
            pubkey = await KaPostsView.resolveKaPostsPubkey(address: contact.address)
        }
        // a look cut short finds nothing: it never undoes one that did, which left the counts there with their lists off (audit 2026-12-29)
        if let pubkey { kaPostsPubkey = pubkey }
        guard let pubkey,
              let details = try? await KaPostsAPIClient.shared.fetchUserDetails(pubkey: pubkey) else { return }
        followersCount = details.followersCount
        if !isSelf { followingCount = details.followingCount }
    }

    private func aliasRow(
        _ title: LocalizedStringKey,
        value: Binding<String?>,
        derive: @escaping () -> String?
    ) -> some View {
        Button {
            if let revealed = value.wrappedValue {
                UIPasteboard.general.string = revealed
                Haptics.success()
                showToast(localized("Alias copied to clipboard."))
            } else if let derived = derive() {
                value.wrappedValue = derived
            } else {
                showToast(localized("Alias unavailable."), style: .error)
            }
        } label: {
            HStack {
                Text(title)
                    .foregroundColor(.primary)
                Spacer()
                if let revealed = value.wrappedValue {
                    Text(revealed)
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundColor(.secondary)
                } else {
                    HStack(spacing: 6) {
                        Text(String(repeating: "\u{2022}", count: 12))
                            .foregroundColor(.secondary)
                        Image(systemName: "eye")
                            .font(.caption)
                            .foregroundColor(.accentColor)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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

    private func localized(_ key: String) -> String {
        AppLocalization.string(key)
    }

    private func localizedFormat(_ key: String, _ args: CVarArg...) -> String {
        String(format: AppLocalization.string(key), locale: AppLocalization.locale, arguments: args)
    }

    /// Ensures a contact row exists for this address (a group member may
    /// not be one yet), dismisses this sheet, and asks the router to open their thread.
    private func openChatWithContact() {
        let address = contact.address
        if contactsManager.getContact(byAddress: address) == nil {
            _ = try? contactsManager.addContact(address: address)
        }
        leave()
        // After the sheet's dismissal settles, so the router is not pushing underneath a
        // disappearing presentation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            NotificationCenter.default.post(
                name: .openChat,
                object: nil,
                userInfo: ["contactAddress": address]
            )
        }
    }

    /// The Notifications choice takes effect as it's picked, as the Chats list's Silence does: it
    /// waited for Save, so leaving with Cancel or Back dropped it without a word (audit
    /// 2026-11-24 notifications). Saved onto the stored contact, so nothing else on it goes stale;
    /// Save writes the same value again with the rest.
    private func applyNotificationMode(_ mode: ContactNotificationMode?) {
        let previous = notificationModeOverride
        // Read what's stored before touching the binding: someone who isn't a contact yet (a
        // room member) has nothing stored, and falling back to the binding after setting it
        // made the choice look saved, so it was never written (audit 2026-12-01-2 L19).
        let existing = contactsManager.getContact(byAddress: contact.address)
        notificationModeOverride = mode
        // Already stored as picked, or the default picked for someone with nothing stored:
        // nothing to write.
        let alreadyKept = existing.map { $0.notificationModeOverride == mode } ?? (mode == nil)
        if alreadyKept {
            if contact.notificationModeOverride != mode { contact.notificationModeOverride = mode }
            shownNotificationMode = mode
            return
        }
        var stored = existing ?? contact
        stored.notificationModeOverride = mode
        if contact.notificationModeOverride != mode { contact.notificationModeOverride = mode }
        if let refusal = saveContact(stored) {
            // Not kept: the picker goes back to what it was, and says why.
            notificationModeOverride = previous
            if contact.notificationModeOverride != previous { contact.notificationModeOverride = previous }
            notificationRefusal = refusal
        } else {
            // kept already: nothing left for Save
            shownNotificationMode = mode
        }
    }

    /// Writes the contact, adding it first when it isn't one yet: User Info opened from a public
    /// room shows a contact made only for looking, which `updateContact` alone would drop.
    /// Returns why it wasn't written (the add was refused: one of your own accounts), else nil.
    private func saveContact(_ updated: Contact) -> String? {
        guard contactsManager.getContact(byAddress: updated.address) == nil else {
            contactsManager.updateContact(updated)
            return nil
        }
        do {
            var added = try contactsManager.addContact(address: updated.address, isAutoAdded: true)
            added.alias = updated.alias
            added.notificationModeOverride = updated.notificationModeOverride
            contactsManager.updateContact(added)
            contact = added
            return nil
        } catch KasiaError.ownAccountAddress {
            return localized("This address is one of your own accounts, so its name and notification setting weren't saved.")
        } catch {
            return UserFacingError.message(for: error)
        }
    }

    private var nameChanged: Bool {
        comparableName(editedAlias) != comparableName(shownAlias)
    }

    /// A name that is only their address counts as no name: focusing the field clears it, and
    /// that alone isn't a change for Save to write (audit 2026-12-06 L17).
    private func comparableName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.lowercased() == contact.address.lowercased() ? "" : trimmed
    }

    /// Something for Save to write: the name, as the Notifications choice is kept when it's picked
    /// (`applyNotificationMode`). Save shows only then.
    private var hasChanges: Bool {
        nameChanged || notificationModeOverride != shownNotificationMode
    }

    /// Writes what changed, and only that: nothing changed, nothing is written, so Save on
    /// someone who isn't a contact (a room member) just closes (audit 2026-12-01 M6). False when
    /// the write was refused; `saveRefusal` then says why.
    private func saveChanges() -> Bool {
        let trimmedAlias = editedAlias.trimmingCharacters(in: .whitespaces)
        let nameChanged = self.nameChanged
        guard hasChanges else { return true }

        var updatedContact = contact
        updatedContact.alias = trimmedAlias.isEmpty
            ? Contact.generateDefaultAlias(from: contact.address)
            : trimmedAlias
        updatedContact.notificationModeOverride = notificationModeOverride
        if let refusal = saveContact(updatedContact) {
            saveRefusal = refusal
            return false
        }
        contact = contactsManager.getContact(byAddress: updatedContact.address) ?? updatedContact
        // One name per person: the Address Book entry, if there is one, takes the same name - so
        // clearing it here really clears it, and they go by their .kachat name or their address.
        if nameChanged, let entry = addressBook.entry(for: contact.address), entry.customName != (trimmedAlias.isEmpty ? nil : trimmedAlias) {
            _ = try? addressBook.save(address: entry.address, name: trimmedAlias, note: entry.note)
        }
        shownAlias = editedAlias
        shownNotificationMode = notificationModeOverride
        return true
    }

    private func copyProfileFieldValue(_ value: String, fieldName: String) {
        UIPasteboard.general.string = value
        Haptics.success()
        // The field's name is translated too, or "Bio copied" stayed half English.
        showToast(localizedFormat("%@ copied to clipboard.", localized(fieldName)))
    }
}

private struct StatItem: View {
    let label: String
    let value: Int

    var body: some View {
        VStack(spacing: 2) {
            Text("\(value)")
                .font(.headline.monospacedDigit())
            Text(label)
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}
