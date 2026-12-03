import Combine
import SwiftUI

// Multisig between people in different places (owner, 2026-12-03): a KasSigner's key, the wallet itself and
// each transaction to sign go as ordinary encrypted messages, in a 1:1 chat or a group, and K draws them as
// cards. The message is the same text Copy and Paste use, so it also works pasted from anywhere else. Nothing
// read from one is trusted: `MultisigGroup` and `MultisigTransaction` check all of it.

/// A message that is nothing but a piece of multisig.
enum MultisigMessage: Equatable {
    enum Kind { case request, wallet, key }

    case request(Data)
    case wallet(MultisigGroup)
    case key(String)

    /// "KSPT" and version 6, in base64 (what K sends in a chat: a third shorter) and in hex (Copy Request).
    /// The seventh base64 character also carries the next byte's first bits.
    private static func startsAsBase64(_ text: String) -> Bool {
        text.hasPrefix("S1NQVA") && text.dropFirst(6).first.map { "YZab".contains($0) } == true
    }
    private static let hexStart = "4b53505406"
    /// A key with the path that makes it a multisig one. The fingerprint is KasSigner's own business: zeros,
    /// as everywhere, mean it isn't known.
    private static let keyStart = "[00000000/45'/111111'/0']"

    /// Only the first characters are looked at: every bubble and list row asks.
    static func kind(of text: String) -> Kind? {
        guard let first = text.utf8.first else { return nil }
        if first == UInt8(ascii: "#") {
            let body = split(text).body
            return body.hasPrefix("#") ? nil : kind(of: body)
        }
        switch first {
        case UInt8(ascii: "S"): return startsAsBase64(text) && text.utf8.count > 200 ? .request : nil
        case UInt8(ascii: "4"): return text.prefix(10).lowercased() == hexStart && text.utf8.count > 300 ? .request : nil
        case UInt8(ascii: "m"): return text.hasPrefix(MultisigGroup.descriptorPrefix) ? .wallet : nil
        case UInt8(ascii: "["): return text.dropFirst(9).hasPrefix("/45'/111111'/0']kpub") ? .key : nil
        default: return nil
        }
    }

    // MARK: Who holds which key

    private static let peopleStart = "#K "

    /// A line over a wallet or a transaction says who its sender named for each key
    /// (`#K 0=kaspa:...,2=kaspa:...`), so every signer's K can say whose turn it is. Only names: nothing is
    /// decided by it.
    static func people(in text: String) -> [Int: String] {
        guard let line = split(text).people else { return [:] }
        return line.split(separator: ",").prefix(MultisigGroup.maxKeys).reduce(into: [:]) { people, entry in
            let parts = entry.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, let position = Int(parts[0]), (0..<MultisigGroup.maxKeys).contains(position) else { return }
            let address = String(parts[1]).lowercased()
            if KaspaAddress.isValidOnActiveNetwork(address) { people[position] = address }
        }
    }

    private static func split(_ text: String) -> (people: Substring?, body: String) {
        guard text.hasPrefix(peopleStart) else { return (nil, text) }
        // five addresses at most: an ordinary long message isn't searched
        let head = text.prefix(600)
        guard let end = head.firstIndex(of: "\n") else { return (nil, text) }
        return (text[text.index(text.startIndex, offsetBy: peopleStart.count)..<end], String(text[text.index(after: end)...]))
    }

