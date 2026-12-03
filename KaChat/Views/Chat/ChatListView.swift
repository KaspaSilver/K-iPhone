import SwiftUI
import UserNotifications
import UIKit

struct ChatListView: View {
    @EnvironmentObject var chatService: ChatService
    @EnvironmentObject var groupChatService: GroupChatService
    @EnvironmentObject var contactsManager: ContactsManager
    @EnvironmentObject var walletManager: WalletManager
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// One row of the list: chats, groups and public rooms share it, by latest activity (rooms
    /// moved in from their own tab on 2026-11-21).
    private enum ChatListEntry: Identifiable {
        case chat(Conversation)
        case group(GroupChat)
        case room(PublicChatRoomSummary)

        var id: String {
            switch self {
            case .chat(let conversation): return ChatListView.entryID(conversation)
            case .group(let group): return ChatListView.entryID(group)
            case .room(let room): return "r:\(room.channelName)"
            }
        }
    }

    /// What the + sheet is showing: the choice, or the screen it led to.
    private enum CreateStep { case menu, chat, group, publicRoom }
    /// What the + opened, carried by the sheet itself: the Public Chats page's + always shows New
    /// Public Chat. A flag beside a separate step once showed New Chat / New Group Chat there (a
    /// stale step, or the last close's reset landing after a quick reopen, 2026-11-26).
    private struct CreateOpen: Identifiable {
        let id = UUID()
        let publicRoom: Bool
    }

    /// The list's three pages, switched by the cycle button beside the title (owner, 2026-11-25):
    /// your chats and groups, the public rooms, or the bots (their own page since 2026-12-02).
    private enum ListPage: Hashable, CaseIterable {
        case chats, publicChats, bots
        var title: String {
            switch self {
            case .chats: return "Private Chats"
            case .publicChats: return "Public Chats"
            case .bots: return "Bots"
            }
        }
        var searchPrompt: LocalizedStringKey {
            switch self {
            case .chats: return "Search chats"
            case .publicChats: return "Search public chats"
            case .bots: return "Search bots"
            }
        }
        /// The page a tap on the cycle button goes to.
        var next: ListPage {
            let all = Self.allCases
            return all[((all.firstIndex(of: self) ?? 0) + 1) % all.count]
        }
    }
    @State private var listPage: ListPage = .chats

    /// The public rooms (Public Chats live in this list since 2026-11-21), as their summaries:
    /// last message, time and unread count, published only when one changes (audit #29). The
    /// service itself isn't observed: it publishes for every room event, chess moves included,
    /// and each of those re-merged and sorted the whole list.
    @ObservedObject private var roomSummaries = PublicChatRoomSummaries.shared
    /// For actions only (join, mute, mark read): never read for drawing.
    private var publicChats: PublicChatService { PublicChatService.shared }
    @State private var selectedPublicRoom: String?
    /// A room you made, waiting on its delete confirmation (one the indexer keeps leaves at once:
    /// it can be added again from Add Room).
    @State private var roomToLeave: String?

    @State private var searchText = ""
    @State private var selectedContact: Contact?
    /// The list is on screen. A chat asked for from another tab (Posts' Chat) is opened once it
    /// is: pushed while the tab was still switching, it showed a blank screen (owner, 2026-12-01).
    @State private var listOnScreen = false
    /// The Chats tab has been showing for a moment (audit 2026-12-01-3 C1). With a group or room
    /// pushed over the list, the list never appears, so a chat asked for then is held until the
    /// tab shows rather than until `listOnScreen`, which would hold it for good.
    @State private var chatsTabSettled = false
    @State private var selectedGroup: GroupChat?
    /// Group ids pinned up into the circles row, newest pin first, saved per wallet.
    @State private var groupPins: [String] = []
    /// The pinned group whose long-press half sheet is up (list rows swipe instead).
    @State private var groupActionTarget: GroupChat?
    /// A group waiting on its delete confirmation.
    @State private var groupDeleteTarget: GroupChat?
    /// Public rooms pinned up into the circles row (room names), newest pin first, saved per
    /// wallet (`kachat_room_pins_<wallet>`).
    @State private var roomPins: [String] = []
    /// The pinned room whose long-press half sheet is up (list rows swipe instead).
    @State private var roomActionTarget: PublicChatRoomSummary?
    /// The pinned bot whose long-press half sheet is up (list rows swipe instead).
    @State private var botActionTarget: BotEntry?
    @State private var showMessageRequests = false
    @State private var selectedContactStartInPaymentMode = false
    /// The bottom-right +: New Chat or New Group Chat, then that screen, all in one sheet.
    @State private var createOpen: CreateOpen?
    @State private var createStep: CreateStep = .menu
    @State private var createDetent: PresentationDetent = Self.createMenuHeight
    /// From a profile link: the person whose User Info is up.
    @State private var linkedProfileContact: Contact?
    /// What is pinned into the circle rows, newest pin first, saved per wallet: chats
    /// ("c:<address>", above Private Chats) and bots ("b:<address>", above the Bots page). (The
    /// key once held groups too, as "g:<groupId>"; the rows ignore them.)
    @State private var circlePins: [String] = []
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var toastStyle: ToastStyle = .success
    @State private var loadedConversationCount = 80
    @State private var isPaginatingConversations = false
    @State private var filteredConversationsCache: [Conversation] = []
    @State private var refreshClock = RefreshClock()
    @State private var entriesMemo = EntriesMemo()
    /// Today, for the rows' "Yesterday" / day labels; moved on at midnight (release audit C2).
    @State private var rowDayStamp = ConversationRowContent.todayStamp()
    @State private var hasAppearedOnce = false
    @State private var searchFilterTask: Task<Void, Never>?
    /// True for the duration of a pull-to-refresh. While set, conversation/contact changes DON'T
    /// rebuild the visible list — reloading the underlying List mid-spin resets the native refresh
    /// control's animation, which is what made the wheel blink/stutter. The coalesced changes are
    /// applied in one pass when the pull finishes (the spinner is dismissing then anyway).
    @State private var isPullRefreshing = false
    @State private var splitColumnVisibility: NavigationSplitViewVisibility = .all
    @State private var showBulkDeleteConfirmation = false
    /// Row-level delete targets from a row's swipe or a circle's half sheet - separate from the
    /// Select-mode bulk selection state so such a delete never touches (or is blocked by) edit mode.
    /// Confirmed via their own alerts below, which reuse `deleteConversations`.
    @State private var rowDeleteContact: Contact?
    /// The pinned chat whose long-press action sheet is up (list rows swipe instead).
    @State private var conversationActionTarget: Conversation?
    /// The chat row's "Add to Contacts" tile: the contact whose entry sheet is up.
    @State private var addressBookTarget: Contact?
    /// Read directly; names, pictures and Address Book changes redraw the list through
    /// `IdentityChangeTicker`, batched a quarter second at a time (audit 2026-11-27 C2). The rows
    /// take their names from here and observe nothing themselves.
    private var addressBook: AddressBookManager { .shared }
    @ObservedObject private var identityTicker = IdentityChangeTicker.shared
    @State private var editMode: EditMode = .inactive
    /// Select mode's chats and groups, as `entryID`s.
    @State private var selectedEntryIDs: Set<String> = []

    private let conversationPageSize = 80
    private let conversationPrefetchThreshold = 12

    private var shouldUseSplitLayout: Bool {
#if targetEnvironment(macCatalyst)
        true
#else
        horizontalSizeClass == .regular
#endif
    }

    var body: some View {
        Group {
            if shouldUseSplitLayout {
                NavigationSplitView(columnVisibility: $splitColumnVisibility) {
                    chatListPane
                } detail: {
                    splitDetailPane
                }
                .navigationSplitViewStyle(.balanced)
                .onAppear {
                    splitColumnVisibility = .all
                }
            } else {
                NavigationStack {
                    chatListPane
                        .modifier(ChatDetailNavigationDestination(
                            selectedContact: $selectedContact,
                            startInPaymentMode: selectedContactStartInPaymentMode
                        ))
                        .modifier(GroupChatDetailNavigationDestination(selectedGroup: $selectedGroup))
                        .modifier(PublicChatChannelDestination(selectedChannel: $selectedPublicRoom))
                }
            }
        }
    }

