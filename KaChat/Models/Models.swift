import Foundation
import SwiftUI
import Security

// MARK: - Dynamic Coding Key (for dual camelCase/snake_case decode)

enum SharedFormatting {
    static let chatTime: DateFormatter = {
        let formatter = DateFormatter()
        // 12-hour, not tied to the device's 24-hour system setting - message timestamps should
        // read the same everywhere in the app regardless of the user's locale/region settings.
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "h:mm a"
        return formatter
    }()

    static let chatDay: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return formatter
    }()

    static let chatDayWithYear: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, yyyy"
        return formatter
    }()

    /// "Dec 31" this year, "Dec 31, 2025" any other: without the year an old date read as one to come (2026-12-11).
    static func chatDayLabel(_ date: Date) -> String {
        Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
            ? chatDay.string(from: date)
            : chatDayWithYear.string(from: date)
    }

    static let mediumDateShortTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}

enum SharedDetectors {
    static let link = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
}

private struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
    init?(intValue: Int) { self.stringValue = "\(intValue)"; self.intValue = intValue }
}

// MARK: - Wallet Models

struct Wallet: Codable, Equatable {
    let publicAddress: String
    let publicKey: String
    var alias: String
    let createdAt: Date
    var balanceSompi: UInt64?

    // Spending-chain state (see WalletManager's spending-address derivation). Optional so
    // existing Keychain-stored Wallet JSON without these keys still decodes (synthesized
    // Decodable treats a missing key on an Optional property as nil, not a decode failure).
    var spendingAddressIndex: Int?
    var maxSpendingAddressIndex: Int?

    /// The spending-chain index currently active as the "primary" spending address.
    var effectiveSpendingAddressIndex: Int { spendingAddressIndex ?? 0 }

    /// The highest spending-chain index ever generated/shown in Manage Addresses.
    /// LEGACY chain only: the primary pointer counts while it is on the legacy chain. Once a
    /// spend rotated the primary onto the quantum chain (KIP-22, index >= quantumIndexBase), the
    /// pointer made this a million, and every legacy range loop - own-address sets, the activity
    /// watcher, Profile's balances - tried to derive a million addresses on the main thread.
    var effectiveMaxSpendingAddressIndex: Int {
        let base = WalletManager.quantumIndexBase
        let stored = maxSpendingAddressIndex ?? 0
        return max(stored < base ? stored : 0, effectiveSpendingAddressIndex < base ? effectiveSpendingAddressIndex : 0)
    }

}

/// A single derived spending-chain address as shown in Manage Addresses — always re-derived
/// live from the seed + index rather than persisted, matching Android (only the index bounds
/// are stored, never the address list itself).
struct SpendingAddressEntry: Identifiable, Equatable, Codable {
    let index: Int
    let address: String
    let balanceSompi: UInt64
    let isCurrent: Bool
    /// Whether this address has ever appeared in a transaction (independent of current
    /// balance — swept-to-zero addresses still count as used). Defaults false until the
    /// network history check completes.
    var everUsed: Bool = false
    /// User-assigned display name for this address, if any.
    var label: String?
    /// True when the read that made this row couldn't learn its balance (its 0 isn't one): kept with the row, so saving the
    /// list never turns it into a known 0 (audit 2026-12-08-5 L30). Optional, so lists saved before decode.
    var balanceUnknown: Bool? = nil
    /// A quantum-safe (KIP-22) slot: public index `WalletManager.quantumIndexBase + n`. Computed,
    /// so cached entry lists from before the upgrade decode unchanged.
    var isQuantum: Bool { index >= WalletManager.quantumIndexBase }
    /// The row's number on its own chain, both named "Address #n" (see
    /// `WalletManager.addressNumber`; the shield is what tells the chains apart).
    var displayTitle: String {
        String(format: AppLocalization.string("Address #%lld"), locale: AppLocalization.locale,
               Int64(WalletManager.addressNumber(forIndex: index)))
    }
    /// Whether this address is hidden from the main Manage Addresses list. Enforced
    /// server-side (WalletManager.setSpendingAddressHidden refuses to hide the primary
    /// address or one with a balance) — this flag alone should never be trusted to imply
    /// "safe to hide."
    var hidden: Bool = false

    var id: Int { index }

    var displayLabel: String {
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? displayTitle : trimmed
    }

}

struct SeedPhrase: Codable {
    let words: [String]

    /// Optional BIP39 passphrase (the "25th word"). Combined with the mnemonic during seed
    /// derivation (`BIP39.mnemonicToSeed`) to unlock a distinct, hidden account. Optional so
    /// wallets stored before this feature still decode (a missing key on an Optional synthesizes
    /// as `nil`, same trick as `Wallet.spendingAddressIndex`). `nil` and `""` are equivalent
    /// (no passphrase). Persisted Secure-Enclave-wrapped and device-only alongside the words
    /// (see `KeychainService.saveSeedPhrase`), so the account auto-unlocks like any other.
    var passphrase: String?

    var phrase: String {
        words.joined(separator: " ")
    }

    /// What every Copy of recovery words puts on the clipboard: one per line with its place, "1. spirit" (owner, 2026-12-17).
    /// K's own Paste (`ImportWalletView`, the vaults' `RecoveryPhraseEntryView`) leaves the numbers out.
    static func numbered(_ words: [String]) -> String {
        words.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
    }

    init(words: [String], passphrase: String? = nil) {
        self.words = words
        self.passphrase = passphrase
    }

    init?(phrase: String, passphrase: String? = nil) {
        // Split by any whitespace including newlines, tabs, etc.
        let words = phrase.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }

        guard words.count == 12 || words.count == 24 else {
            return nil
        }
        self.words = words
        self.passphrase = passphrase
    }
}

// MARK: - Contact Models

enum ContactNotificationMode: String, Codable, CaseIterable {
    case off
    case noSound
    case sound

    var displayName: String {
        switch self {
        case .off: return AppLocalization.string("Off")
        case .noSound: return AppLocalization.string("No Sound")
        case .sound: return AppLocalization.string("Sound")
        }
    }
}

struct Contact: Codable, Identifiable, Equatable, Hashable {
    let id: UUID
    var address: String
    /// A bot's is its own name, whatever it's set to (`BotNames`).
    var alias: String {
        didSet { if let bot = KaChatBot.name(for: address), alias != bot { alias = bot } }
    }
    var addedAt: Date
    var lastMessageAt: Date?
    var isAutoAdded: Bool
    var notificationModeOverride: ContactNotificationMode?
    var hasSentOutgoingMessage: Bool
    /// When photos from this person start to show (`ContactsManager.photosUnlockDate`). Kept once
    /// known, so trimming old messages can't hide their photos again.
    var photosUnlockDate: Date?
    /// The name of the phone contact this contact was linked to before KaChat stopped using the
    /// phone's Contacts (2026-10-08). Read from old data only, never written back: the Address
    /// Book migration (`AddressBookManager.migrateLinkedNames`) moves it into the Address Book.
    var legacyLinkedName: String?
    /// A base64 JPEG photo carried in the cross-platform backup, shown as an avatar
    /// fallback when this device has no system-contact photo or KNS avatar. Lets a photo
    /// set on another device (e.g. desktop) appear here after a restore. Optional so
    /// contacts stored before this field decode cleanly.
    var backupPhoto: String?

    init(
        id: UUID = UUID(),
        address: String,
        alias: String = "",
        addedAt: Date = Date(),
        lastMessageAt: Date? = nil,
        isAutoAdded: Bool = false,
        notificationModeOverride: ContactNotificationMode? = nil,
        hasSentOutgoingMessage: Bool = false,
        photosUnlockDate: Date? = nil,
        backupPhoto: String? = nil
    ) {
        self.id = id
        self.address = address
        self.alias = KaChatBot.name(for: address) ?? (alias.isEmpty ? Contact.generateDefaultAlias(from: address) : alias)
        self.addedAt = addedAt
        self.lastMessageAt = lastMessageAt
        self.isAutoAdded = isAutoAdded
        self.notificationModeOverride = notificationModeOverride
        self.hasSentOutgoingMessage = hasSentOutgoingMessage
        self.photosUnlockDate = photosUnlockDate
        self.backupPhoto = backupPhoto
    }

    enum CodingKeys: String, CodingKey {
        case id
        case address
        case alias
        case addedAt
        case lastMessageAt
        case isAutoAdded
        case notificationModeOverride
        case notificationsMuted // Legacy key migrated into notificationModeOverride
        case hasSentOutgoingMessage
        case photosUnlockDate
        // Legacy phone-contact link, decoded once for the Address Book migration, never encoded.
        case systemContactId
        case systemDisplayNameSnapshot
        case backupPhoto
    }

    // Custom decoding to handle missing fields in existing data
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        address = try container.decode(String.self, forKey: .address)
        let savedAlias = try container.decode(String.self, forKey: .alias)
        alias = KaChatBot.name(for: address) ?? savedAlias
        addedAt = try container.decode(Date.self, forKey: .addedAt)
        lastMessageAt = try container.decodeIfPresent(Date.self, forKey: .lastMessageAt)
        isAutoAdded = try container.decodeIfPresent(Bool.self, forKey: .isAutoAdded) ?? false
        if let storedMode = try container.decodeIfPresent(ContactNotificationMode.self, forKey: .notificationModeOverride) {
            notificationModeOverride = storedMode
        } else {
            let legacyMuted = try container.decodeIfPresent(Bool.self, forKey: .notificationsMuted) ?? false
            notificationModeOverride = legacyMuted ? .off : nil
        }
        hasSentOutgoingMessage = try container.decodeIfPresent(Bool.self, forKey: .hasSentOutgoingMessage) ?? false
        photosUnlockDate = try container.decodeIfPresent(Date.self, forKey: .photosUnlockDate)
        if (try? container.decodeIfPresent(String.self, forKey: .systemContactId)) != nil,
           let linked = (try? container.decodeIfPresent(String.self, forKey: .systemDisplayNameSnapshot)) ?? nil,
           !linked.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            legacyLinkedName = linked
        }
        backupPhoto = try container.decodeIfPresent(String.self, forKey: .backupPhoto)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(address, forKey: .address)
        try container.encode(alias, forKey: .alias)
        try container.encode(addedAt, forKey: .addedAt)
        try container.encodeIfPresent(lastMessageAt, forKey: .lastMessageAt)
        try container.encode(isAutoAdded, forKey: .isAutoAdded)
        try container.encodeIfPresent(notificationModeOverride, forKey: .notificationModeOverride)
        try container.encode(hasSentOutgoingMessage, forKey: .hasSentOutgoingMessage)
        try container.encodeIfPresent(photosUnlockDate, forKey: .photosUnlockDate)
        try container.encodeIfPresent(backupPhoto, forKey: .backupPhoto)
    }

    /// The name the user actually typed for this contact, or nil when there is none.
    ///
    /// `alias` is never empty - the initializer seeds it with `generateDefaultAlias` so every
    /// legacy call site has something to show - so "no name assigned" reads as an alias that is
    /// still exactly that generated default. Display everywhere falls through in this order:
    /// assigned name -> KNS domain -> short address.
    var assignedName: String? {
        if let bot = KaChatBot.name(for: address) { return bot }
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != Contact.generateDefaultAlias(from: address) else { return nil }
        return trimmed
    }

    /// Matches Android's `KaspaAddress.shortDisplay`: "prefix:xxxx....xxxx" — shown wherever a
    /// contact has no alias/KNS domain set yet, instead of the old (and much less legible)
    /// last-8-raw-characters fallback.
    /// True for a bare `.kas` domain ("bob.kas"): since 5.2 never anyone's name in the app (a
    /// person is the name you gave them, their .kachat name or their address). Names like that
    /// came from KNS - set by old builds or by other platforms - not from the person.
    static func isKasDomainName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.count > 4 && trimmed.hasSuffix(".kas") && !trimmed.contains(where: \.isWhitespace)
    }

    static func generateDefaultAlias(from address: String) -> String {
        if let bot = KaChatBot.name(for: address) { return bot }
        let parts = address.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return address }
        let prefix = parts[0]
        let body = parts[1]
        guard body.count > 12 else { return "\(prefix):\(body)" }
        return "\(prefix):\(body.prefix(4))....\(body.suffix(4))"
    }
}

/// One saved Kaspa address in the Address Book (its own dock tab). Kept per wallet,
/// on this device and in the chat backup - never in the phone's Contacts.
struct AddressBookEntry: Codable, Identifiable, Equatable, Hashable {
    var id: UUID
    var address: String
    /// May be empty: the person removed the name they gave, and the address goes by who it is on
    /// chain again (its .kachat name, else the address). Read it through `customName`.
    var name: String

    /// The name the person gave this address, or nil when it has none.
    var customName: String? {
        if let bot = KaChatBot.name(for: address) { return bot }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    var note: String
    var createdAt: Date
    var updatedAt: Date
    /// The assigned photo as base64 JPEG - only in the backup archive. In the app it is a file
    /// (`AddressBookManager.photo(for:)`), so this stays nil everywhere else.
    var photo: String? = nil

    init(id: UUID = UUID(), address: String, name: String, note: String = "", createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id
        self.address = address
        self.name = name
        self.note = note
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

// MARK: - Message Models

struct ChatMessage: Codable, Identifiable, Equatable {
    let id: UUID
    let txId: String
    let senderAddress: String
    let receiverAddress: String
    let content: String
    let timestamp: Date
    let blockTime: UInt64
    let acceptingBlock: String?
    let isOutgoing: Bool
    let messageType: MessageType
    let deliveryStatus: DeliveryStatus

    /// Exact content of the cross-device fill-in slot created when this wallet's own outgoing
    /// message is discovered on-chain by a device that cannot decrypt it (own sends are encrypted
    /// for the recipient). The row keeps the message's place in the store and in backup archives
    /// until an archive restore delivers the real text (see
    /// `ChatService.preferMessage`), but it must NEVER be visible anywhere in the UI - every
    /// display surface filters with `isSentPlaceholder`. Single source of truth for the literal;
    /// do not duplicate the string.
    static let sentViaOtherDevicePlaceholder = "📤 Sent via another device"

    /// True if `content` is exactly the cross-device placeholder above. Use this (or the
    /// instance property) everywhere the placeholder is created, matched, or hidden.
    static func isSentPlaceholder(_ content: String) -> Bool {
        content == sentViaOtherDevicePlaceholder
    }

    /// See `ChatMessage.isSentPlaceholder(_:)`.
    var isSentPlaceholder: Bool {
        Self.isSentPlaceholder(content)
    }

    /// A message this account could not decrypt - typically one encrypted for another account
    /// that reached this contact's chat through an account mix-up. It reads as nothing, so it
    /// is hidden like the cross-device placeholder; the record stays, and a later successful
    /// decrypt replaces it (the dedupe prefers real content) and it appears.
    /// A payment's text as people read it: "Sent 1 KAS: Testing", never with the " — " the
    /// stored text keeps between amount and memo (owner, 2026-11-22). Stored content is
    /// unchanged: the payment card and older messages split on " — ".
    static func paymentDisplayText(_ content: String) -> String {
        guard let range = content.range(of: " — ") else { return content }
        return content.replacingCharacters(in: range, with: ": ")
    }

    /// `content`, with a payment's memo shown after a colon (`paymentDisplayText`).
    var readableContent: String {
        messageType == .payment ? Self.paymentDisplayText(content) : content
    }

    static let unreadablePlaceholder = "[Encrypted message]"

    /// What the app never shows: cross-device sends, undecryptable messages and call messages
    /// (`CallSignal`: other clients' calls, or ones an older build stored). Hidden from the chat,
    /// the chat-list preview and search, and never counted as unread.
    static func isHiddenPlaceholder(_ content: String) -> Bool {
        isSentPlaceholder(content) || content == unreadablePlaceholder || CallSignal.isCallSignal(content)
    }

    var isHiddenPlaceholder: Bool {
        Self.isHiddenPlaceholder(content)
    }

    enum MessageType: String, Codable {
        case handshake
        case contextual
        case payment
        case audio
    }

    enum DeliveryStatus: String, Codable {
        case pending
        case sent
        case failed
        case warning

        var priority: Int {
            switch self {
            case .pending:
                return 0
            case .warning:
                return 1
            case .failed:
                return 2
            case .sent:
                return 3
            }
        }
    }

    init(id: UUID = UUID(), txId: String, senderAddress: String, receiverAddress: String, content: String, timestamp: Date, blockTime: UInt64, acceptingBlock: String? = nil, isOutgoing: Bool, messageType: MessageType = .contextual, deliveryStatus: DeliveryStatus = .sent) {
        self.id = id
        self.txId = txId
        self.senderAddress = senderAddress
        self.receiverAddress = receiverAddress
        self.content = content
        self.timestamp = timestamp
        self.blockTime = blockTime
        self.acceptingBlock = acceptingBlock
        self.isOutgoing = isOutgoing
        self.messageType = messageType
        self.deliveryStatus = deliveryStatus
    }

    enum CodingKeys: String, CodingKey {
        case id
        case txId
        case senderAddress
        case receiverAddress
        case content
        case timestamp
        case blockTime
        case acceptingBlock
        case isOutgoing
        case messageType
        case deliveryStatus
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        txId = try container.decode(String.self, forKey: .txId)
        senderAddress = try container.decode(String.self, forKey: .senderAddress)
        receiverAddress = try container.decode(String.self, forKey: .receiverAddress)
        content = try container.decode(String.self, forKey: .content)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        blockTime = try container.decode(UInt64.self, forKey: .blockTime)
        acceptingBlock = try container.decodeIfPresent(String.self, forKey: .acceptingBlock)
        isOutgoing = try container.decode(Bool.self, forKey: .isOutgoing)
        messageType = try container.decode(MessageType.self, forKey: .messageType)
        if let storedStatus = try container.decodeIfPresent(DeliveryStatus.self, forKey: .deliveryStatus) {
            deliveryStatus = storedStatus
        } else if txId.hasPrefix("pending_") {
            deliveryStatus = .pending
        } else {
            deliveryStatus = .sent
        }
    }
}

struct Conversation: Identifiable, Equatable {
    let id: UUID
    let contact: Contact
    var messages: [ChatMessage] {
        didSet {
            // Appends are the hot path - a catch-up sync writes one message at a time - and a
            // single new tail decides in O(1): a placeholder never becomes the preview, an older
            // or equal timestamp leaves the first-among-equals in place, and a newer one wins.
            // Anything that is not a pure append (a replacement, a removal, an insert that left
            // the tail unchanged) rescans, so the answer is identical to the full scan's.
            if messages.count == oldValue.count + 1,
               let tail = messages.last, tail.id != oldValue.last?.id {
                if tail.isHiddenPlaceholder { return }
                if let current = lastMessage, tail.timestamp <= current.timestamp { return }
                lastMessage = tail
                return
            }
            lastMessage = Self.newestRealMessage(in: messages)
        }
    }
    var unreadCount: Int

    /// The newest real message, cached.
    ///
    /// This was a computed property that filtered the whole thread into a fresh array and then
    /// scanned it - O(n) with an allocation - and it is read from every chat-list row body (twice),
    /// from the list sort for every conversation, and from the chat-list snapshot on every persist.
    /// Ten visible rows over 5,000-message chats meant twenty allocations and a hundred thousand
    /// element visits per render pass. Messages change rarely next to how often they are read, so
    /// the value is computed once per write to `messages` and is free thereafter. Same result as
    /// before: the maximum-timestamp non-placeholder, first among equals.
    private(set) var lastMessage: ChatMessage?

    /// What the chat list can tell apart, and nothing more. The synthesized version compared
    /// every message in every conversation's loaded window on each `onChange`, once per
    /// incoming message; the list only ever shows the preview, the status of the newest
    /// message and the unread count, and those are what this reads.
    static func == (lhs: Conversation, rhs: Conversation) -> Bool {
        lhs.id == rhs.id
            && lhs.unreadCount == rhs.unreadCount
            && lhs.messages.count == rhs.messages.count
            && lhs.messages.last?.id == rhs.messages.last?.id
            && lhs.messages.last?.deliveryStatus == rhs.messages.last?.deliveryStatus
            && lhs.lastMessage?.id == rhs.lastMessage?.id
            && lhs.lastMessage?.content == rhs.lastMessage?.content
            && lhs.lastMessage?.deliveryStatus == rhs.lastMessage?.deliveryStatus
            && lhs.contact == rhs.contact
    }

    /// Cross-device placeholders are hidden everywhere (see ChatMessage.isSentPlaceholder), so
    /// the chat-list preview shows the newest REAL message. A conversation whose only messages
    /// are placeholders reports nil, exactly like a conversation with no messages, so the row
    /// renders its normal empty state instead of leaking the placeholder.
    private static func newestRealMessage(in messages: [ChatMessage]) -> ChatMessage? {
        var newest: ChatMessage?
        for message in messages where !message.isHiddenPlaceholder {
            if let current = newest, message.timestamp <= current.timestamp { continue }
            newest = message
        }
        return newest
    }

    init(id: UUID = UUID(), contact: Contact, messages: [ChatMessage] = [], unreadCount: Int = 0) {
        self.lastMessage = Self.newestRealMessage(in: messages)
        self.id = id
        self.contact = contact
        self.messages = messages
        self.unreadCount = unreadCount
    }
}

enum MessageRetention: String, Codable, CaseIterable {
    case forever
    case days30
    case days90
    case year1

    var days: Int? {
        switch self {
        case .forever:
            return nil
        case .days30:
            return 30
        case .days90:
            return 90
        case .year1:
            return 365
        }
    }

    var displayName: String {
        switch self {
        case .forever:
            return AppLocalization.string("Keep forever")
        case .days30:
            return AppLocalization.string("30 days")
        case .days90:
            return AppLocalization.string("90 days")
        case .year1:
            return AppLocalization.string("1 year")
        }
    }
}

// MARK: - API Response Models

struct HandshakeResponse: Codable {
    let txId: String
    let sender: String
    let receiver: String
    let blockTime: UInt64?
    let acceptingBlock: String?
    let acceptingDaaScore: UInt64?
    let messagePayload: String?

    enum CodingKeys: String, CodingKey {
        case txId = "tx_id"
        case sender
        case receiver
        case blockTime = "block_time"
        case acceptingBlock = "accepting_block"
        case acceptingDaaScore = "accepting_daa_score"
        case messagePayload = "message_payload"
    }
}

/// One wallet's Message Requests state (NO_HANDSHAKE_MESSAGING.md), stored per wallet by
/// ChatService. Addresses are lowercased.
struct ChatRequestState: Codable, Equatable {
    var accepted: Set<String> = []
    /// Chats started as Private: never sent with the inbox tag.
    var privateChats: Set<String> = []
    /// Rejected: ignored until the user writes to them.
    var blocked: Set<String> = []
    /// Addresses we have already sent our one inbox-tagged first message to - only the first
    /// message carries the tag. Optional-decoded (`decodeIfPresent` via the default) for state
    /// saved before this field.
    var inboxTagged: Set<String> = []
    /// Newest inbox message seen, for the next lookup.
    var inboxCursor: UInt64 = 0
    /// When this wallet first ran with Message Requests. A chat whose first message is older is
    /// an ordinary chat - nothing that existed before becomes a request.
    /// A state made now (a new phone, a reinstall, an import) starts when Message Requests shipped, not today:
    /// a restore would otherwise take every stranger who ever wrote for a chat from before (audit 2026-12-20 M4).
    var startedAt = Self.shipped

    /// 2026-10-01 00:00 UTC, the day Message Requests came in (5.2).
    static let shipped = Date(timeIntervalSince1970: 1_790_812_800)

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accepted = try container.decodeIfPresent(Set<String>.self, forKey: .accepted) ?? []
        privateChats = try container.decodeIfPresent(Set<String>.self, forKey: .privateChats) ?? []
        blocked = try container.decodeIfPresent(Set<String>.self, forKey: .blocked) ?? []
        inboxTagged = try container.decodeIfPresent(Set<String>.self, forKey: .inboxTagged) ?? []
        inboxCursor = try container.decodeIfPresent(UInt64.self, forKey: .inboxCursor) ?? 0
        startedAt = try container.decodeIfPresent(Date.self, forKey: .startedAt) ?? Self.shipped
    }
}

struct ContextualMessageResponse: Codable {
    let txId: String
    let sender: String
    let alias: String
    let blockTime: UInt64?
    let acceptingBlock: String?
    let acceptingDaaScore: UInt64?
    let messagePayload: String?

    enum CodingKeys: String, CodingKey {
        case txId = "tx_id"
        case sender
        case alias
        case blockTime = "block_time"
        case acceptingBlock = "accepting_block"
        case acceptingDaaScore = "accepting_daa_score"
        case messagePayload = "message_payload"
    }
}

struct PaymentResponse: Codable {
    let txId: String
    let sender: String
    let receiver: String
    let amount: UInt64?
    let message: String?
    let blockTime: UInt64?
    let acceptingBlock: String?
    let acceptingDaaScore: UInt64?
    let messagePayload: String?

    enum CodingKeys: String, CodingKey {
        case txId = "tx_id"
        case sender
        case receiver
        case amount
        case message
        case blockTime = "block_time"
        case acceptingBlock = "accepting_block"
        case acceptingDaaScore = "accepting_daa_score"
        case messagePayload = "message_payload"
    }

    /// The indexer stores a payment before resolving its sender from the transaction inputs and
    /// sends `"sender": null` until then. Such a row decodes with an empty sender, so one row
    /// can't fail its whole page; the sync resolves an empty sender itself (`processPayments`).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        txId = try c.decode(String.self, forKey: .txId)
        sender = try c.decodeIfPresent(String.self, forKey: .sender) ?? ""
        receiver = try c.decode(String.self, forKey: .receiver)
        amount = try c.decodeIfPresent(UInt64.self, forKey: .amount)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        blockTime = try c.decodeIfPresent(UInt64.self, forKey: .blockTime)
        acceptingBlock = try c.decodeIfPresent(String.self, forKey: .acceptingBlock)
        acceptingDaaScore = try c.decodeIfPresent(UInt64.self, forKey: .acceptingDaaScore)
        messagePayload = try c.decodeIfPresent(String.self, forKey: .messagePayload)
    }

    init(txId: String, sender: String, receiver: String, amount: UInt64?, message: String?, blockTime: UInt64?, acceptingBlock: String?, acceptingDaaScore: UInt64?, messagePayload: String?) {
        self.txId = txId
        self.sender = sender
        self.receiver = receiver
        self.amount = amount
        self.message = message
        self.blockTime = blockTime
        self.acceptingBlock = acceptingBlock
        self.acceptingDaaScore = acceptingDaaScore
        self.messagePayload = messagePayload
    }
}

struct SelfStashResponse: Codable {
    let txId: String
    let owner: String
    let scope: String
    let blockTime: UInt64?
    let acceptingBlock: String?
    let acceptingDaaScore: UInt64?
    let stashedData: String?

