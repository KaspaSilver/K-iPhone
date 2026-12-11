import SwiftUI
import UIKit
import Combine

/// Moves whenever a name a group row or bubble shows could read differently: a contact renamed
/// (the contacts list) or an Address Book name. The group memos
/// (`GroupChatRow.previewText`, `GroupMessageBubbleRow.displayContent`) put it in their keys
/// beside `identityRevision`, so a rename shows at once instead of when the row's text changes
/// (audit 2026-11-24 #10).
@MainActor
final class GroupDisplayNamesRevision {
    static let shared = GroupDisplayNamesRevision()

    private(set) var value = 0
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        ContactsManager.shared.$contacts
            .dropFirst()
            .sink { [weak self] _ in self?.value &+= 1 }
            .store(in: &cancellables)
        AddressBookManager.shared.$entries
            .dropFirst()
            .sink { [weak self] _ in self?.value &+= 1 }
            .store(in: &cancellables)
    }
}

/// A memo key's stamp of the text itself: an edit keeps the message id, and often its length
/// ("teh" -> "the"), so the id and byte count alone kept the old text (audit 2026-11-24 #10).
/// Text up to 16 KB (every editable message) is hashed whole. Past that it's a photo or voice
/// part, which can't be edited, and hashing tens of KB on every draw is what the memo is for
/// avoiding, so its ends stand in for it.
func groupMemoContentStamp(_ text: String) -> String {
    let count = text.utf8.count
    guard count > 16_384 else { return "\(count):\(text.hashValue)" }
    let utf8 = text.utf8
    var hasher = Hasher()
    hasher.combine(count)
    for byte in utf8.prefix(256) { hasher.combine(byte) }
    for byte in utf8.suffix(256) { hasher.combine(byte) }
    return "\(count):\(hasher.finalize())"
}

/// `.navigationDestination(item:)` (iOS 17+), for the same race-free pop as
/// `ChatDetailNavigationDestination` in ChatListView.swift; iOS 16 falls back to `isPresented:`.
struct GroupChatDetailNavigationDestination: ViewModifier {
    @Binding var selectedGroup: GroupChat?

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.navigationDestination(item: $selectedGroup) { group in
                // A fresh view per group (audit 2026-12-01-3 C3): group B's notification tapped
                // with A open swapped the item in place, so A's view kept its identity - its
                // `.task` (load, enter, mark read) never ran for B and A's draft was saved as B's.
                GroupChatDetailView(group: group, onDeleted: { selectedGroup = nil })
                    .id(group.id)
            }
        } else {
            content.navigationDestination(isPresented: Binding(
                get: { selectedGroup != nil },
                set: { isPresented in
                    if !isPresented {
                        selectedGroup = nil
                    }
                }
            )) {
                if let group = selectedGroup {
                    GroupChatDetailView(group: group, onDeleted: { selectedGroup = nil })
                        .id(group.id)
                } else {
                    EmptyView()
                }
            }
        }
    }
}

/// One group in the chat list for screens that don't work out its values themselves: it observes what the row shows and
/// hands it to `GroupChatRowContent`. The Chats list builds the content itself (`GroupChatRowValues.content`), so its
/// rows observe nothing (audit 2026-12-10-2 L13).
struct GroupChatRow: View {
    let group: GroupChat
    var dayStamp: Int = ConversationRowContent.todayStamp()
    @EnvironmentObject var groupChatService: GroupChatService
    @EnvironmentObject var contactsManager: ContactsManager
    @EnvironmentObject var walletManager: WalletManager

    var body: some View {
        GroupChatRowValues.content(for: group, service: groupChatService, contacts: contactsManager,
                                   myAddress: walletManager.currentWallet?.publicAddress, dayStamp: dayStamp)
            .equatable()
    }
}

