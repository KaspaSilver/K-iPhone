import AppIntents
import Foundation

@available(iOS 16.0, macCatalyst 16.0, *)
private struct ShortcutContactPayload: Codable {
    let alias: String
    let address: String
    let isAutoAdded: Bool
    let lastMessageAtMs: Int64?
}

@available(iOS 16.0, macCatalyst 16.0, *)
private struct ShortcutMessagePayload: Codable {
    let txId: String
    let contactAlias: String
    let contactAddress: String
    let senderAddress: String
    let receiverAddress: String
    let contentPreview: String
    let contentRaw: String?
    let timestampMs: Int64
    let isOutgoing: Bool
    let messageType: String
    let deliveryStatus: String
}

/// What Siri and Shortcuts say when an intent fails: a sentence in the app's language, never
/// KasiaError's "Network error: " prefix (audit 2026-12-01 L34).
@available(iOS 16.0, macCatalyst 16.0, *)
private struct ShortcutIntentError: LocalizedError {
    let message: String

    /// A sentence already in the app's language.
    init(message: String) {
        self.message = message
    }

    /// A sentence from Localizable.strings.
    init(key: String) {
        message = AppLocalization.string(key)
    }

    /// Anything the app threw, as a person should read it.
    init(wrapping error: Error) {
        message = (error as? ShortcutIntentError)?.message ?? UserFacingError.message(for: error)
    }

    static var cancelled: ShortcutIntentError { ShortcutIntentError(key: "Cancelled.") }

    var errorDescription: String? { message }
}

/// Siri or a shortcut with K not running starts K in the background, and its intent runs before the account has
/// loaded: contacts and chats were empty, so nobody was found (audit 2026-12-10-3 M16). Every intent and contact query
/// waits for the account first, up to 10 s.
enum ShortcutAccountReady {
    private static let accountWait: TimeInterval = 10
    /// Chats come from the store after the account; an account with none waits only this long for them.
    private static let chatsWait: TimeInterval = 3

