import SwiftUI
import CoreData

/// Searching the words of every message on this phone (owner, 2026-12-25: "like iMessage it actually shows messages so you
/// can click and go right to it"): private chats, groups, public chats and bots. Chats' list shows the hits under the chats
/// that match by name, and a tap opens the chat at that message (`MessageJumpRoute`).
///
/// Messages are encrypted in the store, so there's nothing for SQLite to look through: the first search of a session reads
/// and decrypts them once, off the main thread, and each letter typed after that only looks through what was read. It's let
/// go of when the field is emptied, and read again only once something in a store has changed (audit 2026-12-26 M5).
struct MessageHit: Identifiable, Equatable {
    enum Place: Hashable {
        case chat(String), group(String), room(String), bot(String)

        /// Two messages of one place never share a transaction; two places can.
        var key: String {
            switch self {
            case .chat(let address): return "c:\(address)"
            case .group(let id): return "g:\(id)"
            case .room(let name): return "r:\(name)"
            case .bot(let address): return "b:\(address)"
            }
        }
    }

    let place: Place
    let txId: String
    let senderAddress: String?
    let isOutgoing: Bool
    let date: Date
    /// The words around the first match, every match marked.
    let snippet: AttributedString

    var id: String { "\(place.key)|\(txId)" }
}

/// One message as search reads it.
struct SearchableMessage {
    let place: MessageHit.Place
    let txId: String
    let senderAddress: String?
    let isOutgoing: Bool
    let date: Date
    let text: String

    /// A photo's or voice note's content is a blob of many KB; nobody's words are.
    static let maxStoredBytes = 24_000

    /// The words a message shows, or nil when it has none: a photo, a voice note, a game's move, a placeholder.
    static func words(in content: String) -> String? {
        guard !content.isEmpty, content.utf8.count <= maxStoredBytes, !ChatMessage.isHiddenPlaceholder(content) else { return nil }
        let text = MessageReplyCodec.unwrappedText(content).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !(text.hasPrefix("{") && text.contains("\"type\"")) else { return nil }
        // a gift or invite link is what opens it, so it's never spelled out in a list
        return KaspaGiftLink.preview(of: text) ?? text
    }
}

@MainActor
final class MessageSearch: ObservableObject {
    @Published private(set) var hits: [MessageHit] = []
    /// The messages are being read for the first search, with nothing to show yet.
    @Published private(set) var isReading = false

    /// Newest first; a letter alone can match everything.
    nonisolated private static let maxHits = 300
    /// What was read is used at least this long, so a busy moment doesn't read everything on every letter; after it,
    /// again once a message arrived or changed.
    private static let freshFor: TimeInterval = 20
    /// Read again after this whatever happened: a clear-out of old messages isn't announced as a save.
    private static let oldAfter: TimeInterval = 600

    private var messages: [SearchableMessage]?
    private var readAt = Date.distantPast
    /// A store saved a message, edit or deletion since the read began.
    private var isStale = false
    private var saves: NSObjectProtocol?

    init() {
        saves = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { [weak self] note in
            guard Self.changesMessages(note) else { return }
            Task { @MainActor [weak self] in self?.isStale = true }
        }
    }

    deinit { if let saves { NotificationCenter.default.removeObserver(saves) } }

    /// Read on the thread that saved, names only: read marks, cursors and reactions aren't words.
    nonisolated private static func changesMessages(_ note: Notification) -> Bool {
        for key in [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey] {
            guard let objects = note.userInfo?[key] as? Set<NSManagedObject> else { continue }
            if objects.contains(where: { object in
                guard let name = object.entity.name else { return false }
                return name.hasSuffix("Message") || name.hasSuffix("Edit")
            }) { return true }
        }
        return false
    }
    private var readTask: Task<[SearchableMessage], Never>?
    private var searchTask: Task<Void, Never>?