    func text(people: [Int: String]) -> String {
        if case .key = self { return text }
        guard !people.isEmpty else { return text }
        return Self.peopleStart + people.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",") + "\n" + text
    }

    init?(_ message: String) {
        let text = Self.split(message).body
        switch Self.kind(of: text) {
        case .request:
            guard let kspt = MultisigManager.kspt(fromText: text) else { return nil }
            self = .request(kspt)
        case .wallet:
            guard case .success(.group(let group)) = MultisigImport.read(text) else { return nil }
            self = .wallet(group)
        case .key:
            guard case .success(.key(let kpub, _)) = MultisigImport.read(text) else { return nil }
            self = .key(kpub)
        case nil: return nil
        }
    }

    /// What's sent.
    var text: String {
        switch self {
        case .request(let kspt): return kspt.base64EncodedString()
        case .wallet(let group): return group.descriptor
        case .key(let kpub): return Self.keyStart + kpub
        }
    }

    /// The line a list, a quote and a banner show instead of it. The push extension has the same words.
    static func preview(of text: String) -> String? {
        switch kind(of: text) {
        case .request: return AppLocalization.string("Multisig transaction to sign")
        case .wallet: return AppLocalization.string("Multisig wallet")
        case .key: return AppLocalization.string("Multisig key")
        case nil: return nil
        }
    }
}

// MARK: - The chat its signers share

/// Where a wallet's signers talk: usually a group with all of them, so one message reaches everyone, they sign
/// in any order, and every K adds up what's been posted (owner, 2026-12-03).
enum MultisigChat: Codable, Hashable {
    case person(String)
    case group(String)

    struct Posted {
        let text: String
        let sender: String?
        let isOutgoing: Bool
    }

    /// None when it isn't here any more.
    @MainActor
    var name: String? {
        switch self {
        case .person(let address): return ContactsManager.shared.displayName(for: address)
        case .group(let id): return GroupChatService.shared.groups.first { $0.id == id }?.name
        }
    }

    /// Its multisig messages of some kinds, oldest first: the newest few, from those K holds in memory.
    @MainActor
    func posted(_ kinds: Set<MultisigMessage.Kind>) -> [Posted] {
        let all: [Posted]
        switch self {
        case .person(let address):
            let messages = ChatService.shared.conversations.first { $0.contact.address.lowercased() == address.lowercased() }?.messages ?? []
            all = messages.lazy.filter { MultisigMessage.kind(of: $0.content).map(kinds.contains) ?? false }
                .map { Posted(text: $0.content, sender: $0.senderAddress, isOutgoing: $0.isOutgoing) }
        case .group(let id):
            all = (GroupChatService.shared.groupMessages[id] ?? []).lazy.filter { MultisigMessage.kind(of: $0.content).map(kinds.contains) ?? false }
                .map { Posted(text: $0.content, sender: $0.senderAddress, isOutgoing: $0.isOutgoing) }
        }
        return Array(all.suffix(40))
    }

    /// The keys posted here, each with who posted it first. Only a name for a cosigner: nothing rests on it.
    @MainActor
    var keys: [(kpub: String, posted: Posted)] {
        var seen = Set<String>()
        return posted([.key]).compactMap { posted in
            guard case .key(let kpub) = MultisigMessage(posted.text), seen.insert(kpub).inserted else { return nil }
            return (kpub, posted)
        }
    }

    @MainActor
    func send(_ message: MultisigMessage, people: [Int: String] = [:]) async throws {
        let text = message.text(people: people)
        // a reply being written in some chat isn't about this
        switch self {
        case .person(let address):
            let contact = ContactsManager.shared.getOrCreateContact(address: address)
            ChatService.shared.replyingTo = nil
            _ = ChatService.shared.getOrCreateConversation(for: contact)
            try await ChatService.shared.sendMessage(to: contact, content: text)
        case .group(let id):
            GroupChatService.shared.replyingTo = nil
            try await GroupChatService.shared.sendGroupMessage(text, to: id)
        }
    }

    /// The same transaction with every signature posted here; none when it isn't here at all.
    @MainActor
    func gathered(_ transaction: MultisigTransaction, walletId: UUID) async -> MultisigTransaction? {
        let texts = posted([.request]).map(\.text)
        return await Task.detached(priority: .userInitiated) {
            texts.reduce(nil as MultisigTransaction?) { sum, text in
                guard let read = MultisigRequestReader.cached(text, group: transaction.group, walletId: walletId),
                      read.isSameTransaction(as: transaction) else { return sum }
                guard let sum else { return read }
                return (try? sum.adding(read)) ?? sum
            }
        }.value
    }
}

// MARK: - Opening one

