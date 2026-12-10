import SwiftUI

/// One KaChat bot: a Kaspa address that answers in an ordinary 1:1 chat (the KaChat-Bot repo,
/// run from the Kaspa Quick Start panel). Messaging it starts a private conversation; it asks its
/// setup questions in the chat.
struct KaChatBot: Identifiable, Equatable {
    let id: String
    private let summaryKey: String
    let systemImage: String
    /// The bot's mainnet address. Bots run on mainnet only.
    let address: String

    /// `BotNames`: nothing renames a bot.
    var name: String { Self.name(for: address) ?? "" }
    var summary: String { AppLocalization.string(summaryKey) }

    static func name(for address: String) -> String? { BotNames.key(for: address).map { AppLocalization.string($0) } }

    /// Every bot, in the order Chats shows the ones never written to.
    static let all: [KaChatBot] = [
        KaChatBot(
            id: "block-rewards",
            summaryKey: "A message for every block reward paid to your mining address.",
            systemImage: "cube.transparent",
            address: "kaspa:qram07v34rnfwthwc7vssvgapxtdy9mheg8mz0v0yudqtm8z94sv5upwasd8q"
        ),
        KaChatBot(
            id: "wallet",
            summaryKey: "Tells you when a watched address receives or sends KAS.",
            systemImage: "wallet.pass",
            address: "kaspa:qzh3m296f44ez75avxd4k0dyvv5hj6sf06cuzaty5hk89w9nsprr6nngjsfvq"
        ),
        KaChatBot(
            id: "price",
            summaryKey: "Alerts when KAS crosses your price, big moves and a daily summary.",
            systemImage: "chart.line.uptrend.xyaxis",
            address: "kaspa:qzk2jrk7wq3zdw2n0260v87fglky82cg5u3pwy73wpktk3u864yecm5djll40"
        ),
        KaChatBot(
            id: "kaspa-answers",
            summaryKey: "Ask anything related to Kaspa.",
            systemImage: "questionmark.bubble",
            address: "kaspa:qqj0vdfxv66xad0j382jeur2jpdpsjej2qzqzwaxtw66h2f3zg0djndh8ypq8"
        ),
    ]

    private static let addresses = Set(all.map { $0.address.lowercased() })

    /// What Share copies (owner, 2026-12-10): the bot's profile link, `https://share.kdigitalfreedom.app/u/<address>`.
    /// K draws it as the bot's card in chats and posts and opens the bot's chat from it; the site shows its profile page.
    var shareURL: URL? { KaChatInternalLink.profileShareURL(for: address) }

    static func bot(for address: String) -> KaChatBot? {
        let key = address.lowercased()
        return all.first { $0.address.lowercased() == key }
    }

    /// True for a bot's address. A bot is its own row in Chats, always there: it can be pinned but
    /// not deleted (owner, 2026-12-02).
    static func isBot(_ address: String) -> Bool {
        addresses.contains(address.lowercased())
    }

    /// Why the bot can't be messaged from here, or nil when it can.
    var unavailableReason: String? {
        guard !address.isEmpty else { return AppLocalization.string("Coming soon.") }
        guard KaspaAddress.isValidOnActiveNetwork(address) else { return AppLocalization.string("Bots run on mainnet only.") }
        return nil
    }

    /// The bots Chats shows: the ones that can be messaged on this network.
    static var available: [KaChatBot] { all.filter { $0.unavailableReason == nil } }

    /// Opens (or starts) the 1:1 chat with this bot, the way the Address Book does, and returns
    /// its contact. Starting it accepts it, so the bot's replies land in the chat, not in Message
    /// Requests; the bot's name is the contact's name, always. A chat
    /// deleted before starts again: the deletion's block on the bot's messages is lifted, but
    /// what came before the deletion stays deleted (`clearDeletionTombstone` keeps it as the
    /// history floor).
    @MainActor
    func startChat() -> Contact? {
        guard unavailableReason == nil else { return nil }
        let contacts = ContactsManager.shared
        contacts.clearDeletionTombstone(address)
        var contact = contacts.getOrCreateContact(address: address)
        if contact.isAutoAdded {
            contact.isAutoAdded = false
            contacts.updateContact(contact)
        }
        ChatService.shared.acceptChat(contact.address)
        _ = ChatService.shared.getOrCreateConversation(for: contact)
        return contact
    }
}