/// Works out what a group's row shows, from the services, once per pass of whoever observes them (the Chats list).
@MainActor
enum GroupChatRowValues {
    static func content(for group: GroupChat, service: GroupChatService, contacts: ContactsManager,
                        myAddress: String?, dayStamp: Int) -> GroupChatRowContent {
        // Messages are stored oldest-first (loaded sorted, then appended), so the newest is the
        // last element. This used to be a `max` scan of the whole array - evaluated several times
        // per row body, on every one of the service's frequent publishes during a sync.
        let lastMessage = service.groupMessages[group.id]?.last
        let preview = reactionPreviewText(group: group, lastMessage: lastMessage, service: service, contacts: contacts,
                                          myAddress: myAddress)
            ?? lastMessage.map { previewText(for: $0, group: group, service: service, contacts: contacts) }
        return GroupChatRowContent(
            group: group,
            isSilenced: service.silentNotifications(for: group.id),
            lastMessageDate: lastMessage?.timestamp,
            preview: preview,
            unreadCount: service.unreadCount(for: group),
            dayStamp: dayStamp
        )
    }

    /// The last message's preview line, worked out once per message: for a photo or voice part
    /// the content is a JSON envelope of tens of KB that `previewText` used to decode on every
    /// draw of the row while the list scrolled. Names that land later move `identityRevision`.
    private static let previewMemo: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 500
        return cache
    }()

    private static func previewText(for message: GroupMessage, group: GroupChat, service: GroupChatService,
                                    contacts: ContactsManager) -> String {
        // an edited message reads with its newest text, as in the thread
        let message = service.editsByGroupId[group.id]?[message.txId]
            .map { message.replacingContent(MessageEditCodec.apply($0.text, to: message.content)) } ?? message
        let key = "\(group.id)|\(message.id.uuidString)|\(groupMemoContentStamp(message.content))|\(group.members.count)|\(KachatNamesRegistry.shared.identityRevision)|\(GroupDisplayNamesRevision.shared.value)|\(AppLocalization.locale.identifier)" as NSString
        // the language is in the key: a switch shows previews in the new one (audit 2026-12-10-3 L12)
        if let cached = previewMemo.object(forKey: key) { return cached as String }
        // Same resolution as `GroupChatDetailView.displayName(for:)`: the app's one rule (ContactsManager.displayName).
        let name: (String) -> String = { contacts.displayName(for: $0) }
        // a membership line ("<address> joined the group") reads as it does in the thread
        let text = message.senderAddress == GroupChatService.systemSender
            ? GroupSystemLine.display(message.content, name: name)
            : GroupMentionCodec.decodeForDisplay(LinkSafePreview.apply(to: MessageReplyCodec.previewText(for: message.content)),
                                                 members: group.members, resolveDisplayName: name)
        previewMemo.setObject(text as NSString, forKey: key)
        return text
    }

    /// The group's newest reaction and whether it's on your message, worked out once per change
    /// to the group's reactions or messages: the walk over every reaction ran on each pass of
    /// every row (audit 2026-11-27 C12). The line itself, with the reactor's current name, is
    /// still made on each pass. Boxed so "no reaction" is remembered too.
    private final class NewestReactionBox {
        let snapshot: GroupStore.ReactionSnapshot?
        let targetIsMine: Bool
        init(_ snapshot: GroupStore.ReactionSnapshot?, targetIsMine: Bool) {
            self.snapshot = snapshot
            self.targetIsMine = targetIsMine
        }
    }
    private static let newestReactionMemo: NSCache<NSString, NewestReactionBox> = {
        let cache = NSCache<NSString, NewestReactionBox>()
        cache.countLimit = 500
        return cache
    }()

    private static func newestReaction(group: GroupChat, service: GroupChatService) -> NewestReactionBox {
        let messages = service.groupMessages[group.id]
        let key = "\(group.id)|\(service.reactionsRevision)|\(messages?.count ?? 0)|\(messages?.last?.id.uuidString ?? "-")" as NSString
        if let cached = newestReactionMemo.object(forKey: key) { return cached }
        let box = computeNewestReaction(group: group, service: service)
        newestReactionMemo.setObject(box, forKey: key)
        return box
    }

    private static func computeNewestReaction(group: GroupChat, service: GroupChatService) -> NewestReactionBox {
        guard let byTarget = service.reactionsByGroupId[group.id], !byTarget.isEmpty else {
            return NewestReactionBox(nil, targetIsMine: false)
        }
        // Pick the newest reaction purely from the reaction snapshots, then resolve its target
        // once. Resolving inside the loop meant a linear search of the group's whole message
        // array for every reaction target that briefly held the lead.
        var newestSnapshot: (snapshot: GroupStore.ReactionSnapshot, targetTxId: String)?
        for (targetTxId, snapshots) in byTarget {
            guard let candidate = snapshots.max(by: { $0.blockTime < $1.blockTime }) else { continue }
            if newestSnapshot == nil || candidate.blockTime > newestSnapshot!.snapshot.blockTime {
                newestSnapshot = (candidate, targetTxId)
            }
        }
        guard let newestSnapshot else { return NewestReactionBox(nil, targetIsMine: false) }
        let targetIsMine = service.groupMessages[group.id]?
            .first(where: { $0.txId == newestSnapshot.targetTxId })?.isOutgoing == true
        return NewestReactionBox(newestSnapshot.snapshot, targetIsMine: targetIsMine)
    }

    /// Group mirror of ConversationRow.reactionPreviewText: a reaction newer than the last
    /// message becomes the row's preview ("Alice reacted to a message") - reactions never
    /// become messages (they render as a corner pill), so without this the row would keep
    /// showing an older message as if nothing happened. `nil` when the newest activity is a
    /// regular message.
    private static func reactionPreviewText(group: GroupChat, lastMessage: GroupMessage?, service: GroupChatService,
                                            contacts: ContactsManager, myAddress: String?) -> String? {
        let found = newestReaction(group: group, service: service)
        guard let snapshot = found.snapshot else { return nil }
        let newest = (snapshot: snapshot, targetIsMine: found.targetIsMine)
        // Same rule as 1:1 (ConversationRow.reactionPreviewText): chain time on both sides, a
        // message not in a block yet or within a second of the reaction wins.
        if let lastMessage {
            guard lastMessage.blockTime > 0 else { return nil }
            let lastMs = max(Int64(lastMessage.blockTime), Int64(lastMessage.timestamp.timeIntervalSince1970 * 1000))
            if lastMs + 1000 >= Int64(newest.snapshot.blockTime) { return nil }
        }
        // Shown as Text(String), which skips the lookup: localized here (audit 2026-11-24 #33).
        if newest.snapshot.reactorAddress == myAddress {
            return AppLocalization.string(newest.targetIsMine ? "You reacted to your message" : "You reacted to a message")
        }
        let name = contacts.displayName(for: newest.snapshot.reactorAddress)
        return String(format: AppLocalization.string(newest.targetIsMine ? "%@ reacted to your message" : "%@ reacted to a message"), name)
    }
}