/// What a tapped card opens, over whatever is on screen (`MultisigChatPresenter`, in `MainTabView`).
@MainActor
final class MultisigChatRouter: ObservableObject {
    static let shared = MultisigChatRouter()

    enum Screen: Identifiable {
        case sign(spendId: UUID, walletId: UUID)
        case add(MultisigGroup, MultisigChat, own: String?)
        case keys(UUID)

        var id: String {
            switch self {
            case .sign(let spendId, _): return spendId.uuidString
            case .add(let group, _, _): return group.descriptor
            case .keys(let id): return id.uuidString
            }
        }
    }

    struct Notice: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    @Published var screen: Screen?
    @Published var notice: Notice?
    /// A transaction (by its id) has a new signature in a chat, or has been sent: its other cards say so.
    let changed = PassthroughSubject<String, Never>()
    /// Messages already counted: a card drawn again has nothing new to say.
    private var announced = Set<String>()

    /// A card has read its request for the first time since K opened: the same transaction's others look again.
    func announce(_ messageTxId: String, of requestTxId: String) {
        guard announced.insert(messageTxId).inserted else { return }
        changed.send(requestTxId)
    }

    func open(_ text: String, in chat: MultisigChat) async {
        dismissSystemKeyboard()
        guard MultisigManager.isAvailable else {
            fail(AppLocalization.string("Multisig wallets are on mainnet only."))
            return
        }
        let manager = MultisigManager.shared
        switch MultisigMessage(text) {
        case .key(let kpub):
            UIPasteboard.general.string = MultisigMessage.key(kpub).text
            Haptics.success()
            notice = Notice(title: AppLocalization.string("Key Copied"),
                            message: AppLocalization.string("In Wallet, Cold Storage, tap Multisig Wallet and create one. When it asks for this KasSigner's key, tap Paste Key."))
        case .wallet(let group):
            if let wallet = manager.wallet(of: group) {
                manager.link(wallet.id, to: chat)
                screen = .keys(wallet.id)
            } else {
                // a key this person posted here is theirs: it comes picked
                for key in chat.keys where key.posted.isOutgoing { manager.rememberOwnKey(key.kpub) }
                // the sender's word for it is only a first pick on that screen, never remembered
                let own = WalletManager.shared.currentWallet?.publicAddress.lowercased()
                let suggested = MultisigMessage.people(in: text).first { $0.value == own && $0.key < group.total }?.key
                screen = .add(group, chat, own: suggested.map { group.kpubs[$0] })
            }
        case .request(let kspt):
            await open(request: kspt, in: chat)
        case nil:
            fail(MultisigTransaction.Failure.notARequest.localizedDescription)
        }
    }

    private func open(request kspt: Data, in chat: MultisigChat) async {
        let manager = MultisigManager.shared
        let owner = WalletManager.shared.currentWallet?.publicAddress
        do {
            let (walletId, read) = try await MultisigRequestReader.read(kspt, in: manager.wallets)
            // whoever else has signed here since
            let transaction = await chat.gathered(read, walletId: walletId) ?? read
            try await manager.checkReach(transaction, for: walletId)
            let fate = await manager.fate(of: transaction)
            guard owner == WalletManager.shared.currentWallet?.publicAddress else { return }
            switch fate {
            case .sent:
                manager.drop(transaction, of: walletId)
                notice = Notice(title: AppLocalization.string("Already Sent"), message: AppLocalization.string("This transaction has enough signatures and has been sent."))
                return
            case .spent:
                fail(AppLocalization.string("The Kaspa in this transaction has been spent. If another signer just sent it, it shows as sent in a few minutes."))
                return
            case .open:
                break
            }
            manager.link(walletId, to: chat)
            let spend = try manager.keep(transaction, for: walletId)
            screen = .sign(spendId: spend.id, walletId: walletId)
        } catch {
            fail(UserFacingError.message(for: error))
        }
    }

    private func fail(_ message: String) {
        Haptics.error()
        notice = Notice(title: AppLocalization.string("Couldn't Open That"), message: message)
    }
}