    private var chatListPane: some View {
        // Split into staged intermediate variables (rather than one long chained-modifier
        // expression) so the type checker isn't solving toolbar + searchable/refreshable/toast/
        // sheet + three `.alert`s + two custom modifiers + `.environment` all as a single
        // expression - that combination is what triggered "unable to type-check in reasonable
        // time" once the third `.alert` (bulk delete) was added.
        let withToolbar = VStack(spacing: 0) {
            PinnedListHeader(title: "Chats", search: $searchText,
                             prompt: listPage.searchPrompt,
                             accessory: AnyView(pageCycleButton))
            chatListContent
                .scrollDismissesKeyboard(.immediately)
        }
            .navigationTitle("Chats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // No gear for Public Chats any more (owner, 2026-11-26): nothing is added by
                // default, so there's nothing to switch off. Rooms come from Add Room (the +).
                ToolbarItem(placement: .principal) {
                    balanceToolbarView
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if editMode == .active {
                        Button(isEverythingSelected ? "Deselect All" : "Select All") {
                            selectedEntryIDs = isEverythingSelected ? [] : Set(selectableIDs)
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    // On both pages (owner, 2026-11-25): rooms are marked read or unread, pinned
                    // and deleted in bulk too. Bots (2026-12-02) have all of it but Delete.
                    Button(editMode == .active ? "Cancel" : "Select") {
                        withAnimation {
                            editMode = editMode == .active ? .inactive : .active
                        }
                    }
                }
            }

        let withPresentation = withToolbar
            .refreshable {
                isPullRefreshing = true
                await chatService.fetchNewMessages()
                await groupChatService.performCatchUpSync()
                isPullRefreshing = false
                // Apply everything that changed during the pull in a single rebuild, now that the
                // refresh control is no longer animating — so the wheel spins smoothly throughout.
                refreshFilteredConversations()
            }
            .toast(message: toastMessage, style: toastStyle)

        let withAlerts = withPresentation
            .sheet(item: $addressBookTarget) { contact in
                AddressBookEntryEditor(
                    address: contact.address,
                    presetName: contact.assignedName
                ) { _ in }
            }
            .sheet(item: $conversationActionTarget) { conversation in
            conversationRowSheet(for: conversation)
        }
        .alert(
                bulkDeleteAlertTitle,
                isPresented: $showBulkDeleteConfirmation
            ) {
                Button("Delete", role: .destructive) {
                    if listPage == .publicChats {
                        deleteRooms(selectedRoomNames)
                    } else {
                        let contacts = selectedChats.map { $0.contact }
                        let groups = selectedGroups
                        if !contacts.isEmpty { deleteConversations(contacts) }
                        if !groups.isEmpty { deleteGroups(groups) }
                    }
                    selectedEntryIDs = []
                    editMode = .inactive
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(bulkDeleteAlertMessage)
            }

        // Single-row deletes confirm through their own alerts (same destructive-confirm
        // pattern and wording as the bulk alert above, singular) - staged as separate variables
        // for the same type-checker reason as the rest of this chain.
        let withRowDeleteAlert = withAlerts
            .alert(
                "Delete Chat?",
                isPresented: Binding(
                    get: { rowDeleteContact != nil },
                    set: { if !$0 { rowDeleteContact = nil } }
                ),
                presenting: rowDeleteContact
            ) { contact in
                Button("Delete", role: .destructive) {
                    deleteConversations([contact])
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This permanently deletes every message in this chat from this device. This cannot be undone.")
            }

        let withGroupAlerts = withRowDeleteAlert
            .sheet(item: $groupActionTarget) { group in
                groupActionSheet(for: group)
            }
            .sheet(item: $roomActionTarget) { room in
                roomActionSheet(for: room)
            }
            .sheet(item: $botActionTarget) { entry in
                botActionSheet(for: entry)
            }
            .alert(
                "Delete Group?",
                isPresented: Binding(get: { groupDeleteTarget != nil }, set: { if !$0 { groupDeleteTarget = nil } }),
                presenting: groupDeleteTarget
            ) { group in
                Button("Delete", role: .destructive) { deleteGroups([group]) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This removes this group and its messages from this device. This cannot be undone, and other members keep their copies.")
            }

        // Opening one closes the other, on a phone and in the iPad's detail pane.
        let withGroupRouting = withGroupAlerts
            .onChange(of: selectedContact?.address) { address in
                if address != nil { selectedGroup = nil }
                // A bot's chat opened from anywhere (its notification) goes back to its page.
                if let address, KaChatBot.isBot(address), listPage != .bots { listPage = .bots }
            }
            .onChange(of: selectedGroup?.id) { id in
                if id != nil { selectedContact = nil }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openGroup)) { notification in
                handleOpenGroupNotification(notification)
            }
            .onChange(of: groupChatService.pendingGroupNavigation) { newValue in
                if newValue != nil { checkPendingGroupNavigation() }
            }
            .onChange(of: groupChatService.pendingGroupListNavigation) { newValue in
                if newValue { groupChatService.pendingGroupListNavigation = false }
            }
            .onChange(of: groupChatService.pendingMessageRequestsOpen) { newValue in
                if newValue { openPendingMessageRequests() }
            }
            // A pending group tap that arrived before its group was created (catch-up in flight)
            // resolves the instant the group is inserted into the list.
            .onChange(of: groupChatService.groups) { _ in
                checkPendingGroupNavigation()
            }
            .onAppear {
                loadGroupPins()
                loadRoomPins()
                checkPendingGroupNavigation()
                groupChatService.pendingGroupListNavigation = false
                openPendingMessageRequests()
            }

        return withGroupRouting
            .environment(\EnvironmentValues.editMode, $editMode)
    }

    @ViewBuilder
    private var splitDetailPane: some View {
        if let group = selectedGroup {
            GroupChatDetailView(group: group, onDeleted: { selectedGroup = nil })
                .id(group.id)
        } else if let contact = selectedContact {
            ChatDetailView(contact: contact, startInPaymentMode: selectedContactStartInPaymentMode)
                .id(contact.id)
        } else if let room = selectedPublicRoom {
            PublicChatChannelView(channelName: room)
                .id(room)
        } else {
            splitEmptyDetailView
        }
    }

    @ViewBuilder
    private var chatListContent: some View {
        // The chats and groups, or the public rooms, with what's pinned as circles above them
        // (`ChatCirclesStrip`); the bots are a list of their own. One ZStack, so what's attached
        // below belongs to all the pages.
        ZStack {
            if listPage == .bots {
                botsPageContent
            } else {
                chatsTabContent
            }
        }
        .onAppear {
            // Cold start from a profile link.
            if chatService.pendingProfileAddress != nil { openPendingProfile() }
        }
        .onChange(of: walletManager.currentWallet?.publicAddress) { _ in
            loadCirclePins()
            loadGroupPins()
            loadRoomPins()
            // An account switch keeps this view alive, so a chat open in the old account would
            // otherwise reopen in the new one. Every account starts on its own list.
            selectedContact = nil
            selectedGroup = nil
            selectedContactStartInPaymentMode = false
            linkedProfileContact = nil
            selectedEntryIDs = []
        }
        .onAppear { loadCirclePins() }
        // Public rooms: only the ones the person added (none at the start since 2026-11-26), and a
        // room handed over by a tapped notification or a room link opens here.
        .onAppear {
            publicChats.ensureDefaultChannelsJoined()
            // back on the Rooms page (from a room, another tab): its rows checked against the
            // indexer, so a deleted message leaves a preview too
            if listPage == .publicChats { publicChats.checkListedRoomsAgainstIndexer() }
            if let pending = publicChats.pendingPublicChatNavigation {
                publicChats.pendingPublicChatNavigation = nil
                DispatchQueue.main.async { openRoomFromHandoff(pending) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openPublicChat)) { notification in
            guard let channel = notification.userInfo?["channel"] as? String else { return }
            openRoomFromHandoff(channel)
        }
        // A retired room's pin moved to its new room: read the pins again, or the next pin change
        // here writes the old copy back and the pin is lost (audit 2026-11-25 C10).
        .onReceive(NotificationCenter.default.publisher(for: .publicRoomPinsChanged)) { _ in
            loadRoomPins()
        }
        // Midnight (posted on waking too, if asleep then): the rows' times become "Yesterday".
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            rowDayStamp = ConversationRowContent.todayStamp()
        }
        // Chats tapped again on the dock (owner, 2026-11-26): an open chat, group or room closes
        // back to the list; on the list, it goes to the next page (Private Chats, Public Chats, Bots)
        // as the button beside the title does.
        .onReceive(NotificationCenter.default.publisher(for: .chatsTabReselected)) { _ in
            if selectedContact != nil || selectedGroup != nil || selectedPublicRoom != nil {
                selectedContact = nil
                selectedGroup = nil
                selectedPublicRoom = nil
                return
            }
            editMode = .inactive
            selectedEntryIDs = []
            withAnimation(.easeInOut(duration: 0.25)) {
                listPage = listPage.next
            }
        }
        // Select is the chats page's: any page change (a room handoff included) ends it, or the
        // rooms page kept Select mode with no Cancel (audit 2026-11-25 C10).
        .onChange(of: listPage) { page in
            if editMode == .active { editMode = .inactive }
            if !selectedEntryIDs.isEmpty { selectedEntryIDs = [] }
            if page == .publicChats { publicChats.checkListedRoomsAgainstIndexer() }
        }
        .onChange(of: roomSummaries.pendingRoom) { newValue in
            guard let channel = newValue, publicChats.pendingPublicChatNavigation == channel else { return }
            publicChats.pendingPublicChatNavigation = nil
            openRoomFromHandoff(channel)
        }
        .sheet(isPresented: Binding(get: { roomToLeave != nil }, set: { if !$0 { roomToLeave = nil } })) {
            if let name = roomToLeave { leaveRoomSheet(name) }
        }
        .safeAreaInset(edge: .bottom) {
            if editMode == .active {
                selectionActionBar
            }
        }
        .overlay(alignment: .bottomTrailing) {
            // Nothing to add on the bots page.
            if editMode != .active, listPage != .bots {
                newButton
            }
        }
        .sheet(item: $createOpen, onDismiss: resetCreateSheet) { open in
            createSheet(open)
                .environmentObject(walletManager)
        }
        .onChange(of: editMode) { newValue in
            if newValue == .inactive {
                selectedEntryIDs = []
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openChat)) { notification in
            handleOpenChatNotification(notification)
        }
        // another tab shows, or a chat is pushed over the list
        .onDisappear { listOnScreen = false }
        // The tab showing (audit 2026-12-01-3 C1), for a chat asked for while a group or room is
        // pushed over the list. Settled a moment after the switch, as onAppear waits a turn, so a
        // chat is never pushed while the tab is still switching.
        .onReceive(KaPostsDockRouter.shared.$selectedTab) { tab in
            let showing = tab == .chats || (tab == .hub && HubRouter.shared.openSection == .chats)
            guard showing else {
                chatsTabSettled = false
                return
            }
            guard !chatsTabSettled else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard MainTabView.chatsOnScreenNow else { return }
                chatsTabSettled = true
                checkPendingNavigation()
            }
        }
        .onAppear {
            listOnScreen = true
            // on the next turn, once the tab switch that brought the list up has settled
            DispatchQueue.main.async { checkPendingNavigation() }
            requestNotificationPermissionIfNeeded()
            // Back from a chat: its fully loaded history can go now, once the pop has finished
            // (audit 2026-11-27 C4: the trim's publish and the list rebuild ran during the slide).
            // The paging is kept, so rows past the first page don't vanish mid-slide. The first
            // appearance builds the list at once.
            if !hasAppearedOnce {
                hasAppearedOnce = true
                refreshFilteredConversations()
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 450_000_000)
                chatService.trimLeftConversationIfNeeded()
                if !isPullRefreshing { refreshFilteredConversations() }
            }
            Task { _ = try? await walletManager.refreshBalance() }
        }
        .onChange(of: searchText) { newValue in
            if newValue.isEmpty {
                loadedConversationCount = conversationPageSize
                scheduleFilteredConversationsRefresh(debounce: false)
            } else {
                scheduleFilteredConversationsRefresh(debounce: true)
            }
        }
        .onChange(of: chatService.conversations) { _ in
            // A pending chat tap whose contact didn't exist yet resolves the moment the
            // conversation (or the contact, below) is created by the catch-up sync.
            checkPendingNavigation()
            // Suppressed during a pull-to-refresh; the pull's completion handler rebuilds once.
            guard !isPullRefreshing else { return }
            // Coalesced: a sync files messages one by one, and rebuilding the list for each one
            // stalled scrolling while it ran.
            scheduleFilteredConversationsRefresh(debounce: true)
        }
        .onChange(of: contactsManager.contacts) { _ in
            checkPendingNavigation()
            guard !isPullRefreshing else { return }
            scheduleFilteredConversationsRefresh(debounce: true)
        }
        // Accept / Reject / Private move chats between the list and Message Requests.
        .onChange(of: chatService.chatRequestsRevision) { _ in
            scheduleFilteredConversationsRefresh(debounce: false)
        }
        .sheet(isPresented: $showMessageRequests) {
            MessageRequestsView()
        }
        .onDisappear {
            searchFilterTask?.cancel()
        }
        .task {
            await chatService.refreshLatestReactionPreviews()
        }
        .onChange(of: chatService.pendingChatNavigation) { newValue in
            if newValue != nil {
                checkPendingNavigation()
            }
        }
        .onChange(of: chatService.pendingProfileAddress) { newValue in
            if newValue != nil { openPendingProfile() }
        }
        .sheet(isPresented: Binding(
            get: { linkedProfileContact != nil },
            set: { if !$0 { linkedProfileContact = nil } }
        )) {
            if let contact = linkedProfileContact {
                NavigationStack {
                    ChatInfoView(
                        contact: Binding(
                            get: { linkedProfileContact ?? contact },
                            set: { linkedProfileContact = $0 }
                        )
                    )
                }
            }
        }
    }

    private func handleOpenChatNotification(_ notification: Notification) {
        guard let contactAddress = notification.userInfo?["contactAddress"] as? String else { return }
        let startInPaymentMode = notification.userInfo?["paymentMode"] as? Bool ?? false
        // Not on screen yet (the tab is switching to Chats): opened by `checkPendingNavigation`
        // once the list appears, never pushed onto a stack that isn't showing.
        if !startInPaymentMode && !pendingChatCanOpen {
            chatService.pendingChatNavigation = contactAddress
            return
        }
        navigateToChat(address: contactAddress, startInPaymentMode: startInPaymentMode)
    }

    /// Whether a chat asked for now can be pushed (audit 2026-12-01-3 C1), checked on every path
    /// into `checkPendingNavigation`: the list on screen, a chat already open (it swaps in
    /// place), the iPad's split view, or a group or room pushed over the list while the Chats
    /// tab is showing. Anything else waits for the list (or the tab) to appear.
    private var pendingChatCanOpen: Bool {
        if shouldUseSplitLayout || listOnScreen || selectedContact != nil { return true }
        if selectedGroup != nil || selectedPublicRoom != nil { return chatsTabSettled }
        return false
    }

    /// A profile link: that person's User Info. Someone new gets an auto-added contact, so the
    /// name and settings saved there stick. Your own link
    /// shows your own User Info from a throwaway value - you are never added as your own contact.
    private func openPendingProfile() {
        guard let address = chatService.pendingProfileAddress else { return }
        chatService.pendingProfileAddress = nil
        let contact = walletManager.currentWallet?.publicAddress.lowercased() == address.lowercased()
            ? Contact(address: address)
            : (contactsManager.getContact(byAddress: address) ?? contactsManager.getOrCreateContact(address: address))
        // A profile sheet already up (or one SwiftUI declined to present) would leave the binding
        // stuck true, and no later link could open. Close it first, then present the new one.
        if linkedProfileContact != nil {
            linkedProfileContact = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { linkedProfileContact = contact }
        } else {
            linkedProfileContact = contact
        }
    }

    private func checkPendingNavigation() {
        guard let contactAddress = chatService.pendingChatNavigation else { return }
        // Held, not consumed, while the list isn't showing (audit 2026-12-01-3 C1): the
        // pendingChatNavigation, conversations and contacts onChange handlers call this too, and
        // pushed a chat onto a stack mid tab switch (a blank screen). The list's onAppear, or the
        // tab settling with a group or room up, runs it again.
        guard pendingChatCanOpen else { return }
        // Same rule as checkPendingGroupNavigation: don't consume the tap
        // until its contact actually exists locally. A notification from someone not in the address book yet (a
        // handshake, or a first message/payment whose contact the catch-up sync creates moments
        // later) is tapped on a cold start BEFORE that sync lands - consuming it here would
        // clear the target and navigate nowhere. The contacts/conversations onChange handlers
        // below re-run this the instant the contact appears.
        guard contactsManager.contacts.contains(where: { $0.address == contactAddress }) ||
                chatService.conversations.contains(where: { $0.contact.address == contactAddress }) else { return }
        chatService.pendingChatNavigation = nil
        if let open = selectedContact, open.address != contactAddress {
            // A chat is already open on top of this list, so the swap belongs to ChatDetailView's
            // own in-place handler (navigateToChat deliberately no-ops in that case). It only
            // listens for the notification, and the one this tap posted arrived before the
            // contact existed - re-post it now that it resolves.
            NotificationCenter.default.post(
                name: .openChat,
                object: nil,
                userInfo: ["contactAddress": contactAddress]
            )
            return
        }
        navigateToChat(address: contactAddress)
    }

    private func navigateToChat(address: String, startInPaymentMode: Bool = false) {
        // Find contact by address
        let contact: Contact?
        if let c = contactsManager.contacts.first(where: { $0.address == address }) {
            contact = c
        } else if let conversation = chatService.conversations.first(where: { $0.contact.address == address }) {
            contact = conversation.contact
        } else {
            contact = nil
        }
        guard let target = contact else { return }

        if shouldUseSplitLayout {
            selectedContactStartInPaymentMode = startInPaymentMode
            selectedContact = target
            return
        }

        // When a chat is already open, ChatDetailView handles the switch
        // in-place via its own .onReceive(.openChat) handler.
        if selectedContact == nil {
            selectedContactStartInPaymentMode = startInPaymentMode
            selectedContact = target
        }
    }

    /// The floating glass "+" in the bottom-right corner, opening the New sheet.
    private var newButton: some View {
        Button {
            Haptics.impact(.light)
            if listPage == .publicChats {
                // the Public Chats page's + is Add Room (`PublicRoomBrowserView`)
                createDetent = .large
                createOpen = CreateOpen(publicRoom: true)
            } else {
                createStep = .menu
                createDetent = Self.createMenuHeight
                createOpen = CreateOpen(publicRoom: false)
            }
        } label: {
            Image(systemName: "plus")
                .font(.scaled(size: 22, weight: .semibold))
                .foregroundColor(.accentColor)
                .frame(width: 56, height: 56)
                .background(
                    Circle()
                        .fill(.regularMaterial)
                        .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.8))
                        .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
                )
        }
        .padding(.trailing, 20)
        .padding(.bottom, 16)
        .accessibilityLabel(Text("New"))
    }

    /// New Chat or New Group Chat, and then that screen at full height; on the Public Chats page,
    /// New Public Chat alone.
    @ViewBuilder
    private func createSheet(_ open: CreateOpen) -> some View {
        Group {
            switch open.publicRoom ? .publicRoom : createStep {
            case .menu:
                createMenu
            case .chat:
                AddContactView(
                    startInGroupMode: false,
                    onAdd: { contact in
                        _ = chatService.getOrCreateConversation(for: contact)
                        selectedContactStartInPaymentMode = false
                        selectedContact = contact
                        createOpen = nil
                    },
                    onCancel: resetCreateSheet
                )
            case .group:
                AddContactView(
                    startInGroupMode: true,
                    onCreateGroup: { group in
                        createOpen = nil
                        selectedGroup = group
                    },
                    onCancel: resetCreateSheet
                )
            case .publicRoom:
                // Add Room (owner, 2026-11-26): every room the indexer keeps with Join, Other
                // Languages, and Create
                PublicRoomBrowserView(
                    onOpenRoom: { name in
                        createOpen = nil
                        openRoom(name)
                    },
                    onClose: { createOpen = nil }
                )
            }
        }
        .presentationDetents(open.publicRoom ? [.large] : [Self.createMenuHeight, .large], selection: $createDetent)
        .presentationDragIndicator(.visible)
    }