    @MainActor
    static func wait(forChats: Bool = false) async {
        let deadline = Date().addingTimeInterval(accountWait)
        let wallets = WalletManager.shared
        // the contacts are loaded in the same step that sets the account (`WalletManager.loadWallet`)
        while wallets.currentWallet == nil, Date() < deadline, !Task.isCancelled {
            // signed out with nothing loading: no account is coming
            if !wallets.isLoading, wallets.isLoggedOut { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard forChats, wallets.currentWallet != nil else { return }
        let chatsDeadline = min(deadline, Date().addingTimeInterval(chatsWait))
        while ChatService.shared.conversations.isEmpty, Date() < chatsDeadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}

@available(iOS 16.0, macCatalyst 16.0, *)
private enum KaChatShortcutHelpers {
    static func jsonString<T: Encodable>(for payload: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    static func normalizedLimit(_ input: Int, min: Int = 1, max: Int = 200) -> Int {
        Swift.max(min, Swift.min(max, input))
    }

    @MainActor
    static func resolveContact(from entity: KaChatContactEntity) throws -> Contact {
        if let existing = ContactsManager.shared.getContact(byAddress: entity.id) {
            return existing
        }
        do {
            return try ContactsManager.shared.addContact(address: entity.id, alias: entity.alias, isAutoAdded: false)
        } catch {
            throw ShortcutIntentError(wrapping: error)
        }
    }

    /// A wallet-only account has no chats to send in, and said it had sent (audit 2026-12-16 WO-3).
    @MainActor
    static func requireChats() throws {
        if WalletOnly.isOn { throw ShortcutIntentError(key: "This account is wallet only, so it can't open that.") }
    }

    static func parseSompi(from kasText: String) throws -> UInt64 {
        let trimmed = kasText.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")

        guard !trimmed.isEmpty else {
            throw ShortcutIntentError(key: "Amount is empty")
        }

        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count > 2 {
            throw ShortcutIntentError(key: "Invalid amount format")
        }
        if parts.count == 2, parts[1].count > 8 {
            throw ShortcutIntentError(key: "Use up to 8 decimal places")
        }

        // the app's exact parser: digits only, nil above the supply (never a wrapped value)
        guard let sompi = KaspaUnit.sompi(fromUserText: trimmed) else {
            throw ShortcutIntentError(key: "Invalid amount format")
        }
        guard sompi > 0 else {
            throw ShortcutIntentError(key: "Amount must be greater than zero")
        }
        return sompi
    }

    static func audioMimeType(for fileName: String) -> String? {
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        switch ext {
        case "webm": return "audio/webm"
        case "ogg": return "audio/ogg"
        case "opus": return "audio/ogg"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "aac": return "audio/aac"
        case "wav": return "audio/wav"
        case "caf": return "audio/x-caf"
        case "flac": return "audio/flac"
        default: return nil
        }
    }

    @MainActor
    static func previewContent(for message: ChatMessage) -> String {
        ChatService.shared.formatNotificationBody(message.content)
    }
}

@available(iOS 16.0, macCatalyst 16.0, *)
struct GetKaChatContactsIntent: AppIntent {
    static var title: LocalizedStringResource = "Get KaChat Contacts"
    static var description = IntentDescription("Return KaChat contacts as JSON strings.")
    static var openAppWhenRun: Bool = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Search")
    var searchText: String?

    @Parameter(title: "Limit", default: 50)
    var limit: Int

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[String]> & ProvidesDialog {
        await ShortcutAccountReady.wait()  // M16
        let normalizedLimit = KaChatShortcutHelpers.normalizedLimit(limit)
        let query = searchText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let source: [Contact] = ContactsManager.shared.contacts

        let filtered: [Contact]
        if query.isEmpty {
            filtered = source
        } else {
            filtered = source.filter {
                $0.alias.localizedCaseInsensitiveContains(query)
                || $0.address.localizedCaseInsensitiveContains(query)
            }
        }

        let output = filtered
            .sorted { $0.alias.localizedCaseInsensitiveCompare($1.alias) == .orderedAscending }
            .prefix(normalizedLimit)
            .map { contact in
                KaChatShortcutHelpers.jsonString(
                    for: ShortcutContactPayload(
                        alias: contact.alias,
                        address: contact.address,
                        isAutoAdded: contact.isAutoAdded,
                        lastMessageAtMs: contact.lastMessageAt.map { Int64($0.timeIntervalSince1970 * 1000) }
                    )
                )
            }

        // who this account talks to: an automation or an imported shortcut gets it only once the person says so, as
        // Get Messages asks (audit 2026-12-20)
        if !output.isEmpty {
            let question = String(format: AppLocalization.string("Give this shortcut %lld of your contacts?"), output.count)
            if #available(iOS 18.0, *) {
                try await requestConfirmation(actionName: .`continue`, dialog: IntentDialog(stringLiteral: question))
            } else {
                guard try await $limit.requestConfirmation(for: limit, dialog: IntentDialog(stringLiteral: question)) else {
                    throw ShortcutIntentError.cancelled
                }
            }
        }

        return .result(value: Array(output), dialog: "Returned \(output.count) contacts")
    }
}

@available(iOS 16.0, macCatalyst 16.0, *)
struct GetKaChatMessagesIntent: AppIntent {
    static var title: LocalizedStringResource = "Get KaChat Messages"
    static var description = IntentDescription("Return recent KaChat messages as JSON strings.")
    static var openAppWhenRun: Bool = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Contact")
    var contact: KaChatContactEntity?

    @Parameter(title: "Include Outgoing", default: true)
    var includeOutgoing: Bool

    @Parameter(title: "Limit", default: 50)
    var limit: Int

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[String]> & ProvidesDialog {
        await ShortcutAccountReady.wait(forChats: true)  // M16
        let normalizedLimit = KaChatShortcutHelpers.normalizedLimit(limit)
        let selectedAddress = contact?.id
        var payloads: [ShortcutMessagePayload] = []

        for conversation in ChatService.shared.conversations {
            if let selectedAddress, conversation.contact.address != selectedAddress {
                continue
            }

            for message in conversation.messages {
                if !includeOutgoing && message.isOutgoing {
                    continue
                }

                let rawContent: String?
                switch message.messageType {
                case .audio:
                    rawContent = nil
                default:
                    rawContent = message.content
                }

                payloads.append(
                    ShortcutMessagePayload(
                        txId: message.txId,
                        contactAlias: conversation.contact.alias,
                        contactAddress: conversation.contact.address,
                        senderAddress: message.senderAddress,
                        receiverAddress: message.receiverAddress,
                        contentPreview: KaChatShortcutHelpers.previewContent(for: message),
                        contentRaw: rawContent,
                        timestampMs: Int64(message.timestamp.timeIntervalSince1970 * 1000),
                        isOutgoing: message.isOutgoing,
                        messageType: message.messageType.rawValue,
                        deliveryStatus: message.deliveryStatus.rawValue
                    )
                )
            }
        }

        let output = payloads
            .sorted { $0.timestampMs > $1.timestampMs }
            .prefix(normalizedLimit)
            .map { KaChatShortcutHelpers.jsonString(for: $0) }

        // The answer is decrypted chats: an automation or an imported shortcut gets them only
        // once the person says so, as a payment is confirmed (release audit 2026-11-27 C8).
        if !output.isEmpty {
            let question = String(format: AppLocalization.string("Give this shortcut the text of %lld messages?"), output.count)
            if #available(iOS 18.0, *) {
                try await requestConfirmation(actionName: .`continue`, dialog: IntentDialog(stringLiteral: question))
            } else {
                guard try await $limit.requestConfirmation(for: limit, dialog: IntentDialog(stringLiteral: question)) else {
                    throw ShortcutIntentError.cancelled
                }
            }
        }

        return .result(value: Array(output), dialog: "Returned \(output.count) messages")
    }
}

@available(iOS 16.0, macCatalyst 16.0, *)
struct SendKaChatMessageIntent: AppIntent {
    static var title: LocalizedStringResource = "Send KaChat Message"
    static var description = IntentDescription("Send a text message to a KaChat contact.")
    static var openAppWhenRun: Bool = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Contact")
    var contact: KaChatContactEntity

    @Parameter(title: "Message")
    var message: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        await ShortcutAccountReady.wait()  // M16
        try KaChatShortcutHelpers.requireChats()
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw ShortcutIntentError(key: "Message is empty")
        }

        let target = try KaChatShortcutHelpers.resolveContact(from: contact)

        // A message goes on chain for good, from your chatting address: confirmed first, as a
        // payment is, so an automation never sends one on its own (release audit 2026-11-27 C8).
        let alias = target.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        let recipient = alias.isEmpty ? "\(target.address.prefix(14))...\(target.address.suffix(6))" : alias
        let shown = text.count > 200 ? String(text.prefix(200)) + "…" : text
        let question = String(format: AppLocalization.string("Send this message to %@?"), recipient) + "\n\n" + shown
        if #available(iOS 18.0, *) {
            try await requestConfirmation(actionName: .send, dialog: IntentDialog(stringLiteral: question))
        } else {
            guard try await $message.requestConfirmation(for: message, dialog: IntentDialog(stringLiteral: question)) else {
                throw ShortcutIntentError.cancelled
            }
        }