enum MultisigRequestReader {
    enum Failure: LocalizedError {
        case noWallet
        var errorDescription: String? {
            AppLocalization.string("You don't have the multisig wallet this is for yet. Ask who sent it to send you the wallet too: they open it, tap the key button, then Send to the Signers in Chat.")
        }
    }

    /// Which wallet a request spends from, and the request itself, checked against that wallet's own keys. Off
    /// the main thread: every input and signature is worked through.
    static func read(_ kspt: Data, in wallets: [MultisigWallet]) async throws -> (UUID, MultisigTransaction) {
        try await Task.detached(priority: .userInitiated) {
            for wallet in wallets {
                do {
                    return (wallet.id, try MultisigTransaction(kspt: kspt, group: wallet.group))
                } catch MultisigTransaction.Failure.otherWallet {
                    continue
                }
            }
            throw Failure.noWallet
        }.value
    }

    /// As `read`, each message worked through once.
    static func find(_ text: String, in wallets: [MultisigWallet]) async -> (UUID, MultisigTransaction)? {
        await Task.detached(priority: .userInitiated) {
            for wallet in wallets {
                if let transaction = cached(text, group: wallet.group, walletId: wallet.id) { return (wallet.id, transaction) }
            }
            return nil
        }.value
    }

    private final class Box {
        let transaction: MultisigTransaction
        init(_ transaction: MultisigTransaction) { self.transaction = transaction }
    }
    private static let known: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 100
        return cache
    }()

    static func isAbout(_ text: String, wallet: MultisigWallet) -> Bool {
        switch MultisigMessage.kind(of: text) {
        case .request: return cached(text, group: wallet.group, walletId: wallet.id) != nil
        case .wallet: return MultisigMessage(text) == .wallet(wallet.group)
        default: return false
        }
    }

    /// A message's request read against one wallet, checked once.
    static func cached(_ text: String, group: MultisigGroup, walletId: UUID) -> MultisigTransaction? {
        let key = "\(walletId.uuidString)|\(text)" as NSString
        if let box = known.object(forKey: key) { return box.transaction }
        guard case .request(let kspt) = MultisigMessage(text), let read = try? MultisigTransaction(kspt: kspt, group: group) else { return nil }
        known.setObject(Box(read), forKey: key)
        return read
    }
}

