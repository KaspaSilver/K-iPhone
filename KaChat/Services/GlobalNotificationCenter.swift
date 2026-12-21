import Combine
import Foundation
import SwiftUI
import UIKit

/// The wallet's half of Profile's bell: Kaspa arriving in one of your own addresses - the
/// chatting address or a spending address (fed by AddressActivityNotifier) - and tokens received;
/// and @mentions of you in public chats and groups (`recordMention`).
/// Not group chats (they keep their own unread counts in the Chats tab). Entries are
/// account-scoped, persisted, deduped by id, and capped; opening the list marks everything seen.
@MainActor
final class GlobalNotificationCenter: ObservableObject {
    static let shared = GlobalNotificationCenter()

    struct Entry: Identifiable, Codable, Equatable {
        enum Source: String, Codable {
            /// `kaposts`, `group` and `publicChat` are no longer recorded here (KaPosts activity has
            /// its own center, groups and rooms their own counts): kept only so a feed saved by an
            /// older build still decodes - `reload` drops those rows.
            case kaposts, group, wallet
            case publicChat = "broadcast"
            /// A .kachat name event (`KachatNamesNotifier`): renewal open, expired, lapsed, an
            /// offer, a sale. In the bell since 2026-11-27 (owner: "make sure no one misses it");
            /// `targetId` is the name, and a tap opens it.
            case kachat
            /// A token received (kUSDT); `targetId` is the token's id.
            case token
            /// Someone @'d you in a public chat or a group (owner, 2026-11-25: every mention is in
            /// the bell). `targetId` is "room:<name>|<txid>" or "group:<id>|<txid>".
            case mention

            var icon: String {
                switch self {
                case .kaposts: return "megaphone"
                case .group: return "person.3"
                case .publicChat: return "dot.radiowaves.left.and.right"
                case .wallet: return "arrow.down.circle"
                case .kachat: return "at"
                case .token: return "dollarsign.circle"
                case .mention: return "at"
                }
            }

            /// What the Profile bell lists.
            static let inBell: Set<Source> = [.wallet, .token, .mention, .kachat]
        }

        let id: String
        let source: Source
        let title: String
        let body: String
        let timestamp: Int64 // ms
        /// group id / address / name - what tapping the row should open.
        let targetId: String?
        /// When this phone recorded the row (ms), as opposed to `timestamp`, when it happened. A
        /// row found late (the catch-up, a block time, a backfill) is dated in the past, so
        /// counting unread by `timestamp` never counted it once the bell had been opened since
        /// (audit 2026-12-01-3 N8). Optional so rows saved by older builds still decode; they
        /// fall back to `timestamp`, as before.
        var recordedAt: Int64? = nil
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var lastSeenAt: Int64 = 0

    private let maxEntries = 100

    var unreadCount: Int {
        // by when the row arrived on this phone, not when it happened (audit 2026-12-01-3 N8)
        entries.filter { ($0.recordedAt ?? $0.timestamp) > lastSeenAt }.count
    }

    /// The account `entries` were loaded for. The feed is read and saved under this address, not
    /// whatever wallet is current at write time, so one account's rows never land under another's
    /// key. Empty while no one is signed in: nothing is shown and nothing is saved.
    private var loadedAddress = ""
    private var walletCancellable: AnyCancellable?
    private var backgroundCancellable: AnyCancellable?
    /// The coalesced save (`scheduleSave`): a room's backfill records many rows in a row, and
    /// encoding and writing the list for each one held the main thread (audit 2026-11-27 P9).
    private var pendingSave: Task<Void, Never>?
    /// Saved rows this build can't read, written back as they were (`SavedList`): one row an older or newer build wrote
    /// no longer empties the bell (audit 2026-12-20).
    private var unreadableEntries: [Data] = []