    /// `isShown` says which places the list's filter shows.
    func search(_ query: String, among isShown: @escaping (MessageHit.Place) -> Bool) {
        searchTask?.cancel()
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else {
            close()
            return
        }
        searchTask = Task { [weak self] in
            // a word typed fast is looked for once
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self, !Task.isCancelled else { return }
            if self.messages == nil { self.isReading = true }
            let all = await self.allMessages()
            guard !Task.isCancelled else { return }
            // which of them the filter shows, asked here once per place rather than per message
            let shown = Set(Set(all.map(\.place)).filter(isShown))
            // deleted here since the read: not listed while it's reused
            let deleted = DeletedMessageLog.all(.chat).union(DeletedMessageLog.all(.group))
            let looking = Task.detached(priority: .userInitiated) { Self.find(words, in: all, shown: shown, deleted: deleted) }
            let found = await withTaskCancellationHandler { await looking.value } onCancel: { looking.cancel() }
            guard !Task.isCancelled else { return }
            self.isReading = false
            if found != self.hits { self.hits = found }
        }
    }

    /// The field emptied, or another account: nothing read stays in memory.
    func close() {
        searchTask?.cancel()
        readTask?.cancel()
        readTask = nil
        messages = nil
        readAt = .distantPast
        if !hits.isEmpty { hits = [] }
        isReading = false
    }

    private func allMessages() async -> [SearchableMessage] {
        if let messages, Date().timeIntervalSince(readAt) < (isStale ? Self.freshFor : Self.oldAfter) { return messages }
        if let readTask { return await readTask.value }
        isStale = false
        let task = Task { await Self.readEverything() }
        readTask = task
        let read = await task.value
        guard readTask == task else { return read }
        readTask = nil
        messages = read
        readAt = Date()
        return read
    }

    private static func readEverything() async -> [SearchableMessage] {
        async let chats = ChatService.shared.searchableMessages()
        async let groups = GroupChatService.shared.searchableMessages()
        async let rooms = PublicChatService.shared.searchableMessages()
        let all = await [chats, groups, rooms]
        return await Task.detached(priority: .userInitiated) {
            all.joined().sorted { $0.date > $1.date }
        }.value
    }

    nonisolated private static let matching: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    /// Every word typed has to be in the message, anywhere, whatever the case or accents.
    nonisolated private static func find(_ words: [String], in messages: [SearchableMessage], shown: Set<MessageHit.Place>,
                                         deleted: Set<String>) -> [MessageHit] {
        var found: [MessageHit] = []
        var seen = Set<String>()
        for (index, message) in messages.enumerated() {
            if index % 256 == 0, Task.isCancelled { return [] }
            guard shown.contains(message.place), !deleted.contains(message.txId),
                  words.allSatisfy({ message.text.range(of: $0, options: matching) != nil }) else { continue }
            let hit = MessageHit(place: message.place, txId: message.txId, senderAddress: message.senderAddress,
                                 isOutgoing: message.isOutgoing, date: message.date, snippet: snippet(of: message.text, words: words))
            guard seen.insert(hit.id).inserted else { continue }
            found.append(hit)
            if found.count == maxHits { break }
        }
        return found
    }

    /// The first match with a few words before it, on one line of text, so a long message shows why it was found.
    nonisolated private static func snippet(of text: String, words: [String]) -> AttributedString {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        let first = words.compactMap { flat.range(of: $0, options: matching)?.lowerBound }.min() ?? flat.startIndex
        var start = flat.startIndex
        if flat.distance(from: flat.startIndex, to: first) > 32 {
            let near = flat.index(first, offsetBy: -24)
            // from the start of a word, when there is one before the match
            start = flat[near..<first].firstIndex(where: \.isWhitespace).map { flat.index(after: $0) } ?? near
        }
        let end = flat.index(start, offsetBy: 180, limitedBy: flat.endIndex) ?? flat.endIndex
        let shown = (start > flat.startIndex ? "…" : "") + flat[start..<end] + (end < flat.endIndex ? "…" : "")
        var result = AttributedString(shown)
        for word in words {
            var from = shown.startIndex
            while from < shown.endIndex, let range = shown.range(of: word, options: matching, range: from..<shown.endIndex), !range.isEmpty {
                if let marked = Range(range, in: result) {
                    result[marked].foregroundColor = .accentColor
                    result[marked].inlinePresentationIntent = .stronglyEmphasized
                }
                from = range.upperBound
            }
        }
        return result
    }
}

