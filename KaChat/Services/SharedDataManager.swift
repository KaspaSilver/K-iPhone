import Foundation

/// Manages shared data between main app and notification extension via App Group
/// Both targets must have the same App Group entitlement configured
final class SharedDataManager {

    // MARK: - Constants

    static let appGroupIdentifier = "group.com.kachat.app"

    private static var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: appGroupIdentifier)
    }

    private static var sharedContainerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
    }

    static func sharedDefaultsValue(forKey key: String) -> Any? {
        sharedDefaults?.object(forKey: key)
    }

    /// Writes only a value that differs from what's there: these syncs run on every activation,
    /// and an App Group write is a plist rewrite the extension's process sees too (audit
    /// 2026-11-27 B3). Nil removes the key.
    private static func setIfChanged(_ value: Any?, forKey key: String) {
        guard let defaults = sharedDefaults else { return }
        let current = defaults.object(forKey: key)
        if let value {
            if let current = current as? NSObject, current.isEqual(value) { return }
            defaults.set(value, forKey: key)
        } else if current != nil {
            defaults.removeObject(forKey: key)
        }
    }

    // MARK: - Keys

    private enum Keys {
        static let contacts = "shared_contacts"
        /// The wallet `contacts` was written for. The blob itself is a single key holding
        /// whichever account synced last, so without a stamp the extension has no way to tell
        /// that the list in front of it belongs to a different account than the one now signed
        /// in - and would name a push using an alias from the wrong account.
        static let contactsWallet = "shared_contacts_wallet"
        static let groups = "shared_groups"
        static let handledGroupInvites = "handled_group_invites"
        static let sharedSecrets = "shared_secrets"
        static let pendingMessages = "pending_messages"
        static let storedMessages = "stored_messages"
        static let outboundShares = "outbound_shares"
        static let recentConversations = "kachat_recent_conversations"
        static let privateKeyAvailable = "private_key_available"
        static let walletAddress = "wallet_address"
        static let unreadCount = "shared_unread_count"
        static let incomingNotificationSoundEnabled = "incoming_notification_sound_enabled"
        static let incomingNotificationVibrationEnabled = "incoming_notification_vibration_enabled"
        /// Mirror of `AppSettings.verboseAPILogging` for the Notification Service Extension,
        /// which cannot read standard UserDefaults. Gates the NSE's push-payload debug residue
        /// (`storeLastPushDebug` + the payload-prefix os_log line). Absent key = off.
        static let verboseAPILogging = "shared_verbose_api_logging"
        static let groupMentionsOnlyNotifications = "shared_group_mentions_only"
        static let groupSilentNotifications = "shared_group_silent"
        /// Settings > Notifications's six notification switches, `[kind: Bool]` with kinds "likes",
        /// "dislikes", "comments", "reposts", "follows", "mentions": the extension silences a
        /// `kaposts` push whose kind is switched off, even when the push service sent it (an older
        /// registration, a server that ignores a switch). KaPost is back since 2026-11-21; this
        /// was only ever removed while it was gone (audit 2026-11-24 notifications).
        static let kaPostsNotificationKinds = "shared_kaposts_notify_kinds"
        /// Mirror of `AppSettings.notificationMode != .disabled` (Settings > Notifications > Push
        /// Notifications): off, the extension shows nothing at all, whatever the push. A failed
        /// unregister, or a push already in flight, would otherwise still ring
        /// (audit 2026-11-24 notifications). Absent = on (an older app never wrote it).
        static let notificationsEnabled = "shared_notifications_enabled"
        /// Mirror of `AppSettings.kaspaRestAPIURL` for the Notification Service Extension. A
        /// push for anything over 3.5KB carries no encrypted payload (see PUSH_NOTIFICATIONS.md),
        /// so the extension reads the message off chain itself to say what it is - and it needs
        /// to know which explorer API to ask, including on testnet or a custom host.
        static let kaspaRestAPIURL = "shared_kaspa_rest_api_url"
        /// Whether pushes come from K's own push server: only then does the notification extension
        /// name a 1:1 message's sender, which it can't check (audit 2026-12-10-6 S1).
        static let pushServerIsBuiltIn = "shared_push_server_is_builtin"
        static let groupOwnTxIds = "shared_group_own_txids"
        static let ownPrimaryKNSDomain = "shared_own_kns_domain"
        // Message Requests (NO_HANDSHAKE_MESSAGING.md), for the notification extension.
        static let chatRequestAddresses = "chat_request_addresses"
        static let chatBlockedAddresses = "chat_blocked_addresses"
        static let chatRequestsWallet = "chat_requests_wallet"
        /// The language picked in K (Settings > Appearance > Language), as its `.lproj` code
        /// ("de", "zh-Hans"); absent = the phone's language. The extensions run in their own
        /// processes and can't read the app's `AppleLanguages`, so pushes and the share sheet
        /// followed the phone instead (audit 2026-12-01 M11).
        static let appLanguage = "shared_app_language"
        /// Settings > Appearance > Theme ("system", "light", "dark"), for the share sheet (owner, 2026-12-10).
        static let appAppearance = "shared_app_appearance"
    }

    /// Copies the language picked in K for the notification and share extensions (nil: follow
    /// the phone).
    static func syncAppLanguageForExtensions(_ code: String?) {
        setIfChanged(code, forKey: Keys.appLanguage)
    }

    // MARK: - Message Requests

    /// Who is a pending Message Request and who is blocked, lowercased, for the notification
    /// extension: a request's later messages, and anything from a blocked address, stay silent.
    /// Stamped with the wallet, written after the lists (same rule as the contacts).
    @MainActor
    static func syncChatRequestsForExtension(requests: [String], blocked: [String]) {
        // written only when changed: this runs on every settle (audit 2026-12-20)
        setIfChanged(requests.map { $0.lowercased() }, forKey: Keys.chatRequestAddresses)
        setIfChanged(blocked.map { $0.lowercased() }, forKey: Keys.chatBlockedAddresses)
        setIfChanged(WalletManager.shared.currentWallet?.publicAddress, forKey: Keys.chatRequestsWallet)
        // An Accept (or a chat turned Private) changes a contact's `accepted` in the shared list:
        // re-sync it then, not on every call (this runs on every conversations change).
        let accepted = acceptedChatAddresses()
        if accepted != lastSharedAcceptedChats {
            lastSharedAcceptedChats = accepted
            syncContactsForExtension()
        }
    }

    /// The accepted set the contacts were last shared with, so `syncChatRequestsForExtension`
    /// re-syncs them only when it moved.
    @MainActor private static var lastSharedAcceptedChats: Set<String> = []

    // MARK: - Contact Sync

    /// Sync contacts from ContactsManager to shared container for notification extension
    @MainActor
    static func syncContactsForExtension() {
        let ownAddress = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        let acceptedChats = acceptedChatAddresses()
        // none to share to or name a chat by on a wallet-only account
        let contacts = (WalletOnly.isOn ? [] : ContactsManager.shared.contacts).map { contact in
            SharedContact(
                address: contact.address,
                // Who they are in the app: a name you gave them (chat or Address Book), else their
                // .kachat name, else the short address - so a push from someone with a .kachat
                // name says it, not their address.
                alias: extensionAlias(for: contact, ownAddress: ownAddress),
                notificationModeOverride: contact.notificationModeOverride,
                accepted: isAcceptedForExtension(contact, ownAddress: ownAddress, acceptedChats: acceptedChats),
                incomingAliases: ChatService.shared.incomingAliases(for: contact.address).sorted()
            )
        }

        guard let data = try? JSONEncoder().encode(contacts) else {
            AppLog.log("[SharedData] Failed to encode contacts")
            return
        }

        // Every activation runs this: an unchanged list isn't written again.
        if sharedDefaults?.data(forKey: Keys.contacts) == data,
           sharedDefaults?.string(forKey: Keys.contactsWallet) == WalletManager.shared.currentWallet?.publicAddress {
            syncIdentityNamesForExtension()
            return
        }
        sharedDefaults?.set(data, forKey: Keys.contacts)
        // Stamped with the wallet these belong to, written AFTER the list so a reader can never
        // see a new stamp over an old list.
        sharedDefaults?.set(WalletManager.shared.currentWallet?.publicAddress, forKey: Keys.contactsWallet)
        AppLog.log("[SharedData] Synced %d contacts to shared container", contacts.count)
        syncIdentityNamesForExtension()
    }

    /// Whether a 1:1 push from this contact is an ordinary chat for the extension, as
    /// `ChatService.isMessageRequest` decides it in the app: added on purpose, written to, or
    /// accepted (Accept, a Private chat, or a chat from before Message Requests). A contact made
    /// by looking at someone (a group member, a room member's User Info, a profile link) is not,
    /// so their first message goes through Who Can Message You? and Message Requests like any
    /// stranger's (audit 2026-12-01 M6).
    @MainActor
    private static func isAcceptedForExtension(_ contact: Contact, ownAddress: String?, acceptedChats: Set<String>) -> Bool {
        if !contact.isAutoAdded || contact.hasSentOutgoingMessage { return true }
        let key = contact.address.lowercased()
        return key == ownAddress || acceptedChats.contains(key)
    }

    /// The signed-in account's chats that aren't Message Requests (lowercased): accepted and
    /// Private ones, and every chat with messages the app shows as an ordinary chat
    /// (`isMessageRequest` false: one you wrote in, or one from before Message Requests).
    @MainActor
    private static func acceptedChatAddresses() -> Set<String> {
        guard WalletManager.shared.currentWallet != nil else { return [] }
        let chats = ChatService.shared
        let state = chats.chatRequestState()
        var accepted = state.accepted.union(state.privateChats)
        for conversation in chats.conversations
        where !conversation.messages.isEmpty && !chats.isMessageRequest(conversation)
            // an unanswered gift request stays a stranger to the extension (audit 2026-12-07 M1)
            && !chats.isUnansweredGiftRequestChat(conversation) {
            accepted.insert(conversation.contact.address.lowercased())
        }
        return accepted
    }

    /// `ContactsManager.displayName(for:)`'s order, from what's already cached: that one queues
    /// an identity lookup for every contact older than five minutes, so each activation asked
    /// for every contact's name and redrew the screen as the answers landed (audit 2026-11-27 T4).
    @MainActor
    private static func extensionAlias(for contact: Contact, ownAddress: String?) -> String {
        let key = contact.address.lowercased()
        if key != ownAddress {
            if let assigned = contact.assignedName { return assigned }
            if let saved = AddressBookManager.shared.entry(for: contact.address)?.customName { return saved }
        }
        if KachatNamesService.isEnabled,
           let label = KachatNamesRegistry.shared.cachedIdentityLabelWithoutLookup(for: contact.address) {
            return KachatNameLabel.display(label)
        }
        return Contact.generateDefaultAlias(from: contact.address)
    }

    /// The `.kachat` names this phone already knows (address -> "alice.kachat"), newest 500, so a
    /// KaPost push names the person who liked or replied even when they aren't a contact.
    /// Nothing is looked up for it: only names the app has already seen.
    @MainActor
    static func syncIdentityNamesForExtension() {
        let names = KachatNamesRegistry.shared.knownIdentityNames(limit: 500)
        setIfChanged(names, forKey: "shared_identity_names")
    }

    // MARK: - Recent Conversations (Share Extension direct targets)

    /// Most-recently-used 1:1 conversation list surfaced by the Share Extension's "Recent"
    /// section. Kept fresh from chat opens and message sends (see `ChatService`). Newest first.
    static let maxRecentConversations = 8

    static func recordRecentConversation(address: String, alias: String) {
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAddress.isEmpty else { return }

        // Filed under the signed-in account: the Share Extension offers a recent chat only to the
        // account it belongs to, or a share could message one account's contact from another.
        let walletAddress = sharedDefaults?.string(forKey: Keys.walletAddress)?.lowercased()
        var recents = getRecentConversations().filter {
            !($0.address == trimmedAddress && $0.walletAddress?.lowercased() == walletAddress)
        }
        recents.insert(
            SharedRecentConversation(
                address: trimmedAddress,
                alias: alias.trimmingCharacters(in: .whitespacesAndNewlines),
                lastUsedMs: Int64(Date().timeIntervalSince1970 * 1000),
                walletAddress: walletAddress
            ),
            at: 0
        )
        if recents.count > maxRecentConversations {
            recents = Array(recents.prefix(maxRecentConversations))
        }

        guard let data = try? JSONEncoder().encode(recents) else { return }
        sharedDefaults?.set(data, forKey: Keys.recentConversations)
    }

    static func getRecentConversations() -> [SharedRecentConversation] {
        guard let data = sharedDefaults?.data(forKey: Keys.recentConversations),
              let recents = try? JSONDecoder().decode([SharedRecentConversation].self, from: data) else {
            return []
        }
        return recents
    }

    // MARK: - Group Sync

    /// Invites the push extension shouldn't announce: `PendingGroupInvite.key`, or a bare group id
    /// for that id from any admin (`GroupChatService`).
    static func setHandledGroupInvites(_ entries: [String]) {
        sharedDefaults?.set(entries, forKey: Keys.handledGroupInvites)
    }

    /// Sync group rosters to the shared container for the notification extension. The NSE has no
    /// Core Data access (that's where `GroupStore` lives), so this is the only way it can learn
    /// which members belong to which group - needed to recompute candidate `blinded_group_id`s
    /// and identify an incoming `group_message` push's sender. Group *secrets* (blindingKey,
    /// groupRootEpoch) are deliberately not duplicated here - the NSE already reads those
    /// straight from `GroupBag` via the Keychain access group both targets already share.
    @MainActor
    static func syncGroupsForExtension() {
        let groups = GroupChatService.shared.groups.map { group in
            SharedGroup(
                groupId: group.id,
                name: group.name,
                adminAddress: group.adminAddress,
                members: group.members.map { SharedGroupMember(address: $0.address, xOnlyPubKeyHex: $0.xOnlyPubKeyHex, displayName: $0.displayName) }
            )
        }

        guard let data = try? JSONEncoder().encode(groups) else {
            AppLog.log("[SharedData] Failed to encode groups")
            return
        }

        if sharedDefaults?.data(forKey: Keys.groups) != data {
            sharedDefaults?.set(data, forKey: Keys.groups)
            AppLog.log("[SharedData] Synced %d groups to shared container", groups.count)
        }

        // Groups with "Only Notify if I'm Mentioned" on - the NSE checks this after decrypting a
        // group_message push, to decide whether to suppress it when the text doesn't mention the
        // wallet's own address (already shared separately via `syncWalletAddressForExtension`).
        if let silentData = try? JSONEncoder().encode(GroupChatService.shared.groupSilentNotifications) {
            setIfChanged(silentData, forKey: Keys.groupSilentNotifications)
        }
        if let mentionsData = try? JSONEncoder().encode(GroupChatService.shared.groupMentionsOnlyNotifications) {
            setIfChanged(mentionsData, forKey: Keys.groupMentionsOnlyNotifications)
        }

        syncOwnGroupTxIdsForExtension()
        syncOwnKNSDomainForExtension()
    }

    /// The wallet's own recent outgoing group-message txIds. A group reaction envelope carries
    /// its target's txId, so with this list the NSE can apply the mentions-only rule's personal
    /// exception - a reaction to MY message still notifies in a mentions-only group - and word
    /// the banner "to your message" when it knows the target is mine. Refreshed on every group
    /// sync, at wallet load (once history is in memory), and when an outgoing send resolves to
    /// its real txId.
    @MainActor
    static func syncOwnGroupTxIdsForExtension() {
        // From the store, not from memory: every group's full history is no longer resident (see
        // `GroupStore.messageRows(forGroup:newestLimit:)`), and a list built from the windowed
        // arrays would drop older own messages - a reaction to one would then stop being flagged
        // as personal in the push path. One coalesced read writes this list and the one by
        // account (audit 2026-12-10-6 B1).
        GroupChatService.syncOwnSendsForExtension()
    }

    /// Writes the list `GroupChatService.syncOwnSendsForExtension` read.
    static func syncOwnGroupTxIdsForExtension(txIds: [String]) {
        setIfChanged(txIds, forKey: Keys.groupOwnTxIds)
    }

    /// The extension once matched Android's `@{primaryKNSDomain}` mentions against the wallet's
    /// own .kas name. K reads no .kas names since 2026-11-23, so any name shared before is cleared.
    static func syncOwnKNSDomainForExtension() {
        setIfChanged(nil, forKey: Keys.ownPrimaryKNSDomain)
    }

    /// Sync notification defaults used by the notification service extension.
    /// Deliberately nonisolated: UserDefaults is thread-safe and AppSettings.save is
    /// documented as callable from any context.
    /// Callers that just saved should pass the settings they saved - `AppSettings.load()` at
    /// that moment can still return the pre-save cached copy (the cache only invalidates on the
    /// `.settingsDidChange` post, which happens after this runs in the save paths).
    static func syncNotificationSettingsForExtension(_ settings: AppSettings = AppSettings.load()) {
        // nothing can be read yet: these would be the defaults, written over the person's own
        guard FirstUnlock.hasHappened else { return }
        // The master switch and KaPost's per-kind switches: the extension can't read the app's
        // settings, so without these copies it rang for pushes the person had switched off
        // (audit 2026-11-24 notifications).
        setIfChanged(settings.notificationMode != .disabled, forKey: Keys.notificationsEnabled)
        // Posts switched off: every kind off for the extension too (audit 2026-11-28 M3)
        let postsOn = KaPostsFeature.isEnabled
        setIfChanged([
            "likes": postsOn && settings.kaPostsNotifyLikes,
            "dislikes": postsOn && settings.kaPostsNotifyDislikes,
            "comments": postsOn && settings.kaPostsNotifyComments,
            "reposts": postsOn && settings.kaPostsNotifyReposts,
            "follows": postsOn && settings.kaPostsNotifyFollows,
            "mentions": postsOn && settings.kaPostsNotifyMentions
        ], forKey: Keys.kaPostsNotificationKinds)
        setIfChanged(settings.incomingNotificationSoundEnabled, forKey: Keys.incomingNotificationSoundEnabled)
        setIfChanged(settings.incomingNotificationVibrationEnabled, forKey: Keys.incomingNotificationVibrationEnabled)
        setIfChanged(settings.verboseAPILogging, forKey: Keys.verboseAPILogging)
        setIfChanged(settings.kaspaRestAPIURL, forKey: Keys.kaspaRestAPIURL)
        setIfChanged(isBuiltInPushServer(settings.pushIndexerURL), forKey: Keys.pushServerIsBuiltIn)
        // every activation: a language picked before the extensions read it reaches them too
        syncAppLanguageForExtensions(settings.language.appleLanguageCode)
        setIfChanged(settings.appearance.rawValue, forKey: Keys.appAppearance)
        if !settings.verboseAPILogging {
            // Turning verbose logging off also clears the last captured push payload, so no
            // encrypted-payload residue outlives the diagnostics session that recorded it.
            setIfChanged(nil, forKey: "last_push_payload")
        }
    }

    /// K's own push server, however it was typed: case, spaces, a trailing slash, http, https or
    /// no scheme at all, and the scheme's default port written out (audit 2026-12-10-7 L).
    static func isBuiltInPushServer(_ url: String) -> Bool {
        /// "host:port/path", nil when it can't be read or carries a user, query or fragment.
        func normalized(_ raw: String) -> String? {
            var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            let lowered = value.lowercased()
            if !lowered.hasPrefix("http://") && !lowered.hasPrefix("https://") {
                guard !value.contains("://") else { return nil }
                value = "https://" + value
            }
            guard let components = URLComponents(string: value),
                  let scheme = components.scheme?.lowercased(),
                  let host = components.host?.lowercased(), !host.isEmpty,
                  components.user == nil, components.password == nil,
                  components.query == nil, components.fragment == nil else { return nil }
            let defaultPort = scheme == "http" ? 80 : 443
            let port = components.port ?? defaultPort
            // http and https name the same server here; any other port is another server
            let portPart = (port == 80 || port == 443) ? "" : ":\(port)"
            var path = components.path
            while path.hasSuffix("/") { path.removeLast() }
            return host + portPart + path.lowercased()
        }
        guard let builtIn = normalized(AppSettings.defaultPushIndexerURL),
              let typed = normalized(url) else { return false }
        return typed == builtIn
    }

    /// Sync wallet address for notification extension (used to suppress outgoing pushes)
    @MainActor
    static func syncWalletAddressForExtension() {
        let address = WalletManager.shared.currentWallet?.publicAddress
        setIfChanged(address, forKey: Keys.walletAddress)
        // The pending push queue is NOT cleared here: a launch before first unlock has no account
        // loaded yet, and clearing then wiped what arrived while K was closed (audit 2026-12-01-2
        // L20). Log Out and an account switch clear it (`WalletManager.logout`), Delete Account
        // with `clearAllSharedData`; entries are stamped with their account besides.
    }

    // MARK: - Shared Secrets

    /// One-time hygiene at launch: nothing writes this key any more
    /// (the NSE derives per-message secrets from the Keychain private key instead),
    /// but earlier releases DID write per-contact ECDH shared secrets into this plain-plist
    /// App Group key. Those bytes are message-decryption key material and have no business
    /// sitting in a UserDefaults plist, so wipe any legacy residue unconditionally.
    static func purgeLegacySharedSecretsIfPresent() {
        guard let defaults = sharedDefaults,
              defaults.object(forKey: Keys.sharedSecrets) != nil else { return }
        defaults.removeObject(forKey: Keys.sharedSecrets)
        AppLog.log("[SharedData] Purged legacy shared-secret blob from App Group defaults")
    }

    // MARK: - Pending Messages (txId only, need to fetch payload)

    /// Add a pending message that needs to be fetched when app opens. Stamped with the account
    /// signed in now (the App Group's wallet address), so another account never processes it
    /// (audit 2026-12-01 L10).
    static func addPendingMessage(txId: String, sender: String, type: String? = nil) {
        // The extension writes this key too: read raw right before writing, keep its entries as
        // they are, and only add this one (audit 2026-12-10-4 L2).
        var entries = rawList(forKey: Keys.pendingMessages)
        guard !entries.contains(where: { ($0 as? [String: Any])?["txId"] as? String == txId }) else { return }
        var entry: [String: Any] = [
            "txId": txId,
            "sender": sender,
            "timestamp": NSNumber(value: Int64(Date().timeIntervalSince1970 * 1000))
        ]
        if let type { entry["type"] = type }
        if let wallet = sharedDefaults?.string(forKey: Keys.walletAddress)?.lowercased() { entry["wallet"] = wallet }
        entries.append(entry)
        // Keep only last 100 pending messages
        if entries.count > 100 { entries = Array(entries.suffix(100)) }
        writeRawList(entries, forKey: Keys.pendingMessages)
    }

    /// A JSON list in the App Group as written, read right now; [] when there's none or it isn't a list.
    private static func rawList(forKey key: String) -> [Any] {
        guard let data = sharedDefaults?.data(forKey: key),
              let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return [] }
        return array
    }

    private static func writeRawList(_ entries: [Any], forKey key: String) {
        if entries.isEmpty {
            sharedDefaults?.removeObject(forKey: key)
        } else if let data = try? JSONSerialization.data(withJSONObject: entries) {
            sharedDefaults?.set(data, forKey: key)
        }
    }

    /// Takes out of a JSON list in the App Group only the entries `drop` names, read right before
    /// writing, so what the other process added meanwhile, and entries this build can't read,
    /// stay as written (audit 2026-12-10-4 L2). Returns what was taken out.
    @discardableResult
    private static func removeRawEntries(forKey key: String, where drop: ([String: Any]) -> Bool) -> [[String: Any]] {
        guard let data = sharedDefaults?.data(forKey: key),
              let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return [] }
        var removed: [[String: Any]] = []
        let kept = array.filter { element in
            guard let entry = element as? [String: Any], drop(entry) else { return true }
            removed.append(entry)
            return false
        }
        guard !removed.isEmpty else { return [] }
        writeRawList(kept, forKey: key)
        return removed
    }

    /// Get all pending messages
    static func getPendingMessages() -> [SharedPendingMessage] {
        guard let data = sharedDefaults?.data(forKey: Keys.pendingMessages) else {
            return []
        }

        // Try JSONDecoder first (app format)
        if let pending = try? JSONDecoder().decode([SharedPendingMessage].self, from: data) {
            return pending
        }

        // Fall back to JSONSerialization (extension format)
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }

        return array.compactMap { dict -> SharedPendingMessage? in
            guard let txId = dict["txId"] as? String,
                  let sender = dict["sender"] as? String else {
                return nil
            }
            let type = dict["type"] as? String
            let timestamp = (dict["timestamp"] as? Int64) ?? Int64(Date().timeIntervalSince1970 * 1000)
            let wallet = (dict["wallet"] as? String)?.lowercased()
            return SharedPendingMessage(txId: txId, sender: sender, type: type, timestamp: timestamp, wallet: wallet)
        }
    }

    /// Clear all pending messages
    static func clearPendingMessages() {
        sharedDefaults?.removeObject(forKey: Keys.pendingMessages)
    }

    /// Remove a specific pending message by txId: only that entry, from the list as it is now (audit 2026-12-10-4 L2)
    static func removePendingMessage(txId: String) {
        removeRawEntries(forKey: Keys.pendingMessages) { ($0["txId"] as? String) == txId }
    }

    // MARK: - Stored Messages (legacy: decrypted text an older extension kept; read once, removed)

    /// Get all stored messages
    static func getStoredMessages() -> [[String: Any]] {
        return getStoredMessagesRaw()
    }

    private static func getStoredMessagesRaw() -> [[String: Any]] {
        guard let data = sharedDefaults?.data(forKey: Keys.storedMessages),
              let messages = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return messages
    }

    /// Removes only these entries: anything added meanwhile stays (IOS-052).
    static func removeStoredMessages(txIds: Set<String>) {
        guard !txIds.isEmpty else { return }
        let remaining = getStoredMessagesRaw().filter { !txIds.contains(($0["txId"] as? String) ?? "") }
        if remaining.isEmpty {
            sharedDefaults?.removeObject(forKey: Keys.storedMessages)
        } else if let data = try? JSONSerialization.data(withJSONObject: remaining) {
            sharedDefaults?.set(data, forKey: Keys.storedMessages)
        }
    }


    // MARK: - Outbound Shares (Share Extension -> Main App)

    static func outboundShareImageFileURL(for image: SharedOutboundShare.ImageAttachment) -> URL? {
        guard let sharedContainerURL else { return nil }
        return sharedContainerURL.appendingPathComponent(image.relativePath, isDirectory: false)
    }

    static func getOutboundShares() -> [SharedOutboundShare] {
        guard let data = sharedDefaults?.data(forKey: Keys.outboundShares),
              let shares = try? JSONDecoder().decode([SharedOutboundShare].self, from: data) else {
            return []
        }
        return shares
    }

    /// Only this share comes off the list, read right before writing: one the share extension
    /// added meanwhile stays (audit 2026-12-10-4 L2).
    static func removeOutboundShare(id: String) {
        let removed = removeRawEntries(forKey: Keys.outboundShares) { ($0["id"] as? String) == id }
        removed.compactMap(decodedShare).forEach(removeOutboundShareFiles)
    }

    static func pruneOutboundShares() {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let removed = removeRawEntries(forKey: Keys.outboundShares) { entry in
            guard let created = (entry["createdAtMs"] as? NSNumber)?.int64Value else { return false }
            return nowMs - created > SharedOutboundShare.maxAgeMs
        }
        removed.compactMap(decodedShare).forEach(removeOutboundShareFiles)
    }

    private static func decodedShare(_ entry: [String: Any]) -> SharedOutboundShare? {
        guard let data = try? JSONSerialization.data(withJSONObject: entry) else { return nil }
        return try? JSONDecoder().decode(SharedOutboundShare.self, from: data)
    }

    private static func removeOutboundShareFiles(for share: SharedOutboundShare) {
        guard share.image != nil,
              let sharedContainerURL else { return }
        let directory = sharedContainerURL
            .appendingPathComponent(SharedOutboundShare.ImageAttachment.rootDirectoryName, isDirectory: true)
            .appendingPathComponent(share.id, isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Private Key Availability

    /// Check if private key is available (set by main app)
    static func setPrivateKeyAvailable(_ available: Bool) {
        sharedDefaults?.set(available, forKey: Keys.privateKeyAvailable)
    }

    // MARK: - Cleanup

    /// Clear all shared data (call on wallet delete)
    static func clearAllSharedData() {
        sharedDefaults?.removeObject(forKey: Keys.contacts)
        sharedDefaults?.removeObject(forKey: Keys.contactsWallet)
        sharedDefaults?.removeObject(forKey: "shared_identity_names")
        sharedDefaults?.removeObject(forKey: "push_arrivals_v1")
        // These outlived a deleted wallet: its groups and KNS name stayed readable.
        sharedDefaults?.removeObject(forKey: Keys.groups)
        sharedDefaults?.removeObject(forKey: Keys.groupOwnTxIds)
        sharedDefaults?.removeObject(forKey: Keys.ownPrimaryKNSDomain)
        sharedDefaults?.removeObject(forKey: Keys.walletAddress)
        sharedDefaults?.removeObject(forKey: Keys.sharedSecrets)
        sharedDefaults?.removeObject(forKey: Keys.pendingMessages)
        sharedDefaults?.removeObject(forKey: Keys.storedMessages)
        sharedDefaults?.removeObject(forKey: Keys.privateKeyAvailable)
        sharedDefaults?.removeObject(forKey: Keys.outboundShares)
        sharedDefaults?.removeObject(forKey: Keys.recentConversations)
        sharedDefaults?.removeObject(forKey: Keys.unreadCount)
        sharedDefaults?.removeObject(forKey: Keys.incomingNotificationSoundEnabled)
        sharedDefaults?.removeObject(forKey: Keys.incomingNotificationVibrationEnabled)
        // Per-wallet data the extensions keep (IOS-053): message requests, push
        // bookkeeping and debug, group notification modes, and the old portfolio widget's snapshot,
        // which kept showing a deleted wallet's holdings on the Home Screen.
        for key in [Keys.chatRequestAddresses, Keys.chatBlockedAddresses, Keys.chatRequestsWallet,
                    "chat_request_notified", "chat_request_notified_v2", "chat_hidden_request_addresses",
                    // ledgers of the local banners the app no longer posts: only cleared now
                    "chat_push_handled_txids", "group_push_handled_txids",
                    "chat_local_posted_txids", "group_local_posted_txids", "kaposts_displayed_action_ids",
                    "last_push_payload", "last_push_sender", "last_push_tx_id", "last_push_type",
                    "last_push_decrypt_status",
                    // left behind before (audit 2026-12-10-4 L3)
                    "last_push_ts", "last_push_payload_len", "voice_part_banners",
                    "shared_kaposts_hidden_actors", Keys.handledGroupInvites,
                    Keys.groupSilentNotifications, Keys.groupMentionsOnlyNotifications, Keys.kaPostsNotificationKinds,
                    "kachat_portfolio_widget_store"] {
            sharedDefaults?.removeObject(forKey: key)
        }
        if let sharedContainerURL {
            let outboundShareDirectory = sharedContainerURL
                .appendingPathComponent(SharedOutboundShare.ImageAttachment.rootDirectoryName, isDirectory: true)
            try? FileManager.default.removeItem(at: outboundShareDirectory)
        }
        if let pictures = SenderPictures.root { try? FileManager.default.removeItem(at: pictures) }
        AppLog.log("[SharedData] Cleared all shared data")
    }

    // MARK: - Unread Count (Badge)

    static func getUnreadCount() -> Int {
        return sharedDefaults?.integer(forKey: Keys.unreadCount) ?? 0
    }

    static func setUnreadCount(_ count: Int) {
        sharedDefaults?.set(max(0, count), forKey: Keys.unreadCount)
    }
}

// MARK: - Shared Models

/// Contact info shared with notification extension
struct SharedContact: Codable {
    let address: String
    let alias: String
    let notificationModeOverride: ContactNotificationMode?
    /// An ordinary chat, not a would-be Message Request (`isAcceptedForExtension`). Absent in a
    /// list written before this field: read as accepted, so nothing changes until the next sync
    /// rewrites it.
    let accepted: Bool
    /// The aliases their messages to this account come on (`ChatService.incomingAliases(for:)`): the push extension
    /// tells a quantum-safe message to someone else by it (audit 2026-12-19). Nil from an older list.
    let incomingAliases: [String]?

    init(address: String, alias: String, notificationModeOverride: ContactNotificationMode?, accepted: Bool,
         incomingAliases: [String]? = nil) {
        self.address = address
        self.alias = alias
        self.notificationModeOverride = notificationModeOverride
        self.accepted = accepted
        self.incomingAliases = incomingAliases
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        address = try container.decode(String.self, forKey: .address)
        alias = try container.decode(String.self, forKey: .alias)
        notificationModeOverride = try container.decodeIfPresent(ContactNotificationMode.self, forKey: .notificationModeOverride)
        accepted = try container.decodeIfPresent(Bool.self, forKey: .accepted) ?? true
        incomingAliases = try container.decodeIfPresent([String].self, forKey: .incomingAliases)
    }
}

/// Group roster info shared with notification extension (see `syncGroupsForExtension`).
struct SharedGroup: Codable {
    let groupId: String
    let name: String
    let adminAddress: String
    let members: [SharedGroupMember]
}

struct SharedGroupMember: Codable {
    let address: String
    let xOnlyPubKeyHex: String
    /// Snapshot of whoever added this member's own contact alias for them at add-time (see
    /// `GroupMember.displayName`) - lets the notification extension show a real name for the
    /// sender of a group message instead of falling back to their raw address.
    let displayName: String?
}

/// Recent conversation entry shared with the Share Extension (see `recordRecentConversation`).
struct SharedRecentConversation: Codable {
    let address: String
    let alias: String
    let lastUsedMs: Int64
    /// The account the chat belongs to (lowercased); nil in entries from before this field.
    var walletAddress: String?
}

/// Pending message that needs to be fetched
struct SharedPendingMessage: Codable {
    let txId: String
    let sender: String
    let type: String?
    let timestamp: Int64
    /// The account it was queued for (lowercased chatting address); nil in entries from before
    /// this field (audit 2026-12-01 L10).
    let wallet: String?

    init(txId: String, sender: String, type: String? = nil, timestamp: Int64, wallet: String? = nil) {
        self.txId = txId
        self.sender = sender
        self.type = type
        self.timestamp = timestamp
        self.wallet = wallet
    }

    /// False when it was queued for another account than `walletAddress`.
    func belongs(to walletAddress: String?) -> Bool {
        guard let wallet else { return true }
        return wallet == walletAddress?.lowercased()
    }

    // Handle both old format (without type) and new format (with type)
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        txId = try container.decode(String.self, forKey: .txId)
        sender = try container.decode(String.self, forKey: .sender)
        type = try container.decodeIfPresent(String.self, forKey: .type)
        timestamp = try container.decode(Int64.self, forKey: .timestamp)
        wallet = try container.decodeIfPresent(String.self, forKey: .wallet)?.lowercased()
    }
}