    enum CodingKeys: String, CodingKey {
        case txId = "tx_id"
        case owner
        case scope
        case blockTime = "block_time"
        case acceptingBlock = "accepting_block"
        case acceptingDaaScore = "accepting_daa_score"
        case stashedData = "stashed_data"
    }
}

struct GroupMessageResponse: Codable {
    let txId: String
    let sender: String?
    let blindedGroupId: String
    let blockTime: UInt64
    /// Opaque lossless pagination cursor - `block_time` alone can collide across items, so
    /// catch-up sync should persist and resume from this instead. Optional for source
    /// compatibility with an older indexer that doesn't send it yet. See docs/GROUP_CHAT_API.md.
    let cursor: String?
    let acceptingBlock: String?
    let acceptingDaaScore: UInt64?
    let messagePayload: String

    enum CodingKeys: String, CodingKey {
        case txId = "tx_id"
        case sender
        case blindedGroupId = "blinded_group_id"
        case blockTime = "block_time"
        case cursor
        case acceptingBlock = "accepting_block"
        case acceptingDaaScore = "accepting_daa_score"
        case messagePayload = "message_payload"
    }
}

struct GroupControlResponse: Codable {
    let txId: String
    let sender: String
    /// Present for recipient-addressed controls (`GET /group-control/by-recipient`); nil for
    /// legacy unaddressed ones. See docs/GROUP_CHAT_API.md.
    let recipient: String?
    let blockTime: UInt64
    /// Opaque lossless pagination cursor - see [GroupMessageResponse.cursor].
    let cursor: String?
    let acceptingBlock: String?
    let acceptingDaaScore: UInt64?
    let messagePayload: String

    enum CodingKeys: String, CodingKey {
        case txId = "tx_id"
        case sender
        case recipient
        case blockTime = "block_time"
        case cursor
        case acceptingBlock = "accepting_block"
        case acceptingDaaScore = "accepting_daa_score"
        case messagePayload = "message_payload"
    }
}

/// Decrypted saved handshake data from self-stash
/// Format from Kasia web: { type, alias, timestamp, version, theirAlias, partnerAddress, recipientAddress, isResponse }
struct SavedHandshakeData: Codable {
    let type: String?
    let alias: String?             // Our alias for this conversation
    let timestamp: UInt64?
    let version: Int?
    let theirAlias: String?        // Partner's alias
    let partnerAddress: String?    // Contact address
    let recipientAddress: String?  // Also contact address
    let isResponse: Bool?

    /// Get the contact's address (could be in different fields)
    var contactAddress: String {
        partnerAddress ?? recipientAddress ?? ""
    }

    /// Our alias for sending messages
    var ourAlias: String {
        alias ?? ""
    }
}

// MARK: - Protocol Message Types

struct HandshakePayload: Codable {
    let type: String?
    let alias: String?
    let timestamp: UInt64
    let conversationId: String?
    let version: Int?
    let recipientAddress: String?
    let sendToRecipient: Bool?
    let isResponse: Bool?

    enum CodingKeys: String, CodingKey {
        case type
        case alias
        case timestamp
        case conversationId
        case version
        case recipientAddress
        case sendToRecipient
        case isResponse
    }

    init(type: String? = nil, alias: String? = nil, timestamp: UInt64, conversationId: String? = nil, version: Int? = nil, recipientAddress: String? = nil, sendToRecipient: Bool? = nil, isResponse: Bool? = nil) {
        self.type = type
        self.alias = alias
        self.timestamp = timestamp
        self.conversationId = conversationId
        self.version = version
        self.recipientAddress = recipientAddress
        self.sendToRecipient = sendToRecipient
        self.isResponse = isResponse
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let dynamic = try decoder.container(keyedBy: DynamicCodingKey.self)
        self.type = try container.decodeIfPresent(String.self, forKey: .type)
        self.alias = try container.decodeIfPresent(String.self, forKey: .alias)
        self.timestamp = try container.decodeIfPresent(UInt64.self, forKey: .timestamp) ?? 0
        self.version = try container.decodeIfPresent(Int.self, forKey: .version)
        self.recipientAddress = try container.decodeIfPresent(String.self, forKey: .recipientAddress)
            ?? dynamic.decodeIfPresent(String.self, forKey: DynamicCodingKey(stringValue: "recipient_address"))
        self.sendToRecipient = try container.decodeIfPresent(Bool.self, forKey: .sendToRecipient)
            ?? dynamic.decodeIfPresent(Bool.self, forKey: DynamicCodingKey(stringValue: "send_to_recipient"))
        self.isResponse = try container.decodeIfPresent(Bool.self, forKey: .isResponse)
            ?? dynamic.decodeIfPresent(Bool.self, forKey: DynamicCodingKey(stringValue: "is_response"))
        // Dual-key decode: try camelCase then snake_case for cross-platform interop
        if let cid = try container.decodeIfPresent(String.self, forKey: .conversationId) {
            self.conversationId = cid
        } else {
            self.conversationId = try dynamic.decodeIfPresent(String.self, forKey: DynamicCodingKey(stringValue: "conversation_id"))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(type, forKey: .type)
        try container.encodeIfPresent(alias, forKey: .alias)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encodeIfPresent(conversationId, forKey: .conversationId)
        try container.encodeIfPresent(version, forKey: .version)
        try container.encodeIfPresent(recipientAddress, forKey: .recipientAddress)
        try container.encodeIfPresent(sendToRecipient, forKey: .sendToRecipient)
        try container.encodeIfPresent(isResponse, forKey: .isResponse)

        // Compatibility for older clients that still expect snake_case keys.
        var dynamic = encoder.container(keyedBy: DynamicCodingKey.self)
        if let conversationId {
            try dynamic.encode(conversationId, forKey: DynamicCodingKey(stringValue: "conversation_id"))
        }
        if let recipientAddress {
            try dynamic.encode(recipientAddress, forKey: DynamicCodingKey(stringValue: "recipient_address"))
        }
        if let sendToRecipient {
            try dynamic.encode(sendToRecipient, forKey: DynamicCodingKey(stringValue: "send_to_recipient"))
        }
        if let isResponse {
            try dynamic.encode(isResponse, forKey: DynamicCodingKey(stringValue: "is_response"))
        }
    }
}

// MARK: - Deterministic Alias Routing

enum AliasMode: String, Codable {
    case legacyOnly
    case hybrid
    case deterministicOnly
}

struct ConversationRoutingState: Codable {
    let contactAddress: String
    let deterministicMyAlias: String      // incoming/watch alias
    let deterministicTheirAlias: String   // outgoing/send alias
    var legacyIncomingAliases: Set<String>
    var legacyOutgoingAliases: Set<String>
    var mode: AliasMode
    var peerSupportsDeterministic: Bool
    var lastLegacyIncomingAtMs: UInt64?
    var lastDeterministicIncomingAtMs: UInt64?

    /// One of this chat's own deterministic aliases, which is never a legacy one.
    func isDeterministic(_ alias: String) -> Bool {
        alias == deterministicMyAlias || alias == deterministicTheirAlias
    }

    /// Whether any alias from an older, random-alias chat is known (older builds also listed the deterministic ones).
    var hasRealLegacyAliases: Bool {
        legacyIncomingAliases.contains { !isDeterministic($0) } || legacyOutgoingAliases.contains { !isDeterministic($0) }
    }
}

struct MessagePayload: Codable {
    let content: String
}

struct PaymentPayload: Codable {
    let type: String
    let message: String
    let amount: UInt64
    let timestamp: UInt64
    let version: Int
}

/// A message that replies to an earlier one - embedded as JSON directly in the same plaintext
/// content used for plain text (no separate wire type), matching the Android client's
/// `MessageReplyContent` field-for-field so a reply started on one platform renders correctly on
/// the other. `replyToSender` is the original poster's address and `replyToPreview` is captured
/// at reply-creation time (a short snippet, or "🎤 Audio message" for a voice note) so the quote
/// still renders even if the original message has since been pruned or its sender hidden.
struct MessageReplyContent: Codable, Equatable {
    var type: String = "reply"
    let replyToId: String
    let replyToSender: String
    let replyToPreview: String
    let text: String

    /// An app that doesn't know gifts quotes a gift's link whole, and its code opens the gift.
    var shownPreview: String { KaspaGiftLink.preview(of: replyToPreview) ?? replyToPreview }
}

enum MessageReplyCodec {
    static let previewMaxLength = 80

    static func encode(replyToId: String, replyToSender: String, replyToPreview: String, text: String) -> String {
        let content = MessageReplyContent(
            replyToId: replyToId,
            replyToSender: replyToSender,
            replyToPreview: String(replyToPreview.prefix(previewMaxLength)),
            text: text
        )
        guard let data = try? JSONEncoder().encode(content),
              let json = String(data: data, encoding: .utf8) else {
            return text
        }
        return json
    }

    /// Parses `text` as a reply if it looks like one, else returns nil - a plain text message
    /// never accidentally renders as a reply just because it happens to start with `{`, since this
    /// also requires the explicit "reply" type marker.
    ///
    /// This runs on every message row's body evaluation, for every visible/newly-appearing row,
    /// uncached - so it's a hot path when scrolling. A reply envelope is always small (a short
    /// reply-to preview plus the reply text itself), but a photo/file message's envelope is ALSO
    /// valid JSON starting with `{` (see `MediaFile`) - without this size guard, every image
    /// message's multi-KB-to-multi-MB base64 payload got a real `trimmingCharacters` copy,
    /// UTF8 re-encode, and full `JSONDecoder` decode attempt here, just to fail the `type ==
    /// "reply"` check afterward. Scrolling fast through a photo-heavy chat's history - revealing
    /// many such messages at once - made that add up to a real multi-second freeze.
    // Small content-keyed cache: messageRow calls this (directly and via unwrappedText) several
    // times per row per frame, and the swipe-to-reveal-timestamps gesture re-runs the whole
    // body at 60-120 Hz. NSCache is thread-safe and self-evicting under memory pressure.
    private static let parseCache: NSCache<NSString, ReplyBox> = {
        let cache = NSCache<NSString, ReplyBox>(); cache.countLimit = 1024; return cache
    }()
    private final class ReplyBox { let value: MessageReplyContent?; init(_ v: MessageReplyContent?) { value = v } }

    static func parse(_ text: String?) -> MessageReplyContent? {
        guard let text, text.utf8.count < 100_000 else { return nil }
        // A reply's JSON always holds its "reply" type value: anything without those bytes is
        // answered with no cache lookup and no decode (audit 2026-11-27 C1).
        guard PayloadSniff.containsASCII(text, PayloadSniff.replyType) else { return nil }
        let key = text as NSString
        if let hit = parseCache.object(forKey: key) { return hit.value }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed: MessageReplyContent? = {
            guard trimmed.first == "{", let data = trimmed.data(using: .utf8) else { return nil }
            guard let p = try? JSONDecoder().decode(MessageReplyContent.self, from: data),
                  p.type == "reply" else { return nil }
            return p
        }()
        parseCache.setObject(ReplyBox(parsed), forKey: key)
        return parsed
    }

    /// The actual message text for `content` - unwraps one level of reply envelope if present, so
    /// replying to a message that is itself a reply quotes the original reply's own text instead
    /// of embedding its raw JSON envelope as the preview.
    static func unwrappedText(_ content: String) -> String {
        parse(content)?.text ?? content
    }

    /// Human-readable one-line preview for `content` - unwraps a reply envelope first, then
    /// recognizes the inline voice/image JSON envelopes `MediaFile`/`ChatService.sendAudio`/
    /// `sendImage` use and substitutes a placeholder label for those (matching how a photo/voice
    /// message itself renders), instead of showing their raw JSON. Used everywhere a reply's own
    /// preview needs computing: embedding a new reply's quote, the "replying to" composer banner,
    /// and notification bodies.
    static func previewText(for content: String) -> String {
        let unwrapped = unwrappedText(content)
        if let reaction = MessageReactionCodec.parse(unwrapped) {
            // Never surface raw reaction JSON in a preview/notification body - humanized the
            // same way the NSE's `reactionPreviewText` does for push bodies.
            return "Reacted \(reaction.emoji)"
        }
        if let gift = KaspaGiftLink.preview(of: unwrapped) { return gift }
        if VoiceMessageSniff.isVoiceMessage(unwrapped) {
            return "🎤 Audio message"
        }
        if InlineFileSniff.isImage(unwrapped) {
            return InlineMediaSniff.mimeType(of: unwrapped)?.lowercased() == "image/gif" ? "GIF" : "📷 Photo"
        }
        if let chessEnvelope = ChessCodec.parseAny(unwrapped) {
            if case .invite(let invite) = chessEnvelope, let minutes = invite.tcMinutes {
                return "♟️ Chess - \(minutes) | \(invite.tcIncSeconds ?? 0)"
            }
            return "♟️ Chess"
        }
        // Any other {type:"file"} media envelope (video, documents, or one whose mime the
        // head-sniff can't pin down) - never leak raw JSON into a preview.
        if let mime = InlineMediaSniff.mimeType(of: unwrapped) {
            return mime.lowercased().hasPrefix("video/") ? "🎬 Video" : "📎 File"
        }
        if InlineMediaSniff.isFileEnvelope(unwrapped) {
            return "📎 File"
        }
        // A Nextcloud share is a link to the sender's own server, so the raw URL in a chat-list
        // row or a notification body leaks their server address to anyone glancing at the phone -
        // and keeps leaking it after the share is revoked, when the link does not even work. The
        // bubble already renders these as media rather than as a URL; the preview now agrees.
        if let label = NextcloudShareSniff.previewLabel(for: unwrapped) {
            return label
        }
        return unwrapped
    }
}

/// Recognises a Nextcloud public-share URL in message text, so previews can describe it instead
/// of printing the sender's server address. Deliberately shape-based (any host, `/s/<token>`) -
/// there is no list of known servers to check against, and self-hosting is the whole point.
enum NextcloudShareSniff {
    private static let pattern = try? NSRegularExpression(
        pattern: "https://[^\\s]+/(?:index\\.php/)?s/[A-Za-z0-9_-]{10,}/?",
        options: []
    )

    /// The share URL in `text`, if it holds exactly one and nothing else that matters.
    static func shareURL(in text: String) -> String? {
        guard let pattern else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = pattern.firstMatch(in: text, options: [], range: range),
              let matchRange = Range(match.range, in: text) else { return nil }
        return String(text[matchRange])
    }

    /// Preview label for text carrying a share link, or nil when there is none. Text with a
    /// caption keeps the caption and just drops the URL, so the sender's own words survive.
    static func previewLabel(for text: String) -> String? {
        guard let url = shareURL(in: text) else { return nil }
        let caption = text.replacingOccurrences(of: url, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !caption.isEmpty { return caption }
        return "📎 Shared a file"
    }
}

// MARK: - Reactions

/// A reaction (tapback) to an earlier message - embedded as JSON directly in the same plaintext
/// content used for plain text (no separate wire type), matching the same approach
/// `MessageReplyContent` already uses. `targetTxId` is the reacted-to message's Kaspa transaction
/// id - the only identifier both parties/platforms agree on, since a local row id isn't shared.
/// `action` is "add" or "remove": picking a new emoji on a message you've already reacted to
/// replaces your previous one, and tapping your currently-active reaction again removes it.
/// Field-for-field identical to Android's `MessageReactionContent` so a reaction sent from one
/// platform renders correctly on the other.
struct MessageReactionContent: Codable, Equatable {
    var type: String = "reaction"
    let targetTxId: String
    let emoji: String
    let action: String
}

enum MessageReactionCodec {
    static func encode(targetTxId: String, emoji: String, action: String) -> String {
        let content = MessageReactionContent(targetTxId: targetTxId, emoji: emoji, action: action)
        guard let data = try? JSONEncoder().encode(content),
              let json = String(data: data, encoding: .utf8) else {
            return ""
        }
        return json
    }

    /// Same {-prefix + 100_000-byte guard as `MessageReplyCodec.parse`, for the same hot-path
    /// scrolling reason.
    static func parse(_ text: String?) -> MessageReactionContent? {
        guard let text, text.utf8.count < 100_000 else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let data = trimmed.data(using: .utf8) else { return nil }
        guard let parsed = try? JSONDecoder().decode(MessageReactionContent.self, from: data),
              parsed.type == "reaction" else { return nil }
        // Anything but one emoji is never shown (pill or banner). It still parses, so it never
        // becomes a JSON bubble: it reads as a removal (empty emoji), since an add replaces the
        // reactor's earlier reaction anyway.
        guard isReactionEmoji(parsed.emoji) else {
            return MessageReactionContent(targetTxId: parsed.targetTxId, emoji: "", action: "remove")
        }
        return parsed
    }

    /// One grapheme cluster that is an emoji: an emoji-presentation scalar, or one made an emoji
    /// by more scalars (U+FE0F, a skin tone, a ZWJ sequence, a keycap, a flag's tags). Mirrored in
    /// the notification extension (`NotificationService.isReactionEmoji`).
    static func isReactionEmoji(_ text: String) -> Bool {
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
}

// MARK: - Message edits

/// An edit to one of the sender's OWN earlier text messages. Nothing on chain changes: the
/// edit is a new transaction that names the original by txId and carries the new text, and
/// every client shows the newest edit's text in place of the original with an "edited" mark.
/// Same envelope-in-content pattern as reactions - embedded in the normal encrypted contextual
/// content (1:1) or the group-encrypted message (groups) - and never rendered as a bubble of its own. Rules, the same on every platform:
/// only the original sender's edits count; the newest by block time wins; text only (a
/// payment, voice message, photo, chess move or call line is never editable). Wire format in
/// MESSAGING.md ("Message Edits") - Android/desktop must match.
struct MessageEditContent: Codable, Equatable {
    var type: String = "edit"
    let targetTxId: String
    let text: String
}

enum MessageEditCodec {
    static let maxLength = 4_000

    /// Asked before the composer is emptied; too long, it says so and the words stay. They went out cut before (audit 2027-01-01).
    @MainActor
    static func fits(_ text: String) -> Bool {
        guard text.count > maxLength else { return true }
        KaPostPanel.shared.ask("Edit Too Long",
                               note: String(format: AppLocalization.string("An edited message can have up to %@ characters. This one has %@."),
                                            locale: AppLocalization.locale, maxLength.formatted(), text.count.formatted()),
                               choices: [.init(title: "OK", icon: "checkmark")])
        return false
    }

    static func encode(targetTxId: String, text: String) -> String {
        let content = MessageEditContent(targetTxId: targetTxId, text: String(text.prefix(maxLength)))
        guard let data = try? JSONEncoder().encode(content),
              let json = String(data: data, encoding: .utf8) else { return "" }
        return json
    }

    /// Same {-prefix + size guard as `MessageReplyCodec.parse`, for the same hot-path reason.
    static func parse(_ text: String?) -> MessageEditContent? {
        guard let text, text.utf8.count < 100_000 else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let data = trimmed.data(using: .utf8) else { return nil }
        guard let parsed = try? JSONDecoder().decode(MessageEditContent.self, from: data),
              parsed.type == "edit", !parsed.targetTxId.isEmpty else { return nil }
        return parsed
    }

    /// The message's content as it reads after the edit: a reply keeps its quote and gets the
    /// new text; plain text is simply replaced.
    static func apply(_ edit: String, to original: String) -> String {
        if let quote = MessageReplyCodec.parse(original) {
            return MessageReplyCodec.encode(replyToId: quote.replyToId, replyToSender: quote.replyToSender, replyToPreview: quote.replyToPreview, text: edit)
        }
        return edit
    }