    private var createMenu: some View {
        VStack(spacing: 12) {
            Text("New")
                .font(.headline)
                .padding(.top, 20)
                .padding(.bottom, 4)
            ActionSheetRow(
                title: "New Chat",
                subtitle: "Message someone by their address or name.",
                systemImage: "bubble.left"
            ) {
                createDetent = .large
                createStep = .chat
            }
            ActionSheetRow(
                title: "New Group Chat",
                subtitle: "Start a group with the people you choose.",
                systemImage: "person.3"
            ) {
                createDetent = .large
                createStep = .group
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func resetCreateSheet() {
        createStep = .menu
        createDetent = Self.createMenuHeight
    }

    private static let createMenuHeight: PresentationDetent = .height(250)

    // MARK: - Public rooms

    private func openRoom(_ name: String) {
        selectedContact = nil
        selectedGroup = nil
        selectedPublicRoom = name
    }

    /// A room handed over from outside: a tapped notification, a shared room link, an @mention in
    /// Profile's bell. The name is checked again (a link's is anyone's). A room not in the list is
    /// asked about first (owner, 2026-11-26: no room is added unasked); a link has already asked
    /// and joined by the time it lands here.
    private func openRoomFromHandoff(_ rawName: String) {
        guard let normalized = KaChatInternalLink.normalizeAndValidateChannel(rawName) else { return }
        listPage = .publicChats
        guard publicChats.channels.contains(where: { $0.channelName == normalized }) else {
            KaChatLinkRouter.askToJoinRoom(normalized)
            return
        }
        openRoom(normalized)
    }

    /// The rooms in the list (a default room switched off by an older build is left
    /// out), filtered by the search. Pinned rooms are circles instead, except while searching.
    private var displayedRooms: [PublicChatRoomSummary] {
        let rooms = roomSummaries.rooms
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            let pinned = Set(roomPins)
            return pinned.isEmpty ? rooms : rooms.filter { !pinned.contains($0.channelName) }
        }
        return rooms.filter { $0.channelName.range(of: query, options: .caseInsensitive) != nil }
    }

    /// The pinned rooms, in pin order (newest pin first). Empty while searching: the results list
    /// them with the rest. A room switched off or left finds nothing and shows nowhere.
    private var pinnedRoomSummaries: [PublicChatRoomSummary] {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !roomPins.isEmpty else { return [] }
        let byName = Dictionary(roomSummaries.rooms.map { ($0.channelName, $0) }, uniquingKeysWith: { a, _ in a })
        return roomPins.compactMap { byName[$0] }
    }

    private var roomPinsKey: String? {
        guard let address = walletManager.currentWallet?.publicAddress.lowercased() else { return nil }
        return "kachat_room_pins_\(address)"
    }

    private func loadRoomPins() {
        guard let key = roomPinsKey else { roomPins = []; return }
        roomPins = UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    private func toggleRoomPin(_ name: String) {
        if let index = roomPins.firstIndex(of: name) {
            roomPins.remove(at: index)
            showToast(AppLocalization.string("Unpinned"))
        } else {
            roomPins.insert(name, at: 0)
            showToast(AppLocalization.string("Pinned to the top row"))
        }
        if let key = roomPinsKey { UserDefaults.standard.set(roomPins, forKey: key) }
    }

    /// A room switched off or deleted loses its pin, so it comes back in the list, not the row.
    private func dropRoomPin(_ name: String) {
        guard let index = roomPins.firstIndex(of: name) else { return }
        roomPins.remove(at: index)
        if let key = roomPinsKey { UserDefaults.standard.set(roomPins, forKey: key) }
    }

    /// A pinned room's long-press half sheet: read state, pin, notifications and delete.
    private func roomActionSheet(for room: PublicChatRoomSummary) -> some View {
        let channel = room.channel
        let isPinned = roomPins.contains(room.channelName)
        return VStack(spacing: 12) {
            Text(verbatim: "#\(room.displayName)")
                .font(.headline)
                .lineLimit(1)
                .padding(.top, 20)
                .padding(.bottom, 4)

            ActionSheetTiles {
                if room.unreadCount > 0 {
                    ActionSheetRow(title: "Mark as Read", subtitle: "Clears the unread badge on this public chat.", systemImage: "envelope.open") {
                        roomActionTarget = nil
                        publicChats.markChannelRead(channel.channelName)
                        roomSummaries.recompute()
                    }
                } else {
                    ActionSheetRow(title: "Mark as Unread", subtitle: "Puts the unread badge back so you come across it again.", systemImage: "envelope.badge") {
                        roomActionTarget = nil
                        publicChats.markChannelUnread(channel.channelName)
                        roomSummaries.recompute()
                    }
                }
                ActionSheetRow(
                    title: isPinned ? "Unpin" : "Pin to Top Row",
                    subtitle: isPinned ? "Moves it back into your chats." : "Moves it into the row above your chats.",
                    systemImage: isPinned ? "pin.slash" : "pin"
                ) {
                    roomActionTarget = nil
                    toggleRoomPin(channel.channelName)
                }
                ActionSheetRow(
                    title: channel.notifyEnabled ? "Mute" : "Unmute",
                    subtitle: channel.notifyEnabled
                        ? "No notifications from this public chat."
                        : "Notifications from this public chat resume.",
                    systemImage: channel.notifyEnabled ? "bell.slash" : "bell"
                ) {
                    roomActionTarget = nil
                    toggleRoomNotify(channel)
                }
                ActionSheetRow(title: "Delete", subtitle: "Removes this public chat from your chats.", systemImage: "trash", tint: .red) {
                    roomActionTarget = nil
                    // One turn later: the confirmation can't present while this sheet goes down.
                    DispatchQueue.main.async { deleteRoom(channel.channelName) }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .presentationDetents([.height(ActionSheetTileMetrics.sheetHeight(tiles: 4))])
        .presentationDragIndicator(.visible)
    }

    /// Who wrote a room's newest message, as its row says it.
    private func roomSenderName(_ room: PublicChatRoomSummary) -> String? {
        guard let sender = room.lastSender else { return nil }
        if sender == walletManager.currentWallet?.publicAddress { return AppLocalization.string("You") }
        return contactsManager.displayName(for: sender)
    }

    private func roomRow(_ room: PublicChatRoomSummary) -> some View {
        let channel = room.channel
        return Button {
            if editMode == .active {
                toggleSelection(Self.roomEntryID(channel.channelName))
                return
            }
            Haptics.impact(.light)
            openRoom(channel.channelName)
        } label: {
            ChatsRoomRow(room: room, senderName: roomSenderName(room))
                .equatable()
        }
        .buttonStyle(ChatRowPressStyle())
        // Delete, Mute and Pin; no full swipe, so a long swipe can't start a delete
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                deleteRoom(channel.channelName)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .tint(.red)
            Button {
                toggleRoomNotify(channel)
            } label: {
                Label(LocalizedStringKey(channel.notifyEnabled ? "Mute" : "Unmute"),
                      systemImage: channel.notifyEnabled ? "bell.slash" : "bell")
            }
            .tint(.orange)
            Button {
                toggleRoomPin(channel.channelName)
            } label: {
                let isPinned = roomPins.contains(channel.channelName)
                Label(LocalizedStringKey(isPinned ? "Unpin" : "Pin"), systemImage: isPinned ? "pin.slash" : "pin")
            }
            .tint(.accentColor)
        }
        .tag(Self.roomEntryID(channel.channelName))
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if room.unreadCount > 0 {
                Button {
                    publicChats.markChannelRead(channel.channelName)
                    roomSummaries.recompute()
                } label: {
                    Label("Mark as Read", systemImage: "envelope.open")
                }
                .tint(.accentColor)
            } else {
                Button {
                    publicChats.markChannelUnread(channel.channelName)
                    roomSummaries.recompute()
                } label: {
                    Label("Mark as Unread", systemImage: "envelope.badge")
                }
                .tint(.accentColor)
            }
        }
        .listRowBackground(Color.clear)
    }

    /// A room the indexer keeps leaves at once (Add Room brings it back, history and all). A room
    /// you made asks first: its messages on this device go.
    private func deleteRoom(_ name: String) {
        if PublicChatService.isIndexerTracked(name) {
            publicChats.removeFromList(name)
            dropRoomPin(name)
            roomSummaries.recompute()
            if selectedPublicRoom == name { selectedPublicRoom = nil }
            showToast(String(format: AppLocalization.string("#%@ removed. Add it again anytime from Add Room."),
                             locale: AppLocalization.locale, name))
        } else {
            roomToLeave = name
        }
    }

    private func toggleRoomNotify(_ channel: PublicChatChannel) {
        let newValue = !channel.notifyEnabled
        publicChats.setNotifyEnabled(newValue, forChannel: channel.channelName)
        roomSummaries.recompute()
        let isIndexed = PublicChatService.isIndexerTracked(channel.channelName)
        showToast(AppLocalization.string(newValue
            ? (isIndexed
                ? "You'll get notifications for new messages in this public chat, even when the app is closed"
                : "You'll get a notification for new messages in this public chat as long as your app remains open")
            : "Notifications are off for this public chat"))
    }

    private func leaveRoomSheet(_ name: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "trash")
                .font(.scaled(size: 30))
                .foregroundColor(.red)
                .padding(.top, 26)
            Text("Delete #\(name)?")
                .font(.title3.weight(.bold))
            Text("Every message cached for this room on this device is deleted. This cannot be undone - rejoining later starts with no history.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            ActionSheetRow(title: "Delete", subtitle: "Removes this room and its messages from this device.", systemImage: "trash", tint: .red) {
                publicChats.leaveChannel(name)
                dropRoomPin(name)
                roomSummaries.recompute()
                if selectedPublicRoom == name { selectedPublicRoom = nil }
                roomToLeave = nil
            }
            ActionSheetRow(title: "Keep", subtitle: "Leave the room as it is.", systemImage: "xmark") {
                roomToLeave = nil
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .fittedSheetDetent(estimate: 360)
        .presentationDragIndicator(.visible)
    }


    /// The Public Chats page with no rooms (how it starts since 2026-11-26), laid out as
    /// Contacts' empty page: what goes here, and Add Room.
    private var emptyRoomsView: some View {
        VStack(spacing: 14) {
            Image(systemName: "number")
                .font(.system(size: 44))
                .foregroundColor(.accentColor)
            Text("No public chats yet")
                .font(.headline)
            Text("Add rooms the indexer keeps, like #kaspa, or create your own. Nothing is added unless you choose it.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Button {
                createDetent = .large
                createOpen = CreateOpen(publicRoom: true)
            } label: {
                Label("Add Room", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(32)
    }

    /// Private Chats, Public Chats or Bots, beside the title; a tap fades to the next page. Its red
    /// count is the unread of the public chats (rooms with their bell on) and the bots, on any
    /// page; the dock's Chats badge counts the chats, groups and bots (owner, 2026-11-25).
    private var pageCycleButton: some View {
        let roomUnread = roomSummaries.rooms.filter(\.channel.notifyEnabled).reduce(0) { $0 + $1.unreadCount }
        let unread = roomUnread + botEntries.reduce(0) { $0 + max(0, $1.conversation?.unreadCount ?? 0) }
        return CycleCapsuleButton(options: ListPage.allCases, selection: Binding(
            get: { listPage },
            set: { page in
                editMode = .inactive
                selectedEntryIDs = []
                listPage = page
            }
        ), title: { $0.title }, hint: "Switches between your chats, public chats and bots")
        .overlay(alignment: .topTrailing) {
            if unread > 0 {
                Text(verbatim: AppTabBadge.label(unread))
                    .font(.caption2.weight(.bold))
                    .monospacedDigit()
                    .foregroundColor(.white)
                    .padding(.horizontal, 5)
                    .frame(minWidth: 18, minHeight: 18)
                    .background(Capsule().fill(Color.red))
                    .offset(x: 6, y: -7)
                    .allowsHitTesting(false)
            }
        }
        .padding(.top, 4)
    }

    private var emptyStateView: some View {
        VStack(spacing: 20) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.scaled(size: 60))
                .foregroundColor(.secondary)

            Text("No Conversations Yet")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Start a new chat by adding a contact")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
        }
        .padding()
    }

    private var splitEmptyDetailView: some View {
        VStack(spacing: 12) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.scaled(size: 44))
                .foregroundColor(.secondary)

            Text("Select a chat")
                .font(.title3)
                .fontWeight(.semibold)

            Text("Choose a conversation on the left")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
        .background(Color(UIColor.systemBackground))
    }

    /// Everything Select All picks on the page shown.
    private var selectableIDs: [String] {
        listPage == .bots ? listedBots.map { Self.botPinId($0.bot) } : allEntries.map(\.id)
    }

    private var isEverythingSelected: Bool {
        let total = selectableIDs.count
        return total > 0 && selectedEntryIDs.count >= total
    }

    private var selectionCount: Int {
        selectedEntryIDs.count
    }

    private var selectedChats: [Conversation] {
        filteredConversationsCache.filter { selectedEntryIDs.contains(Self.entryID($0)) }
    }

    private var selectedGroups: [GroupChat] {
        groupChatService.groups.filter { selectedEntryIDs.contains(Self.entryID($0)) }
    }

    fileprivate static func entryID(_ conversation: Conversation) -> String {
        "c:\(conversation.contact.id.uuidString)"
    }

    fileprivate static func entryID(_ group: GroupChat) -> String {
        "g:\(group.id)"
    }

    fileprivate static func roomEntryID(_ channelName: String) -> String {
        "r:\(channelName)"
    }

    /// The rooms picked in Select mode on the Public Chats page, by name.
    private var selectedRoomNames: [String] {
        selectedEntryIDs.compactMap { $0.hasPrefix("r:") ? String($0.dropFirst(2)) : nil }.sorted()
    }

    /// The chats and groups matching the search, most recent message first. Pinned ones are in the
    /// circles row, not the list, except while searching.
    private var allEntries: [ChatListEntry] {
        if listPage == .publicChats {
            // rooms nobody has written in keep their order (see below)
            return displayedRooms.enumerated()
                .sorted { $0.element.activity != $1.element.activity ? $0.element.activity > $1.element.activity : $0.offset < $1.offset }
                .map { ChatListEntry.room($0.element) }
        }
        let pinnedChats = searchText.isEmpty ? pinnedChatConversations : [:]
        let groupMessages = groupChatService.groupMessages
        let groups = displayedGroups
        let groupDates = groups.map { groupMessages[$0.id]?.last?.timestamp ?? $0.createdAt }
        // Worked out again only when what it's built from changed (audit 2026-11-27 C4): every
        // ChatService publish while a chat is open re-ran this merge and sort under it. An
        // unchanged chat list is the same array, so comparing it is a pointer check.
        let key = EntriesKey(search: searchText, chats: filteredConversationsCache,
                             pinnedChatIds: Set(pinnedChats.keys), groups: groups, groupDates: groupDates)
        // Only the order is memoized, as places in today's arrays (release audit C3): an equal
        // key has the same chats and groups in the same places, but `Conversation ==` reads the
        // tail only, so a held copy could show a long voice note's stale status.
        if entriesMemo.key != key {
            var dated: [(at: Date, slot: EntrySlot)] = filteredConversationsCache.enumerated()
                .filter { pinnedChats.isEmpty || pinnedChats[Self.chatPinId($0.element.contact.address)] == nil }
                .map { ($0.element.lastMessage?.timestamp ?? Date.distantPast, EntrySlot.chat($0.offset)) }
            dated += groupDates.enumerated().map { ($0.element, EntrySlot.group($0.offset)) }
            // ties (rooms nobody has written in) keep their order: `sorted` isn't stable, and they'd
            // swap places from one redraw to the next
            entriesMemo.order = dated.enumerated()
                .sorted { $0.element.at != $1.element.at ? $0.element.at > $1.element.at : $0.offset < $1.offset }
                .map(\.element.slot)
            entriesMemo.key = key
        }
        let chats = filteredConversationsCache
        return entriesMemo.order.compactMap { slot in
            switch slot {
            case .chat(let index): return index < chats.count ? .chat(chats[index]) : nil
            case .group(let index): return index < groups.count ? .group(groups[index]) : nil
            }
        }
    }

    /// What the chats page's entries are built from (`allEntries`).
    private struct EntriesKey: Equatable {
        let search: String
        let chats: [Conversation]
        let pinnedChatIds: Set<String>
        let groups: [GroupChat]
        let groupDates: [Date]
    }
    /// Where an entry sits in `filteredConversationsCache` or the displayed groups.
    private enum EntrySlot { case chat(Int), group(Int) }
    /// The last chats-page order, held by reference so filling it redraws nothing.
    private final class EntriesMemo {
        var key: EntriesKey?
        var order: [EntrySlot] = []
    }

    // MARK: - Bots

    /// Every bot, always, with its chat when there is one. Bot chats are only on this page, never
    /// in the chat list.
    private var botEntries: [BotEntry] {
        let chats = Dictionary(
            chatService.conversations
                .filter { KaChatBot.isBot($0.contact.address) && !contactsManager.isAddressDeleted($0.contact.address) }
                .map { ($0.contact.address.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return KaChatBot.available.map { BotEntry(bot: $0, conversation: chats[$0.address.lowercased()]) }
    }

    /// The bots matching the search, latest activity first; ones never written to keep their order.
    private var displayedBots: [BotEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching: [BotEntry] = botEntries.filter { entry in
            query.isEmpty || entry.bot.name.range(of: query, options: .caseInsensitive) != nil
        }
        let dated: [(at: Date, offset: Int)] = matching.enumerated().map { item in
            (at: item.element.conversation?.lastMessage?.timestamp ?? Date.distantPast, offset: item.offset)
        }
        let order = dated.sorted { a, b in
            a.at == b.at ? a.offset < b.offset : a.at > b.at
        }
        return order.map { matching[$0.offset] }
    }

    /// Opens the bot's chat, starting it the first time.
    private func openBot(_ bot: KaChatBot) {
        guard let contact = bot.startChat() else { return }
        selectedContactStartInPaymentMode = false
        selectedContact = contact
    }

    /// A bot's id in the circle pins.
    private static func botPinId(_ bot: KaChatBot) -> String { "b:\(bot.address.lowercased())" }

    /// The bots pinned up out of the list, in pin order. None while searching: the results list
    /// them with the rest, as on the other pages.
    private var pinnedBots: [BotEntry] {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let byId = Dictionary(botEntries.map { (Self.botPinId($0.bot), $0) }, uniquingKeysWith: { first, _ in first })
        return circlePins.compactMap { byId[$0] }
    }

    /// The bots in the list itself: the ones not pinned up, or every match while searching.
    private var listedBots: [BotEntry] {
        let pinnedIds = Set(pinnedBots.map(\.id))
        return displayedBots.filter { !pinnedIds.contains($0.id) }
    }

    /// The Bots page (owner, 2026-12-02): every bot as a row, or as a circle above them once
    /// pinned. They're always there: never Delete. Swipe left to silence or pin, right for the read
    /// state; a circle holds for the same, and Select does it to several.
    private var botsPageContent: some View {
        let pinned = pinnedBots
        let rows = listedBots
        return List(selection: $selectedEntryIDs) {
            if !pinned.isEmpty {
                botCircles(pinned)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            ForEach(rows) { entry in
                botRow(entry)
            }
        }
        .listStyle(.plain)
        .overlay(alignment: .center) {
            if KaChatBot.available.isEmpty {
                Text("Bots run on mainnet only.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
        .transition(.opacity)
    }

    private func botCircles(_ entries: [BotEntry]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(entries) { entry in
                    PinnedCircleButton(
                        name: entry.bot.name,
                        unreadCount: entry.conversation?.unreadCount ?? 0,
                        showsPin: true,
                        isSelecting: editMode == .active,
                        // the hold's touch-up still fires the circle's Button
                        onTap: {
                            guard botActionTarget == nil else { return }
                            openBot(entry.bot)
                        },
                        onLongPress: { botActionTarget = entry }
                    ) {
                        BotAvatar(systemImage: entry.bot.systemImage, size: 60)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    /// A pinned bot's half sheet: read state, Unpin and Silence. Never Delete.
    private func botActionSheet(for entry: BotEntry) -> some View {
        let conversation = entry.conversation
        let isSilent = conversation?.contact.notificationModeOverride == .off
        return VStack(spacing: 12) {
            Text(verbatim: entry.bot.name)
                .font(.headline)
                .lineLimit(1)
                .padding(.top, 20)
                .padding(.bottom, 4)

            ActionSheetTiles {
                if let conversation, conversation.lastMessage != nil {
                    if conversation.unreadCount > 0 {
                        ActionSheetRow(title: "Mark as Read", subtitle: "Clears the unread badge on this chat.", systemImage: "envelope.open") {
                            botActionTarget = nil
                            Task { await chatService.markConversationAsRead(conversation) }
                        }
                    } else {
                        ActionSheetRow(title: "Mark as Unread", subtitle: "Puts the unread badge back so you come across it again.", systemImage: "envelope.badge") {
                            botActionTarget = nil
                            chatService.markConversationAsUnread(conversation)
                        }
                    }
                }
                ActionSheetRow(title: "Unpin", subtitle: "Moves it back into your chats.", systemImage: "pin.slash") {
                    botActionTarget = nil
                    toggleCirclePin(Self.botPinId(entry.bot))
                }
                if let conversation {
                    ActionSheetRow(
                        title: isSilent ? "Unsilence" : "Silence",
                        subtitle: isSilent
                            ? "Notifications from this chat resume."
                            : "No notification from this chat, whatever your app-wide setting says.",
                        systemImage: isSilent ? "bell" : "bell.slash"
                    ) {
                        botActionTarget = nil
                        setSilent(!isSilent, for: conversation.contact)
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .presentationDetents([.height(ActionSheetTileMetrics.sheetHeight(tiles: 3))])
        .presentationDragIndicator(.visible)
    }

    private func botRow(_ entry: BotEntry) -> some View {
        Button {
            if editMode == .active {
                toggleSelection(Self.botPinId(entry.bot))
            } else {
                openBot(entry.bot)
            }
        } label: {
            if let conversation = entry.conversation, conversation.lastMessage != nil {
                ConversationRowContent(
                    conversation: conversation,
                    name: entry.bot.name,
                    fetchState: chatService.chatFetchStates[conversation.contact.address],
                    reactionPreview: chatService.latestReactionByContact[conversation.contact.address],
                    previewMessage: conversation.lastMessage.map { chatService.messageForPreview($0) },
                    myAddress: walletManager.currentWallet?.publicAddress,
                    botImage: entry.bot.systemImage,
                    dayStamp: rowDayStamp
                )
                .equatable()
            } else {
                // nothing said yet: what the bot does
                BotIntroRow(bot: entry.bot, isSilenced: entry.conversation?.contact.notificationModeOverride == .off)
            }
        }
        .buttonStyle(ChatRowPressStyle())
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if let contact = entry.conversation?.contact {
                let isSilent = contact.notificationModeOverride == .off
                Button {
                    setSilent(!isSilent, for: contact)
                } label: {
                    Label(LocalizedStringKey(isSilent ? "Unsilence" : "Silence"), systemImage: isSilent ? "bell" : "bell.slash")
                }
                .tint(.orange)
            }
            let pinId = Self.botPinId(entry.bot)
            let isPinned = circlePins.contains(pinId)
            Button {
                toggleCirclePin(pinId)
            } label: {
                Label(LocalizedStringKey(isPinned ? "Unpin" : "Pin"), systemImage: isPinned ? "pin.slash" : "pin")
            }
            .tint(.accentColor)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if let conversation = entry.conversation, conversation.lastMessage != nil {
                chatSwipeRightActions(conversation)
            }
        }
        .tag(Self.botPinId(entry.bot))
        .listRowBackground(
            shouldUseSplitLayout && selectedContact?.address.lowercased() == entry.bot.address.lowercased()
                ? Color.accentColor.opacity(0.14)
                : Color.clear
        )
    }

    // MARK: - Circles (pinned chats)

    private var circlePinsKey: String? {
        guard let address = walletManager.currentWallet?.publicAddress.lowercased() else { return nil }
        return "kachat_chat_circle_pins_\(address)"
    }

    private func loadCirclePins() {
        guard let key = circlePinsKey else { circlePins = []; return }
        circlePins = UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    /// Pin a chat or a bot up into its page's row (newest pin first), or unpin it.
    private func toggleCirclePin(_ id: String) {
        if let index = circlePins.firstIndex(of: id) {
            circlePins.remove(at: index)
            showToast(AppLocalization.string("Unpinned"))
        } else {
            circlePins.insert(id, at: 0)
            showToast(AppLocalization.string("Pinned to the top row"))
        }
        if let key = circlePinsKey { UserDefaults.standard.set(circlePins, forKey: key) }
    }

    /// A chat's id in the row's pins.
    private static func chatPinId(_ address: String) -> String { "c:\(address.lowercased())" }

    /// The chats pinned up into the row, by pin id. A deleted chat's pin finds nothing and shows
    /// nothing.
    private var pinnedChatConversations: [String: Conversation] {
        let ids = Set(circlePins.filter { $0.hasPrefix("c:") })
        guard !ids.isEmpty else { return [:] }
        var result: [String: Conversation] = [:]
        for conversation in chatService.conversations where !contactsManager.isAddressDeleted(conversation.contact.address) {
            let id = Self.chatPinId(conversation.contact.address)
            if ids.contains(id) { result[id] = conversation }
        }
        return result
    }

    /// A pinned chat's name in the row: as its list row names it.
    private func circleName(for conversation: Conversation) -> String {
        isOwnChat(conversation.contact)
            ? AppLocalization.string("Your Address")
            : contactsManager.displayName(for: conversation.contact)
    }

    private var chatsTabContent: some View {
        // Pinned chats and groups live in the circles row, not the list - except while searching,
        // when the results are the whole match, pinned or not.
        // each page has its own circles: pinned chats and groups, or pinned rooms
        let onChats = listPage == .chats
        let pinnedChats = searchText.isEmpty && onChats ? pinnedChatConversations : [:]
        let pinnedGroups = onChats ? pinnedGroupChats : []
        let pinnedRooms = onChats ? [] : pinnedRoomSummaries
        let entries = allEntries
        let totalCount = entries.count
        let displayed: [ChatListEntry]
        if searchText.isEmpty {
            let count = min(totalCount, max(loadedConversationCount, conversationPageSize))
            displayed = Array(entries.prefix(count))
        } else {
            displayed = entries
        }

        let showsRequestsRow = onChats && searchText.isEmpty && editMode != .active
        let requestCount = showsRequestsRow
            ? chatService.messageRequestCount + groupChatService.pendingGroupInvites.count
            : 0
        return List(selection: $selectedEntryIDs) {
            // What you pinned, as circles under the search bar - swipe sideways for all of them.
            // Tap opens, hold opens their half sheet. No row with nothing pinned.
            if !pinnedChats.isEmpty || !pinnedGroups.isEmpty || !pinnedRooms.isEmpty {
                ChatCirclesStrip(
                    pins: onChats ? circlePins : [],
                    pinnedChats: pinnedChats,
                    pinnedGroups: pinnedGroups,
                    groupUnreadCount: { groupChatService.unreadCount(for: $0) },
                    onOpenGroup: { group in
                        guard groupActionTarget == nil else { return }
                        selectedGroup = group
                    },
                    onLongPressGroup: { groupActionTarget = $0 },
                    pinnedRooms: pinnedRooms,
                    onOpenRoom: { room in
                        guard roomActionTarget == nil else { return }
                        Haptics.impact(.light)
                        openRoom(room.channelName)
                    },
                    onLongPressRoom: { roomActionTarget = $0 },
                    chatName: circleName(for:),
                    // The open is guarded on the hold's half sheet: the hold's touch-up still fires
                    // the circle's Button (simultaneousGesture), and opened the chat behind it.
                    onOpenChat: { conversation in
                        guard conversationActionTarget == nil else { return }
                        selectedContactStartInPaymentMode = false
                        selectedContact = conversation.contact
                    },
                    // A pinned chat holds to the chat row's own half sheet (with Unpin).
                    onLongPressChat: { conversationActionTarget = $0 }
                )
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }
            // People who wrote first and haven't been accepted - one row, always there, right
            // above the chats (NO_HANDSHAKE_MESSAGING.md).
            if showsRequestsRow {
                Button {
                    Haptics.impact(.light)
                    showMessageRequests = true
                } label: {
                    MessageRequestsRow(count: requestCount)
                }
                .buttonStyle(ChatRowPressStyle())
                .listRowBackground(Color.clear)
            }
            if !displayed.isEmpty {
                ForEach(Array(displayed.enumerated()), id: \.element.id) { index, entry in
                    Group {
                        switch entry {
                        case .chat(let conversation): chatRow(conversation)
                        case .group(let group): groupRow(group)
                        case .room(let room): roomRow(room)
                        }
                    }
                    .onAppear {
                        maybeLoadMoreConversations(
                            currentIndex: index,
                            displayedCount: displayed.count,
                            totalCount: totalCount
                        )
                    }
                }

                if onChats {
                    Text("\(totalCount) chat\(pluralS(totalCount))")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
        }
        .listStyle(.plain)
        .overlay(alignment: .center) {
            // Only when there are no chats at all.
            if displayed.isEmpty && searchText.isEmpty && pinnedChats.isEmpty && pinnedGroups.isEmpty && pinnedRooms.isEmpty {
                // Chats: below the Message Requests row, and not tappable (nothing to tap). Public
                // Chats: centred, and tappable for its Add Room.
                if onChats {
                    emptyStateView
                        .padding(.top, 120)
                        .allowsHitTesting(false)
                } else {
                    emptyRoomsView
                }
            }
        }
        // Each page is its own list, faded in (audit 2026-11-27 C5): as one list with different
        // row ids, the page switch's animation moved every chat row out and every room row in
        // as one batch update.
        .id(listPage)
        .transition(.opacity)
    }

    /// List(selection:)'s native edit-mode row-selection UI never gets a chance to see a row's tap
    /// - our own Button label already consumes it - so selection toggles here explicitly.
    private func toggleSelection(_ id: String) {
        if selectedEntryIDs.contains(id) {
            selectedEntryIDs.remove(id)
        } else {
            selectedEntryIDs.insert(id)
        }
    }

    private func chatRow(_ conversation: Conversation) -> some View {
        Button {
            if editMode == .active {
                toggleSelection(Self.entryID(conversation))
            } else {
                selectedContactStartInPaymentMode = false
                selectedContact = conversation.contact
            }
        } label: {
            let myAddress = walletManager.currentWallet?.publicAddress
            ConversationRowContent(
                conversation: conversation,
                name: ConversationRowContent.displayName(for: conversation, myAddress: myAddress),
                fetchState: chatService.chatFetchStates[conversation.contact.address],
                reactionPreview: chatService.latestReactionByContact[conversation.contact.address],
                previewMessage: conversation.lastMessage.map { chatService.messageForPreview($0) },
                myAddress: myAddress,
                dayStamp: rowDayStamp
            )
            .equatable()
        }
        .buttonStyle(ChatRowPressStyle())
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            chatSwipeLeftActions(conversation)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            chatSwipeRightActions(conversation)
        }
        .tag(Self.entryID(conversation))
        .listRowBackground(
            shouldUseSplitLayout && selectedContact?.address == conversation.contact.address
                ? Color.accentColor.opacity(0.14)
                : Color.clear
        )
    }

    private func groupRow(_ group: GroupChat) -> some View {
        Button {
            if editMode == .active {
                toggleSelection(Self.entryID(group))
            } else {
                selectedGroup = group
            }
        } label: {
            GroupChatRow(group: group)
        }
        .buttonStyle(ChatRowPressStyle())
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            groupSwipeLeftActions(group)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            groupSwipeRightActions(group)
        }
        .tag(Self.entryID(group))
        .listRowBackground(
            shouldUseSplitLayout && selectedGroup?.id == group.id
                ? Color.accentColor.opacity(0.14)
                : Color.clear
        )
    }

    // MARK: - Groups in the list

    /// The pinned groups, in pin order (newest pin first). Empty while searching: the results
    /// list them with the rest.
    private var pinnedGroupChats: [GroupChat] {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let byId = Dictionary(groupChatService.groups.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return groupPins.compactMap { byId[$0] }
    }

    /// The unpinned groups. While searching, every group matching the group name, a member's
    /// alias or address, or message content, pinned or not.
    private var displayedGroups: [GroupChat] {
        let groupMessages = groupChatService.groupMessages
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            let pinnedIds = Set(groupPins)
            return groupChatService.groups.filter { !pinnedIds.contains($0.id) }
        }
        return groupChatService.groups.filter { group in
            if group.name.range(of: query, options: .caseInsensitive) != nil {
                return true
            }
            if group.members.contains(where: { member in
                if let alias = contactsManager.getContact(byAddress: member.address)?.alias,
                   alias.range(of: query, options: .caseInsensitive) != nil {
                    return true
                }
                return member.address.range(of: query, options: .caseInsensitive) != nil
            }) {
                return true
            }
            return (groupMessages[group.id] ?? []).contains { message in
                // Skip media envelopes: a photo/voice message's content is a multi-KB base64
                // blob, and substring-scanning those froze the search field on media-heavy
                // histories (nobody is searching for base64 fragments).
                message.content.utf8.count <= 4096 &&
                    message.content.range(of: query, options: .caseInsensitive) != nil
            }
        }
    }

    private var groupPinsKey: String? {
        guard let address = walletManager.currentWallet?.publicAddress.lowercased() else { return nil }
        return "kachat_group_pins_\(address)"
    }

    /// Delete Account: the wallet's pinned circles, groups and rooms.
    static func removeAllData(forWallet wallet: String) {
        let address = wallet.lowercased()
        UserDefaults.standard.removeObject(forKey: "kachat_chat_circle_pins_\(address)")
        UserDefaults.standard.removeObject(forKey: "kachat_group_pins_\(address)")
        UserDefaults.standard.removeObject(forKey: "kachat_room_pins_\(address)")
    }

    /// The first time, the groups pinned in the old circles row (their "g:" ids in
    /// `kachat_chat_circle_pins_`) carry over, in the same order.
    private func loadGroupPins() {
        guard let key = groupPinsKey, let address = walletManager.currentWallet?.publicAddress.lowercased() else {
            groupPins = []
            return
        }
        if let saved = UserDefaults.standard.stringArray(forKey: key) {
            groupPins = saved
            return
        }
        let circlePins = UserDefaults.standard.stringArray(forKey: "kachat_chat_circle_pins_\(address)") ?? []
        groupPins = circlePins.filter { $0.hasPrefix("g:") }.map { String($0.dropFirst(2)) }
        UserDefaults.standard.set(groupPins, forKey: key)
    }

    private func toggleGroupPin(_ groupId: String) {
        if let index = groupPins.firstIndex(of: groupId) {
            groupPins.remove(at: index)
            showToast(AppLocalization.string("Unpinned"))
        } else {
            groupPins.insert(groupId, at: 0)
            showToast(AppLocalization.string("Pinned to the top row"))
        }
        if let key = groupPinsKey { UserDefaults.standard.set(groupPins, forKey: key) }
    }

    /// A pinned group's long-press half sheet: read state, pin, notifications and delete.
    private func groupActionSheet(for group: GroupChat) -> some View {
        let isSilent = groupChatService.silentNotifications(for: group.id)
        let isPinned = groupPins.contains(group.id)
        return VStack(spacing: 12) {
            Text(group.name)
                .font(.headline)
                .lineLimit(1)
                .padding(.top, 20)
                .padding(.bottom, 4)

            ActionSheetTiles {
                if groupChatService.unreadCount(for: group) > 0 {
                    ActionSheetRow(title: "Mark as Read", subtitle: "Clears the unread badge on this group.", systemImage: "envelope.open") {
                        groupActionTarget = nil
                        groupChatService.markGroupAsRead(group.id)
                    }
                } else {
                    ActionSheetRow(title: "Mark as Unread", subtitle: "Puts the unread badge back so you come across it again.", systemImage: "envelope.badge") {
                        groupActionTarget = nil
                        groupChatService.markGroupAsUnread(group.id)
                    }
                }
                ActionSheetRow(
                    title: isPinned ? "Unpin" : "Pin to Top Row",
                    subtitle: isPinned ? "Moves it back into your chats." : "Moves it into the row above your chats.",
                    systemImage: isPinned ? "pin.slash" : "pin"
                ) {
                    groupActionTarget = nil
                    toggleGroupPin(group.id)
                }
                ActionSheetRow(
                    title: isSilent ? "Unsilence" : "Silence",
                    subtitle: isSilent
                        ? "Notifications from this group resume, including mentions."
                        : "No notification from this group, mentions included.",
                    systemImage: isSilent ? "bell" : "bell.slash"
                ) {
                    groupActionTarget = nil
                    groupChatService.setSilentNotifications(!isSilent, for: group.id)
                }
                ActionSheetRow(title: "Delete", subtitle: "Removes this group and its messages from this device.", systemImage: "trash", tint: .red) {
                    groupActionTarget = nil
                    // One turn later: the alert can't present while the sheet is going down.
                    DispatchQueue.main.async { groupDeleteTarget = group }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .presentationDetents([.height(ActionSheetTileMetrics.sheetHeight(tiles: 4))])
        .presentationDragIndicator(.visible)
    }

    /// A group row swiped left: Delete, Silence and Pin. No full swipe, so a long swipe can't start
    /// a delete; Delete still asks first.
    @ViewBuilder
    private func groupSwipeLeftActions(_ group: GroupChat) -> some View {
        let isSilent = groupChatService.silentNotifications(for: group.id)
        let isPinned = groupPins.contains(group.id)
        Button {
            groupDeleteTarget = group
        } label: {
            Label("Delete", systemImage: "trash")
        }
        .tint(.red)
        Button {
            groupChatService.setSilentNotifications(!isSilent, for: group.id)
        } label: {
            Label(LocalizedStringKey(isSilent ? "Unsilence" : "Silence"), systemImage: isSilent ? "bell" : "bell.slash")
        }
        .tint(.orange)
        Button {
            toggleGroupPin(group.id)
        } label: {
            Label(LocalizedStringKey(isPinned ? "Unpin" : "Pin"), systemImage: isPinned ? "pin.slash" : "pin")
        }
        .tint(.accentColor)
    }

    /// A group row swiped right: Mark as Read or Mark as Unread, by its unread state.
    @ViewBuilder
    private func groupSwipeRightActions(_ group: GroupChat) -> some View {
        if groupChatService.unreadCount(for: group) > 0 {
            Button {
                groupChatService.markGroupAsRead(group.id)
            } label: {
                Label("Mark as Read", systemImage: "envelope.open")
            }
            .tint(.accentColor)
        } else {
            Button {
                groupChatService.markGroupAsUnread(group.id)
            } label: {
                Label("Mark as Unread", systemImage: "envelope.badge")
            }
            .tint(.accentColor)
        }
    }

    private func deleteGroups(_ groups: [GroupChat]) {
        guard !groups.isEmpty else { return }
        for group in groups {
            if selectedGroup?.id == group.id { selectedGroup = nil }
            groupChatService.deleteGroup(group.id)
        }
        let deleted = Set(groups.map(\.id))
        groupPins.removeAll { deleted.contains($0) }
        if let key = groupPinsKey { UserDefaults.standard.set(groupPins, forKey: key) }
        selectedEntryIDs.subtract(groups.map { Self.entryID($0) })
        // One key per form (audit 2026-11-24 #33).
        showToast(groups.count == 1
                  ? AppLocalization.string("Group deleted.")
                  : String(format: AppLocalization.string("%lld groups deleted."), groups.count))
    }

    private func handleOpenGroupNotification(_ notification: Notification) {
        // No group id is the undecryptable-push fallback (thread id "group"): this list is as
        // specific as that tap can get.
        guard let groupId = notification.userInfo?["groupId"] as? String, !groupId.isEmpty else {
            groupChatService.pendingGroupListNavigation = false
            return
        }
        navigateToGroup(groupId: groupId)
    }

    private func checkPendingGroupNavigation() {
        guard let groupId = groupChatService.pendingGroupNavigation else { return }
        // Don't consume the pending navigation until the group actually exists locally: a tap that
        // arrives before catch-up has created the group (e.g. "you were added to a group") would
        // otherwise be dropped silently. The .onChange(of: groupChatService.groups) re-runs this
        // the moment the group is inserted, so the tap resolves as soon as it lands.
        guard groupChatService.groups.contains(where: { $0.id == groupId }) else { return }
        groupChatService.pendingGroupNavigation = nil
        navigateToGroup(groupId: groupId)
    }

    private func navigateToGroup(groupId: String) {
        guard let target = groupChatService.groups.first(where: { $0.id == groupId }) else { return }
        if groupChatService.pendingGroupNavigation == groupId {
            groupChatService.pendingGroupNavigation = nil
        }
        editMode = .inactive
        selectedGroup = target
    }

    /// A chat row swiped left: Delete, Silence and Pin; your own chat has only Silence. No full
    /// swipe, so a long swipe can't start a delete; Delete still asks first.
    @ViewBuilder
    private func chatSwipeLeftActions(_ conversation: Conversation) -> some View {
        let contact = conversation.contact
        let isSilent = contact.notificationModeOverride == .off
        let pinId = Self.chatPinId(contact.address)
        let isPinned = circlePins.contains(pinId)
        if !isOwnChat(contact) {
            Button {
                rowDeleteContact = contact
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .tint(.red)
        }
        Button {
            setSilent(!isSilent, for: contact)
        } label: {
            Label(LocalizedStringKey(isSilent ? "Unsilence" : "Silence"), systemImage: isSilent ? "bell" : "bell.slash")
        }
        .tint(.orange)
        // your own chat is never pinned
        if !isOwnChat(contact) {
            Button {
                toggleCirclePin(pinId)
            } label: {
                Label(LocalizedStringKey(isPinned ? "Unpin" : "Pin"), systemImage: isPinned ? "pin.slash" : "pin")
            }
            .tint(.accentColor)
        }
    }

    /// A chat row swiped right: Mark as Read or Mark as Unread, by its unread state.
    @ViewBuilder
    private func chatSwipeRightActions(_ conversation: Conversation) -> some View {
        if conversation.unreadCount > 0 {
            Button {
                Task { await chatService.markConversationAsRead(conversation) }
            } label: {
                Label("Mark as Read", systemImage: "envelope.open")
            }
            .tint(.accentColor)
        } else {
            Button {
                chatService.markConversationAsUnread(conversation)
            } label: {
                Label("Mark as Unread", systemImage: "envelope.badge")
            }
            .tint(.accentColor)
        }
    }

    /// Mark read, mark unread and delete, for every selected chat.
    private var selectionActionBar: some View {
        VStack(spacing: 0) {
            Divider()
            switch listPage {
            case .publicChats: roomSelectionButtons
            case .bots: botSelectionButtons
            case .chats: chatSelectionButtons
            }
        }
        .background(.bar)
    }

    /// Select mode on the Bots page: mark read, mark unread, silence and pin. Never Delete. A bot
    /// nobody has written to has only its pin.
    private var botSelectionButtons: some View {
        let picked = botEntries.filter { selectedEntryIDs.contains(Self.botPinId($0.bot)) }
        let chats = picked.compactMap(\.conversation)
        let written = chats.filter { $0.lastMessage != nil }
        let allSilent = !chats.isEmpty && chats.allSatisfy { $0.contact.notificationModeOverride == .off }
        let allPinned = !picked.isEmpty && picked.allSatisfy { circlePins.contains(Self.botPinId($0.bot)) }
        return HStack(spacing: 12) {
            Button {
                Task { await chatService.markConversationsAsRead(written) }
                editMode = .inactive
            } label: {
                Image(systemName: "envelope.open")
                    .frame(maxWidth: .infinity)
            }
            .accessibilityLabel(Text("Mark as Read"))
            .disabled(written.isEmpty)

            Button {
                chatService.markConversationsAsUnread(written)
                editMode = .inactive
            } label: {
                Image(systemName: "envelope.badge")
                    .frame(maxWidth: .infinity)
            }
            .accessibilityLabel(Text("Mark as Unread"))
            .disabled(written.isEmpty)

            Button {
                // all silenced: bring them back; otherwise silence the ones that aren't
                for chat in chats where (chat.contact.notificationModeOverride == .off) == allSilent {
                    setSilent(!allSilent, for: chat.contact)
                }
                editMode = .inactive
            } label: {
                Image(systemName: allSilent ? "bell" : "bell.slash")
                    .frame(maxWidth: .infinity)
            }
            .accessibilityLabel(Text(LocalizedStringKey(allSilent ? "Unsilence" : "Silence")))
            .disabled(chats.isEmpty)

            Button {
                for entry in picked where circlePins.contains(Self.botPinId(entry.bot)) == allPinned {
                    toggleCirclePin(Self.botPinId(entry.bot))
                }
                editMode = .inactive
            } label: {
                Image(systemName: allPinned ? "pin.slash" : "pin")
                    .frame(maxWidth: .infinity)
            }
            .accessibilityLabel(Text(LocalizedStringKey(allPinned ? "Unpin" : "Pin")))
            .disabled(picked.isEmpty)
        }
        .font(.scaled(size: 18))
        .buttonStyle(.bordered)
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    /// Select mode on the Public Chats page: mark read, mark unread, pin or unpin (to the circles
    /// above the rooms, on this page only), and delete.
    private var roomSelectionButtons: some View {
        let names = selectedRoomNames
        let allPinned = !names.isEmpty && names.allSatisfy { roomPins.contains($0) }
        return HStack(spacing: 12) {
            Button {
                for name in names { publicChats.markChannelRead(name) }
                roomSummaries.recompute()
                editMode = .inactive
            } label: {
                Image(systemName: "envelope.open")
                    .frame(maxWidth: .infinity)
            }
            .accessibilityLabel(Text("Mark as Read"))
            .disabled(names.isEmpty)

            Button {
                for name in names { publicChats.markChannelUnread(name) }
                roomSummaries.recompute()
                editMode = .inactive
            } label: {
                Image(systemName: "envelope.badge")
                    .frame(maxWidth: .infinity)
            }
            .accessibilityLabel(Text("Mark as Unread"))
            .disabled(names.isEmpty)

            Button {
                // all pinned: unpin them; otherwise pin the ones that aren't
                for name in names where roomPins.contains(name) == allPinned { toggleRoomPin(name) }
                editMode = .inactive
            } label: {
                Image(systemName: allPinned ? "pin.slash" : "pin")
                    .frame(maxWidth: .infinity)
            }
            .accessibilityLabel(Text(allPinned ? "Unpin" : "Pin"))
            .disabled(names.isEmpty)

            Button(role: .destructive) {
                showBulkDeleteConfirmation = true
            } label: {
                Image(systemName: "trash")
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity)
            }
            .accessibilityLabel(Text("Delete"))
            .disabled(names.isEmpty)
        }
        .font(.scaled(size: 18))
        .buttonStyle(.bordered)
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    private var chatSelectionButtons: some View {
            HStack(spacing: 12) {
                Button {
                    let chats = selectedChats
                    if !chats.isEmpty { Task { await chatService.markConversationsAsRead(chats) } }
                    groupChatService.markGroupsAsRead(selectedGroups)
                    editMode = .inactive
                } label: {
                    Image(systemName: "envelope.open")
                        .frame(maxWidth: .infinity)
                }
                .disabled(selectionCount == 0)

                Button {
                    let chats = selectedChats
                    if !chats.isEmpty { chatService.markConversationsAsUnread(chats) }
                    groupChatService.markGroupsAsUnread(selectedGroups)
                    editMode = .inactive
                } label: {
                    Image(systemName: "envelope.badge")
                        .frame(maxWidth: .infinity)
                }
                .disabled(selectionCount == 0)

                Button(role: .destructive) {
                    showBulkDeleteConfirmation = true
                } label: {
                    Image(systemName: "trash")
                        .foregroundColor(.red)
                        .frame(maxWidth: .infinity)
                }
                .disabled(selectionCount == 0)
            }
            .font(.scaled(size: 18))
            .buttonStyle(.bordered)
            .padding(.horizontal)
            .padding(.vertical, 10)
    }

    private var balanceToolbarView: some View {
        FundOrBalance(balanceSompi: walletManager.currentWallet?.balanceSompi) { copyableBalance }
    }

    private var copyableBalance: some View {
        let sompi = walletManager.currentWallet?.balanceSompi
        let exact = sompi.map(formatKasExact) ?? "--"
        // Kaspa logo + bold.
        return HStack(spacing: 6) {
            Image("KaspaLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 15, height: 15)
            Text(verbatim: "\(exact) \(KaspaUnit.symbol)")
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .foregroundColor(.secondary)
        }
        .onTapGesture {
            guard sompi != nil else { return }
            UIPasteboard.general.string = exact
            Haptics.success()
            showToast("Balance copied to clipboard.")
        }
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

    /// When the list was last rebuilt, held by reference so noting it redraws nothing.
    private final class RefreshClock { var at = Date.distantPast }

    private func scheduleFilteredConversationsRefresh(debounce: Bool) {
        searchFilterTask?.cancel()
        // Coalesced, but never held longer than a second: a long sync changes the chats more
        // often than every 180 ms and kept the list stale until it paused (audit 2026-11-24 #27).
        if debounce, Date().timeIntervalSince(refreshClock.at) > 1 {
            refreshFilteredConversations()
            return
        }
        if debounce {
            searchFilterTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard !Task.isCancelled else { return }
                refreshFilteredConversations()
            }
        } else {
            refreshFilteredConversations()
        }
    }

    private func openPendingMessageRequests() {
        guard groupChatService.pendingMessageRequestsOpen else { return }
        groupChatService.pendingMessageRequestsOpen = false
        showMessageRequests = true
    }

    private func refreshFilteredConversations() {
        refreshClock.at = Date()
        let next = filteredConversations()
        // An unchanged list isn't written back: each write redraws the whole list a second time.
        if next != filteredConversationsCache { filteredConversationsCache = next }
    }

    private func filteredConversations() -> [Conversation] {
        let settings = settingsViewModel.settings
        // Bot chats are on the Bots page, never in the chat list.
        let sourceConversations = chatService.conversations.filter { !KaChatBot.isBot($0.contact.address) }

        if searchText.isEmpty {
            return sourceConversations
                .filter { conversation in
                    chatService.isConversationVisibleInChatList(conversation, settings: settings)
                }
                .map { (key: $0.lastMessage?.timestamp ?? Date.distantPast, value: $0) }
                .sorted { $0.key > $1.key }
                .map(\.value)
        }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return sourceConversations
                .filter { conversation in
                    chatService.isConversationVisibleInChatList(conversation, settings: settings)
                }
                .map { (key: $0.lastMessage?.timestamp ?? Date.distantPast, value: $0) }
                .sorted { $0.key > $1.key }
                .map(\.value)
        }

        return sourceConversations.filter { conv in
            guard chatService.isConversationVisibleInChatList(conv, settings: settings) else { return false }
            if contactsManager.displayName(for: conv.contact).range(of: query, options: .caseInsensitive) != nil {
                return true
            }
            if conv.contact.address.range(of: query, options: .caseInsensitive) != nil {
                return true
            }
            return conv.messages.contains { message in
                // Same media-envelope guard as the group search above. Cross-device placeholders
                // are hidden from every surface, so a query matching their fixed text must not
                // surface the conversation either.
                !message.isHiddenPlaceholder &&
                    message.content.utf8.count <= 4096 &&
                    message.content.range(of: query, options: .caseInsensitive) != nil
            }
        }
    }

    private func isOwnChat(_ contact: Contact) -> Bool {
        guard let mine = walletManager.currentWallet?.publicAddress.lowercased() else { return false }
        return contact.address.lowercased() == mine
    }

    /// Pulled out of the `.alert(...)` call site as a plain computed property - an inline ternary
    /// nested inside string interpolation there was making the compiler unable to type-check the
    /// `.alert` expression in reasonable time.
    private var bulkDeleteAlertTitle: String {
        if listPage == .publicChats {
            let rooms = selectedRoomNames.count
            return rooms == 1
                ? AppLocalization.string("Delete 1 Public Chat?")
                : String(format: AppLocalization.string("Delete %lld Public Chats?"), rooms)
        }
        let chats = selectedEntryIDs.count
        // One key per form, not an English "s" glued on (audit 2026-11-24 #34).
        return chats == 1
            ? AppLocalization.string("Delete 1 Chat?")
            : String(format: AppLocalization.string("Delete %lld Chats?"), chats)
    }

    private var bulkDeleteAlertMessage: String {
        if listPage == .publicChats {
            return AppLocalization.string("Rooms the indexer keeps can be added again from Add Room. Rooms you made are deleted with their messages on this device.")
        }
        return AppLocalization.string("This permanently deletes every message in each selected chat from this device. This cannot be undone.")
    }

    /// Select mode's Delete on the Public Chats page, already confirmed: every room is left
    /// and its cached messages go.
    private func deleteRooms(_ names: [String]) {
        for name in names {
            publicChats.leaveChannel(name)
            if selectedPublicRoom == name { selectedPublicRoom = nil }
            dropRoomPin(name)
        }
        roomSummaries.recompute()
    }

    /// Long-press half sheet for a pinned 1:1 chat's circle. Read/Unread show contextually (the
    /// relevant one only, matching Mail) and reuse the exact same service calls as the Select-mode
    /// bulk bar; Delete routes through its own confirmation alert, which then reuses
    /// `deleteConversations`. Empty while Select mode is active - the bulk bar owns actions there.
    private func conversationRowSheet(for conversation: Conversation) -> some View {
        let isSilent = conversation.contact.notificationModeOverride == .off
        let pinId = Self.chatPinId(conversation.contact.address)
        let isPinned = circlePins.contains(pinId)
        let isOwn = isOwnChat(conversation.contact)
        return VStack(spacing: 12) {
            Text(contactsManager.displayName(for: conversation.contact))
                .font(.headline)
                .lineLimit(1)
                .padding(.top, 20)
                .padding(.bottom, 4)

            ActionSheetTiles {
                if conversation.unreadCount > 0 {
                    ActionSheetRow(
                        title: "Mark as Read",
                        subtitle: "Clears the unread badge on this chat.",
                        systemImage: "envelope.open"
                    ) {
                        conversationActionTarget = nil
                        Task { await chatService.markConversationAsRead(conversation) }
                    }
                } else {
                    ActionSheetRow(
                        title: "Mark as Unread",
                        subtitle: "Puts the unread badge back so you come across it again.",
                        systemImage: "envelope.badge"
                    ) {
                        conversationActionTarget = nil
                        chatService.markConversationAsUnread(conversation)
                    }
                }

                // Up into the circles row above the list, out of the list itself.
                ActionSheetRow(
                    title: isPinned ? "Unpin" : "Pin to Top Row",
                    subtitle: isPinned
                        ? "Moves it back into your chats list."
                        : "Moves it into the row above your chats.",
                    systemImage: isPinned ? "pin.slash" : "pin"
                ) {
                    conversationActionTarget = nil
                    toggleCirclePin(pinId)
                }

                ActionSheetRow(
                    title: isSilent ? "Unsilence" : "Silence",
                    subtitle: isSilent
                        ? "Notifications from this chat resume."
                        : "No notification from this chat, whatever your app-wide setting says.",
                    systemImage: isSilent ? "bell" : "bell.slash"
                ) {
                    conversationActionTarget = nil
                    setSilent(!isSilent, for: conversation.contact)
                }

                // Save this person's address (or edit their saved entry) without leaving the list.
                if !isOwnChat(conversation.contact) {
                    let saved = addressBook.entry(for: conversation.contact.address) != nil
                    ActionSheetRow(
                        title: saved ? "Contacts" : "Add to Contacts",
                        subtitle: saved
                            ? "Edit or remove this saved address."
                            : "Save this address with a name you'll recognize.",
                        systemImage: saved ? "person.text.rectangle.fill" : "person.text.rectangle"
                    ) {
                        conversationActionTarget = nil
                        // One turn later, like Delete: a sheet cannot present while this one leaves.
                        DispatchQueue.main.async { addressBookTarget = conversation.contact }
                    }
                }

                // Your chat with yourself cannot be deleted - it is always there.
                if !isOwnChat(conversation.contact) {
                    ActionSheetRow(
                        title: "Delete",
                        subtitle: "Removes this chat and its messages from this device.",
                        systemImage: "trash",
                        tint: .red
                    ) {
                        conversationActionTarget = nil
                        // One turn later: the confirmation alert cannot present while the sheet is
                        // still on its way out.
                        DispatchQueue.main.async { rowDeleteContact = conversation.contact }
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .presentationDetents([.height(ActionSheetTileMetrics.sheetHeight(tiles: isOwn ? 3 : 5))])
        .presentationDragIndicator(.visible)
    }

    /// Silencing a 1:1 chat is the existing per-contact notification override set to `.off` -
    /// the one the notification path and the push registration already consult - not a second,
    /// parallel mute flag that only some of them would honour.
    private func setSilent(_ silent: Bool, for contact: Contact) {
        var updated = contact
        updated.notificationModeOverride = silent ? .off : nil
        contactsManager.updateContact(updated)
    }

    /// Shared delete path for both Select-mode bulk deletes and single-row deletes (a row's swipe,
    /// a pinned chat's half sheet) - per-contact cleanup with one resubscribe and toast at the end.
    private func deleteConversations(_ contacts: [Contact]) {
        // Your own chat is never deleted, even when it was part of a Select All, nor a bot's.
        let contacts = contacts.filter { !isOwnChat($0) && !KaChatBot.isBot($0.address) }
        guard !contacts.isEmpty else {
            return
        }
        for contact in contacts {
            chatService.removeConversation(for: contact.address)
            contactsManager.deleteContact(contact)
        }
        // A deleted chat leaves the row too.
        let deletedPins = Set(contacts.map { Self.chatPinId($0.address) })
        if circlePins.contains(where: deletedPins.contains) {
            circlePins.removeAll { deletedPins.contains($0) }
            if let key = circlePinsKey { UserDefaults.standard.set(circlePins, forKey: key) }
        }
        chatService.checkAndResubscribeIfNeeded()
        // One key per form (audit 2026-11-24 #33).
        showToast(contacts.count == 1
                  ? AppLocalization.string("Chat deleted.")
                  : String(format: AppLocalization.string("%lld chats deleted."), contacts.count))
    }

    private func maybeLoadMoreConversations(currentIndex: Int, displayedCount: Int, totalCount: Int) {
        guard searchText.isEmpty else { return }
        guard !isPaginatingConversations else { return }
        guard loadedConversationCount < totalCount else { return }

        let triggerIndex = max(0, displayedCount - conversationPrefetchThreshold)
        guard currentIndex >= triggerIndex else { return }

        isPaginatingConversations = true
        DispatchQueue.main.async {
            loadedConversationCount = min(totalCount, loadedConversationCount + conversationPageSize)
            isPaginatingConversations = false
        }
    }

    /// Request notification permission if not yet requested
    private func requestNotificationPermissionIfNeeded() {
        // Skip if already requested
        guard !settingsViewModel.settings.notificationPermissionRequested else { return }

        // Mark as requested (will save even if user doesn't respond)
        settingsViewModel.settings.notificationPermissionRequested = true
        settingsViewModel.saveSettings()

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            DispatchQueue.main.async {
                if !granted {
                    // User denied - disable notifications in settings
                    settingsViewModel.settings.notificationsEnabled = false
                    settingsViewModel.saveSettings()
                    AppLog.log("[ChatListView] Notification permission denied by user")
                } else {
                    AppLog.log("[ChatListView] Notification permission granted")
                }
                // Push registration has been waiting on this answer, whichever it was.
                PushNotificationManager.shared.permissionPromptFinished()
            }
        }
    }
}

/// `.navigationDestination(item:)` (iOS 17+) rather than `isPresented:` + a synthetic get/set
/// boolean: popping back via the native swipe
/// gesture toggles the synthetic boolean through a quick true→false transition that can race
/// UIKit's own pop animation, which is what produced the black screen flashing in from the right
/// when swiping back out of a chat quickly. Binding directly to the optional `Contact` item is
/// the race-free API SwiftUI provides for this; iOS 16 falls back to the older pattern since
/// `item:` isn't available there.
private struct ChatDetailNavigationDestination: ViewModifier {
    @Binding var selectedContact: Contact?
    let startInPaymentMode: Bool

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.navigationDestination(item: $selectedContact) { contact in
                ChatDetailView(contact: contact, startInPaymentMode: startInPaymentMode)
            }
        } else {
            content.navigationDestination(isPresented: Binding(
                get: { selectedContact != nil },
                set: { isPresented in
                    if !isPresented {
                        selectedContact = nil
                    }
                }
            )) {
                if let contact = selectedContact {
                    ChatDetailView(contact: contact, startInPaymentMode: startInPaymentMode)
                } else {
                    EmptyView()
                }
            }
        }
    }
}

/// A chat row for screens that don't work out its values themselves (Message Requests): it
/// observes what the row shows and hands it to `ConversationRowContent`.
struct ConversationRow: View {
    let conversation: Conversation
    @EnvironmentObject var chatService: ChatService
    @EnvironmentObject var walletManager: WalletManager
    /// Names and pictures, batched (the registry and the Address Book, a quarter second at a time).
    @ObservedObject private var identityTicker = IdentityChangeTicker.shared

    var body: some View {
        let myAddress = walletManager.currentWallet?.publicAddress
        ConversationRowContent(
            conversation: conversation,
            name: ConversationRowContent.displayName(for: conversation, myAddress: myAddress),
            fetchState: chatService.chatFetchStates[conversation.contact.address],
            reactionPreview: chatService.latestReactionByContact[conversation.contact.address],
            previewMessage: conversation.lastMessage.map { chatService.messageForPreview($0) },
            myAddress: myAddress
        )
    }
}

/// One chat in the list, from values only (smoothness audit 2026-11-27 C4): it observes nothing,
/// so a publish from ChatService while a chat is open (entering it, marking it read, a poll
/// arrival) compares the rows instead of redrawing every one.
struct ConversationRowContent: View, Equatable {
    let conversation: Conversation
    let name: String
    let fetchState: ChatService.ChatFetchState?
    let reactionPreview: MessageStore.LatestReactionPreview?
    /// The last message with its newest edit applied (`ChatService.messageForPreview`).
    let previewMessage: ChatMessage?
    let myAddress: String?
    /// A bot's symbol, drawn as its avatar (the Bots page).
    var botImage: String? = nil
    /// The day and language the row's text was made for (release audit C2): without them the
    /// equatable row kept "10:15 PM" past midnight and its preview's language until its data
    /// changed.
    var dayStamp: Int = ConversationRowContent.todayStamp()
    var localeId: String = AppLocalization.locale.identifier

    static func todayStamp() -> Int {
        Int(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970)
    }

    static func == (lhs: ConversationRowContent, rhs: ConversationRowContent) -> Bool {
        guard lhs.dayStamp == rhs.dayStamp,
              lhs.localeId == rhs.localeId,
              lhs.conversation == rhs.conversation,
              lhs.name == rhs.name,
              lhs.fetchState == rhs.fetchState,
              lhs.reactionPreview == rhs.reactionPreview,
              lhs.previewMessage?.id == rhs.previewMessage?.id,
              lhs.previewMessage?.content == rhs.previewMessage?.content,
              lhs.myAddress == rhs.myAddress,
              lhs.botImage == rhs.botImage else { return false }
        // A long voice note's status is all its parts' (`rowDeliveryStatus`), which
        // `Conversation ==` doesn't look at. An unchanged thread shares its storage, so this is
        // a pointer check unless something moved.
        if let last = lhs.conversation.lastMessage, last.isOutgoing, VoicePartTag.sniff(last.content) != nil {
            return lhs.conversation.messages == rhs.conversation.messages
        }
        return true
    }

    private static let previewCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 2048
        return cache
    }()

    private var avatarURLString: String? {
        nil
    }

    /// `ContactsManager.displayName` - the name you gave the chat, else its Address Book name,
    /// else who it is on chain, else the short address. The contact is the live one, not this
    /// conversation's copy of it: a rename in User Info shows at once. Whoever calls this
    /// redraws on contacts and on `IdentityChangeTicker`.
    @MainActor
    static func displayName(for conversation: Conversation, myAddress: String?) -> String {
        let contact = ContactsManager.shared.getContact(byAddress: conversation.contact.address) ?? conversation.contact
        // The chat with yourself is named for what it is; who you are on chain is the chat
        // HEADER's job (the .kachat domain, else the address - ContactsManager.displayName).
        if contact.address.lowercased() == myAddress?.lowercased() {
            return AppLocalization.string("Your Address")
        }
        if let assigned = contact.assignedName { return assigned }
        if let saved = AddressBookManager.shared.entry(for: contact.address)?.customName { return saved }
        // On testnet: the .kachat name; KNS isn't consulted there.
        if KachatNamesService.isEnabled {
            if let label = KachatNamesRegistry.shared.cachedIdentity(for: conversation.contact.address)?.label { return KachatNameLabel.display(label) }
            return Contact.generateDefaultAlias(from: conversation.contact.address)
        }
        return Contact.generateDefaultAlias(from: conversation.contact.address)
    }

    var body: some View {
        let lastMessage = conversation.lastMessage

        HStack(spacing: 12) {
            // Avatar
            if let botImage {
                BotAvatar(systemImage: botImage)
            } else {
                KNSAvatarView(
                    avatarURLString: avatarURLString,
                    fallbackText: name,
                    size: 50,
                    contactAddress: conversation.contact.address
                )
            }

            // Content
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(name)
                                .font(.headline)
                                .lineLimit(1)
                            // Silenced: no banner from this conversation, ever. Worth a mark on
                            // the row - a chat that never pings otherwise looks like a chat
                            // nobody is using.
                            if conversation.contact.notificationModeOverride == .off {
                                SilencedPill()
                            }
                        }
                    }

                    Spacer()

                    if let state = fetchState {
                        switch state {
                        case .loading:
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.secondary)
                        case .failed:
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundColor(.orange)
                        }
                    }

                    if let lastMessage {
                        Text(formatDate(lastMessage.timestamp))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                HStack {
                    if let lastMessage {
                        if lastMessage.isOutgoing || lastMessage.deliveryStatus == .warning {
                            DeliveryStatusLabel(
                                status: .init(rowDeliveryStatus(lastMessage), isOutgoing: lastMessage.isOutgoing),
                                compact: true
                            )
                        }

                        Text(reactionPreviewText ?? formatPreview((previewMessage ?? lastMessage).readableContent))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("No messages yet")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .italic()
                    }

                    Spacer()

                    if conversation.unreadCount > 0 {
                        Text("\(conversation.unreadCount)")
                            .font(.caption2)
                            .fontWeight(.bold)
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor)
                            .clipShape(Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle()) // Make entire row tappable
    }

    private func formatDate(_ date: Date) -> String {
        let calendar = Calendar.current

        if calendar.isDateInToday(date) {
            return SharedFormatting.chatTime.string(from: date)
        } else if calendar.isDateInYesterday(date) {
            return AppLocalization.string("Yesterday")
        } else {
            return SharedFormatting.chatDay.string(from: date)
        }
    }

    /// A reaction more recent than `lastMessage` gets shown instead of the message preview -
    /// reactions never become messages (they're applied as a corner pill), so without this the
    /// chat list would just silently show whatever the last real message was, even if the truly
    /// most recent activity was someone reacting to something older. `nil` when there's no
    /// reaction newer than the last message.
    private var reactionPreviewText: String? {
        guard let preview = reactionPreview else { return nil }
        // Compared on the same clock as the reaction (chain block time, ms): a message's
        // `timestamp` is cut to whole seconds on some paths, and an own reaction is stamped with
        // this phone's clock, so a reply right after a reaction could read as older and the
        // reaction stayed the preview. A message not in a block yet is the newest thing in the
        // chat, and one within a second of the reaction wins (owner, 2026-11-22).
        if let lastMessage = conversation.lastMessage {
            guard lastMessage.blockTime > 0 else { return nil }
            let lastMs = max(Int64(clamping: lastMessage.blockTime),
                             Int64(lastMessage.timestamp.timeIntervalSince1970 * 1000))
            if lastMs + 1000 >= preview.blockTime { return nil }
        }
        let reactedByMe = preview.reactorAddress == myAddress
        let targetIsMine = preview.targetMessageIsOutgoing ?? false
        // Shown as Text(String), which skips the lookup: localized here (audit 2026-11-24 #33).
        switch (reactedByMe, targetIsMine) {
        case (true, true): return AppLocalization.string("You reacted to your message")
        case (true, false): return AppLocalization.string("You reacted to their message")
        case (false, true): return AppLocalization.string("Reacted to your message")
        case (false, false): return AppLocalization.string("Reacted to their message")
        }
    }

    /// The last message's status, or for a long voice note (several messages, MESSAGING.md
    /// "Long voice notes") the whole note's: Failed if any part failed, Sending while any is.
    /// The preview text is already one "voice message" whichever part is newest.
    private func rowDeliveryStatus(_ lastMessage: ChatMessage) -> ChatMessage.DeliveryStatus {
        guard lastMessage.isOutgoing, let tag = VoicePartTag.sniff(lastMessage.content) else {
            return lastMessage.deliveryStatus
        }
        let key = VoicePartGroup.key(sender: lastMessage.senderAddress, tag: tag)
        let parts = conversation.messages.suffix(VoicePartTag.maxParts * 4).filter { message in
            message.isOutgoing
                && VoicePartTag.sniff(message.content).map { VoicePartGroup.key(sender: message.senderAddress, tag: $0) } == key
        }
        let statuses = parts.map(\.deliveryStatus)
        if statuses.contains(.failed) { return .failed }
        if statuses.contains(.pending) { return .pending }
        if statuses.contains(.warning) { return .warning }
        return lastMessage.deliveryStatus
    }

    private func formatPreview(_ content: String) -> String {
        // Cross-device placeholders never surface anywhere (see ChatMessage.isSentPlaceholder).
        // Conversation.lastMessage already skips them; this is a defensive backstop in case a
        // placeholder's content reaches the preview through any other route.
        if ChatMessage.isHiddenPlaceholder(content) { return "" }
        // `content.utf8.count` (not `.count`, which does a full Unicode grapheme-cluster scan)
        // - a chat's last message can be a multi-MB base64 photo/audio payload, and this cache
        // key has to be computed before the cache can even be checked. With `.count` (and the
        // `.hashValue` this used to also include, an equally expensive full-string hash), every
        // row in the chat list paid two full scans of its entire last-message content on every
        // single render - including the render triggered by returning from a chat, which made
        // that transition visibly freeze for chats with large last messages.
        // The language is in the key: the labels below are translated (audit 2026-11-24 #33).
        let key = "\(AppLocalization.locale.identifier)|\(content.utf8.count)|\(content.prefix(24))" as NSString
        if let cached = Self.previewCache.object(forKey: key) {
            return cached as String
        }

        let result: String
        // Unwrap a reply envelope first, so a reply's own text (or its attachment, below) is
        // what's previewed rather than the raw `{"type":"reply",...}` JSON.
        let unwrapped = MessageReplyCodec.unwrappedText(content)

        // A message that is nothing but a link back into KaChat previews as what it OPENS
        // rather than as a raw `kachat://…` URL - matching the rich card the bubble itself
        // renders for it (see `KaChatInternalLinkCardView`).
        if let internalLink = KaChatInternalLink.match(in: unwrapped), internalLink.coversWholeMessage {
            switch internalLink.link {
            case .profile:
                result = AppLocalization.string("Shared a KaChat profile")
            case .paymentRequest(let request):
                result = KaspaUnit.label(String(format: AppLocalization.string("Payment request: %@ KAS"), request.amountText))
            case .kaPost:
                result = AppLocalization.string("Shared a KaPost")
            case .publicChatRoom(let channel):
                result = String(format: AppLocalization.string("Public chat room #%@"), channel)
            case .hubSection(let tab):
                result = String(format: AppLocalization.string("Kaspa Hub: %@"), AppLocalization.string(tab.label))
            }
            Self.previewCache.setObject(result as NSString, forKey: key)
            return result
        }

        // Check if content is a file JSON payload
        let trimmed = unwrapped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}") else {
            result = LinkSafePreview.apply(to: unwrapped)
            Self.previewCache.setObject(result as NSString, forKey: key)
            return result
        }

        if let chessEnvelope = ChessCodec.parseAny(unwrapped) {
            if case .invite(let invite) = chessEnvelope, let minutes = invite.tcMinutes {
                result = "♟️ " + String(format: AppLocalization.string("Chess game - %lld | %lld"), minutes, invite.tcIncSeconds ?? 0)
            } else {
                result = "♟️ " + AppLocalization.string("Chess game")
            }
            Self.previewCache.setObject(result as NSString, forKey: key)
            return result
        }

        guard let data = unwrapped.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["type"] as? String == "file",
              let mimeType = json["mimeType"] as? String else {
            result = LinkSafePreview.apply(to: unwrapped)
            Self.previewCache.setObject(result as NSString, forKey: key)
            return result
        }

        let mime = mimeType.lowercased()
        if mime == "image/gif" {
            result = "GIF"
        } else if mime.hasPrefix("image/") {
            result = AppLocalization.string("Photo")
        } else if mime.hasPrefix("audio/") {
            result = AppLocalization.string("Voice message")
        } else if mime.hasPrefix("video/") {
            result = AppLocalization.string("Video")
        } else {
            result = AppLocalization.string("File")
        }
        Self.previewCache.setObject(result as NSString, forKey: key)
        return result
    }
}

/// The preview a link-bearing message gets in the chat and group lists: never the link itself.
///
/// A raw URL in a list row is noise at best, and for Nextcloud media it was worse - the message
/// IS a public share link, so the row showed the address of someone's photo to anyone glancing
/// at the phone. Any message carrying an http(s) link previews as an attachment instead,
/// whatever else it says. Only web links count: a message that is a `kaspa:` address must keep
/// reading as one, and the detector would otherwise take that for a URL too.
enum LinkSafePreview {
    /// Translated each time it's read (audit 2026-11-24 #33); the cache below keeps a marker
    /// instead, so a language change doesn't leave the old wording behind.
    static var sentALink: String { "📎 " + AppLocalization.string("Sent a link") }
    private static let sentALinkMarker = "\u{0}sent-a-link"

    /// Keyed the same way `formatPreview`'s cache is - the group row has no cache of its own and
    /// renders its preview on every pass, and a detector scan per pass is exactly the kind of
    /// per-row cost the chat list has been shedding.
    private static let cache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 512
        return cache
    }()

    static func apply(to text: String) -> String {
        // The whole text is the key (audit #21: "length + first 24 characters" showed one
        // message's preview for another). A very long one is keyed by a hash of all of it, which
        // costs far less than the link scan it saves.
        let key: NSString = text.utf8.count <= 4_096
            ? "t:\(text)" as NSString
            : "h:\(text.utf8.count)|\(text.hashValue)" as NSString
        if let cached = cache.object(forKey: key) {
            return (cached as String) == sentALinkMarker ? sentALink : cached as String
        }
        let isLink = containsWebLink(text)
        cache.setObject((isLink ? sentALinkMarker : text) as NSString, forKey: key)
        return isLink ? sentALink : text
    }

    private static func containsWebLink(_ text: String) -> Bool {
        guard let detector = SharedDetectors.link else { return false }
        let range = NSRange(text.startIndex..., in: text)
        var found = false
        detector.enumerateMatches(in: text, options: [], range: range) { match, _, stop in
            guard let scheme = match?.url?.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
            found = true
            stop.pointee = true
        }
        return found
    }
}

/// One public room in the Chats list, drawn like a chat row: a "#" avatar, the room name, the
/// newest message and its time, a bell-off mark when notifications are off, and the unread
/// count. Drawn from its summary alone (`PublicChatRoomSummary`), so it redraws only when that
/// changes (audit #29), rather than observing the whole service.
private struct ChatsRoomRow: View, Equatable {
    let room: PublicChatRoomSummary
    /// "You" or the sender's name, worked out by the list (which follows contacts' names).
    let senderName: String?

    private func timeText(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return SharedFormatting.chatTime.string(from: date) }
        if calendar.isDateInYesterday(date) { return AppLocalization.string("Yesterday") }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(Color.accentColor.opacity(0.2))
                .frame(width: 50, height: 50)
                .overlay(
                    Text(verbatim: "#")
                        .font(.scaled(size: 24, weight: .bold, design: .rounded))
                        .foregroundColor(.accentColor)
                )

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: "#\(room.displayName)")
                        .font(.headline)
                        .lineLimit(1)
                    if !room.channel.notifyEnabled {
                        SilencedPill()
                    }
                    Spacer()
                    if let blockTime = room.lastBlockTime {
                        Text(timeText(Date(timeIntervalSince1970: TimeInterval(blockTime) / 1000)))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                HStack {
                    if let preview = room.lastPreview {
                        Text(verbatim: "\(senderName ?? ""): \(preview)")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    } else {
                        Text(AppLocalization.string("No messages yet"))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .italic()
                    }
                    Spacer()
                    if room.unreadCount > 0 {
                        Text(verbatim: "\(room.unreadCount)")
                            .font(.caption2)
                            .fontWeight(.bold)
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor)
                            .clipShape(Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// The pressed look of a chat or group row (Chats, Group Chats).
struct ChatRowPressStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        let overlayColor = colorScheme == .dark
            ? Color.white.opacity(0.22)
            : Color.black.opacity(0.10)

        return configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                Rectangle()
                    .fill(configuration.isPressed ? overlayColor : .clear)
            )
            .opacity(configuration.isPressed ? 0.96 : 1.0)
            .animation(.linear(duration: 0.06), value: configuration.isPressed)
    }
}

#Preview {
    ChatListView()
        .environmentObject(ChatService.shared)
        .environmentObject(ContactsManager.shared)
        .environmentObject(WalletManager.shared)
}

/// The red unread count - on the circles above the chat list.
struct ChatsTabUnreadBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text(count > 99 ? "99+" : "\(count)")
                .font(.caption2.weight(.bold))
                .foregroundColor(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.red))
        }
    }
}

/// One bot on the Bots page, with its chat when there is one.
struct BotEntry: Identifiable {
    let bot: KaChatBot
    let conversation: Conversation?

    var id: String { bot.id }
}

/// A bot's avatar: its symbol on the tinted circle.
private struct BotAvatar: View {
    let systemImage: String
    var size: CGFloat = 50

    var body: some View {
        Circle()
            .fill(Color.accentColor.opacity(0.2))
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: systemImage)
                    .font(.scaled(size: size * 0.4, weight: .semibold))
                    .foregroundColor(.accentColor)
            )
    }
}

/// A bot nobody has written to yet, on the Bots page: its name and what it does.
private struct BotIntroRow: View {
    let bot: KaChatBot
    let isSilenced: Bool

    var body: some View {
        HStack(spacing: 12) {
            BotAvatar(systemImage: bot.systemImage)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(verbatim: bot.name)
                        .font(.headline)
                        .lineLimit(1)
                    if isSilenced { SilencedPill() }
                }
                Text(verbatim: bot.summary)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// The row of circles above the list, under the search bar: the chats, groups and rooms you pinned
/// there (Pin to Top Row). Swipe sideways for all of them. In pin order, with a red count of
/// unread messages. Tap opens; hold opens the half sheet (its row's actions, with Unpin). The bots
/// left it for their own page on 2026-12-02, with a row of their own there (`botCircles`).
private struct ChatCirclesStrip: View {
    @Environment(\.editMode) private var editMode
    let pins: [String]
    /// The chats pinned into the row, by pin id ("c:<address>"). Empty while searching: the
    /// search results list them instead.
    let pinnedChats: [String: Conversation]
    /// The groups pinned into the row. Empty while searching, like the chats.
    let pinnedGroups: [GroupChat]
    let groupUnreadCount: (GroupChat) -> Int
    let onOpenGroup: (GroupChat) -> Void
    /// Hold a pinned group: its half sheet.
    let onLongPressGroup: (GroupChat) -> Void
    /// The public rooms pinned into the row. Empty while searching, like the chats.
    let pinnedRooms: [PublicChatRoomSummary]
    let onOpenRoom: (PublicChatRoomSummary) -> Void
    /// Hold a pinned room: its half sheet.
    let onLongPressRoom: (PublicChatRoomSummary) -> Void
    let chatName: (Conversation) -> String
    let onOpenChat: (Conversation) -> Void
    /// Hold a pinned chat: its chat row's half sheet.
    let onLongPressChat: (Conversation) -> Void

    private var isSelecting: Bool { editMode?.wrappedValue == .active }

    private var chats: [(id: String, conversation: Conversation)] {
        pins.compactMap { id in pinnedChats[id].map { (id: id, conversation: $0) } }
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            // A plain HStack: it measures every circle, so the row is as tall as its tallest.
            HStack(alignment: .top, spacing: 14) {
                ForEach(pinnedGroups) { group in
                    PinnedCircleButton(
                        name: group.name,
                        unreadCount: groupUnreadCount(group),
                        showsPin: true,
                        isSelecting: isSelecting,
                        onTap: { onOpenGroup(group) },
                        onLongPress: { onLongPressGroup(group) }
                    ) {
                        GroupAvatar(group: group, size: 60)
                    }
                }
                ForEach(pinnedRooms) { room in
                    PinnedCircleButton(
                        name: "#\(room.displayName)",
                        unreadCount: room.unreadCount,
                        showsPin: true,
                        isSelecting: isSelecting,
                        onTap: { onOpenRoom(room) },
                        onLongPress: { onLongPressRoom(room) }
                    ) {
                        Circle()
                            .fill(Color.accentColor.opacity(0.2))
                            .overlay(
                                Text(verbatim: "#")
                                    .font(.scaled(size: 28, weight: .bold, design: .rounded))
                                    .foregroundColor(.accentColor)
                            )
                    }
                }
                ForEach(chats, id: \.id) { item in
                    circle(item.conversation)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private func circle(_ conversation: Conversation) -> some View {
        let name = chatName(conversation)
        return PinnedCircleButton(
            name: name,
            unreadCount: conversation.unreadCount,
            showsPin: true,
            isSelecting: isSelecting,
            onTap: { onOpenChat(conversation) },
            onLongPress: { onLongPressChat(conversation) }
        ) {
            KNSAvatarView(
                avatarURLString: nil,
                fallbackText: name,
                size: 60,
                contactAddress: conversation.contact.address
            )
        }
    }
}

/// One circle in the row above the chat list: the avatar, the whole name
/// under it, a red unread count and, when pinned, a pin. Tap opens; hold opens its half sheet.
/// Dimmed and inert while the list is in Select mode.
struct PinnedCircleButton<Avatar: View>: View {
    let name: String
    let unreadCount: Int
    let showsPin: Bool
    let isSelecting: Bool
    let onTap: () -> Void
    let onLongPress: () -> Void
    @ViewBuilder let avatar: () -> Avatar

    var body: some View {
        Button {
            guard !isSelecting else { return }
            onTap()
        } label: {
            VStack(spacing: 6) {
                avatar()
                    .frame(width: 60, height: 60)
                    .clipShape(Circle())
                    .opacity(isSelecting ? 0.55 : 1)
                    .overlay(alignment: .topTrailing) {
                        if !isSelecting && unreadCount > 0 {
                            ChatsTabUnreadBadge(count: unreadCount)
                                .offset(x: 6, y: -4)
                        }
                    }
                    .overlay(alignment: .bottomLeading) {
                        if showsPin && !isSelecting {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.white)
                                .padding(4)
                                .background(Circle().fill(Color.accentColor))
                                .offset(x: -2, y: 2)
                        }
                    }
                // The whole name: a long one carries on underneath (up to three lines) rather than
                // being cut off. Every name reserves the three lines, so the row has one known
                // height: sized from the names, the lazy row inside the list measured too short
                // and the chat list cut the second and third lines off.
                Text(verbatim: name)
                    .font(.caption2)
                    .foregroundColor(.primary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3, reservesSpace: true)
                    .frame(width: 68, alignment: .top)
            }
        }
        .buttonStyle(.plain)
        // A Button label needs simultaneousGesture (see the chat rows).
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.4).onEnded { _ in
                guard !isSelecting else { return }
                Haptics.impact(.medium)
                onLongPress()
            }
        )
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityHint(Text("Hold for options"))
    }
}

// MARK: - Message Requests

/// A group you were added to, in Message Requests.
private struct GroupInviteRow: View {
    let invite: PendingGroupInvite

    var body: some View {
        HStack(spacing: 12) {
            GroupInviteAvatar(size: 50)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: invite.name)
                    .font(.headline)
                    .lineLimit(1)
                Text("Invited by \(ContactsManager.shared.displayName(for: invite.adminAddress))")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct GroupInviteAvatar: View {
    let size: CGFloat

    var body: some View {
        Image(systemName: "person.3.fill")
            .font(.scaled(size: size * 0.36, weight: .semibold))
            .foregroundColor(.accentColor)
            .frame(width: size, height: size)
            .background(Circle().fill(Color.accentColor.opacity(0.2)))
    }
}

/// What you'd be joining, with Accept and Reject. Nothing of the group exists on this device
/// beyond the invite: its messages only come in after Accept.
private struct GroupInviteRequestView: View {
    let invite: PendingGroupInvite

    @EnvironmentObject private var groupChatService: GroupChatService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    GroupInviteAvatar(size: 76)
                    Text(verbatim: invite.name)
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)
                    Text("Invited by \(ContactsManager.shared.displayName(for: invite.adminAddress))")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    Text("You're not in this group unless you accept. Your answer goes out as a small encrypted transaction, so the group and your other devices know.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .listRowBackground(Color.clear)
            }
            Section("Members") {
                ForEach(invite.members, id: \.self) { address in
                    HStack(spacing: 10) {
                        KNSAvatarView(avatarURLString: nil, fallbackText: "", size: 32, contactAddress: address)
                        Text(verbatim: ContactsManager.shared.displayName(for: address))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Group Invite")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 12) {
                Button(role: .destructive) {
                    groupChatService.rejectGroupInvite(invite)
                    dismiss()
                } label: {
                    Text("Reject")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.bordered)
                Button {
                    groupChatService.acceptGroupInvite(invite)
                    dismiss()
                } label: {
                    Text("Accept")
                        .font(.headline)
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }
}

/// The chat list's Message Requests row: everyone who wrote first and hasn't been accepted.
private struct MessageRequestsRow: View {
    let count: Int

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "tray.and.arrow.down.fill")
                .font(.scaled(size: 20, weight: .semibold))
                .foregroundColor(.black)
                .frame(width: 50, height: 50)
                .background(Circle().fill(Color.accentColor))
            VStack(alignment: .leading, spacing: 3) {
                Text("Message Requests")
                    .font(.headline)
                    .foregroundColor(.primary)
                Text(count > 0 ? "People and groups waiting for you" : "No new requests")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if count > 0 {
                Text(verbatim: "\(count)")
                    .font(.caption.weight(.bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.accentColor))
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundColor(Color(.tertiaryLabel))
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

/// Chats someone else started that you haven't accepted (NO_HANDSHAKE_MESSAGING.md). Open one to
/// read everything they sent, then Accept or Reject from inside it. Their messages never notify
/// you beyond the first "New message request". Groups you were added to wait here too: you aren't
/// in one until you accept.
struct MessageRequestsView: View {
    @EnvironmentObject private var chatService: ChatService
    @EnvironmentObject private var groupChatService: GroupChatService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            let requests = chatService.messageRequests
            let invites = groupChatService.pendingGroupInvites
            List {
                if !invites.isEmpty {
                    Section("Group Invites") {
                        ForEach(invites) { invite in
                            NavigationLink {
                                GroupInviteRequestView(invite: invite)
                            } label: {
                                GroupInviteRow(invite: invite)
                            }
                        }
                    }
                }
                Section {
                    ForEach(requests) { conversation in
                        NavigationLink {
                            ChatDetailView(contact: conversation.contact, startInPaymentMode: false)
                        } label: {
                            ConversationRow(conversation: conversation)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .overlay {
                if requests.isEmpty && invites.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "tray")
                            .font(.scaled(size: 40))
                            .foregroundColor(.secondary)
                        Text("No message requests")
                            .font(.headline)
                    }
                }
            }
            .navigationTitle("Message Requests")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

/// The teal "Silenced" tag beside a chat's, group's or room's name in the Chats list (owner,
/// 2026-11-25: a pill, plainer than the old bell-slash icon). Never squeezed: the name truncates
/// first.
struct SilencedPill: View {
    var body: some View {
        Text("Silenced")
            .font(.scaled(size: 11, weight: .semibold))
            .foregroundColor(.accentColor)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.accentColor.opacity(0.16)))
            .fixedSize()
    }
}

extension Notification.Name {
    /// The dock's Chats tapped while it's already showing (`MainTabView`).
    static let chatsTabReselected = Notification.Name("chatsTabReselected")
}