    private init() {
        loadedAddress = WalletManager.shared.currentWallet?.publicAddress ?? ""
        reload()
        // Log Out, sign-in, import and account switches all change `currentWallet`. Reloading only
        // at launch left the last account's rows in the bell, and the next account's first
        // notification saved them under its own key for good (as `KaPostsNotificationCenter`).
        // `@Published` fires before the value is stored, so the new address comes from the sink,
        // not from `WalletManager`.
        walletCancellable = WalletManager.shared.$currentWallet
            .map { $0?.publicAddress ?? "" }
            .removeDuplicates()
            .sink { [weak self] address in
                guard let self, address != self.loadedAddress else { return }
                // the leaving account's rows are saved under its own key first
                self.flushPendingSave()
                self.loadedAddress = address
                self.reload()
            }
        // A save still waiting goes out before the app can be suspended or closed.
        backgroundCancellable = Publishers.Merge(
            NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification),
            NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)
        )
        .sink { [weak self] _ in
            // posted on the main thread
            MainActor.assumeIsolated {
                guard let self else { return }
                self.flushPendingSave()
            }
        }
    }

    // MARK: - Persistence (account-scoped)

    private var entriesKey: String { "globalNotifCenter.entries.\(loadedAddress)" }
    private var seenKey: String { "globalNotifCenter.seenAt.\(loadedAddress)" }
    private var removedKey: String { "globalNotifCenter.removed.\(loadedAddress)" }
    private var mentionsClearedKey: String { "globalNotifCenter.mentionsCleared.\(loadedAddress)" }

    /// The newest mention Clear All took away (audit 2026-11-28 L8): a room's backfill of older
    /// mentions doesn't refill a cleared bell. Mentions only: a receive found late by the
    /// catch-up is still news.
    private var mentionsClearedThrough: Int64 = 0

    /// Rows the person deleted or cleared (owner, 2026-11-28), oldest first, newest 1,000 kept:
    /// `record` refuses them, so a room's mention backfill or a reminder can't bring one back.
    private var removedIdList: [String] = []
    private var removedIds: Set<String> = []
    private static let maxRemembered = 1000

    /// Delete Account: one wallet's feed, from this device (and from the bell, when it is the
    /// one showing, so nothing saves it back).
    static func removeAllData(forWalletAddress walletAddress: String) {
        UserDefaults.standard.removeObject(forKey: "globalNotifCenter.entries.\(walletAddress)")
        UserDefaults.standard.removeObject(forKey: "globalNotifCenter.entries.\(walletAddress)_unreadable")
        UserDefaults.standard.removeObject(forKey: "globalNotifCenter.seenAt.\(walletAddress)")
        UserDefaults.standard.removeObject(forKey: "globalNotifCenter.removed.\(walletAddress)")
        UserDefaults.standard.removeObject(forKey: "globalNotifCenter.mentionsCleared.\(walletAddress)")
        let center = shared
        if !walletAddress.isEmpty, center.loadedAddress == walletAddress {
            // a save still waiting would write the feed back
            center.pendingSave?.cancel()
            center.pendingSave = nil
            center.entries = []
            center.unreadableEntries = []
            center.lastSeenAt = 0
            center.removedIdList = []
            center.removedIds = []
            center.mentionsClearedThrough = 0
        }
    }

    /// Loads the active wallet's feed (account switches reload by themselves, see `init`).
    func reload() {
        guard !loadedAddress.isEmpty else {
            // signed out: the bell is empty, never the last account's
            entries = []
            unreadableEntries = []
            lastSeenAt = 0
            removedIdList = []
            removedIds = []
            mentionsClearedThrough = 0
            return
        }
        mentionsClearedThrough = (UserDefaults.standard.object(forKey: mentionsClearedKey) as? NSNumber)?.int64Value ?? 0
        removedIdList = UserDefaults.standard.stringArray(forKey: removedKey) ?? []
        removedIds = Set(removedIdList)
        unreadableEntries = []
        if let saved = SavedList.load(Entry.self, key: entriesKey) {
            let decoded = saved.items
            unreadableEntries = Array(saved.unreadable.prefix(maxEntries))
            // Wallet rows only (`inBell`). Group mentions carry their own counts in the Chats tab,
            // and KaPosts activity has its own center; anything an older build saved for those is
            // dropped here.
            // newest first: `record` inserts in place and relies on it
            let kept = decoded.filter { Entry.Source.inBell.contains($0.source) }
                .sorted { $0.timestamp > $1.timestamp }
            entries = kept
            if kept.count != decoded.count { persist() }
        } else {
            entries = []
        }
        lastSeenAt = (UserDefaults.standard.object(forKey: seenKey) as? NSNumber)?.int64Value ?? 0
    }

    private func persist() {
        pendingSave?.cancel()
        pendingSave = nil
        guard !loadedAddress.isEmpty else { return }
        SavedList.save(Array(entries.prefix(maxEntries)), keeping: unreadableEntries, key: entriesKey)
    }

    /// Saves within a second, once for any number of rows recorded meanwhile. The account it
    /// saves for can't change under it: an account switch flushes first (`init`).
    private func scheduleSave() {
        guard pendingSave == nil else { return }
        pendingSave = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.pendingSave = nil
            self.persist()
        }
    }

    private func flushPendingSave() {
        guard pendingSave != nil else { return }
        persist()
    }

    // MARK: - Feed mutations

    func record(id: String, source: Entry.Source, title: String, body: String, timestamp: Int64, targetId: String?) {
        // Only what the bell lists. Refused here rather than merely left uncalled.
        guard Entry.Source.inBell.contains(source) else { return }
        // no one signed in: there is no account to keep it for
        guard !loadedAddress.isEmpty else { return }
        guard !id.isEmpty, !removedIds.contains(id), !entries.contains(where: { $0.id == id }) else { return }
        if source == .mention, timestamp <= mentionsClearedThrough { return }
        // newest first by when it happened, so the trim drops the oldest, not whatever came in
        // first (audit 2026-11-27 M8: a room's backfill pushed out yesterday's rows). Put in its
        // place (ahead of rows with the same time, as the old insert-then-sort did) instead of
        // re-sorting the list for every row (P9).
        let index = entries.firstIndex { $0.timestamp <= timestamp } ?? entries.endIndex
        // older than everything in a full list: the trim would drop it at once
        guard index < maxEntries else { return }
        var updated = entries
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        updated.insert(Entry(id: id, source: source, title: title, body: body, timestamp: timestamp,
                             targetId: targetId, recordedAt: now), at: index)
        if updated.count > maxEntries { updated.removeLast(updated.count - maxEntries) }
        entries = updated
        scheduleSave()
    }

    /// Someone @'d you in a room or a group: a row in the bell (never a banner of its own; the
    /// room's or group's own rules decide that). One row per message.
    func recordMention(sender: String, place: String, preview: String, txId: String, blockTime: Int64, target: String) {
        let title = String(format: AppLocalization.string("%@ mentioned you in %@"), locale: AppLocalization.locale, sender, place)
        record(id: "mention-\(txId.lowercased())", source: .mention, title: title,
               body: preview, timestamp: blockTime, targetId: "\(target)|\(txId)")
    }

    /// A room message deleted by its sender: its mention row goes too (audit 2026-11-27 L10).
    func removeMention(txId: String) {
        let id = "mention-\(txId.lowercased())"
        guard entries.contains(where: { $0.id == id }) else { return }
        entries.removeAll { $0.id == id }
        scheduleSave()
    }

    func markAllSeen() {
        guard !loadedAddress.isEmpty else { return }
        lastSeenAt = Int64(Date().timeIntervalSince1970 * 1000)
        UserDefaults.standard.set(NSNumber(value: lastSeenAt), forKey: seenKey)
    }

    /// Swipe to delete in the bell (owner, 2026-11-28): gone for good on this phone.
    func remove(id: String) {
        guard !loadedAddress.isEmpty, entries.contains(where: { $0.id == id }) else { return }
        rememberRemoved([id])
        entries.removeAll { $0.id == id }
        persist()
    }

    /// The bell's Clear All of the rows it showed: rows held back while older Posts pages were
    /// still to come weren't seen, so they stay (audit 2026-11-29). The mention cut-off is set
    /// from the removed rows only.
    func remove(ids: [String]) {
        let ids = Set(ids)
        guard !loadedAddress.isEmpty, !ids.isEmpty else { return }
        let removed = entries.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        if let newestMention = removed.filter({ $0.source == .mention }).map(\.timestamp).max(),
           newestMention > mentionsClearedThrough {
            mentionsClearedThrough = newestMention
            UserDefaults.standard.set(NSNumber(value: newestMention), forKey: mentionsClearedKey)
        }
        rememberRemoved(removed.map(\.id))
        entries.removeAll { ids.contains($0.id) }
        pendingSave?.cancel()
        pendingSave = nil
        persist()
    }

    private func rememberRemoved(_ ids: [String]) {
        let fresh = ids.filter { !removedIds.contains($0) }
        guard !fresh.isEmpty else { return }
        removedIdList.append(contentsOf: fresh)
        if removedIdList.count > Self.maxRemembered {
            removedIdList.removeFirst(removedIdList.count - Self.maxRemembered)
        }
        removedIds = Set(removedIdList)
        UserDefaults.standard.set(removedIdList, forKey: removedKey)
    }

    // MARK: - Opening a row

    /// Routes a tapped row to its subject. The sheet has to close first (only one sheet presents
    /// at a time), so the pending target is staged now and the tab switch posted after the
    /// dismissal animation - the same two-step every notification tap uses.
    /// Called by the Notifications list behind Profile's bell (`KaPostsNotificationsView`).
    static func open(_ entry: GlobalNotificationCenter.Entry, dismiss: () -> Void) {
        let target = entry.targetId ?? ""
        switch entry.source {
        case .kaposts, .publicChat:
            // Not in the bell; `reload` drops their rows, so there is nothing to open.
            return
        case .kachat:
            // the name, on the Usernames tab, where Renew is (as the Wallet tab's banner opens it)
            guard !target.isEmpty else { return }
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                KachatDeepLink.pendingName = target
                PendingTabRoute.pending = .kachatNames
                NotificationCenter.default.post(name: .openKachatName, object: nil)
            }
        case .group:
            guard !target.isEmpty else { return }
            GroupChatService.shared.pendingGroupNavigation = target
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                NotificationCenter.default.post(
                    name: .openGroup,
                    object: nil,
                    userInfo: ["groupId": target]
                )
            }
        case .wallet:
            // A receipt opens the history of the address that got the Kaspa (chatting or
            // spending - MainTabView works out which), as a tapped banner does. Entries recorded
            // before receipts carried their address fall back to Wallet.
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                // a gift or invite someone opened: their chat, where Accept or Reject is (owner, 2026-12-07)
                let openedTx = ["gift-opened-", "invite-opened-"].first(where: { entry.id.hasPrefix($0) })
                    .map { String(entry.id.dropFirst($0.count)) }
                if target == GiftLinkWatch.bellTarget, let openedTx {
                    // its row may still be on its way (audit 2026-12-07-2 M1)
                    Task { @MainActor in
                        if await GiftLinkWatch.openOpenersChat(txId: openedTx, opener: nil) { return }
                        // an invite's is listed in Chats' Invites, not Kaspa Gifts (audit 2026-12-07-4 L4)
                        if entry.id.hasPrefix("invite-opened-") { InvitesRoute.open() } else { GiftsRoute.open() }
                    }
                } else if target == GiftLinkWatch.bellTarget {
                    // Wallet > Covenants > Kaspa Gifts (audit 2026-12-07-2 L14)
                    GiftsRoute.open()
                } else if target.hasPrefix(SlowSends.bellTarget) {
                    SlowSends.open(String(target.dropFirst(SlowSends.bellTarget.count)))
                } else if target == Covenants.bellTarget {
                    // a send on hold nobody started here (audit 2026-12-07-2 M7)
                    Covenants.open()
                }
                // Old Gift Requests rows (audit 2026-12-05-2 L8): Gift Requests live on Profile's
                // Referral Link now, so the row opens Profile, not Wallet (audit 2026-12-10-4 L6).
                else if target == GiftRequestManager.bellTarget {
                    PendingTabRoute.pending = .profile
                    NotificationCenter.default.post(name: .openHubSection, object: nil)
                } else if !target.isEmpty {
                    OwnAddressRoute.pending = target
                    NotificationCenter.default.post(name: .openOwnAddress, object: nil)
                } else {
                    NotificationCenter.default.post(name: .openProfile, object: nil)
                }
            }
        case .mention:
            let parts = target.split(separator: "|", maxSplits: 1).map(String.init)
            guard let place = parts.first else { return }
            let txId = parts.count > 1 ? parts[1] : ""
            dismiss()
            if place.hasPrefix("room:") {
                let room = String(place.dropFirst("room:".count))
                // the room opens at the message (`PublicChatJumpRoute`)
                if !txId.isEmpty { PublicChatJumpRoute.pending = (room, txId) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    NotificationCenter.default.post(name: .openPublicChat, object: nil, userInfo: ["channel": room])
                }
            } else if place.hasPrefix("group:") {
                let groupId = String(place.dropFirst("group:".count))
                GroupChatService.shared.pendingGroupNavigation = groupId
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    NotificationCenter.default.post(name: .openGroup, object: nil, userInfo: ["groupId": groupId])
                }
            }
        case .token:
            // the token's Manage screen, on the Wallet tab
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                TokenRoute.pending = target.isEmpty ? WalletToken.kusdt.id : target
                NotificationCenter.default.post(name: .openProfile, object: nil)
                NotificationCenter.default.post(name: .openToken, object: nil)
            }
        }
    }
}