    /// Whether an edit may be offered on `content`: plain text, or a reply with text - never an
    /// envelope of any kind (payment notice, voice, photo, chess, call, reaction, pool...).
    static func isEditable(_ content: String) -> Bool {
        let unwrapped = MessageReplyCodec.unwrappedText(content).trimmingCharacters(in: .whitespacesAndNewlines)
        return !unwrapped.isEmpty && unwrapped.first != "{"
    }
}

/// A public chat message's sender deleting it for everyone (owner, 2026-11-25): sent in the room
/// as `{"type":"delete","targetTxId":"<txid>"}`, like an edit. Honoured only from the address that
/// sent the message it names. The KaChat indexer removes the message (ROOM_MESSAGE_DELETES.md in
/// the indexer repo); every K drops it from its cache, and remembers the delete so a page that
/// still carries the message can't bring it back.
struct MessageDeleteContent: Codable, Equatable {
    var type: String = "delete"
    let targetTxId: String
}

enum MessageDeleteCodec {
    static func encode(targetTxId: String) -> String {
        guard let data = try? JSONEncoder().encode(MessageDeleteContent(targetTxId: targetTxId)),
              let json = String(data: data, encoding: .utf8) else { return "" }
        return json
    }

    /// Same {-prefix + size guard as `MessageEditCodec.parse`.
    static func parse(_ text: String?) -> MessageDeleteContent? {
        guard let text, text.utf8.count < 2_000 else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", trimmed.contains("\"delete\""), let data = trimmed.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(MessageDeleteContent.self, from: data),
              parsed.type == "delete", !parsed.targetTxId.isEmpty else { return nil }
        return parsed
    }
}

/// The newest edit on one message, as the stores hand it to the views. `deliveryStatus` is
/// the local user's own edit's send state (`.sent` for everyone else's / delivered).
struct MessageEditSnapshot: Equatable {
    let targetTxId: String
    let text: String
    var editTxId: String? = nil
    let blockTime: Int64
    var deliveryStatus: ChatMessage.DeliveryStatus = .sent
}

/// The user's own edits on their way out, in private chats and groups. One that never left goes back to what the message read
/// before it, and its text waits here for Retry, as in public chats (audit 2026-12-31 M1).
struct OutgoingEdits {
    /// The text of each message's failed edit.
    private(set) var failed: [String: String] = [:]
    /// The try that counts for a message: a later edit of the same one takes over.
    private var current: [String: Int64] = [:]
    /// What the message read before the tries still going out (nil inside: never edited).
    private var settled: [String: MessageEditSnapshot?] = [:]

    mutating func begin(_ targetTxId: String, at time: Int64, shown: MessageEditSnapshot?) {
        failed[targetTxId] = nil
        current[targetTxId] = time
        if settled.index(forKey: targetTxId) == nil { settled.updateValue(shown, forKey: targetTxId) }
    }

    /// It went (or may have): what a later try goes back to.
    mutating func went(_ edit: MessageEditSnapshot, at time: Int64) {
        if current[edit.targetTxId] == time {
            current[edit.targetTxId] = nil
            settled[edit.targetTxId] = nil
        } else {
            settled.updateValue(edit, forKey: edit.targetTxId)
        }
    }

    /// An edit read from the store, as it's to be shown. One saved as on its way, with no try of it here, was cut off by K
    /// closing or the account changing: "Not confirmed", never sent. nil: what's shown already knows better.
    func asRead(_ edit: MessageEditSnapshot, shown: MessageEditSnapshot?) -> MessageEditSnapshot? {
        guard edit.deliveryStatus == .pending, current[edit.targetTxId] == nil else { return edit }
        if failed[edit.targetTxId] != nil || shown?.blockTime == edit.blockTime { return nil }
        var cutOff = edit
        cutOff.deliveryStatus = .warning
        return cutOff
    }

    /// It never left. True, with what the message goes back to, when no later edit of it is on its way.
    mutating func neverLeft(_ targetTxId: String, text: String, at time: Int64) -> (goesBack: Bool, to: MessageEditSnapshot?) {
        guard current[targetTxId] == time else { return (false, nil) }
        let before = settled[targetTxId] ?? nil
        current[targetTxId] = nil
        settled[targetTxId] = nil
        failed[targetTxId] = text
        return (true, before)
    }
}

extension ChatMessage {
    /// The same message with `content` replaced - how an edit is shown without touching the row. `status`: its edit's own, when
    /// that's what to show.
    func replacingContent(_ newContent: String, status: DeliveryStatus? = nil) -> ChatMessage {
        ChatMessage(id: id, txId: txId, senderAddress: senderAddress, receiverAddress: receiverAddress, content: newContent,
                    timestamp: timestamp, blockTime: blockTime, acceptingBlock: acceptingBlock, isOutgoing: isOutgoing,
                    messageType: messageType, deliveryStatus: status ?? deliveryStatus)
    }
}

extension GroupMessage {
    /// See `ChatMessage.replacingContent`.
    func replacingContent(_ newContent: String, status: ChatMessage.DeliveryStatus? = nil) -> GroupMessage {
        GroupMessage(id: id, groupId: groupId, txId: txId, senderAddress: senderAddress, senderIdHex: senderIdHex, content: newContent,
                     timestamp: timestamp, blockTime: blockTime, isOutgoing: isOutgoing, deliveryStatus: status ?? deliveryStatus)
    }
}

// MARK: - Fresh-address payment pools

/// A batch of the SENDER's own fresh receive addresses, shared so the recipient can pay them
/// there instead of at their chatting address - chain observers then can't link payments to the
/// chat identity. Embedded as JSON in the normal encrypted contextual content, exactly like
/// `MessageReactionContent` (no wire-protocol change), and never rendered as a bubble - see the
/// interception in `ChatService.addMessageToConversation`. `replace == true` means "discard my
/// previous pool, this list is authoritative"; false/absent means append (deduped). Wire format
/// documented in MESSAGING.md ("Fresh-Address Payment Pools") - Android/desktop must match
/// field-for-field.
struct AddressPoolContent: Codable, Equatable {
    var type: String = "addr_pool"
    let addresses: [String]
    let replace: Bool?
}

/// "Please send me a fresh pool" - sent when the stored pool for a contact runs low.
struct AddressPoolRequestContent: Codable, Equatable {
    var type: String = "addr_pool_request"
}

/// Sent by the PAYER alongside a pool-address payment: payment detection only watches the
/// chatting address, so a payment to a pool address would otherwise never surface in the
/// recipient's chat. The recipient renders a normal payment bubble from this notice (deduped by
/// `txId`). `amountSompi` is an integer amount in sompi; `address` is the pool address the
/// payment was sent to; `memo` (optional, absent when empty) is the payer's note - the notice
/// is the only part of a pool payment the recipient's chat reads, and it already travels
/// encrypted to the contact (MESSAGING.md, Fresh-Address Payment Pools).
struct PaymentNoticeContent: Codable, Equatable {
    var type: String = "payment_notice"
    let txId: String
    let amountSompi: UInt64
    let address: String
    var memo: String? = nil
    /// The try a raised fee took the place of (`SlowSends`): its notice's bubble goes, on both sides (audit 2026-12-20 M1).
    /// Optional, so older clients ignore it.
    var replaces: String? = nil

    /// The longest note a notice carries or shows.
    static let maxMemoLength = 500
}

/// A token payment in a 1:1 chat (Send Dollars, 2026-11-20; MESSAGING.md "Token Payments in a
/// Chat"). A token transfer is a covenant transaction with no chat payload, so right after it the
/// payer's chatting address sends this in the chat, and both sides show it as a payment bubble.
/// The payee checks it on chain first: output `index` of `txId` must be the coin of exactly
/// `amount` owned by `address`, carrying the token's covenant id.
struct TokenPaymentNoticeContent: Codable, Equatable {
    var type: String = "token_payment_notice"
    /// Which token: `WalletToken.id` ("kusdt").
    let token: String
    let txId: String
    /// The output holding the payee's new coin (0 for a kUSDT send).
    let index: UInt32
    /// In the token's base units (kUSDT has 6 decimals).
    let amount: UInt64
    /// The address paid: the payee's chatting address.
    let address: String
}

/// Any one of the three payment-pool envelope shapes, parsed generically - mirrors
/// `ChessEnvelope`'s type-dispatch approach.
enum PaymentPoolEnvelope {
    case pool(AddressPoolContent)
    case request(AddressPoolRequestContent)
    case notice(PaymentNoticeContent)
    case tokenNotice(TokenPaymentNoticeContent)
}

/// Same conventions as `MessageReactionCodec`: plain JSON embedded directly as encrypted message
/// content, with the `{`-prefix + byte-size guard before attempting a full decode since `parse`
/// runs on every intercepted message's content.
enum PaymentPoolCodec {
    static func encode(_ content: PaymentNoticeContent) -> String { encodeAny(content) }
    static func encode(_ content: TokenPaymentNoticeContent) -> String { encodeAny(content) }

    private static func encodeAny<T: Encodable>(_ content: T) -> String {
        guard let data = try? JSONEncoder().encode(content),
              let json = String(data: data, encoding: .utf8) else {
            return ""
        }
        return json
    }

    static func parse(_ text: String?) -> PaymentPoolEnvelope? {
        guard let text, text.utf8.count < 100_000 else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let data = trimmed.data(using: .utf8) else { return nil }
        guard let typeOnly = try? JSONDecoder().decode(PoolTypeOnly.self, from: data) else { return nil }
        switch typeOnly.type {
        case "addr_pool":
            guard let content = try? JSONDecoder().decode(AddressPoolContent.self, from: data) else { return nil }
            return .pool(content)
        case "addr_pool_request":
            guard let content = try? JSONDecoder().decode(AddressPoolRequestContent.self, from: data) else { return nil }
            return .request(content)
        case "payment_notice":
            guard let content = try? JSONDecoder().decode(PaymentNoticeContent.self, from: data) else { return nil }
            return .notice(content)
        case "token_payment_notice":
            guard let content = try? JSONDecoder().decode(TokenPaymentNoticeContent.self, from: data) else { return nil }
            return .tokenNotice(content)
        default:
            return nil
        }
    }

    private struct PoolTypeOnly: Decodable {
        let type: String
    }
}

// MARK: - Chess

/// Which color the inviter chose to play - picked once (a coin flip) when the invite is sent and
/// embedded in the envelope, so both sides agree on colors without a picker UI.
enum ChessInviteColor: String, Codable {
    case white
    case black
}

struct ChessInviteContent: Codable, Equatable {
    var type: String = "chess_invite"
    let gameId: String
    let inviterColor: ChessInviteColor
    /// Optional time control: initial minutes per side + per-move increment seconds (e.g. 3/2).
    /// Both absent = casual untimed game, which is exactly the legacy wire shape - old clients
    /// on both platforms ignore unknown JSON fields, and synthesized Codable omits nil optionals
    /// entirely (encodeIfPresent), so cross-version invites stay compatible in both directions.
    var tcMinutes: Int? = nil
    var tcIncSeconds: Int? = nil
}

struct ChessResponseContent: Codable, Equatable {
    var type: String = "chess_response"
    let gameId: String
    let accepted: Bool
}

struct ChessMoveContent: Codable, Equatable {
    var type: String = "chess_move"
    let gameId: String
    let from: String
    let to: String
    let promotion: String?
    /// Timed games only: the mover's remaining clock in milliseconds AFTER this move, with the
    /// increment already added. Each side's authoritative remaining time is simply the clockMs
    /// of their own most recent move - no separate clock-sync messages needed. Absent on
    /// untimed games and on moves from legacy clients.
    var clockMs: Int64? = nil
}

struct ChessResignContent: Codable, Equatable {
    var type: String = "chess_resign"
    let gameId: String
    /// "timeout" when the sender's clock ran out (they flagged) rather than a manual resign.
    /// Legacy clients ignore this field and render it as a plain resignation.
    var reason: String? = nil
}

/// Any one of the four chess envelope shapes, parsed generically - `ChessGameService` uses this
/// to scan a conversation's messages for everything belonging to a given game without knowing
/// each shape's exact fields up front.
enum ChessEnvelope {
    case invite(ChessInviteContent)
    case response(ChessResponseContent)
    case move(ChessMoveContent)
    case resign(ChessResignContent)

    var gameId: String {
        switch self {
        case .invite(let content): return content.gameId
        case .response(let content): return content.gameId
        case .move(let content): return content.gameId
        case .resign(let content): return content.gameId
        }
    }
}

/// Same conventions as `MessageReplyCodec`: a plain JSON envelope embedded directly as message
/// content (no wire-protocol change), with a `{`-prefix + byte-size guard before attempting a
/// full decode, since this runs on every visible message row alongside reply/image parsing.
enum ChessCodec {
    static func encode(_ content: ChessInviteContent) -> String { encodeAny(content) }
    static func encode(_ content: ChessResponseContent) -> String { encodeAny(content) }
    static func encode(_ content: ChessMoveContent) -> String { encodeAny(content) }
    static func encode(_ content: ChessResignContent) -> String { encodeAny(content) }

    private static func encodeAny<T: Encodable>(_ content: T) -> String {
        guard let data = try? JSONEncoder().encode(content),
              let json = String(data: data, encoding: .utf8) else {
            return ""
        }
        return json
    }

    private static let parseAnyCache: NSCache<NSString, ChessBox> = {
        let cache = NSCache<NSString, ChessBox>(); cache.countLimit = 1024; return cache
    }()
    private final class ChessBox { let value: ChessEnvelope?; init(_ v: ChessEnvelope?) { value = v } }

    /// Parses `text` as any of the four chess envelope shapes, or nil if it isn't one.
    static func parseAny(_ text: String?) -> ChessEnvelope? {
        guard let text, text.utf8.count < 100_000 else { return nil }
        // Every chess envelope's type value starts `"chess_` (escaped inside a reply, still the
        // same bytes): a byte search answers the rest - photos, voice parts, replies - with no
        // decode. Past ~1,000 messages the cache below thrashed and the open chat's rebuild
        // decoded every JSON-looking message again (audit 2026-11-27 C1).
        guard PayloadSniff.containsASCII(text, PayloadSniff.chessType) else { return nil }
        let key = text as NSString
        if let hit = parseAnyCache.object(forKey: key) { return hit.value }
        let result = parseAnyUncached(text)
        parseAnyCache.setObject(ChessBox(result), forKey: key)
        return result
    }

    private static func parseAnyUncached(_ text: String) -> ChessEnvelope? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let data = trimmed.data(using: .utf8) else { return nil }
        guard let typeOnly = try? JSONDecoder().decode(ChessTypeOnly.self, from: data) else { return nil }
        switch typeOnly.type {
        case "chess_invite":
            guard let content = try? JSONDecoder().decode(ChessInviteContent.self, from: data) else { return nil }
            return .invite(content)
        case "chess_response":
            guard let content = try? JSONDecoder().decode(ChessResponseContent.self, from: data) else { return nil }
            return .response(content)
        case "chess_move":
            guard let content = try? JSONDecoder().decode(ChessMoveContent.self, from: data) else { return nil }
            return .move(content)
        case "chess_resign":
            guard let content = try? JSONDecoder().decode(ChessResignContent.self, from: data) else { return nil }
            return .resign(content)
        default:
            return nil
        }
    }

    private struct ChessTypeOnly: Decodable {
        let type: String
    }
}

/// Byte searches that rule a payload out before any JSON decode.
enum PayloadSniff {
    /// `"chess_`: the start of every chess envelope's type value.
    static let chessType: [UInt8] = Array("\"chess_".utf8)
    /// `"reply"`: a reply envelope's type value.
    static let replyType: [UInt8] = Array("\"reply\"".utf8)

    /// True when `needle` appears in `text`'s UTF-8 bytes. A plain memory search over native
    /// strings; a bridged one falls back to Foundation's.
    static func containsASCII(_ text: String, _ needle: [UInt8]) -> Bool {
        if let found = text.utf8.withContiguousStorageIfAvailable({ bytes -> Bool in
            guard bytes.count >= needle.count, let base = bytes.baseAddress else { return false }
            return needle.withUnsafeBufferPointer { memmem(base, bytes.count, $0.baseAddress, $0.count) != nil }
        }) {
            return found
        }
        return text.range(of: String(decoding: needle, as: UTF8.self)) != nil
    }
}

// MARK: - Call signaling (ignored)

/// KaChat has no calls. Other clients (and older KaChat builds) may still send the call
/// envelopes `{"type":"call_invite" | "call_request" | "call_response" | "call_end", ...}` as
/// 1:1 messages; this only recognizes them so they are dropped on arrival and hidden if an
/// older build stored them, never shown as raw JSON.
enum CallSignal {
    private static let cache: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>(); cache.countLimit = 512; return cache
    }()

    /// Cheap for ordinary messages: anything long or not starting with `{` is out at once. The
    /// answer for JSON is cached, since this runs from list filters on every render.
    static func isCallSignal(_ text: String) -> Bool {
        guard text.utf8.count < 4_096,
              text.first(where: { !$0.isWhitespace }) == "{",
              text.contains("\"call_") else { return false }
        let key = text as NSString
        if let cached = cache.object(forKey: key) { return cached.boolValue }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let type = trimmed.data(using: .utf8).flatMap { try? JSONDecoder().decode(TypeOnly.self, from: $0) }?.type
        let result = type?.hasPrefix("call_") == true
        cache.setObject(NSNumber(value: result), forKey: key)
        return result
    }

    private struct TypeOnly: Decodable {
        let type: String
    }
}

/// Lightweight sniff for the same inline file-attachment JSON shape `MediaFile` parses in 1:1
/// chats (`ChatService.sendImage`) - mirrors `VoiceMessageSniff`, just checking for an image
/// `mimeType` instead of audio.
enum InlineFileSniff {
    static func isImage(_ text: String) -> Bool {
        InlineMediaSniff.mimeType(of: text)?.lowercased().hasPrefix("image/") == true
    }
}

/// Extracts an inline-media payload's `mimeType` by scanning only the payload HEAD. The previous
/// sniffs trimmed + `JSONSerialization`-parsed the ENTIRE payload - for inline photos/audio that's
/// multi-MB of base64, and the sniffs run inside list-row view bodies (chat-list previews, reply
/// quotes), costing 10-100ms per call. App-generated inline-media JSON always carries `mimeType`
/// near the front; 2KB comfortably covers it.
///
/// Hardened against two real wire variants that used to defeat the sniff and leak raw JSON into
/// previews: (1) senders that built the envelope from a `[String: Any]` dictionary serialize the
/// keys in UNDEFINED order, so `content` can land before `mimeType`, pushing the mime megabytes
/// past this head window - but the `data:` URL itself names the mime right up front; and
/// (2) `JSONSerialization` escapes "/" as "\/", so the extracted value must be unescaped before
/// any `hasPrefix("image/")`-style check can match.
enum InlineMediaSniff {
    static func mimeType(of text: String) -> String? {
        let head = String(text.prefix(2048)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard head.first == "{" else { return nil }
        if let keyRange = head.range(of: "\"mimeType\"") {
            let afterKey = head[keyRange.upperBound...]
            if let colon = afterKey.firstIndex(of: ":") {
                let afterColon = afterKey[afterKey.index(after: colon)...].drop { $0 == " " }
                if afterColon.first == "\"" {
                    let valueStart = afterColon.index(after: afterColon.startIndex)
                    if let endQuote = afterColon[valueStart...].firstIndex(of: "\"") {
                        return unescaped(String(afterColon[valueStart..<endQuote]))
                    }
                }
            }
        }
        // Fallback: `content` serialized before `mimeType` - read the mime out of the data: URL.
        if let keyRange = head.range(of: "\"content\"") {
            let afterKey = head[keyRange.upperBound...]
            if let colon = afterKey.firstIndex(of: ":") {
                var value = afterKey[afterKey.index(after: colon)...].drop { $0 == " " }
                if value.hasPrefix("\"data:") {
                    value = value.dropFirst("\"data:".count)
                    if let end = value.firstIndex(where: { $0 == ";" || $0 == "\"" || $0 == "," }) {
                        return unescaped(String(value[..<end]))
                    }
                }
            }
        }
        return nil
    }

    /// Whether the head looks like the cross-platform `{"type":"file",...}` media envelope at
    /// all - the last-resort preview catch so raw JSON never shows even when the mime can't be
    /// determined.
    static func isFileEnvelope(_ text: String) -> Bool {
        let head = String(text.prefix(2048)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard head.first == "{" else { return false }
        return head.range(of: "\"type\"\\s*:\\s*\"file\"", options: .regularExpression) != nil
    }

    private static func unescaped(_ value: String) -> String {
        value.replacingOccurrences(of: "\\/", with: "/")
    }
}

/// Builds the cross-platform inline-media JSON envelope with a DETERMINISTIC field order:
/// `type, name, size, mimeType, content` - `mimeType` BEFORE the multi-MB `content`, and no
/// "\/" escaping. Senders used to build this from a `[String: Any]` + `JSONSerialization`
/// dictionary, whose undefined key order could push `mimeType` past every client's head-window
/// preview sniff (showing raw JSON in chat lists). Field order now matches Android's
/// `VoiceMessage.encode` and desktop's `buildImageEnvelopeJson` exactly.
enum MediaFileEnvelope {
    /// `voicePart` (a part of a long voice note, MESSAGING.md "Long voice notes") goes between
    /// `mimeType` and `content`, so the head-window sniffs (`VoicePartTag.sniff`) see it without
    /// reading the audio. Without one the string is byte for byte what it always was.
    /// `mediaPart` is the same tag for a part of a multi-part photo (MESSAGING.md, "Photos:
    /// quality tiers and multi-part photos").
    static func json(name: String, size: Int, mimeType: String, dataUrlContent: String, voicePart: VoicePartTag? = nil, mediaPart: VoicePartTag? = nil) -> String {
        let part = voicePart.map { ",\"voicePart\":\($0.json)" }
            ?? mediaPart.map { ",\"mediaPart\":\($0.json)" }
            ?? ""
        return "{\"type\":\"file\",\"name\":\"\(escape(name))\",\"size\":\(size),\"mimeType\":\"\(escape(mimeType))\"\(part),\"content\":\"\(escape(dataUrlContent))\"}"
    }

    /// A JSON string body: `"`, `\` and every control character, which a received frame's
    /// `name` or `mimeType` can carry (the sender wrote them) and which used to leave invalid
    /// JSON, so the message showed as raw text. Still no "\/" escaping, and a string with none
    /// of these (every data URL) comes back as it is, with no copy of the multi-MB content.
    private static func escape(_ value: String) -> String {
        guard value.utf8.contains(where: { $0 < 0x20 || $0 == 0x22 || $0 == 0x5C }) else { return value }
        var out = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out.append(contentsOf: "\\\"".unicodeScalars)
            case "\\": out.append(contentsOf: "\\\\".unicodeScalars)
            case "\n": out.append(contentsOf: "\\n".unicodeScalars)
            case "\r": out.append(contentsOf: "\\r".unicodeScalars)
            case "\t": out.append(contentsOf: "\\t".unicodeScalars)
            default:
                if scalar.value < 0x20 {
                    out.append(contentsOf: String(format: "\\u%04x", scalar.value).unicodeScalars)
                } else {
                    out.append(scalar)
                }
            }
        }
        return String(out)
    }
}

// MARK: - Long voice notes (multi-part)

/// One part of a long on-chain voice note (MESSAGING.md, "Long voice notes (multi-part)"):
/// `"voicePart":{"id":"<32 hex>","index":<1-based>,"count":<2...12>}` in the media frame header
/// and in the rebuilt media-file JSON. Every part is a complete WebM-Opus file (14.5 s at most
/// in 1:1, 9.8 s in groups, `VoiceNotePolicy`), so a client that ignores the tag shows the
/// parts as separate voice notes, in order.
///
/// Read defensively: anything outside the rules below is no tag, and the part is then a plain
/// single voice note.
struct VoicePartTag: Equatable, Hashable {
    let id: String
    let index: Int
    let count: Int

