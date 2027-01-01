//
//  NotificationService.swift
//  KaChatNotificationService
//
//  Notification Service Extension for processing KaChat push notifications.
//  Shows contact names and stores messages for main app to decrypt.
//

import CryptoKit
import Foundation
import OSLog
import P256K
import Security
import UserNotifications

/// A push's text in the language picked in K (Settings > Appearance > Language), which the
/// app copies to the App Group as `shared_app_language` ("de", "zh-Hans"); with none picked, or
/// no table for it here, the phone's language as before. Plain `NSLocalizedString` followed the
/// phone only: this process can't see the app's own `AppleLanguages` (audit 2026-12-01 M11).
/// Resolved on every call, so a language changed while this extension stays loaded applies to
/// the next push; `Bundle(path:)` reuses its bundle per path.
func localizedPushString(_ key: String, comment: String) -> String {
    pushLocalizationBundle().localizedString(forKey: key, value: nil, table: nil)
}

private func pushLocalizationBundle() -> Bundle {
    guard let code = UserDefaults(suiteName: "group.com.kachat.app")?.string(forKey: "shared_app_language"),
          !code.isEmpty,
          let path = Bundle.main.path(forResource: code, ofType: "lproj"),
          let bundle = Bundle(path: path) else {
        return .main
    }
    return bundle
}

class NotificationService: UNNotificationServiceExtension {
    private let logger = Logger(subsystem: "com.kachat.app", category: "NotificationService")

    var contentHandler: ((UNNotificationContent) -> Void)?
    var bestAttemptContent: UNMutableNotificationContent?
    /// This push's request id, for replacing an earlier quiet banner of the same long voice note.
    private var requestIdentifier: String?
    /// The part tag of the message this push carries, when it is part of a long voice note
    /// (MESSAGING.md, "Long voice notes (multi-part)"). Set where the message is decrypted.
    private var voicePartKey: String?
    /// App Group ledger: long voice notes already announced, by "sender|id|count", each with the
    /// ids of the quiet notifications its later parts left.
    private let voicePartBannersKey = "voice_part_banners"
    /// When this push arrived: the chain reads below retry until `chainReadDeadline` after it.
    private var receivedAt = Date()
    /// True once this push's message was read off chain (it came without a payload).
    private var readOffChain = false
    /// Set only for a payload-less push whose content could not be read (no part tag to match):
    /// who sent it, as "dm:<address>" or "group:<blinded id>" (a blinded id is per group and
    /// sender). Back-to-back ones from the same owner ring once (`claimPartBurstBanner`), so a
    /// multi-part photo or voice note whose parts can't be read in time still rings only once.
    /// A part whose tag was read goes by its note alone (`claimVoicePartBanner`).
    private var partBurstOwner: String?
    /// This push's txid or id came before (`recordPushArrival`): a KaPost tip's second push.
    private var pushSeenBefore = false
    /// A tip's other push came first: this one counts nothing.
    private var tipIsSecond = false
    /// App Group ledger for `claimPartBurstBanner`: owner -> ["t": last push time, "q": the
    /// quiet notification ids its later pushes left].
    private let partBurstsKey = "part_push_bursts"
    /// How long after one payload-less push from an owner the next one still counts as the same
    /// burst. Parts go out one after another, a few seconds apart.
    private static let partBurstWindow: TimeInterval = 60
    /// How long the chain reads keep trying, from the push's arrival. The extension has about 30
    /// seconds in all.
    private static let chainReadDeadline: TimeInterval = 20
    /// A payment push's tip check reads the chain only this long after the push came: one or two
    /// tries, not the 20 s a message preview may wait.
    private static let tipCheckDeadline: TimeInterval = 4

    // App Group identifier for shared data
    private let appGroupIdentifier = "group.com.kachat.app"
    private let keychainServiceName = "com.kachat.app"
    private let keychainAccessGroup: String? = {
        if let prefix = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String,
           !prefix.isEmpty {
            return prefix + "com.kachat.app"
        }
        return nil
    }()
    private let keychainPrivateKeyAccount = "kachat_private_key"
    private let secureEnclaveTag = "com.kachat.app.secure-enclave-key"
    private let secureEnclaveHeader = Data([0x4B, 0x53, 0x45, 0x31]) // "KSE1"
    private let unreadCountKey = "shared_unread_count"
    private let incomingNotificationSoundEnabledKey = "incoming_notification_sound_enabled"
    // Settings > Notifications > Vibrate (`incoming_notification_vibration_enabled`) is mirrored
    // too but not read here: iOS gives a notification no vibration of its own, only with its
    // sound, so Play sound off is already silent and still (audit 2026-11-24 notifications).
    /// The app's Push Notifications switch (`SharedDataManager`, `notificationMode != .disabled`).
    /// Absent = on: an older app never wrote it.
    private static let notificationsEnabledKey = "shared_notifications_enabled"
    /// Settings > Notifications's switches, `[kind: Bool]` ("likes", "dislikes", "comments", "reposts",
    /// "follows", "mentions"), written by `SharedDataManager.syncNotificationSettingsForExtension`.
    private let kaPostsNotifyKindsKey = "shared_kaposts_notify_kinds"

    /// Per push: true when a contact's own notification mode chose Sound, which wins over the
    /// global Play sound switch as it always has for 1:1 chats. A class, so the delivering
    /// closure can read it without holding the extension.
    private final class SoundChoice {
        var contactChoseSound = false
        /// Who sent the message this push announces, once known: its banner shows their picture
        /// (`MessageNotification`). `isInPlace`: a group's or a room's, titled with the place.
        var sender: (address: String, isInPlace: Bool)?
    }
    private let soundChoice = SoundChoice()

    /// Mirror of the main app's Verbose API Logging toggle (Settings > Advanced > Diagnostics), written to
    /// the App Group by SharedDataManager.syncNotificationSettingsForExtension - the NSE cannot
    /// read standard UserDefaults. Gates the push-payload debug residue below. Default off.
    private let verboseAPILoggingKey = "shared_verbose_api_logging"

    private var verboseLoggingEnabled: Bool {
        UserDefaults(suiteName: appGroupIdentifier)?.bool(forKey: verboseAPILoggingKey) ?? false
    }

    private enum EffectiveNotificationMode: String {
        case off
        case noSound
        case sound
    }

    private struct SharedContact: Codable {
        let address: String
        let alias: String
        let notificationModeOverride: String?
        /// The app's `SharedContact.accepted`: an ordinary chat, not a would-be Message Request
        /// (a contact made only by looking at someone). Absent (a list from an older app) reads
        /// as accepted.
        let accepted: Bool?
        /// The aliases this account's messages from them come on (the app's `incomingAliases(for:)`); nil from an older app.
        let incomingAliases: [String]?

        var isAccepted: Bool { accepted ?? true }
    }

    // MARK: - One worker per push

    /// The pushes this instance is working on, oldest first, each on its own worker: an instance of
    /// this class that handles that one push. Everything kept per push (`bestAttemptContent`,
    /// `receivedAt`, `voicePartKey`, `partBurstOwner`, `soundChoice`, …) is the worker's, so a second
    /// push iOS hands this instance can't change the first's while its chain reads run
    /// (audit 2026-12-10-2 L15). A worker leaves once its push is delivered.
    private let workersLock = NSLock()
    private var workers: [NotificationService] = []