// MARK: - Going to the message

/// The message a tapped search result opens its chat at. The chat's screen takes it as it appears, or at once if it's
/// already up (the iPad's split view), and scrolls there once the message is loaded.
@MainActor
enum MessageJumpRoute {
    static let changed = Notification.Name("messageJumpRouteChanged")
    private static var pending: (place: MessageHit.Place, txId: String, at: Date)?

    static func set(_ hit: MessageHit) {
        pending = (hit.place, hit.txId, Date())
        // a screen already showing this chat; one being opened takes it as it appears
        DispatchQueue.main.async { NotificationCenter.default.post(name: changed, object: nil) }
    }

    /// The message to go to, once, for the chat whose screen asks.
    static func take(_ isHere: (MessageHit.Place) -> Bool) -> String? {
        guard let route = pending, isHere(route.place) else { return nil }
        pending = nil
        // a chat that never opened must not scroll the next one opened much later
        return Date().timeIntervalSince(route.at) < 10 ? route.txId : nil
    }
}

/// Takes the route for the chat this is on. `go` loads the message and scrolls to it; it's given up when the chat closes.
struct TakesMessageJump: ViewModifier {
    let isHere: (MessageHit.Place) -> Bool
    let go: @MainActor (String) async -> Void
    @State private var jump: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onAppear { take() }
            .onReceive(NotificationCenter.default.publisher(for: MessageJumpRoute.changed)) { _ in take() }
            .onDisappear { jump?.cancel() }
    }

    private func take() {
        guard let txId = MessageJumpRoute.take(isHere) else { return }
        jump?.cancel()
        jump = Task { await go(txId) }
    }

    /// Waits until `isReady`, `seconds` at most; false when it never was, or the chat closed.
    @MainActor
    static func wait(_ seconds: Double, until isReady: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !Task.isCancelled {
            if isReady() { return true }
            guard Date() < end else { return false }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return false
    }
}

// MARK: - A result's row

/// A value row, as the list's others: who and where are worked out by the list.
struct MessageHitRow: View, Equatable {
    enum Picture: Equatable {
        case person(String), group(GroupChat), room, bot(String)
    }

    let hit: MessageHit
    let picture: Picture
    /// The chat it's in.
    let title: String
    /// Who wrote it, where that isn't the title: "You", or a member's name.
    let sender: String?
    var dayStamp: Int = ConversationRowContent.todayStamp()
    var localeId: String = AppLocalization.locale.identifier

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            avatar
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(verbatim: title)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer()
                    Text(verbatim: dateText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Text(line)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var line: AttributedString {
        guard let sender else { return hit.snippet }
        return AttributedString(sender + ": ") + hit.snippet
    }

    private var dateText: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(hit.date) { return SharedFormatting.chatTime.string(from: hit.date) }
        if calendar.isDateInYesterday(hit.date) { return AppLocalization.string("Yesterday") }
        return SharedFormatting.chatDayLabel(hit.date)
    }

    @ViewBuilder
    private var avatar: some View {
        switch picture {
        case .person(let address):
            KNSAvatarView(avatarURLString: nil, fallbackText: title, size: 44, contactAddress: address)
        case .group(let group):
            GroupAvatar(group: group, size: 44)
        case .bot(let image):
            BotAvatar(systemImage: image, size: 44)
        case .room:
            Circle()
                .fill(Color.accentColor.opacity(0.2))
                .frame(width: 44, height: 44)
                .overlay(
                    Text(verbatim: "#")
                        .font(.scaled(size: 21, weight: .bold, design: .rounded))
                        .foregroundColor(.accentColor)
                )
        }
    }
}