    /// The most parts one note may have - a strict sanity bound for readers too. Both paths'
    /// longest notes (`VoiceNotePolicy`) need exactly 12: 170 s / 14.5 s and 110 s / 9.8 s.
    static let maxParts = 12
    /// The longest one part may run when read (a crafted part can't decode past this). Real
    /// parts are shorter (`VoiceNotePolicy`); 25 s was the old single-note cap.
    static let maxPartSeconds: TimeInterval = 25

    init?(id: String, index: Int, count: Int) {
        let lowered = id.lowercased()
        guard (16...64).contains(lowered.count),
              lowered.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              (2...Self.maxParts).contains(count),
              (1...count).contains(index) else { return nil }
        self.id = lowered
        self.index = index
        self.count = count
    }

    /// A tag from a decoded JSON value (`JSONSerialization` output): nil unless it is an object
    /// with a string `id` and integer `index` / `count` that pass the rules.
    init?(jsonObject: Any?) {
        guard let object = jsonObject as? [String: Any],
              let id = object["id"] as? String,
              let index = Self.integer(object["index"]),
              let count = Self.integer(object["count"]) else { return nil }
        self.init(id: id, index: index, count: count)
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(), abs(double) < 1_000 else { return nil }
        return Int(double)
    }

    /// The JSON object as it goes on the wire, fixed key order.
    var json: String {
        "{\"id\":\"\(id)\",\"index\":\(index),\"count\":\(count)}"
    }

    /// The part file's name, e.g. "voice-2of12.webm".
    var fileName: String { "voice-\(index)of\(count).webm" }

    /// A fresh group id: 16 random bytes as lowercase hex.
    static func newGroupId() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            bytes = (0..<16).map { _ in UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// The JSON key the tag goes under: `voicePart` on audio, `mediaPart` on a photo.
    static func key(forMimeType mimeType: String) -> String? {
        let lowered = mimeType.lowercased()
        if lowered.hasPrefix("audio/") { return "voicePart" }
        if lowered.hasPrefix("image/") { return "mediaPart" }
        return nil
    }

    /// The tag of a media-file JSON, read from its head only (`MediaFileEnvelope.json` writes it
    /// before the file): `voicePart` on audio, `mediaPart` on a photo. Nil for everything else,
    /// including replies, and for a tag under the other kind's key.
    static func sniff(_ text: String) -> VoicePartTag? {
        guard text.first == "{", text.utf8.count > 64 else { return nil }
        let head = String(text.prefix(2048))
        guard let mime = InlineMediaSniff.mimeType(of: head),
              let tagKey = key(forMimeType: mime),
              let keyRange = head.range(of: "\"\(tagKey)\"") else { return nil }
        let rest = head[keyRange.upperBound...]
        guard let open = rest.firstIndex(of: "{"),
              rest[rest.startIndex..<open].allSatisfy({ $0 == ":" || $0.isWhitespace }),
              let close = rest[open...].firstIndex(of: "}") else { return nil }
        let objectText = String(rest[open...close])
        guard let data = objectText.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return VoicePartTag(jsonObject: object)
    }
}

/// Parts of one long voice note in a room: same room, sender, tag id and count.
struct PublicChatVoiceNote: Equatable {
    let key: String
    let count: Int
    /// The parts present, one per index, in index order.
    let parts: [PublicChatMessage]
    /// The lowest-index part present: where the one bubble sits, and whose time it shows.
    let anchor: PublicChatMessage

    /// The note's status: any failed part fails it, then any part still sending keeps it
    /// sending, then any part not confirmed shows that.
    var deliveryStatus: PublicChatMessage.DeliveryStatus {
        let statuses = parts.map(\.deliveryStatus)
        if statuses.contains(.failed) { return .failed }
        if statuses.contains(.pending) { return .pending }
        if statuses.contains(.unconfirmed) { return .unconfirmed }
        return .sent
    }

    /// The parts to resend: failed, in index order.
    var failedParts: [PublicChatMessage] {
        parts.filter { $0.deliveryStatus == .failed }
    }

    static func key(channel: String, sender: String, tag: VoicePartTag) -> String {
        "\(channel.lowercased())|\(sender.lowercased())|\(tag.id)|\(tag.count)"
    }
}

enum PublicChatVoiceParts {
    struct Result: Equatable {
        /// Notes by their anchor's id.
        var notesByAnchorId: [String: PublicChatVoiceNote] = [:]
        /// Parts that aren't their note's anchor: not drawn.
        var hiddenIds: Set<String> = []
        /// Each hidden part's anchor id, so a reply or reaction aimed at a hidden part (another
        /// client that shows parts one by one) lands on the bubble.
        var anchorIdByPartId: [String: String] = [:]
    }

    /// Groups the voice-note parts of a room's `messages`, which must be in room order. A note
    /// with one part present is still a note (its bubble says it is receiving the rest).
    static func group(_ messages: [PublicChatMessage]) -> Result {
        var tagged: [String: [(message: PublicChatMessage, tag: VoicePartTag)]] = [:]
        var order: [String] = []
        for message in messages where message.content.first == "{" {
            guard let tag = VoicePartTag.sniff(message.content) else { continue }
            let key = PublicChatVoiceNote.key(channel: message.channelName, sender: message.senderAddress, tag: tag)
            if tagged[key] == nil { order.append(key) }
            tagged[key, default: []].append((message, tag))
        }
        var result = Result()
        for key in order {
            guard let members = tagged[key], !members.isEmpty else { continue }
            var byIndex: [Int: PublicChatMessage] = [:]
            for member in members {
                if let existing = byIndex[member.tag.index] {
                    // Two messages for one index (a resend that landed twice): the delivered one.
                    if priority(member.message.deliveryStatus) > priority(existing.deliveryStatus) {
                        byIndex[member.tag.index] = member.message
                    }
                } else {
                    byIndex[member.tag.index] = member.message
                }
            }
            // The anchor is the lowest index present, not the earliest row: while a note sends,
            // its parts swap places as each one's local time becomes the chain's, and an anchor
            // that followed room order hopped from part to part (and stopped playback).
            let parts = byIndex.keys.sorted().compactMap { byIndex[$0] }
            guard let anchor = parts.first else { continue }
            result.notesByAnchorId[anchor.id] = PublicChatVoiceNote(
                key: key,
                count: members[0].tag.count,
                parts: parts,
                anchor: anchor
            )
            for member in members where member.message.id != anchor.id {
                result.hiddenIds.insert(member.message.id)
                result.anchorIdByPartId[member.message.id] = anchor.id
            }
        }
        return result
    }

    /// The note key of a message that is a part, else nil.
    static func noteKey(of message: PublicChatMessage) -> String? {
        guard message.content.first == "{", let tag = VoicePartTag.sniff(message.content) else { return nil }
        return PublicChatVoiceNote.key(channel: message.channelName, sender: message.senderAddress, tag: tag)
    }

    private static func priority(_ status: PublicChatMessage.DeliveryStatus) -> Int {
        switch status {
        case .sent: return 3
        case .unconfirmed: return 2
        case .pending: return 1
        case .failed: return 0
        }
    }
}

/// On-chain voice notes, 1:1 and groups (MESSAGING.md, "Long voice notes (multi-part)"):
/// 16 kbps CBR Opus in 60 ms frames everywhere, parts as long as the path's per-transaction cap
/// allows, and a note only as long as 1 KAS of fees allows.
///
/// Part layout at 16 kbps (`VoiceNoteLayout`): libopus 1.5.2 CBR gives
/// (12 x 16000 / 8 + 100) / 200 = 120 bytes a packet; a SimpleBlock is 1 ID + 1 size + 4 header
/// + 120 = 126 bytes; Clusters of 16 packets cost 10 bytes; headers 155. A part of T seconds is
/// N = ceil((T x 48000 + 312 look-ahead) / 2880) packets and 155 + 126 N + 10 ceil(N / 16) bytes.
///
/// - 1:1 (cap 31,000 bytes): N <= 243 (244 is 31,059), so T <= 14.57 s -> **14.5 s**, 242
///   packets, 30,807 bytes. The binary media frame + ECIES + base64 make it a ~41,386-byte
///   payload, mass 2 x (payload + 272 of input and output) = 83,316, fee 0.0833 KAS. 12 full
///   parts (174 s) are 0.9998 KAS and a 13th would pass 1 KAS, so the note is **170 s**
///   (2:50, rounded down to 5 s): 12 parts, 0.977 KAS.
/// - Groups (cap 21,000 bytes): N <= 164 (165 is 21,055), so T <= 9.83 s -> **9.8 s**, 164
///   packets, 20,929 bytes. Frame + ChaCha20-Poly1305 + hex in `gcomm` make it ~42,583 bytes of
///   payload, mass 85,710, fee 0.0857 KAS. 115 s would be 12 parts and 1.007 KAS, so the note
///   is **110 s** (1:50): 12 parts, 0.964 KAS.
/// - Both caps keep a part under ~86,000 of the 100,000 mass ceiling.
enum VoiceNotePolicy {
    static let bitrate: Int32 = 16_000
    static let frameMs = 60

    struct Path: Sendable {
        /// The longest one part runs; a note this short is one untagged message.
        let partSeconds: TimeInterval
        /// The longest note: its parts' fees add up to 1 KAS at most.
        let maxSeconds: TimeInterval
        /// Hard ceiling of one part's WebM file.
        let maxBytes: Int
    }

    static let oneToOne = Path(partSeconds: 14.5, maxSeconds: 170, maxBytes: 31_000)
    static let group = Path(partSeconds: 9.8, maxSeconds: 110, maxBytes: 21_000)
    /// Public Chats rooms (KaPost's): the same sizes as 1:1.
    static let publicChat = Path(partSeconds: 14.5, maxSeconds: 170, maxBytes: 31_000)

    /// Estimated WebM bytes of each part a recording of `seconds` goes as on `path`: the live fee while recording
    /// (moved here from the room recorder, audit 2026-12-10 dead code).
    static func estimatedPartSizes(forDuration seconds: TimeInterval, path: Path) -> [Int] {
        VoiceNoteLayout.partSizes(
            duration: min(seconds, path.maxSeconds),
            partSeconds: path.partSeconds,
            bitrate: bitrate,
            frameMs: frameMs,
            maxBytes: path.maxBytes,
            sampleRate: 48_000
        )
    }
}

/// On-chain photo quality, chosen at send time (MESSAGING.md, "Photos: quality tiers and
/// multi-part photos"). Each tier is a fee budget; it buys the largest JPEG whose parts' summed
/// fee stays within it. A photo bigger than one part goes as raw byte chunks, one transaction
/// each, each a binary media frame tagged `mediaPart`; the receiver joins them in index order
/// once every part is there.
///
/// Fee of a part of R bytes (2 grams of transient mass per transaction byte, 100 sompi a gram,
/// 272 bytes of input and output; header ~142 bytes, ~100 untagged):
/// - 1:1: payload = 26 + 4 ceil((9 + header + R + 61 ECIES) / 3) in `kchat:1:comm:`. A full
///   31,000-byte part is 41,638 bytes of payload, mass 83,820 (16% under 100,000), 0.0838 KAS.
/// - Groups (frame inside the unchanged `gcomm`): payload = 391 + 2 (9 + header + R + 16). A
///   full 21,000-byte part is 42,719 bytes of payload, mass 85,982 (14% under), 0.0860 KAS.
///
/// The largest total that fits each budget (exact, then rounded down ~0.5% for header and
/// extra-input slack):
///
/// | Tier | Budget | 1:1 exact -> used | parts | Groups exact -> used | parts |
/// |---|---|---|---|---|---|
/// | High | 1 KAS | 369,799 -> 368,000 | 12 | 244,047 -> 243,000 | 12 |
/// | Medium | 0.5 KAS | 184,904 -> 184,000 | 6 | 122,038 -> 121,500 | 6 |
/// | Low | 0.1 KAS | 36,635 -> 36,000 | 2 | 24,013 -> 23,500 | 2 |
///
/// At most 12 parts (`VoicePartTag.maxParts`), the same strict bound as voice.
enum PhotoTier: String, CaseIterable, Identifiable, Sendable {
    case high, medium, low

    var id: String { rawValue }

    /// The tier's fee budget, in sompi.
    var budgetSompi: UInt64 {
        switch self {
        case .high: return 100_000_000
        case .medium: return 50_000_000
        case .low: return 10_000_000
        }
    }

    var title: String {
        switch self {
        case .high: return "High"
        case .medium: return "Medium"
        case .low: return "Low"
        }
    }

    /// The largest JPEG the tier buys on a path.
    func maxBytes(forGroup group: Bool) -> Int {
        switch (self, group) {
        case (.high, false): return 368_000
        case (.medium, false): return 184_000
        case (.low, false): return 36_000
        case (.high, true): return 243_000
        case (.medium, true): return 121_500
        case (.low, true): return 23_500
        }
    }
}

/// A multi-part photo's part file name: `photo-2of6.jpg`, or `animation-2of6.gif` for a GIF.
enum MediaPartName {
    static func photo(index: Int, count: Int, mimeType: String) -> String {
        mimeType.lowercased() == "image/gif" ? "animation-\(index)of\(count).gif" : "photo-\(index)of\(count).jpg"
    }
}

enum PhotoPolicy {
    /// One part's largest chunk of JPEG: what one transaction carries with margin.
    static let oneToOnePartBytes = 31_000
    static let groupPartBytes = 21_000

    static func partBytes(forGroup group: Bool) -> Int {
        group ? groupPartBytes : oneToOnePartBytes
    }

    /// A photo's bytes as the chunks it goes as, in order: one chunk when it fits one part.
    static func chunks(_ data: Data, forGroup group: Bool) -> [Data] {
        let size = partBytes(forGroup: group)
        guard data.count > size else { return [data] }
        var chunks: [Data] = []
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = min(offset + size, data.endIndex)
            chunks.append(Data(data[offset..<end]))
            offset = end
        }
        return chunks
    }

    /// The fee a photo of `bytes` costs on a path, from the formulas above - the quality sheet's
    /// number. The send pays what its transactions actually need.
    static func estimatedFeeSompi(bytes: Int, forGroup group: Bool) -> UInt64 {
        let size = partBytes(forGroup: group)
        let count = max(1, (bytes + size - 1) / size)
        var total: UInt64 = 0
        var remaining = bytes
        for _ in 0..<count {
            let chunk = min(size, remaining)
            remaining -= chunk
            let header = count > 1 ? 142 : 100
            let plaintext = 9 + header + chunk
            let payload = group
                ? 391 + 2 * (plaintext + 16)
                : 26 + 4 * ((plaintext + 61 + 2) / 3)
            total += UInt64(2 * (payload + 272)) * 100 + 3
        }
        return total
    }
}

/// The WebM-Opus layout `WebMOpusEncoder` writes, for working out a recording's part sizes
/// before it is encoded (live fee estimates). CBR makes it exact to a few bytes.
enum VoiceNoteLayout {
    /// The size of each part a recording of `duration` makes: parts of `partSeconds`, at most
    /// `maxParts`, each capped at `maxBytes` as the encoder caps it.
    ///
    /// - Packet bytes: libopus 1.5's CBR rounding, (12 x bitrate / 8 + fr12 / 2) / fr12 with
    ///   fr12 = 12 x 48000 / frame samples.
    /// - Packets: ceil((part samples + 312 look-ahead samples) / frame samples).
    /// - Bytes: 155 of headers + (packet + 6 of SimpleBlock) per packet + 10 per Cluster of
    ///   1000 / frameMs packets.
    static func partSizes(
        duration: TimeInterval,
        partSeconds: TimeInterval,
        maxParts: Int = VoicePartTag.maxParts,
        bitrate: Int32,
        frameMs: Int,
        maxBytes: Int,
        sampleRate: Double = 48_000
    ) -> [Int] {
        var remaining = min(max(duration, Double(frameMs) / 1000), partSeconds * Double(maxParts))
        let frameSamples = max(1, Int(sampleRate) * frameMs / 1000)
        let frameRate12 = max(1, 12 * Int(sampleRate) / frameSamples)
        let packetBytes = (12 * Int(bitrate) / 8 + frameRate12 / 2) / frameRate12
        let packetsPerCluster = max(1, 1000 / max(1, frameMs))
        let lookahead = Int(sampleRate) * 312 / 48_000
        var sizes: [Int] = []
        while remaining > 0.0005, sizes.count < maxParts {
            let part = min(remaining, partSeconds)
            let samples = Int(part * sampleRate) + lookahead
            let packets = (samples + frameSamples - 1) / frameSamples
            let clusters = (packets + packetsPerCluster - 1) / packetsPerCluster
            sizes.append(min(155 + packets * (packetBytes + 6) + clusters * 10, maxBytes))
            remaining -= part
        }
        return sizes
    }
}

/// A message that can be a part of a long voice note: 1:1 `ChatMessage` and `GroupMessage`.
protocol VoicePartMessage {
    var id: UUID { get }
    var txId: String { get }
    var content: String { get }
    var deliveryStatus: ChatMessage.DeliveryStatus { get }
    var isOutgoing: Bool { get }
    /// Who a note belongs to, for the grouping key: the sender's address in 1:1; the group id
    /// and the sender id in a group (`(group id, sender, voicePart.id)`).
    var voicePartOwner: String { get }
    /// Whether this kind of message can carry a part at all.
    var canBeVoicePart: Bool { get }
}

extension ChatMessage: VoicePartMessage {
    var voicePartOwner: String { senderAddress.lowercased() }
    var canBeVoicePart: Bool { messageType != .handshake && messageType != .payment }
}

extension GroupMessage: VoicePartMessage {
    /// `senderIdHex` (SHA-256 of the sender's address) is always there; the address can be
    /// unresolved mid-rotation.
    var voicePartOwner: String { "\(groupId.lowercased())|\(senderIdHex.lowercased())" }
    var canBeVoicePart: Bool { true }
}

/// Parts of one long voice note found in a thread: same owner (sender, and the group in a
/// group chat), same tag id and count.
struct VoicePartCluster<Message: VoicePartMessage> {
    let key: String
    let count: Int
    /// The parts present, by index (one message per index), in index order.
    let parts: [Message]
    /// The earliest part in thread order: where the one bubble sits, and whose time it shows.
    let anchor: Message
    /// Every message of the group, the hidden duplicates of an index included.
    let allTxIds: Set<String>

    /// Sending / Sent / Failed for the whole note: any failed part fails it, then any part still
    /// pending keeps it sending, then any unconfirmed part shows that.
    var deliveryStatus: ChatMessage.DeliveryStatus {
        let statuses = parts.map(\.deliveryStatus)
        if statuses.contains(.failed) { return .failed }
        if statuses.contains(.pending) { return .pending }
        if statuses.contains(.warning) { return .warning }
        return .sent
    }

    /// The parts still to resend: failed, outgoing, in index order.
    var failedOutgoingParts: [Message] {
        parts.filter { $0.isOutgoing && $0.deliveryStatus == .failed }
    }

    static func key(owner: String, tag: VoicePartTag) -> String {
        "\(owner)|\(tag.id)|\(tag.count)"
    }
}

typealias VoicePartGroup = VoicePartCluster<ChatMessage>
typealias GroupVoicePartGroup = VoicePartCluster<GroupMessage>

extension VoicePartCluster where Message == ChatMessage {
    static func key(sender: String, tag: VoicePartTag) -> String {
        key(owner: sender.lowercased(), tag: tag)
    }

    /// The anchor as the bubble shows it: the note's combined delivery status.
    var displayMessage: ChatMessage {
        ChatMessage(id: anchor.id, txId: anchor.txId, senderAddress: anchor.senderAddress,
                    receiverAddress: anchor.receiverAddress, content: anchor.content,
                    timestamp: anchor.timestamp, blockTime: anchor.blockTime,
                    acceptingBlock: anchor.acceptingBlock, isOutgoing: anchor.isOutgoing,
                    messageType: anchor.messageType, deliveryStatus: deliveryStatus)
    }
}

extension VoicePartCluster where Message == GroupMessage {
    /// The anchor as the bubble shows it: the note's combined delivery status.
    var displayMessage: GroupMessage {
        var message = anchor
        message.deliveryStatus = deliveryStatus
        return message
    }
}

enum VoicePartGrouping {
    struct Result<Message: VoicePartMessage> {
        /// Groups by the anchor's message id.
        var groupsByAnchorId: [UUID: VoicePartCluster<Message>] = [:]
        /// Messages that are a group's part but not its anchor: not drawn.
        var hiddenIds: Set<UUID> = []
        /// Each part's txId to its group's anchor txId.
        var anchorTxIdByTxId: [String: String] = [:]
        /// Each anchor's txId to every txId of its group.
        var groupTxIdsByAnchorTxId: [String: Set<String>] = [:]
    }

    /// Groups the voice-note parts of `messages`, which must be in thread order. A group with
    /// a single part present still becomes one (its bubble says it is receiving the rest).
    static func group<Message: VoicePartMessage>(_ messages: [Message]) -> Result<Message> {
        var tagged: [String: [(message: Message, tag: VoicePartTag)]] = [:]
        var order: [String] = []
        for message in messages where message.canBeVoicePart {
            guard let tag = VoicePartTag.sniff(message.content) else { continue }
            let key = VoicePartCluster<Message>.key(owner: message.voicePartOwner, tag: tag)
            if tagged[key] == nil { order.append(key) }
            tagged[key, default: []].append((message, tag))
        }
        var result = Result<Message>()
        for key in order {
            // Anchored on the lowest part present, not the earliest row: while a note sends its
            // parts confirm out of order, and an earliest-row anchor made the bubble hop.
            guard let members = tagged[key],
                  let anchor = members.min(by: { $0.tag.index < $1.tag.index })?.message else { continue }
            var byIndex: [Int: Message] = [:]
            for member in members {
                if let existing = byIndex[member.tag.index] {
                    // Two messages for one index (a re-send that landed twice): the delivered one.
                    if member.message.deliveryStatus.priority > existing.deliveryStatus.priority {
                        byIndex[member.tag.index] = member.message
                    }
                } else {
                    byIndex[member.tag.index] = member.message
                }
            }
            let parts = byIndex.keys.sorted().compactMap { byIndex[$0] }
            let txIds = Set(members.map(\.message.txId))
            result.groupsByAnchorId[anchor.id] = VoicePartCluster(
                key: key,
                count: members[0].tag.count,
                parts: parts,
                anchor: anchor,
                allTxIds: txIds
            )
            result.groupTxIdsByAnchorTxId[anchor.txId] = txIds
            for member in members {
                result.anchorTxIdByTxId[member.message.txId] = anchor.txId
                if member.message.id != anchor.id { result.hiddenIds.insert(member.message.id) }
            }
        }
        return result
    }

    /// How many unread units `messages` are: a long voice note's parts count once.
    static func unreadUnits<S: Sequence>(_ messages: S) -> Int where S.Element: VoicePartMessage {
        var count = 0
        var seen = Set<String>()
        for message in messages {
            if message.canBeVoicePart, let tag = VoicePartTag.sniff(message.content) {
                let key = VoicePartCluster<S.Element>.key(owner: message.voicePartOwner, tag: tag)
                guard seen.insert(key).inserted else { continue }
            }
            count += 1
        }
        return count
    }

