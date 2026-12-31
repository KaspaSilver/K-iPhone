import Combine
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

    /// One row of the list: chats, groups, public rooms and bots share it, by latest activity
    /// (one list again since 2026-12-02, filtered by the title).
    private enum ChatListEntry: Identifiable {
        case chat(Conversation)
        case group(GroupChat)
        case room(PublicChatRoomSummary)
        case bot(BotEntry)

        var id: String {
            switch self {
            case .chat(let conversation): return ChatListView.entryID(conversation)
            case .group(let group): return ChatListView.entryID(group)
            case .room(let room): return "r:\(room.channelName)"
            case .bot(let entry): return ChatListView.botPinId(entry.bot)
            }
        }
    }

    /// What the + opened, carried by the sheet itself (a flag beside a separate step once showed the
    /// wrong one, 2026-11-26).
    private enum CreateOpen: String, Identifiable {
        case chat, group, publicRoom, bot
        var id: String { rawValue }
    }

    /// What the list shows, picked from the title (owner, 2026-12-02: one screen with everything, and
    /// the title as its filter; Private Chats, Public Chats and Bots were pages before).
    private enum ListFilter: Hashable, CaseIterable {
        case all, chats, groups, publicChats, bots
        var title: String {
            switch self {
            case .all: return "All"
            case .chats: return "Private Chats"
            case .groups: return "Group Chats"
            case .publicChats: return "Public Chats"
            case .bots: return "Bots"
            }
        }
        var icon: String {
            switch self {
            case .all: return "tray.full"
            case .chats: return "bubble.left.and.bubble.right"
            case .groups: return "person.3"
            case .publicChats: return "number"
            case .bots: return "cpu"
            }
        }
        var searchPrompt: LocalizedStringKey {
            switch self {
            case .all, .chats: return "Search chats"
            case .groups: return "Search group chats"
            case .publicChats: return "Search public chats"
            case .bots: return "Search bots"
            }
        }
        var showsChats: Bool { self == .all || self == .chats }
        /// Their own filter since 2026-12-03 (owner); Private Chats had them before.
        var showsGroups: Bool { self == .all || self == .groups }
        /// People who wrote first and group invites wait in it, above the list.
        var showsMessageRequests: Bool { showsChats || showsGroups }
        var showsRooms: Bool { self == .all || self == .publicChats }
        var showsBots: Bool { self == .all || self == .bots }
    }
    @State private var listFilter: ListFilter = .all
    /// Contacts (the icon at the top left): pushed, a sheet in the iPad's split view.
    @State private var showContacts = false
    /// Contacts is on its way out for a chat to open: the chat waits for the slide.
    @State private var contactsClosing = false

    /// The public rooms (Public Chats live in this list since 2026-11-21), as their summaries:
    /// last message, time and unread count, published only when one changes (audit #29). The
    /// service itself isn't observed: it publishes for every room event, chess moves included,
    /// and each of those re-merged and sorted the whole list.
    @ObservedObject private var roomSummaries = PublicChatRoomSummaries.shared
    @ObservedObject private var fetchStates = ChatFetchStates.shared
    /// The bots added to the list (owner, 2026-12-25: none until then).
    @ObservedObject private var addedBots = AddedBots.shared
    /// For actions only (join, mute, mark read): never read for drawing.
    private var publicChats: PublicChatService { PublicChatService.shared }
    @State private var selectedPublicRoom: String?
    /// A room you made, waiting on its delete confirmation (one the indexer keeps leaves at once:
    /// it can be added again from Add Public Chat).
    @State private var roomToLeave: String?

    @State private var searchText = ""
    /// The messages the search finds, under the chats it finds (owner, 2026-12-25).
    @StateObject private var messageSearch = MessageSearch()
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
    /// A group waiting on its delete confirmation.
    @State private var groupDeleteTarget: GroupChat?
    /// Public rooms pinned up into the circles row (room names), newest pin first, saved per
    /// wallet (`kachat_room_pins_<wallet>`).
    @State private var roomPins: [String] = []
    /// The pinned groups and rooms as last shown, drawn until their stores open (a second after
    /// launch), and only for a few seconds.
    @State private var cachedPins = ChatListSnapshotStore.Pins()
    @State private var cachedPinsExpired = false
    /// The pin or row being held, lifted with its menu. Held, not observed: only its overlay follows it.
    @State private var chatHold = ChatHold()
    /// The title's filter menu.
    @State private var titleMenu = PanelMenu()
    @State private var showMessageRequests = false
    @State private var selectedContactStartInPaymentMode = false
    /// The screen picked from the bottom-right +: New Chat, New Group Chat or Add Public Chat.
    @State private var createOpen: CreateOpen?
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
    /// Bumped when the list may redraw under what covers it (`CoveredListFreeze`).
    @State private var coveredRevision = 0
    @State private var searchFilterTask: Task<Void, Never>?
    /// True for the duration of a pull-to-refresh. While set, conversation/contact changes DON'T
    /// rebuild the visible list — reloading the underlying List mid-spin resets the native refresh
    /// control's animation, which is what made the wheel blink/stutter. The coalesced changes are
    /// applied in one pass when the pull finishes (the spinner is dismissing then anyway).
    @State private var isPullRefreshing = false
    @State private var splitColumnVisibility: NavigationSplitViewVisibility = .all
    @State private var showBulkDeleteConfirmation = false
    /// Row-level delete targets from a row's swipe or a circle's menu - separate from the
    /// Select-mode bulk selection state so such a delete never touches (or is blocked by) edit mode.
    /// Confirmed via their own alerts below, which reuse `deleteConversations`.
    @State private var rowDeleteContact: Contact?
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
                .sheet(isPresented: $showContacts) { AddressBookView() }
            } else {
                NavigationStack {
                    chatListPane
                        .modifier(ChatDetailNavigationDestination(
                            selectedContact: $selectedContact,
                            startInPaymentMode: selectedContactStartInPaymentMode
                        ))
                        .modifier(GroupChatDetailNavigationDestination(selectedGroup: $selectedGroup))
                        .modifier(PublicChatChannelDestination(selectedChannel: $selectedPublicRoom))
                        .navigationDestination(isPresented: $showContacts) { AddressBookView(embedded: true) }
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
                             prompt: listFilter.searchPrompt,
                             titleView: AnyView(filterTitle),
                             showsCancel: false)
            chatListContent
                .scrollDismissesKeyboard(.immediately)
                // room to scroll the last row out from under Chat Actions
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if editMode != .active { Color.clear.frame(height: 80) }
                }
        }
            .overlay {
                // never over what a search found
                if editMode != .active, searchText.isEmpty {
                    newButton
                }
            }
            .overlay { ChatHoldOverlay(hold: chatHold) }
            .overlay { PanelMenuOverlay(menu: titleMenu) }
            .navigationTitle("Chats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Contacts (owner, 2026-12-02: its way in, out of Kaspa Hub; Search is by the title)
                ToolbarItem(placement: .navigationBarLeading) {
                    // on the dock on a chat-only account
                    if editMode != .active, !ChatOnly.isOn {
                        Button {
                            Haptics.impact(.light)
                            showContacts = true
                        } label: {
                            Image(systemName: AppTab.addressBook.icon)
                        }
                        .accessibilityLabel(Text("Contacts"))
                    }
                }
                // No gear for Public Chats any more (owner, 2026-11-26): nothing is added by
                // default, so there's nothing to switch off. Rooms come from Add Public Chat (the +).
                ToolbarItem(placement: .principal) {
                    balanceToolbarView
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if editMode == .active {
                        Button(isEverythingSelected ? "Deselect All" : "Select All") {
                            selectedEntryIDs = isEverythingSelected ? [] : selectableIDs
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    // On both pages (owner, 2026-11-25): rooms are marked read or unread, pinned
                    // and deleted in bulk too, and bots.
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
        // the app's panel, never a system alert (audit 2026-12-10-4 L6)
        .panelQuestion(bulkDeleteAlertTitle, note: bulkDeleteAlertMessage,
                       isPresented: $showBulkDeleteConfirmation, choices: bulkDeleteChoices)

        // Single-row deletes confirm in the same panel (same wording as the bulk one, singular) - staged as separate
        // variables for the same type-checker reason as the rest of this chain.
        let withRowDeleteAlert = withAlerts
            .panelQuestion("Delete Chat?",
                           note: rowDeleteNote,
                           isPresented: Binding(get: { rowDeleteContact != nil }, set: { if !$0 { rowDeleteContact = nil } }),
                           choices: rowDeleteChoices)

        let withGroupAlerts = withRowDeleteAlert
            .panelQuestion("Delete Group?",
                           note: "This removes this group and its messages from this device. This cannot be undone, and other members keep their copies.",
                           isPresented: Binding(get: { groupDeleteTarget != nil }, set: { if !$0 { groupDeleteTarget = nil } }),
                           choices: groupDeleteChoices)

        // Opening one closes the other, on a phone and in the iPad's detail pane.
        let withGroupRouting = withGroupAlerts
            .onChange(of: selectedContact?.address) { address in
                if address != nil {
                    selectedGroup = nil
                    selectedPublicRoom = nil
                }
                // Opened from outside (a notification) with the filter hiding it: back to everything.
                if let address, !(KaChatBot.isBot(address) ? listFilter.showsBots : listFilter.showsChats) {
                    listFilter = .all
                }
            }
            .onChange(of: selectedGroup?.id) { id in
                if id != nil {
                    selectedContact = nil
                    selectedPublicRoom = nil
                }
                if id != nil, !listFilter.showsGroups { listFilter = .all }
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
        // Everything in one list, with what's pinned as circles above it (`PinnedGrid`).
        shownList
        .onAppear {
            // Cold start from a profile link.
            if chatService.pendingProfileAddress != nil { openPendingProfile() }
        }
        .onChange(of: walletManager.currentWallet?.publicAddress) { _ in
            loadCirclePins()
            loadGroupPins()
            loadRoomPins()
            closeSearch()
            // An account switch keeps this view alive, so a chat open in the old account would
            // otherwise reopen in the new one. Every account starts on its own list.
            selectedContact = nil
            selectedGroup = nil
            selectedContactStartInPaymentMode = false
            linkedProfileContact = nil
            selectedEntryIDs = []
            showContacts = false
        }
        .onAppear {
            // back from a chat, with the search still up: what was sent or deleted there shows
            if !searchText.isEmpty { searchMessages(searchText, filter: listFilter) }
            loadCirclePins()
            if !cachedPinsExpired { loadCachedPins() }
            takeInsideRoute()
        }
        // a pinned group or room that's gone doesn't linger
        .task(id: walletManager.currentWallet?.publicAddress) {
            guard !cachedPinsExpired else { return }
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            if !Task.isCancelled { cachedPinsExpired = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openInsideTab)) { _ in takeInsideRoute() }
        // Public rooms: only the ones the person added (none at the start since 2026-11-26), and a
        // room handed over by a tapped notification or a room link opens here.
        .onAppear {
            publicChats.ensureDefaultChannelsJoined()
            // back on the list (from a room, another tab): its rooms checked against the
            // indexer, so a deleted message leaves a preview too
            if listFilter.showsRooms { publicChats.checkListedRoomsAgainstIndexer() }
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
        // back to the list; on the list, the filter goes back to All.
        .onReceive(NotificationCenter.default.publisher(for: .chatsTabReselected)) { _ in
            // never from under a send that's running (audit 2026-12-08-6 M10)
            guard TabSheets.canClose else { return }
            if showContacts, selectedContact == nil {
                showContacts = false
                return
            }
            if selectedContact != nil || selectedGroup != nil || selectedPublicRoom != nil {
                selectedContact = nil
                selectedGroup = nil
                selectedPublicRoom = nil
                return
            }
            editMode = .inactive
            selectedEntryIDs = []
            guard listFilter != .all else { return }
            withAnimation(.easeInOut(duration: 0.25)) { listFilter = .all }
        }
        // Any change of filter (a room handoff included) ends Select.
        .onChange(of: listFilter) { filter in
            searchMessages(searchText, filter: filter)
            if editMode == .active { editMode = .inactive }
            if !selectedEntryIDs.isEmpty { selectedEntryIDs = [] }
            if filter.showsRooms { publicChats.checkListedRoomsAgainstIndexer() }
        }
        .onChange(of: roomSummaries.pendingRoom) { newValue in
            guard let channel = newValue, publicChats.pendingPublicChatNavigation == channel else { return }
            publicChats.pendingPublicChatNavigation = nil
            openRoomFromHandoff(channel)
        }
        .panelQuestion(leaveRoomTitle, note: roomToLeave == nil ? "" : leaveRoomNote,
                       isPresented: Binding(get: { roomToLeave != nil }, set: { if !$0 { roomToLeave = nil } }),
                       choices: leaveRoomChoices)
        .safeAreaInset(edge: .bottom) {
            if editMode == .active {
                selectionActionBar
            }
        }
        .sheet(item: $createOpen) { open in
            createSheet(open)
                .environmentObject(walletManager)
        }
        // the public chats tip's Find Public Chats (`AddPublicChatRoute`, owner 2026-12-10)
        .modifier(AddPublicChatRouteTaker { createOpen = .publicRoom })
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
            // Chats is always on the dock, never a Kaspa Hub section
            let showing = tab == .chats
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
            NotificationPermissionPrompt.askIfNeeded(settingsViewModel)
            // Back from a chat: its fully loaded history can go now, once the pop has finished
            // (audit 2026-11-27 C4: the trim's publish and the list rebuild ran during the slide).
            // The paging is kept, so rows past the first page don't vanish mid-slide. The first
            // appearance builds the list at once.
            if !hasAppearedOnce || refreshClock.isBehind {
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
            searchMessages(newValue, filter: listFilter)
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
        // a route elsewhere: Chats' own sheets don't stay over what it opens (audit 2026-12-08-4 M7); never one that can't be
        // swiped away, nor Message Requests when that's what the route opens
        .onReceive(NotificationCenter.default.publisher(for: .routeClosesTabSheets)) { _ in
            guard TabSheets.canClose else { return }
            if !GroupChatService.shared.pendingMessageRequestsOpen { showMessageRequests = false }
            createOpen = nil
            addressBookTarget = nil
            // User Info from a profile link, unless a profile is what this route opens (audit 2026-12-08-5 L13)
            if chatService.pendingProfileAddress == nil { linkedProfileContact = nil }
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
                    // another person's link opened with this up: a screen of its own, never the last one's counts, aliases or
                    // the name being typed (audit 2026-12-29)
                    .id(contact.address)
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
            closeContactsForPendingChat()
            return
        }
        navigateToChat(address: contactAddress, startInPaymentMode: startInPaymentMode)
    }

    /// Whether a chat asked for now can be pushed (audit 2026-12-01-3 C1), checked on every path
    /// into `checkPendingNavigation`: the list on screen, a chat already open (it swaps in
    /// place), the iPad's split view, or a group or room pushed over the list while the Chats
    /// tab is showing. Anything else waits for the list (or the tab) to appear.
    private var pendingChatCanOpen: Bool {
        if showContacts || contactsClosing { return false }
        if shouldUseSplitLayout || selectedContact != nil { return true }
        // the list on screen, once the tab switch that brought it up has settled (owner, 2026-12-09: a bell row tapped on
        // Profile pushed the chat on the list's first turn, mid switch, and the phone showed a blank chat screen); the
        // settle runs this again
        if listOnScreen { return chatsTabSettled }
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
        if linkedProfileContact != nil || showMessageRequests {
            // a sheet up or closing (Message Requests, which the route may have just closed): after it, or the profile is
            // refused mid-dismissal (audit 2026-12-08-5 L13)
            linkedProfileContact = nil
            showMessageRequests = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { linkedProfileContact = contact }
        } else {
            linkedProfileContact = contact
        }
    }

    /// A chat asked for with Contacts up (its Message, or a notification): Contacts goes, then the
    /// chat opens.
    private func closeContactsForPendingChat() {
        guard showContacts, chatService.pendingChatNavigation != nil else { return }
        closingContacts { checkPendingNavigation() }
    }

    private func checkPendingNavigation() {
        guard let contactAddress = chatService.pendingChatNavigation else { return }
        closeContactsForPendingChat()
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
        // a group or room open under a send that's running is never popped for this: it opens once the send is over
        // (audit 2026-12-08-6 M10)
        if selectedGroup != nil || selectedPublicRoom != nil || (shouldUseSplitLayout && selectedContact != nil), !TabSheets.canClose {
            TabSheets.whenFree("chatsRoute") { navigateToChat(address: address, startInPaymentMode: startInPaymentMode) }
            return
        }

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

    /// Chat Actions, a pill at the bottom center (owner, 2026-12-17; a + in the corner before): New Chat, New Group Chat,
    /// Add Public Chat and Add Bot rise out of it (`FloatingActionMenu`). With only the groups, the public chats or the bots
    /// showing it's that one alone, and says so.
    private var newButton: some View {
        FloatingActionMenu(
            label: newButtonTitle,
            width: 300,
            pillTitle: newButtonTitle,
            items: [
                .init(title: "New Chat", hint: "Message someone by their address or name.", icon: "bubble.left") {
                    createOpen = .chat
                },
                .init(title: "New Group Chat", hint: "Start a group with the people you choose.", icon: "person.3") {
                    createOpen = .group
                },
                .init(title: "Add Public Chat", hint: "Join a public chat, or create your own.", icon: "number") {
                    createOpen = .publicRoom
                },
                .init(title: "Add Bot", hint: "Price alerts, wallet tracking and answers about Kaspa.", icon: "cpu") {
                    createOpen = .bot
                },
            ],
            interceptTap: {
                switch listFilter {
                case .groups: createOpen = .group
                case .publicChats: createOpen = .publicRoom
                case .bots: createOpen = .bot
                case .all, .chats: return false
                }
                return true
            }
        )
    }

    private var newButtonTitle: String {
        switch listFilter {
        case .groups: return "New Group Chat"
        case .publicChats: return "Add Public Chat"
        case .bots: return "Add Bot"
        case .all, .chats: return "Chat Actions"
        }
    }

    /// The screen picked from the +, full height.
    private func createSheet(_ open: CreateOpen) -> some View {
        Group {
            switch open {
            case .chat:
                AddContactView(
                    startInGroupMode: false,
                    onAdd: { contact in
                        _ = chatService.getOrCreateConversation(for: contact)
                        selectedContactStartInPaymentMode = false
                        selectedContact = contact
                        createOpen = nil
                    },
                    onCancel: { createOpen = nil }
                )
            case .group:
                AddContactView(
                    startInGroupMode: true,
                    onCreateGroup: { group in
                        createOpen = nil
                        selectedGroup = group
                    },
                    onCancel: { createOpen = nil }
                )
            case .publicRoom:
                // Add Public Chat (owner, 2026-11-26): every room the indexer keeps with Join, Other
                // Languages, and Create
                PublicRoomBrowserView(
                    onOpenRoom: { name in
                        createOpen = nil
                        openRoom(name)
                    },
                    onClose: { createOpen = nil }
                )
            case .bot:
                AddBotView(
                    onOpen: { bot in
                        createOpen = nil
                        openBot(bot)
                    },
                    onClose: { createOpen = nil }
                )
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Public rooms

    private func openRoom(_ name: String) {
        closingContacts {
            selectedContact = nil
            selectedGroup = nil
            selectedPublicRoom = name
        }
    }

    /// A room handed over from outside: a tapped notification, a shared room link, an @mention in
    /// Profile's bell. The name is checked again (a link's is anyone's). A room not in the list is
    /// asked about first (owner, 2026-11-26: no room is added unasked); a link has already asked
    /// and joined by the time it lands here.
    private func openRoomFromHandoff(_ rawName: String) {
        guard let normalized = KaChatInternalLink.normalizeAndValidateChannel(rawName) else { return }
        if !listFilter.showsRooms { listFilter = .all }
        guard publicChats.channels.contains(where: { $0.channelName == normalized }) else {
            KaChatLinkRouter.askToJoinRoom(normalized)
            return
        }
        openRoom(normalized)
    }

    /// The rooms in the list (a default room switched off by an older build is left
    /// out), filtered by the search. Pinned rooms are circles instead, except while searching.
    private func displayedRooms(_ pins: Pins) -> [PublicChatRoomSummary] {
        let rooms = roomSummaries.rooms
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            let pinned = Set(pins.rooms.map(\.channelName))
            return pinned.isEmpty ? rooms : rooms.filter { !pinned.contains($0.channelName) }
        }
        return rooms.filter { $0.channelName.range(of: query, options: .caseInsensitive) != nil }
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
            guard canAddPin() else { return }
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

    /// Who wrote a room's newest message, as its row says it.
    private func roomSenderName(_ room: PublicChatRoomSummary) -> String? {
        guard let sender = room.lastSender else { return nil }
        if sender == walletManager.currentWallet?.publicAddress { return AppLocalization.string("You") }
        return contactsManager.displayName(for: sender)
    }

    private func roomRow(_ room: PublicChatRoomSummary) -> some View {
        let channel = room.channel
        return Button {
            guard !chatHold.isHolding else { return }
            if editMode == .active {
                toggleSelection(Self.roomEntryID(channel.channelName))
                return
            }
            Haptics.impact(.light)
            openRoom(channel.channelName)
        } label: {
            ChatsRoomRow(room: room, senderName: roomSenderName(room))
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(rowHold(Self.roomEntryID(channel.channelName), menu: { roomMenu(room) },
                                    art: { AnyView(ChatsRoomRow(room: room, senderName: roomSenderName(room))) }))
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

    /// A room the indexer keeps leaves at once (Add Public Chat brings it back, history and all). A room
    /// you made asks first: its messages on this device go.
    private func deleteRoom(_ name: String) {
        if PublicChatService.isIndexerTracked(name) {
            publicChats.removeFromList(name)
            dropRoomPin(name)
            roomSummaries.recompute()
            if selectedPublicRoom == name { selectedPublicRoom = nil }
            showToast(String(format: AppLocalization.string("#%@ removed. Add it again anytime from Add Public Chat."),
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

    /// Deleting a room you made, asked in the app's panel (owner, 2026-12-05; a half sheet before).
    /// Keep is last.
    private var leaveRoomTitle: String {
        guard let name = roomToLeave else { return "" }
        return String(format: AppLocalization.string("Delete #%@?"), locale: AppLocalization.locale, name)
    }

    private var leaveRoomNote: String {
        "Every message cached for this room on this device is deleted. This cannot be undone - rejoining later starts with no history."
    }

    private var leaveRoomChoices: [FloatingActionMenu.Item] {
        guard let name = roomToLeave else { return [] }
        return [
            .init(title: "Delete", hint: "Removes this room and its messages from this device.", icon: "trash",
                  isDestructive: true, showsHint: true) {
                publicChats.leaveChannel(name)
                dropRoomPin(name)
                roomSummaries.recompute()
                if selectedPublicRoom == name { selectedPublicRoom = nil }
            },
            .init(title: "Keep", hint: "Leave the room as it is.", icon: "xmark", startsGroup: true, showsHint: true),
        ]
    }

    /// The Group Chats filter with no groups, as Public Chats' empty page.
    private var emptyGroupsView: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.3")
                .font(.system(size: 44))
                .foregroundColor(.accentColor)
            Text("No group chats yet")
                .font(.headline)
            Text("Start a group with the people you choose.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Button {
                createOpen = .group
            } label: {
                Label("New Group Chat", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(32)
    }

    /// The Public Chats page with no rooms (how it starts since 2026-11-26), laid out as
    /// Contacts' empty page: what goes here, and Add Public Chat.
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
                createOpen = .publicRoom
            } label: {
                Label("Add Public Chat", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(32)
    }

    /// The Bots filter with none added, as Public Chats' empty page.
    private var emptyBotsView: some View {
        VStack(spacing: 14) {
            Image(systemName: "cpu")
                .font(.system(size: 44))
                .foregroundColor(.accentColor)
            Text("No bots yet")
                .font(.headline)
            Text(KaChatBot.available.isEmpty
                 ? "Bots run on mainnet only."
                 : "Add one to get price alerts, follow a wallet or mining address, or ask about Kaspa.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Button {
                createOpen = .bot
            } label: {
                Label("Add Bot", systemImage: "plus")
                    .foregroundColor(.black)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(32)
    }

    /// The title, which picks what the list shows (owner, 2026-12-02), and Invite.
    private var filterTitle: some View {
        HStack(spacing: 8) {
            TitlePicker(title: "Chats", options: ListFilter.allCases, selection: $listFilter,
                        name: { $0.title }, icon: { $0.icon }, menu: titleMenu)
                // what's shown keeps its whole name; Invite takes what's left
                .layoutPriority(1)
            if editMode != .active {
                Spacer(minLength: 0)
                InviteChatsButton()
            }
        }
    }

    /// Runs `open` once Contacts is off the stack: a chat pushed while it was still sliding away
    /// came up blank.
    private func closingContacts(then open: @escaping () -> Void) {
        // what's open (a chat, Contacts) is never popped from under a send that's running: this waits for it (audit
        // 2026-12-08-6 M10)
        if showContacts || selectedContact != nil || selectedGroup != nil || selectedPublicRoom != nil, !TabSheets.canClose {
            TabSheets.whenFree("chatsRoute") { closingContacts(then: open) }
            return
        }
        guard showContacts else { open(); return }
        showContacts = false
        contactsClosing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            contactsClosing = false
            open()
        }
    }

    /// Contacts from a link (`InsideTabRoute`), once the tab is on screen.
    private func takeInsideRoute() {
        guard InsideTabRoute.pending?.home == .chats else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard InsideTabRoute.pending?.home == .chats else { return }
            InsideTabRoute.pending = nil
            selectedContact = nil
            selectedGroup = nil
            selectedPublicRoom = nil
            showContacts = true
        }
    }

    private func closeSearch() {
        searchText = ""
        messageSearch.close()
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

    private var isEverythingSelected: Bool {
        let all = selectableIDs
        return !all.isEmpty && selectedEntryIDs.isSuperset(of: all)
    }

    /// The list's rows and the pinned circles above it.
    private var selectableIDs: Set<String> {
        Set(allEntries.map(\.id)).union(pinnedCircles(visiblePins).map(\.entryId))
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

    private var selectedBots: [BotEntry] {
        botEntries.filter { selectedEntryIDs.contains(Self.botPinId($0.bot)) }
    }

    /// The rooms picked in Select mode, by name.
    private var selectedRoomNames: [String] {
        selectedEntryIDs.compactMap { $0.hasPrefix("r:") ? String($0.dropFirst(2)) : nil }.sorted()
    }

    /// Everything the filter and the search let through, latest activity first. Pinned ones are in
    /// the circles row, not the list, except while searching.
    private var allEntries: [ChatListEntry] { entries(pins: visiblePins) }

    private func entries(pins: Pins) -> [ChatListEntry] {
        let showsChats = listFilter.showsChats
        let chats = showsChats ? filteredConversationsCache : []
        let pinnedChats = showsChats ? pins.chats : [:]
        let groups = listFilter.showsGroups ? displayedGroups(pins) : []
        let groupDates = groups.map { groupChatService.newestMessage(in: $0.id)?.timestamp ?? $0.createdAt }
        let rooms = listFilter.showsRooms ? displayedRooms(pins) : []
        let bots = listFilter.showsBots ? listedBots(pins) : []
        let botDates = bots.map { $0.conversation?.lastMessage?.timestamp ?? addedBots.date($0.bot.address) }
        // Worked out again only when what it's built from changed (audit 2026-11-27 C4): every
        // ChatService publish while a chat is open re-ran this merge and sort under it. An
        // unchanged chat list is the same array, so comparing it is a pointer check.
        let key = EntriesKey(filter: listFilter, search: searchText, chats: chats,
                             pinnedChatIds: Set(pinnedChats.keys), groups: groups, groupDates: groupDates,
                             roomNames: rooms.map(\.channelName), roomDates: rooms.map(\.activity),
                             botIds: bots.map(\.id), botDates: botDates)
        // Only the order is memoized, as places in today's arrays (release audit C3): an equal
        // key has the same chats and groups in the same places, but `Conversation ==` reads the
        // tail only, so a held copy could show a long voice note's stale status.
        if entriesMemo.key != key {
            var dated: [(at: Date, slot: EntrySlot)] = chats.enumerated()
                .filter { pinnedChats.isEmpty || pinnedChats[Self.chatPinId($0.element.contact.address)] == nil }
                .map { ($0.element.lastMessage?.timestamp ?? Date.distantPast, EntrySlot.chat($0.offset)) }
            dated += groupDates.enumerated().map { ($0.element, EntrySlot.group($0.offset)) }
            dated += key.roomDates.enumerated().map { ($0.element, EntrySlot.room($0.offset)) }
            dated += botDates.enumerated().map { ($0.element, EntrySlot.bot($0.offset)) }
            // ties (rooms nobody has written in, bots never written to) keep their order: `sorted`
            // isn't stable, and they'd swap places from one redraw to the next
            entriesMemo.order = dated.enumerated()
                .sorted { $0.element.at != $1.element.at ? $0.element.at > $1.element.at : $0.offset < $1.offset }
                .map(\.element.slot)
            entriesMemo.key = key
        }
        var ordered: [ChatListEntry] = entriesMemo.order.compactMap { slot in
            switch slot {
            case .chat(let index): return index < chats.count ? .chat(chats[index]) : nil
            case .group(let index): return index < groups.count ? .group(groups[index]) : nil
            case .room(let index): return index < rooms.count ? .room(rooms[index]) : nil
            case .bot(let index): return index < bots.count ? .bot(bots[index]) : nil
            }
        }
        // Your own chat is always first (owner, 2026-12-04), whatever came in since; not in search results
        if searchText.isEmpty, let own = ordered.firstIndex(where: { if case .chat(let c) = $0 { return isOwnChat(c.contact) } else { return false } }), own > 0 {
            ordered.insert(ordered.remove(at: own), at: 0)
        }
        return ordered
    }

    /// What the list's entries are built from (`allEntries`).
    private struct EntriesKey: Equatable {
        let filter: ListFilter
        let search: String
        let chats: [Conversation]
        let pinnedChatIds: Set<String>
        let groups: [GroupChat]
        let groupDates: [Date]
        let roomNames: [String]
        let roomDates: [Date]
        let botIds: [String]
        let botDates: [Date]
    }
    /// Where an entry sits in its own array.
    private enum EntrySlot { case chat(Int), group(Int), room(Int), bot(Int) }
    /// The last order, held by reference so filling it redraws nothing.
    private final class EntriesMemo {
        var key: EntriesKey?
        var order: [EntrySlot] = []
    }

    // MARK: - Bots

    /// The bots added (owner, 2026-12-25; all of them, always, before), each with its chat when there is one. A bot is its
    /// own row, never one of the chats.
    private var botEntries: [BotEntry] {
        let chats = Dictionary(
            chatService.conversations
                .filter { KaChatBot.isBot($0.contact.address) && !contactsManager.isAddressDeleted($0.contact.address) }
                .map { ($0.contact.address.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return KaChatBot.available.filter { addedBots.contains($0.address) }.map { BotEntry(bot: $0, conversation: chats[$0.address.lowercased()]) }
    }

    /// The bots matching the search, latest activity first; ones never written to by when they were added.
    private var displayedBots: [BotEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching: [BotEntry] = botEntries.filter { entry in
            query.isEmpty || entry.bot.name.range(of: query, options: .caseInsensitive) != nil
        }
        let dated: [(at: Date, offset: Int)] = matching.enumerated().map { item in
            (at: item.element.conversation?.lastMessage?.timestamp ?? addedBots.date(item.element.bot.address), offset: item.offset)
        }
        let order = dated.sorted { a, b in
            a.at == b.at ? a.offset < b.offset : a.at > b.at
        }
        return order.map { matching[$0.offset] }
    }

    /// A bot's Delete: asked first when it has messages, which go for good. One that never said anything just leaves.
    private func deleteBot(_ entry: BotEntry) {
        let contact = contactsManager.getOrCreateContact(address: entry.bot.address)
        if entry.conversation?.lastMessage == nil {
            deleteConversations([contact])
        } else {
            rowDeleteContact = contact
        }
    }

    /// Opens the bot's chat, starting it the first time.
    private func openBot(_ bot: KaChatBot) {
        guard let contact = bot.startChat() else { return }
        selectedContactStartInPaymentMode = false
        selectedContact = contact
    }

    /// A bot's id in the circle pins.
    fileprivate static func botPinId(_ bot: KaChatBot) -> String { "b:\(bot.address.lowercased())" }

    /// The bots in the list itself: the ones not pinned up, or every match while searching.
    private func listedBots(_ pins: Pins) -> [BotEntry] {
        displayedBots.filter { pins.bots[Self.botPinId($0.bot)] == nil }
    }

    @ViewBuilder
    private func botRowContent(_ entry: BotEntry) -> some View {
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

    private func botRow(_ entry: BotEntry) -> some View {
        Button {
            guard !chatHold.isHolding else { return }
            if editMode == .active {
                toggleSelection(Self.botPinId(entry.bot))
            } else {
                openBot(entry.bot)
            }
        } label: {
            botRowContent(entry)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(rowHold(Self.botPinId(entry.bot), menu: { botMenu(entry) },
                                    art: { AnyView(botRowContent(entry)) }))
        }
        .buttonStyle(ChatRowPressStyle())
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                deleteBot(entry)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .tint(.red)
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

    private func loadCachedPins() {
        cachedPins = walletManager.currentWallet.map { ChatListSnapshotStore.loadPins(walletAddress: $0.publicAddress) } ?? .init()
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
            guard canAddPin() else { return }
            circlePins.insert(id, at: 0)
            showToast(AppLocalization.string("Pinned to the top row"))
        }
        if let key = circlePinsKey { UserDefaults.standard.set(circlePins, forKey: key) }
    }

    /// A chat's id in the row's pins.
    private static func chatPinId(_ address: String) -> String { "c:\(address.lowercased())" }

    /// At most this many pins, 4 across and 2 down (owner, 2026-12-02; a row that scrolled before).
    private static let maxPins = 8

    /// What's pinned, in order: groups, public chats, then chats and bots in pin order. Only the
    /// first `maxPins`: one saved past that (by an older build) stays in the list. A pin whose chat,
    /// group or room is gone finds nothing and takes no place.
    private struct Pins {
        var groups: [GroupChat] = []
        var rooms: [PublicChatRoomSummary] = []
        var chats: [String: Conversation] = [:]
        var bots: [String: BotEntry] = [:]
        /// The chats' and bots' pin ids, in order.
        var threadIds: [String] = []
        /// Groups and rooms drawn from the last launch, by id, with the unread count they had.
        var cached: [String: Int] = [:]
        var count: Int { groups.count + rooms.count + threadIds.count }
    }

    private func resolvedPins() -> Pins {
        var pins = Pins()
        if !groupPins.isEmpty {
            let byId = Dictionary(groupChatService.groups.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            pins.groups = Array(groupPins.compactMap { byId[$0] }.prefix(Self.maxPins))
            if byId.isEmpty, !cachedPinsExpired {
                let last = Dictionary(cachedPins.groups.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                for pin in groupPins.compactMap({ last[$0] }).prefix(Self.maxPins) {
                    pins.groups.append(GroupChat(id: pin.id, name: pin.name, adminAddress: "", adminXOnlyPubKeyHex: "",
                                                 members: [], currentEpoch: 0, createdAt: .distantPast, isAdmin: false))
                    pins.cached[pin.id] = pin.unread
                }
            }
        }
        if !roomPins.isEmpty, pins.count < Self.maxPins {
            let byName = Dictionary(roomSummaries.rooms.map { ($0.channelName, $0) }, uniquingKeysWith: { a, _ in a })
            let room = Self.maxPins - pins.count
            pins.rooms = Array(roomPins.compactMap { byName[$0] }.prefix(room))
            if byName.isEmpty, !cachedPinsExpired {
                let last = Dictionary(cachedPins.rooms.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                for pin in roomPins.compactMap({ last[$0] }).prefix(room) {
                    pins.rooms.append(PublicChatRoomSummary(
                        channel: PublicChatChannel(channelName: pin.id, alwaysListen: false, notifyEnabled: false,
                                                   retentionMillis: 0, joinedAt: nil),
                        lastMessageId: nil, lastSender: nil, lastPreview: nil, lastBlockTime: nil, unreadCount: pin.unread
                    ))
                    pins.cached[pin.id] = pin.unread
                }
            }
        }
        guard !circlePins.isEmpty, pins.count < Self.maxPins else { return pins }
        let chatIds = Set(circlePins.filter { $0.hasPrefix("c:") })
        var chats: [String: Conversation] = [:]
        if !chatIds.isEmpty {
            for conversation in chatService.conversations where !contactsManager.isAddressDeleted(conversation.contact.address) {
                let id = Self.chatPinId(conversation.contact.address)
                if chatIds.contains(id) { chats[id] = conversation }
            }
        }
        let bots = circlePins.contains { $0.hasPrefix("b:") }
            ? Dictionary(botEntries.map { (Self.botPinId($0.bot), $0) }, uniquingKeysWith: { a, _ in a })
            : [:]
        for id in circlePins where pins.count < Self.maxPins {
            if let chat = chats[id] {
                pins.chats[id] = chat
                pins.threadIds.append(id)
            } else if let bot = bots[id] {
                pins.bots[id] = bot
                pins.threadIds.append(id)
            }
        }
        return pins
    }

    /// The pins up above the list: none while searching, when the results list them with the rest.
    private var visiblePins: Pins {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? resolvedPins() : Pins()
    }

    /// What to keep of the pinned groups and rooms for the next launch; nil until both are live.
    private func pinsToCache(_ pins: Pins) -> ChatListSnapshotStore.Pins? {
        guard searchText.isEmpty, pins.cached.isEmpty else { return nil }
        guard cachedPinsExpired
                || ((groupPins.isEmpty || !groupChatService.groups.isEmpty) && (roomPins.isEmpty || !roomSummaries.rooms.isEmpty))
        else { return nil }
        return ChatListSnapshotStore.Pins(
            groups: pins.groups.map { .init(id: $0.id, name: $0.name, unread: groupChatService.unreadCount(for: $0)) },
            rooms: pins.rooms.map { .init(id: $0.channelName, name: $0.channelName, unread: $0.unreadCount) }
        )
    }

    /// False, with a word about it, when there's no room for another pin.
    private func canAddPin() -> Bool {
        guard resolvedPins().count >= Self.maxPins else { return true }
        showToast(AppLocalization.string("You can pin up to 8. Unpin one first."), style: .error)
        return false
    }

    /// A pinned chat's name in the row: as its list row names it.
    private func circleName(for conversation: Conversation) -> String {
        isOwnChat(conversation.contact)
            ? AppLocalization.string("Your Address")
            : contactsManager.displayName(for: conversation.contact)
    }

    /// The pins the filter lets through, as circles: a tap opens, a hold lifts the circle with its menu.
    private func pinnedCircles(_ pins: Pins) -> [PinnedCircle] {
        var circles: [PinnedCircle] = []
        if listFilter.showsGroups {
            circles += pins.groups.map { group in
                let cachedUnread = pins.cached[group.id]
                return PinnedCircle(
                    id: "g:\(group.id)", entryId: Self.entryID(group), name: group.name,
                    unread: cachedUnread ?? groupChatService.unreadCount(for: group),
                    avatar: .group(group),
                    onTap: {
                        if cachedUnread == nil {
                            selectedGroup = group
                        } else {
                            // not read from the store yet: it opens as soon as it is
                            groupChatService.pendingGroupNavigation = group.id
                            checkPendingGroupNavigation()
                        }
                    },
                    menu: cachedUnread == nil ? groupMenu(group) : []
                )
            }
        }
        if listFilter.showsRooms {
            circles += pins.rooms.map { room in
                PinnedCircle(
                    id: Self.roomEntryID(room.channelName), entryId: Self.roomEntryID(room.channelName), name: "#\(room.displayName)", unread: room.unreadCount,
                    avatar: .room,
                    onTap: {
                        Haptics.impact(.light)
                        openRoom(room.channelName)
                    },
                    menu: pins.cached[room.channelName] == nil ? roomMenu(room) : []
                )
            }
        }
        for id in pins.threadIds {
            if let chat = pins.chats[id], listFilter.showsChats {
                circles.append(PinnedCircle(
                    id: id, entryId: Self.entryID(chat), name: circleName(for: chat), unread: chat.unreadCount,
                    avatar: .contact(chat.contact.address),
                    onTap: {
                        selectedContactStartInPaymentMode = false
                        selectedContact = chat.contact
                    },
                    menu: chatMenu(chat)
                ))
            } else if let entry = pins.bots[id], listFilter.showsBots {
                circles.append(PinnedCircle(
                    id: id, entryId: Self.botPinId(entry.bot), name: entry.bot.name, unread: entry.conversation?.unreadCount ?? 0,
                    avatar: .bot(entry.bot.systemImage),
                    onTap: { openBot(entry.bot) },
                    menu: botMenu(entry)
                ))
            }
        }
        return circles
    }

    // What a held circle or row offers (`ChatHoldOverlay`).

    private func readItem(unread: Bool, markRead: @escaping () -> Void, markUnread: @escaping () -> Void) -> FloatingActionMenu.Item {
        unread
            ? .init(title: "Mark as Read", icon: "envelope.open", action: markRead)
            : .init(title: "Mark as Unread", icon: "envelope.badge", action: markUnread)
    }

    private func pinItem(isPinned: Bool, toggle: @escaping () -> Void) -> FloatingActionMenu.Item {
        .init(title: isPinned ? "Unpin" : "Pin", icon: isPinned ? "pin.slash" : "pin", action: toggle)
    }

    /// A row's touches for the hold, behind its content. `art` is the row as it's lifted.
    private func rowHold(_ id: String, menu: @escaping () -> [FloatingActionMenu.Item], art: @escaping () -> AnyView) -> some View {
        RowHoldProbe(id: id, hold: chatHold, isEnabled: editMode != .active, menu: menu, art: art)
            .accessibilityHidden(true)
    }

    private func groupMenu(_ group: GroupChat) -> [FloatingActionMenu.Item] {
        let isSilent = groupChatService.silentNotifications(for: group.id)
        return [
            readItem(unread: groupChatService.unreadCount(for: group) > 0,
                     markRead: { groupChatService.markGroupAsRead(group.id) },
                     markUnread: { groupChatService.markGroupAsUnread(group.id) }),
            pinItem(isPinned: groupPins.contains(group.id)) { toggleGroupPin(group.id) },
            .init(title: isSilent ? "Unsilence" : "Silence", icon: isSilent ? "bell" : "bell.slash") {
                groupChatService.setSilentNotifications(!isSilent, for: group.id)
            },
            .init(title: "Delete", icon: "trash", isDestructive: true) {
                groupDeleteTarget = group
            },
        ]
    }

    private func roomMenu(_ room: PublicChatRoomSummary) -> [FloatingActionMenu.Item] {
        let channel = room.channel
        return [
            readItem(unread: room.unreadCount > 0,
                     markRead: {
                         publicChats.markChannelRead(channel.channelName)
                         roomSummaries.recompute()
                     },
                     markUnread: {
                         publicChats.markChannelUnread(channel.channelName)
                         roomSummaries.recompute()
                     }),
            pinItem(isPinned: roomPins.contains(channel.channelName)) { toggleRoomPin(channel.channelName) },
            .init(title: channel.notifyEnabled ? "Mute" : "Unmute", icon: channel.notifyEnabled ? "bell.slash" : "bell") {
                toggleRoomNotify(channel)
            },
            // the invite with its link, copied, as Room Info's Share this room (owner, 2026-12-02)
            .init(title: "Share", icon: "square.and.arrow.up") {
                UIPasteboard.general.string = KaChatInternalLink.publicChatRoomShareText(channel: channel.channelName)
                Haptics.success()
                showToast(AppLocalization.string("Copied to clipboard"))
            },
            .init(title: "Delete", icon: "trash", isDestructive: true) {
                deleteRoom(channel.channelName)
            },
        ]
    }

    /// Your own chat has no Contacts and no Delete: it's always there.
    private func chatMenu(_ conversation: Conversation) -> [FloatingActionMenu.Item] {
        let contact = conversation.contact
        let isSilent = contact.notificationModeOverride == .off
        var items: [FloatingActionMenu.Item] = [
            readItem(unread: conversation.unreadCount > 0,
                     markRead: { Task { await chatService.markConversationAsRead(conversation) } },
                     markUnread: { chatService.markConversationAsUnread(conversation) }),
        ]
        let isOwn = isOwnChat(contact)
        let pinId = Self.chatPinId(contact.address)
        let isPinned = circlePins.contains(pinId)
        // your own chat isn't pinned from here, as from its swipe
        if isPinned || !isOwn { items.append(pinItem(isPinned: isPinned) { toggleCirclePin(pinId) }) }
        items.append(.init(title: isSilent ? "Unsilence" : "Silence", icon: isSilent ? "bell" : "bell.slash") {
            setSilent(!isSilent, for: contact)
        })
        guard !isOwn else { return items }
        let saved = addressBook.entry(for: contact.address) != nil
        items.append(.init(title: saved ? "Contacts" : "Add to Contacts",
                           icon: saved ? "person.text.rectangle.fill" : "person.text.rectangle") {
            addressBookTarget = contact
        })
        items.append(.init(title: "Delete", icon: "trash", isDestructive: true) {
            rowDeleteContact = contact
        })
        return items
    }

    private func botMenu(_ entry: BotEntry) -> [FloatingActionMenu.Item] {
        var items: [FloatingActionMenu.Item] = []
        if let conversation = entry.conversation, conversation.lastMessage != nil {
            items.append(readItem(unread: conversation.unreadCount > 0,
                                  markRead: { Task { await chatService.markConversationAsRead(conversation) } },
                                  markUnread: { chatService.markConversationAsUnread(conversation) }))
        }
        let pinId = Self.botPinId(entry.bot)
        items.append(pinItem(isPinned: circlePins.contains(pinId)) { toggleCirclePin(pinId) })
        if let contact = entry.conversation?.contact {
            let isSilent = contact.notificationModeOverride == .off
            items.append(.init(title: isSilent ? "Unsilence" : "Silence", icon: isSilent ? "bell" : "bell.slash") {
                setSilent(!isSilent, for: contact)
            })
        }
        // its link, copied, as a room's Share (owner, 2026-12-10): pasted anywhere in K it's the bot's card
        if let url = entry.bot.shareURL {
            items.append(.init(title: "Share", icon: "square.and.arrow.up") {
                // the link alone (owner, 2026-12-10)
                UIPasteboard.general.string = url.absoluteString
                Haptics.success()
                showToast(AppLocalization.string("Copied to clipboard"))
            })
        }
        items.append(.init(title: "Delete", icon: "trash", isDestructive: true) {
            deleteBot(entry)
        })
        return items
    }

    private var chatsTabContent: some View {
        // Pinned chats and groups live in the circles row, not the list - except while searching,
        // when the results are the whole match, pinned or not.
        let onChats = listFilter.showsMessageRequests
        let pins = visiblePins
        let circles = pinnedCircles(pins)
        let entries = entries(pins: pins)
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
            // What you pinned, as circles above the list, 4 across and 2 down at most. Tap opens, hold
            // lifts the circle with its menu. Nothing there with nothing pinned.
            if !circles.isEmpty {
                PinnedGrid(items: circles, hold: chatHold, selected: selectedEntryIDs, toggle: toggleSelection)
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
                if isSearchingAll { searchHeader(listFilter == .all ? "Chats" : listFilter.title) }
                ForEach(Array(displayed.enumerated()), id: \.element.id) { index, entry in
                    Group {
                        switch entry {
                        case .chat(let conversation): chatRow(conversation)
                        case .group(let group): groupRow(group)
                        case .room(let room): roomRow(room)
                        case .bot(let entry): botRow(entry)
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

                if onChats, searchText.isEmpty {
                    Text("\(totalCount) chat\(pluralS(totalCount))")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
            // The messages themselves; a tap opens the chat at that one.
            if isSearchingAll {
                if messageSearch.isReading {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else if !messageSearch.hits.isEmpty {
                    searchHeader("Messages")
                    ForEach(messageSearch.hits) { messageHitRow($0) }
                }
            }
        }
        .listStyle(.plain)
        .overlay(alignment: .center) {
            if isSearchingAll, displayed.isEmpty, messageSearch.hits.isEmpty, !messageSearch.isReading {
                Text("No Results")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .allowsHitTesting(false)
            }
            // Only when there's nothing at all to show.
            if displayed.isEmpty && searchText.isEmpty && circles.isEmpty {
                switch listFilter {
                case .all, .chats:
                    // below the Message Requests row, and not tappable (nothing to tap)
                    emptyStateView
                        .padding(.top, 120)
                        .allowsHitTesting(false)
                case .groups:
                    emptyGroupsView
                case .publicChats:
                    // tappable, for its Add Public Chat
                    emptyRoomsView
                case .bots:
                    // tappable, for its Add Bot
                    emptyBotsView
                }
            }
        }
        // Each filter is its own list, faded in (audit 2026-11-27 C5): as one list with different
        // row ids, the page switch's animation moved every chat row out and every room row in
        // as one batch update.
        .id(listFilter)
        .transition(.opacity)
        .onChange(of: pinsToCache(pins)) { latest in
            guard let latest, let address = walletManager.currentWallet?.publicAddress else { return }
            Task.detached(priority: .utility) { ChatListSnapshotStore.savePins(latest, walletAddress: address) }
        }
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

    // MARK: - Messages the search finds

    /// Something is typed, and rows aren't being picked.
    private var isSearchingAll: Bool {
        editMode != .active && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func searchMessages(_ query: String, filter: ListFilter) {
        messageSearch.search(query) { place in
            switch place {
            // a chat deleted since the messages were read has gone, its messages too (audit 2026-12-26)
            case .chat(let address): return filter.showsChats && !contactsManager.isAddressDeleted(address)
            case .group: return filter.showsGroups
            case .room: return filter.showsRooms
            case .bot(let address): return filter.showsBots && !contactsManager.isAddressDeleted(address)
            }
        }
    }

    private func searchHeader(_ title: String) -> some View {
        Text(LocalizedStringKey(title))
            .font(.title3.weight(.bold))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func messageHitRow(_ hit: MessageHit) -> some View {
        if let row = messageHitRowContent(hit) {
            Button {
                Haptics.impact(.light)
                openMessage(hit)
            } label: {
                row.equatable()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(ChatRowPressStyle())
            .listRowBackground(Color.clear)
        }
    }

    /// Nil once its chat has gone (left or deleted since the search).
    private func messageHitRowContent(_ hit: MessageHit) -> MessageHitRow? {
        let you = AppLocalization.string("You")
        let member = hit.isOutgoing ? you : hit.senderAddress.map { contactsManager.displayName(for: $0) }
        switch hit.place {
        case .chat(let address):
            let isOwn = address.lowercased() == walletManager.currentWallet?.publicAddress.lowercased()
            return MessageHitRow(hit: hit, picture: .person(address),
                                 title: isOwn ? AppLocalization.string("Your Address") : contactsManager.displayName(for: address),
                                 sender: hit.isOutgoing && !isOwn ? you : nil, dayStamp: rowDayStamp)
        case .bot(let address):
            guard let bot = KaChatBot.bot(for: address) else { return nil }
            return MessageHitRow(hit: hit, picture: .bot(bot.systemImage), title: bot.name,
                                 sender: hit.isOutgoing ? you : nil, dayStamp: rowDayStamp)
        case .group(let id):
            guard let group = groupChatService.groups.first(where: { $0.id == id }) else { return nil }
            return MessageHitRow(hit: hit, picture: .group(group), title: group.name, sender: member, dayStamp: rowDayStamp)
        case .room(let name):
            guard let room = roomSummaries.rooms.first(where: { PublicChatChannelName.normalize($0.channelName) == name }) else { return nil }
            return MessageHitRow(hit: hit, picture: .room, title: "#\(room.displayName)", sender: member, dayStamp: rowDayStamp)
        }
    }

    /// Opens the chat, group or room at that message. The search stays as it was for the way back.
    private func openMessage(_ hit: MessageHit) {
        dismissSystemKeyboard()
        MessageJumpRoute.set(hit)
        switch hit.place {
        case .chat(let address), .bot(let address):
            guard let contact = contactsManager.getContact(byAddress: address)
                    ?? chatService.conversations.first(where: { $0.contact.address == address })?.contact else { return }
            selectedContactStartInPaymentMode = false
            selectedContact = contact
        case .group(let id):
            guard let group = groupChatService.groups.first(where: { $0.id == id }) else { return }
            selectedGroup = group
        case .room(let name):
            guard let room = roomSummaries.rooms.first(where: { PublicChatChannelName.normalize($0.channelName) == name }) else { return }
            openRoom(room.channelName)
        }
    }

    private func chatRowContent(_ conversation: Conversation) -> some View {
        let myAddress = walletManager.currentWallet?.publicAddress
        return ConversationRowContent(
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

    private func chatRow(_ conversation: Conversation) -> some View {
        Button {
            // the end of a hold is not a tap
            guard !chatHold.isHolding else { return }
            if editMode == .active {
                toggleSelection(Self.entryID(conversation))
            } else {
                selectedContactStartInPaymentMode = false
                selectedContact = conversation.contact
            }
        } label: {
            chatRowContent(conversation)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(rowHold(Self.entryID(conversation), menu: { chatMenu(conversation) },
                                    art: { AnyView(chatRowContent(conversation)) }))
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

    /// A group's row from values, worked out here as the chats' are, so the row observes nothing (audit 2026-12-10-2 L13).
    private func groupRowContent(_ group: GroupChat) -> some View {
        GroupChatRowValues.content(for: group, service: groupChatService, contacts: contactsManager,
                                   myAddress: walletManager.currentWallet?.publicAddress, dayStamp: rowDayStamp)
            .equatable()
    }

    private func groupRow(_ group: GroupChat) -> some View {
        Button {
            guard !chatHold.isHolding else { return }
            if editMode == .active {
                toggleSelection(Self.entryID(group))
            } else {
                selectedGroup = group
            }
        } label: {
            groupRowContent(group)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(rowHold(Self.entryID(group), menu: { groupMenu(group) },
                                    art: { AnyView(GroupChatRow(group: group, dayStamp: rowDayStamp)) }))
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

    /// The unpinned groups. While searching, every group matching the group name, a member's
    /// alias or address, or message content, pinned or not.
    private func displayedGroups(_ pins: Pins) -> [GroupChat] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            let pinnedIds = Set(pins.groups.map(\.id))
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
            // what was said in it is under Messages
            return false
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
            guard canAddPin() else { return }
            groupPins.insert(groupId, at: 0)
            showToast(AppLocalization.string("Pinned to the top row"))
        }
        if let key = groupPinsKey { UserDefaults.standard.set(groupPins, forKey: key) }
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
        closingContacts { selectedGroup = target }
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
            selectionButtons
        }
        .background(.bar)
    }

    /// Select mode, whatever mix is picked: mark read, mark unread, silence, pin (all of them done
    /// already: undone) and delete. Delete leaves out your own chat, which always stays.
    private var selectionButtons: some View {
        let bots = selectedBots
        let groups = selectedGroups
        let names = Set(selectedRoomNames)
        let rooms = roomSummaries.rooms.filter { names.contains($0.channelName) }
        // the chats with something to silence, and of them the ones with something to mark
        let threads = selectedChats + bots.compactMap(\.conversation)
        let written = threads.filter { $0.lastMessage != nil }
        let canMark = !written.isEmpty || !groups.isEmpty || !rooms.isEmpty
        let canSilence = !threads.isEmpty || !groups.isEmpty || !rooms.isEmpty
        let allSilent = canSilence
            && threads.allSatisfy { $0.contact.notificationModeOverride == .off }
            && groups.allSatisfy { groupChatService.silentNotifications(for: $0.id) }
            && rooms.allSatisfy { !$0.channel.notifyEnabled }
        let pins = selectedChats.filter { !isOwnChat($0.contact) }.map { Self.chatPinId($0.contact.address) }
            + bots.map { Self.botPinId($0.bot) }
        let canPin = !pins.isEmpty || !groups.isEmpty || !rooms.isEmpty
        let allPinned = canPin
            && pins.allSatisfy { circlePins.contains($0) }
            && groups.allSatisfy { groupPins.contains($0.id) }
            && rooms.allSatisfy { roomPins.contains($0.channelName) }

        return HStack(spacing: 10) {
            selectionButton("envelope.open", label: "Mark as Read", enabled: canMark) {
                if !written.isEmpty { Task { await chatService.markConversationsAsRead(written) } }
                groupChatService.markGroupsAsRead(groups)
                for room in rooms { publicChats.markChannelRead(room.channelName) }
                if !rooms.isEmpty { roomSummaries.recompute() }
            }
            selectionButton("envelope.badge", label: "Mark as Unread", enabled: canMark) {
                if !written.isEmpty { chatService.markConversationsAsUnread(written) }
                groupChatService.markGroupsAsUnread(groups)
                for room in rooms { publicChats.markChannelUnread(room.channelName) }
                if !rooms.isEmpty { roomSummaries.recompute() }
            }
            selectionButton(allSilent ? "bell" : "bell.slash", label: allSilent ? "Unsilence" : "Silence", enabled: canSilence) {
                let silent = !allSilent
                for thread in threads where (thread.contact.notificationModeOverride == .off) != silent {
                    setSilent(silent, for: thread.contact)
                }
                for group in groups where groupChatService.silentNotifications(for: group.id) != silent {
                    groupChatService.setSilentNotifications(silent, for: group.id)
                }
                for room in rooms where room.channel.notifyEnabled == silent {
                    publicChats.setNotifyEnabled(!silent, forChannel: room.channelName)
                }
                if !rooms.isEmpty { roomSummaries.recompute() }
            }
            selectionButton(allPinned ? "pin.slash" : "pin", label: allPinned ? "Unpin" : "Pin", enabled: canPin) {
                for id in pins where circlePins.contains(id) == allPinned { toggleCirclePin(id) }
                for group in groups where groupPins.contains(group.id) == allPinned { toggleGroupPin(group.id) }
                for room in rooms where roomPins.contains(room.channelName) == allPinned { toggleRoomPin(room.channelName) }
            }
            Button(role: .destructive) {
                showBulkDeleteConfirmation = true
            } label: {
                Image(systemName: "trash")
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity)
            }
            .accessibilityLabel(Text("Delete"))
            .disabled(deletableThreadCount + names.count == 0)
        }
        .font(.scaled(size: 18))
        .buttonStyle(.bordered)
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    private func selectionButton(_ icon: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            editMode = .inactive
        } label: {
            Image(systemName: icon)
                .frame(maxWidth: .infinity)
        }
        .accessibilityLabel(Text(LocalizedStringKey(label)))
        .disabled(!enabled)
    }

    /// The chats, groups and bots picked that Delete would take: not your own chat.
    private var deletableThreadCount: Int {
        selectedChats.filter { !isOwnChat($0.contact) }.count + selectedGroups.count + selectedBots.count
    }

    private var balanceToolbarView: some View {
        FundOrBalance(balanceSompi: walletManager.currentWallet?.balanceSompi) { copyableBalance }
    }

    private var copyableBalance: some View {
        let sompi = walletManager.currentWallet?.balanceSompi
        let exact = sompi.map { KaspaUnit.plain($0) } ?? "--"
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
        // a tap copies the Chatting Address (FundOrBalance), wherever the balance shows (owner, 2026-12-14)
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

    /// Under a chat it catches up once things are quiet, so it's current when that chat is swiped away.
    private var shownList: some View {
        CoveredListFreeze(isShown: listOnScreen || shouldUseSplitLayout || !hasAppearedOnce, revision: coveredRevision) { chatsTabContent }
            .equatable()
            .onReceive(Self.coveredChanges) { _ in
                guard !listOnScreen, !shouldUseSplitLayout, hasAppearedOnce else { return }
                if !isPullRefreshing { refreshFilteredConversations() }
                coveredRevision &+= 1
            }
    }

    /// Anything the rows show, a moment after the last change.
    private static let coveredChanges: AnyPublisher<Void, Never> = {
        let all: [AnyPublisher<Void, Never>] = [
            ChatService.shared.objectWillChange.eraseToAnyPublisher(),
            GroupChatService.shared.objectWillChange.eraseToAnyPublisher(),
            PublicChatRoomSummaries.shared.objectWillChange.eraseToAnyPublisher(),
            ChatFetchStates.shared.objectWillChange.eraseToAnyPublisher(),
            IdentityChangeTicker.shared.objectWillChange.eraseToAnyPublisher(),
            ContactsManager.shared.objectWillChange.eraseToAnyPublisher(),
        ]
        return Publishers.MergeMany(all).debounce(for: .seconds(1.2), scheduler: RunLoop.main).share().eraseToAnyPublisher()
    }()

    /// When the list was last rebuilt, held by reference so noting it redraws nothing.
    private final class RefreshClock {
        var at = Date.distantPast
        /// A chat changed while the list was covered, and it hasn't caught up.
        var isBehind = false
    }

    private func scheduleFilteredConversationsRefresh(debounce: Bool) {
        searchFilterTask?.cancel()
        // Coalesced, but never held longer than a second: a long sync changes the chats more
        // often than every 180 ms and kept the list stale until it paused (audit 2026-11-24 #27).
        // Under a chat nobody sees it, and each message there redrew it several times.
        // `shownList` catches it up.
        if debounce, !listOnScreen, !shouldUseSplitLayout, hasAppearedOnce {
            refreshClock.isBehind = true
            return
        }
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
        // after whatever the same route is closing has gone: shown in the same update it could be dropped, leaving the
        // flag set and the row unable to open it (audit 2026-12-08-6 L33)
        if showMessageRequests { showMessageRequests = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { showMessageRequests = true }
    }

    private func refreshFilteredConversations() {
        refreshClock.at = Date()
        refreshClock.isBehind = false
        addedBots.note(chatService.conversations)
        let next = filteredConversations()
        // An unchanged list isn't written back: each write redraws the whole list a second time.
        if next != filteredConversationsCache { filteredConversationsCache = next }
    }

    private func filteredConversations() -> [Conversation] {
        let settings = settingsViewModel.settings
        // A bot is its own row (`botEntries`), not one of the chats.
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
            // what was said in it is under Messages
            return false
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
        let rooms = selectedRoomNames.count
        let threads = deletableThreadCount
        if threads == 0 {
            return rooms == 1
                ? AppLocalization.string("Delete 1 Public Chat?")
                : String(format: AppLocalization.string("Delete %lld Public Chats?"), rooms)
        }
        // One key per form, not an English "s" glued on (audit 2026-11-24 #34).
        let chats = threads + rooms
        return chats == 1
            ? AppLocalization.string("Delete 1 Chat?")
            : String(format: AppLocalization.string("Delete %lld Chats?"), chats)
    }

    private var bulkDeleteChoices: [FloatingActionMenu.Item] {
        [
            .init(title: "Delete", icon: "trash", isDestructive: true) {
                // read before any of them goes: each delete changes what's selected
                let contacts = selectedChats.map { $0.contact }
                    + selectedBots.map { contactsManager.getOrCreateContact(address: $0.bot.address) }
                let groups = selectedGroups
                let rooms = selectedRoomNames
                if !contacts.isEmpty { deleteConversations(contacts) }
                if !groups.isEmpty { deleteGroups(groups) }
                if !rooms.isEmpty { deleteRooms(rooms) }
                selectedEntryIDs = []
                editMode = .inactive
            },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ]
    }

    private var rowDeleteNote: String {
        if let contact = rowDeleteContact, KaChatBot.isBot(contact.address) {
            return "This permanently deletes every message in this chat from this device. You can add the bot back anytime, but not its messages."
        }
        return "This permanently deletes every message in this chat from this device. This cannot be undone."
    }

    /// The chat captured now: picking a choice clears `rowDeleteContact` before its action runs.
    private var rowDeleteChoices: [FloatingActionMenu.Item] {
        let contact = rowDeleteContact
        return [
            .init(title: "Delete", icon: "trash", isDestructive: true) { if let contact { deleteConversations([contact]) } },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ]
    }

    /// The group captured now, as above.
    private var groupDeleteChoices: [FloatingActionMenu.Item] {
        let group = groupDeleteTarget
        return [
            .init(title: "Delete", icon: "trash", isDestructive: true) { if let group { deleteGroups([group]) } },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ]
    }

    private var bulkDeleteAlertMessage: String {
        var lines: [String] = []
        if deletableThreadCount > 0 {
            lines.append(AppLocalization.string("This permanently deletes every message in each selected chat from this device. This cannot be undone."))
        }
        if !selectedRoomNames.isEmpty {
            lines.append(AppLocalization.string("Rooms the indexer keeps can be added again from Add Public Chat. Rooms you made are deleted with their messages on this device."))
        }
        return lines.joined(separator: "\n\n")
    }

    /// Select mode's Delete for the public chats picked, already confirmed: every room is left
    /// and its cached messages go.
    private func deleteRooms(_ names: [String]) {
        for name in names {
            publicChats.leaveChannel(name)
            if selectedPublicRoom == name { selectedPublicRoom = nil }
            dropRoomPin(name)
        }
        roomSummaries.recompute()
    }

    /// Silencing a 1:1 chat is the existing per-contact notification override set to `.off` -
    /// the one the notification path and the push registration already consult - not a second,
    /// parallel mute flag that only some of them would honour.
    private func setSilent(_ silent: Bool, for contact: Contact) {
        // from the stored contact, as ChatDetailView.toggleChatSilence: the row's copy can lack a
        // restored backup photo, which saving it would erase (audit 2026-12-10-5 L2)
        var updated = contactsManager.getContact(byAddress: contact.address) ?? contact
        updated.notificationModeOverride = silent ? .off : nil
        contactsManager.updateContact(updated)
    }

    /// Shared delete path for both Select-mode bulk deletes and single-row deletes (a row's swipe,
    /// a pinned chat's menu) - per-contact cleanup with one resubscribe and toast at the end.
    private func deleteConversations(_ contacts: [Contact]) {
        // Your own chat is never deleted, even when it was part of a Select All.
        let contacts = contacts.filter { !isOwnChat($0) }
        guard !contacts.isEmpty else {
            return
        }
        for contact in contacts {
            chatService.removeConversation(for: contact.address)
            contactsManager.deleteContact(contact)
            if KaChatBot.isBot(contact.address) {
                addedBots.remove(contact.address)
                // beside the list on an iPad: writing there would be to a chat that's gone
                if selectedContact?.address == contact.address { selectedContact = nil }
            }
        }
        // A deleted chat leaves the row too.
        let deletedPins = Set(contacts.flatMap { [Self.chatPinId($0.address), "b:\($0.address.lowercased())"] })
        if circlePins.contains(where: deletedPins.contains) {
            circlePins.removeAll { deletedPins.contains($0) }
            if let key = circlePinsKey { UserDefaults.standard.set(circlePins, forKey: key) }
        }
        chatService.checkAndResubscribeIfNeeded()
        // deleted from the search's results: its messages leave them too (audit 2026-12-26)
        if !searchText.isEmpty { searchMessages(searchText, filter: listFilter) }
        if contacts.count == 1, let bot = KaChatBot.bot(for: contacts[0].address) {
            showToast(String(format: AppLocalization.string("%@ removed. Add it back anytime from Add Bot."), bot.name))
            return
        }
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
    @ObservedObject private var fetchStates = ChatFetchStates.shared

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
                    avatarURLString: nil,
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
                            .foregroundColor(.black) // black on the accent (audit 2026-12-10-6 UI3)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor)
                            .clipShape(Capsule())
                            .accessibilityLabel(String(format: AppLocalization.string("%lld unread"), Int64(conversation.unreadCount)))  // (audit 2026-12-10-3 L11)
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
            return SharedFormatting.chatDayLabel(date)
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
        // The whole text, as `LinkSafePreview`: a length and the first letters showed one message's preview, and one
        // payment request's amount, for another (audit 2026-12-04 M8). Media is told apart by its two ends and its length.
        let size = content.utf8.count
        let what = size <= 4_096 ? content : "\(size)|\(content.prefix(1_024))|\(content.suffix(1_024))"
        let key = "\(AppLocalization.locale.identifier)|\(what)" as NSString
        if let cached = Self.previewCache.object(forKey: key) {
            return cached as String
        }

        let result: String
        // Unwrap a reply envelope first, so a reply's own text (or its attachment, below) is
        // what's previewed rather than the raw `{"type":"reply",...}` JSON.
        let unwrapped = MessageReplyCodec.unwrappedText(content)

        // before any link's text can show: a gift link's is what opens it
        if let gift = KaspaGiftLink.preview(of: unwrapped) {
            Self.previewCache.setObject(gift as NSString, forKey: key)
            return gift
        }

        // A message that is nothing but a link back into KaChat previews as what it OPENS
        // rather than as a raw `kachat://…` URL - matching the rich card the bubble itself
        // renders for it (see `KaChatInternalLinkCardView`).
        if let internalLink = KaChatInternalLink.match(in: unwrapped), internalLink.coversWholeMessage {
            switch internalLink.link {
            case .profile(let address):
                // a bot's link names the bot (owner, 2026-12-10)
                if let bot = KaChatBot.bot(for: address) {
                    result = String(format: AppLocalization.string("Bot: %@"), bot.name)
                } else {
                    result = AppLocalization.string("Shared a profile")
                }
            case .paymentRequest(let request):
                result = request.isAnyAmount
                    ? AppLocalization.string("Payment Request")
                    : KaspaUnit.label(String(format: AppLocalization.string("Payment request: %@ KAS"), request.amountText))
            case .kaPost:
                result = AppLocalization.string("Shared a post")
            case .publicChatRoom(let channel):
                result = String(format: AppLocalization.string("Public chat room #%@"), channel)
            case .gift:
                result = AppLocalization.string("Kaspa gift")
            case .invite:
                result = AppLocalization.string("Invite to K")
            case .giftAsk:
                result = AppLocalization.string("Gift request link")
            case .hubSection(let tab):
                result = tab.home == .hub
                    ? String(format: AppLocalization.string("Kaspa Hub: %@"), AppLocalization.string(tab.label))
                    : AppLocalization.string(tab.label)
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
        return date.formatted(.dateTime.month(.abbreviated).day().locale(AppLocalization.locale))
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
                            .foregroundColor(.black) // black on the accent (audit 2026-12-10-6 UI3)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor)
                            .clipShape(Capsule())
                            .accessibilityLabel(String(format: AppLocalization.string("%lld unread"), Int64(room.unreadCount)))  // (audit 2026-12-10-3 L11)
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
        let overlayColor = colorScheme == .dark ? Color.white.opacity(0.22) : Color.black.opacity(0.10)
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

/// One bot in the list, with its chat when there is one.
struct BotEntry: Identifiable {
    let bot: KaChatBot
    let conversation: Conversation?

    var id: String { bot.id }
}

/// A bot's avatar: its symbol on the tinted circle.
struct BotAvatar: View {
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

/// A bot nobody has written to yet: its name and what it does.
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

/// One pin above the list: a chat, group, public chat or bot.
private struct PinnedCircle: Identifiable {
    enum Avatar {
        case group(GroupChat)
        case room
        case contact(String)
        case bot(String)
    }

    let id: String
    /// What Select calls it, as its row in the list would be.
    let entryId: String
    let name: String
    let unread: Int
    let avatar: Avatar
    let onTap: () -> Void
    let menu: [FloatingActionMenu.Item]
}

/// The pins above the list, 4 across (owner, 2026-12-02: 8 at most, two rows, nothing to scroll). Not
/// a lazy grid: inside the list one measured too short and cut the names off.
private struct PinnedGrid: View {
    private static let columns = 4
    let items: [PinnedCircle]
    let hold: ChatHold
    /// Picked in Select mode, where a tap picks (owner, 2026-12-03).
    let selected: Set<String>
    let toggle: (String) -> Void
    @Environment(\.editMode) private var editMode

    private var isSelecting: Bool { editMode?.wrappedValue == .active }

    var body: some View {
        VStack(spacing: 8) {
            ForEach(Array(stride(from: 0, to: items.count, by: Self.columns)), id: \.self) { start in
                HStack(alignment: .top, spacing: 8) {
                    ForEach(0..<Self.columns, id: \.self) { column in
                        let index = start + column
                        if index < items.count {
                            cell(items[index])
                                .frame(maxWidth: .infinity)
                                .id(items[index].id)
                        } else {
                            Color.clear
                                .frame(maxWidth: .infinity)
                                .frame(height: 1)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func cell(_ item: PinnedCircle) -> some View {
        PinnedCircleButton(item: item, isSelecting: isSelecting, isSelected: selected.contains(item.entryId), hold: hold,
                           toggle: { toggle(item.entryId) })
    }
}

/// A pin's picture with its pin and its red unread count, in a square with room for the two.
private struct PinnedCircleArt: View {
    static let margin: CGFloat = 10
    static let side: CGFloat = 60 + margin * 2

    let item: PinnedCircle
    var isSelecting = false
    var isSelected = false

    var body: some View {
        avatar
            .frame(width: 60, height: 60)
            .clipShape(Circle())
            .overlay(alignment: .topTrailing) {
                if !isSelecting && item.unread > 0 {
                    ChatsTabUnreadBadge(count: item.unread)
                        .offset(x: 6, y: -4)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if isSelecting {
                    // the list's own round check, on the picture
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundColor(isSelected ? .accentColor : .secondary)
                        .background(Circle().fill(Color(.systemBackground)))  // the page's own colour (audit 2026-12-10-2 L14)
                        .offset(x: -4, y: 4)
                }
                // no pin badge (owner, 2026-12-05): a circle up here is pinned already
            }
            .frame(width: Self.side, height: Self.side)
    }

    @ViewBuilder
    private var avatar: some View {
        switch item.avatar {
        case .group(let group):
            GroupAvatar(group: group, size: 60)
                // given here: the circle's own UIKit view (`HoldableCircle`) inherits nothing
                .environmentObject(GroupChatService.shared)
        case .room:
            Circle()
                .fill(Color.accentColor.opacity(0.2))
                .overlay(
                    Text(verbatim: "#")
                        .font(.scaled(size: 28, weight: .bold, design: .rounded))
                        .foregroundColor(.accentColor)
                )
        case .contact(let address):
            KNSAvatarView(avatarURLString: nil, fallbackText: item.name, size: 60, contactAddress: address)
        case .bot(let symbol):
            BotAvatar(systemImage: symbol, size: 60)
        }
    }
}

/// One circle above the chat list, its name under it. Tap opens. A hold feels like an app on the Home
/// Screen (owner, 2026-12-02; a half sheet before): the circle sinks under the finger, then lifts off
/// with everything behind it dimmed and its menu growing out of it (`ChatHoldOverlay`). In Select
/// mode a tap picks it, with the list's rows, to unpin, silence or mark several at once.
private struct PinnedCircleButton: View {
    let item: PinnedCircle
    let isSelecting: Bool
    let isSelected: Bool
    let hold: ChatHold
    let toggle: () -> Void

    private func tap() {
        if isSelecting { toggle() } else { item.onTap() }
    }

    var body: some View {
        VStack(spacing: 6) {
            HoldableCircle(item: item, isSelecting: isSelecting, isSelected: isSelected, hold: hold, onTap: tap)
                .frame(width: PinnedCircleArt.side, height: PinnedCircleArt.side)
                // its room for the badges isn't part of the layout
                .padding(-PinnedCircleArt.margin)
            // Two lines, always reserved, so both rows of pins have one known height (sized from
            // the names, the row inside the list measured too short and cut them off).
            Text(verbatim: item.name)
                .font(.caption2)
                .foregroundColor(.primary)
                .multilineTextAlignment(.center)
                .lineLimit(2, reservesSpace: true)
                .frame(maxWidth: .infinity, alignment: .top)
                .contentShape(Rectangle())
                .onTapGesture { tap() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: item.name))
        .accessibilityAddTraits(isSelecting && isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { tap() }
        .accessibilityActions {
            if !isSelecting {
                ForEach(item.menu) { choice in
                    Button(LocalizedStringKey(choice.title), action: choice.action)
                }
            }
        }
    }
}

/// The pin or row held down, lifted over the dimmed list with its menu.
@MainActor
private final class ChatHold: ObservableObject {
    struct Held {
        let id: String
        /// What's lifted: the circle, or the row's content.
        let art: AnyView
        let isRow: Bool
        let menu: [FloatingActionMenu.Item]
        /// Its place on screen, in the window.
        let frame: CGRect
        /// Where the finger is, in the window.
        let point: CGPoint
    }

    /// From the hold until everything is back in place.
    var isHolding: Bool { held != nil }

    @Published private(set) var held: Held?
    @Published private(set) var isOpen = false
    /// The choice under the finger that's still down.
    @Published private(set) var highlighted: String?
    /// Where the menu and its rows are, in the window and in the menu, for that finger.
    var panelFrame: CGRect = .zero
    var rowFrames: [String: CGRect] = [:]

    /// The circle, or the row's cell, hidden while its copy is up.
    private weak var source: UIView?
    private var start: CGPoint = .zero

    /// `hiding` is what the copy stands in for: the circle itself, or a row's whole cell.
    func lift(_ new: Held, hiding view: UIView) {
        source?.alpha = 1
        source = view
        start = new.point
        highlighted = nil
        panelFrame = .zero
        rowFrames = [:]
        isOpen = false
        Haptics.impact(.medium)
        held = new
        // on the next turn, so the copy is there to grow from
        DispatchQueue.main.async {
            guard self.held?.id == new.id else { return }
            self.source?.alpha = 0
            withAnimation(.spring(response: 0.32, dampingFraction: 0.68)) { self.isOpen = true }
        }
    }

    func slide(to point: CGPoint) {
        guard isOpen else { return }
        let choice = choice(at: point)?.id
        guard choice != highlighted else { return }
        if choice != nil { Haptics.selection() }
        highlighted = choice
    }

    /// Let go on a choice: picked. Let go where it was held: the menu stays, to be tapped.
    func release(at point: CGPoint) {
        let picked = choice(at: point)
        highlighted = nil
        if let picked {
            pick(picked)
        } else if hypot(point.x - start.x, point.y - start.y) > 40 {
            close()
        }
    }

    func pick(_ choice: FloatingActionMenu.Item) {
        Haptics.impact(.light)
        close()
        // once it's back in the list: pinning or unpinning moves it
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { choice.action() }
    }

    func close() {
        guard let id = held?.id else { return }
        highlighted = nil
        withAnimation(.easeOut(duration: 0.2)) { isOpen = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.21) {
            // another one was lifted meanwhile
            guard self.held?.id == id, !self.isOpen else { return }
            self.source?.alpha = 1
            self.source = nil
            self.held = nil
        }
    }

    private func choice(at point: CGPoint) -> FloatingActionMenu.Item? {
        guard let held, panelFrame.insetBy(dx: -24, dy: 0).contains(point) else { return nil }
        let y = point.y - panelFrame.minY
        return held.menu.first { item in
            guard let frame = rowFrames[item.id] else { return false }
            return y >= frame.minY - 1 && y <= frame.maxY + 1
        }
    }
}

/// Over the Chats list: the held pin or row, larger, with its menu (the action button's panel) growing out of
/// it, below it or above when there's no room. Keep the finger down and slide to a choice, or let go
/// and tap one; a tap outside closes it.
private struct ChatHoldOverlay: View {
    @ObservedObject var hold: ChatHold
    @State private var panelSize: CGSize = .zero
    /// K's language's direction, for the lifted row and the menu; they're placed by window frames.
    @Environment(\.layoutDirection) private var appDirection

    private static let width: CGFloat = 220

    var body: some View {
        GeometryReader { geo in
            if let held = hold.held {
                content(held, in: geo.frame(in: .global))
            }
        }
        // The offsets are window (physical) coordinates: never mirrored in a right-to-left
        // language (audit 2026-12-10-3 L10).
        .environment(\.layoutDirection, .leftToRight)
        .allowsHitTesting(hold.held != nil)
        .onDisappear { hold.close() }
    }

    private func content(_ held: ChatHold.Held, in area: CGRect) -> some View {
        let circle = held.frame.offsetBy(dx: -area.minX, dy: -area.minY)
        let gap: CGFloat = held.isRow ? 14 : 6
        let below = circle.maxY + gap
        // a row is wide: its menu comes out under the finger
        let from = held.isRow ? held.point.x - area.minX : circle.midX
        let fitsBelow = below + panelSize.height <= area.height - 8
        let x = min(max(from - Self.width / 2, 16), max(16, area.width - Self.width - 16))
        let y = fitsBelow ? below : max(8, circle.minY - gap - panelSize.height)
        let anchor = UnitPoint(x: (from - x) / Self.width, y: fitsBelow ? 0 : 1)
        let open = hold.isOpen
        let rest = CGRect(x: area.minX + x, y: area.minY + y, width: Self.width, height: panelSize.height)
        return ZStack(alignment: .topLeading) {
            Color.black.opacity(open ? 0.35 : 0)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { hold.close() }
                .accessibilityHidden(true)
            held.art
                .environment(\.layoutDirection, appDirection)
                .frame(width: circle.width, height: circle.height, alignment: .leading)
                .background {
                    if held.isRow {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color(.secondarySystemBackground))
                            .padding(.horizontal, -8)
                            .padding(.vertical, -6)
                            .opacity(open ? 1 : 0)
                    }
                }
                .scaleEffect(held.isRow ? (open ? 1.02 : 0.97) : (open ? 1.15 : 0.92))
                .shadow(color: .black.opacity(open ? 0.35 : 0), radius: 12, y: 6)
                .offset(x: circle.minX, y: circle.minY)
                .allowsHitTesting(false)
            FloatingActionPanel(items: held.menu, width: Self.width, highlighted: hold.highlighted) { hold.pick($0) }
                .environment(\.layoutDirection, appDirection)
                .onPreferenceChange(FloatingActionRowFrames.self) { hold.rowFrames = $0 }
                .background(GeometryReader { panel in
                    Color.clear
                        .onAppear { panelSize = panel.size }
                        .onChange(of: panel.size) { panelSize = $0 }
                })
                .scaleEffect(open ? 1 : 0.3, anchor: anchor)
                .opacity(open ? 1 : 0)
                .offset(x: x, y: y)
                .onAppear { hold.panelFrame = rest }
                // from the change itself: what the closure captured is the last pass's
                .onChange(of: rest) { hold.panelFrame = $0 }
        }
        .frame(width: area.width, height: area.height, alignment: .topLeading)
    }

}

/// A pin's circle in a UIKit view, for the touches: it sinks while pressed, taps, and a hold lifts it
/// and goes on following the finger. The list still scrolls from it.
private struct HoldableCircle: UIViewRepresentable {
    let item: PinnedCircle
    let isSelecting: Bool
    let isSelected: Bool
    let hold: ChatHold
    let onTap: () -> Void

    func makeUIView(context: Context) -> CircleView {
        let view = CircleView()
        apply(to: view)
        return view
    }

    func updateUIView(_ view: CircleView, context: Context) { apply(to: view) }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: CircleView, context: Context) -> CGSize? {
        CGSize(width: PinnedCircleArt.side, height: PinnedCircleArt.side)
    }

    private func apply(to view: CircleView) {
        view.item = item
        view.hold = hold
        view.holds = !isSelecting
        view.onTap = onTap
        view.show(PinnedCircleArt(item: item, isSelecting: isSelecting, isSelected: isSelected))
    }

    final class CircleView: UIView {
        var item: PinnedCircle?
        var hold: ChatHold?
        var onTap: () -> Void = {}
        /// Not in Select mode.
        var holds = true
        private var art: (UIView & UIContentView)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
            let press = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
            press.minimumPressDuration = 0.35
            addGestureRecognizer(press)
        }

        required init?(coder: NSCoder) { nil }

        func show(_ view: PinnedCircleArt) {
            let configuration = UIHostingConfiguration { view }.margins(.all, 0)
            if let art {
                art.configuration = configuration
                return
            }
            let made = configuration.makeContentView()
            made.backgroundColor = .clear
            made.isUserInteractionEnabled = false
            made.frame = bounds
            made.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(made)
            art = made
        }

        @objc private func tapped() {
            Haptics.impact(.light)
            onTap()
        }

        @objc private func held(_ press: UILongPressGestureRecognizer) {
            guard let hold else { return }
            let point = press.location(in: nil)
            switch press.state {
            case .began:
                guard holds, let item, !item.menu.isEmpty else { return }
                hold.lift(.init(id: item.id, art: AnyView(PinnedCircleArt(item: item)), isRow: false, menu: item.menu,
                                frame: convert(bounds, to: nil), point: point), hiding: self)
                sink(false)
            case .changed: hold.slide(to: point)
            case .ended: hold.release(at: point)
            // a call or the like: the menu stays, nothing picked
            case .cancelled: hold.slide(to: .zero)
            default: break
            }
        }

        // The sink: the list passes a touch on only once it isn't a scroll, so a flick never shows it.
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesBegan(touches, with: event)
            sink(true)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesEnded(touches, with: event)
            sink(false)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesCancelled(touches, with: event)
            sink(false)
        }

        private func sink(_ down: Bool) {
            UIView.animate(withDuration: down ? 0.3 : 0.2, delay: 0,
                           options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]) {
                self.art?.transform = down ? CGAffineTransform(scaleX: 0.9, y: 0.9) : .identity
            }
        }
    }
}

/// A row's hold (owner, 2026-12-02: the list's rows as the pins have it). Behind the row's content,
/// taking no touches: the long press is on the row's cell, beside the row's own tap and swipes, and the
/// list scrolls as always until the hold has begun.
private struct RowHoldProbe: UIViewRepresentable {
    let id: String
    let hold: ChatHold
    let isEnabled: Bool
    /// Asked for only when held.
    let menu: () -> [FloatingActionMenu.Item]
    let art: () -> AnyView

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.probe = self
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) { view.probe = self }

    static func dismantleUIView(_ view: ProbeView, coordinator: ()) { view.detach() }

    final class ProbeView: UIView, UIGestureRecognizerDelegate {
        var probe: RowHoldProbe?
        private lazy var press: UILongPressGestureRecognizer = {
            let press = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
            press.minimumPressDuration = 0.35
            press.delegate = self
            return press
        }()

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { detach(); return }
            let cell = enclosingCell
            guard press.view !== cell else { return }
            detach()
            cell?.addGestureRecognizer(press)
        }

        func detach() { press.view?.removeGestureRecognizer(press) }

        private var enclosingCell: UICollectionViewCell? {
            var view = superview
            while let current = view {
                if let cell = current as? UICollectionViewCell { return cell }
                view = current.superview
            }
            return nil
        }

        @objc private func held(_ press: UILongPressGestureRecognizer) {
            guard let probe else { return }
            let point = press.location(in: nil)
            switch press.state {
            case .began:
                let menu = probe.menu()
                guard !menu.isEmpty, let cell = enclosingCell else { return }
                probe.hold.lift(.init(id: probe.id, art: probe.art(), isRow: true, menu: menu,
                                      frame: convert(bounds, to: nil), point: point), hiding: cell.contentView)
            case .changed: probe.hold.slide(to: point)
            case .ended: probe.hold.release(at: point)
            case .cancelled: probe.hold.slide(to: .zero)
            default: break
            }
        }

        override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard recognizer === press else { return true }
            return probe?.isEnabled == true && probe?.hold.isHolding == false
        }

        // Beside the row's own tap (which ignores the end of a hold), never beside a scroll or a swipe.
        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            !(other is UIPanGestureRecognizer)
        }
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
    /// Accepted: Message Requests closes and the group opens in Chats, as a 1:1 request does (audit 2026-12-10-4 M7).
    var onAccepted: (String) -> Void = { _ in }

    @EnvironmentObject private var groupChatService: GroupChatService
    @Environment(\.dismiss) private var dismiss
    /// Set once Accept or Reject runs, so neither runs twice (M7).
    @State private var answered = false
    @State private var showRejectConfirm = false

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
                // asks first, as a 1:1 request's Reject does (M7)
                Button(role: .destructive) {
                    guard !answered else { return }
                    showRejectConfirm = true
                } label: {
                    Text("Reject")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.bordered)
                Button {
                    guard !answered else { return }
                    answered = true
                    let groupId = invite.groupId
                    groupChatService.acceptGroupInvite(invite)
                    onAccepted(groupId)
                } label: {
                    Text("Accept")
                        .font(.headline)
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
            }
            .disabled(answered)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
        // a group's own note, not a 1:1 request's (audit 2026-12-10-5 L1)
        .panelQuestion("Reject this request?",
                       note: "You won't join this group. Your answer goes out as a small encrypted transaction.",
                       isPresented: $showRejectConfirm, choices: [
            .init(title: "Reject", icon: "hand.raised", isDestructive: true) {
                guard !answered else { return }
                answered = true
                groupChatService.rejectGroupInvite(invite)
                dismiss()
            },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ])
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
                Text("Message & Gift Requests")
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
            Image(systemName: "chevron.forward")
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
                                GroupInviteRequestView(invite: invite) { groupId in
                                    // as a 1:1 request's Accept: this sheet closes, the group opens in Chats (M7)
                                    dismiss()
                                    Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 450_000_000)
                                        // pending too: the group may land a moment after the join
                                        GroupChatService.shared.pendingGroupNavigation = groupId
                                        NotificationCenter.default.post(name: .openGroup, object: nil, userInfo: ["groupId": groupId])
                                    }
                                }
                            } label: {
                                GroupInviteRow(invite: invite)
                            }
                        }
                    }
                }
                Section {
                    ForEach(requests) { conversation in
                        NavigationLink {
                            // Accepted, it's an ordinary chat (owner, 2026-12-05): this sheet closes and the chat
                            // opens in Chats, as any other does.
                            ChatDetailView(contact: conversation.contact, startInPaymentMode: false)
                                .environment(\.requestAccepted) { address in
                                    dismiss()
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { KaChatLinkRouter.openChat(address: address) }
                                }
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
            .navigationTitle("Message & Gift Requests")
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

/// The list while a chat or another tab covers it: drawn again only when `revision` says so.
private struct CoveredListFreeze<Content: View>: View, Equatable {
    let isShown: Bool
    let revision: Int
    @ViewBuilder let content: () -> Content

    static func == (lhs: Self, rhs: Self) -> Bool { !lhs.isShown && !rhs.isShown && lhs.revision == rhs.revision }

    var body: some View { content() }
}

/// iOS's notification question, once per phone: asked by Chats, and by a wallet-only account's tabs, which have no Chats
/// (audit 2026-12-16 WO-1: it was never asked there, so nothing about a vault or a payment could show).
@MainActor
enum NotificationPermissionPrompt {
    static func askIfNeeded(_ settingsViewModel: SettingsViewModel) {
        guard !settingsViewModel.settings.notificationPermissionRequested else { return }
        // Mark as requested (will save even if user doesn't respond)
        settingsViewModel.settings.notificationPermissionRequested = true
        settingsViewModel.saveSettings()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            DispatchQueue.main.async {
                if !granted {
                    // User denied - disable notifications in settings
                    settingsViewModel.settings.notificationsEnabled = false
                    settingsViewModel.saveSettings()
                }
                AppLog.log("[Notifications] Permission %@", granted ? "granted" : "denied")
                // Push registration has been waiting on this answer, whichever it was.
                PushNotificationManager.shared.permissionPromptFinished()
            }
        }
    }
}