// MARK: - Every notification, behind Profile's bell (owner's call, 2026-11-21)

/// A tapped notification that opens the Notifications screen (a KaPosts push naming no post), for
/// Profile's bell to take. Survives a cold start, where the post has no observer yet.
enum NotificationsRoute {
    static var pending = false
}

extension Notification.Name {
    /// Opens the Notifications screen behind Profile's bell.
    static let openAllNotifications = Notification.Name("KaChatOpenAllNotifications")
}

/// Profile's bell: the unseen count across KaPosts activity and the wallet's notifications.
struct AllNotificationsBadge {
    @MainActor static var count: Int {
        // Posts switched off (Settings > Appearance > Kaspa Hub): its activity doesn't count
        (KaPostsFeature.isEnabled ? KaPostsNotificationCenter.shared.unseenCount : 0)
            + GlobalNotificationCenter.shared.unreadCount
    }
}

/// Every notification in one list (owner's calls, 2026-11-21): KaPosts activity (likes, replies,
/// follows, tips...) and the wallet's (Kaspa and kUSDT received), newest first, no switch between
/// them. A sheet from Profile's bell: no back arrow and no settings gear; swipe down or Done closes it.
struct AllNotificationsView: View {
    /// A wallet-only account's tab: no Done, and what comes in while it's on screen is seen.
    var inDock = false