    /// True when `message` is a part of a long voice note and `others` already holds another
    /// part of the same note (same owner and id): it is not news of its own - no unread bump,
    /// no banner.
    static func isLaterPart<Message: VoicePartMessage>(_ message: Message, among others: [Message]) -> Bool {
        guard message.canBeVoicePart, let tag = VoicePartTag.sniff(message.content) else { return false }
        let owner = message.voicePartOwner
        let key = VoicePartCluster<Message>.key(owner: owner, tag: tag)
        return others.contains { other in
            other.txId != message.txId
                && other.voicePartOwner == owner
                && VoicePartTag.sniff(other.content).map { VoicePartCluster<Message>.key(owner: other.voicePartOwner, tag: $0) } == key
        }
    }
}

/// Lightweight sniff for the same inline voice-message JSON shape `MediaFile` parses in 1:1 chats
/// (`ChatService.sendAudio`/`MessageBubbleView.MediaFile`) - used where only a yes/no check and a
/// placeholder label are needed (e.g. a reply quote preview), without
/// pulling in the full image/audio-player decoding path.
enum VoiceMessageSniff {
    struct Payload {
        let mimeType: String
        let data: Data
    }

    static func isVoiceMessage(_ text: String) -> Bool {
        // Head-sniff only - decode(text) parses the full multi-MB payload and base64-decodes the
        // audio, which is far too heavy for the yes/no preview checks this backs.
        InlineMediaSniff.mimeType(of: text)?.lowercased().hasPrefix("audio/") == true
    }

    /// Decoded payloads by message text. `decode` is read from bubble bodies, which re-run far
    /// more often than a message changes, and each uncached call was a full JSON parse plus a
    /// base64 decode of the whole recording.
    private final class PayloadBox {
        let payload: Payload
        init(_ payload: Payload) { self.payload = payload }
    }
    private static let payloadCache: NSCache<NSString, PayloadBox> = {
        let cache = NSCache<NSString, PayloadBox>()
        cache.countLimit = 64
        return cache
    }()

    /// Decodes the inline voice-message JSON into its mimeType and raw audio bytes, or nil if
    /// `text` isn't a voice message.
    static func decode(_ text: String) -> Payload? {
        // Cheap rejections first: plain text, and JSON envelopes that are not audio (replies,
        // chess, calls, photos), are answered from the head of the string.
        guard text.first(where: { !$0.isWhitespace }) == "{", isVoiceMessage(text) else { return nil }
        let key = text as NSString
        if let cached = payloadCache.object(forKey: key) { return cached.payload }
        guard let payload = decodeUncached(text) else { return nil }
        payloadCache.setObject(PayloadBox(payload), forKey: key)
        return payload
    }

    private static func decodeUncached(_ text: String) -> Payload? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", let jsonData = trimmed.data(using: .utf8) else { return nil }
        guard let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let mimeType = json["mimeType"] as? String,
              let content = json["content"] as? String,
              mimeType.lowercased().hasPrefix("audio/"),
              content.hasPrefix("data:"),
              let commaIndex = content.firstIndex(of: ",") else { return nil }
        let base64 = String(content[content.index(after: commaIndex)...])
        guard let data = Data(base64Encoded: base64) else { return nil }
        return Payload(mimeType: mimeType, data: data)
    }
}

// MARK: - Diagnostics Models

enum NetworkType: String, Codable, CaseIterable {
    case mainnet
    case testnet

    var displayName: String {
        switch self {
        case .mainnet: return "Mainnet"
        case .testnet: return "Testnet"
        }
    }

    /// The network an address belongs to, by its prefix (`kaspa:` / `kaspatest:`); nil for an
    /// address without one.
    init?(address: String) {
        let lower = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("kaspatest:") {
            self = .testnet
        } else if lower.hasPrefix("kaspa:") {
            self = .mainnet
        } else {
            return nil
        }
    }

    /// False only for an address that names the OTHER network than the one the app runs on -
    /// e.g. a mainnet sender in a push that reached a device switched to testnet. One key is
    /// one account on both networks, so such a message decrypts fine and would otherwise land
    /// in the wrong network's chats.
    static func isOnActiveNetwork(_ address: String) -> Bool {
        guard let network = NetworkType(address: address) else { return true }
        return network == AppSettings.activeNetwork
    }
}

extension KaspaAddress {
    /// A recipient the app can use: a valid address of the network the app runs on. A `kaspa:`
    /// address on testnet (or `kaspatest:` on mainnet) is the same key on the other chain, so
    /// paying it sends coins to the wrong network (IOS-003).
    static func isValidOnActiveNetwork(_ address: String) -> Bool {
        isValid(address) && NetworkType(address: address) == AppSettings.load().networkType
    }

    /// Why a valid address can't be used here: it's the other network's. nil for an address of
    /// the running network or one that isn't valid at all.
    static func otherNetworkReason(_ address: String) -> String? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValid(trimmed), let network = NetworkType(address: trimmed),
              network != AppSettings.load().networkType else { return nil }
        return AppLocalization.string(network == .testnet
            ? "This is a Testnet address. K is on Mainnet."
            : "This is a Mainnet address. K is on Testnet.")
    }

    /// The line under an address field: "Valid address", the other-network reason, or "Invalid
    /// address format".
    static func validityText(_ address: String, isValid: Bool) -> String {
        if isValid { return AppLocalization.string("Valid address") }
        return otherNetworkReason(address) ?? AppLocalization.string("Invalid address format")
    }

    /// The same key's address on the network the app runs on, for an address with or without its
    /// prefix (profile links drop it). nil if it isn't a valid address on either network.
    static func onActiveNetwork(_ raw: String) -> String? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let candidates = lower.contains(":") ? [lower] : ["kaspa:" + lower, "kaspatest:" + lower]
        guard let valid = candidates.first(where: isValid), let parsed = KaspaAddress(address: valid) else { return nil }
        let hrp = AppSettings.load().networkType == .testnet ? "kaspatest" : "kaspa"
        guard parsed.hrp != hrp else { return valid }
        let converted = KaspaAddress(hrp: hrp, type: parsed.type, payload: parsed.payload).address
        return converted.isEmpty ? nil : converted
    }
}

/// The unit every amount is shown in: KAS on mainnet, TKAS on testnet, so a testnet amount can
/// never be read as real KAS. Market data (the KAS price, exchange tickers) stays "KAS".
/// The version the app shows for itself, everywhere one is shown (Profile > Version, the saved
/// accounts screen): "5.2.2 (2581)" through the beta cycle, plain "5.2.2" once the train is
/// released. The build is the real CFBundleVersion of the shipped bundle (Xcode Cloud's counter,
/// a local archive's, or the "Local Build Number" script phase's for an Xcode run), shown by its
/// last 4 digits for easier reading; `KaChatIsRelease` = YES drops the parenthetical for the
/// App Store build.
enum AppVersion {
    /// True for the App Store build, false through the beta cycle.
    static var isRelease: Bool {
        ((Bundle.main.infoDictionary?["KaChatIsRelease"] as? String) ?? "").uppercased() == "YES"
    }

    static var display: String {
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !version.isEmpty else { return "Unknown" }
        let fullBuild = (info?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let build = String(fullBuild.suffix(4))
        if isRelease || build.isEmpty {
            return version
        }
        return "\(version) (\(build))"
    }
}

enum KaspaUnit {
    static var symbol: String { AppSettings.load().networkType == .testnet ? "TKAS" : "KAS" }

    /// `text` with the word KAS shown as the running network's unit. For strings that are
    /// already localized: every translation keeps "KAS" as is. Matches KAS only as a whole
    /// ASCII word, so it also works inside scripts without word breaks ("%@ KASを受信") and never
    /// touches "Kaspa" or an existing "TKAS".
    static func label(_ text: String) -> String {
        guard AppSettings.load().networkType == .testnet else { return text }
        return text.replacingOccurrences(of: "(?<![A-Za-z])KAS(?![A-Za-z])", with: "TKAS", options: .regularExpression)
    }

    /// A `Text` for a localized key that mentions KAS (the same key `Text("...")` would look
    /// up), formatted in the in-app language and labelled for the network.
    static func text(_ key: String, _ args: CVarArg...) -> Text {
        let template = AppLocalization.string(key)
        let resolved = args.isEmpty ? template : String(format: template, locale: AppLocalization.locale, arguments: args)
        return Text(verbatim: label(resolved))
    }
}

extension KaspaUnit {
    /// Most sompi any typed amount can mean: a little above Kaspa's 28.7 billion KAS supply.
    static let maxTypedSompi: UInt64 = 29_000_000_000 * 100_000_000

    /// A KAS amount the person typed, in sompi: "1.5", "1,5" (comma-decimal keyboards), ".5",
    /// at most 8 decimals, no grouping, signs or exponents. Exact integer math (no Double), and
    /// nil above `maxTypedSompi`, so no input can trap the conversion. 0 is a valid result.
    static func sompi(fromUserText text: String) -> UInt64? {
        let t = String(text.trimmingCharacters(in: .whitespacesAndNewlines).map(asciiAmountCharacter))
        let parts = t.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let wholePart = parts.first else { return nil }
        let fracPart = parts.count > 1 ? parts[1] : ""
        guard !(wholePart.isEmpty && fracPart.isEmpty),
              wholePart.allSatisfy({ $0.isASCII && $0.isNumber }), fracPart.allSatisfy({ $0.isASCII && $0.isNumber }),
              fracPart.count <= 8 else { return nil }
        let wholeDigits = wholePart.drop { $0 == "0" }
        // 29e9 KAS has 11 digits; anything longer is over the cap anyway (and can't overflow below)
        guard wholeDigits.count <= 11 else { return nil }
        let whole = UInt64(wholeDigits.isEmpty ? "0" : String(wholeDigits)) ?? 0
        let frac = UInt64(fracPart + String(repeating: "0", count: 8 - fracPart.count)) ?? 0
        let total = whole * 100_000_000 + frac
        return total <= maxTypedSompi ? total : nil
    }

    /// Arabic-Indic and Persian digits (what those keyboards type) as ASCII digits, and the
    /// comma and Arabic decimal separators as ".".
    private static func asciiAmountCharacter(_ c: Character) -> Character {
        if c == "," || c == "\u{066B}" { return "." }
        guard let v = c.unicodeScalars.first?.value, c.unicodeScalars.count == 1 else { return c }
        if (0x0660...0x0669).contains(v) { return Character(UnicodeScalar(v - 0x0660 + 0x30)!) }
        if (0x06F0...0x06F9).contains(v) { return Character(UnicodeScalar(v - 0x06F0 + 0x30)!) }
        return c
    }

    /// Cleans an amount field as it's typed: digits and one decimal point ("," becomes "."), at
    /// most 8 decimals. The default for every amount entry.
    static func sanitizeAmountInput(_ value: String) -> String {
        var result = ""
        var dotSeen = false
        var decimals = 0
        for raw in value {
            let ch = asciiAmountCharacter(raw)
            if ch == "." {
                if dotSeen { continue }
                dotSeen = true
                result.append(ch)
            } else if ch.isASCII && ch.isNumber {
                if dotSeen {
                    if decimals == 8 { continue }
                    decimals += 1
                }
                result.append(ch)
            }
        }
        return result
    }
}

/// App-wide appearance (owner, 2026-12-10: back after K was dark only from 2026-12-03). "System" (the default) follows
/// the device's own Light/Dark setting; Light and Dark force one, whatever the device says.
enum AppAppearance: String, Codable, CaseIterable {
    case system
    case light
    case dark

    var displayName: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    /// nil tells SwiftUI's `.preferredColorScheme` to defer to the device setting.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// In-app language override, independent of the device's system language. `.system` (the
/// default) means "follow the device setting". Any other case takes effect at once, with no
/// restart: the root sets `\.locale` (and `\.layoutDirection` from `isRTL`) and `AppLocalization`
/// resolves the language's `.lproj` for strings built by hand; UIKit windows get the direction
/// from `WindowAppearance.setLanguage` in KaChatApp.swift (audit 2026-12-10-3 M7).
enum AppLanguage: String, Codable, CaseIterable {
    case system
    case ar, arEG = "ar-EG", bn, de, en, es, fa, fr, he, hi, id, it, ja, ko, pt, ru, tr, vi
    case zhHans = "zh-Hans"

    /// Native name, matching how a language picker conventionally presents itself (each language
    /// names itself, not translated into the currently-displayed language).
    var displayName: String {
        switch self {
        case .system: return "System"
        case .ar: return "العربية"
        case .arEG: return "العربية (مصر)"
        case .bn: return "বাংলা"
        case .de: return "Deutsch"
        case .en: return "English"
        case .es: return "Español"
        case .fa: return "فارسی"
        case .fr: return "Français"
        case .he: return "עברית"
        case .hi: return "हिन्दी"
        case .id: return "Bahasa Indonesia"
        case .it: return "Italiano"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .pt: return "Português"
        case .ru: return "Русский"
        case .tr: return "Türkçe"
        case .vi: return "Tiếng Việt"
        case .zhHans: return "简体中文"
        }
    }

    /// The `AppleLanguages` preferred-language code for this case, or `nil` for `.system` (which
    /// means "remove the override, follow the device setting").
    var appleLanguageCode: String? {
        self == .system ? nil : rawValue
    }

    /// The `Locale` to pass as `.environment(\.locale, ...)` at the app root so every
    /// `Text(LocalizedStringKey)` in the tree re-resolves against this language's `.lproj`
    /// bundle immediately, no relaunch required (see `AppLocalization`'s doc comment for why
    /// this actually works, unlike the `AppleLanguages`/restart approach this replaces). `nil`
    /// for `.system` means "don't override the environment" - follow the device's own locale.
    var locale: Locale? {
        appleLanguageCode.map { Locale(identifier: $0) }
    }

    /// Written right to left: Arabic, Persian and Hebrew. `.system` reads the language the app is
    /// shown in by the device (audit 2026-12-10-3 M7).
    var isRTL: Bool {
        switch self {
        case .ar, .arEG, .fa, .he:
            return true
        case .system:
            let code = Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first ?? "en"
            return Locale.Language(identifier: code).characterDirection == .rightToLeft
        default:
            return false
        }
    }

    /// SwiftUI's direction for this language: one helper for every place that sets it (audit 2026-12-10-5 L7).
    var layoutDirection: LayoutDirection { isRTL ? .rightToLeft : .leftToRight }
}

/// Fiat currency for the KAS price shown on the Send screens (`KasPriceModel`). Raw value is the lowercase ISO
/// 4217 code, doubling as the literal `vs_currency`/`vs_currencies` value CoinGecko's API expects
/// (see `CoinGeckoService`) - no separate mapping table to keep in sync. Unlike `AppLanguage`,
/// changing this takes effect immediately (no restart) since it only affects a live-fetched price,
/// not `Bundle`/`Locale`-driven UI strings.
enum AppCurrency: String, Codable, CaseIterable {
    case usDollar = "usd"
    case euro = "eur"
    case britishPound = "gbp"
    case japaneseYen = "jpy"
    case chineseYuan = "cny"
    case australianDollar = "aud"
    case canadianDollar = "cad"
    case swissFranc = "chf"
    case hongKongDollar = "hkd"
    case indianRupee = "inr"
    case southKoreanWon = "krw"
    case singaporeDollar = "sgd"
    case indonesianRupiah = "idr"
    case newZealandDollar = "nzd"
    case mexicanPeso = "mxn"
    case brazilianReal = "brl"
    case russianRuble = "rub"
    case turkishLira = "try"
    case southAfricanRand = "zar"
    /// Not ISO 4217 (no fiat currency is) - CoinGecko's `vs_currency` list includes major
    /// cryptocurrencies alongside fiat ones, "btc" among them, so this needs no special handling
    /// anywhere else: same API call, same `NumberFormatter` fallback-to-code behavior as any other
    /// code it doesn't recognize a symbol for.
    case bitcoin = "btc"

    /// Uppercased for display (e.g. "USD") - `Foundation.Currency`/`NumberFormatter` both expect
    /// this casing. Not every case is a real ISO 4217 code (see `.bitcoin`).
    var code: String { rawValue.uppercased() }

    var name: String {
        switch self {
        case .usDollar: return "US Dollar"
        case .euro: return "Euro"
        case .britishPound: return "British Pound"
        case .japaneseYen: return "Japanese Yen"
        case .chineseYuan: return "Chinese Yuan"
        case .australianDollar: return "Australian Dollar"
        case .canadianDollar: return "Canadian Dollar"
        case .swissFranc: return "Swiss Franc"
        case .hongKongDollar: return "Hong Kong Dollar"
        case .indianRupee: return "Indian Rupee"
        case .southKoreanWon: return "South Korean Won"
        case .singaporeDollar: return "Singapore Dollar"
        case .indonesianRupiah: return "Indonesian Rupiah"
        case .newZealandDollar: return "New Zealand Dollar"
        case .mexicanPeso: return "Mexican Peso"
        case .brazilianReal: return "Brazilian Real"
        case .russianRuble: return "Russian Ruble"
        case .turkishLira: return "Turkish Lira"
        case .southAfricanRand: return "South African Rand"
        case .bitcoin: return "Bitcoin"
        }
    }

    var displayName: String { "\(name) (\(code))" }
}

/// The dock, a fixed five: Contacts, Wallet, Chats, Profile, Settings (Chats in the center). `tag` is a fixed identifier per case so tag-based navigation (jumping to
/// Chats on a notification tap) never depends on position.
enum AppTab: String, CaseIterable, Identifiable, Equatable, Hashable {
    case chats
    case wallet
    /// Address Book (2026-10-08): saved Kaspa addresses with names, per wallet, kept in KaChat. Opened
    /// from Chats' top left (owner, 2026-12-02).
    case addressBook
    case profile
    /// Settings, behind Profile's gear at the top right (owner, 2026-12-03; its own tab before).
    case settings
    /// Kaspa Hub (back 2026-11-20): a page with a card per section that isn't on the dock (`KaspaHubHomePage`).
    case hub
    /// Portfolio (back 2026-11-21, from KaPay): watched addresses and what they're worth. Opened from
    /// the Wallet tab only (owner, 2026-12-02): not a Kaspa Hub section (`insideTabs`).
    case portfolio
    /// Cold Storage (back 2026-11-21, from KaPay): watch-only KasSigner accounts, signed on the device.
    /// Opened from the Wallet tab (owner, 2026-12-02).
    case coldStorage
    /// .kachat names (back 2026-11-21, from KaPay): claim, renew, sell, buy and offers.
    case kachatNames
    /// KaPosts (back 2026-11-21, from KaPost): the on-chain social feed. On the dock since 2026-12-03
    /// (owner; a Kaspa Hub section before).
    case kaposts
    /// Games (back 2026-11-21, from KaPlay): a card per game; Chess is online 1v1, tournaments
    /// and the bots.
    case games
    /// Kaspa Websites (back 2026-11-21, phase 5): Kaspa sites opened in the in-app browser.
    case apps
    /// K's own block explorer (2026-11-25): blocks, transactions and addresses in the app.
    case explorer
    /// Kasshi (owner, 2026-11-26): kasshi.io, pay-per-view video and music in KAS, in the in-app
    /// browser. Its own card, no longer one of the Websites.
    case kasshi
    /// Covenants (owner, 2026-12-07; a Wallet square before): rules for your Kaspa that the network itself keeps,
    /// Kaspa Gifts first.
    case covenants
    /// Every notification, as a tab: a wallet-only account's dock (owner, 2026-12-16). Behind Profile's bell otherwise.
    case notifications
    /// Trestly (owner, 2026-12-17): Trestly's own kUSDT website in K's browser, one of your addresses connected. K's only
    /// way to it since the native kUSDT swap, card buying and ChangeNOW left (App Review 3.1.5(iii)). Not where Trestly
    /// may not operate (`ExchangeAvailability.trestlySite`).
    case trestly

    var id: String { rawValue }

    var label: String {
        switch self {
        // "KaChat" (owner, 2026-11-21): the app itself is being rebranded as just "K"
        case .chats: return "Chats"
        case .wallet: return "Wallet"
        // "Contacts" (owner's call, 2026-10-28; "Addresses" before, as in the KaChat wallet app).
        case .addressBook: return "Contacts"
        case .profile: return "Profile"
        case .settings: return "Settings"
        case .hub: return "Kaspa Hub"
        case .portfolio: return "Portfolio"
        case .coldStorage: return "Cold Storage"
        // "Usernames"; its Hub icon is the "@" symbol (owner, 2026-11-26; the .kachat wordmark
        // until then)
        case .kachatNames: return "Usernames"
        case .kaposts: return "Posts"
        case .games: return "Arcade"
        case .apps: return "Websites"
        case .explorer: return "Explorer"
        case .kasshi: return "Kasshi"
        case .covenants: return "Covenants"
        case .notifications: return "Notifications"
        case .trestly: return "Trestly"
        }
    }

    var icon: String {
        switch self {
        case .chats: return "bubble.left.and.bubble.right"
        case .wallet:
            // Matches KaPay's Wallet tab.
            return SystemSymbol.name("wallet.bifold", else: "wallet.pass")
        case .addressBook: return "person.text.rectangle"
        case .profile: return "person.crop.circle"
        case .settings: return "gearshape"
        case .hub: return "square.grid.2x2"
        case .portfolio: return "chart.pie"
        case .coldStorage: return "lock.shield"
        case .kachatNames: return "at"
        // KaPost's Feed and Public Chats tabs
        case .kaposts: return "square.text.square"
        // KaPlay's Play tab (its leaderboards are inside Chess since 2026-11-22)
        case .games: return "gamecontroller"
        case .apps: return "globe"
        case .explorer: return "cube.transparent"
        case .kasshi: return "play.rectangle.fill"
        case .covenants: return "checkmark.seal"
        case .notifications: return "bell"
        case .trestly: return "dollarsign.arrow.circlepath"
        }
    }

    var tag: Int {
        switch self {
        case .chats: return 1
        case .wallet: return 18
        case .profile: return 2
        case .addressBook: return 14
        case .settings: return 16
        case .hub: return 20
        case .portfolio: return 3
        case .coldStorage: return 4
        case .kachatNames: return 12
        case .kaposts: return 5
        case .games: return 22
        // its tag from before it left (2026-10-24)
        case .apps: return 9
        case .explorer: return 24
        case .kasshi: return 26
        case .covenants: return 28
        case .notifications: return 30
        case .trestly: return 32
        }
    }

