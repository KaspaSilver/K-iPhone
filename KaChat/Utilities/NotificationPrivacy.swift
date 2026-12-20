import Foundation
import UserNotifications

/// Settings > Notifications > Show in Notifications (owner, 2026-12-19): how much of a notification the phone keeps. Push
/// content reaches the phone sealed either way (neither Apple nor the indexer reads it); this is about the lock screen, the
/// notification history iOS keeps outside K, and what reads it on the phone. One rule for the push extension and every
/// notification K posts itself, so nothing shows more than the setting says. In both targets (app and extension).
enum NotificationPreview: String, CaseIterable {
    /// Who it's from and what it says.
    case nameAndMessage = "full"
    /// Who it's from (and the group or room), never what it says. The default.
    case nameOnly = "name"
    /// Only that K has something: "K", "New message".
    case nothing = "none"

    /// The setting's labels, as Settings shows them (localized there).
    var label: String {
        switch self {
        case .nameAndMessage: return "Name and Message"
        case .nameOnly: return "Name Only"
        case .nothing: return "Nothing"
        }
    }
}

enum NotificationPrivacy {
    /// In the App Group, so the push extension reads the same choice.
    static let key = "shared_notification_preview"
    private static let groupId = "group.com.kachat.app"

    static var current: NotificationPreview {
        UserDefaults(suiteName: groupId)?.string(forKey: key).flatMap(NotificationPreview.init(rawValue:)) ?? .nameOnly
    }

    static func set(_ value: NotificationPreview) {
        UserDefaults(suiteName: groupId)?.set(value.rawValue, forKey: key)
    }

    /// Whether a notification is a message (a chat, a group, a room, a request), from its thread or its sender: those say
    /// "New message", everything else "New notification".
    static func isMessage(_ content: UNNotificationContent, hasSender: Bool) -> Bool {
        if hasSender { return true }
        let thread = content.threadIdentifier
        if thread.hasPrefix("kaspa:") || thread.hasPrefix("kaspatest:") { return true }
        if thread.hasPrefix("group") || thread.hasPrefix("broadcast:") { return true }
        return ["message_requests", "gift-requests"].contains(thread)
    }

    /// `content` as the setting allows. `newMessage` / `newNotification`: the generic lines, localized by the caller (the
    /// app and the extension each have their own strings). Nothing else (sound, thread, what a tap opens) changes.
    static func applied(_ content: UNNotificationContent, hasSender: Bool = false, newMessage: String,
                        newNotification: String) -> UNNotificationContent {
        let preview = current
        // nothing to hide: an empty notification (switched off) stays as it is
        guard preview != .nameAndMessage, !(content.title.isEmpty && content.body.isEmpty),
              let copy = content.mutableCopy() as? UNMutableNotificationContent else { return content }
        let generic = isMessage(content, hasSender: hasSender) ? newMessage : newNotification
        switch preview {
        case .nameAndMessage:
            break
        case .nameOnly:
            // the title is who (or what) it's from, the subtitle the group or room a sender is in
            copy.body = generic
        case .nothing:
            copy.title = "K"
            copy.subtitle = ""
            copy.body = generic
        }
        copy.summaryArgument = ""
        return copy
    }

    /// Whether a sender's name and picture may be shown in the notification's own style (a communication notification).
    static var showsSender: Bool { current != .nothing }
}
