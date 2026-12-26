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

    /// Every bot, in the order Add Bot lists them.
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

    /// True for a bot's address. A bot is its own row in Chats, there once it's added (`AddedBots`).
    static func isBot(_ address: String) -> Bool {
        addresses.contains(address.lowercased())
    }

    /// Why the bot can't be messaged from here, or nil when it can.
    var unavailableReason: String? {
        guard !address.isEmpty else { return AppLocalization.string("Coming soon.") }
        guard KaspaAddress.isValidOnActiveNetwork(address) else { return AppLocalization.string("Bots run on mainnet only.") }
        return nil
    }

    /// The bots that can be messaged on this network.
    static var available: [KaChatBot] { all.filter { $0.unavailableReason == nil } }

    /// Opens (or starts) the 1:1 chat with this bot, the way the Address Book does, and returns
    /// its contact. Starting it accepts it, so the bot's replies land in the chat, not in Message
    /// Requests; the bot's name is the contact's name, always. It's in Chats from then on (`AddedBots`). One
    /// deleted before starts again empty: what it said before, and what it sent while it was deleted, stay out.
    @MainActor
    func startChat() -> Contact? {
        guard unavailableReason == nil else { return nil }
        let contacts = ContactsManager.shared
        contacts.clearDeletionTombstone(address, startingNow: true)
        var contact = contacts.getOrCreateContact(address: address)
        if contact.isAutoAdded {
            contact.isAutoAdded = false
            contacts.updateContact(contact)
        }
        ChatService.shared.acceptChat(contact.address)
        _ = ChatService.shared.getOrCreateConversation(for: contact)
        AddedBots.shared.add(address)
        return contact
    }
}

/// The bots an account has in Chats (owner, 2026-12-25: none until they're added, from Chat Actions > Add Bot; every bot was
/// always there before, and couldn't be deleted). Kept on this phone. A bot with messages is always one of them, so
/// nobody lost one they use, and a restore of the words brings its chat back.
@MainActor
final class AddedBots: ObservableObject {
    static let shared = AddedBots()

    @Published private var revision = 0
    private var account: String?
    /// Each one's address and when it was added (seconds; 0 when it isn't known).
    private var addresses: [String: Double] = [:]

    static func key(_ account: String) -> String { "kachat_added_bots_v1_\(account.lowercased())" }

    private func current() -> [String: Double] {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress.lowercased() else {
            account = nil
            return [:]
        }
        if account != wallet {
            account = wallet
            if let saved = UserDefaults.standard.dictionary(forKey: Self.key(wallet)) {
                addresses = saved.compactMapValues { ($0 as? NSNumber)?.doubleValue }
            } else {
                // the first time: one pinned in the days they were all there was wanted
                let pins = UserDefaults.standard.stringArray(forKey: "kachat_chat_circle_pins_\(wallet)") ?? []
                addresses = Dictionary(pins.filter { $0.hasPrefix("b:") }.map { (String($0.dropFirst(2)), 0) },
                                       uniquingKeysWith: { first, _ in first })
                UserDefaults.standard.set(addresses, forKey: Self.key(wallet))
            }
        }
        return addresses
    }

    func contains(_ address: String) -> Bool { current()[address.lowercased()] != nil }

    /// Where one nothing has been said to yet sits in the list: by when it was added, as a new chat.
    func date(_ address: String) -> Date {
        current()[address.lowercased()].flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil } ?? .distantPast
    }

    func add(_ address: String) {
        let address = address.lowercased()
        update { if $0[address] == nil { $0[address] = Date().timeIntervalSince1970 } }
    }

    func remove(_ address: String) { update { $0[address.lowercased()] = nil } }

    /// Bots with messages are added, for good: Message Retention can clear a chat later.
    func note(_ conversations: [Conversation]) {
        for conversation in conversations where conversation.lastMessage != nil && KaChatBot.isBot(conversation.contact.address) {
            let address = conversation.contact.address
            if !contains(address), !ContactsManager.shared.isAddressDeleted(address) { add(address) }
        }
    }

    /// The account's data was removed from this phone.
    func forgetLoaded() { account = nil }

    private func update(_ change: (inout [String: Double]) -> Void) {
        var next = current()
        change(&next)
        guard let account, next != addresses else { return }
        addresses = next
        UserDefaults.standard.set(next, forKey: Self.key(account))
        revision &+= 1
    }
}

/// Add Bot (owner, 2026-12-25), laid out as Add Public Chat: every bot with what it does, and Add, or Open once it's in Chats.
struct AddBotView: View {
    let onOpen: (KaChatBot) -> Void
    let onClose: () -> Void
    @ObservedObject private var added = AddedBots.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(KaChatBot.all) { row($0) }
                } footer: {
                    Text(KaChatBot.available.isEmpty
                         ? "Bots run on mainnet only."
                         : "Each bot answers in its own chat. Delete one anytime, and add it back here.")
                }
            }
            .navigationTitle("Add Bot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { onClose() }
                }
            }
        }
    }

    private func row(_ bot: KaChatBot) -> some View {
        let canUse = bot.unavailableReason == nil
        let isAdded = canUse && added.contains(bot.address)
        return HStack(spacing: 12) {
            BotAvatar(systemImage: bot.systemImage, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: bot.name)
                    .font(.body.weight(.semibold))
                Text(verbatim: bot.summary)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button {
                Haptics.impact(.light)
                if isAdded {
                    onOpen(bot)
                } else if bot.startChat() != nil {
                    Haptics.success()
                }
            } label: {
                Text(LocalizedStringKey(isAdded ? "Open" : "Add"))
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(isAdded ? .accentColor : .black)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(isAdded ? Color.accentColor.opacity(0.15) : Color.accentColor))
            }
            .buttonStyle(.borderless)
            .disabled(!canUse)
            .opacity(canUse ? 1 : 0.4)
            .accessibilityLabel(Text(verbatim: "\(AppLocalization.string(isAdded ? "Open" : "Add")), \(bot.name)"))
        }
        .padding(.vertical, 4)
    }
}