    /// The most tabs the dock shows.
    static let maxDockItems = 5
    /// Screens reached from inside a dock tab (owner, 2026-12-02), so neither in the dock nor in
    /// Kaspa Hub: Portfolio and Cold Storage on Wallet, Contacts on Chats, Settings on Profile. A link to one
    /// (`.../hub/portfolio`) opens it there (`InsideTabRoute`).
    /// Covenants is a Wallet square again (owner, 2026-12-10; a Kaspa Hub section from 2026-12-07).
    static let insideTabs: [AppTab: AppTab] = [
        .portfolio: .wallet, .coldStorage: .wallet, .covenants: .wallet, .addressBook: .chats, .settings: .profile,
        .notifications: .profile,
    ]
    /// Where a screen lives: its dock tab (itself, when it is one), else Kaspa Hub.
    var home: AppTab { Self.insideTabs[self] ?? (Self.defaultDock.contains(self) ? self : .hub) }
    /// What a link's card says above its name (a localization key): where it lives.
    var homeName: String { home == self ? "K" : home.label }
    /// Always in the dock: Kaspa Hub (the way to everything else) and Profile (owner's call,
    /// 2026-11-21: your KaPosts profile, with Edit Profile and Share Profile).
    static let pinnedToDock: [AppTab] = [.hub, .profile]
    /// The dock, in this order (owner, 2026-12-03: Posts in, Profile far right, Settings behind
    /// Profile). New features land in Kaspa Hub, never here. Posts switched off leaves it.
    static let defaultDock: [AppTab] = [.hub, .wallet, .chats, .kaposts, .profile]
}

/// Block explorer used for "view transaction" links, matching Android's KaspaExplorer enum.
enum KaspaExplorer: String, Codable, CaseIterable {
    /// K's own Explorer (Kaspa Hub > Explorer; owner, 2026-11-26): a link opens the transaction or
    /// address there, through `kachat://explorer-tx/<id>` / `kachat://explorer-address/<address>`
    /// (`ExplorerDeepLink`), on mainnet and testnet alike.
    case k
    case kaspaStream
    case kaspaOrg

    var displayName: String {
        switch self {
        case .k: return AppLocalization.string("K Explorer")
        case .kaspaStream: return "kaspa.stream"
        case .kaspaOrg: return "explorer.kaspa.org"
        }
    }

    /// On testnet every link goes to kaspa.stream's testnet-10 explorer, whichever explorer is
    /// picked: explorer.kaspa.org has no live testnet-10 site (explorer-tn10 answers 402), and a
    /// mainnet page for a testnet transaction or address is just "not found".
    private var isTestnet: Bool { AppSettings.load().networkType == .testnet }

    private var txBaseURL: String {
        if self == .k { return "kachat://\(ExplorerDeepLink.txHost)/" }
        if isTestnet { return "https://tn10.kaspa.stream/transactions/" }
        switch self {
        case .k, .kaspaStream: return "https://kaspa.stream/transactions/"
        case .kaspaOrg: return "https://explorer.kaspa.org/txs/"
        }
    }

    private var addressBaseURL: String {
        if self == .k { return "kachat://\(ExplorerDeepLink.addressHost)/" }
        if isTestnet { return "https://tn10.kaspa.stream/addresses/" }
        switch self {
        case .k, .kaspaStream: return "https://kaspa.stream/addresses/"
        case .kaspaOrg: return "https://explorer.kaspa.org/addresses/"
        }
    }

    /// Open these with `KaChatLinkRouter.openAnywhere` or SwiftUI's `openURL`, never `UIApplication.shared.open`: K
    /// Explorer's `kachat:` links then open in-process, where no other app can claim the scheme (S-L3).
    func txURL(for txId: String) -> URL? {
        URL(string: txBaseURL + txId)
    }

    func addressURL(for address: String) -> URL? {
        guard let encoded = address.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        return URL(string: addressBaseURL + encoded)
    }

    /// K's own Explorer (owner, 2026-11-26): a fresh install opens links there, and everyone was
    /// moved to it once (`AppSettings.kExplorerDefaultMigration`); kaspa.stream and
    /// explorer.kaspa.org stay in the picker.
    static let `default`: KaspaExplorer = .k
}

enum NotificationMode: String, Codable, CaseIterable {
    case disabled
    case remotePush

    static var allCases: [NotificationMode] {
        [.disabled, .remotePush]
    }

}

// MARK: - Mentions

/// @mentions by .kachat username (owner, 2026-11-24), in group chats, public chats and KaPost:
/// only someone with a username can be @'d (`UsernameMention`, Views/Shared/UsernameMentions.swift).
/// Groups send a mention as `@<address>` and show it as the member's name; rooms and KaPost send
/// the plain `@username` (KaPost also signs the mentioned keys). Every mention entry point checks
/// this switch (it was off from 5.2 until mentions moved from .kas to .kachat).
enum MentionsFeature {
    static let enabled = true
}

/// Settings > Chats > Who Can Message You? (owner's call, 2026-11-23): Anyone, or Only Users with a
/// Username. With usernames only, a Message Request from someone with no .kachat name is hidden
/// (not deleted: Anyone shows it again) and rings nothing: the push extension reads the choice
/// from the App Group (`appGroupKey`) and stays silent for a sender with no name it knows.
/// Accepted chats, contacts and groups are never affected.
enum WhoCanMessage: String, CaseIterable {
    case anyone
    case usernames

    static let key = "kachat_who_can_message"
    /// The extension's copy.
    static let appGroupKey = "chat_who_can_message"

    /// Read once and kept, not read from UserDefaults on every draw of the requests count
    /// (audit 2026-11-24 #28). Any defaults write empties it (Settings' row writes the key
    /// through `@AppStorage` too).
    private static let cached = DefaultsBackedCache<WhoCanMessage> {
        UserDefaults.standard.string(forKey: key).flatMap(WhoCanMessage.init(rawValue:)) ?? .anyone
    }

    static var current: WhoCanMessage {
        get { cached.value }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
            UserDefaults(suiteName: "group.com.kachat.app")?.set(newValue.rawValue, forKey: appGroupKey)
            cached.invalidate()
        }
    }

    var title: String {
        switch self {
        case .anyone: return "Anyone"
        case .usernames: return "Only Users with a Username"
        }
    }
}

/// How a .kachat name is shown: always bare, "alice", never "alice.kachat" (owner, 2026-11-26:
/// the ending is never shown, and the Show .kachat Endings switch is gone). Display only: typing,
/// copying and anything sent keep working with either form (the codec strips the ending).
enum KachatNameLabel {
    static func display(_ name: String) -> String { name }
}

/// A value read from UserDefaults once and kept until any UserDefaults write in the app
/// (`UserDefaults.didChangeNotification`) or `invalidate()`, for settings read on every row
/// draw (audit 2026-11-24 #28). Safe from any thread.
final class DefaultsBackedCache<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?
    /// Bumped by `invalidate`, so a read that raced a write doesn't keep the old value.
    private var generation = 0
    private let read: () -> Value
    private var observer: NSObjectProtocol?

    init(read: @escaping () -> Value) {
        self.read = read
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.invalidate()
        }
    }

    var value: Value {
        lock.lock()
        if let stored {
            lock.unlock()
            return stored
        }
        let started = generation
        lock.unlock()
        // read outside the lock: a defaults read never waits on our invalidation
        let fresh = read()
        lock.lock()
        if generation == started { stored = fresh }
        lock.unlock()
        return fresh
    }

    func invalidate() {
        lock.lock()
        stored = nil
        generation &+= 1
        lock.unlock()
    }
}

// MARK: - Settings Models

/// What KaPosts' Tip sends (KaPosts Settings > Tip In; from KaPost, 2026-11-21).
enum KaPostsTipAsset: String, Codable, CaseIterable {
    case kaspa
    case kusdt
}

struct AppSettings: Codable {
    var messageRetention: MessageRetention
    var networkType: NetworkType
    var notificationMode: NotificationMode
    var notificationPermissionRequested: Bool
    var incomingNotificationSoundEnabled: Bool
    var incomingNotificationVibrationEnabled: Bool
    /// Settings > Notifications > "Address Activity" (default ON): local notifications when
    /// any of the wallet's own NON-chatting addresses (the spending chain, Manage Addresses)
    /// receives Kaspa from an external source. Gates both the live
    /// UTXO-subscription path and the foreground catch-up diff (see AddressActivityNotifier).
    var addressActivityNotificationsEnabled: Bool
    /// Notifications > KaPosts: per-event-type gates for KaPosts notification pings (all
    /// default ON), mapped from the notifications API's `contentType` / `voteType` fields via
    /// `shouldNotifyKaPostsAction` - a disabled type is silently skipped, never queued.
    var kaPostsNotifyLikes: Bool
    var kaPostsNotifyReposts: Bool
    var kaPostsNotifyFollows: Bool
    var kaPostsNotifyDislikes: Bool
    var kaPostsNotifyComments: Bool
    var kaPostsNotifyMentions: Bool
    var showFeeEstimate: Bool
    /// KaPosts > Settings: the tip a tap on "Tip" sends at once, in sompi. nil = ask every time.
    var kaPostsDefaultTipSompi: UInt64?
    /// The same default tip set in a currency instead (KaPosts > Settings, the unit tapped from
    /// KAS to the currency): each tip sends what this is worth in KAS at the price of the moment.
    /// Only one of this and `kaPostsDefaultTipSompi` is set.
    var kaPostsDefaultTipFiat: Double?
    /// The currency `kaPostsDefaultTipFiat` is in (the app's currency when it was set).
    var kaPostsDefaultTipFiatCurrency: AppCurrency?
    /// KaPosts > Settings > Tip In: what a tap on Tip sends. nil = ask each time (Kaspa or kUSDT),
    /// except that an instant tip amount (always Kaspa) makes it Kaspa; see `kaPostsTipAssetInUse`.
    var kaPostsTipAsset: KaPostsTipAsset?
    /// KaPosts > Settings > Cool down before post: every KaPosts action (post, comment, like,
    /// repost, vote, edit, delete) waits 5 seconds with an Undo before it goes on chain. Off by
    /// default, as in KaPost.
    var kaPostsCooldownEnabled: Bool
    /// Optional (unlike most fields here) - this struct has no custom `init(from:)`, so a newly
    /// added *required* field would fail this whole struct's decode for anyone with a
    /// pre-existing settings blob saved before it existed, silently resetting every other setting
    /// back to `.default` (see `AppSettings.load()`'s `try?`). Nil/wrong-count means "never
    /// customized" - read via `effectiveQuickReactionEmojis`, never this raw property directly.
    var quickReactionEmojis: [String]?

    // Customization
    var appearance: AppAppearance
    var language: AppLanguage
    var currency: AppCurrency

    // Security
    var biometricSeedPhraseEnabled: Bool
    var biometricAccountLoginEnabled: Bool
    /// Gates the "Export" button on a spending address's own screen (Manage Addresses > tap an
    /// address) - separate from `biometricSeedPhraseEnabled` since revealing one address's own
    /// derived key is lower-stakes than the wallet's whole seed phrase, but still sensitive
    /// enough that some users will want it gated independently rather than always tied 1:1 to
    /// the seed-phrase toggle.
    var biometricSpendingKeyEnabled: Bool

    // Diagnostics
    /// Settings > Advanced > Diagnostics > "Verbose API Logging" (default OFF): restores the per-request
    /// [KasiaAPI] success log lines (full URL, connection kind, IP, timing breakdown). While
    /// off, the API client only logs failures and slow requests plus a once-a-minute rollup.
    /// The unified logging system rate-limits and eventually quarantines processes that log
    /// too much, which was silencing the log lines that actually matter (see KasiaAPIClient's
    /// APIRequestLogGate).
    var verboseAPILogging: Bool

    // Connection settings
    var indexerURL: String
    var pushIndexerURL: String
    /// Where `.kachat` names and profiles are read (Settings > Advanced > Connection Settings >
    /// Domains). Its own field so anyone can run the names indexer themselves without also moving
    /// their chats. Starts as the same KaChat indexer as `indexerURL`; settings saved before the
    /// field existed take whatever `indexerURL` held then, which is where names were read from.
    var kachatNamesIndexerURL: String
    /// KaPosts, Public Chats and post translation run on KaChat's own indexer, so they follow
    /// `indexerURL` (empty on testnet, where they are off). KaPost has a field for each.
    var kaPostIndexerURL: String { indexerURL }
    var publicChatIndexerURL: String { indexerURL }
    var translationServiceURL: String { indexerURL }

    var kaspaRestAPIURL: String
    /// Trestly's API (kusdt-open's coordinator): where kUSDT balances are looked up
    /// (`/tokens?owner=`), each answer checked on the node. Buying and swapping happen on
    /// Trestly's site (`trestlySiteURL`).
    var trestlyAPIURL: String
    /// Trestly's site, opened inside KaChat to swap stablecoins (Connection Settings > Trestly).
    var trestlySiteURL: String
    var kaspaExplorer: KaspaExplorer
    /// A user-pinned "host:port" gRPC node - when non-blank, NodePoolService stops discovery
    /// (DNS seeds/peer-gossip/scoring) entirely and only ever connects to this address,
    /// Kaspium-style. Empty string = disabled (normal pool discovery). See
    /// NodeRegistry.setTrustedNode.
    var trustedNodeAddress: String

    /// User-saved node addresses for quick copy/paste into `trustedNodeAddress` above -
    /// purely a convenience list, never itself read by the node pool.
    var savedNodeAddresses: [SavedNodeAddress]

    /// The connection settings of the network NOT in use, kept while it is switched away from
    /// (keyed by `NetworkType.rawValue`). The fields above always hold the active network's
    /// values; `switchNetwork(to:)` swaps them. Absent on older blobs - a network never used
    /// starts from `ConnectionProfile.defaults(for:)`.
    var connectionProfiles: [String: ConnectionProfile] = [:]

    // gRPC endpoint pool settings
    var grpcEndpointPool: [GrpcEndpoint]
    var discoverNewPeers: Bool           // Enable peer discovery from hot pool nodes
    var grpcPoolNetworkType: NetworkType?
    var lastPoolPersistDate: Date?       // Track when pool was last saved

    // Default URLs per network
    static let defaultIndexerURL = "https://indexer.kachat.app"
    /// KaPosts, Public Chats and translation: the same indexer (see `kaPostIndexerURL`).
    static let defaultKaPostIndexerURL = defaultIndexerURL
    static let defaultPublicChatIndexerURL = defaultIndexerURL
    static let defaultTranslationServiceURL = defaultIndexerURL
    /// Testnet has no default indexer: its chat, push and `.kachat` names fields start blank
    /// (every indexer and push call is skipped then) until someone enters a server.
    static let defaultTestnetIndexerURL = ""
    /// The retired testnet-10 default, cleared by `replacingRetiredDefaultIndexer` (2026-10-28).
    static let legacyDefaultTestnetIndexerURL = "https://tnkachat.duckdns.org:7443"
    /// Retired default - `indexer.kasia.fyi` doesn't run the group-chat REST endpoints
    /// (`/group-messages/...`, `/group-control/...`). See `AppSettings.load()`'s one-time migration.
    static let legacyDefaultIndexerURL = "https://indexer.kasia.fyi"
    /// The community `indexer.kasia.wtf`, default before KaChat ran its own indexer. Swept in
    /// `SettingsViewModel.load()` like kasia.fyi.
    static let legacyDefaultIndexerURLKasiaWtf = "https://indexer.kasia.wtf"
    /// KaChat's own indexer under its DuckDNS name, the default until it moved to
    /// `indexer.kachat.app` (2026-10-28). Moved forward by `replacingRetiredDefaultIndexer`.
    static let legacyDefaultIndexerURLDuckDNS = "https://kachat.duckdns.org"
    /// Our own push service (chat and group push - see PUSH_NOTIFICATIONS.md), on the same host
    /// as the indexer.
    static let defaultPushIndexerURL = "https://indexer.kachat.app"