struct MultisigChatPresenter: ViewModifier {
    @ObservedObject private var router = MultisigChatRouter.shared
    @EnvironmentObject private var settingsViewModel: SettingsViewModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $router.screen) { screen in
                Group {
                    switch screen {
                    case .sign(let spendId, let walletId): MultisigSignView(spendId: spendId, walletId: walletId)
                    case .add(let group, let chat, let own): MultisigSetupView(group: group, suggestedOwn: own) { wallet in
                        MultisigManager.shared.link(wallet.id, to: chat)
                        Task { await MultisigManager.shared.refresh(wallet.id) }
                    }
                    case .keys(let id): MultisigKeysView(walletId: id)
                    }
                }
                .environmentObject(settingsViewModel)
                .environmentObject(GroupChatService.shared)
            }
            .alert(router.notice?.title ?? "", isPresented: Binding(get: { router.notice != nil }, set: { if !$0 { router.notice = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(verbatim: router.notice?.message ?? "")
            }
    }
}

// MARK: - The card

/// A key, a wallet or a transaction to sign, in a chat or a group. A tap opens it.
struct MultisigMessageCard: View {
    let text: String
    let kind: MultisigMessage.Kind
    let isOutgoing: Bool
    let txId: String
    let chat: MultisigChat
    var onReply: (() -> Void)?
    var onSelect: (() -> Void)?
    var onDoubleTap: (() -> Void)?

    @EnvironmentObject private var settingsViewModel: SettingsViewModel
    /// None for a request whose wallet isn't here.
    @State private var details: (title: String, line: String)?
    @State private var isRead = false
    @State private var signedBy: String?
    /// This person can sign it now, or send it.
    @State private var isMyTurn = false
    /// What a tap on a request does now.
    @State private var next: String?
    @State private var sentTxId: String?
    /// Its coins are gone: nothing more to watch for.
    @State private var isSpent = false
    @State private var requestTxId: String?
    @State private var isOpening = false

    private var icon: String {
        switch kind {
        case .request: return sentTxId == nil ? "signature" : "checkmark"
        case .wallet: return "person.2.badge.key.fill"
        case .key: return "key.horizontal.fill"
        }
    }

    private var title: String {
        if let details { return details.title }
        switch kind {
        case .request: return AppLocalization.string("Transaction to Sign")
        case .wallet: return AppLocalization.string("Multisig Wallet")
        case .key: return AppLocalization.string("KasSigner Key")
        }
    }

    private var action: String {
        switch kind {
        case .request: return next ?? AppLocalization.string(isOutgoing ? "Tap to open." : "Tap to sign.")
        case .wallet: return AppLocalization.string("Tap to open.")
        case .key: return AppLocalization.string("Tap to copy.")
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.accentColor.opacity(0.18))
                if isOpening {
                    ProgressView()
                } else {
                    Image(systemName: icon)
                        .font(.scaled(size: 17, weight: .semibold))
                        .foregroundColor(.accentColor)
                }
            }
            .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("Multisig")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.accentColor)
                    .textCase(.uppercase)
                Text(verbatim: title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                // always the same lines, so reading the request moves nothing
                Group {
                    Text(verbatim: details?.line ?? (isRead && kind == .request ? AppLocalization.string("Its wallet isn't in K yet") : " "))
                    if kind == .request { Text(verbatim: signedBy ?? " ") }
                    Text(verbatim: action)
                        .fontWeight(isMyTurn ? .semibold : .regular)
                        .foregroundColor(isMyTurn ? .accentColor : .secondary)
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
        }
        .padding(12)
        .frame(maxWidth: 280, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.regularMaterial)
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.18), lineWidth: 0.8))
        )
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture(count: 2) { onDoubleTap?() }
        .onTapGesture { open() }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .messageActions(cornerRadius: 14) { actions }
        .task(id: text) {
            await load()
            // a request still going round: whether it has been sent since, while it's on screen
            while !Task.isCancelled, kind == .request, details != nil, sentTxId == nil, !isSpent {
                await ForegroundBeat.sleepUntilNextBeat(offset: 4)
                if !Task.isCancelled { await load() }
            }
        }
        // someone was named, here or in a later message
        .onReceive(MultisigManager.shared.$wallets.map { $0.map(\.people) }.removeDuplicates().dropFirst()) { _ in
            Task { await load() }
        }
        .onReceive(MultisigChatRouter.shared.changed) { key in
            guard key == requestTxId else { return }
            Task { await load() }
        }
        // a wallet added since: what the request is can be said now
        .onReceive(MultisigManager.shared.$wallets.map { $0.map(\.id) }.removeDuplicates().dropFirst()) { _ in
            Task { await load() }
        }
    }

    private var actions: [MessageAction] {
        var actions: [MessageAction] = []
        if let onReply { actions.append(.reply(onReply)) }
        actions.append(.copyMessage { UIPasteboard.general.string = text })
        // once it's sent, the payment itself
        if let url = settingsViewModel.settings.kaspaExplorer.txURL(for: sentTxId ?? txId) { actions.append(.explorer(url)) }
        if let onSelect { actions.append(.select(onSelect)) }
        return actions
    }

    private func open() {
        guard !isOpening else { return }
        Haptics.impact(.light)
        isOpening = true
        Task {
            await MultisigChatRouter.shared.open(text, in: chat)
            isOpening = false
        }
    }

    private func load() async {
        defer { isRead = true }
        switch MultisigMessage(text) {
        case .request:
            let manager = MultisigManager.shared
            guard let (id, read) = await MultisigRequestReader.find(text, in: manager.wallets) else {
                details = nil
                return
            }
            let transaction = await chat.gathered(read, walletId: id) ?? read
            if requestTxId == nil {
                requestTxId = read.txId
                manager.learnPeople(id, from: chat)
                // the cards above it count this one's signatures too
                MultisigChatRouter.shared.announce(txId, of: read.txId)
            }
            guard let wallet = manager.wallet(id) else { return }
            let sompi = transaction.payments.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            // one posted with a signature in it is someone's answer
            details = (String(format: AppLocalization.string(read.signers.isEmpty ? "Send %@" : "Signed: Send %@"), "\(KaspaUnit.plain(sompi)) \(KaspaUnit.symbol)"),
                       "\(wallet.label), \(MultisigSignText.progress(transaction))")
            signedBy = MultisigSignText.signers(transaction, in: wallet).map { String(format: AppLocalization.string("Signed by %@"), $0) }
                ?? AppLocalization.string("Nobody has signed yet")
            let fate = await manager.fate(of: transaction)
            isMyTurn = false
            switch fate {
            case .sent:
                sentTxId = transaction.txId
                next = AppLocalization.string("Sent.")
            case .spent:
                isSpent = true
                next = AppLocalization.string("Its Kaspa has been spent.")
            case .open:
                let turn = MultisigSignText.turn(transaction, in: wallet)
                next = turn.text
                isMyTurn = turn.isMine
            }
        case .wallet(let group):
            if let wallet = MultisigManager.shared.wallet(of: group) { MultisigManager.shared.learnPeople(wallet.id, from: chat) }
            details = (MultisigManager.shared.wallet(of: group)?.label ?? AppLocalization.string("Multisig Wallet"),
                       String(format: AppLocalization.string("%@ have to sign"), group.title))
        case .key(let kpub):
            details = (AppLocalization.string("KasSigner Key"), MultisigText.shortKey(kpub))
        case nil:
            details = nil
        }
    }
}