/// One group in the chat list, from values only, as `ConversationRowContent` (audit 2026-12-10-2 L13): it observes
/// nothing, so a publish from the group service compares rows instead of redrawing every one.
struct GroupChatRowContent: View, Equatable {
    let group: GroupChat
    let isSilenced: Bool
    let lastMessageDate: Date?
    /// The reaction or last message line; nil when the group has neither.
    let preview: String?
    let unreadCount: Int
    /// The day and language the row's text was made for, as `ConversationRowContent`'s.
    var dayStamp: Int = ConversationRowContent.todayStamp()
    var localeId: String = AppLocalization.locale.identifier

    var body: some View {
        HStack(spacing: 12) {
            GroupAvatar(group: group, size: 50)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(group.name)
                        .font(.headline)
                        .lineLimit(1)
                    // Silenced: no banner from this group, mentioned or not.
                    if isSilenced {
                        SilencedPill()
                    }

                    Spacer()

                    if let lastMessageDate {
                        Text(formatDate(lastMessageDate))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                HStack {
                    if let preview {
                        Text(preview)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("\(group.members.count) member\(pluralS(group.members.count))")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .italic()
                    }

                    Spacer()

                    if unreadCount > 0 {
                        Text("\(unreadCount)")
                            .font(.caption2)
                            .fontWeight(.bold)
                            .foregroundColor(.black) // black on the accent (audit 2026-12-10-6 UI3)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor)
                            .clipShape(Capsule())
                            .accessibilityLabel(String(format: AppLocalization.string("%lld unread"), Int64(unreadCount)))  // (audit 2026-12-10-3 L11)
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func formatDate(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return SharedFormatting.chatTime.string(from: date)
        } else if calendar.isDateInYesterday(date) {
            // translated, as the Chats rows' (audit 2026-12-10-2 L13)
            return AppLocalization.string("Yesterday")
        } else {
            return SharedFormatting.chatDay.string(from: date)
        }
    }
}

/// A group's photo in a circle, or the group symbol when it has none - its chat list row and
/// its pinned circle.
struct GroupAvatar: View {
    let group: GroupChat
    let size: CGFloat
    @EnvironmentObject var groupChatService: GroupChatService

    /// Decoded group photos, keyed on the group id, the pixel size, the hex length and the payload's tail:
    /// hex-decoding and then JPEG-decoding the photo on every body pass made each row pay for
    /// the whole image on every list refresh. A photo change always changes the hex payload
    /// (and almost always its length), so a stale entry could only survive a same-length
    /// replacement whose final bytes also match - and hashing only the tail keeps the key
    /// itself cheap for a payload that can run to hundreds of kilobytes.
    private static let groupPhotoCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 64
        return cache
    }()

    /// Group ids whose photo didn't decode, under the same key, so a bad one isn't retried per pass.
    private static let failedGroupPhotos = NSCache<NSString, NSNumber>()

    /// An admin-set group photo (`gctl_photo`, anyone in the group can set the bytes), decoded
    /// through `ImageDownsampler` at `maxPixelSize`, never at full size: a few KB can declare a
    /// gigabyte of pixels. Shared with the group's title chip and info header.
    static func decodedGroupPhoto(groupId: String, hex: String, maxPixelSize: Int) -> UIImage? {
        // utf8.count, not count: a character count walks the whole photo's hex on every draw
        let cacheKey = "\(groupId)|\(maxPixelSize)|\(hex.utf8.count)|\(hex.suffix(256).hashValue)" as NSString
        if let cached = groupPhotoCache.object(forKey: cacheKey) {
            return cached
        }
        guard failedGroupPhotos.object(forKey: cacheKey) == nil else { return nil }
        guard let data = Data(hexString: hex),
              let image = ImageDownsampler.image(from: data, maxPixelSize: maxPixelSize) else {
            failedGroupPhotos.setObject(NSNumber(value: true), forKey: cacheKey)
            return nil
        }
        groupPhotoCache.setObject(image, forKey: cacheKey)
        return image
    }

    private var groupPhotoImage: UIImage? {
        guard let hex = groupChatService.groupPhotos[group.id] else { return nil }
        return Self.decodedGroupPhoto(groupId: group.id, hex: hex, maxPixelSize: Int((size * 3).rounded(.up)))
    }

    var body: some View {
        if let img = groupPhotoImage {
            Image(uiImage: img)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
        } else {
            Circle()
                .fill(Color.accentColor.opacity(0.2))
                .frame(width: size, height: size)
                .overlay(
                    Image(systemName: "person.3.fill")
                        .font(.scaled(size: size * 0.36))
                        .foregroundColor(.accentColor)
                )
        }
    }
}