    var body: some View {
        KaPostsNotificationsView(inDock: inDock)
            // seeing the list is seeing them, both kinds
            .onAppear {
                KaPostsNotificationCenter.shared.markAllSeen()
                GlobalNotificationCenter.shared.markAllSeen()
            }
            .background { if inDock { SeenWhileShown() } }
    }
}

/// Marks notifications seen as they come in with their tab on screen.
private struct SeenWhileShown: View {
    @ObservedObject private var center = GlobalNotificationCenter.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var isShown = false

    var body: some View {
        Color.clear
            .onAppear { isShown = true }
            .onDisappear { isShown = false }
            .onChange(of: center.unreadCount) { _ in mark() }
            .onChange(of: scenePhase) { _ in mark() }
    }

    private func mark() {
        guard isShown, scenePhase == .active, center.unreadCount > 0 else { return }
        center.markAllSeen()
    }
}

/// The bell itself: top left on Profile, with a red count while anything is unseen.
struct AllNotificationsBell: View {
    let action: () -> Void
    @ObservedObject private var kaPostsCenter = KaPostsNotificationCenter.shared
    @ObservedObject private var walletCenter = GlobalNotificationCenter.shared

    var body: some View {
        // Posts switched off: its activity doesn't count (audit 2026-11-28 L13)
        let count = (KaPostsFeature.isEnabled ? kaPostsCenter.unseenCount : 0) + walletCenter.unreadCount
        Button(action: action) {
            Image(systemName: count > 0 ? "bell.badge" : "bell")
                .symbolRenderingMode(count > 0 ? .palette : .monochrome)
                .foregroundStyle(count > 0 ? Color.red : Color.accentColor, Color.accentColor)
        }
        .accessibilityLabel(Text("Notifications"))
        .accessibilityValue(count > 0 ? Text(verbatim: "\(count)") : Text(verbatim: ""))
        // Looking at Profile catches the count up, as X does when you look at its bell: with
        // push the poll is otherwise only every 5 minutes.
        .onAppear { KaPostsNotificationService.shared.pollForBell() }
    }
}

/// A public chat to open at one message (a mention in Profile's bell): the room's screen takes
/// it as it appears and scrolls to the message if it's loaded.
@MainActor
enum PublicChatJumpRoute {
    static var pending: (channel: String, txId: String)?
}