// MARK: - Sending one

/// Who gets it: a group (first: one message reaches every signer), a chat or a contact. One tap picks, Send sends.
struct MultisigSendInChatView: View {
    let message: MultisigMessage
    /// The wallet it's about: its signers' chat comes picked, and the one picked here becomes it.
    var walletId: UUID?
    var onSent: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var people: [Contact] = []
    @State private var groups: [GroupChat] = []
    @State private var picked: MultisigChat?
    @State private var search = ""
    @State private var isSending = false
    @State private var problem: String?

    private var question: LocalizedStringKey {
        switch message {
        case .request: return "Who needs to sign?"
        case .wallet: return "Who shares this wallet?"
        case .key: return "Who is making the wallet?"
        }
    }

    private var note: LocalizedStringKey {
        switch message {
        case .request: return "A group with every signer works best: they all get it at once, sign in any order, and K adds up the signatures. Whoever adds the last one can send the Kaspa."
        case .wallet: return "A group with every signer works best. They tap it to add the wallet to their K. It can't spend, but everyone in the chat can see its addresses."
        case .key: return "A group with every signer works best: whoever makes the wallet takes everyone's keys from there at once. A key can't spend."
        }
    }

    var body: some View {
        SendStepScreen(title: Text("Send in Chat"), onCancel: { dismiss() }, continueTitle: isSending ? "Sending…" : "Send",
                       canContinue: picked != nil && !isSending) {
            send()
        } content: {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    SendStepQuestion(text: question)
                    Text(note)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if people.count + groups.count > 8 {
                        TextField("Search", text: $search)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .padding(14)
                            .background(glassBackground(cornerRadius: 16))
                    }
                    if people.isEmpty, groups.isEmpty {
                        Text("You have no chats yet. Start one with them in Chats first.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .padding(.vertical, 20)
                    }
                    if !groups.isEmpty { heading("Groups") }
                    ForEach(groups.filter { matches($0.name) }) { group in
                        row(.group(group.id), name: group.name) {
                            GroupAvatar(group: group, size: 40).environmentObject(GroupChatService.shared)
                        }
                    }
                    if !people.isEmpty { heading("People") }
                    ForEach(people.filter { matches(ContactsManager.shared.displayName(for: $0)) }, id: \.address) { contact in
                        row(.person(contact.address), name: ContactsManager.shared.displayName(for: contact)) {
                            KNSAvatarView(avatarURLString: nil, fallbackText: ContactsManager.shared.displayName(for: contact), size: 40, contactAddress: contact.address)
                        }
                    }
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .interactiveDismissDisabled(isSending)
        .onAppear(perform: load)
        .alert("Couldn't Send It", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: problem ?? "")
        }
    }

    private func matches(_ name: String) -> Bool {
        let typed = search.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty || name.localizedCaseInsensitiveContains(typed)
    }

    private func heading(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.headline).padding(.top, 8)
    }