    /// One push's content goes to iOS once.
    private final class DeliverOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !done else { return false }
            done = true
            return true
        }
    }

    /// The phone has restarted and nobody has unlocked it yet: what K shares can't be read, the account signed in and its
    /// settings included. K always writes this one, so with none the push says only that something came (audit 2026-12-31:
    /// it was taken for signed out, and went out silently).
    private static var canReadShared: Bool {
        UserDefaults(suiteName: "group.com.kachat.app")?.object(forKey: notificationsEnabledKey) != nil
    }

    private static func unreadNotice(_ content: UNNotificationContent) -> UNNotificationContent {
        guard let copy = content.mutableCopy() as? UNMutableNotificationContent else { return content }
        copy.title = "K"
        copy.subtitle = ""
        copy.body = NotificationPrivacy.isMessage(content, hasSender: false)
            ? localizedPushString("New message", comment: "") : localizedPushString("New notification", comment: "")
        copy.badge = nil
        copy.categoryIdentifier = ""
        return copy
    }

    override func didReceive(_ request: UNNotificationRequest, withContentHandler deliver: @escaping (UNNotificationContent) -> Void) {
        guard Self.canReadShared else {
            deliver(Self.unreadNotice(request.content))
            return
        }
        let worker = NotificationService()
        let workerId = ObjectIdentifier(worker)
        let once = DeliverOnce()
        workersLock.lock()
        workers.append(worker)
        workersLock.unlock()
        // Holds this instance until the push is delivered; the worker leaves the list then, which
        // ends the cycle (instance -> worker -> handler -> instance). The handler doesn't hold the
        // worker, so it goes once its own reads are done.
        worker.process(request) { content in
            guard once.claim() else { return }
            self.workersLock.lock()
            self.workers.removeAll { ObjectIdentifier($0) == workerId }
            self.workersLock.unlock()
            deliver(content)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        // Every push still in the works hands back its best attempt, the latest included.
        workersLock.lock()
        let pending = workers
        workersLock.unlock()
        for worker in pending { worker.expire() }
    }

    private func process(_ request: UNNotificationRequest, withContentHandler deliver: @escaping (UNNotificationContent) -> Void) {
        // Every banner this push leaves goes out without bidi controls, so a sender's name or
        // text can't reorder what the lock screen shows (audit 2026-11-21, #16).
        // And every one goes through the app's Push Notifications and Play sound switches here,
        // in one place, so no kind of push (room, KaPost, name event, a request, the timeout's
        // unprocessed copy) can ring past them (audit 2026-11-24 notifications).
        let soundChoice = self.soundChoice
        let account = getWalletAddress()
        let contentHandler: (UNNotificationContent) -> Void = { content in
            // the account it was shown under: quick reply never answers from another one (audit 2026-12-08-4 L36)
            var stamped = content
            if let account, let mutable = content.mutableCopy() as? UNMutableNotificationContent {
                var info = mutable.userInfo
                info["k_account"] = account.lowercased()
                mutable.userInfo = info
                stamped = mutable
            }
            // a room's voice or photo part, said in its data before Show in Notifications hides the text: the app lists later
            // parts quietly by it
            let body = stamped.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if stamped.threadIdentifier.hasPrefix("broadcast:"),
               ["Voice message", "Photo"].contains(where: { body == $0 || body == localizedPushString($0, comment: "") }),
               let mutable = stamped.mutableCopy() as? UNMutableNotificationContent {
                mutable.userInfo["k_media_preview"] = true
                stamped = mutable
            }
            let settled = Self.applyingDeviceSettings(stamped, contactChoseSound: soundChoice.contactChoseSound)
            // One K keeps quiet. iOS shows the push service's own words (the sender's address, "New message") for a push
            // left empty, so it goes out in neutral ones instead (audit 2026-12-26 M1).
            if settled.title.isEmpty, settled.body.isEmpty {
                deliver(Self.quietNotice(settled, identifier: request.identifier))
                return
            }
            Self.forgetQuiet(request.identifier)
            // Settings > Notifications > Show in Notifications (owner, 2026-12-19): name and message, name only, or nothing
            let kept = NotificationPrivacy.applied(settled, hasSender: soundChoice.sender != nil,
                                                   newMessage: localizedPushString("New message", comment: ""),
                                                   newNotification: localizedPushString("New notification", comment: ""))
            let shown = Self.withoutBidiControls(kept)
            guard let sender = soundChoice.sender, NotificationPrivacy.showsSender else { deliver(shown); return }
            deliver(MessageNotification.dressed(
                shown, sender: sender.address, isInPlace: sender.isInPlace,
                picture: SenderPictures.data(for: sender.address, account: account)
            ))
        }
        self.contentHandler = contentHandler
        bestAttemptContent = (request.content.mutableCopy() as? UNMutableNotificationContent)
        requestIdentifier = request.identifier
        receivedAt = Date()
        // iOS can hand one extension instance several pushes: nothing from the last one may
        // carry over, or a plain message could go quiet as a "later part".
        voicePartKey = nil
        partBurstOwner = nil
        readOffChain = false
        pushSeenBefore = false
        tipIsSecond = false
        soundChoice.contactChoseSound = false
        soundChoice.sender = nil

        guard let content = bestAttemptContent else {
            contentHandler(request.content)
            return
        }

        // Extract push data from userInfo
        let userInfo = request.content.userInfo
        // Tell the app this push came, so it never banners the same message again once opened
        // (the tapped push leaves Notification Center, so the app can't see it there).
        pushSeenBefore = Self.recordPushArrival(request: request, userInfo: userInfo)

        // Push Notifications off in K: nothing shows, whatever kind of push this is. The app
        // unregisters when it's switched off, but a failed unregister or a push already on its
        // way still arrives (audit 2026-11-24 notifications). The delivering closure checks it
        // again; returning here also skips the chain reads nobody would see.
        guard Self.notificationsEnabledOnDevice else {
            silence(content)
            contentHandler(content)
            return
        }

        // .kachat name events (KACHAT_NAMES_INDEXER.md Part E: offers, sales, renewal reminders):
        // shown as sent since the market came back to K (2026-11-22, kachat-indexer
        // docs/K_ALL_IN_ONE_PUSH.md); silent only when nobody is signed in.
        if (userInfo["type"] as? String) == "name_event" {
            if getWalletAddress() != nil {
                contentHandler(content)
                return
            }
            content.title = ""
            content.subtitle = ""
            content.body = ""
            content.sound = nil
            content.badge = nil
            content.interruptionLevel = .passive
            contentHandler(content)
            return
        }

        // Signed out: nothing shows, whatever kind of push this is (room and KaPost pushes too;
        // a failed unregister at logout can keep them coming). Audit 2026-11-21, #16.
        guard getWalletAddress() != nil else {
            silence(content)
            contentHandler(content)
            return
        }

        // A gift or invite this account gave was opened (owner, 2026-12-05; kachat-indexer docs/GIFT_OPENED_PUSH.md):
        // who, and how much, in the words K uses; a take-back says the gift was returned.
        if (userInfo["type"] as? String) == "gift_opened" {
            if !describeGiftOpened(content, userInfo: userInfo, txId: (userInfo["tx_id"] as? String) ?? request.identifier) { silence(content) }
            contentHandler(content)
            return
        }

        // Kaspa left one of this account's vaults (owner, 2026-12-14; kachat-indexer docs/VAULT_SPENT_PUSH.md): a withdrawal
        // was started, or its Kaspa moved on. Done on this phone, it's quiet (`VaultSpends`; owner, 2026-12-31: an alarm for your
        // own sends is one nobody listens to); anything else always rings. K opens on
        // Covenants (thread `money-rules`, as its own vault notices).
        if (userInfo["type"] as? String) == "vault_spent" {
            content.threadIdentifier = "money-rules"
            let known = UserDefaults(suiteName: "group.com.kachat.app")?.dictionary(forKey: "shared_vault_spends_v1") as? [String: Double]
            if let txId = (userInfo["tx_id"] as? String)?.lowercased(), known?[txId] != nil {
                silence(content)
                contentHandler(content)
                return
            }
            content.subtitle = ""
            content.title = localizedPushString("Kaspa Is Moving in Your Timed Vault", comment: "")
            content.body = localizedPushString("It wasn't done on this phone. Not you? Use Sweep to Safe Address with your Recovery Phrase, in Wallet > Covenants.", comment: "")
            contentHandler(content)
            return
        }

        // Someone new asked this account for a gift through its request pot (owner, 2026-12-05;
        // kachat-indexer docs/GIFT_REQUEST_PUSH.md). Who and what they said is sealed in the request: K shows it.
        if (userInfo["type"] as? String) == "gift_request" {
            content.threadIdentifier = "gift-requests"
            content.subtitle = ""
            content.title = localizedPushString("Gift Request", comment: "")
            content.body = localizedPushString("Someone new asked you for a gift.", comment: "")
            // The push carries the request's sealed note: one this account can't open, or its asker didn't sign, is
            // spam K won't list, so it doesn't ring either (audit 2026-12-05-2 M4). A push without it (an older
            // push service) shows as it came.
            // With the account's key out of reach (the phone just restarted and is still locked) nothing can be
            // checked: the generic line rings rather than nothing (Android's audit 2026-12-07, 14).
            // A note sealed to the account's quantum-safe key (a version 2 pot's box, owner 2026-12-19) needs the account's
            // words, which the extension never has: the generic line rings, and K checks it when opened.
            let giftBoxPrefix = (Data("kchat:1:giftask:".utf8) + NotificationQuantumSafe.magic + Data([4]))
                .map { String(format: "%02x", $0) }.joined()
            // A copy of a request already read, sent again by anyone: K doesn't list it, so nothing rings (audit 2027-01-01).
            if let payloadHex = userInfo["payload"] as? String, let txId = (userInfo["tx_id"] as? String)?.lowercased(), !txId.isEmpty {
                let end = String(payloadHex.lowercased().suffix(64))
                let shared = UserDefaults(suiteName: "group.com.kachat.app")
                let sealsKey = "shared_gift_request_seals_v1"
                let held = shared?.stringArray(forKey: sealsKey) ?? []
                if let first = held.first(where: { $0.hasPrefix(end) }) {
                    if !first.lowercased().hasSuffix(txId) {
                        silence(content)
                        contentHandler(content)
                        return
                    }
                } else if end.count == 64 {
                    shared?.set(Array((held + ["\(end) \(txId)"]).suffix(2_000)), forKey: sealsKey)
                }
            }
            // Anyone can make such a push for nothing (the pot pays the fee), so it rings only when its length is one a real
            // box can have, and at most once every 30 minutes; the rest arrive silent and K lists what's real when opened
            // (audit 2026-12-20 M6).
            if let payloadHex = userInfo["payload"] as? String, payloadHex.lowercased().hasPrefix(giftBoxPrefix) {
                // prefix + the signed note's JSON (at least ~150 bytes) + the box's 1,156 bytes, at most version 2's 1,900
                let bytes = payloadHex.count / 2
                let plausible = payloadHex.count % 2 == 0 && bytes >= 16 + 150 + 1_156 && bytes <= 1_900
                let shared = UserDefaults(suiteName: "group.com.kachat.app")
                let key = "shared_gift_request_box_rang_at_v1"
                let now = Date().timeIntervalSince1970
                let last = shared?.double(forKey: key) ?? 0
                if plausible, now - last >= 30 * 60 || last > now {
                    shared?.set(now, forKey: key)
                } else {
                    silence(content)
                }
                contentHandler(content)
                return
            }
            if let payloadHex = userInfo["payload"] as? String, loadPrivateKey() != nil {
                let pot = (userInfo["address"] as? String)?.lowercased() ?? ""
                // someone this account blocked rings nothing, as K lists their request as ignored (audit 2026-12-06 L7)
                guard let asked = openGiftRequest(payloadHex: payloadHex, pot: pot), !isBlockedAddress(asked.address) else {
                    silence(content)
                    contentHandler(content)
                    return
                }
                if !asked.message.isEmpty { content.body = "\u{201C}\(asked.message)\u{201D}" }
            }
            contentHandler(content)
            return
        }

        // Public Chats room pushes (thread-id `broadcast:<channel>`, PUSH_EXTENSIONS.md §2; back
        // in the app since 2026-11-21). They carry none of the tx_id/sender/type keys the 1:1
        // pipeline below needs. Room content is public and unencrypted, but it IS the raw on-chain
        // body, which for a reply/voice/photo/reaction is a JSON envelope: it gets the same
        // friendly preview rules 1:1 bodies get. An edit changes an earlier message in place -
        // nothing to announce.
        if request.content.threadIdentifier.hasPrefix("broadcast:") {
            // A room muted (bell off), switched off or left: nothing shows, even when the push
            // service hasn't got the new registration yet (owner, 2026-11-24).
            // Except a push that @'s this account (`mention: true`, INDEXER_HANDOFF.md
            // 2026-11-24): the indexer sends those whatever the bell, and with every room
            // silenced on a new download it's the only way a mention reaches a closed app
            // (audit 2026-11-24 notifications). Push Notifications and Play sound still apply.
            let room = String(request.content.threadIdentifier.dropFirst("broadcast:".count))
            if let sender = userInfo["sender"] as? String, isHiddenInRoom(sender, room) {
                silence(content)
                contentHandler(content)
                return
            }
            if !isRoomBellOn(room), !Self.isTrue(userInfo["mention"]) {
                silence(content)
                contentHandler(content)
                return
            }
            // A delete for everyone takes an earlier message away: nothing to announce either.
            if isEditEnvelope(content.body) || isDeleteEnvelope(content.body) {
                content.title = ""
                content.subtitle = ""
                content.body = ""
                content.sound = nil
                content.badge = nil
                content.interruptionLevel = .passive
                contentHandler(content)
                return
            }
            content.body = publicChatPreviewText(for: content.body)
            // Who wrote it, when the push says (`sender`: every room push once the indexer sends it,
            // INDEXER_HANDOFF.md 2026-12-03; the ones that @ you already): named as K names them,
            // with their picture.
            if let sender = userInfo["sender"] as? String, Self.addressNetwork(sender) != nil {
                if let name = knownName(of: sender) { content.subtitle = name }
                soundChoice.sender = (sender, true)
            }
            // The icon's number from the count K keeps with this extension (as a chat message's),
            // not the server's: a number K doesn't know about stayed on the icon after the room
            // was read in the app (2026-11-26).
            // An APNs retry of a push already counted adds nothing (audit 2026-11-27 L11).
            if pushSeenBefore {
                content.badge = nil
            } else if let badge = incrementUnreadCountIfNeeded() {
                content.badge = NSNumber(value: badge)
            }
            contentHandler(content)
            return
        }

        // KaPosts pushes (thread-id `kaposts`, PUSH_EXTENSIONS.md §3) pass through as sent: the
        // push service skips the kinds switched off (the registration carries the switches), and
        // the app filters again while it is open.
        if request.content.threadIdentifier.hasPrefix("kaposts") {
            // Someone this account blocked or muted on KaPost: nothing shows, even if the push
            // service didn't skip it (an older registration, a server without the block list).
            let kind = Self.kaPostsKind(pushKind: userInfo["kaposts_kind"] as? String, body: request.content.body)
            // the kind, as the push service names it, when it only said so in its text: a tap and the app's filters read it
            // there once Show in Notifications hides the text (owner, 2026-12-19)
            if userInfo["kaposts_kind"] == nil, kind != "other" {
                content.userInfo["kaposts_kind"] = kind == "like" ? "vote_up" : kind == "dislike" ? "vote_down" : kind
            }
            if let actor = userInfo["actor_pubkey"] as? String, isHiddenKaPostsActor(actor) {
                silence(content)
            } else if !isKaPostsKindEnabled(kind) {
                // A kind switched off in Settings > Notifications, sent anyway (an older registration,
                // a server that doesn't honor that switch): nothing shows
                // (audit 2026-11-24 notifications).
                silence(content)
            } else if !content.title.isEmpty || !content.body.isEmpty {
                // A tip stays a Posts notice, opening the post (owner, 2026-12-14: never the tipper's chat, so being
                // tipped starts no chat): its post is only filed, so the tip's payment isn't a chat row either.
                if kind == "tip" {
                    recordKaPostsTip(request: request, userInfo: userInfo)
                    quietUnlessFirst(content, tipTxId: (userInfo["tx_id"] as? String) ?? request.identifier)
                }
                // "Posts" (owner, 2026-12-25: never KaPost; the server still titles it "KaPosts"), and the person
                // is named as K names them, not by a short address.
                content.title = localizedPushString("Posts", comment: "Title of a Posts notification")
                if let name = kaPostsActorName(userInfo["actor_pubkey"] as? String) {
                    content.subtitle = name
                }
                // the icon's number from K's own count, as for a room (above); a retry adds nothing, nor a tip's second push
                if pushSeenBefore || tipIsSecond {
                    content.badge = nil
                } else if let badge = incrementUnreadCountIfNeeded() {
                    content.badge = NSNumber(value: badge)
                }
            }
            contentHandler(content)
            return
        }

        // Received KAS (`address_activity`): a send's leftover landing on a fresh quantum-protected address of this
        // account, which K noted before it went out (`OwnChangeLedger`), says so (owner, 2026-12-10); anything else
        // shows as the push service sent it.
        if (userInfo["type"] as? String) == "address_activity" {
            // a closed Timed Vault's coins coming back: K says it once, with the total (`QuietReceives`, owner 2026-12-15)
            if let txId = (userInfo["tx_id"] as? String)?.lowercased(),
               let quiet = UserDefaults(suiteName: "group.com.kachat.app")?.dictionary(forKey: "shared_quiet_receives_v1") as? [String: Double],
               quiet[txId] != nil {
                content.title = ""
                content.subtitle = ""
                content.body = ""
                content.sound = nil
                content.badge = nil
                content.interruptionLevel = .passive
                contentHandler(content)
                return
            }
            // an address switched off, or a Cold Storage account with Alerts Off: nothing shows, as in K's bell, even
            // before the push service has the new registration (audit 2026-12-20)
            // per account (`shared_receive_silenced_v2`): an address is one account's, so any account's list may answer
            if let landed = (userInfo["address"] as? String)?.lowercased(),
               ((UserDefaults(suiteName: "group.com.kachat.app")?.dictionary(forKey: "shared_receive_silenced_v2") as? [String: [String]]) ?? [:])
                   .values.contains(where: { $0.contains(landed) }) {
                silence(content)
                contentHandler(content)
                return
            }
            describeOwnChange(content, userInfo: userInfo)
            contentHandler(content)
            return
        }

        guard let txId = userInfo["tx_id"] as? String,
              let senderAddress = userInfo["sender"] as? String,
              let messageType = userInfo["type"] as? String else {
            // Not a 1:1/group push. A public chat push whose thread-id is not the
            // `broadcast:<channel>` the spec asks for lands here, and its body is still the raw
            // on-chain content - a reply/voice/photo envelope shows as JSON (or base64) on the
            // lock screen. Tidy any body that looks like one, whatever the thread-id says.
            if isEditEnvelope(content.body) || isDeleteEnvelope(content.body) {
                content.title = ""
                content.subtitle = ""
                content.body = ""
                content.sound = nil
                content.badge = nil
                content.interruptionLevel = .passive
            } else if Self.looksLikeEnvelope(content.body) {
                content.body = publicChatPreviewText(for: content.body)
            }
            contentHandler(content)
            return
        }

        // Signed out: the key stays on the device for signing back in, but this phone shows nothing
        // until then. A failed unregister at logout can keep pushes coming.
        guard getWalletAddress() != nil else {
            content.title = ""
            content.subtitle = ""
            content.body = ""
            content.sound = nil
            content.badge = nil
            content.interruptionLevel = .passive
            contentHandler(content)
            return
        }

        NSLog("[NotificationService] Processing push: type=%@", messageType)

        // Group pushes have no reliable on-chain sender/receiver address to key the usual
        // contact-lookup/self-suppression/thread-grouping logic off (see PushEventKind's doc
        // comments on the indexer side), so they're handled by a dedicated path that builds its
        // own content from scratch rather than falling through the per-contact pipeline below.
        if messageType == "group_message" || messageType == "group_control" {
            handleGroupPush(messageType: messageType, content: content, userInfo: userInfo, txId: txId)
            return
        }

        // Get sender display name from shared contacts
        if let walletAddress = getWalletAddress(), walletAddress == senderAddress {
            content.title = ""
            content.body = ""
            content.sound = nil
            content.badge = nil
            content.interruptionLevel = .passive
            contentHandler(content)
            return
        }

        // Another network's message: the app runs on testnet (kaspatest: wallet address) and a
        // push service from mainnet still reached this device, or the reverse. The same key
        // decrypts it, so without this it would show, and be queued into the wrong network's
        // chats. Silent, and not stored.
        if let walletAddress = getWalletAddress(),
           let walletNetwork = Self.addressNetwork(walletAddress),
           let senderNetwork = Self.addressNetwork(senderAddress),
           walletNetwork != senderNetwork {
            content.title = ""
            content.subtitle = ""
            content.body = ""
            content.sound = nil
            content.badge = nil
            content.interruptionLevel = .passive
            contentHandler(content)
            return
        }

        // A blocked address rings nothing, payments included: the request rules below skip
        // payments, which let a blocked sender's payment ring while K was closed
        // (audit 2026-11-24 notifications).
        if messageType == "payment", isBlockedAddress(senderAddress) {
            silence(content)
            contentHandler(content)
            return
        }

        // Message Requests (NO_HANDSHAKE_MESSAGING.md): one "New message request" per new sender,
        // then nothing from them until the app has accepted them; nothing at all from a blocked
        // address. Payments land in your own chat and ring as before.
        if messageType != "payment", let decision = messageRequestDecision(for: senderAddress) {
            switch decision {
            case .silent:
                content.title = ""
                content.body = ""
                content.sound = nil
                content.badge = nil
                content.interruptionLevel = .passive
            case .newRequest:
                content.title = localizedPushString("New message request", comment: "Push title for the first message from someone you haven't accepted")
                content.body = String(
                    format: localizedPushString("%@ wants to chat with you.", comment: "Push body for a new message request"),
                    formatAddress(senderAddress)
                )
                content.threadIdentifier = "message_requests"
                // Play sound off keeps it quiet (audit 2026-11-24 notifications).
                content.sound = globalSoundEnabled ? .default : nil
            }
            contentHandler(content)
            return
        }

        let sharedContact = getSharedContact(address: senderAddress)
        // Who sent a 1:1 message or payment is only the push server's word here: 1:1 messages carry
        // no sender signature, and the extension can't check the transaction's inputs in time. So
        // the name and picture are shown only for K's own push server; with another one the banner
        // says "New message" (or "Received payment") until K has checked it (audit 2026-12-10-6 S1).
        if Self.pushServerIsBuiltIn {
            content.title = sharedContact?.alias ?? formatAddress(senderAddress)
            soundChoice.sender = (senderAddress, false)
        } else {
            content.title = messageType == "payment"
                ? localizedPushString("Received payment", comment: "Push title for a payment whose sender isn't checked yet")
                : localizedPushString("New message", comment: "Push title for a message whose sender isn't checked yet")
        }

        // Set thread identifier for grouping
        content.threadIdentifier = senderAddress
        // Matches AppDelegate.messageCategoryId in the main app - enables inline quick reply
        // (and the Apple Watch Reply button) on push-delivered messages.
        content.categoryIdentifier = "KACHAT_MESSAGE"

        let defaults = UserDefaults(suiteName: appGroupIdentifier)
        let defaultSoundEnabled = (defaults?.object(forKey: incomingNotificationSoundEnabledKey) as? Bool) ?? true
        let effectiveMode = effectiveNotificationMode(for: sharedContact, defaultSoundEnabled: defaultSoundEnabled)
        if effectiveMode == .off {
            content.title = ""
            content.body = ""
            content.sound = nil
            content.badge = nil
            content.interruptionLevel = .passive
            contentHandler(content)
            return
        }
        content.sound = (effectiveMode == .sound) ? .default : nil
        // A contact set to Sound rings even with Play sound off, as before; the delivering
        // closure must not take that away.
        soundChoice.contactChoseSound = sharedContact?.notificationModeOverride == EffectiveNotificationMode.sound.rawValue

        let payloadHex = userInfo["payload"] as? String
        // Debug residue (last_push_* app-group keys + the ciphertext-prefix log line) only
        // exists while the user has Verbose API Logging switched on for a diagnostics session.
        if verboseLoggingEnabled {
            if let payloadHex {
                let prefix = payloadHex.prefix(200)
                logger.info("payload len=\(payloadHex.count, privacy: .public) prefix=\(prefix, privacy: .public)")
                storeLastPushDebug(
                    payload: payloadHex,
                    messageType: messageType,
                    sender: senderAddress,
                    txId: txId
                )
            } else {
                logger.info("payload=nil")
                storeLastPushDebug(
                    payload: nil,
                    messageType: messageType,
                    sender: senderAddress,
                    txId: txId
                )
            }
        }

        var shouldIncrementUnread = defaults.map { !hasStoredTxId(txId: txId, defaults: $0) } ?? false

        // Set body based on message type
        switch messageType {
        case "contextual":
            let inlineRead = payloadHex.map { readContextualMessage(payloadHex: $0, sender: senderAddress) } ?? .unreadable
            // The indexer picks devices by who sent a message, not who it's for, so a contact's
            // message to someone else can reach this phone: it isn't ours, so it says nothing
            // and isn't queued. Being unable to read one (no key, no network) still rings.
            if case .notForThisAccount = inlineRead {
                content.title = ""
                content.body = ""
                content.sound = nil
                content.badge = nil
                content.interruptionLevel = .passive
                contentHandler(content)
                return
            }
            if case .message(let decrypted) = inlineRead {
                // Only the txId and sender are kept for the app, which fetches and decrypts the
                // message itself: the App Group plist is not encrypted at rest (and goes into
                // unencrypted backups), so the plaintext never lands there (IOS-051).
                addPendingMessage(txId: txId, sender: senderAddress, type: "contextual")
                // Payment-pool envelopes are invisible protocol messages - the banner is
                // suppressed (still queued above so the main app processes them on open), except
                // a payment_notice for a payment to our chatting address, which reads
                // "Received payment".
                // An edit envelope changes an earlier bubble in place - nothing to announce.
                // KaChat has no calls: another client's call message is dropped silently, as
                // the app does. Nor is a reaction whose emoji isn't one emoji.
                if isSilentPoolEnvelope(decrypted) || isEditEnvelope(decrypted)
                    || isCallSignal(decrypted) || isInvalidReaction(decrypted) {
                    content.title = ""
                    content.body = ""
                    content.sound = nil
                    content.badge = nil
                    content.interruptionLevel = .passive
                    contentHandler(content)
                    return
                }
                // a raised payment's notice: the first try's already rang (audit 2026-12-28)
                if isRaisedPaymentAlreadyRung(decrypted) {
                    content.title = ""
                    content.body = ""
                    content.sound = nil
                    content.badge = nil
                    content.interruptionLevel = .passive
                    contentHandler(content)
                    return
                }
                voicePartKey = Self.voicePartKey(in: decrypted, sender: senderAddress)
                if isUncountedReaction(decrypted, isOnMine: true) { shouldIncrementUnread = false }
                content.body = paymentNoticePreviewText(for: decrypted)
                    ?? reactionPreviewText(for: decrypted)
                    ?? chessPreviewText(for: decrypted)
                    ?? unwrapReplyText(decrypted)
            } else {
                // No payload on the push. Anything over 3.5KB is sent txId-only (see
                // PUSH_NOTIFICATIONS.md), and a photo compresses to 10-50KB, so EVERY photo and
                // voice message lands here - which is why they all read "New message" however
                // good the preview sniffs below are. The message is on chain and this extension
                // holds the key, so read it and say what it actually is.
                content.body = localizedPushString("New message", comment: "Fallback body for contextual push notification")
                fetchChainPreview(txId: txId, sender: senderAddress) { [weak self] read in
                    guard let self else { return }
                    switch read {
                    case .notForThisAccount:
                        content.title = ""
                        content.body = ""
                        content.sound = nil
                        content.badge = nil
                        content.interruptionLevel = .passive
                        contentHandler(content)
                        return
                    case .message(let preview):
                        if !preview.isEmpty {
                            content.body = preview
                        }
                    case .unreadable:
                        break
                    }
                    // A message that couldn't be read in time joins its sender's burst:
                    // back-to-back unreadable ones ring once. A part that was read goes by its
                    // note's tag alone.
                    if case .unreadable = read {
                        self.partBurstOwner = Self.dmBurstOwner(senderAddress)
                    }
                    self.finishContextual(
                        content: content,
                        txId: txId,
                        senderAddress: senderAddress,
                        messageType: messageType,
                        shouldIncrementUnread: shouldIncrementUnread,
                        contentHandler: contentHandler
                    )
                }
                return
            }
        case "payment":
            handlePayment(content: content, userInfo: userInfo)
            // A KaPost tip arrives as a payment push too (same txid as its "tipped your post"
            // push): it's a Posts notice, "Received a tip", opening the post, never the tipper's chat (owner,
            // 2026-12-14), and whichever of the two comes second is quiet.
            let finish = { [weak self] in
                guard let self else { return }
                self.finishContextual(content: content, txId: txId, senderAddress: senderAddress,
                                      messageType: messageType, shouldIncrementUnread: shouldIncrementUnread && !self.tipIsSecond,
                                      contentHandler: contentHandler)
            }
            if let postId = Self.knownTipPost(txId: txId) {
                applyTipAsPostsNotice(content, userInfo: userInfo, txId: txId, postId: postId, senderAddress: senderAddress)
                finish()
                return
            }
            // The push's own payload, when it carries one, answers without a request
            // (audit 2026-11-25 B18).
            // Only a whole payload does: the push service sends just the sealed part, which never says it's a tip (audit
            // 2026-12-16 T2).
            if let pushed = (userInfo["payload"] as? String)?.lowercased(),
               ["6b636861743a", "636970685f6d73673a", "kchat:", "ciph_msg:"].contains(where: pushed.hasPrefix) {
                if let postId = Self.tipPostId(payloadHex: pushed) {
                    Self.recordTip(txId: txId, postId: postId)
                    applyTipAsPostsNotice(content, userInfo: userInfo, txId: txId, postId: postId, senderAddress: senderAddress)
                }
                finish()
                return
            }
            // Else a short look at the chain (payload only): most payments aren't tips, and the
            // tip's own KaPost push words it too, so this no longer holds a payment banner for up
            // to 20 s while the API catches up.
            fetchTransactionPayload(txId: txId, deadline: Self.tipCheckDeadline) { [weak self] payloadHex in
                guard let self else { return }
                if let payloadHex, let postId = Self.tipPostId(payloadHex: payloadHex) {
                    Self.recordTip(txId: txId, postId: postId)
                    self.applyTipAsPostsNotice(content, userInfo: userInfo, txId: txId, postId: postId, senderAddress: senderAddress)
                }
                finish()
            }
            return
        case "handshake":
            content.body = localizedPushString("Started a conversation", comment: "Push body for handshake notification")
        case "audio":
            content.body = localizedPushString("Voice message", comment: "Push body for audio notification")
        default:
            content.body = localizedPushString("New message", comment: "Generic push body")
        }

        finishContextual(
            content: content,
            txId: txId,
            senderAddress: senderAddress,
            messageType: messageType,
            shouldIncrementUnread: shouldIncrementUnread,
            contentHandler: contentHandler
        )
    }

    /// Who a KaPost push's actor is on this phone: the name K shows for a contact (yours, or
    /// their .kachat name), else their .kachat name from the app's cache
    /// (`shared_identity_names`). nil leaves the server's subtitle (a KNS name or short address).
    private func kaPostsActorName(_ actorPubkey: String?) -> String? {
        guard var key = actorPubkey?.lowercased() else { return nil }
        if key.count == 66 { key = String(key.dropFirst(2)) }
        let hrp = getWalletAddress().flatMap { Self.addressNetwork($0) } ?? "kaspa"
        guard let address = Self.kaspaAddress(xOnlyPublicKeyHex: key, hrp: hrp) else { return nil }
        return knownName(of: address)
    }

    /// What K calls this address: a contact's name, else the .kachat name it has seen.
    private func knownName(of address: String) -> String? {
        if let bot = botName(of: address) { return bot }
        if let alias = getSharedContact(address: address)?.alias, !alias.isEmpty { return alias }
        let names = UserDefaults(suiteName: appGroupIdentifier)?.dictionary(forKey: "shared_identity_names") as? [String: String]
        if let name = names?[address.lowercased()], !name.isEmpty { return name }
        return nil
    }

    // MARK: - KaPost tips

    /// The app's `KaPostTipLedger` store (App Group): tip payment txid -> tipped post's txid.
    private static let tipsKey = "kapost_tips_v1"

    static func knownTipPost(txId: String) -> String? {
        (UserDefaults(suiteName: "group.com.kachat.app")?.dictionary(forKey: tipsKey) as? [String: String])?[txId.lowercased()]
    }

    static func recordTip(txId: String, postId: String) {
        guard let defaults = UserDefaults(suiteName: "group.com.kachat.app"), !txId.isEmpty, !postId.isEmpty else { return }
        var tips = (defaults.dictionary(forKey: tipsKey) as? [String: String]) ?? [:]
        let key = txId.lowercased()
        tips[key] = postId.lowercased()
        // Over the limit: others go, never the tip just filed, as the app's `KaPostTipLedger` does
        // (audit 2026-12-10-2 L15).
        if tips.count > 2000 {
            for other in tips.keys where other != key {
                tips[other] = nil
                if tips.count <= 2000 { break }
            }
        }
        defaults.set(tips, forKey: tipsKey)
    }

    /// The tipped post's txid when a transaction's payload (REST hex) is a KaPost tip:
    /// `kchat:1:tip:<pubkey>:<signature>:<post_id>:<author_pubkey>:<sealed_hex>`.
    static func tipPostId(payloadHex: String) -> String? {
        guard let data = Data(hexString: payloadHex), let text = String(data: data, encoding: .utf8),
              text.hasPrefix("kchat:1:tip:") else { return nil }
        let fields = text.dropFirst("kchat:1:tip:".count).split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 5, !fields[4].isEmpty, fields[2].count == 64 else { return nil }
        return String(fields[2]).lowercased()
    }

    /// "Received a tip: 0.2 KAS" (title: the tipper, set by the caller). The second of a tip's
    /// two pushes replaces the first quietly.
    private func applyTipWording(_ content: UNMutableNotificationContent, userInfo: [AnyHashable: Any], amountText: String? = nil) {
        let kas = amountText ?? Self.kasText(userInfo["amount"])
        if let kas {
            content.body = String(format: unitLabel(localizedPushString("Received a tip: %@ KAS", comment: "Push body for a KaPost tip; the title is who tipped")), kas)
        } else {
            content.body = localizedPushString("Received a tip", comment: "Push body for a KaPost tip, amount unknown")
        }
    }

    /// A tip comes as two pushes, its payment's and the post's, in either order: the first of them that can sound does, the other is
    /// quiet. By the tip itself, not by whether a push was seen before: one the chat's own switch had silenced, or an earlier tip on
    /// the same post, left both quiet (audit 2026-12-16 T3).
    ///
    /// Every first push is noted too, sounding or not (`push_tips_seen_v1`): with Play sound off, or the tipper on No Sound,
    /// neither push was recorded, so both bannered and both counted on the icon (audit 2026-12-17-2). A second whose first was
    /// quiet still counts nothing, and may sound.
    private func quietUnlessFirst(_ content: UNMutableNotificationContent, tipTxId: String) {
        tipIsSecond = false
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier) else { return }
        let key = "push_tips_rung_v1", seenKey = "push_tips_seen_v1", id = tipTxId.lowercased(), now = Date().timeIntervalSince1970
        var rung = ((defaults.dictionary(forKey: key) as? [String: Double]) ?? [:]).filter { now - $0.value < Self.pushArrivalsWindow }
        var seen = ((defaults.dictionary(forKey: seenKey) as? [String: Double]) ?? [:]).filter { now - $0.value < Self.pushArrivalsWindow }
        let quiet: () -> Void = {
            content.sound = nil
            content.badge = nil
            content.interruptionLevel = .passive
        }
        if rung[id] != nil {
            tipIsSecond = true
            quiet()
            return
        }
        if seen[id] != nil {
            // the other push came first but couldn't sound: it counted already; this one sounds only if it can
            tipIsSecond = true
            guard content.sound != nil else { quiet(); return }
        } else {
            seen[id] = now
            defaults.set(seen, forKey: seenKey)
        }
        guard content.sound != nil else { return }
        rung[id] = now
        defaults.set(rung, forKey: key)
    }

    /// A tip's payment push as a Posts notice (owner, 2026-12-14): "Posts", "Received a tip: 0.2 KAS", in Posts' thread,
    /// opening the tipped post. Never the tipper's chat: being tipped starts no chat. The tipper is named only for K's own
    /// push server, as a payment's sender is.
    private func applyTipAsPostsNotice(_ content: UNMutableNotificationContent, userInfo: [AnyHashable: Any],
                                       txId: String, postId: String, senderAddress: String) {
        applyTipWording(content, userInfo: userInfo)
        quietUnlessFirst(content, tipTxId: txId)
        // a Posts notice, not a message from the tipper: no picture, and no reply (audit 2026-12-17 R5)
        soundChoice.sender = nil
        content.title = localizedPushString("Posts", comment: "Title of a Posts notification")
        content.subtitle = Self.pushServerIsBuiltIn ? (knownName(of: senderAddress) ?? "") : ""
        content.threadIdentifier = "kaposts"
        content.categoryIdentifier = ""
        var info = content.userInfo
        info["postId"] = postId.lowercased()
        info["kaposts_kind"] = "tip"
        content.userInfo = info
    }

    /// A `gift_opened` push in K's words: "alice opened your gift: 5 KAS", "alice joined K with your invite.", "Your gift was
    /// returned" for one taken back. False when there's nothing to announce.
    private func describeGiftOpened(_ content: UNMutableNotificationContent, userInfo: [AnyHashable: Any], txId: String) -> Bool {
        let address = (userInfo["address"] as? String)?.lowercased() ?? ""
        let outputs = (userInfo["outputs"] as? [[String: Any]]) ?? []
        let paid: [(address: String, sompi: UInt64)] = outputs.compactMap { output in
            guard let to = (output["address"] as? String)?.lowercased() else { return nil }
            let amount = (output["amount"] as? NSNumber)?.uint64Value ?? UInt64((output["amount"] as? String) ?? "") ?? 0
            return (to, amount)
        }
        let shared = UserDefaults(suiteName: "group.com.kachat.app")
        let links = shared?.dictionary(forKey: "shared_gift_links_v1") as? [String: String]
        // only a link this phone's account gave: another account's registration (an unregister that timed out after a
        // switch) says nothing under this one (audit 2026-12-07 L13)
        guard links?[address] != nil else { return false }
        // and only the signed-in account's: the list is the whole phone's (audit 2026-12-07-2 L18); a link listed before
        // its account was kept counts as before
        if let owner = (shared?.dictionary(forKey: "shared_gift_link_owners_v1") as? [String: String])?[address],
           let me = getWalletAddress()?.lowercased(), owner != me { return false }
        let isInvite = links?[address] == "invite"
        // Sent back by this phone (a gift taken back, an invite cancelled or gone back), or paid into the shared invite
        // pot: never "opened", checked before anything else (owner, 2026-12-07: a cancelled invite read as opened).
        // A gift says it was returned (owner, 2026-12-25): silenced, the push showed the service's own "Your gift was opened."
        if (shared?.stringArray(forKey: "shared_gift_taken_back_v1") ?? []).contains(txId.lowercased()) {
            if isInvite { describeInviteReturned(content, address: address) } else { describeGiftReturned(content, userInfo: userInfo, byHand: true) }
            return true
        }
        // an invite cancelled or gone back pays the shared invite pot, never someone new (audit 2026-12-05-2 M1). Left
        // empty, the push showed the service's own "There's news about one of your links." (owner, 2026-12-26)
        if let pot = shared?.string(forKey: "shared_invite_pot_v1")?.lowercased(), paid.contains(where: { $0.address == pot }) {
            guard isInvite else { return false }
            describeInviteReturned(content, address: address)
            return true
        }
        // the largest output going home, never any: the opener picks the outputs (Desktop's audit 2026-12-07 L8)
        if let own = getWalletAddress()?.lowercased(), paid.max(by: { $0.sompi < $1.sompi })?.address == own {
            // a gift back on the giver's own address: its time ran out (owner, 2026-12-05: say so). An invite never
            // comes back here.
            guard !isInvite else { return false }
            // taken back by hand on another phone, before its time ran out: returned, but nobody "didn't open" it (audit
            // 2026-12-06 M11). The network takes a gift back on its own only from its end on, so earlier is by hand; a
            // couple of minutes' room for this phone's clock.
            let ends = (shared?.dictionary(forKey: "shared_gift_expiries_v1") as? [String: Double])?[address]
            let byHand = ends.map { Date().timeIntervalSince1970 * 1000 < $0 - 120_000 } ?? false
            describeGiftReturned(content, userInfo: userInfo, byHand: byHand)
            return true
        }
        let opener = paid.filter { $0.address != address }.max { $0.sompi < $1.sompi }?.address
        // a blocked address rings nothing, an opening included (audit 2026-12-08-3 L26)
        if let opener, isBlockedAddress(opener) { return false }
        let who = opener.flatMap { knownName(of: $0) }
        // who opened it, for K's tap (audit 2026-12-07-3 M1)
        var info = content.userInfo
        info["gift_event"] = isInvite ? "invite_opened" : "opened"
        if let opener { info["opener"] = opener }
        content.userInfo = info
        content.threadIdentifier = "gifts"
        content.subtitle = ""
        if isInvite {
            content.title = localizedPushString("Your invite was opened", comment: "")
            content.body = who.map { String(format: localizedPushString("%@ joined K with your invite.", comment: ""), $0) }
                ?? localizedPushString("Someone new is on K because of you.", comment: "")
        } else {
            // the network's unit (audit 2026-12-05-2 L13), and no ": " with nothing after it when the push has no amount
            let unit = getWalletAddress().flatMap { Self.addressNetwork($0) } == "kaspatest" ? "TKAS" : "KAS"
            let amount = Self.kasText(userInfo["taken"]).map { "\($0) \(unit)" }
            content.title = localizedPushString("Your gift was opened", comment: "")
            switch (who, amount) {
            case let (who?, amount?): content.body = String(format: localizedPushString("%@ opened your gift: %@", comment: ""), who, amount)
            case let (nil, amount?): content.body = String(format: localizedPushString("Someone opened your gift: %@", comment: ""), amount)
            case let (who?, nil): content.body = String(format: localizedPushString("%@ opened your gift.", comment: ""), who)
            case (nil, nil): content.body = localizedPushString("Someone opened your gift.", comment: "")
            }
        }
        return true
    }

    /// A gift of this account's that came home: by hand ("Your gift was returned"), or because its time ran out.
    private func describeGiftReturned(_ content: UNMutableNotificationContent, userInfo: [AnyHashable: Any], byHand: Bool) {
        let unit = getWalletAddress().flatMap { Self.addressNetwork($0) } == "kaspatest" ? "TKAS" : "KAS"
        let amount = Self.kasText(userInfo["taken"]).map { "\($0) \(unit)" } ?? unit
        content.threadIdentifier = "gifts"
        content.subtitle = ""
        // K's tap goes straight to Kaspa Gifts for this one (audit 2026-12-07-3 M1)
        var info = content.userInfo
        info["gift_event"] = "returned"
        content.userInfo = info
        if byHand {
            content.title = localizedPushString("Your gift was returned", comment: "")
            content.body = String(format: localizedPushString("%@ is yours again.", comment: ""), amount)
        } else {
            content.title = localizedPushString("Your gift has returned", comment: "")
            content.body = String(format: localizedPushString("Nobody opened your gift link, so %@ is yours again.", comment: ""), amount)
        }
    }

    /// An invite of this account's back in the shared pot: cancelled, or nobody opened it in its 30 days. Its transaction
    /// doesn't say which, so the time does (`GiftLinkWatch.expiriesKey`).
    private func describeInviteReturned(_ content: UNMutableNotificationContent, address: String) {
        let ends = (UserDefaults(suiteName: "group.com.kachat.app")?.dictionary(forKey: "shared_gift_expiries_v1") as? [String: Double])?[address]
        let ranOut = ends.map { Date().timeIntervalSince1970 * 1000 >= $0 } ?? false
        content.threadIdentifier = "gifts"
        content.subtitle = ""
        var info = content.userInfo
        info["gift_event"] = "invite_returned"
        content.userInfo = info
        content.title = localizedPushString(ranOut ? "Nobody opened your invite" : "Your invite was canceled", comment: "")
        content.body = localizedPushString("Its Kaspa went back to the shared pot.", comment: "")
    }

    /// A push's `amount` (sompi, as number or text) in KAS without trailing zeros.
    private static func kasText(_ value: Any?) -> String? {
        let sompi: UInt64?
        if let number = value as? NSNumber { sompi = number.uint64Value }
        else if let text = value as? String { sompi = UInt64(text) }
        else { sompi = nil }
        guard let sompi, sompi > 0 else { return nil }
        var kas = String(format: "%.8f", Double(sompi) / 100_000_000.0)
        while kas.hasSuffix("0") { kas.removeLast() }
        if kas.hasSuffix(".") { kas.removeLast() }
        return kas
    }

    /// A KaPost "tipped your post" push: its tip (the push's id is the tip's txid) and the post it tipped, filed, so the
    /// tip's payment is known as a tip and kept out of Chats (owner, 2026-12-14).
    private func recordKaPostsTip(request: UNNotificationRequest, userInfo: [AnyHashable: Any]) {
        let txId = request.identifier.lowercased()
        guard txId.count == 64, txId.allSatisfy({ $0.isHexDigit }),
              let postId = userInfo["postId"] as? String, postId.count == 64 else { return }
        Self.recordTip(txId: txId, postId: postId)
    }

    // MARK: - Push arrival ledger

    /// A Received push in K's words, and one for a send's own leftover (`shared_own_change_v1`, written by K's
    /// `OwnChangeLedger` before the send went out) as what happened: "Leftover Kaspa Moved", the amount gone to a fresh
    /// quantum-protected address.
    private func describeOwnChange(_ content: UNMutableNotificationContent, userInfo: [AnyHashable: Any]) {
        // Every Received push reads as K's own notice does (owner, 2026-12-10): "Received 50 KAS on kaspa:qq…", the address
        // it landed on, nothing else (the service sends "Funds received" with the address and the amount apart). The sentence is
        // the body, with no title: iOS draws a title on one line, which cut the address off (owner, 2026-12-18); the body wraps.
        if let amount = userInfo["amount_kas"] as? String, !amount.isEmpty,
           let landed = userInfo["address"] as? String, !landed.isEmpty {
            let short = landed.count > 20 ? landed.prefix(14) + "..." + landed.suffix(6) : Substring(landed)
            content.title = ""
            content.subtitle = ""
            content.body = String(format: localizedPushString("Received %@ on %@", comment: ""), "\(amount) KAS", String(short))
        }
        guard let txId = (userInfo["tx_id"] as? String)?.lowercased(),
              let address = (userInfo["address"] as? String)?.lowercased(),
              let ledger = UserDefaults(suiteName: "group.com.kachat.app")?.dictionary(forKey: "shared_own_change_v1") as? [String: Double],
              ledger["\(txId)|\(address)"] != nil else { return }
        content.title = localizedPushString("Leftover Kaspa Moved", comment: "")
        if let amount = userInfo["amount_kas"] as? String, !amount.isEmpty {
            content.body = String(format: localizedPushString("%@ KAS went to a fresh quantum-protected address.", comment: ""), amount)
        }
    }

    /// App Group ledger the app's `PushArrivals` reads: key -> arrival time. Keys are the push's
    /// `tx_id` (chats, groups, Received KAS), its request id (a room push's collapse id is the
    /// message's txid) and, for KaPost, `kaposts:<actor>|<post>|<kind>` as the app's
    /// `KaPostsBannerLedger.key` writes it. Keep the two in step.
    static let pushArrivalsKey = "push_arrivals_v1"
    private static let pushArrivalsWindow: TimeInterval = 30 * 60
    private static let pushArrivalsLimit = 500

    /// Records this push; true when one with the same txid or id already came (a KaPost tip's
    /// payment push and its "tipped your post" push share the tip's txid).
    @discardableResult
    static func recordPushArrival(request: UNNotificationRequest, userInfo: [AnyHashable: Any]) -> Bool {
        var keys: [String] = [request.identifier.lowercased()]
        if let txId = userInfo["tx_id"] as? String, !txId.isEmpty { keys.append(txId.lowercased()) }
        if request.content.threadIdentifier.hasPrefix("kaposts") {
            keys.append("kaposts:" + kaPostsKey(
                actorPubkey: userInfo["actor_pubkey"] as? String,
                postId: userInfo["postId"] as? String,
                kind: kaPostsKind(pushKind: userInfo["kaposts_kind"] as? String, body: request.content.body)
            ))
        }
        guard let defaults = UserDefaults(suiteName: "group.com.kachat.app") else { return false }
        let now = Date().timeIntervalSince1970
        var ledger = (defaults.dictionary(forKey: pushArrivalsKey) as? [String: Double]) ?? [:]
        ledger = ledger.filter { now - $0.value < pushArrivalsWindow }
        let seen = keys.contains { !$0.isEmpty && ledger[$0] != nil }
        for key in keys where !key.isEmpty { ledger[key] = now }
        if ledger.count > pushArrivalsLimit {
            let keep = ledger.sorted { $0.value > $1.value }.prefix(pushArrivalsLimit)
            ledger = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        defaults.set(ledger, forKey: pushArrivalsKey)
        return seen
    }

    /// The app's `KaPostsBannerLedger.key`.
    private static func kaPostsKey(actorPubkey: String?, postId: String?, kind: String) -> String {
        var actor = (actorPubkey ?? "").lowercased()
        if actor.count == 66 { actor = String(actor.dropFirst(2)) }
        return "\(actor)|\((postId ?? "").lowercased())|\(kind)"
    }

    /// The app's `KaPostsBannerLedger.kind(pushKind:body:)`.
    private static func kaPostsKind(pushKind: String?, body: String) -> String {
        switch pushKind {
        case "vote_up": return "like"
        case "vote_down": return "dislike"
        case "reply", "quote", "repost", "follow", "mention", "tip": return pushKind ?? "other"
        default: break
        }
        let lowered = body.lowercased()
        if lowered.contains("disliked your") { return "dislike" }
        if lowered.contains("liked your") { return "like" }
        if lowered.contains("replied to your") { return "reply" }
        if lowered.contains("quoted your") { return "quote" }
        if lowered.contains("reposted your") { return "repost" }
        if lowered.contains("followed you") { return "follow" }
        if lowered.contains("mentioned you") { return "mention" }
        if lowered.contains("tipped your") { return "tip" }
        return "other"
    }

    /// The tail every 1:1 path ends on. Factored out because the off-chain read above finishes
    /// asynchronously and has to run exactly the same bookkeeping.
    private func finishContextual(
        content: UNMutableNotificationContent,
        txId: String,
        senderAddress: String,
        messageType: String,
        shouldIncrementUnread: Bool,
        contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        // Always hand the id to the app (the queue ignores duplicates). Only queuing when the
        // preview failed left every photo, voice and long message - whose preview is read from
        // the chain - for the app to stumble on later: missing from the chat list until that
        // chat was opened.
        addPendingMessage(txId: txId, sender: senderAddress, type: messageType)

        // A long voice note or multi-part photo is ONE message: the first of its parts to
        // arrive (part 1, or whichever comes first) rings and counts. A later part can't be
        // withheld - that needs the com.apple.developer.usernotifications.filtering entitlement,
        // which this extension doesn't have - so it is delivered passive (no sound, no screen
        // wake, no badge) in the same thread, and the quiet one before it is removed, leaving at
        // most the first banner and one quiet entry per note. Parts that couldn't be read off
        // chain are matched by sender instead (`isLaterPartPush`).
        if isLaterPartPush() {
            content.sound = nil
            content.interruptionLevel = .passive
            content.badge = nil
            // The app, in the foreground, lists it without a banner (AppDelegate.willPresent).
            content.userInfo["kachat_quiet_voice_part"] = true
            contentHandler(content)
            return
        }

        if shouldIncrementUnread, let badge = incrementUnreadCountIfNeeded() {
            content.badge = NSNumber(value: badge)
        }

        contentHandler(content)
    }

    /// True for the first part of a long voice note to reach this device (it may announce
    /// itself), false for every later one. A later part records this push's id and removes the
    /// quiet notification the previous later part left. Bounded to the newest 50 notes.
    private func claimVoicePartBanner(key: String) -> Bool {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier) else { return true }
        var ledger = (defaults.array(forKey: voicePartBannersKey) as? [[String]]) ?? []
        guard let index = ledger.firstIndex(where: { $0.first == key }) else {
            ledger.append([key])
            if ledger.count > 50 { ledger.removeFirst(ledger.count - 50) }
            defaults.set(ledger, forKey: voicePartBannersKey)
            return true
        }
        let earlierQuiet = Array(ledger[index].dropFirst())
        if !earlierQuiet.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: earlierQuiet)
        }
        ledger[index] = [key] + (requestIdentifier.map { [$0] } ?? [])
        defaults.set(ledger, forKey: voicePartBannersKey)
        return false
    }

    /// True when this push is a later part of a note or burst that already rang: a tagged part
    /// whose note was announced (`claimVoicePartBanner`), or an unreadable payload-less push
    /// that follows another from the same owner within `partBurstWindow`
    /// (`claimPartBurstBanner`). Only one of the two is ever set for a push. Claims its ledger,
    /// so call it once per push.
    private func isLaterPartPush() -> Bool {
        let firstOfNote = voicePartKey.map { claimVoicePartBanner(key: $0) } ?? true
        let firstOfBurst = partBurstOwner.map { claimPartBurstBanner(owner: $0) } ?? true
        return !firstOfNote || !firstOfBurst
    }

    /// True for the first unreadable payload-less push from `owner` in a while, false for one
    /// that follows another within `partBurstWindow`. A later one records this push's id and
    /// removes the quiet notification the one before it left. Parts whose chain read failed
    /// carry no tag to match, so this is what keeps them to one banner. Two separate unreadable
    /// messages from one sender within the window also ring once, which is acceptable: the app
    /// shows both.
    private func claimPartBurstBanner(owner: String) -> Bool {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier) else { return true }
        let now = Date().timeIntervalSince1970
        var bursts = (defaults.dictionary(forKey: partBurstsKey) as? [String: [String: Any]]) ?? [:]
        bursts = bursts.filter { now - (($0.value["t"] as? Double) ?? 0) < Self.partBurstWindow }
        guard let earlier = bursts[owner] else {
            bursts[owner] = ["t": now, "q": [String]()]
            defaults.set(bursts, forKey: partBurstsKey)
            return true
        }
        if let earlierQuiet = earlier["q"] as? [String], !earlierQuiet.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: earlierQuiet)
        }
        bursts[owner] = ["t": now, "q": requestIdentifier.map { [$0] } ?? [String]()]
        defaults.set(bursts, forKey: partBurstsKey)
        return false
    }

    private static func dmBurstOwner(_ sender: String) -> String {
        "dm:\(sender.lowercased())"
    }

    private static func groupBurstOwner(_ blindedGroupIdHex: String?) -> String {
        "group:\((blindedGroupIdHex ?? "").lowercased())"
    }

    /// "sender|id|count" of a long voice note's part, read from the head of the decrypted
    /// media-file JSON (the app's `VoicePartTag.sniff`); nil for anything else or a malformed tag.
    static func voicePartKey(in text: String, sender: String) -> String? {
        guard text.first == "{" else { return nil }
        let head = String(text.prefix(2048))
        // `voicePart` on a voice note, `mediaPart` on a multi-part photo's chunk.
        let tagKey: String
        if head.contains("\"mimeType\":\"audio/") {
            tagKey = "\"voicePart\":"
        } else if head.contains("\"mimeType\":\"image/") {
            tagKey = "\"mediaPart\":"
        } else {
            return nil
        }
        guard let keyRange = head.range(of: tagKey),
              let close = head[keyRange.upperBound...].firstIndex(of: "}") else { return nil }
        let objectText = String(head[keyRange.upperBound...close])
        guard let data = objectText.data(using: .utf8),
              let part = voicePart(from: try? JSONSerialization.jsonObject(with: data)) else { return nil }
        return "\(sender.lowercased())|\(part.id)|\(part.count)"
    }

    /// The app's `VoicePartTag` rules: a hex id of 16...64 characters, count 2...12, index
    /// 1...count. Anything else is no tag.
    static func voicePart(from object: Any?) -> (id: String, index: Int, count: Int)? {
        guard let dict = object as? [String: Any],
              let id = (dict["id"] as? String)?.lowercased(),
              (16...64).contains(id.count),
              id.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let indexNumber = dict["index"] as? NSNumber, CFGetTypeID(indexNumber) != CFBooleanGetTypeID(),
              let countNumber = dict["count"] as? NSNumber, CFGetTypeID(countNumber) != CFBooleanGetTypeID(),
              indexNumber.doubleValue == indexNumber.doubleValue.rounded(),
              countNumber.doubleValue == countNumber.doubleValue.rounded() else { return nil }
        let index = indexNumber.intValue
        let count = countNumber.intValue
        guard (2...12).contains(count), (1...count).contains(index) else { return nil }
        return (id, index, count)
    }

    /// This worker's push, about to run out of time (`serviceExtensionTimeWillExpire`).
    private func expire() {
        // Called just before the extension is terminated. Whatever we hand back here is the
        // SERVER's payload, not ours - decryption never finished - so at minimum make its title
        // legible rather than a full wrapped address.
        if let contentHandler = contentHandler, let bestAttemptContent = bestAttemptContent {
            sanitizeUnprocessedTitle(bestAttemptContent)
            contentHandler(bestAttemptContent)
        }
    }

    // MARK: - Message Handlers

    /// A payment in a chat: the title is who sent it (set by the caller), the body says what -
    /// "Sent you 1.5 KAS", the amount without trailing zeros.
    private func handlePayment(content: UNMutableNotificationContent, userInfo: [AnyHashable: Any]) {
        let sompi: UInt64?
        if let value = userInfo["amount"] as? UInt64 {
            sompi = value
        } else if let text = userInfo["amount"] as? String, let value = UInt64(text) {
            sompi = value
        } else if let number = userInfo["amount"] as? NSNumber {
            sompi = number.uint64Value
        } else {
            sompi = nil
        }
        guard let sompi, sompi > 0 else {
            content.body = localizedPushString("Sent you a payment", comment: "Push body for an incoming payment, amount unknown")
            return
        }
        var kas = String(format: "%.8f", Double(sompi) / 100_000_000.0)
        while kas.hasSuffix("0") { kas.removeLast() }
        if kas.hasSuffix(".") { kas.removeLast() }
        let format = unitLabel(localizedPushString("Sent you %@ KAS", comment: "Push body for an incoming payment; the title is who sent it"))
        content.body = String(format: format, kas)
    }

    // MARK: - Group Push Handling

    private func handleGroupPush(
        messageType: String,
        content: UNMutableNotificationContent,
        userInfo: [AnyHashable: Any],
        txId: String
    ) {
        // Another network's group push (a device registered with both push services, the app
        // now on the other network): silent, like a 1:1 one - no banner, no badge, no catch-up.
        if isOtherNetwork(userInfo["sender"] as? String) {
            suppressGroupNotification(content)
            return
        }
        handleGroupPushResolved(messageType: messageType, content: content, userInfo: userInfo, txId: txId)
    }

    /// Whether `address` names a different network than the wallet signed in here. Unknown
    /// (no address, or no prefix) is not "other".
    private func isOtherNetwork(_ address: String?) -> Bool {
        guard let address, let walletAddress = getWalletAddress(),
              let walletNetwork = Self.addressNetwork(walletAddress),
              let otherNetwork = Self.addressNetwork(address) else { return false }
        return walletNetwork != otherNetwork
    }

    /// The real body. Re-entered once, with `payload` filled in, when the push arrived without
    /// one and the message was read off chain instead - see the branch below.
    private func handleGroupPushResolved(
        messageType: String,
        content: UNMutableNotificationContent,
        userInfo: [AnyHashable: Any],
        txId: String
    ) {
        let defaults = UserDefaults(suiteName: appGroupIdentifier)
        let defaultSoundEnabled = (defaults?.object(forKey: incomingNotificationSoundEnabledKey) as? Bool) ?? true
        var shouldIncrementUnread = defaults.map { !hasStoredTxId(txId: txId, defaults: $0) } ?? false

        // The push is the only banner source: the main app posts none of its own for the
        // messages it discovers itself.
        content.threadIdentifier = "group"

        if messageType == "group_message" {
            // A group photo hits the same wall a 1:1 photo does: over 3.5KB, so the push carries
            // no payload and there is nothing to decrypt. Read it off chain first, exactly as the
            // 1:1 path does, so a group photo says what it is instead of "New group message".
            // Only once: a read that came back empty re-enters with no payload and must fall
            // through to the fallback, not fetch again.
            if userInfo["payload"] == nil, !readOffChain,
               userInfo["blinded_group_id"] is String {
                fetchGroupChainPayload(txId: txId) { [weak self] chainPayloadHex in
                    guard let self else { return }
                    self.readOffChain = true
                    var enriched = userInfo
                    // The API's payload is hex of the whole on-chain string; the push's is what
                    // follows the `kchat:1:gcomm:` prefix.
                    if let body = chainPayloadHex.flatMap(Self.groupMessageBody(fromChainPayload:)) {
                        enriched["payload"] = body
                    }
                    self.handleGroupPushResolved(
                        messageType: messageType,
                        content: content,
                        userInfo: enriched,
                        txId: txId
                    )
                }
                return
            }
            guard let blindedGroupIdHex = userInfo["blinded_group_id"] as? String,
                  let payloadHex = userInfo["payload"] as? String,
                  let match = decryptGroupMessage(blindedGroupIdHex: blindedGroupIdHex, payloadHex: payloadHex) else {
                // Can't identify/decrypt this one locally (e.g. just added to the group and the
                // roster hasn't synced to the App Group yet). DON'T blank it - when the app is
                // fully terminated this is the only code that runs, so blanking means the user
                // sees NOTHING at all. Show the server's generic "Group chat / New group message"
                // fallback instead; the main app's catch-up sync loads the real content on open.
                //
                // EXCEPT when every group this device knows about is silenced or mentions-only.
                // This branch used to notify unconditionally, which is how "only notify if I'm
                // mentioned" still produced banners: an undecryptable push cannot be checked for a
                // mention, so it sailed past the rule as a generic "New message" - exactly what
                // the setting promises will not happen. If no group here would have allowed it,
                // the answer is the same whichever group it turns out to be.
                if allGroupsSuppressUnidentifiedPushes() {
                    suppressGroupNotification(content)
                    addPendingMessage(txId: txId, sender: "group", type: messageType)
                    return
                }
                // The push's blinded id names its group even when the message can't be read: a
                // silenced group stays silent, and a mentions-only one too, since an unread
                // message can't be checked for a mention. Before, one unrestricted group anywhere
                // let every unreadable push from a mentions-only group ring as "New group
                // message" (audit 2026-11-24 notifications). Unidentified: as before.
                if let blindedGroupIdHex = userInfo["blinded_group_id"] as? String,
                   restrictedGroupOwning(blindedGroupIdHex: blindedGroupIdHex) != nil {
                    suppressGroupNotification(content)
                    addPendingMessage(txId: txId, sender: "group", type: messageType)
                    return
                }
                // Read off chain and still unreadable (most often: not on the API yet after
                // every retry): back-to-back ones from this sender in this group (the blinded id
                // is per group and sender) ring once, as parts would.
                if readOffChain {
                    partBurstOwner = Self.groupBurstOwner(userInfo["blinded_group_id"] as? String)
                }
                deliverGroupFallback(content: content, senderAddress: userInfo["sender"] as? String,
                                     soundEnabled: defaultSoundEnabled,
                                     shouldIncrementUnread: shouldIncrementUnread,
                                     txId: txId, messageType: messageType)
                return
            }
            // `inGroup: !reactionTargetsMine`: when the shared own-txId list proves the reaction
            // targets MY message, use the 1:1 "to your message" wording instead of the neutral
            // "a message" fallback.
            // An edit changes an earlier bubble in place - nothing to announce. Nor does a
            // call message: KaChat has no calls. Nor a reaction whose emoji isn't one emoji.
            if isEditEnvelope(match.plaintext) || isMemberStatusEnvelope(match.plaintext)
                || isCallSignal(match.plaintext) || isInvalidReaction(match.plaintext) {
                suppressGroupNotification(content)
                return
            }
            // the decrypted sender is the other network's (the push carried no sender to check)
            if isOtherNetwork(match.senderAddress) {
                suppressGroupNotification(content)
                return
            }
            let reactionTargetsMine = isReactionToMyMessage(match.plaintext)
            if isUncountedReaction(match.plaintext, isOnMine: reactionTargetsMine) { shouldIncrementUnread = false }
            let displayBody = reactionPreviewText(for: match.plaintext, inGroup: !reactionTargetsMine)
                ?? chessPreviewText(for: match.plaintext)
                ?? unwrapReplyText(match.plaintext)
            // "Only Notify if I'm Mentioned" - a reply to one of MY messages counts the same as
            // an explicit @mention (checked against the raw, still-wrapped plaintext, since
            // `displayBody` already dropped the reply envelope down to just its own text), and so
            // does a reaction TO one of my messages (personal). Still
            // stored/decryptable/visible once the app is opened either way (this only suppresses
            // the push banner itself), matching how muting a member (enforced earlier, at
            // push-registration time on the main app side) still lets their messages show up.
            // Silent wins over the finer rule below it.
            if isSilentEnabled(groupId: match.groupId) {
                suppressGroupNotification(content)
                addPendingMessage(txId: txId, sender: "group", type: messageType)
                return
            }
            if isMentionsOnlyEnabled(groupId: match.groupId),
               !reactionTargetsMine, !mentionsMe(displayBody), !isReplyToMe(match.plaintext) {
                suppressGroupNotification(content)
                addPendingMessage(txId: txId, sender: "group", type: messageType)
                return
            }
            // Prefer a 1:1 contact alias (most likely to be current/deliberate) over the
            // group-roster displayName snapshot (set once, from whoever added this member, at
            // add-time - see GroupMember.displayName), over a shortened address as a last resort.
            let senderName = getSharedContact(address: match.senderAddress)?.alias
                ?? match.senderDisplayName
                ?? formatAddress(match.senderAddress)
            content.title = match.groupName
            content.subtitle = senderName
            soundChoice.sender = (match.senderAddress, true)
            // "@kaspa:qq…" mentions (the group wire format) read as names (2026-11-24)
            content.body = mentionsAsNames(displayBody)
            content.threadIdentifier = "group:\(match.groupId)"
            // A long voice note in a group: keyed by (group, sender, voicePart.id), as the app.
            voicePartKey = Self.voicePartKey(in: match.plaintext, sender: "group:\(match.groupId.lowercased())|\(match.senderAddress)")
            content.categoryIdentifier = "KACHAT_MESSAGE"
            content.sound = defaultSoundEnabled ? .default : nil
        } else {
            // A big control message (a group photo, a root with a long roster) comes without a
            // payload: read it off chain once, so a new group's invite can still announce itself.
            if userInfo["payload"] == nil, !readOffChain {
                fetchGroupChainPayload(txId: txId) { [weak self] chainPayloadHex in
                    guard let self else { return }
                    self.readOffChain = true
                    var enriched = userInfo
                    if let hex = chainPayloadHex.flatMap(Self.controlCiphertextHex(fromChainPayload:)) {
                        enriched["payload"] = hex
                    }
                    self.handleGroupPushResolved(
                        messageType: messageType,
                        content: content,
                        userInfo: enriched,
                        txId: txId
                    )
                }
                return
            }
            // Only an invite to a new group announces itself. Everything else a control message
            // carries - a key rotation when members change, a rename or photo, an invite accept
            // or reject, a delete marker - updates the group quietly, as does one this
            // extension can't read: no sound, no badge, nothing on the lock screen. The app
            // applies it on its next sync.
            // A quantum-safe group's keys (a box only the account's words open, QUANTUM_SAFE_CHATS.md section 9): never
            // readable here. One from someone who isn't the admin of a group held here, nor this account, can only be an
            // invite: announced without the group's name, by the same rules as one that's read.
            if let payloadHex = userInfo["payload"] as? String,
               let sealed = Data(hexString: Self.stripControlRecipient(payloadHex)),
               sealed.count >= 4, sealed.prefix(3) == NotificationQuantumSafe.magic {
                let sender = (userInfo["sender"] as? String)?.lowercased() ?? ""
                let me = getWalletAddress()?.lowercased() ?? ""
                // too short to hold a group's keys and its members: a removal notice or the like, never an invite. Someone taken
                // out of a group they had deleted was told they were invited (audit 2026-12-29)
                guard sealed.count >= Self.smallestSealedInviteBytes, !sender.isEmpty, sender != me,
                      !getSharedGroups().contains(where: { $0.adminAddress.lowercased() == sender }),
                      let adminKey = Self.xOnlyKey(ofAddress: sender) else {
                    suppressGroupNotification(content)
                    addPendingMessage(txId: txId, sender: "group", type: messageType)
                    return
                }
                let adminSigningPub = adminKey.map { String(format: "%02x", $0) }.joined()
                if isBlockedGroupAdmin(adminSigningPub) || !claimGroupInviteBannerSlot(adminSigningPub: adminSigningPub) {
                    suppressGroupNotification(content)
                    addPendingMessage(txId: txId, sender: "group", type: messageType)
                    return
                }
                content.title = localizedPushString("New message request", comment: "Push title for the first message from someone new")
                content.body = localizedPushString("You were invited to a group chat", comment: "Push body for being invited to a quantum-safe group, whose name can't be read here")
                content.threadIdentifier = "group_requests"
                content.sound = defaultSoundEnabled ? .default : nil
            } else {
            guard let payloadHex = userInfo["payload"] as? String,
                  let control = decryptGroupControlForName(payloadHex: payloadHex) else {
                suppressGroupNotification(content)
                addPendingMessage(txId: txId, sender: "group", type: messageType)
                return
            }
            // Being added is only a request, announced once: nothing for a group you're already in
            // (a new root just rotates its keys), one already waiting, or one you rejected. Waiting
            // and rejected go by admin: someone else's offer of this id can't silence the real one.
            let handled = defaults?.stringArray(forKey: "handled_group_invites") ?? []
            if handled.contains(control.groupId) || handled.contains("\(control.groupId):\(control.adminSigningPub)") || getSharedGroups().contains(where: { $0.groupId == control.groupId }) {
                suppressGroupNotification(content)
                addPendingMessage(txId: txId, sender: "group", type: messageType)
                return
            }
            // Someone you rejected stays ignored (the app drops the invite too), and one admin
            // can't fill the lock screen by inviting you to many groups: one banner a day each.
            if isBlockedGroupAdmin(control.adminSigningPub) || !claimGroupInviteBannerSlot(adminSigningPub: control.adminSigningPub) {
                suppressGroupNotification(content)
                addPendingMessage(txId: txId, sender: "group", type: messageType)
                return
            }
            content.title = localizedPushString("New message request", comment: "Push title for the first message from someone new")
            let format = localizedPushString("You were invited to \"%@\"", comment: "Push body for being invited to a group")
            // The name is the inviter's, unbounded and signed by nobody who has to care.
            let groupName = control.name.count > Self.maxGroupInviteNameLength
                ? String(control.name.prefix(Self.maxGroupInviteNameLength)) + "\u{2026}"
                : control.name
            content.body = String(format: format, groupName)
            // Tapping opens Message Requests (KaChatApp's didReceive): there's no group to open yet.
            content.threadIdentifier = "group_requests"
            content.sound = defaultSoundEnabled ? .default : nil
            }
        }

        // A later part of a long voice note or photo rings no second time: passive, no badge,
        // and the quiet entry of the part before it removed (see `finishContextual`).
        if isLaterPartPush() {
            content.sound = nil
            content.interruptionLevel = .passive
            content.badge = nil
            content.userInfo["kachat_quiet_voice_part"] = true
            addPendingMessage(txId: txId, sender: "group", type: messageType)
            contentHandler?(content)
            return
        }

        if shouldIncrementUnread, let badge = incrementUnreadCountIfNeeded() {
            content.badge = NSNumber(value: badge)
        }
        addPendingMessage(txId: txId, sender: "group", type: messageType)
        contentHandler?(content)
    }

    private static let maxGroupInviteNameLength = 60
    /// A box's own 1,156 bytes (QUANTUM_SAFE_CHATS.md section 9) and 600 of what's in it: a removal notice is about 430, an
    /// invite's keys, two members and signature at least 700.
    private static let smallestSealedInviteBytes = 1_156 + 600
    /// How long one admin's invite banner holds off their next, and how many admins are remembered.
    private static let groupInviteBannerInterval: TimeInterval = 24 * 60 * 60
    private static let groupInviteBannerAdminLimit = 500

    /// Whether this invite's admin is on the app's blocked list. The list is by address, so the
    /// admin's address is worked out from the signing key the root was verified against.
    private func isBlockedGroupAdmin(_ adminSigningPub: String) -> Bool {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier),
              let wallet = getWalletAddress() else { return false }
        // Lists written for another account don't apply to this one.
        if let listsWallet = defaults.string(forKey: "chat_requests_wallet"), listsWallet != wallet { return false }
        guard let hrp = Self.addressNetwork(wallet),
              let address = Self.kaspaAddress(xOnlyPublicKeyHex: adminSigningPub, hrp: hrp) else { return false }
        return Set(defaults.stringArray(forKey: "chat_blocked_addresses") ?? []).contains(address)
    }

    /// True the first time an admin may ring this account today. Per wallet, like the message
    /// request record, so another account on this phone still gets its own first banner.
    private func claimGroupInviteBannerSlot(adminSigningPub: String) -> Bool {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier),
              let wallet = getWalletAddress() else { return true }
        let key = "group_invite_banner_admins"
        let entry = "\(wallet.lowercased())|\(adminSigningPub)"
        let now = Date().timeIntervalSince1970
        var rung = defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
        if let last = rung[entry], now - last < Self.groupInviteBannerInterval { return false }
        rung[entry] = now
        if rung.count > Self.groupInviteBannerAdminLimit {
            for oldest in rung.sorted(by: { $0.value < $1.value }).prefix(rung.count - Self.groupInviteBannerAdminLimit) {
                rung.removeValue(forKey: oldest.key)
            }
        }
        defaults.set(rung, forKey: key)
        return true
    }

    /// A gift request's note (`kchat:1:giftask:`, the app's `GiftRequestNote`): opened with this account's key and its
    /// signature checked against the address it names. Its message, or nil when it doesn't open or check out.
    private func openGiftRequest(payloadHex: String, pot: String) -> (address: String, message: String)? {
        let prefix = Data("kchat:1:giftask:".utf8).map { String(format: "%02x", $0) }.joined()
        let hex = payloadHex.lowercased()
        guard hex.hasPrefix(prefix), hex.count <= 2_800, let privateKey = loadPrivateKey(),
              let text = try? NotificationCipher.decryptHex(String(hex.dropFirst(prefix.count)), privateKey: privateKey),
              let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let a = (json["a"] as? String)?.lowercased(), let m = json["m"] as? String, let d = json["d"] as? String,
              let s = json["s"] as? String, let signature = Data(hexString: s),
              let key = Self.xOnlyKey(ofAddress: a),
              let schnorr = try? P256K.Schnorr.SchnorrSignature(dataRepresentation: signature) else { return nil }
        var digest = [UInt8](SHA256.hash(data: Data("kachat-giftask-v1|\(pot)|\(a)|\(m)|\(d)".utf8)))
        guard P256K.Schnorr.XonlyKey(dataRepresentation: key).isValid(schnorr, for: &digest) else { return nil }
        return (a, String(m.prefix(100)))
    }

    /// The x-only key of a schnorr Kaspa address, checked by encoding it back.
    private static func xOnlyKey(ofAddress address: String) -> Data? {
        let parts = address.split(separator: ":")
        guard parts.count == 2, parts[1].count > 8 else { return nil }
        let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
        var accumulator: UInt32 = 0
        var bits = 0
        var bytes: [UInt8] = []
        for char in parts[1].dropLast(8) {
            guard let value = charset.firstIndex(of: char) else { return nil }
            accumulator = (accumulator << 5) | UInt32(value)
            bits += 5
            while bits >= 8 {
                bits -= 8
                bytes.append(UInt8((accumulator >> UInt32(bits)) & 0xff))
            }
        }
        guard bytes.count >= 33, bytes[0] == 0 else { return nil }
        let key = Data(bytes[1..<33])
        let keyHex = key.map { String(format: "%02x", $0) }.joined()
        guard kaspaAddress(xOnlyPublicKeyHex: keyHex, hrp: String(parts[0])) == address else { return nil }
        return key
    }

    /// A schnorr public key's Kaspa address (version 0, then the key, in Kaspa's bech32). The
    /// extension doesn't compile the app's `Bech32`, like `Models.swift` (see `formatAddress`).
    private static func kaspaAddress(xOnlyPublicKeyHex: String, hrp: String) -> String? {
        guard let key = Data(hexString: xOnlyPublicKeyHex), key.count == 32 else { return nil }
        var values: [UInt8] = []
        var accumulator: UInt32 = 0
        var bits = 0
        for byte in [UInt8(0)] + Array(key) {
            accumulator = (accumulator << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                values.append(UInt8((accumulator >> UInt32(bits)) & 31))
            }
        }
        if bits > 0 { values.append(UInt8((accumulator << UInt32(5 - bits)) & 31)) }

        let generator: [UInt64] = [0x98f2bc8e61, 0x79b76d99e2, 0xf33e5fb3c4, 0xae2eabe2a8, 0x1e4f43e470]
        var checksumInput = hrp.utf8.map { $0 & 0x1f }
        checksumInput.append(0)
        checksumInput.append(contentsOf: values)
        checksumInput.append(contentsOf: [UInt8](repeating: 0, count: 8))
        var check: UInt64 = 1
        for value in checksumInput {
            let top = check >> 35
            check = ((check & 0x07ffffffff) << 5) ^ UInt64(value)
            for index in 0..<5 where (top >> UInt64(index)) & 1 == 1 {
                check ^= generator[index]
            }
        }
        check ^= 1
        for index in 0..<8 {
            values.append(UInt8((check >> UInt64(5 * (7 - index))) & 31))
        }

        let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
        return hrp + ":" + String(values.map { charset[Int($0)] })
    }

    private func suppressGroupNotification(_ content: UNMutableNotificationContent) {
        content.title = ""
        content.body = ""
        content.sound = nil
        content.badge = nil
        content.interruptionLevel = .passive
        contentHandler?(content)
    }

    /// Can't-decrypt fallback for a group push. The server always ships a visible "Group chat" /
    /// "New group message" alert in `request.content`, so we keep (or restore) that visible banner
    /// rather than blanking it - otherwise a fully-terminated device shows nothing at all for group
    /// chats. The real, decrypted content is loaded by the main app's catch-up sync on open (a
    /// pending-message marker is recorded here). Distinct from `suppressGroupNotification`, which is
    /// the deliberate mentions-only-mode suppression and must stay silent.
    private func deliverGroupFallback(
        content: UNMutableNotificationContent,
        senderAddress: String?,
        soundEnabled: Bool,
        shouldIncrementUnread: Bool,
        txId: String,
        messageType: String
    ) {
        // ALWAYS override the title: the server default is the raw sender ADDRESS, which must never
        // leak into the banner (this was showing "kaspa:..." instead of a name). Use a friendly
        // group title + the resolved sender name as subtitle - alias (which is the contact's KNS
        // primary name when auto-aliased, else the name you gave them) or a shortened address -
        // mirroring the decrypt-success branch so a can't-decrypt-yet push still reads correctly.
        content.title = localizedPushString("Group chat", comment: "Fallback title for an undecryptable group push")
        if let senderAddress, !senderAddress.isEmpty {
            content.subtitle = getSharedContact(address: senderAddress)?.alias ?? formatAddress(senderAddress)
            soundChoice.sender = (senderAddress, true)
        }
        let bodyKey = messageType == "group_control" ? "Group update" : "New group message"
        content.body = localizedPushString(bodyKey, comment: "Fallback body for an undecryptable group push")
        content.threadIdentifier = "group"
        // An unreadable part of a photo or voice note after the first: quiet, as in
        // `handleGroupPushResolved`.
        if partBurstOwner != nil, isLaterPartPush() {
            content.sound = nil
            content.interruptionLevel = .passive
            content.badge = nil
            content.userInfo["kachat_quiet_voice_part"] = true
            addPendingMessage(txId: txId, sender: "group", type: messageType)
            contentHandler?(content)
            return
        }
        content.sound = soundEnabled ? .default : nil
        if shouldIncrementUnread, let badge = incrementUnreadCountIfNeeded() {
            content.badge = NSNumber(value: badge)
        }
        addPendingMessage(txId: txId, sender: "group", type: messageType)
        contentHandler?(content)
    }

    private struct GroupMessageMatch {
        let groupId: String
        let groupName: String
        let plaintext: String
        let senderAddress: String
        let senderDisplayName: String?
    }

    private func decryptGroupMessage(blindedGroupIdHex: String, payloadHex: String) -> GroupMessageMatch? {
        guard let targetBlindedId = Data(hexString: blindedGroupIdHex) else { return nil }
        let payloadString = (payloadHex.hasPrefix("kchat:1:gcomm:") || payloadHex.hasPrefix("ciph_msg:1:gcomm:"))
            ? payloadHex
            : "kchat:1:gcomm:" + payloadHex
        guard let parsed = NotificationGroupCipher.parseGroupMessagePayload(payloadString),
              parsed.blindedGroupId == targetBlindedId else { return nil }

        for group in getSharedGroups() {
            // only a group the sender is in: loading a bag is a Keychain read plus a Secure
            // Enclave unwrap, inside the extension's time budget
            guard group.members.contains(where: { Data(hexString: $0.xOnlyPubKeyHex) == parsed.senderPubKey }),
                  let bag = loadGroupBag(groupId: group.groupId),
                  let blindingKey = Data(hexString: bag.blindingKey),
                  let groupIdData = Data(hexString: group.groupId) else { continue }

            for member in group.members {
                guard let memberPubKey = Data(hexString: member.xOnlyPubKeyHex),
                      memberPubKey == parsed.senderPubKey else { continue }
                let candidate = NotificationGroupCipher.deriveBlindedGroupId(blindingKey: blindingKey, memberXOnlyPubKey: memberPubKey)
                guard candidate == parsed.blindedGroupId else { continue }
                guard NotificationGroupCipher.deriveSenderId(senderAddress: member.address) == parsed.senderId else { continue }

                let aad = NotificationGroupCipher.buildMessageAAD(
                    groupId: groupIdData, epoch: parsed.epoch, senderId: parsed.senderId, msgId: parsed.msgId
                )
                guard NotificationGroupCipher.verify(
                    parsed.signature, message: aad + parsed.ciphertext, xOnlyPublicKey: parsed.senderPubKey
                ) else { return nil }

                // the epoch's root, then any other it had (`GroupBag.replacedRoots`)
                let roots = [groupRootEpoch(epoch: parsed.epoch, bag: bag, groupId: groupIdData)].compactMap { $0 }
                    + (bag.replacedRoots?[String(parsed.epoch)] ?? []).compactMap { Data(hexString: $0) }
                guard let plaintext = roots.lazy.compactMap({ root in
                    try? NotificationGroupCipher.decryptMessage(
                        ciphertextWithTag: parsed.ciphertext, groupRootEpoch: root, groupId: groupIdData,
                        epoch: parsed.epoch, senderId: parsed.senderId, msgId: parsed.msgId
                    )
                }).first else { return nil }

                return GroupMessageMatch(
                    groupId: group.groupId,
                    groupName: group.name,
                    plaintext: plaintext,
                    senderAddress: member.address,
                    senderDisplayName: member.displayName
                )
            }
        }
        return nil
    }

    /// Attempts an ECIES decrypt of a `gctl_root` control payload with the wallet's own private
    /// key (only the intended recipient's key succeeds - every other device's attempt fails
    /// silently, exactly like the main app's `handleIncomingControlMessage`). Deliberately does
    /// NOT persist the resulting group/roster locally (this target has no Core Data access) -
    /// the main app's catch-up sync re-fetches and applies the same `gctl_root` next time it
    /// runs, so this only needs to recover the group name for the notification body.
    private func decryptGroupControlForName(payloadHex: String) -> (name: String, groupId: String, adminSigningPub: String)? {
        guard let privateKey = loadPrivateKey() else { return nil }
        let ciphertextHex = Self.stripControlRecipient(payloadHex)
        guard let plaintext = try? NotificationCipher.decryptHex(ciphertextHex, privateKey: privateKey),
              let jsonData = plaintext.data(using: .utf8) else { return nil }
        guard let rootPayload = try? JSONDecoder().decode(NotificationGroupCipher.GroupRootPayload.self, from: jsonData),
              rootPayload.type == "gctl_root",
              NotificationGroupCipher.verifyRootPayload(rootPayload) else { return nil }
        return (rootPayload.name, rootPayload.groupId.lowercased(), rootPayload.adminSigningPub.lowercased())
    }

    /// Mirrors `GroupChatService.rootEpoch`, including the `previousRoots` archive: a member who
    /// kept the old root can still read the old messages, and for a non-admin that archive is the
    /// only way, since the seed fallback below exists only for the admin.
    private func groupRootEpoch(epoch: UInt64, bag: SharedGroupBag, groupId: Data) -> Data? {
        if epoch == bag.currentEpoch, let root = Data(hexString: bag.groupRootEpoch) {
            return root
        }
        if let archived = bag.previousRoots?[String(epoch)], let root = Data(hexString: archived) {
            return root
        }
        if let seedHex = bag.groupSeed, let seed = Data(hexString: seedHex) {
            return NotificationGroupCipher.deriveGroupRootEpoch(groupSeed: seed, groupId: groupId, epoch: epoch)
        }
        return nil
    }

    private func getSharedGroups() -> [SharedGroup] {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier),
              let data = defaults.data(forKey: "shared_groups"),
              let groups = try? JSONDecoder().decode([SharedGroup].self, from: data) else {
            return []
        }
        return groups
    }

    /// Loads a `GroupBag` from the Keychain access group shared with the main app, mirroring
    /// `KeychainService.loadGroupBag`'s exact storage scheme (per-account key name, the old
    /// per-device name as the fallback, optional Secure Enclave wrapping) so this target can read it
    /// independently.
    private func loadGroupBag(groupId: String) -> SharedGroupBag? {
        guard let deviceId = deviceIdentifier() else { return nil }
        var stored: Data?
        if let wallet = getWalletAddress()?.lowercased() {
            stored = loadPrivateKeyWithAccount(account: "kachat_group_bag.\(deviceId).\(wallet).\(groupId)")
        }
        guard let data = stored ?? loadPrivateKeyWithAccount(account: "kachat_group_bag.\(deviceId).\(groupId)") else { return nil }
        return try? JSONDecoder().decode(SharedGroupBag.self, from: data)
    }

    // MARK: - Shared Data Access

    /// `text` with KAS shown as TKAS when the app runs on testnet (its shared wallet address is
    /// `kaspatest:`) - the extension's copy of the app's `KaspaUnit.label`.
    private func unitLabel(_ text: String) -> String {
        guard getWalletAddress().flatMap({ Self.addressNetwork($0) }) == "kaspatest" else { return text }
        return text.replacingOccurrences(of: "(?<![A-Za-z])KAS(?![A-Za-z])", with: "TKAS", options: .regularExpression)
    }

    /// "kaspa" or "kaspatest" by an address's prefix; nil without one.
    static func addressNetwork(_ address: String) -> String? {
        let lower = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("kaspatest:") { return "kaspatest" }
        if lower.hasPrefix("kaspa:") { return "kaspa" }
        return nil
    }

    /// The shared contact list, but ONLY when it belongs to the wallet currently signed in.
    ///
    /// `shared_contacts` is one key holding whichever account synced last, so an account switch
    /// that has not re-synced yet would have this naming a push with an alias from a DIFFERENT
    /// account - someone else's name on a stranger's message. The app stamps the blob with the
    /// wallet it wrote it for; a mismatch reads as "no contacts", so the push falls back to the
    /// address, which is less friendly rather than wrong.
    private enum MessageRequestDecision { case silent, newRequest }

    /// What a 1:1 push from `sender` should do under Message Requests, or nil for a normal
    /// notification. Lists come from the app (`SharedDataManager.syncChatRequestsForExtension`);
    /// `chat_request_notified` is this extension's own record of whom it has rung once.
    /// Accepted contacts are checked before that record, so accepting someone restores them.
    private func messageRequestDecision(for sender: String) -> MessageRequestDecision? {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier),
              let wallet = getWalletAddress() else { return nil }
        // Lists written for another account don't apply to this one, but the rules below still do: they used to be skipped
        // until the app wrote this account's, and every request rang (audit 2026-12-05 M6).
        let listsApply = defaults.string(forKey: "chat_requests_wallet").map { $0 == wallet } ?? true
        let address = sender.lowercased()
        if listsApply, Set(defaults.stringArray(forKey: "chat_blocked_addresses") ?? []).contains(address) { return .silent }
        if listsApply, Set(defaults.stringArray(forKey: "chat_request_addresses") ?? []).contains(address) { return .silent }
        // Someone the app already knows as a chat and hasn't listed as a request: an ordinary
        // chat. A contact the app made only by looking at someone (a group or room member, a
        // profile link) isn't one: their first message is a stranger's, through Who Can Message
        // You? and the request below, as the app's `isMessageRequest` decides it (audit
        // 2026-12-01 M6).
        if getSharedContact(address: sender)?.isAccepted == true { return nil }
        // A bot that isn't one of this account's chats was deleted, and goes on sending: silent until it's added back.
        if BotNames.key(for: address) != nil, defaults.string(forKey: "shared_contacts_wallet") == wallet,
           getSharedContact(address: sender) == nil { return .silent }
        // Who Can Message You? set to usernames only (the app's `WhoCanMessage`): a first message
        // from someone with no .kachat name this phone knows rings nothing, and isn't recorded as
        // rung, so a later message once their name is known can still announce the request.
        if defaults.string(forKey: "chat_who_can_message") == "usernames" {
            let names = defaults.dictionary(forKey: "shared_identity_names") as? [String: String]
            if (names?[address] ?? "").isEmpty {
                // The name may only be unknown HERE (the extension reads cached names, it looks
                // nothing up), and once the app opens the sender sits in
                // `chat_request_addresses`, which is silent for good. So the silenced sender is
                // filed for the app ("wallet|address", newest 500): when the app learns their
                // name it announces the request once and takes them off this list
                // (audit 2026-11-24 #13). Not recorded as rung.
                let hiddenKey = "chat_hidden_request_addresses"
                let hiddenEntry = "\(wallet.lowercased())|\(address)"
                var hidden = defaults.stringArray(forKey: hiddenKey) ?? []
                if !hidden.contains(hiddenEntry) {
                    hidden.append(hiddenEntry)
                    if hidden.count > 500 { hidden.removeFirst(hidden.count - 500) }
                    defaults.set(hidden, forKey: hiddenKey)
                }
                return .silent
            }
        }
        // Whom this extension has rung once, per wallet (another account restored on this phone
        // still gets its own first banner), oldest dropped past 500 (IOS-053).
        let notifiedKey = "chat_request_notified_v2"
        let entry = "\(wallet.lowercased())|\(address)"
        var notified = defaults.stringArray(forKey: notifiedKey) ?? []
        if notified.contains(entry) { return .silent }
        notified.append(entry)
        if notified.count > 500 { notified.removeFirst(notified.count - 500) }
        defaults.set(notified, forKey: notifiedKey)
        defaults.removeObject(forKey: "chat_request_notified")
        // Rung here now (their name became known): the app has nothing left to announce
        // (audit 2026-11-24 #13).
        if var hidden = defaults.stringArray(forKey: "chat_hidden_request_addresses"),
           let index = hidden.firstIndex(of: entry) {
            hidden.remove(at: index)
            defaults.set(hidden, forKey: "chat_hidden_request_addresses")
        }
        return .newRequest
    }

    private func getSharedContact(address: String) -> SharedContact? {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier),
              let data = defaults.data(forKey: "shared_contacts") else {
            return nil
        }

        // Both absent is the signed-out case and matches; one absent does not.
        guard defaults.string(forKey: "shared_contacts_wallet") == defaults.string(forKey: "wallet_address") else {
            return nil
        }

        guard let contacts = try? JSONDecoder().decode([SharedContact].self, from: data) else {
            return nil
        }

        guard let contact = contacts.first(where: { $0.address == address }) else { return nil }
        // a bot goes by its own name, whatever the list says
        guard let bot = botName(of: address) else { return contact }
        return SharedContact(address: contact.address, alias: bot, notificationModeOverride: contact.notificationModeOverride, accepted: contact.accepted,
                             incomingAliases: contact.incomingAliases)
    }

    private func botName(of address: String) -> String? {
        BotNames.key(for: address).map { localizedPushString($0, comment: "The name of one of K's bots") }
    }

    private func effectiveNotificationMode(
        for contact: SharedContact?,
        defaultSoundEnabled: Bool
    ) -> EffectiveNotificationMode {
        if let raw = contact?.notificationModeOverride,
           let mode = EffectiveNotificationMode(rawValue: raw) {
            return mode
        }
        return defaultSoundEnabled ? .sound : .noSound
    }

    /// Marks a notification as one to keep quiet: no title, text, sound or badge. The delivering closure puts neutral words
    /// on it (`quietNotice`): an app can't drop a push without Apple's filtering entitlement, and iOS shows an emptied one
    /// as the push service sent it.
    private func silence(_ content: UNMutableNotificationContent) {
        content.title = ""
        content.subtitle = ""
        content.body = ""
        content.sound = nil
        content.badge = nil
        content.interruptionLevel = .passive
    }

    private static let quietIdsKey = "shared_quiet_push_ids_v1"

    /// What a push K keeps quiet goes out as: "K", "Quiet update", no sound, sender or badge, in Notification Center alone,
    /// and only the last of them (the one before it is taken away). `k_quiet` tells the app, which shows none of them
    /// while it's open and clears them when it opens.
    private static func quietNotice(_ content: UNNotificationContent, identifier: String) -> UNNotificationContent {
        guard let copy = content.mutableCopy() as? UNMutableNotificationContent else { return content }
        copy.title = "K"
        copy.subtitle = ""
        copy.body = localizedPushString("Quiet update", comment: "A notification K keeps quiet: iOS lets no app drop one")
        copy.sound = nil
        copy.badge = nil
        copy.interruptionLevel = .passive
        copy.categoryIdentifier = ""
        copy.userInfo["k_quiet"] = true
        let defaults = UserDefaults(suiteName: "group.com.kachat.app")
        let earlier = (defaults?.stringArray(forKey: quietIdsKey) ?? []).filter { $0 != identifier }
        if !earlier.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: earlier)
        }
        defaults?.set([identifier], forKey: quietIdsKey)
        return copy
    }

    /// A real one took a quiet one's place (the same collapse id): the next quiet one mustn't take it away.
    private static func forgetQuiet(_ identifier: String) {
        let defaults = UserDefaults(suiteName: "group.com.kachat.app")
        guard let ids = defaults?.stringArray(forKey: quietIdsKey), ids.contains(identifier) else { return }
        defaults?.set(ids.filter { $0 != identifier }, forKey: quietIdsKey)
    }

    /// Whether pushes come from K's own push server (`shared_push_server_is_builtin`, written by the
    /// app with the notification settings). Absent = yes: an app from before this never changed it
    /// unasked, and the next time K opens it writes the real answer (audit 2026-12-10-6 S1).
    private static var pushServerIsBuiltIn: Bool {
        (UserDefaults(suiteName: "group.com.kachat.app")?.object(forKey: "shared_push_server_is_builtin") as? Bool) ?? true
    }

    /// The app's Push Notifications switch, as mirrored to the App Group. Absent = on.
    private static var notificationsEnabledOnDevice: Bool {
        (UserDefaults(suiteName: "group.com.kachat.app")?.object(forKey: notificationsEnabledKey) as? Bool) ?? true
    }

    /// The app's Play sound switch, as mirrored to the App Group. Absent = on.
    private var globalSoundEnabled: Bool {
        (UserDefaults(suiteName: appGroupIdentifier)?.object(forKey: incomingNotificationSoundEnabledKey) as? Bool) ?? true
    }

    /// What every push goes out as (the delivering closure in `didReceive`): blank and passive
    /// with Push Notifications off; without its sound with Play sound off, unless a contact's own
    /// mode chose Sound. Never adds a sound a path took away.
    private static func applyingDeviceSettings(_ content: UNNotificationContent, contactChoseSound: Bool) -> UNNotificationContent {
        let defaults = UserDefaults(suiteName: "group.com.kachat.app")
        let enabled = (defaults?.object(forKey: notificationsEnabledKey) as? Bool) ?? true
        let soundOn = (defaults?.object(forKey: "incoming_notification_sound_enabled") as? Bool) ?? true
        if enabled, content.sound == nil || soundOn || contactChoseSound { return content }
        guard let copy = content.mutableCopy() as? UNMutableNotificationContent else { return content }
        if !enabled {
            copy.title = ""
            copy.subtitle = ""
            copy.body = ""
            copy.badge = nil
            copy.interruptionLevel = .passive
        }
        copy.sound = nil
        return copy
    }

    /// A push flag sent as a JSON true, 1 or "true".
    private static func isTrue(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.intValue != 0 }
        if let text = value as? String { return text.lowercased() == "true" || text == "1" }
        return false
    }

    /// Whether Settings > Notifications lets this kind of push through (the extension's kinds from
    /// `kaPostsKind`, mapped as the app's `kaPostsPushAllowed`). Unknown kinds, a tip, and no
    /// list written yet (an older app) all pass.
    private func isKaPostsKindEnabled(_ kind: String) -> Bool {
        let setting: String
        switch kind {
        case "like": setting = "likes"
        case "dislike": setting = "dislikes"
        case "reply": setting = "comments"
        case "quote", "repost": setting = "reposts"
        case "follow": setting = "follows"
        case "mention": setting = "mentions"
        default: return true
        }
        let switches = UserDefaults(suiteName: appGroupIdentifier)?.dictionary(forKey: kaPostsNotifyKindsKey) as? [String: Bool]
        return switches?[setting] ?? true
    }

    /// Whether `address` is on this account's blocked list (`chat_blocked_addresses`, written
    /// lowercased by `SharedDataManager.syncChatRequestsForExtension`). Lists written for
    /// another account don't apply.
    private func isBlockedAddress(_ address: String) -> Bool {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier),
              let wallet = getWalletAddress() else { return false }
        if let listsWallet = defaults.string(forKey: "chat_requests_wallet"), listsWallet != wallet { return false }
        return Set(defaults.stringArray(forKey: "chat_blocked_addresses") ?? []).contains(address.lowercased())
    }

    /// Whether a KaPost actor's key (66-hex compressed or 64-hex x-only) is one this account
    /// blocked or muted, as the app wrote them to the App Group
    /// (`PushNotificationManager.syncKaPostsHiddenActorsForExtension`, x-only keys).
    private func isHiddenKaPostsActor(_ pubkey: String) -> Bool {
        var key = pubkey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key.count == 66 { key = String(key.dropFirst(2)) }
        guard key.count == 64,
              let hidden = UserDefaults(suiteName: appGroupIdentifier)?.stringArray(forKey: "shared_kaposts_hidden_actors") else {
            return false
        }
        return hidden.contains(key)
    }

    /// Bidi embeddings, overrides and isolates (U+202A-202E, U+2066-2069): they can make a name
    /// or message read differently from what it is. The plain marks (LRM, RLM, ALM) stay, since
    /// right-to-left text and the translated strings use them.
    private static let bidiControls: Set<Unicode.Scalar> = Set(
        ([0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069] as [UInt32]).compactMap { Unicode.Scalar($0) }
    )

    private static func strippingBidiControls(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { bidiControls.contains($0) }) else { return text }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.filter { !bidiControls.contains($0) })
        return String(scalars)
    }

    private static func withoutBidiControls(_ content: UNNotificationContent) -> UNNotificationContent {
        let title = strippingBidiControls(content.title)
        let subtitle = strippingBidiControls(content.subtitle)
        let body = strippingBidiControls(content.body)
        guard title != content.title || subtitle != content.subtitle || body != content.body,
              let copy = content.mutableCopy() as? UNMutableNotificationContent else { return content }
        copy.title = title
        copy.subtitle = subtitle
        copy.body = body
        return copy
    }

    private func getWalletAddress() -> String? {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier) else {
            return nil
        }
        return defaults.string(forKey: "wallet_address")
    }

    /// Whether this account wants a room's pushes: its bell is on in K
    /// (`PublicChatService.syncRoomBellsForExtension`, App Group `shared_room_bells_v1`, per
    /// account). An account K hasn't written a list for yet (an older build, the room store not
    /// open since the update) lets everything through, as before.
    private func isRoomBellOn(_ rawRoom: String) -> Bool {
        guard let wallet = getWalletAddress()?.lowercased(),
              let all = UserDefaults(suiteName: appGroupIdentifier)?.dictionary(forKey: "shared_room_bells_v1") as? [String: [String]],
              let rooms = all[wallet] else { return true }
        var room = rawRoom.trimmingCharacters(in: .whitespacesAndNewlines)
        while room.hasPrefix("#") { room.removeFirst() }
        return rooms.contains(room.lowercased())
    }

    /// Someone this account blocked, or hid in this room (`PublicChatService.syncHiddenSendersForExtension`).
    private func isHiddenInRoom(_ sender: String, _ rawRoom: String) -> Bool {
        guard let wallet = getWalletAddress()?.lowercased(),
              let all = UserDefaults(suiteName: appGroupIdentifier)?.dictionary(forKey: "shared_room_hidden_v1") as? [String: [String]],
              let hidden = all[wallet], !hidden.isEmpty else { return false }
        var room = rawRoom.trimmingCharacters(in: .whitespacesAndNewlines)
        while room.hasPrefix("#") { room.removeFirst() }
        let address = sender.lowercased()
        return hidden.contains("|\(address)") || hidden.contains("\(room.lowercased())|\(address)")
    }

    /// Mirrors `SharedDataManager.syncGroupsForExtension`'s `groupMentionsOnlyNotifications` sync.
    /// Groups the user silenced outright. Read the same way as mentions-only.
    private func isSilentEnabled(groupId: String) -> Bool {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier),
              let data = defaults.data(forKey: "shared_group_silent"),
              let groupIds = try? JSONDecoder().decode(Set<String>.self, from: data) else {
            return false
        }
        return groupIds.contains(groupId)
    }

    /// True when EVERY group this device knows about is silenced, or every one is mentions-only.
    ///
    /// Used for a push we could not identify. We cannot tell which group it belongs to, so the
    /// only honest question is whether the answer would be the same for all of them.
    private func allGroupsSuppressUnidentifiedPushes() -> Bool {
        let groups = getSharedGroups()
        guard !groups.isEmpty else { return false }
        return groups.allSatisfy { isSilentEnabled(groupId: $0.groupId) || isMentionsOnlyEnabled(groupId: $0.groupId) }
    }

    /// The silenced or mentions-only group a push's blinded id belongs to, or nil (a group with
    /// neither rule, or none this phone can match). Only restricted groups are checked: a match
    /// anywhere else changes nothing, and each check is a Keychain read plus a Secure Enclave
    /// unwrap inside the extension's time budget. The blinded id is per group and member,
    /// derived as the app's `PushNotificationManager.collectWatchedGroupIds` derives it.
    private func restrictedGroupOwning(blindedGroupIdHex: String) -> String? {
        guard let target = Data(hexString: blindedGroupIdHex) else { return nil }
        for group in getSharedGroups()
        where isSilentEnabled(groupId: group.groupId) || isMentionsOnlyEnabled(groupId: group.groupId) {
            guard let bag = loadGroupBag(groupId: group.groupId),
                  let blindingKey = Data(hexString: bag.blindingKey) else { continue }
            for member in group.members {
                guard let memberPubKey = Data(hexString: member.xOnlyPubKeyHex) else { continue }
                if NotificationGroupCipher.deriveBlindedGroupId(blindingKey: blindingKey, memberXOnlyPubKey: memberPubKey) == target {
                    return group.groupId
                }
            }
        }
        return nil
    }

    private func isMentionsOnlyEnabled(groupId: String) -> Bool {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier),
              let data = defaults.data(forKey: "shared_group_mentions_only"),
              let groupIds = try? JSONDecoder().decode(Set<String>.self, from: data) else {
            return false
        }
        return groupIds.contains(groupId)
    }

    /// A mention is `@{fullKaspaAddress}` (see the main app's `GroupMentionCodec` doc comment).
    /// Android's `@{primaryKNSDomain}` form isn't matched: K reads no .kas names (2026-11-23).
    /// No wallet address available = treat as a mention (don't suppress).
    /// Group text names a mentioned member by address ("@kaspa:qq…"): in a banner, the name
    /// this phone knows them by (a contact's name, else their .kachat name from the app's cache),
    /// else the short address.
    private func mentionsAsNames(_ text: String) -> String {
        guard text.contains("@kaspa"),
              let regex = try? NSRegularExpression(pattern: "@(kaspa(?:test)?:[a-z0-9]{40,90})") else { return text }
        let names = UserDefaults(suiteName: appGroupIdentifier)?.dictionary(forKey: "shared_identity_names") as? [String: String]
        let ns = text as NSString
        var out = text
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let address = ns.substring(with: match.range(at: 1))
            let alias = botName(of: address) ?? getSharedContact(address: address)?.alias ?? ""
            let cached = names?[address.lowercased()] ?? ""
            let name = !alias.isEmpty ? alias : (!cached.isEmpty ? cached : formatAddress(address))
            if let range = Range(match.range, in: out) { out.replaceSubrange(range, with: "@" + name) }
        }
        return out
    }

    private func mentionsMe(_ text: String) -> Bool {
        guard let myAddress = getWalletAddress() else { return true }
        return text.contains("@\(myAddress)")
    }

    private func addPendingMessage(txId: String, sender: String, type: String) {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier) else { return }

        // The new entry, stamped with the account it came for (the one signed in), so the app
        // never files it under another account (audit 2026-12-01 L10). Built before the list is
        // read, so nothing slow sits between reading and writing it back.
        var entry: [String: Any] = [
            "txId": txId,
            "sender": sender,
            "type": type,
            "timestamp": Int64(Date().timeIntervalSince1970 * 1000)
        ]
        if let wallet = getWalletAddress()?.lowercased() { entry["wallet"] = wallet }

        // The app removes entries it handled from the same key, so read it right before writing,
        // and write only when something was added (audit 2026-12-10-4 L2).
        var pending: [[String: Any]] = []
        if let data = defaults.data(forKey: "pending_messages"),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            pending = existing
        }
        guard !pending.contains(where: { ($0["txId"] as? String) == txId }) else { return }
        pending.append(entry)
        // Keep only last 100 pending messages
        if pending.count > 100 {
            pending = Array(pending.suffix(100))
        }
        if let data = try? JSONSerialization.data(withJSONObject: pending) {
            defaults.set(data, forKey: "pending_messages")
        }
    }

    private func incrementUnreadCountIfNeeded() -> Int? {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier) else { return nil }
        // Read and written back with nothing in between, so an app write is lost only in that instant
        // (audit 2026-12-10-4 L2).
        let updated = max(0, defaults.integer(forKey: unreadCountKey) + 1)
        defaults.set(updated, forKey: unreadCountKey)
        return updated
    }

    private func hasStoredTxId(txId: String, defaults: UserDefaults) -> Bool {
        if let data = defaults.data(forKey: "stored_messages"),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
           existing.contains(where: { ($0["txId"] as? String) == txId }) {
            return true
        }
        if let data = defaults.data(forKey: "pending_messages"),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
           existing.contains(where: { ($0["txId"] as? String) == txId }) {
            return true
        }
        return false
    }

    /// Mirrors the main app's `Contact.generateDefaultAlias(from:)` (this extension target doesn't
    /// compile Models.swift) exactly - "kaspa:xxxx....xxxx" - so a contact with no alias/KNS name
    /// yet shows the same fallback everywhere instead of this extension's own, different-looking
    /// last-8-characters shorthand.
    /// Last-resort tidy-up for content we are about to deliver WITHOUT having processed it -
    /// the expiry path, and the copy-failed path. The server's fallback payload titles the
    /// notification with the sender's full address, which wraps to four lines on the lock
    /// screen and tells the user nothing. Resolve it to the contact's name where we can (a
    /// local App Group read, no network, safe even when time is nearly up), and shorten it
    /// otherwise. Anything that is not a raw address is left exactly as it is.
    private func sanitizeUnprocessedTitle(_ content: UNMutableNotificationContent) {
        let title = content.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard title.hasPrefix("kaspa:") || title.hasPrefix("kaspatest:") else { return }
        // a contact's name only on K's own push server's word (audit 2026-12-10-6 S1)
        if Self.pushServerIsBuiltIn, let alias = getSharedContact(address: title)?.alias, !alias.isEmpty {
            content.title = alias
            return
        }
        content.title = formatAddress(title)
    }

    private func formatAddress(_ address: String) -> String {
        if let bot = botName(of: address) { return bot }
        let parts = address.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return address }
        let prefix = parts[0]
        let body = parts[1]
        guard body.count > 12 else { return "\(prefix):\(body)" }
        return "\(prefix):\(body.prefix(4))....\(body.suffix(4))"
    }

    /// Minimal local mirror of the main app's `MessageReplyContent`/`MessageReplyCodec` (this
    /// extension target doesn't compile Models.swift) - unwraps a reply envelope to its own
    /// `text` for display, so the lock-screen notification shows the reply's actual message
    /// instead of the raw `{"type":"reply",...}` JSON. The stored/decrypted content handed to the
    /// main app is left untouched so its own reply-aware rendering still works.
    private struct PushReplyEnvelope: Decodable {
        let type: String
        let text: String
        let replyToSender: String?
        let replyToId: String?
    }

    private func unwrapReplyText(_ content: String) -> String {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let data = trimmed.data(using: .utf8) else {
            return paymentRequestPreviewText(for: content) ?? content
        }
        guard let parsed = try? JSONDecoder().decode(PushReplyEnvelope.self, from: data),
              parsed.type == "reply" else {
            // Not a reply envelope - still worth a mime-type sniff, since a *direct* (non-reply)
            // photo/audio/video/file send is exactly this same raw-JSON-envelope shape and would
            // otherwise fall through untouched, showing `{"mimeType":"image/...",...}` verbatim
            // in the notification instead of "Sent a photo".
            return inlineAttachmentPreview(for: content)
        }
        return paymentRequestPreviewText(for: parsed.text) ?? inlineAttachmentPreview(for: parsed.text)
    }

    /// A message holding a payment request link: the chat shows it as a card, so the banner says
    /// what it is instead of printing the link. `KaChatInternalLink`'s forms.
    private func paymentRequestPreviewText(for text: String) -> String? {
        // a gift link's text is what opens it: never in a banner (any case, as the app reads it)
        if Self.containsGiftLink(text) {
            return "🎁 " + localizedPushString("Sent you a Kaspa gift", comment: "Push body for a Kaspa gift; the title is who sent it")
        }
        let lowered = text.lowercased()
        guard lowered.contains("kachat://pay/") || lowered.contains("kachat.app/pay/") || lowered.contains("share.kdigitalfreedom.app/pay/"),
              lowered.contains("amount=") else { return nil }
        return localizedPushString("Requested for payment", comment: "Push body for a message holding a payment request link")
    }

    /// True when `content` is a reply envelope (see `PushReplyEnvelope`) quoting one of this
    /// account's own group sends - i.e. someone replied to one of MY messages. Counts the same as
    /// an explicit `@mention` for "Only Notify if I'm Mentioned" (see `isMentionsOnlyEnabled`).
    /// The envelope's `replyToSender` is only the sender's claim, so the quoted `replyToId` must be
    /// in the list K keeps of this account's sends (`shared_group_own_sends_v1`, by account), as
    /// the app asks the stored original (audit 2026-12-10-5 M4). No list yet: no reply rule.
    private func isReplyToMe(_ content: String) -> Bool {
        guard let myAddress = getWalletAddress()?.lowercased(), !myAddress.isEmpty else { return false }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let data = trimmed.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(PushReplyEnvelope.self, from: data),
              parsed.type == "reply", let target = parsed.replyToId, !target.isEmpty,
              let defaults = UserDefaults(suiteName: appGroupIdentifier),
              let byAccount = defaults.dictionary(forKey: "shared_group_own_sends_v1") as? [String: [String]],
              let ownSends = byAccount[myAddress] else { return false }
        return ownSends.contains(target)
    }

    /// Mirrors the main app's `MessageReplyCodec.previewText`'s voice/image detection - the
    /// reply's own text can itself be the inline file-attachment JSON `MediaFile`/`sendAudio`/
    /// `sendImage` use (e.g. replying to a photo), which without this shows as raw JSON in the
    /// notification instead of a placeholder label.
    /// Local mirror of the main app's chess envelope shapes (this extension target doesn't
    /// compile Models.swift/ChessEngine.swift) - just enough fields to map to friendly push text
    /// instead of showing the raw JSON, matching `PushReplyEnvelope`'s same reasoning.
    private struct PushChessEnvelope: Decodable {
        let type: String
        let from: String?
        let to: String?
        let accepted: Bool?
        /// "timeout" when the sender's clock ran out (timed games) - distinguishes a flag
        /// fall from a manual resignation in the push body.
        let reason: String?
    }

    /// Local mirror of the main app's `CallSignal` (this target doesn't compile Models.swift):
    /// KaChat has no calls, so another client's call message (`call_invite`, `call_request`,
    /// `call_response`, `call_end`) never shows a banner.
    private struct PushCallTypeOnly: Decodable {
        let type: String
    }

    private func isCallSignal(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", trimmed.contains("\"call_"), let data = trimmed.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(PushCallTypeOnly.self, from: data) else { return false }
        return parsed.type.hasPrefix("call_")
    }

    private func chessPreviewText(for content: String) -> String? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let data = trimmed.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(PushChessEnvelope.self, from: data) else { return nil }
        switch parsed.type {
        case "chess_invite":
            return "♟️ " + localizedPushString("Invited you to a game of chess", comment: "Push body for a chess invite")
        case "chess_response":
            return "♟️ " + (parsed.accepted == true
                ? localizedPushString("Accepted your chess game", comment: "Push body for an accepted chess invite")
                : localizedPushString("Declined your chess game", comment: "Push body for a declined chess invite"))
        case "chess_move":
            guard let from = parsed.from, let to = parsed.to else {
                return "♟️ " + localizedPushString("Played a chess move", comment: "Push body for a chess move")
            }
            return "♟️ " + String(format: localizedPushString("Played %@ → %@", comment: "Push body for a chess move: from and to squares"), from, to)
        case "chess_resign":
            return "♟️ " + (parsed.reason == "timeout"
                ? localizedPushString("Lost on time", comment: "Push body: the opponent's chess clock ran out")
                : localizedPushString("Resigned the chess game", comment: "Push body: the opponent resigned"))
        default:
            return nil
        }
    }

    /// Local mirror of the main app's `MessageReactionContent`/`MessageReactionCodec` (this
    /// extension target doesn't compile Models.swift) - maps a reaction envelope to friendly push
    /// text instead of showing the raw `{"type":"reaction",...}` JSON, matching `PushReplyEnvelope`'s
    /// same reasoning. Same JSON shape for both 1:1 and group reactions, so this covers both.
    private struct PushReactionEnvelope: Decodable {
        let type: String
        let emoji: String
        let action: String
        /// The reacted-to message's txId (always sent by every platform; optional here only so a
        /// hypothetical envelope without it still decodes to a preview).
        let targetTxId: String?
    }

    /// A reaction K's own unread count leaves out: one taken back, or in a group on someone else's message. The app icon then
    /// showed a number that opening K dropped (owner, 2026-12-28).
    private func isUncountedReaction(_ content: String, isOnMine: Bool) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let data = trimmed.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(PushReactionEnvelope.self, from: data),
              parsed.type == "reaction" else { return false }
        return parsed.action == "remove" || !isOnMine
    }

    /// `inGroup`: this extension has no message store, so in a GROUP it usually can't resolve
    /// WHOSE message was reacted to - saying "your message" was frequently wrong (the reaction
    /// often targets someone else's message). Group pushes use the neutral "a message"; 1:1 keeps
    /// "your message", where the pair context makes it correct. Exception: when the shared
    /// own-txId list proves the target IS mine (see `isReactionToMyMessage`), the group caller
    /// passes `inGroup: false` to get the accurate "your message" wording.
    private func reactionPreviewText(for content: String, inGroup: Bool = false) -> String? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let data = trimmed.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(PushReactionEnvelope.self, from: data),
              parsed.type == "reaction", Self.isReactionEmoji(parsed.emoji) else { return nil }
        let format = parsed.action == "remove"
            ? localizedPushString("Removed their %@ reaction", comment: "Push body: someone took back a reaction")
            : (inGroup
                ? localizedPushString("Reacted %@ to a message", comment: "Push body: a reaction in a group")
                : localizedPushString("Reacted %@ to your message", comment: "Push body: a reaction to your message"))
        return String(format: format, parsed.emoji)
    }

    /// A reaction whose emoji isn't one emoji: the app reads it as a removal and shows nothing,
    /// so it says nothing here either.
    private func isInvalidReaction(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let data = trimmed.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(PushReactionEnvelope.self, from: data),
              parsed.type == "reaction" else { return false }
        return !Self.isReactionEmoji(parsed.emoji)
    }

    /// Mirror of the main app's `MessageReactionCodec.isReactionEmoji` (Models.swift): one
    /// grapheme cluster that is an emoji.
    private static func isReactionEmoji(_ text: String) -> Bool {
        guard text.count == 1, text.utf8.count <= 48,
              let first = text.unicodeScalars.first, first.properties.isEmoji else { return false }
        let scalars = text.unicodeScalars
        let allEmojiParts = scalars.allSatisfy { scalar in
            scalar.properties.isEmoji || scalar.properties.isEmojiModifier
                || scalar.value == 0xFE0F || scalar.value == 0x200D || scalar.value == 0x20E3
                || (0xE0020...0xE007F).contains(scalar.value)
        }
        return allEmojiParts && (first.properties.isEmojiPresentation || scalars.count > 1)
    }

    /// An edit envelope (`{"type":"edit","targetTxId":...,"text":...}`, see MESSAGING.md
    /// "Message Edits") - the main app's `MessageEditCodec` counterpart. An edit is never
    /// announced: it changes an earlier bubble in place.
    /// Someone answering a group invite: it updates the member list, and the app adds a line.
    private func isMemberStatusEnvelope(_ content: String) -> Bool {
        struct Envelope: Decodable { let type: String }
        guard content.first == "{", let data = content.data(using: .utf8) else { return false }
        return (try? JSONDecoder().decode(Envelope.self, from: data))?.type == "member_status"
    }

    private func isEditEnvelope(_ content: String) -> Bool {
        struct PushEditEnvelope: Decodable { let type: String; let targetTxId: String }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let data = trimmed.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(PushEditEnvelope.self, from: data),
              parsed.type == "edit", !parsed.targetTxId.isEmpty else {
            // A cut-off envelope still says what it is.
            return trimmed.first == "{" && trimmed.replacingOccurrences(of: " ", with: "").contains("\"type\":\"edit\"")
        }
        return true
    }

    /// A room message's delete for everyone (`{"type":"delete","targetTxId":...}`, the app's
    /// `MessageDeleteCodec`): never announced.
    private func isDeleteEnvelope(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{" else { return false }
        return trimmed.replacingOccurrences(of: " ", with: "").contains("\"type\":\"delete\"")
    }

    /// True when `content` is a reaction envelope targeting one of the wallet's OWN group
    /// messages. The envelope carries the target's txId, and the main app shares its recent
    /// outgoing group txIds via the App Group (`shared_group_own_txids`, see
    /// `SharedDataManager.syncOwnGroupTxIdsForExtension`) - together they let this target apply
    /// the mentions-only rule's personal exception: a reaction to MY message still notifies in a
    /// mentions-only group.
    private func isReactionToMyMessage(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let data = trimmed.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(PushReactionEnvelope.self, from: data),
              parsed.type == "reaction", let targetTxId = parsed.targetTxId else { return false }
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier),
              let ownTxIds = defaults.stringArray(forKey: "shared_group_own_txids") else { return false }
        return ownTxIds.contains(targetTxId)
    }

    /// Local mirror of the main app's payment-pool envelopes (`PaymentPoolCodec` in Models.swift,
    /// which this extension target doesn't compile) - see MESSAGING.md. addr_pool /
    /// addr_pool_request are retired and silent. A payment_notice is announced only when it names
    /// a payment to this wallet's chatting address (a chat payment sent From the contact's
    /// spending address) - the app files those in the chat. One naming any other address is an
    /// old app's fresh-address payment the app drops, so it is silent too (XP-023).
    private struct PushPoolEnvelope: Decodable {
        let type: String
        let amountSompi: UInt64?
        let address: String?
        /// `token_payment_notice` only: which token ("kusdt").
        let token: String?
        /// `payment_notice`: the payment, and the earlier try of it this one replaces (Raise the Fee).
        let txId: String?
        let replaces: String?
    }

    private func parsePoolEnvelope(_ content: String) -> PushPoolEnvelope? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let data = trimmed.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(PushPoolEnvelope.self, from: data) else { return nil }
        switch parsed.type {
        // a gift's note to oneself (`KaspaGiftNote`): from anyone else it's a forgery, and never shown either way
        case "addr_pool", "addr_pool_request", "payment_notice", "token_payment_notice", "kaspa_gift_link":
            return parsed
        default:
            return nil
        }
    }

    private func isSilentPoolEnvelope(_ content: String) -> Bool {
        guard let parsed = parsePoolEnvelope(content) else { return false }
        // a token payment's notice (Send Dollars) is announced the same way
        if parsed.type == "payment_notice" || parsed.type == "token_payment_notice" {
            return !isNoticeForOurChattingAddress(parsed)
        }
        return true
    }

    /// Whether this notice is another try of a payment one already rang for. Every payment noticed is noted for a day.
    private func isRaisedPaymentAlreadyRung(_ content: String) -> Bool {
        guard let parsed = parsePoolEnvelope(content), parsed.type == "payment_notice", let txId = parsed.txId?.lowercased(),
              txId.count == 64, let defaults = UserDefaults(suiteName: appGroupIdentifier) else { return false }
        let key = "push_payment_notices_v1", now = Date().timeIntervalSince1970
        var rung = ((defaults.dictionary(forKey: key) as? [String: Double]) ?? [:]).filter { now - $0.value < 86_400 }
        if rung.count > 200 { rung = Dictionary(rung.sorted { $0.value > $1.value }.prefix(200).map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first }) }
        let already = parsed.replaces.map { rung[$0.lowercased()] != nil } ?? false
        rung[txId] = now
        defaults.set(rung, forKey: key)
        return already
    }

    private func isNoticeForOurChattingAddress(_ notice: PushPoolEnvelope) -> Bool {
        guard let address = notice.address, let walletAddress = getWalletAddress() else { return false }
        return address.lowercased() == walletAddress.lowercased()
    }

    /// No amount: it is only what the sender claims, and the app checks it against the chain
    /// before the chat shows one (IOS-080).
    private func paymentNoticePreviewText(for content: String) -> String? {
        guard let parsed = parsePoolEnvelope(content),
              parsed.type == "payment_notice" || parsed.type == "token_payment_notice" else { return nil }
        // A dollar payment in a chat (Send Dollars) reads like a Kaspa one, under the sender's
        // name: "Sent you kUSDT". No amount: it is only the sender's claim until the app checks
        // the coin on chain (its own banner then says the amount).
        if parsed.type == "token_payment_notice", parsed.token?.lowercased() == "kusdt" {
            return String(format: localizedPushString("Sent you %@", comment: "Push body for a token payment in a chat; the title is who sent it"), "kUSDT")
        }
        return localizedPushString("Received payment", comment: "Push body for incoming payment")
    }

    /// Local mirror of the main app's `MessageReplyCodec.previewText` for BROADCAST push bodies,
    /// assembled from the same envelope mirrors the 1:1 path already uses. Order matches the main
    /// app's: reaction, then chess, then reply-unwrap (which itself falls through to the inline
    /// media sniff for direct photo/voice/video sends). The `{`-prefix guard keeps a plain text
    /// message - the overwhelming majority - completely untouched.
    /// `inGroup: true` for the reaction wording: a public room's reaction almost never targets
    /// the reader's own message, and this target has no store to check against.
    /// Whether a push body is (probably) raw on-chain content rather than a plain preview: a
    /// JSON envelope, the full `kchat:1:bcast:` payload, or one unbroken base64 run.
    private static func looksLikeEnvelope(_ body: String) -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("kchat:1:bcast:") || trimmed.hasPrefix("ciph_msg:1:bcast:") { return true }
        return trimmed.count >= 16
            && trimmed.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "+/=-_".contains($0)) }
            && !trimmed.contains(" ")
    }

    /// Mirror of the app's `KaspaGiftLink.isIn` (this target doesn't compile KaspaGift.swift).
    private static func containsGiftLink(_ text: String) -> Bool {
        text.contains("#") && text.range(of: "/gift/open#", options: .caseInsensitive) != nil
    }

    /// A room's banner never shows a gift link's text either: plain room text came back as is.
    private func publicChatPreviewText(for body: String) -> String {
        let preview = publicChatPreviewTextUnchecked(for: body)
        guard Self.containsGiftLink(preview) || Self.containsGiftLink(body) else { return preview }
        return "🎁 " + localizedPushString("Sent you a Kaspa gift", comment: "Push body for a Kaspa gift; the title is who sent it")
    }

    private func publicChatPreviewTextUnchecked(for body: String) -> String {
        var trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        // The whole on-chain payload, prefix and channel included: keep the content after them.
        for prefix in ["kchat:1:bcast:", "ciph_msg:1:bcast:"] where trimmed.hasPrefix(prefix) {
            let rest = trimmed.dropFirst(prefix.count)
            if let colon = rest.firstIndex(of: ":") {
                trimmed = String(rest[rest.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // A body that is one unbroken base64 run is the message sent on undecoded (seen for
        // replies): decode it when that yields readable text, and carry on with the result.
        if trimmed.first != "{", trimmed.count >= 16,
           trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+/=-_".contains($0)) }) {
            var candidate = trimmed.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while candidate.count % 4 != 0 { candidate.append("=") }
            if let data = Data(base64Encoded: candidate), let decoded = String(data: data, encoding: .utf8),
               !decoded.isEmpty, !decoded.unicodeScalars.contains(where: { $0.value < 0x20 && $0 != "\n" && $0 != "\t" }) {
                trimmed = decoded.replacingOccurrences(of: "\u{2060}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard trimmed.first == "{" else { return trimmed.isEmpty ? body : trimmed }
        if let preview = reactionPreviewText(for: trimmed, inGroup: true)
            ?? chessPreviewText(for: trimmed) {
            return preview
        }
        let unwrapped = unwrapReplyText(trimmed)
        if unwrapped != trimmed { return unwrapped }
        // Still JSON: most likely a reply envelope the server cut off at its preview length (or
        // re-serialized with spaces), so it no longer parses. Pull the reply's own text out of
        // what is there.
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        if compact.contains("\"type\":\"reply\"") {
            if let text = Self.looseJSONString(named: "text", in: trimmed) { return text }
            // The server cut the envelope before its `text` (the txid and sender alone fill
            // most of a 150-char preview): the reply's words are not in this push at all.
            return localizedPushString("Replied to a message", comment: "Push body for a reply whose text was cut off")
        }
        // Any other envelope that reached here: never the raw JSON on a lock screen.
        if compact.contains("\"mimeType\":\"audio") { return localizedPushString("Voice message", comment: "Push body for audio notification") }
        if compact.contains("\"mimeType\":\"image") { return localizedPushString("Photo", comment: "Push body for a photo") }
        if compact.contains("\"mimeType\":\"video") { return localizedPushString("Video", comment: "Push body for a video") }
        if compact.contains("\"type\":\"edit\"") { return localizedPushString("Edited a message", comment: "Push body for an edited message") }
        if let text = Self.looseJSONString(named: "text", in: trimmed) { return text }
        return localizedPushString("New message", comment: "Generic push body")
    }

    /// The value of a string field in JSON that may be truncated: everything after `"name":"`
    /// up to the closing quote, or to the end when the cut came first. Common escapes undone.
    private static func looseJSONString(named name: String, in json: String) -> String? {
        // `"text":"` with or without whitespace around the colon.
        guard let start = json.range(of: "\"\(name)\"\\s*:\\s*\"", options: .regularExpression) else { return nil }
        var out = ""
        var escaped = false
        for character in json[start.upperBound...] {
            if escaped {
                switch character {
                case "n": out.append("\n")
                case "t": out.append("\t")
                default: out.append(character)
                }
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                break
            } else {
                out.append(character)
            }
        }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func inlineAttachmentPreview(for text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mimeType = (json["mimeType"] as? String)?.lowercased() else {
            return text
        }
        // Matches the main app's `ChatService.formatNotificationBody` wording exactly (its title
        // already carries the sender's name, so the body doesn't repeat it - same here, since the
        // notification's own title/subtitle already is the sender's name by the time this runs).
        if mimeType.hasPrefix("image/") { return localizedPushString("Sent a photo", comment: "Push body for a photo") }
        if mimeType.hasPrefix("audio/") { return localizedPushString("Sent a voice message", comment: "Push body for a voice message") }
        if mimeType.hasPrefix("video/") { return localizedPushString("Sent a video", comment: "Push body for a video") }
        return text
    }

    // MARK: - Off-chain read for payload-less pushes

    /// Reads a message straight off the chain and returns the preview it deserves, or nil.
    ///
    /// A push only carries its encrypted payload when that payload is at most 3.5KB
    /// (PUSH_NOTIFICATIONS.md); anything larger arrives as a bare txId. Photos compress to
    /// 10-50KB and voice messages are similar, so the ONE case where a preview matters most is
    /// exactly the case with nothing to preview. The message is public on the blockDAG and this
    /// extension already holds the key that opens it, so it fetches the transaction and runs the
    /// same preview chain the payload-carrying path uses.
    ///
    /// The read retries for up to `chainReadDeadline` (`fetchTransactionPayload`), since the push
    /// often beats the API to the transaction; past that, the generic body stays and the push
    /// joins its sender's burst (`claimPartBurstBanner`). A notification extension has about
    /// thirty seconds in all.
    private func fetchChainPreview(txId: String, sender: String, completion: @escaping (ContextualRead) -> Void) {
        fetchTransactionPayload(txId: txId) { [weak self] payloadHex in
            guard let self, let payloadHex else {
                completion(.unreadable)
                return
            }
            let read = self.readContextualMessage(payloadHex: payloadHex, sender: sender)
            guard case .message(let decrypted) = read else {
                completion(read)
                return
            }
            // Silent as on the payload-carrying path: pool envelopes (a payment_notice to our
            // chatting address still reads "Received payment"), edits (a long one arrives
            // txId-only), call messages and unshowable reactions. Still queued, so the app
            // processes it; the caller blanks the banner on `.notForThisAccount`.
            if self.isSilentPoolEnvelope(decrypted) || self.isEditEnvelope(decrypted)
                || self.isCallSignal(decrypted) || self.isInvalidReaction(decrypted) {
                self.addPendingMessage(txId: txId, sender: sender, type: "contextual")
                completion(.notForThisAccount)
                return
            }
            self.voicePartKey = Self.voicePartKey(in: decrypted, sender: sender)
            // Same chain the payload-carrying path uses, so the wording matches exactly.
            let preview = self.paymentNoticePreviewText(for: decrypted)
                ?? self.reactionPreviewText(for: decrypted)
                ?? self.chessPreviewText(for: decrypted)
                ?? self.unwrapReplyText(decrypted)
            completion(.message(preview))
        }
    }

    /// The raw on-chain payload hex for a transaction, for the group path - which needs to run
    /// its own blinded-id match and decryption rather than the 1:1 preview chain.
    private func fetchGroupChainPayload(txId: String, completion: @escaping (String?) -> Void) {
        fetchTransactionPayload(txId: txId, completion: completion)
    }

    /// The on-chain string of a REST payload: hex of UTF-8 text such as `kchat:1:gcomm:...`.
    private static func chainPayloadString(_ payloadHex: String) -> String? {
        if let data = Data(hexString: payloadHex), let text = String(data: data, encoding: .utf8) {
            return text
        }
        return nil
    }

    /// What follows `kchat:1:gcomm:` (or the old `ciph_msg:1:gcomm:`) in a REST payload, the same
    /// form a group push's own `payload` takes. nil when it isn't a group message.
    static func groupMessageBody(fromChainPayload payloadHex: String) -> String? {
        guard let text = chainPayloadString(payloadHex) else { return nil }
        for prefix in ["kchat:1:gcomm:", "ciph_msg:1:gcomm:"] where text.hasPrefix(prefix) {
            return String(text.dropFirst(prefix.count))
        }
        return nil
    }

    /// The ECIES hex of a control message read off chain: `kchat:1:gctl:` (or the old
    /// `ciph_msg:1:gctl:`), then an optional 64-hex recipient and a colon, then the ciphertext -
    /// as the app's `GroupChatService.normalizeControlPayload` reads it. nil when it isn't one.
    static func controlCiphertextHex(fromChainPayload payloadHex: String) -> String? {
        guard let text = chainPayloadString(payloadHex) else { return nil }
        for prefix in ["kchat:1:gctl:", "ciph_msg:1:gctl:"] where text.hasPrefix(prefix) {
            return stripControlRecipient(String(text.dropFirst(prefix.count)))
        }
        return nil
    }

    /// `ciphertext` from `<64-hex recipient>:<ciphertext>`; anything else unchanged.
    static func stripControlRecipient(_ body: String) -> String {
        let parts = body.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 64,
              parts[0].allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return body }
        return String(parts[1])
    }

    /// A transaction's payload hex from the configured REST API, retried until
    /// `chainReadDeadline` after the push arrived. The push comes the moment the transaction is
    /// sent, often before the API has it (a 404), and a multi-part photo or voice note sends its
    /// parts back to back (a 429 or a slow answer). With one try, every part of a High photo or
    /// long voice note could come back unreadable and ring as its own "New message". nil when it
    /// still isn't there by the deadline, or the transaction has no payload.
    private func fetchTransactionPayload(txId: String, attempt: Int = 0,
                                         deadline: TimeInterval = NotificationService.chainReadDeadline,
                                         completion: @escaping (String?) -> Void) {
        let remaining = deadline - Date().timeIntervalSince(receivedAt)
        guard let url = kaspaTransactionURL(txId: txId), remaining > 1 else {
            completion(nil)
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = min(8, remaining)
        request.cachePolicy = .reloadIgnoringLocalCacheData

        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            guard let self else {
                completion(nil)
                return
            }
            if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let payloadHex = json["payload"] as? String
                completion((payloadHex?.isEmpty == false) ? payloadHex : nil)
                return
            }
            // Not on the API yet, busy, or no answer: try again shortly, while there's time.
            let delay = min(1.0 + Double(attempt) * 0.75, 3.0)
            let left = deadline - Date().timeIntervalSince(self.receivedAt)
            guard left > delay + 1 else {
                completion(nil)
                return
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) {
                self.fetchTransactionPayload(txId: txId, attempt: attempt + 1, deadline: deadline, completion: completion)
            }
        }.resume()
    }

    /// The configured explorer API's transaction endpoint. Mirrored into the app group by
    /// `SharedDataManager.syncNotificationSettingsForExtension`, so testnet and custom hosts are
    /// honoured here too rather than hardcoding mainnet.
    private func kaspaTransactionURL(txId: String) -> URL? {
        let defaults = UserDefaults(suiteName: appGroupIdentifier)
        let configured = (defaults?.string(forKey: "shared_kaspa_rest_api_url") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Not synced yet: the network's default, judged by the wallet address the app shared.
        let onTestnet = getWalletAddress().flatMap { Self.addressNetwork($0) } == "kaspatest"
        let base = configured.isEmpty
            ? (onTestnet ? "https://api-tn10.kaspa.org" : "https://api.kaspa.org")
            : configured
        // Only the payload is read: no inputs or outputs (a txId-only photo part was downloading
        // both with it, audit 2026-11-25 B18).
        let light = "?inputs=false&outputs=false&resolve_previous_outpoints=no"
        return URL(string: base.hasSuffix("/") ? "\(base)transactions/\(txId)\(light)" : "\(base)/transactions/\(txId)\(light)")
    }

    /// What reading a contextual payload came to.
    private enum ContextualRead {
        case message(String)
        /// A well-formed message that this account's key can't open: sealed to someone else.
        case notForThisAccount
        /// No key, or a payload this extension can't parse - which says nothing about who it's for.
        case unreadable
    }

    private func readContextualMessage(payloadHex: String, sender: String? = nil) -> ContextualRead {
        guard let privateKey = loadPrivateKey() else {
            NSLog("[NotificationService] decrypt: private key missing")
            storeLastPushDecryptStatus("missing_private_key")
            return .unreadable
        }
        // quantum-safe first: an ECIES try on one of its blobs would fail as "not for this account"
        if let sealed = NotificationCipher.sealedBytes(payloadHex), sealed.prefix(3) == NotificationQuantumSafe.magic {
            let account = getWalletAddress() ?? ""
            switch NotificationQuantumSafe.open(sealed, account: account, sender: sender, chatKeys: loadQuantumSafeChatKeys(account: account)) {
            case .message(let plain):
                if let text = NotificationCipher.mediaFrameEnvelope(plain) ?? String(data: plain, encoding: .utf8) {
                    storeLastPushDecryptStatus("ok_quantum_safe")
                    return .message(text)
                }
                return .unreadable
            case .unreadable:
                // A contact's message reaches every phone that watches them, to whoever it's for. Today's way told by not
                // opening; a quantum-safe one waiting for its key can't, so its alias does: not one of this account's
                // aliases with them (the app shares them), it's someone else's and stays silent, as before
                // (audit 2026-12-19). With none shared (an older app, a stranger), it rings as it did.
                if let sender, let alias = NotificationCipher.contextualAlias(payloadHex),
                   let mine = getSharedContact(address: sender)?.incomingAliases, !mine.isEmpty,
                   !mine.contains(where: { $0.lowercased() == alias.lowercased() }) {
                    storeLastPushDecryptStatus("quantum_safe_not_ours")
                    return .notForThisAccount
                }
                storeLastPushDecryptStatus("quantum_safe_waiting")
                return .unreadable
            case .notQuantumSafe:
                break
            }
        }
        let (message, error) = NotificationCipher.decryptContextualPayloadDebug(
            payloadHex,
            privateKey: privateKey
        )
        if let error {
            NSLog("[NotificationService] decrypt: failed status=%@", error)
            storeLastPushDecryptStatus(error)
        } else {
            NSLog("[NotificationService] decrypt: ok")
            storeLastPushDecryptStatus("ok")
        }
        if let message { return .message(message) }
        return error == NotificationCipher.notForThisKey ? .notForThisAccount : .unreadable
    }

    /// The app's quantum-safe chat keys for `account` (`QuantumSafeChatKeyStore`), Secure Enclave-wrapped as group bags are.
    private func loadQuantumSafeChatKeys(account: String) -> [NotificationQuantumSafe.ChatKey] {
        guard !account.isEmpty, let deviceId = deviceIdentifier(),
              let data = loadPrivateKeyWithAccount(account: "kachat_pq_chats.\(deviceId).\(account.lowercased())") else { return [] }
        return NotificationQuantumSafe.decodeChatKeys(data)
    }

    private func loadPrivateKey() -> Data? {
        // Try device-specific storage first (new format)
        if let deviceId = deviceIdentifier(),
           let data = loadPrivateKeyWithAccount(account: "\(keychainPrivateKeyAccount).\(deviceId)") {
            return data
        }

        // Fallback to legacy storage (old format without device ID)
        return loadPrivateKeyWithAccount(account: keychainPrivateKeyAccount)
    }

    private func loadPrivateKeyWithAccount(account: String) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainServiceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        if let accessGroup = keychainAccessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            if status != errSecSuccess {
                // the account name holds the wallet address (and a group id): only its end is logged
                NSLog("[NotificationService] keychain read failed for account=…%@: %d", String(account.suffix(8)), status)
            }
            return nil
        }

        if data.starts(with: secureEnclaveHeader) {
            if let unwrapped = unwrapPrivateKey(data) {
                return unwrapped
            }
            NSLog("[NotificationService] failed to unwrap secure enclave private key")
            return nil
        }

        return data
    }

    /// Returns a stable device identifier derived from the Secure Enclave public key hash
    private func deviceIdentifier() -> String? {
        guard let seKey = secureEnclavePrivateKey() else {
            return nil
        }

        guard let publicKey = SecKeyCopyPublicKey(seKey) else {
            return nil
        }

        var error: Unmanaged<CFError>?
        guard let publicKeyData = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            return nil
        }

        // Hash the public key to create a stable, short identifier (same as main app)
        let hash = SHA256.hash(data: publicKeyData)
        let deviceId = hash.prefix(8).map { String(format: "%02x", $0) }.joined()
        return deviceId
    }

    private enum SecureEnclaveAlgorithm: UInt8 {
        case eciesCofactorSha256AesGcm = 1
        case eciesStandardSha256AesGcm = 2

        var secKeyAlgorithm: SecKeyAlgorithm {
            switch self {
            case .eciesCofactorSha256AesGcm:
                return .eciesEncryptionCofactorX963SHA256AESGCM
            case .eciesStandardSha256AesGcm:
                return .eciesEncryptionStandardX963SHA256AESGCM
            }
        }
    }

    private func unwrapPrivateKey(_ wrapped: Data) -> Data? {
        guard wrapped.count > secureEnclaveHeader.count + 1 else {
            return nil
        }

        let algorithmId = wrapped[secureEnclaveHeader.count]
        let encrypted = wrapped.dropFirst(secureEnclaveHeader.count + 1)

        guard let algorithm = SecureEnclaveAlgorithm(rawValue: algorithmId)?.secKeyAlgorithm else {
            return nil
        }

        guard let securePrivateKey = secureEnclavePrivateKey() else {
            return nil
        }

        guard SecKeyIsAlgorithmSupported(securePrivateKey, .decrypt, algorithm) else {
            return nil
        }

        var error: Unmanaged<CFError>?
        guard let decrypted = SecKeyCreateDecryptedData(
            securePrivateKey,
            algorithm,
            encrypted as CFData,
            &error
        ) as Data? else {
            return nil
        }

        return decrypted
    }

    private func secureEnclavePrivateKey() -> SecKey? {
        let tagData = secureEnclaveTag.data(using: .utf8) ?? Data()
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tagData,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecReturnRef as String: true,
        ]
        if let accessGroup = keychainAccessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess, let keyRef = result else {
            return nil
        }
        guard CFGetTypeID(keyRef) == SecKeyGetTypeID() else {
            return nil
        }
        return unsafeBitCast(keyRef, to: SecKey.self)
    }

    private func storeLastPushDebug(payload: String?, messageType: String, sender: String, txId: String) {
        // Belt and braces: the call site is already gated on verboseLoggingEnabled, but keep
        // the guard here too so no future caller can store push payloads with the flag off.
        guard verboseLoggingEnabled, let defaults = UserDefaults(suiteName: appGroupIdentifier) else { return }
        defaults.set(payload, forKey: "last_push_payload")
        defaults.set(payload?.count ?? 0, forKey: "last_push_payload_len")
        defaults.set(messageType, forKey: "last_push_type")
        defaults.set(sender, forKey: "last_push_sender")
        defaults.set(txId, forKey: "last_push_tx_id")
        defaults.set(Int64(Date().timeIntervalSince1970 * 1000), forKey: "last_push_ts")
    }

    private func storeLastPushDecryptStatus(_ status: String) {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier) else { return }
        defaults.set(status, forKey: "last_push_decrypt_status")
    }
}

// MARK: - KaChat Cipher (Notification Extension)

private struct NotificationCipher {
    struct EncryptedMessage {
        let nonce: Data
        let ephemeralPublicKey: Data
        let ciphertext: Data

        init?(fromBytes bytes: Data) {
            guard bytes.count > 45 else { return nil }
            let nonce = bytes.prefix(12)
            // Offsets are relative to startIndex: a Data slice keeps its parent's indices, so
            // absolute `bytes[12]` would read the wrong byte (or trap) when handed a slice.
            let keyStart = bytes.startIndex + 12
            let isSec1Compressed = bytes[keyStart] == 0x02 || bytes[keyStart] == 0x03
            let keySize = isSec1Compressed ? 33 : 32
            let keyEnd = keyStart + keySize
            guard bytes.endIndex >= keyEnd else { return nil }

            let ephemeralPublicKey = bytes[keyStart..<keyEnd]
            let ciphertext = bytes[keyEnd...]

            self.nonce = Data(nonce)
            self.ephemeralPublicKey = Data(ephemeralPublicKey)
            self.ciphertext = Data(ciphertext)
        }

        init?(fromHex hex: String) {
            guard let bytes = Data(hexString: hex) else { return nil }
            self.init(fromBytes: bytes)
        }
    }

    static func decryptHex(_ hexMessage: String, privateKey: Data) throws -> String {
        guard let encrypted = EncryptedMessage(fromHex: hexMessage) else {
            throw CipherError.invalidEncryptedMessage
        }
        return try decrypt(encrypted, privateKey: privateKey)
    }

    /// A first-contact message, `kchat:1:dm:<inbox tag>:<alias>:<sealed>`, is a contextual
    /// message plus the recipient's inbox tag - read it as `kchat:1:comm:<alias>:<sealed>`.
    /// Mirrors the app's `ContextualPayloadFormat` (NO_HANDSHAKE_MESSAGING.md).
    /// The alias of a contextual message (`kchat:1:comm:<alias>:<sealed>`, a first contact's read as one), or nil.
    static func contextualAlias(_ payloadHex: String) -> String? {
        guard let payload = decodePayloadString(from: payloadHex).map(normalizedFirstContact),
              payload.hasPrefix("kchat:1:comm:") || payload.hasPrefix("ciph_msg:1:comm:") else { return nil }
        let parts = payload.split(separator: ":", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count >= 5, !parts[3].isEmpty else { return nil }
        return String(parts[3])
    }

    static func normalizedFirstContact(_ payload: String) -> String {
        let prefix = "kchat:1:dm:"
        guard payload.hasPrefix(prefix) else { return payload }
        let rest = payload.dropFirst(prefix.count)
        guard let colon = rest.firstIndex(of: ":") else { return payload }
        return "kchat:1:comm:" + rest[rest.index(after: colon)...]
    }

    /// The status for a `kchat:1:comm:` / `ciph_msg:1:comm:` message whose seal this key failed to
    /// open. Only that framing counts: the raw fallbacks below try bytes that may not be a
    /// message at all, so a failure there proves nothing.
    static let notForThisKey = "payload_not_for_this_key"

    /// The sealed bytes in a contextual payload, in any of the forms `decryptContextualPayloadDebug` reads (the
    /// `kchat:1:comm:` payload, base64, hex), for the quantum-safe check.
    static func sealedBytes(_ payloadHex: String) -> Data? {
        var candidates: [Data?] = []
        if let payloadString = decodePayloadString(from: payloadHex).map(normalizedFirstContact) {
            if payloadString.hasPrefix("kchat:1:comm:") || payloadString.hasPrefix("ciph_msg:1:comm:") {
                let parts = payloadString.split(separator: ":", maxSplits: 4, omittingEmptySubsequences: false)
                if parts.count >= 5 { candidates.append(Data(base64Encoded: String(parts[4]))) }
            } else {
                // the indexer's hex(base64(sealed))
                candidates.append(Data(base64Encoded: payloadString))
            }
        }
        if let data = Data(base64Encoded: payloadHex) {
            candidates.append(data)
            candidates.append(String(data: data, encoding: .utf8).flatMap { Data(hexString: $0) })
        }
        candidates.append(Data(hexString: payloadHex))
        return candidates.compactMap { $0 }.first { $0.prefix(3) == NotificationQuantumSafe.magic }
    }

    static func decryptContextualPayloadDebug(_ payloadHex: String, privateKey: Data) -> (String?, String?) {
        var firstError: String?

        if let payloadString = decodePayloadString(from: payloadHex).map(normalizedFirstContact),
           (payloadString.hasPrefix("kchat:1:comm:") || payloadString.hasPrefix("ciph_msg:1:comm:")) {
            let (message, error) = decryptContextualProtocolPayload(payloadString, privateKey: privateKey)
            if let message {
                return (message, nil)
            }
            if error == notForThisKey {
                return (nil, notForThisKey)
            }
            firstError = error ?? "payload_protocol_decode_failed"
        }

        if let encryptedData = Data(base64Encoded: payloadHex) {
            let (message, error) = decryptEncryptedBytes(encryptedData, privateKey: privateKey)
            if let message {
                return (message, nil)
            }
            if firstError == nil {
                firstError = error
            }

            if let utf8 = String(data: encryptedData, encoding: .utf8) {
                if let nestedHex = Data(hexString: utf8) {
                    let (nestedMessage, nestedError) = decryptEncryptedBytes(nestedHex, privateKey: privateKey)
                    if let nestedMessage {
                        return (nestedMessage, nil)
                    }
                    if firstError == nil {
                        firstError = nestedError
                    }
                }

                if let nestedPayloadString = decodePayloadString(from: utf8).map(normalizedFirstContact),
                   (nestedPayloadString.hasPrefix("kchat:1:comm:") || nestedPayloadString.hasPrefix("ciph_msg:1:comm:")) {
                    let (nestedMessage, nestedError) = decryptContextualProtocolPayload(
                        nestedPayloadString,
                        privateKey: privateKey
                    )
                    if let nestedMessage {
                        return (nestedMessage, nil)
                    }
                    if firstError == nil {
                        firstError = nestedError
                    }
                }
            }
        }

        if let encryptedData = Data(hexString: payloadHex) {
            let (message, error) = decryptEncryptedBytes(encryptedData, privateKey: privateKey)
            if let message {
                return (message, nil)
            }
            if firstError == nil {
                firstError = error
            }
        }

        return (nil, firstError == notForThisKey ? "payload_decrypt_failed" : firstError ?? "payload_decode_failed")
    }

    private static func decryptContextualProtocolPayload(
        _ payloadString: String,
        privateKey: Data
    ) -> (String?, String?) {
        let parts = payloadString.split(separator: ":", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count >= 5 else { return (nil, "payload_parts_invalid") }

        let base64String = String(parts[4])
        guard !base64String.isEmpty else { return (nil, "payload_base64_empty") }
        guard let encryptedData = Data(base64Encoded: base64String) else {
            return (nil, "payload_base64_decode_failed")
        }
        return decryptEncryptedBytes(encryptedData, privateKey: privateKey)
    }

    private static func decodePayloadString(from payloadHex: String) -> String? {
        if let payloadData = Data(hexString: payloadHex),
           let payloadString = String(data: payloadData, encoding: .utf8) {
            return payloadString
        }

        if payloadHex.hasPrefix("kchat:") || payloadHex.hasPrefix("ciph_msg:") {
            return payloadHex
        }

        return nil
    }

    private static func decryptEncryptedBytes(_ encryptedData: Data, privateKey: Data) -> (String?, String?) {
        guard let encrypted = EncryptedMessage(fromBytes: encryptedData) else {
            return (nil, "payload_encrypted_parse_failed_len_\(encryptedData.count)")
        }

        do {
            let message = try decrypt(encrypted, privateKey: privateKey)
            return (message, nil)
        } catch {
            if let cryptoError = error as? CryptoKit.CryptoKitError, case .authenticationFailure = cryptoError {
                return (nil, notForThisKey)
            }
            return (nil, "payload_decrypt_failed_len_\(encryptedData.count)")
        }
    }

    private static func decrypt(_ encryptedMessage: EncryptedMessage, privateKey: Data) throws -> String {
        guard encryptedMessage.ephemeralPublicKey.count == 33 else {
            throw CipherError.invalidPublicKey
        }

        let sharedSecret = try performECDH(
            privateKey: privateKey,
            ephemeralPublicKey: encryptedMessage.ephemeralPublicKey
        )

        let derivedKey = deriveKey(sharedSecret: sharedSecret)

        guard encryptedMessage.ciphertext.count >= 16 else {
            throw CipherError.invalidEncryptedMessage
        }

        let tagLength = 16
        let actualCiphertext = encryptedMessage.ciphertext.dropLast(tagLength)
        let tag = encryptedMessage.ciphertext.suffix(tagLength)

        let nonce = try ChaChaPoly.Nonce(data: encryptedMessage.nonce)
        let sealedBox = try ChaChaPoly.SealedBox(
            nonce: nonce,
            ciphertext: actualCiphertext,
            tag: tag
        )

        let symmetricKey = SymmetricKey(data: derivedKey)
        let plaintext = try ChaChaPoly.open(sealedBox, using: symmetricKey)
        // the binary media frame (photo / voice note) - see the app's ContextualMediaFrame
        if let media = mediaFrameEnvelope(plaintext) { return media }
        guard let result = String(data: plaintext, encoding: .utf8) else {
            throw CipherError.invalidPlaintext
        }
        return result
    }

    /// The app's `ContextualMediaFrame.envelopeText`, for the extension's own decrypt: a binary
    /// media frame (0xFF 'K' 'C' 'M' 0x01 | u32 BE header length | header JSON | raw bytes)
    /// becomes the same media-file JSON the text form carried.
    static func mediaFrameEnvelope(_ data: Data) -> String? {
        let magic: [UInt8] = [0xFF, 0x4B, 0x43, 0x4D, 0x01]
        let bytes = [UInt8](data)
        guard bytes.count > magic.count + 4, Array(bytes[0..<magic.count]) == magic else { return nil }
        let headerLength = bytes[magic.count..<(magic.count + 4)].reduce(0) { ($0 << 8) | Int($1) }
        let headerStart = magic.count + 4
        guard headerLength > 0, headerStart + headerLength <= bytes.count,
              let header = (try? JSONSerialization.jsonObject(with: Data(bytes[headerStart..<(headerStart + headerLength)]))) as? [String: Any],
              let mimeType = header["mimeType"] as? String, !mimeType.isEmpty else { return nil }
        let raw = Data(bytes[(headerStart + headerLength)...])
        guard !raw.isEmpty else { return nil }
        let name = jsonEscaped((header["name"] as? String) ?? "file")
        let mime = jsonEscaped(mimeType)
        // A long voice note's part tag, as the app's MediaFileEnvelope writes it (before content).
        var part = ""
        let lowered = mimeType.lowercased()
        let tagKey = lowered.hasPrefix("audio/") ? "voicePart" : (lowered.hasPrefix("image/") ? "mediaPart" : nil)
        if let tagKey, let tag = NotificationService.voicePart(from: header[tagKey]) {
            part = ",\"\(tagKey)\":{\"id\":\"\(tag.id)\",\"index\":\(tag.index),\"count\":\(tag.count)}"
        }
        return "{\"type\":\"file\",\"name\":\"\(name)\",\"size\":\(raw.count),\"mimeType\":\"\(mime)\"\(part),\"content\":\"data:\(mime);base64,\(raw.base64EncodedString())\"}"
    }

    /// `text` as the inside of a JSON string: quotes, backslashes and every control character
    /// escaped. Written by hand rather than with JSONSerialization so the keys keep the order
    /// the part-tag sniff relies on, and "/" stays unescaped (`"mimeType":"audio/`).
    static func jsonEscaped(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{2028}", "\u{2029}":
                out += String(format: "\\u%04x", scalar.value)
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    private static func performECDH(privateKey: Data, ephemeralPublicKey: Data) throws -> Data {
        let privKey = try P256K.KeyAgreement.PrivateKey(dataRepresentation: privateKey)
        let pubKey = try P256K.KeyAgreement.PublicKey(
            dataRepresentation: ephemeralPublicKey,
            format: .compressed
        )

        let sharedSecretBytes = try privKey.sharedSecretFromKeyAgreement(
            with: pubKey,
            format: .compressed
        )

        var xCoordinate = Data()
        sharedSecretBytes.withUnsafeBytes { bytes in
            if bytes.count >= 33 {
                xCoordinate = Data(bytes[1..<33])
            } else if bytes.count == 32 {
                xCoordinate = Data(bytes)
            }
        }

        guard xCoordinate.count == 32 else {
            throw CipherError.decryptionFailed
        }

        return xCoordinate
    }

    private static func deriveKey(sharedSecret: Data) -> Data {
        let inputKey = SymmetricKey(data: sharedSecret)
        let derivedKey = HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: inputKey,
            salt: Data(),
            info: Data(),
            outputByteCount: 32
        )

        return derivedKey.withUnsafeBytes { bytes in
            Data(Array(bytes))
        }
    }

    enum CipherError: LocalizedError {
        case invalidEncryptedMessage
        case invalidPublicKey
        case invalidPrivateKey
        case decryptionFailed
        case invalidPlaintext
    }
}

// MARK: - Group Chat Models (Notification Extension)

/// Mirrors `SharedGroup`/`SharedGroupMember` in the main app's `SharedDataManager.swift` - this
/// target doesn't compile that file, so the shape is duplicated (same JSON keys, since both
/// sides use default `Codable` synthesis with no custom `CodingKeys`).
private struct SharedGroup: Codable {
    let groupId: String
    let name: String
    let adminAddress: String
    let members: [SharedGroupMember]
}

private struct SharedGroupMember: Codable {
    let address: String
    let xOnlyPubKeyHex: String
    let displayName: String?
}

/// Mirrors `GroupBag` in the main app's `Models.swift` - same JSON keys (default `Codable`
/// synthesis, no custom `CodingKeys`), read from the same shared Keychain access group.
private struct SharedGroupBag: Codable {
    let groupId: String
    let groupSeed: String?
    let groupRootEpoch: String
    let blindingKey: String
    let currentEpoch: UInt64
    let deviceId: String
    let msgCounter: UInt64
    /// Retired epochs' roots. Without these a push for a message sent before the last membership
    /// change cannot be decrypted here, and the banner falls back to the generic text - the same
    /// omission that used to make the app itself lose group history.
    let previousRoots: [String: String]?
    /// Other roots an epoch had: two of the admin's devices changed the group at once.
    let replacedRoots: [String: [String]]?

    private enum CodingKeys: String, CodingKey {
        case groupId, groupSeed, groupRootEpoch, blindingKey, currentEpoch, deviceId, msgCounter, previousRoots, replacedRoots
    }

    /// Hand-written for one reason: `previousRoots` must NEVER fail the whole bag. The main app
    /// writes this blob with its own tolerant decoder (see `GroupBag`), so an older or odd shape
    /// under that key has to degrade to "no archive" rather than take group push decryption down
    /// with it.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        groupId = try container.decode(String.self, forKey: .groupId)
        groupSeed = try container.decodeIfPresent(String.self, forKey: .groupSeed)
        groupRootEpoch = try container.decode(String.self, forKey: .groupRootEpoch)
        blindingKey = try container.decode(String.self, forKey: .blindingKey)
        currentEpoch = try container.decode(UInt64.self, forKey: .currentEpoch)
        deviceId = try container.decode(String.self, forKey: .deviceId)
        msgCounter = try container.decode(UInt64.self, forKey: .msgCounter)
        previousRoots = ((try? container.decodeIfPresent([String: String].self, forKey: .previousRoots)) ?? nil)
        replacedRoots = ((try? container.decodeIfPresent([String: [String]].self, forKey: .replacedRoots)) ?? nil)
    }
}

// MARK: - Group Chat Cipher (Notification Extension)

/// Minimal duplicated port of the main app's `GroupCipher.swift` - just enough to verify and
/// decrypt an incoming `gcomm` message and verify/parse a `gctl_root` control payload. Same
/// duplication rationale as `NotificationCipher` above (this target doesn't compile the main
/// app's sources). Keep in sync with `GroupCipher.swift` if the protocol ever changes.
private struct NotificationGroupCipher {
    struct ParsedGroupMessage {
        let blindedGroupId: Data
        let epoch: UInt64
        let senderId: Data
        let senderPubKey: Data
        let msgId: Data
        let ciphertext: Data
        let signature: Data
    }

    static func parseGroupMessagePayload(_ payloadString: String) -> ParsedGroupMessage? {
        let prefix: String
        if payloadString.hasPrefix("kchat:1:gcomm:") { prefix = "kchat:1:gcomm:" }
        else if payloadString.hasPrefix("ciph_msg:1:gcomm:") { prefix = "ciph_msg:1:gcomm:" }
        else { return nil }
        let rest = payloadString.dropFirst(prefix.count)
        let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 7 else { return nil }
        guard let blindedGroupId = Data(hexString: String(parts[0])),
              let epoch = UInt64(parts[1]),
              let senderId = Data(hexString: String(parts[2])),
              let senderPubKey = Data(hexString: String(parts[3])),
              let msgId = Data(hexString: String(parts[4])),
              let ciphertext = Data(hexString: String(parts[5])),
              let signature = Data(hexString: String(parts[6])) else {
            return nil
        }
        return ParsedGroupMessage(
            blindedGroupId: blindedGroupId, epoch: epoch, senderId: senderId,
            senderPubKey: senderPubKey, msgId: msgId, ciphertext: ciphertext, signature: signature
        )
    }

    struct GroupRootPayload: Codable {
        var type = "gctl_root"
        var v: UInt8 = 1
        var groupId: String
        var epoch: UInt64
        var groupRootEpoch: String
        var blindingKey: String
        var adminSigningPub: String
        var members: [String]
        var name: String
        var sig: String

        enum CodingKeys: String, CodingKey {
            case type, v
            case groupId = "group_id"
            case epoch
            case groupRootEpoch = "group_root_epoch"
            case blindingKey = "blinding_key"
            case adminSigningPub = "admin_signing_pub"
            case members, name, sig
        }
    }

    static func verifyRootPayload(_ payload: GroupRootPayload) -> Bool {
        guard let groupId = Data(hexString: payload.groupId),
              let groupRootEpoch = Data(hexString: payload.groupRootEpoch),
              let blindingKey = Data(hexString: payload.blindingKey),
              let adminSigningPub = Data(hexString: payload.adminSigningPub),
              let sig = Data(hexString: payload.sig) else {
            return false
        }
        var signingPayload = Data([payload.v])
        signingPayload.append(Data("gctl_root".utf8))
        signingPayload.append(groupId)
        signingPayload.append(leBytes(payload.epoch))
        signingPayload.append(groupRootEpoch)
        signingPayload.append(blindingKey)
        signingPayload.append(adminSigningPub)
        return verify(sig, message: signingPayload, xOnlyPublicKey: adminSigningPub)
    }

    static func deriveBlindedGroupId(blindingKey: Data, memberXOnlyPubKey: Data) -> Data {
        hkdf(ikm: blindingKey, salt: memberXOnlyPubKey, info: Data("kasia:blinded_gid".utf8))
    }

    static func deriveSenderId(senderAddress: String) -> Data {
        Data(CryptoKit.SHA256.hash(data: Data(senderAddress.utf8)))
    }

    static func deriveGroupRootEpoch(groupSeed: Data, groupId: Data, epoch: UInt64) -> Data {
        hkdf(ikm: groupSeed, salt: groupId + leBytes(epoch), info: Data("kasia:groot".utf8))
    }

    static func deriveSenderKey(groupRootEpoch: Data, groupId: Data, epoch: UInt64, senderId: Data) -> Data {
        hkdf(ikm: groupRootEpoch, salt: groupId + leBytes(epoch), info: Data("kasia:gcomm:key".utf8) + senderId)
    }

    static func deriveSenderNonceKey(groupRootEpoch: Data, groupId: Data, epoch: UInt64, senderId: Data) -> Data {
        hkdf(ikm: groupRootEpoch, salt: groupId + leBytes(epoch), info: Data("kasia:gcomm:nonce".utf8) + senderId)
    }

    static func deriveNonce(senderNonceKey: Data, msgId: Data) -> Data {
        hkdf(ikm: senderNonceKey, salt: msgId, info: Data("kasia:gcomm:nonce".utf8), outputByteCount: 12)
    }

    static func buildMessageAAD(groupId: Data, epoch: UInt64, senderId: Data, msgId: Data) -> Data {
        var aad = Data([0x01])
        aad.append(Data("gcomm".utf8))
        aad.append(groupId)
        aad.append(leBytes(epoch))
        aad.append(senderId)
        aad.append(msgId)
        return aad
    }

    static func decryptMessage(
        ciphertextWithTag: Data,
        groupRootEpoch: Data,
        groupId: Data,
        epoch: UInt64,
        senderId: Data,
        msgId: Data
    ) throws -> String {
        guard ciphertextWithTag.count >= 16 else {
            throw NotificationCipher.CipherError.invalidEncryptedMessage
        }
        let senderKey = deriveSenderKey(groupRootEpoch: groupRootEpoch, groupId: groupId, epoch: epoch, senderId: senderId)
        let senderNonceKey = deriveSenderNonceKey(groupRootEpoch: groupRootEpoch, groupId: groupId, epoch: epoch, senderId: senderId)
        let nonceBytes = deriveNonce(senderNonceKey: senderNonceKey, msgId: msgId)
        let aad = buildMessageAAD(groupId: groupId, epoch: epoch, senderId: senderId, msgId: msgId)
        let tag = ciphertextWithTag.suffix(16)
        let ciphertext = ciphertextWithTag.dropLast(16)
        let nonce = try ChaChaPoly.Nonce(data: nonceBytes)
        let sealedBox = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        let key = SymmetricKey(data: senderKey)
        let plaintext = try ChaChaPoly.open(sealedBox, using: key, authenticating: aad)
        // A group voice note is the binary media frame (the app's GroupCipher.decryptMessage).
        if let media = NotificationCipher.mediaFrameEnvelope(plaintext) { return media }
        guard let result = String(data: plaintext, encoding: .utf8) else {
            throw NotificationCipher.CipherError.invalidPlaintext
        }
        return result
    }

    static func verify(_ signature: Data, message: Data, xOnlyPublicKey: Data) -> Bool {
        guard xOnlyPublicKey.count == 32 else { return false }
        guard let schnorrSig = try? P256K.Schnorr.SchnorrSignature(dataRepresentation: signature) else {
            return false
        }
        let xonlyKey = P256K.Schnorr.XonlyKey(dataRepresentation: xOnlyPublicKey)
        var messageBytes = [UInt8](message)
        let isValid = xonlyKey.isValid(schnorrSig, for: &messageBytes)
        for index in messageBytes.indices { messageBytes[index] = 0 }
        return isValid
    }

    private static func leBytes(_ value: UInt64) -> Data {
        var le = value.littleEndian
        return Data(bytes: &le, count: 8)
    }

    private static func hkdf(ikm: Data, salt: Data, info: Data, outputByteCount: Int = 32) -> Data {
        let inputKey = SymmetricKey(data: ikm)
        let derived = HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: inputKey,
            salt: salt,
            info: info,
            outputByteCount: outputByteCount
        )
        return derived.withUnsafeBytes { Data(Array($0)) }
    }
}

private extension Data {
    /// Hex digits only (either case), an even number of them. `UInt8(_:radix:)` alone would take
    /// a sign ("+a" reads as 0x0a), so a copy of an id could pass as a different string.
    init?(hexString: String) {
        let bytes = Array(hexString.utf8)
        guard bytes.count % 2 == 0 else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: return c - 0x30
            case 0x61...0x66: return c - 0x61 + 10
            case 0x41...0x46: return c - 0x41 + 10
            default: return nil
            }
        }
        var data = Data(capacity: bytes.count / 2)
        var index = 0
        while index < bytes.count {
            guard let high = nibble(bytes[index]), let low = nibble(bytes[index + 1]) else { return nil }
            data.append(high << 4 | low)
            index += 2
        }
        self = data
    }
}