    /// An indexer, push or `.kachat` names URL still on a retired DuckDNS default moves on: the
    /// mainnet one to the current default, the testnet one to blank (testnet has no default).
    /// Anything else, a custom server included, is kept as it is.
    static func replacingRetiredDefaultIndexer(_ url: String) -> String {
        var trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return url }
        if !trimmed.contains("://") { trimmed = "https://" + trimmed }
        switch trimmed {
        case legacyDefaultIndexerURLDuckDNS: return defaultIndexerURL
        case legacyDefaultTestnetIndexerURL: return defaultTestnetIndexerURL
        default: return url
        }
    }
    static let defaultKaspaMainnetURL = "https://api.kaspa.org"
    /// Testnet means testnet-10: it carries the Toccata covenants (`.kachat` names test there)
    /// and is where the node pool's testnet DNS seeds (port 16210) already point.
    static let defaultKaspaTestnetURL = "https://api-tn10.kaspa.org"
    /// The previous testnet default, testnet-11 (retired - the API answers 503). Migrated forward
    /// to `defaultKaspaTestnetURL` when settings decode.
    static let legacyDefaultKaspaTestnetURL = "https://api-tn11.kaspa.org"
    /// KaChat ships pinned to this node out of the box, rather than defaulting to full
    /// seed/DNS/peer-gossip discovery - the "Use Default" button in Connection Settings resets
    /// back to this same address after a user has typed something else. This is Kaspium's own
    /// default again (owner's call, 2026-11-21: Kaspium moved back to it). Checked that day: a
    /// valid Let's Encrypt certificate over HTTP/2, and a live GetInfo / GetCurrentNetwork
    /// answered "mainnet", kaspad 2.1.0, synced, UTXO index on - TLS-secured, hence the
    /// `grpcs://` scheme (see Endpoint.secure/Endpoint(url:)).
    static let defaultTrustedNodeAddress = "grpcs://node.kaspium.io"
    /// Testnet-10's default (owner, 2026-12-14): a public kaspa.stream node over wRPC, as kaspa.stream's resolvers hand
    /// out. Checked that day: synced, UTXO index on, kaspad 2.1.0, network testnet-10. Before it, testnet scanned.
    static let defaultTestnetNodeAddress = "wss://alpha-10.kaspa.stream/kaspa/testnet-10/wrpc/json"

    /// The network's default node: what "Default (Recommended)" picks in Connection Settings.
    static func defaultNodeAddress(for network: NetworkType) -> String {
        network == .mainnet ? defaultTrustedNodeAddress : defaultTestnetNodeAddress
    }
    /// Earlier defaults, moved to `defaultTrustedNodeAddress` when settings decode: toccata.kaspium.io
    /// (Kaspium's stopgap while node.kaspium.io's certificate had expired) no longer answers.
    static let legacyDefaultTrustedNodeAddresses: Set<String> = ["grpcs://toccata.kaspium.io"]

    /// A retired default node becomes today's; anything the person typed is kept.
    static func replacingRetiredDefaultNode(_ address: String) -> String {
        legacyDefaultTrustedNodeAddresses.contains(address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            ? defaultTrustedNodeAddress : address
    }

    /// Trestly's own deployments (kusdt-open `wallet/extension/src/config/defaults.ts`).
    static func defaultTrestlyAPIURL(for network: NetworkType) -> String {
        network == .mainnet ? "https://api.trestly.io/api/v1" : "https://testnet.trestly.io/api/v1"
    }

    static func defaultTrestlySiteURL(for network: NetworkType) -> String {
        network == .mainnet ? "https://trestly.io" : "https://testnet.trestly.io"
    }

    /// Fixed tapback-style default set - matches Android's `QUICK_REACTION_EMOJIS`'s default.
    static let defaultQuickReactionEmojis = ["👍", "❤️", "😂", "😮", "😢", "🙏"]

    /// Per-event-type gate for KaPosts notification pings, keyed off the notifications API's
    /// fields: `contentType` is "vote" (with `voteType` "upvote"/"downvote"), "reply", "quote"
    /// (reposts, quotes with text included), "follow" or "mention". Unknown kinds always notify
    /// rather than silently vanishing behind a toggle that doesn't name them.
    func shouldNotifyKaPostsAction(contentType: String?, voteType: String?) -> Bool {
        switch contentType {
        case "vote": return voteType == "downvote" ? kaPostsNotifyDislikes : kaPostsNotifyLikes
        case "reply": return kaPostsNotifyComments
        case "quote": return kaPostsNotifyReposts
        case "follow": return kaPostsNotifyFollows
        case "mention": return kaPostsNotifyMentions
        default: return true
        }
    }

    /// What a tap on Tip sends: the Tip In choice, or Kaspa when an instant tip amount is set
    /// (those are always Kaspa); nil = ask each time.
    var kaPostsTipAssetInUse: KaPostsTipAsset? {
        if let kaPostsTipAsset { return kaPostsTipAsset }
        if (kaPostsDefaultTipSompi ?? 0) > 0 || (kaPostsDefaultTipFiat ?? 0) > 0 { return .kaspa }
        return nil
    }

    /// What the double-tap quick-reaction bar should actually show - falls back to the default
    /// set if never customized, or if a customization somehow ended up with the wrong count
    /// (the settings UI only ever writes exactly 6, but this stays defensive against any other
    /// path that might not).
    var effectiveQuickReactionEmojis: [String] {
        guard let quickReactionEmojis, quickReactionEmojis.count == 6 else {
            return AppSettings.defaultQuickReactionEmojis
        }
        return quickReactionEmojis
    }

    /// The active network's connection settings, as one value.
    var currentConnectionProfile: ConnectionProfile {
        ConnectionProfile(
            indexerURL: indexerURL,
            pushIndexerURL: pushIndexerURL,
            kachatNamesIndexerURL: kachatNamesIndexerURL,
            kaspaRestAPIURL: kaspaRestAPIURL,
            trustedNodeAddress: trustedNodeAddress,
            savedNodeAddresses: savedNodeAddresses,
            trestlyAPIURL: trestlyAPIURL,
            trestlySiteURL: trestlySiteURL
        )
    }

    /// Mainnet <-> testnet. The current network's connection settings are kept aside, the other
    /// network's come back (or its defaults, the first time), so each network remembers its own
    /// indexers, node and explorer. The wallet address follows at the next launch (see
    /// `WalletManager.walletOnCurrentNetwork`).
    mutating func switchNetwork(to network: NetworkType) {
        guard network != networkType else { return }
        connectionProfiles[networkType.rawValue] = currentConnectionProfile
        let next = connectionProfiles[network.rawValue] ?? .defaults(for: network)
        indexerURL = next.indexerURL
        pushIndexerURL = next.pushIndexerURL
        kachatNamesIndexerURL = next.kachatNamesIndexerURL
        kaspaRestAPIURL = next.kaspaRestAPIURL
        trustedNodeAddress = next.trustedNodeAddress
        // testnet kept from before it had a default node (scanning): the default, once (owner, 2026-12-14)
        let tn10DefaultKey = "kachat_tn10_default_node_v1"
        if network == .testnet, trustedNodeAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !UserDefaults.standard.bool(forKey: tn10DefaultKey) {
            trustedNodeAddress = Self.defaultTestnetNodeAddress
        }
        if network == .testnet { UserDefaults.standard.set(true, forKey: tn10DefaultKey) }
        savedNodeAddresses = next.savedNodeAddresses
        trestlyAPIURL = next.trestlyAPIURL ?? Self.defaultTrestlyAPIURL(for: network)
        trestlySiteURL = next.trestlySiteURL ?? Self.defaultTrestlySiteURL(for: network)
        networkType = network
    }

    static func defaultKaspaRestURL(for network: NetworkType) -> String {
        network == .mainnet ? defaultKaspaMainnetURL : defaultKaspaTestnetURL
    }

    static var `default`: AppSettings {
        AppSettings(
            messageRetention: .forever,
            networkType: .mainnet,
            notificationMode: .remotePush,
            notificationPermissionRequested: false,
            incomingNotificationSoundEnabled: true,
            incomingNotificationVibrationEnabled: true,
            addressActivityNotificationsEnabled: true,
            showFeeEstimate: true,
            quickReactionEmojis: defaultQuickReactionEmojis,
            appearance: .system,
            language: .system,
            currency: .usDollar,
            biometricSeedPhraseEnabled: true,
            // Asked when signing back in to a saved account: off by default, so a phone with no
            // passcode can still get in (owner's call, 2026-11-05). Users can turn it on. Seed words,
            // private keys and sends still need the phone's lock.
            biometricAccountLoginEnabled: false,
            biometricSpendingKeyEnabled: true,
            indexerURL: defaultIndexerURL,
            pushIndexerURL: defaultPushIndexerURL,
            kachatNamesIndexerURL: defaultIndexerURL,
            kaspaRestAPIURL: defaultKaspaMainnetURL,
            kaspaExplorer: .default,
            trustedNodeAddress: defaultTrustedNodeAddress,
            savedNodeAddresses: [],
            grpcEndpointPool: [],
            discoverNewPeers: true,
            grpcPoolNetworkType: nil,
            lastPoolPersistDate: nil
        )
    }

    enum CodingKeys: String, CodingKey {
        case messageRetention
        case networkType
        case notificationMode
        case notificationPermissionRequested
        case incomingNotificationSoundEnabled
        case incomingNotificationVibrationEnabled
        case addressActivityNotificationsEnabled
        case kaPostsNotifyLikes
        case kaPostsNotifyReposts
        case kaPostsNotifyFollows
        case kaPostsNotifyDislikes
        case kaPostsNotifyComments
        case kaPostsNotifyMentions
        case showFeeEstimate
        case kaPostsDefaultTipSompi
        case kaPostsDefaultTipFiat
        case kaPostsDefaultTipFiatCurrency
        case kaPostsTipAsset
        /// KaPost's name for it since 2026-11-18, when the cooldown went off by default: a value
        /// saved under the old name ("kaPostsCooldownEnabled", mostly the old default of on) is
        /// ignored.
        case kaPostsCooldownEnabled = "kaPostsCooldownOn"
        case quickReactionEmojis
        case appearance
        case language
        case currency
        case biometricSeedPhraseEnabled
        case biometricAccountLoginEnabled
        case biometricSpendingKeyEnabled
        case verboseAPILogging
        case indexerURL
        case pushIndexerURL
        case kachatNamesIndexerURL
        case kaspaRestAPIURL
        case trestlyAPIURL
        case trestlySiteURL
        case kaspaExplorer
        case trustedNodeAddress
        case savedNodeAddresses
        case connectionProfiles
        case grpcEndpointPool
        case discoverNewPeers
        case grpcPoolNetworkType
        case lastPoolPersistDate
        // Legacy keys for migration
        case customIndexerURL
        case wrpcEndpointPool  // Legacy, ignored on load
        case autoRefreshWrpcPool  // Legacy, ignored on load
        case autoRefreshGrpcPool  // Legacy, migrate to discoverNewPeers
        case preferGrpc  // Legacy, ignored on load
        case notificationsEnabled  // Legacy, migrate to notificationMode
        case backgroundFetchEnabled  // Legacy, migrate to notificationMode
        case pushNotificationsEnabled  // Legacy, migrate to notificationMode
    }

    init(
        messageRetention: MessageRetention,
        networkType: NetworkType,
        notificationMode: NotificationMode,
        notificationPermissionRequested: Bool = false,
        incomingNotificationSoundEnabled: Bool = true,
        incomingNotificationVibrationEnabled: Bool = true,
        addressActivityNotificationsEnabled: Bool = true,
        kaPostsNotifyLikes: Bool = true,
        kaPostsNotifyReposts: Bool = true,
        kaPostsNotifyFollows: Bool = true,
        kaPostsNotifyDislikes: Bool = true,
        kaPostsNotifyComments: Bool = true,
        kaPostsNotifyMentions: Bool = true,
        showFeeEstimate: Bool = true,
        kaPostsDefaultTipSompi: UInt64? = nil,
        kaPostsDefaultTipFiat: Double? = nil,
        kaPostsDefaultTipFiatCurrency: AppCurrency? = nil,
        kaPostsTipAsset: KaPostsTipAsset? = nil,
        kaPostsCooldownEnabled: Bool = false,
        quickReactionEmojis: [String]? = nil,
        appearance: AppAppearance = .system,
        language: AppLanguage = .system,
        currency: AppCurrency = .usDollar,
        biometricSeedPhraseEnabled: Bool = true,
        biometricAccountLoginEnabled: Bool = false,
        biometricSpendingKeyEnabled: Bool = true,
        verboseAPILogging: Bool = false,
        indexerURL: String,
        pushIndexerURL: String,
        kachatNamesIndexerURL: String? = nil,
        kaspaRestAPIURL: String,
        trestlyAPIURL: String? = nil,
        trestlySiteURL: String? = nil,
        kaspaExplorer: KaspaExplorer = .default,
        trustedNodeAddress: String = AppSettings.defaultTrustedNodeAddress,
        savedNodeAddresses: [SavedNodeAddress] = [],
        grpcEndpointPool: [GrpcEndpoint] = [],
        discoverNewPeers: Bool = true,
        grpcPoolNetworkType: NetworkType? = nil,
        lastPoolPersistDate: Date? = nil
    ) {
        self.messageRetention = messageRetention
        self.networkType = networkType
        self.notificationMode = notificationMode
        self.notificationPermissionRequested = notificationPermissionRequested
        self.incomingNotificationSoundEnabled = incomingNotificationSoundEnabled
        self.incomingNotificationVibrationEnabled = incomingNotificationVibrationEnabled
        self.addressActivityNotificationsEnabled = addressActivityNotificationsEnabled
        self.kaPostsNotifyLikes = kaPostsNotifyLikes
        self.kaPostsNotifyReposts = kaPostsNotifyReposts
        self.kaPostsNotifyFollows = kaPostsNotifyFollows
        self.kaPostsNotifyDislikes = kaPostsNotifyDislikes
        self.kaPostsNotifyComments = kaPostsNotifyComments
        self.kaPostsNotifyMentions = kaPostsNotifyMentions
        self.showFeeEstimate = showFeeEstimate
        self.kaPostsDefaultTipSompi = kaPostsDefaultTipSompi
        self.kaPostsDefaultTipFiat = kaPostsDefaultTipFiat
        self.kaPostsDefaultTipFiatCurrency = kaPostsDefaultTipFiatCurrency
        self.kaPostsTipAsset = kaPostsTipAsset
        self.kaPostsCooldownEnabled = kaPostsCooldownEnabled
        self.quickReactionEmojis = quickReactionEmojis
        self.appearance = appearance
        self.language = language
        self.currency = currency
        self.biometricSeedPhraseEnabled = biometricSeedPhraseEnabled
        self.biometricAccountLoginEnabled = biometricAccountLoginEnabled
        self.biometricSpendingKeyEnabled = biometricSpendingKeyEnabled
        self.verboseAPILogging = verboseAPILogging
        self.indexerURL = indexerURL
        self.pushIndexerURL = pushIndexerURL
        self.kachatNamesIndexerURL = kachatNamesIndexerURL ?? indexerURL
        self.kaspaRestAPIURL = kaspaRestAPIURL
        self.trestlyAPIURL = trestlyAPIURL ?? Self.defaultTrestlyAPIURL(for: networkType)
        self.trestlySiteURL = trestlySiteURL ?? Self.defaultTrestlySiteURL(for: networkType)
        self.kaspaExplorer = kaspaExplorer
        self.trustedNodeAddress = trustedNodeAddress
        self.savedNodeAddresses = savedNodeAddresses
        self.grpcEndpointPool = grpcEndpointPool
        self.discoverNewPeers = discoverNewPeers
        self.grpcPoolNetworkType = grpcPoolNetworkType
        self.lastPoolPersistDate = lastPoolPersistDate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        messageRetention = try container.decodeIfPresent(MessageRetention.self, forKey: .messageRetention) ?? .forever
        // Settings > Advanced > Testnet (5.2) makes testnet selectable again; it had
        // been forced to mainnet since August 2026.
        networkType = try container.decodeIfPresent(NetworkType.self, forKey: .networkType) ?? .mainnet
        if let storedModeRaw = try container.decodeIfPresent(String.self, forKey: .notificationMode) {
            switch storedModeRaw {
            case NotificationMode.disabled.rawValue:
                notificationMode = .disabled
            case NotificationMode.remotePush.rawValue, "localBackgroundFetch":
                notificationMode = .remotePush
            default:
                notificationMode = .remotePush
            }
        } else {
            let legacyNotifications = try container.decodeIfPresent(Bool.self, forKey: .notificationsEnabled) ?? true
            let legacyBackgroundFetch = try container.decodeIfPresent(Bool.self, forKey: .backgroundFetchEnabled) ?? false
            let legacyPush = try container.decodeIfPresent(Bool.self, forKey: .pushNotificationsEnabled) ?? false

            if legacyPush {
                notificationMode = .remotePush
            } else if legacyBackgroundFetch || legacyNotifications {
                notificationMode = .remotePush
            } else {
                notificationMode = .disabled
            }
        }
        notificationPermissionRequested = try container.decodeIfPresent(Bool.self, forKey: .notificationPermissionRequested) ?? false
        incomingNotificationSoundEnabled = try container.decodeIfPresent(Bool.self, forKey: .incomingNotificationSoundEnabled) ?? true
        incomingNotificationVibrationEnabled = try container.decodeIfPresent(Bool.self, forKey: .incomingNotificationVibrationEnabled) ?? true
        // Defaults ON, and an older settings file with no such key decodes as ON - a switch
        // appearing for the first time must not silently mute anything.
        addressActivityNotificationsEnabled = try container.decodeIfPresent(Bool.self, forKey: .addressActivityNotificationsEnabled) ?? true
        // The KaPosts fields: a missing or no longer decodable value falls back to its default,
        // rather than failing the whole decode.
        kaPostsNotifyLikes = (try? container.decodeIfPresent(Bool.self, forKey: .kaPostsNotifyLikes)) ?? true
        kaPostsNotifyReposts = (try? container.decodeIfPresent(Bool.self, forKey: .kaPostsNotifyReposts)) ?? true
        kaPostsNotifyFollows = (try? container.decodeIfPresent(Bool.self, forKey: .kaPostsNotifyFollows)) ?? true
        kaPostsNotifyDislikes = (try? container.decodeIfPresent(Bool.self, forKey: .kaPostsNotifyDislikes)) ?? true
        kaPostsNotifyComments = (try? container.decodeIfPresent(Bool.self, forKey: .kaPostsNotifyComments)) ?? true
        kaPostsNotifyMentions = (try? container.decodeIfPresent(Bool.self, forKey: .kaPostsNotifyMentions)) ?? true
        showFeeEstimate = try container.decodeIfPresent(Bool.self, forKey: .showFeeEstimate) ?? true
        kaPostsDefaultTipSompi = (try? container.decodeIfPresent(UInt64.self, forKey: .kaPostsDefaultTipSompi)) ?? nil
        kaPostsDefaultTipFiat = (try? container.decodeIfPresent(Double.self, forKey: .kaPostsDefaultTipFiat)) ?? nil
        kaPostsDefaultTipFiatCurrency = (try? container.decodeIfPresent(AppCurrency.self, forKey: .kaPostsDefaultTipFiatCurrency)) ?? nil
        kaPostsTipAsset = (try? container.decodeIfPresent(KaPostsTipAsset.self, forKey: .kaPostsTipAsset)) ?? nil
        kaPostsCooldownEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .kaPostsCooldownEnabled)) ?? false
        quickReactionEmojis = try container.decodeIfPresent([String].self, forKey: .quickReactionEmojis)
        appearance = (try? container.decodeIfPresent(AppAppearance.self, forKey: .appearance)) ?? .system
        language = try container.decodeIfPresent(AppLanguage.self, forKey: .language) ?? .system
        currency = try container.decodeIfPresent(AppCurrency.self, forKey: .currency) ?? .usDollar
        biometricSeedPhraseEnabled = try container.decodeIfPresent(Bool.self, forKey: .biometricSeedPhraseEnabled) ?? true
        biometricAccountLoginEnabled = try container.decodeIfPresent(Bool.self, forKey: .biometricAccountLoginEnabled) ?? false
        biometricSpendingKeyEnabled = try container.decodeIfPresent(Bool.self, forKey: .biometricSpendingKeyEnabled) ?? true
        verboseAPILogging = try container.decodeIfPresent(Bool.self, forKey: .verboseAPILogging) ?? false

        // Handle migration from old settings
        if let customIndexer = try container.decodeIfPresent(String.self, forKey: .customIndexerURL), !customIndexer.isEmpty {
            indexerURL = customIndexer
        } else {
            indexerURL = try container.decodeIfPresent(String.self, forKey: .indexerURL) ?? AppSettings.defaultIndexerURL
        }
        if let customPushIndexer = try container.decodeIfPresent(String.self, forKey: .pushIndexerURL),
           !customPushIndexer.isEmpty,
           customPushIndexer != "https://indexer.kasia.wtf" {
            // Stored custom URLs are honored; the superseded kasia.wtf default migrates
            // forward to our own push service.
            pushIndexerURL = customPushIndexer
        } else {
            pushIndexerURL = AppSettings.defaultPushIndexerURL
        }

        // A `knsBaseURL` in an older blob is ignored: K reads no .kas names (2026-11-23).
        kaspaRestAPIURL = try container.decodeIfPresent(String.self, forKey: .kaspaRestAPIURL) ?? AppSettings.defaultKaspaRestURL(for: networkType)
        // blank or missing (settings from before kUSDT): this network's default
        let storedTrestly = (try container.decodeIfPresent(String.self, forKey: .trestlyAPIURL) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        trestlyAPIURL = storedTrestly.isEmpty ? AppSettings.defaultTrestlyAPIURL(for: networkType) : storedTrestly
        let storedSite = (try container.decodeIfPresent(String.self, forKey: .trestlySiteURL) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        trestlySiteURL = storedSite.isEmpty ? AppSettings.defaultTrestlySiteURL(for: networkType) : storedSite
        connectionProfiles = try container.decodeIfPresent([String: ConnectionProfile].self, forKey: .connectionProfiles) ?? [:]
        // Testnet moved from the retired testnet-11 to testnet-10: carry the old default forward,
        // both live and in the stashed testnet profile. A custom URL is left alone.
        if kaspaRestAPIURL == AppSettings.legacyDefaultKaspaTestnetURL {
            kaspaRestAPIURL = AppSettings.defaultKaspaTestnetURL
        }
        if connectionProfiles[NetworkType.testnet.rawValue]?.kaspaRestAPIURL == AppSettings.legacyDefaultKaspaTestnetURL {
            connectionProfiles[NetworkType.testnet.rawValue]?.kaspaRestAPIURL = AppSettings.defaultKaspaTestnetURL
        }
        if networkType == .testnet {
            // The mainnet migrations above substitute mainnet hosts for a blank; on testnet a
            // blank stays blank (no testnet indexer by default). Custom URLs are kept.
            indexerURL = try container.decodeIfPresent(String.self, forKey: .indexerURL) ?? ""
            pushIndexerURL = try container.decodeIfPresent(String.self, forKey: .pushIndexerURL) ?? ""
        }
        // Absent before it had its own field: names were read from the message indexer, so they
        // stay there. Blank means the same.
        let storedNamesIndexer = try container.decodeIfPresent(String.self, forKey: .kachatNamesIndexerURL) ?? ""
        kachatNamesIndexerURL = storedNamesIndexer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? indexerURL : storedNamesIndexer
        // The mainnet default moved from kachat.duckdns.org to indexer.kachat.app, and the
        // testnet default (tnkachat.duckdns.org) was retired: carry the old defaults forward (the
        // stashed profiles do the same as they decode). Custom URLs are kept.
        indexerURL = AppSettings.replacingRetiredDefaultIndexer(indexerURL)
        pushIndexerURL = AppSettings.replacingRetiredDefaultIndexer(pushIndexerURL)
        kachatNamesIndexerURL = AppSettings.replacingRetiredDefaultIndexer(kachatNamesIndexerURL)
        kaspaExplorer = try container.decodeIfPresent(KaspaExplorer.self, forKey: .kaspaExplorer) ?? .default
        trustedNodeAddress = AppSettings.replacingRetiredDefaultNode(
            try container.decodeIfPresent(String.self, forKey: .trustedNodeAddress) ?? AppSettings.defaultTrustedNodeAddress)
        savedNodeAddresses = try container.decodeIfPresent([SavedNodeAddress].self, forKey: .savedNodeAddresses) ?? []

        // gRPC pool settings
        grpcEndpointPool = try container.decodeIfPresent([GrpcEndpoint].self, forKey: .grpcEndpointPool) ?? []
        grpcPoolNetworkType = try container.decodeIfPresent(NetworkType.self, forKey: .grpcPoolNetworkType)
        lastPoolPersistDate = try container.decodeIfPresent(Date.self, forKey: .lastPoolPersistDate)

        // Migrate from legacy autoRefreshGrpcPool to discoverNewPeers
        if let newValue = try container.decodeIfPresent(Bool.self, forKey: .discoverNewPeers) {
            discoverNewPeers = newValue
        } else if let legacyValue = try container.decodeIfPresent(Bool.self, forKey: .autoRefreshGrpcPool) {
            discoverNewPeers = legacyValue
        } else {
            discoverNewPeers = true
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(messageRetention, forKey: .messageRetention)
        try container.encode(networkType, forKey: .networkType)
        try container.encode(notificationMode, forKey: .notificationMode)
        try container.encode(notificationPermissionRequested, forKey: .notificationPermissionRequested)
        try container.encode(incomingNotificationSoundEnabled, forKey: .incomingNotificationSoundEnabled)
        try container.encode(incomingNotificationVibrationEnabled, forKey: .incomingNotificationVibrationEnabled)
        try container.encode(addressActivityNotificationsEnabled, forKey: .addressActivityNotificationsEnabled)
        try container.encode(kaPostsNotifyLikes, forKey: .kaPostsNotifyLikes)
        try container.encode(kaPostsNotifyReposts, forKey: .kaPostsNotifyReposts)
        try container.encode(kaPostsNotifyFollows, forKey: .kaPostsNotifyFollows)
        try container.encode(kaPostsNotifyDislikes, forKey: .kaPostsNotifyDislikes)
        try container.encode(kaPostsNotifyComments, forKey: .kaPostsNotifyComments)
        try container.encode(kaPostsNotifyMentions, forKey: .kaPostsNotifyMentions)
        try container.encode(showFeeEstimate, forKey: .showFeeEstimate)
        try container.encodeIfPresent(kaPostsDefaultTipSompi, forKey: .kaPostsDefaultTipSompi)
        try container.encodeIfPresent(kaPostsDefaultTipFiat, forKey: .kaPostsDefaultTipFiat)
        try container.encodeIfPresent(kaPostsDefaultTipFiatCurrency, forKey: .kaPostsDefaultTipFiatCurrency)
        try container.encodeIfPresent(kaPostsTipAsset, forKey: .kaPostsTipAsset)
        try container.encode(kaPostsCooldownEnabled, forKey: .kaPostsCooldownEnabled)
        try container.encodeIfPresent(quickReactionEmojis, forKey: .quickReactionEmojis)
        try container.encode(appearance, forKey: .appearance)
        try container.encode(language, forKey: .language)
        try container.encode(currency, forKey: .currency)
        try container.encode(biometricSeedPhraseEnabled, forKey: .biometricSeedPhraseEnabled)
        try container.encode(biometricAccountLoginEnabled, forKey: .biometricAccountLoginEnabled)
        try container.encode(biometricSpendingKeyEnabled, forKey: .biometricSpendingKeyEnabled)
        try container.encode(verboseAPILogging, forKey: .verboseAPILogging)
        try container.encode(indexerURL, forKey: .indexerURL)
        try container.encode(pushIndexerURL, forKey: .pushIndexerURL)
        try container.encode(kachatNamesIndexerURL, forKey: .kachatNamesIndexerURL)
        try container.encode(kaspaRestAPIURL, forKey: .kaspaRestAPIURL)
        try container.encode(trestlyAPIURL, forKey: .trestlyAPIURL)
        try container.encode(trestlySiteURL, forKey: .trestlySiteURL)
        try container.encode(kaspaExplorer, forKey: .kaspaExplorer)
        try container.encode(trustedNodeAddress, forKey: .trustedNodeAddress)
        try container.encode(savedNodeAddresses, forKey: .savedNodeAddresses)
        try container.encode(connectionProfiles, forKey: .connectionProfiles)
        try container.encode(grpcEndpointPool, forKey: .grpcEndpointPool)
        try container.encode(discoverNewPeers, forKey: .discoverNewPeers)
        try container.encodeIfPresent(grpcPoolNetworkType, forKey: .grpcPoolNetworkType)
        try container.encodeIfPresent(lastPoolPersistDate, forKey: .lastPoolPersistDate)
    }

    var defaultIncomingNotificationMode: ContactNotificationMode {
        incomingNotificationSoundEnabled ? .sound : .noSound
    }

    func effectiveIncomingNotificationMode(for contact: Contact?) -> ContactNotificationMode {
        guard notificationMode != .disabled else { return .off }
        return contact?.notificationModeOverride ?? defaultIncomingNotificationMode
    }

    func shouldDeliverIncomingNotification(for contact: Contact?) -> Bool {
        effectiveIncomingNotificationMode(for: contact) != .off
    }

    func shouldPlayIncomingNotificationSound(for contact: Contact?) -> Bool {
        effectiveIncomingNotificationMode(for: contact) == .sound
    }

    var notificationsEnabled: Bool {
        get { notificationMode != .disabled }
        set { notificationMode = newValue ? .remotePush : .disabled }
    }

}

// MARK: - Error Types

/// A send put off until its coins confirm: it goes out on its own, so it mustn't be sent again
/// (KaPosts' tips, from KaPost).
struct SendDeferredError: LocalizedError {
    static var message: String {
        AppLocalization.string("Waiting for your coins to confirm. It sends on its own in a moment, so don't send it again.")
    }
    var errorDescription: String? { Self.message }
}

enum KasiaError: LocalizedError {
    case walletNotFound
    case invalidSeedPhrase
    case seedPhraseParsingFailed(wordCount: Int)
    case mnemonicValidationFailed(reason: String)
    case invalidAddress
    /// The address belongs to one of the user's own accounts on this device.
    case ownAccountAddress
    case networkError(String)
    case keychainError(String)
    case encryptionError(String)
    case apiError(String)
    case unknownError

    var errorDescription: String? {
        switch self {
        // The fixed sentences are in the app's language. The four wrapped messages keep their
        // English text: send paths match on it ("insufficient funds", "orphan"), and
        // `UserFacingError` translates the known ones when a person reads them.
        case .walletNotFound:
            return AppLocalization.string("Account not found. Please create or import an account.")
        case .invalidSeedPhrase:
            return AppLocalization.string("Invalid words. Please enter 12 or 24 words.")
        case .seedPhraseParsingFailed(let wordCount):
            return String(format: AppLocalization.string("Couldn't read your words. Detected %lld words (expected 12 or 24)."), wordCount)
        case .mnemonicValidationFailed(let reason):
            return String(format: AppLocalization.string("Word check failed: %@"), reason)
        case .invalidAddress:
            return AppLocalization.string("Invalid Kaspa address format.")
        case .ownAccountAddress:
            return AppLocalization.string("That address is one of your own accounts, so it cannot be added as a contact.")
        case .networkError(let message):
            return "Network error: \(message)"
        case .keychainError(let message):
            return "Keychain error: \(message)"
        case .encryptionError(let message):
            return "Encryption error: \(message)"
        case .apiError(let message):
            return "API error: \(message)"
        case .unknownError:
            return AppLocalization.string("An unknown error occurred.")
        }
    }
}

/// What an error says when a person has to read it.
///
/// About forty alerts used to show `error.localizedDescription` as it came: Foundation's
/// `DecodingError` dump when a feed failed to parse, a raw `URLError` string when a backup
/// failed, "Keychain error: -25300". The app's own errors carry sentences already written for
/// the user, so those pass through with their developer prefixes stripped; system and library
/// errors are translated; the raw text still goes to the log for diagnostics.
/// A send a node may have received without ever answering, which the network doesn't have yet. It
/// may still land, so nothing should offer to send it again. The send screen shows "Not confirmed"
/// with this message and only Done (`SendProgressScreen`).
struct SendOutcomeUnknownError: LocalizedError {
    let txId: String
    static var message: String {
        AppLocalization.string("This may have gone through, but the network didn't confirm it. Check your balance before sending again.")
    }
    var errorDescription: String? { Self.message }
}

/// A send built at the swipe would pay more than its Review showed: its coins changed in between
/// (`ChatService.checkFeeAgainstReview`). Nothing was sent; the Review works its fee out again.
struct SendFeeChangedError: LocalizedError {
    let feeSompi: UInt64
    var errorDescription: String? {
        String(format: AppLocalization.string("The network fee is now %@ KAS, more than the Review showed. Nothing was sent: check the new fee and swipe again."),
               locale: AppLocalization.locale, KaspaUnit.plain(feeSompi))
    }
}

enum UserFacingError {
    static func message(for error: Error) -> String {
        if error is CancellationError { return AppLocalization.string("Cancelled.") }
        if let kasia = error as? KasiaError {
            switch kasia {
            case .networkError(let text), .apiError(let text), .keychainError(let text), .encryptionError(let text):
                return text.isEmpty ? kasia.localizedDescription : message(text)
            default:
                return kasia.localizedDescription
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                return AppLocalization.string("No internet connection. Check your connection and try again.")
            case .timedOut:
                return AppLocalization.string("The connection timed out. Check your connection and try again.")
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .badURL, .unsupportedURL:
                return AppLocalization.string("Couldn't reach the server. Check the address in Settings and your connection.")
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected:
                return AppLocalization.string("Couldn't make a secure connection to the server.")
            case .cancelled:
                return AppLocalization.string("Cancelled.")
            default:
                return AppLocalization.string("A network error occurred. Check your connection and try again.")
            }
        }
        if error is DecodingError {
            return AppLocalization.string("The server sent something the app couldn't read. Try again; if it keeps happening, update the app.")
        }
        let typeName = String(describing: type(of: error))
        if typeName.hasPrefix("GRPC") {
            return AppLocalization.string("The Kaspa node returned an error. The app will try another node; try again in a moment.")
        }
        // LocalizedError conformers (the swap client, ...) write their own
        // sentences; anything else gets Foundation's description with any prefix removed.
        let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return message(text)
    }

    /// The same treatment for an error that is already a string.
    static func message(_ text: String) -> String {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["Network error: ", "API error: ", "Keychain error: ", "Encryption error: "] {
            if cleaned.hasPrefix(prefix) { cleaned = String(cleaned.dropFirst(prefix.count)) }
        }
        // a node's own words, with two transaction ids in them (2026-12-17: a payment too cheap for a busy network waited an hour)
        if cleaned.contains("already spent by transaction"), cleaned.contains("mempool") {
            return AppLocalization.string("An earlier payment from this address is still waiting for the network, so it can't pay again yet. Try again later, or pay from another address.")
        }
        if let filled = filledIn(cleaned) { return filled }
        // the app's own common error sentences have translations (an unknown text comes back as is)
        return AppLocalization.string(cleaned.isEmpty ? "Something went wrong. Please try again." : cleaned)
    }

    /// The error sentences built with numbers in them, which can't be keys as they are: matched
    /// here and rebuilt from a format key (audit 2026-12-01 M11). The thrown English stays as it
    /// is, since send paths match on it ("insufficient funds").
    private static func filledIn(_ text: String) -> String? {
        func numbers(_ pattern: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: "^" + pattern + "$"),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            return (1..<match.numberOfRanges).compactMap { index in
                Range(match.range(at: index), in: text).map { String(text[$0]) }
            }
        }
        func format(_ key: String, _ args: CVarArg...) -> String {
            String(format: AppLocalization.string(key), locale: AppLocalization.locale, arguments: args)
        }
        // KaChatTransactionBuilder's coin selection, in sompi
        if let n = numbers(#"Insufficient funds\. Have (\d+), need (\d+)"#), n.count == 2,
           let have = UInt64(n[0]), let need = UInt64(n[1]) {
            return KaspaUnit.label(format("Not enough Kaspa: you have %@ KAS and this needs %@ KAS.",
                                          KaspaUnit.plain(have), KaspaUnit.plain(need)))
        }
        if let n = numbers(#"This send needs more than (\d+) inputs\. .*"#), let max = Int64(n.first ?? "") {
            return format("This send needs more than %lld inputs. Compound (consolidate) this address's UTXOs first, then try again.", max)
        }
        if let n = numbers(#"Too many inputs selected \((\d+)\)\. Kaspa transactions are limited to about (\d+) inputs.*"#),
           n.count == 2, let selected = Int64(n[0]), let max = Int64(n[1]) {
            return format("Too many inputs selected (%lld). Kaspa transactions are limited to about %lld inputs - select fewer, or compound this address first.", selected, max)
        }
        // GroupChatService
        if let n = numbers(#"Renamed, but (\d+) member\(s\) may not have received the update yet\."#), let count = Int64(n.first ?? "") {
            return format("Renamed, but %lld member(s) may not have received the update yet.", count)
        }
        if let n = numbers(#"Epoch rotated, but (\d+) member\(s\) may not have received the update yet\."#), let count = Int64(n.first ?? "") {
            return format("The group key changed, but %lld member(s) may not have received it yet.", count)
        }
        if let n = numbers(#"(\d+) invite\(s\) still could not be sent\."#), let count = Int64(n.first ?? "") {
            return format("%lld invite(s) still could not be sent.", count)
        }
        return nil
    }
}

// MARK: - gRPC Endpoint Pool

/// Pool tier for endpoint classification
enum PoolType: Int, Codable, CaseIterable {
    case hot = 0    // Active endpoints for user requests
    case warm = 1   // Validated candidates ready for promotion
    case cold = 2   // Discovery source, unchecked or failed endpoints

}

/// Origin of endpoint
enum EndpointOrigin: Int, Codable {
    case dynamic = 0        // Discovered via peer discovery
    case userAdded = 1      // Manually added by user
    case preProvisioned = 2 // Bundled with app

}

/// A user-saved "host:port" node address, kept purely for quick copy/paste into the
/// trusted-node field in Connection Settings - not itself used for connections.
/// One network's connection settings - see `AppSettings.connectionProfiles`.
struct ConnectionProfile: Codable, Equatable {
    var indexerURL: String
    var pushIndexerURL: String
    var kachatNamesIndexerURL: String
    var kaspaRestAPIURL: String
    var trustedNodeAddress: String
    var savedNodeAddresses: [SavedNodeAddress]
    /// Optional, so profiles stashed by builds before kUSDT still decode (nil = the default).
    var trestlyAPIURL: String?
    var trestlySiteURL: String?

    init(
        indexerURL: String,
        pushIndexerURL: String,
        kachatNamesIndexerURL: String,
        kaspaRestAPIURL: String,
        trustedNodeAddress: String,
        savedNodeAddresses: [SavedNodeAddress],
        trestlyAPIURL: String? = nil,
        trestlySiteURL: String? = nil
    ) {
        self.indexerURL = indexerURL
        self.pushIndexerURL = pushIndexerURL
        self.kachatNamesIndexerURL = kachatNamesIndexerURL
        self.kaspaRestAPIURL = kaspaRestAPIURL
        self.trustedNodeAddress = trustedNodeAddress
        self.savedNodeAddresses = savedNodeAddresses
        self.trestlyAPIURL = trestlyAPIURL
        self.trestlySiteURL = trestlySiteURL
    }

    private enum CodingKeys: String, CodingKey {
        case indexerURL, pushIndexerURL, kachatNamesIndexerURL, kaspaRestAPIURL, trustedNodeAddress, savedNodeAddresses
        case trestlyAPIURL
        case trestlySiteURL
    }

    /// A profile stashed before `.kachat` names had their own indexer field read names from its
    /// message indexer, so that is where they stay. One stashed on a retired DuckDNS default
    /// moves on (`AppSettings.replacingRetiredDefaultIndexer`).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        indexerURL = AppSettings.replacingRetiredDefaultIndexer(try container.decode(String.self, forKey: .indexerURL))
        pushIndexerURL = AppSettings.replacingRetiredDefaultIndexer(try container.decode(String.self, forKey: .pushIndexerURL))
        kachatNamesIndexerURL = AppSettings.replacingRetiredDefaultIndexer(
            try container.decodeIfPresent(String.self, forKey: .kachatNamesIndexerURL) ?? indexerURL
        )
        kaspaRestAPIURL = try container.decode(String.self, forKey: .kaspaRestAPIURL)
        trustedNodeAddress = AppSettings.replacingRetiredDefaultNode(try container.decode(String.self, forKey: .trustedNodeAddress))
        savedNodeAddresses = try container.decode([SavedNodeAddress].self, forKey: .savedNodeAddresses)
        trestlyAPIURL = try container.decodeIfPresent(String.self, forKey: .trestlyAPIURL)
        trestlySiteURL = try container.decodeIfPresent(String.self, forKey: .trestlySiteURL)
    }

    /// What a network starts with. Testnet: the public testnet REST API, automatic node
    /// discovery, and no indexer for chat, push or names until one is entered.
    static func defaults(for network: NetworkType) -> ConnectionProfile {
        switch network {
        case .mainnet:
            return ConnectionProfile(
                indexerURL: AppSettings.defaultIndexerURL,
                pushIndexerURL: AppSettings.defaultPushIndexerURL,
                kachatNamesIndexerURL: AppSettings.defaultIndexerURL,
                kaspaRestAPIURL: AppSettings.defaultKaspaMainnetURL,
                trustedNodeAddress: AppSettings.defaultTrustedNodeAddress,
                savedNodeAddresses: [],
                trestlyAPIURL: AppSettings.defaultTrestlyAPIURL(for: .mainnet),
                trestlySiteURL: AppSettings.defaultTrestlySiteURL(for: .mainnet)
            )
        case .testnet:
            return ConnectionProfile(
                indexerURL: AppSettings.defaultTestnetIndexerURL,
                pushIndexerURL: AppSettings.defaultTestnetIndexerURL,
                kachatNamesIndexerURL: AppSettings.defaultTestnetIndexerURL,
                kaspaRestAPIURL: AppSettings.defaultKaspaTestnetURL,
                trustedNodeAddress: AppSettings.defaultTestnetNodeAddress,
                savedNodeAddresses: [],
                trestlyAPIURL: AppSettings.defaultTrestlyAPIURL(for: .testnet),
                trestlySiteURL: AppSettings.defaultTrestlySiteURL(for: .testnet)
            )
        }
    }
}

struct SavedNodeAddress: Codable, Identifiable, Equatable {
    let id: UUID
    var label: String
    var address: String

    init(id: UUID = UUID(), label: String, address: String) {
        self.id = id
        self.label = label
        self.address = address
    }
}

struct GrpcEndpoint: Codable, Identifiable, Equatable {
    var id: String { url }
    let url: String

    // Pool assignment
    var pool: PoolType

    // Health metrics
    var latencyMs: Int?              // Last measured gRPC ping latency
    var errorCount: Int              // Cumulative errors (preserved across transitions)
    var coolingUntil: Date?          // Don't recheck until this time
    var lastDaaScore: UInt64?        // Last observed DAA score

    // Tracking
    var peerSeenDate: Date?          // Last seen in getPeerAddresses response
    var lastSuccessDate: Date?       // Last successful request
    var lastCheckDate: Date?         // Last health check attempt
    var dateAdded: Date              // When endpoint was first added

    // Origin and network
    var origin: EndpointOrigin
    var networkType: NetworkType

    // Legacy compatibility

    init(url: String, networkType: NetworkType, origin: EndpointOrigin = .dynamic, pool: PoolType = .cold) {
        self.url = url
        self.networkType = networkType
        self.origin = origin
        self.pool = pool
        self.dateAdded = Date()
        self.latencyMs = nil
        self.errorCount = 0
        self.lastSuccessDate = nil
        self.coolingUntil = nil
        self.lastDaaScore = nil
        self.peerSeenDate = nil
        self.lastCheckDate = nil
    }

    // MARK: - Codable with migration support

    enum CodingKeys: String, CodingKey {
        case url, pool, latencyMs, errorCount, coolingUntil, lastDaaScore
        case peerSeenDate, lastSuccessDate, lastCheckDate, dateAdded
        case origin, networkType
        // Legacy keys for migration
        case isManual
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        url = try container.decode(String.self, forKey: .url)
        networkType = try container.decode(NetworkType.self, forKey: .networkType)

        // New fields with defaults for migration
        pool = try container.decodeIfPresent(PoolType.self, forKey: .pool) ?? .cold
        latencyMs = try container.decodeIfPresent(Int.self, forKey: .latencyMs)
        errorCount = try container.decodeIfPresent(Int.self, forKey: .errorCount) ?? 0
        coolingUntil = try container.decodeIfPresent(Date.self, forKey: .coolingUntil)
        lastDaaScore = try container.decodeIfPresent(UInt64.self, forKey: .lastDaaScore)
        peerSeenDate = try container.decodeIfPresent(Date.self, forKey: .peerSeenDate)
        lastSuccessDate = try container.decodeIfPresent(Date.self, forKey: .lastSuccessDate)
        lastCheckDate = try container.decodeIfPresent(Date.self, forKey: .lastCheckDate)
        dateAdded = try container.decodeIfPresent(Date.self, forKey: .dateAdded) ?? Date()

        // Migrate origin from legacy isManual field
        if let origin = try container.decodeIfPresent(EndpointOrigin.self, forKey: .origin) {
            self.origin = origin
        } else if let isManual = try container.decodeIfPresent(Bool.self, forKey: .isManual), isManual {
            self.origin = .userAdded
        } else {
            self.origin = .dynamic
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        try container.encode(pool, forKey: .pool)
        try container.encodeIfPresent(latencyMs, forKey: .latencyMs)
        try container.encode(errorCount, forKey: .errorCount)
        try container.encodeIfPresent(coolingUntil, forKey: .coolingUntil)
        try container.encodeIfPresent(lastDaaScore, forKey: .lastDaaScore)
        try container.encodeIfPresent(peerSeenDate, forKey: .peerSeenDate)
        try container.encodeIfPresent(lastSuccessDate, forKey: .lastSuccessDate)
        try container.encodeIfPresent(lastCheckDate, forKey: .lastCheckDate)
        try container.encode(dateAdded, forKey: .dateAdded)
        try container.encode(origin, forKey: .origin)
        try container.encode(networkType, forKey: .networkType)
    }

}

// MARK: - Group Chat Models
//
// Single-admin, epoch-based group messaging - see GroupCipher.swift for the crypto and
// GroupChatService for the orchestration layer. Secret key material (GroupBag) lives in
// Keychain only (never synced anywhere); non-secret roster/message metadata lives in
// GroupStore's local-only Core Data store.

/// A member of a group chat.
struct GroupMember: Codable, Identifiable, Equatable, Hashable {
    var id: String { address }
    let address: String
    /// Hex-encoded 32-byte x-only secp256k1 pubkey, used for gcomm signature verification
    /// and blinded_group_id derivation.
    let xOnlyPubKeyHex: String
    var isAdmin: Bool
    var displayName: String?

}

/// Local secret+state bag for a group, persisted in Keychain (device-specific, SE-wrapped,
/// never synced anywhere) - mirrors the reference implementation's `GroupBag` schema.
struct GroupBag: Codable, Sendable {
    let groupId: String              // hex
    var groupSeed: String?           // hex, admin-only, nil for non-admin members
    var groupRootEpoch: String       // hex, current epoch's root key
    var blindingKey: String          // hex
    var currentEpoch: UInt64
    var deviceId: String             // hex, 16 bytes
    var msgCounter: UInt64           // monotonic per (group_id, epoch, device_id)
    /// Epoch for which this admin has published its self-addressed recovery invite (nil = none
    /// yet). Drives the backfill so pre-existing admin groups become seed-recoverable.
    var selfInviteEpoch: UInt64? = nil
    /// Roots for epochs this group has already left, keyed by the epoch's decimal string.
    ///
    /// Without these a NON-ADMIN member loses the whole thread the moment membership changes.
    /// `groupRootEpoch` only ever held the current epoch, and the fallback that re-derives an
    /// older root needs `groupSeed`, which only the admin has - so on every other device an epoch
    /// rotation made every earlier message undecryptable, and the thread rendered as empty. The
    /// ciphertext was never lost; the key to read it was being thrown away.
    var previousRoots: [String: String]? = nil
    /// The newest signed roster this device has applied for the group. Once set, a root with no
    /// signed roster or an older one can't change the name or member list (`completeJoin`). An admin
    /// also uses it so its next version is always higher (`GroupChatService.nextRosterVersion`).
    var rosterVersion: UInt64? = nil
    /// Other roots the admin signed for an epoch, by its decimal string: two of the admin's devices changing a quantum-safe group at
    /// once make two for the same one, and messages went out under both (audit 2027-01-01).
    var replacedRoots: [String: [String]]? = nil
    private static let keptReplacedPerEpoch = 4

    /// Keeps a root this epoch also had, to open what was sent under it. False when it's held already.
    mutating func keepReplacedRoot(_ root: String, epoch: UInt64) -> Bool {
        let key = String(epoch)
        guard !root.isEmpty, root != previousRoots?[key], epoch != currentEpoch || root != groupRootEpoch else { return false }
        var held = replacedRoots?[key] ?? []
        guard !held.contains(root) else { return false }
        held.append(root)
        var all = replacedRoots ?? [:]
        all[key] = Array(held.suffix(Self.keptReplacedPerEpoch))
        replacedRoots = all
        return true
    }

    enum CodingKeys: String, CodingKey {
        case groupId, groupSeed, groupRootEpoch, blindingKey
        case currentEpoch, deviceId, msgCounter, selfInviteEpoch, previousRoots, rosterVersion, replacedRoots
    }

    init(
        groupId: String,
        groupSeed: String?,
        groupRootEpoch: String,
        blindingKey: String,
        currentEpoch: UInt64,
        deviceId: String,
        msgCounter: UInt64,
        selfInviteEpoch: UInt64? = nil,
        previousRoots: [String: String]? = nil,
        rosterVersion: UInt64? = nil,
        replacedRoots: [String: [String]]? = nil
    ) {
        self.rosterVersion = rosterVersion
        self.replacedRoots = replacedRoots
        self.groupId = groupId
        self.groupSeed = groupSeed
        self.groupRootEpoch = groupRootEpoch
        self.blindingKey = blindingKey
        self.currentEpoch = currentEpoch
        self.deviceId = deviceId
        self.msgCounter = msgCounter
        self.selfInviteEpoch = selfInviteEpoch
        self.previousRoots = previousRoots
    }

    /// Hand-written so `previousRoots` can NEVER fail the whole bag.
    ///
    /// This field has now broken group chat twice. First as a non-optional with a default, which
    /// Swift's synthesized decoder does not honour - a missing key threw `keyNotFound` and every
    /// bag written before it existed became unreadable. Then as `[UInt64: String]`, which
    /// JSONEncoder writes as an alternating `[key, value, ...]` ARRAY rather than an object, so
    /// bags written by that build failed to decode as a dictionary: "The data couldn't be read
    /// because it isn't in the correct format", and with the bag unreadable the group showed no
    /// history, no refresh and no sending.
    ///
    /// A key bag is the difference between a readable conversation and a lost one. The rest of it
    /// is decoded strictly, because a bag missing its root or blinding key is genuinely unusable
    /// - but this one field degrades to nil instead of taking everything else down with it, and
    /// it reads BOTH shapes so archived roots written by the intermediate build are recovered
    /// rather than discarded.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        groupId = try container.decode(String.self, forKey: .groupId)
        groupSeed = try container.decodeIfPresent(String.self, forKey: .groupSeed)
        groupRootEpoch = try container.decode(String.self, forKey: .groupRootEpoch)
        blindingKey = try container.decode(String.self, forKey: .blindingKey)
        currentEpoch = try container.decode(UInt64.self, forKey: .currentEpoch)
        deviceId = try container.decode(String.self, forKey: .deviceId)
        msgCounter = try container.decode(UInt64.self, forKey: .msgCounter)
        selfInviteEpoch = try container.decodeIfPresent(UInt64.self, forKey: .selfInviteEpoch)
        previousRoots = Self.decodeEpochRoots(from: container)
        rosterVersion = (try? container.decodeIfPresent(UInt64.self, forKey: .rosterVersion)) ?? nil
        replacedRoots = (try? container.decodeIfPresent([String: [String]].self, forKey: .replacedRoots)) ?? nil
    }

    /// Reads the object form, then the alternating-array form, then gives up quietly.
    private static func decodeEpochRoots(from container: KeyedDecodingContainer<CodingKeys>) -> [String: String]? {
        if let object = try? container.decodeIfPresent([String: String].self, forKey: .previousRoots) {
            return object
        }
        if let flat = ((try? container.decodeIfPresent([JSONScalar].self, forKey: .previousRoots)) ?? nil) {
            var recovered: [String: String] = [:]
            var index = 0
            while index + 1 < flat.count {
                if let epoch = flat[index].number, let root = flat[index + 1].text {
                    recovered[String(epoch)] = root
                }
                index += 2
            }
            return recovered.isEmpty ? nil : recovered
        }
        return nil
    }

    /// One element of the legacy alternating array - an epoch or a root, and never both.
    private struct JSONScalar: Decodable {
        let number: UInt64?
        let text: String?
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            number = try? value.decode(UInt64.self)
            text = try? value.decode(String.self)
        }
    }
}

/// Non-secret group metadata - the in-memory/view-facing model backed by GroupStore.
struct GroupChat: Identifiable, Equatable, Hashable {
    let id: String                   // groupId, hex
    var name: String
    var adminAddress: String
    var adminXOnlyPubKeyHex: String
    var members: [GroupMember]
    var currentEpoch: UInt64
    var createdAt: Date
    /// True if the local wallet is this group's admin (i.e. this device holds groupSeed).
    var isAdmin: Bool
}

/// A decrypted group chat message (mirrors ChatMessage's shape for reuse in UI/bubble views).
struct GroupMessage: Identifiable, Equatable, Sendable {
    let id: UUID
    let groupId: String
    let txId: String
    /// Resolved from senderId against the roster; nil if the sender isn't a known member
    /// (e.g. a stale roster mid-epoch-rotation).
    let senderAddress: String?
    let senderIdHex: String
    let content: String
    let timestamp: Date
    let blockTime: Int64
    let isOutgoing: Bool
    var deliveryStatus: ChatMessage.DeliveryStatus
}


// Never the words in a log, `print` or `dump` (Android's audit 2026-12-07): Swift's default description shows every field.
extension SeedPhrase: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "SeedPhrase(\(words.count) words, redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