        do {
            try await ChatService.shared.sendMessage(to: target, content: text)
        } catch {
            throw ShortcutIntentError(wrapping: error)
        }
        return .result(dialog: "Message sent to \(target.alias)")
    }
}

@available(iOS 16.0, macCatalyst 16.0, *)
struct SendKaChatPaymentIntent: AppIntent {
    static var title: LocalizedStringResource = "Send KaChat Payment"
    static var description = IntentDescription("Send a KAS payment to a KaChat contact.")
    static var openAppWhenRun: Bool = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Contact")
    var contact: KaChatContactEntity

    @Parameter(title: "Amount (KAS)")
    var amountKAS: String

    @Parameter(title: "Note")
    var note: String?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        await ShortcutAccountReady.wait()  // M16
        try KaChatShortcutHelpers.requireChats()
        let amountSompi = try KaChatShortcutHelpers.parseSompi(from: amountKAS)

        // Match in-app guard from ChatDetailView.
        if amountSompi < 10_000_001 {
            throw ShortcutIntentError(message: KaspaUnit.label(AppLocalization.string("Minimum payment amount is 0.10000001 KAS")))
        }

        let target = try KaChatShortcutHelpers.resolveContact(from: contact)
        let paymentNote = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // Every Siri / Shortcuts payment is confirmed first: an automation, an imported shortcut
        // or a misheard amount must never send KAS on its own (IOS-021). Declining cancels.
        // Name the recipient even for an auto-added contact with no alias, and show the fee:
        // the confirm is the only Review a Siri payment gets.
        let alias = target.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        let recipient = alias.isEmpty ? "\(target.address.prefix(14))...\(target.address.suffix(6))" : alias
        var question = String(format: AppLocalization.string("Send %@ to %@?"), KaspaUnit.amount(amountSompi), recipient)
        if let estimate = try? await ChatService.shared.estimatePaymentFee(to: target, amountSompi: amountSompi, note: paymentNote) {
            question += " " + String(format: AppLocalization.string("Network fee: %@"), KaspaUnit.amount(estimate.total(extra: 0)))
        }
        // which account pays: with several on the phone, Siri runs whichever is signed in (audit 2026-12-10-3 M16)
        if let account = WalletManager.shared.currentWallet?.alias.trimmingCharacters(in: .whitespacesAndNewlines),
           !account.isEmpty {
            question += "\n" + String(format: AppLocalization.string("From %@"), account)
        }
        if #available(iOS 18.0, *) {
            try await requestConfirmation(actionName: .send, dialog: IntentDialog(stringLiteral: question))
        } else {
            // iOS 16-17: confirm the amount parameter with the same question (the intent-level
            // result-based form is deprecated)
            guard try await $amountKAS.requestConfirmation(for: amountKAS, dialog: IntentDialog(stringLiteral: question)) else {
                throw ShortcutIntentError.cancelled
            }
        }

        // The Confirm above is the confirmation, on an unlocked phone (`.requiresAuthentication`):
        // no Face ID on sends, as in the app.

        let txId: String?
        do {
            txId = try await ChatService.shared.sendPayment(to: target, amountSompi: amountSompi, note: paymentNote)
        } catch {
            throw ShortcutIntentError(wrapping: error)
        }
        // nil: deferred until your coins confirm. It sends on its own, so it isn't "sent" yet.
        guard txId != nil else {
            return .result(dialog: "Payment to \(recipient) is waiting for your coins to confirm. It sends on its own in a moment, so don't send it again.")
        }
        return .result(dialog: "Payment sent to \(recipient)")
    }
}