    private func row<Picture: View>(_ target: MultisigChat, name: String, @ViewBuilder picture: () -> Picture) -> some View {
        Button {
            Haptics.selection()
            picked = target
        } label: {
            HStack(spacing: 12) {
                picture()
                Text(verbatim: name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Image(systemName: picked == target ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(picked == target ? .accentColor : .secondary)
            }
            .padding(12)
            .background(glassBackground(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isSending)
        .accessibilityAddTraits(picked == target ? .isSelected : [])
    }

    /// Chats by latest activity, then contacts with none. Once: a list that moved under a finger would send
    /// it to someone else.
    private func load() {
        guard people.isEmpty, groups.isEmpty else { return }
        let chats = ChatService.shared
        let own = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        let requests = Set(chats.messageRequests.map { $0.contact.address.lowercased() })
        var seen = Set<String>()
        let byActivity = chats.conversations
            .sorted { ($0.lastMessage?.timestamp ?? .distantPast) > ($1.lastMessage?.timestamp ?? .distantPast) }
            .map(\.contact)
        let others = ContactsManager.shared.contacts.sorted {
            ContactsManager.shared.displayName(for: $0).localizedCaseInsensitiveCompare(ContactsManager.shared.displayName(for: $1)) == .orderedAscending
        }
        people = (byActivity + others).filter { contact in
            let address = contact.address.lowercased()
            return address != own && !KaChatBot.isBot(contact.address) && !requests.contains(address) && seen.insert(address).inserted
        }
        groups = GroupChatService.shared.groups
        if let chat = walletId.flatMap({ MultisigManager.shared.wallet($0)?.chat }), chat.name != nil { picked = chat }
    }

    private func send() {
        guard let picked, !isSending else { return }
        isSending = true
        Task {
            do {
                try await picked.send(message, people: walletId.map { MultisigManager.shared.peopleToShare($0) } ?? [:])
                if let walletId { MultisigManager.shared.link(walletId, to: picked, chosen: true) }
                Haptics.success()
                onSent()
                dismiss()
            } catch {
                Haptics.error()
                problem = UserFacingError.message(for: error)
                isSending = false
            }
        }
    }
}

// MARK: - Everyone's keys from a chat

/// The chats where KasSigner keys were posted: picking one takes them all.
struct MultisigKeysFromChatView: View {
    let onPick: (MultisigChat) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var chats: [(chat: MultisigChat, names: [String])] = []

    var body: some View {
        SendStepScreen(title: Text("Keys from a Chat"), onCancel: { dismiss() }, continueTitle: "Done", canContinue: true) {
            dismiss()
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    SendStepQuestion(text: "Which chat are the keys in?")
                    if chats.isEmpty {
                        Text("No keys yet. Make a group chat with everyone who signs. Each of them taps Cold Storage, Multisig Wallet, Send My Key in Chat, and picks the group.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(chats, id: \.chat) { entry in
                        ActionSheetRow(title: entry.chat.name ?? "", subtitle: entry.names.joined(separator: ", "),
                                       systemImage: "key.horizontal.fill") {
                            onPick(entry.chat)
                            dismiss()
                        }
                    }
                }
                .padding(20)
            }
        }
        .onAppear {
            let all = GroupChatService.shared.groups.map { MultisigChat.group($0.id) }
                + ChatService.shared.conversations.map { MultisigChat.person($0.contact.address) }
            chats = all.compactMap { chat in
                let keys = chat.keys
                guard !keys.isEmpty else { return nil }
                return (chat, keys.map { key in
                    key.posted.isOutgoing ? AppLocalization.string("You") : key.posted.sender.map { ContactsManager.shared.displayName(for: $0) } ?? "?"
                })
            }
        }
    }
}

// MARK: - Who holds a key

/// The person behind one of a wallet's keys: the signers' group first, then everyone else.
struct MultisigPersonPicker: View {
    let walletId: UUID
    let position: Int

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = MultisigManager.shared
    @State private var members: [String] = []
    @State private var others: [String] = []
    @State private var search = ""

    private var current: String? { manager.wallet(walletId)?.people[position] }
    private var isMine: Bool { manager.wallet(walletId)?.ownPosition == position }

    var body: some View {
        SendStepScreen(title: Text("Signer"), onCancel: { dismiss() }, continueTitle: "Done", canContinue: true) {
            dismiss()
        } content: {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    SendStepQuestion(text: "Who holds this key?")
                    if let wallet = manager.wallet(walletId) {
                        Text(verbatim: MultisigText.shortKey(wallet.group.kpubs[position]))
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                    }
                    Text("The next time you send the wallet or a transaction in a chat, everyone in it sees who signs with which key, and whose turn it is.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if members.count + others.count > 8 {
                        TextField("Search", text: $search)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .padding(14)
                            .background(glassBackground(cornerRadius: 16))
                    }
                    if let own = WalletManager.shared.currentWallet?.publicAddress {
                        row(own, name: AppLocalization.string("You"), isPicked: isMine) {
                            manager.setPerson(nil, at: position, in: walletId)
                            manager.update(walletId) { $0.ownPosition = position }
                        }
                    }
                    list("In the Group", members)
                    list("Contacts", others)
                    if current != nil {
                        Button("Nobody") {
                            manager.setPerson(nil, at: position, in: walletId)
                            dismiss()
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.red)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                    }
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .onAppear(perform: load)
    }

    @ViewBuilder
    private func list(_ title: LocalizedStringKey, _ addresses: [String]) -> some View {
        let shown = addresses.filter { matches(ContactsManager.shared.displayName(for: $0)) }
        if !shown.isEmpty { Text(title).font(.headline).padding(.top, 8) }
        ForEach(shown, id: \.self) { address in
            row(address, name: ContactsManager.shared.displayName(for: address), isPicked: !isMine && current == address) {
                manager.setPerson(address, at: position, in: walletId)
            }
        }
    }

    private func matches(_ name: String) -> Bool {
        let typed = search.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty || name.localizedCaseInsensitiveContains(typed)
    }

    private func row(_ address: String, name: String, isPicked: Bool, pick: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            pick()
            dismiss()
        } label: {
            HStack(spacing: 12) {
                KNSAvatarView(avatarURLString: nil, fallbackText: name, size: 40, contactAddress: address)
                Text(verbatim: name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(isPicked ? .accentColor : .secondary)
            }
            .padding(12)
            .background(glassBackground(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }

    private func load() {
        guard members.isEmpty, others.isEmpty else { return }
        var seen = Set([WalletManager.shared.currentWallet?.publicAddress.lowercased() ?? ""])
        if case .group(let id) = manager.wallet(walletId)?.chat, let group = GroupChatService.shared.groups.first(where: { $0.id == id }) {
            members = group.members.map { $0.address.lowercased() }.filter { seen.insert($0).inserted }
        }
        others = ContactsManager.shared.contacts
            .filter { !KaChatBot.isBot($0.address) }
            .map { $0.address.lowercased() }
            .filter { seen.insert($0).inserted }
            .sorted { ContactsManager.shared.displayName(for: $0).localizedCaseInsensitiveCompare(ContactsManager.shared.displayName(for: $1)) == .orderedAscending }
    }
}