@available(iOS 16.0, macCatalyst 16.0, *)
struct SendKaChatAudioIntent: AppIntent {
    static var title: LocalizedStringResource = "Send KaChat Audio"
    static var description = IntentDescription("Send an audio file to a KaChat contact.")
    static var openAppWhenRun: Bool = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Contact")
    var contact: KaChatContactEntity

    @Parameter(title: "Audio File")
    var audioFile: IntentFile

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        await ShortcutAccountReady.wait()  // M16
        try KaChatShortcutHelpers.requireChats()
        let target = try KaChatShortcutHelpers.resolveContact(from: contact)

        let data = audioFile.data
        guard !data.isEmpty else {
            throw ShortcutIntentError(key: "Audio file is empty")
        }

        let fileName = audioFile.filename.isEmpty ? "audio.webm" : audioFile.filename
        guard let mimeType = KaChatShortcutHelpers.audioMimeType(for: fileName) else {
            throw ShortcutIntentError(key: "Unsupported audio format")
        }

        // Confirmed first, as a text message is (release audit 2026-11-27 C8).
        let alias = target.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        let recipient = alias.isEmpty ? "\(target.address.prefix(14))...\(target.address.suffix(6))" : alias
        let question = String(format: AppLocalization.string("Send this message to %@?"), recipient)
        if #available(iOS 18.0, *) {
            try await requestConfirmation(actionName: .send, dialog: IntentDialog(stringLiteral: question))
        } else {
            guard try await $audioFile.requestConfirmation(for: audioFile, dialog: IntentDialog(stringLiteral: question)) else {
                throw ShortcutIntentError.cancelled
            }
        }

        do {
            try await ChatService.shared.sendAudio(to: target, audioData: data, fileName: fileName, mimeType: mimeType)
        } catch {
            throw ShortcutIntentError(wrapping: error)
        }
        return .result(dialog: "Audio sent to \(target.alias)")
    }
}

@available(iOS 16.0, macCatalyst 16.0, *)
struct KaChatShortcutsProvider: AppShortcutsProvider {
    static var shortcutTileColor: ShortcutTileColor = .blue

    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: GetKaChatContactsIntent(),
            phrases: [
                "Get contacts in \(.applicationName)",
                "Find contacts in \(.applicationName)"
            ],
            shortTitle: "Get Contacts",
            systemImageName: "person.2"
        )

        AppShortcut(
            intent: GetKaChatMessagesIntent(),
            phrases: [
                "Get messages in \(.applicationName)",
                "Read recent messages in \(.applicationName)"
            ],
            shortTitle: "Get Messages",
            systemImageName: "message"
        )

        AppShortcut(
            intent: SendKaChatMessageIntent(),
            phrases: [
                "Send message in \(.applicationName)",
                "Send a message in \(.applicationName)"
            ],
            shortTitle: "Send Message",
            systemImageName: "paperplane"
        )

        AppShortcut(
            intent: SendKaChatPaymentIntent(),
            phrases: [
                "Send payment in \(.applicationName)",
                "Send KAS in \(.applicationName)"
            ],
            shortTitle: "Send Payment",
            systemImageName: "creditcard"
        )

        AppShortcut(
            intent: SendKaChatAudioIntent(),
            phrases: [
                "Send audio in \(.applicationName)",
                "Send voice message in \(.applicationName)"
            ],
            shortTitle: "Send Audio",
            systemImageName: "waveform"
        )
    }
}
