import SwiftUI

/// The app's frosted card: the one shared helper every screen draws it with.
/// Its edge is `KPalette.hairline`, seen on white pages too (audit 2026-12-10-2 M10).
func glassBackground(cornerRadius: CGFloat) -> some View {
    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .fill(.regularMaterial)
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(KPalette.hairline, lineWidth: 0.8)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
}

/// One option in a half-sheet menu: an icon, a title, and a line saying what the option does.
///
/// The app's menus used to be popovers and confirmation dialogs of bare labels, which have room
/// for a verb and nothing else. Every half sheet of choices left (a photo's quality, Multisig's setup) is built from this,
/// so they read as the same kind of object wherever they appear.
struct ActionSheetRow: View {
    let title: String
    let subtitle: String
    let systemImage: String
    var tint: Color = .accentColor
    var isBusy: Bool = false
    var isDisabled: Bool = false
    /// An asset image in place of the SF Symbol - the Kaspa logo on "Pay in Kaspa", which every
    /// menu in the app shows with the logo rather than a stand-in glyph.
    var customIcon: Image? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Group {
                    if let customIcon {
                        customIcon
                            .resizable()
                            .scaledToFit()
                            .frame(width: 22, height: 22)
                    } else {
                        Image(systemName: systemImage)
                            .font(.scaled(size: 18, weight: .semibold))
                            .foregroundColor(tint)
                    }
                }
                .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    // Looked up, not shown verbatim: `Text(String)` skips Localizable.strings, so
                    // every action sheet read in English in all 18 other languages. A title
                    // with no translation still shows as written.
                    // Both wrap in full, never "…" (owner, 2026-11-28): the sheet holding the
                    // rows measures them (`fittedSheetDetent`), so it grows to fit instead.
                    Text(LocalizedStringKey(title))
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(tint == .accentColor ? .primary : tint)
                        .fixedSize(horizontal: false, vertical: true)
                    // an empty subtitle: the title alone (Swap's choices, owner 2026-12-01)
                    if !subtitle.isEmpty {
                        Text(LocalizedStringKey(subtitle))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if isBusy { ProgressView().controlSize(.small) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(glassBackground(cornerRadius: 16))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isBusy || isDisabled)
    }
}

/// Who reacted to one message, and with what.
///
/// The pill on a bubble shows which emoji are on it and nothing else - not how many of each, and
/// not from whom. Shared by 1:1 and group messages, which each carry their own
/// reaction snapshot type; callers map theirs into `Entry`.
struct ReactionsSheet: View {
    struct Entry: Identifiable {
        let emoji: String
        let reactorAddress: String
        var id: String { "\(emoji)-\(reactorAddress)" }
    }

    let entries: [Entry]
    let myAddress: String
    let displayName: (String) -> String
    /// KNS avatar for a reactor, when one is cached. A face is how you recognise someone in a
    /// list of names you may not have saved.
    var avatarURL: (String) -> String? = { _ in nil }

    /// One emoji and everyone who used it. A named type, not a tuple: an array of labelled
    /// tuples built by a chained map/sorted is expensive for the type checker to infer.
    private struct EmojiGroup: Identifiable {
        let emoji: String
        let reactors: [Entry]
        var id: String { emoji }
    }

    private var grouped: [EmojiGroup] {
        let byEmoji: [String: [Entry]] = Dictionary(grouping: entries, by: { $0.emoji })
        let groups: [EmojiGroup] = byEmoji.map { EmojiGroup(emoji: $0.key, reactors: $0.value) }
        return groups.sorted { $0.reactors.count > $1.reactors.count }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(grouped) { group in
                    Section {
                        ForEach(group.reactors) { entry in
                            let name = entry.reactorAddress == myAddress
                                ? "You"
                                : displayName(entry.reactorAddress)
                            HStack(spacing: 10) {
                                KNSAvatarView(
                                    avatarURLString: avatarURL(entry.reactorAddress),
                                    fallbackText: name,
                                    size: 28,
                                    contactAddress: entry.reactorAddress
                                )
                                Text(name)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    } header: {
                        HStack(spacing: 8) {
                            Text(group.emoji).font(.title3)
                            Text(group.reactors.count == 1 ? "1 person" : "\(group.reactors.count) people")
                        }
                    }
                }
            }
            .navigationTitle(entries.count == 1 ? "1 Reaction" : "\(entries.count) Reactions")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// The options button at the top right of every address page (the chatting address, each spending,
/// Cold Storage and kUSDT one): the app's panel under it (owner, 2026-12-03; a half sheet before). The
/// page draws it with `PanelMenuOverlay`.
struct AddressOptionsButton: View {
    let menu: PanelMenu
    let items: () -> [FloatingActionMenu.Item]

    var body: some View {
        PanelMenuDots(menu: menu, look: .bar, items: items)
            .background(Circle().fill(.regularMaterial).frame(width: 32, height: 32))
    }
}

/// What an address page's options offer.
enum AddressOptions {
    /// Left out where the app doesn't hold the key (Cold Storage).
    static func privateKey(_ action: @escaping () -> Void) -> FloatingActionMenu.Item {
        .init(title: "View Private Key", hint: "The key that spends this address. Never share it.",
              icon: "key.fill", showsHint: true, action: action)
    }

    static func publicKey(_ action: @escaping () -> Void) -> FloatingActionMenu.Item {
        .init(title: "View Public Key", hint: "The public half of this address, for anyone who asks for it.",
              icon: "number", showsHint: true, action: action)
    }

    /// Nothing without a page for it there.
    static func explorer(_ url: URL?) -> [FloatingActionMenu.Item] {
        guard let url else { return [] }
        return [.init(title: "View in Explorer", hint: "Opens this address on your chosen block explorer.",
                      icon: "globe", showsHint: true) { Task { @MainActor in KaChatLinkRouter.openAnywhere(url) } }]
    }
}

/// Identifiable wrapper so a plain txId can drive `.sheet(item:)`.
struct ReactionsSheetTarget: Identifiable {
    let txId: String
    var id: String { txId }
}

/// A symbol older iOS versions may not have, with one they do: a missing one is drawn as nothing.
enum SystemSymbol {
    /// Asked from anywhere, as rows are drawn.
    private static let known = NSCache<NSString, NSNumber>()

    static func name(_ symbol: String, else older: String) -> String {
        let key = symbol as NSString
        if let exists = known.object(forKey: key) { return exists.boolValue ? symbol : older }
        let exists = UIImage(systemName: symbol) != nil
        known.setObject(NSNumber(value: exists), forKey: key)
        return exists ? symbol : older
    }
}

/// A txid is already the identity of a transaction, and the property is computed, so it stays out of the Codable
/// synthesis.
extension KaspaFullTransactionResponse: Identifiable {
    var id: String { transactionId }
}

/// A transaction id made Identifiable, for `.sheet(item:)` presentations keyed on one message.
struct IdentifiedTxId: Identifiable {
    let id: String
}

/// The warning before an account is deleted, from Settings or the sign-in screen. Nothing can
/// bring the account back without its seed phrase (and passphrase), so it says that first.
struct DeleteAccountSheet: View {
    /// What goes: the Delete row's second line.
    let confirmSubtitle: String
    /// Settings only: a signed-out account on the sign-in screen has no seed phrase open to show.
    var onViewSeedPhrase: (() -> Void)? = nil
    /// This account hasn't finished the backup steps: the warning says so. Deleting stays possible
    /// (an empty account someone doesn't want shouldn't have to be backed up first).
    var notBackedUp = false
    /// Settings only: into the backup steps, in place of the seed phrase row.
    var onBackUp: (() -> Void)? = nil
    /// The account being deleted (its chatting address): the total of every address it has on this network shows above
    /// Delete, so what's on it is seen before it goes (owner, 2026-12-10).
    var accountAddress: String? = nil
    let onConfirm: () -> Void

    @Environment(\.dismiss) private var dismiss
    /// nil while it's read; `.failure` when no node or the REST API answered in time.
    @State private var balance: Result<UInt64, Error>?

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.scaled(size: 34, weight: .semibold))
                    .foregroundColor(.red)
                    .padding(.top, 24)

                Text("Delete Account")
                    .font(.headline)
                    .multilineTextAlignment(.center)

                if notBackedUp {
                    Text("This account isn't backed up. If you delete it now, it and its funds can never be recovered.")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                    if onBackUp == nil {
                        Text("To back it up first, sign in to it and tap Back Up Now.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }

                Text("Make sure your 12 or 24 words are backed up, and your passphrase too if you have one. They are the only way to recover this account and its funds.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 8)

                if accountAddress != nil {
                    totalBalanceCard
                    if let covenantsNote {
                        Text(verbatim: covenantsNote)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.orange)
                            .multilineTextAlignment(.center)
                    }
                    if let dollarsNote {
                        Text(verbatim: dollarsNote)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.orange)
                            .multilineTextAlignment(.center)
                    }
                }

                if notBackedUp, let onBackUp {
                    ActionSheetRow(
                        title: "Back Up Account",
                        subtitle: "Write down your 12 or 24 words before you delete.",
                        systemImage: "exclamationmark.shield",
                        action: onBackUp
                    )
                } else if let onViewSeedPhrase {
                    ActionSheetRow(
                        title: "View 12 or 24 Words and Passphrase",
                        subtitle: "The passphrase shows too, if this account has one.",
                        systemImage: "key",
                        action: onViewSeedPhrase
                    )
                }

                ActionSheetRow(
                    title: "Delete Account",
                    subtitle: confirmSubtitle,
                    systemImage: "trash",
                    tint: .red
                ) { dismiss(); onConfirm() }

                ActionSheetRow(
                    title: "Cancel",
                    subtitle: "Leave everything as it is.",
                    systemImage: "xmark"
                ) { dismiss() }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        // always full height (owner, 2026-11-26): the warning is never half hidden
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .task(id: accountAddress) { await readBalance() }
    }

    /// The total above is the account's addresses: Kaspa in vaults and gifts isn't on them, and read as 0 KAS (audit
    /// 2026-12-16 MON-2). Signed out, only that it has vaults is known.
    private var covenantsNote: String? {
        guard let accountAddress else { return nil }
        guard WalletManager.shared.currentWallet.map({ WalletManager.isSameAccount($0.publicAddress, accountAddress) }) == true else {
            return !VaultRecovery.setups(account: accountAddress).isEmpty || InheritanceManager.hasSavedVaults(forWalletAddress: accountAddress)
                ? AppLocalization.string("This account has vaults. Kaspa in them isn't counted here: sign in to see it.") : nil
        }
        let held = WaitingPeriodManager.shared.totalSompi.addingSaturated(InheritanceManager.shared.totalSompi)
            .addingSaturated(KaspaGiftManager.shared.lockedSompi)
        guard held > 0 else { return nil }
        return String(format: AppLocalization.string("Not counted here: %@ in Covenants."), locale: AppLocalization.locale, KaspaUnit.amount(held))
    }

    /// kUSDT isn't in the total either: how much, when it's this account and known, else that it isn't counted, when the
    /// account has ever had some (audit 2026-12-29).
    private var dollarsNote: String? {
        guard let accountAddress else { return nil }
        let wallet = TokenWallet.shared
        if WalletManager.shared.currentWallet.map({ WalletManager.isSameAccount($0.publicAddress, accountAddress) }) == true, wallet.holdingsKnown {
            let units = wallet.holdings(of: .kusdt).reduce(UInt64(0)) { $0.addingSaturated($1.units) }
            guard units > 0 else { return nil }
            return String(format: AppLocalization.string("Not counted here: %@."), locale: AppLocalization.locale,
                          TokenAmount.amount(units, token: .kusdt))
        }
        return TokenWallet.hasEverHeld(account: accountAddress) ? AppLocalization.string("kUSDT isn't counted here.") : nil
    }

    /// "Total Balance": what the account's chatting address and every spending address this phone derived for it hold.
    private var totalBalanceCard: some View {
        HStack(spacing: 12) {
            Image(systemName: SystemSymbol.name("wallet.bifold", else: "creditcard"))
                .font(.title3)
                .foregroundColor(.accentColor)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text("Total Balance")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                switch balance {
                case .success(let sompi):
                    Text(verbatim: KaspaUnit.amount(sompi))
                        .font(.title3.weight(.semibold))
                        .foregroundColor(sompi > 0 ? .primary : .secondary)
                case .failure:
                    Text("Couldn't check")
                        .font(.body)
                        .foregroundColor(.secondary)
                case nil:
                    ProgressView()
                        .frame(height: 24)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16).fill(KPalette.subtleFill))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(KPalette.hairline, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    /// Read once as the warning opens: the chatting address and every spending address this phone derived for the account
    /// (works for a signed-out account too: no key needed), on this network, from a node, else the REST API (only shown,
    /// nothing spends it), 35 s at most. An empty answer only the REST API gave is "Couldn't check", never 0 KAS.
    private func readBalance() async {
        guard let accountAddress, balance == nil else { return }
        var seen = Set<String>()
        // the chatting address on this network: an account saved on the other one keeps its own encoding, and was left
        // out (audit 2026-12-10-7 D1)
        let addresses = (WalletManager.accountAddressVariants(accountAddress)
                         + WalletManager.shared.cachedSpendingAddresses(ofAccount: accountAddress))
            .map { $0.lowercased() }
            .filter { NetworkType.isOnActiveNetwork($0) && seen.insert($0).inserted }
        // nothing to read is no answer, never 0 KAS
        guard !addresses.isEmpty else {
            balance = .failure(KasiaError.networkError("No address to check"))
            return
        }
        // 35 s: a node read alone may take 20 s before the REST API is asked (audit 2026-12-10-7 review)
        let result = await Self.readTotal(of: addresses, within: 35_000_000_000)
        // the sheet went: nothing to show
        guard !Task.isCancelled else { return }
        balance = result
    }

    /// The read or the time limit, whichever comes first, and the read is stopped then: the limit no longer waits for
    /// the read to give up (audit 2026-12-10-7). Closing the sheet stops it too.
    @MainActor
    private static func readTotal(of addresses: [String], within nanoseconds: UInt64) async -> Result<UInt64, Error> {
        let once = DeleteAccountBalanceRead()
        let read = Task { @MainActor in
            do {
                let sompi = try await Self.total(of: addresses)
                once.finish(.success(sompi))
            } catch {
                once.finish(.failure(error))
            }
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: nanoseconds)
            once.finish(.failure(CancellationError()))
        }
        once.setOnFinish {
            read.cancel()
            timer.cancel()
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in once.wait(continuation) }
        } onCancel: {
            once.finish(.failure(CancellationError()))
        }
    }

    /// Up to 500 addresses a request, one request at a time: an account can have thousands derived (audit 2026-12-10-7).
    @MainActor
    private static func total(of addresses: [String]) async throws -> UInt64 {
        var total: UInt64 = 0
        var restOnly = false
        var start = 0
        while start < addresses.count {
            try Task.checkCancellation()
            let end = min(start + 500, addresses.count)
            let read = try await NodePoolService.shared.getUtxosByAddressesSourced(Array(addresses[start..<end]))
            if read.fromRest { restOnly = true }
            let utxos = read.utxos
            // saturating: a display total never traps on a bad answer
            for utxo in utxos {
                let (next, overflow) = total.addingReportingOverflow(utxo.amount)
                total = overflow ? .max : next
            }
            start = end
        }
        // the REST API alone saying "nothing" says nothing: shown as Couldn't check before a delete, never 0 KAS
        // (CLAUDE.md, requireNodeAnswer; audit 2026-12-10-7 review)
        if total == 0, restOnly { throw KasiaError.networkError("No Kaspa node answered") }
        return total
    }
}

/// `DeleteAccountSheet.readTotal`'s one answer: the first `finish` wins, resumes the waiter once and stops the rest.
private final class DeleteAccountBalanceRead: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<UInt64, Error>?
    private var continuation: CheckedContinuation<Result<UInt64, Error>, Never>?
    private var onFinish: (() -> Void)?

    func setOnFinish(_ action: @escaping () -> Void) {
        lock.lock()
        let already = result != nil
        if !already { onFinish = action }
        lock.unlock()
        if already { action() }
    }

    func wait(_ waiter: CheckedContinuation<Result<UInt64, Error>, Never>) {
        lock.lock()
        if let result {
            lock.unlock()
            waiter.resume(returning: result)
            return
        }
        continuation = waiter
        lock.unlock()
    }

    func finish(_ answer: Result<UInt64, Error>) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        result = answer
        let waiter = continuation
        continuation = nil
        let action = onFinish
        onFinish = nil
        lock.unlock()
        action?()
        waiter?.resume(returning: answer)
    }
}

// MARK: - Sent confirmation

/// A completed Kaspa send. Identifiable on the txid so it can drive a `.sheet(item:)` directly.
struct SentTransaction: Identifiable, Equatable {
    let txId: String
    /// Amount in sompi. nil omits the amount line - a consolidation has no meaningful "to whom"
    /// or "how much" to report.
    var amountSompi: UInt64?
    /// Who it went to: a contact's name, a KNS domain, an address. nil omits the line.
    var recipient: String?

    var id: String { txId }
}

// MARK: - Message long-press menu

/// One choice in a message's hold menu (`messageActions`, MessageHold.swift): an icon, a title, and a
/// line saying what it does, for VoiceOver.
struct MessageAction: Identifiable {
    let id = UUID()
    let title: String
    let subtitle: String
    let systemImage: String
    var tint: Color = .accentColor
    let action: () -> Void

    // The rows every kind of bubble shares, worded once so a Reply reads the same on a photo,
    // a voice note and a line of text.
    static func reply(_ action: @escaping () -> Void) -> MessageAction {
        MessageAction(title: "Reply", subtitle: "Quotes this message above your reply.", systemImage: "arrowshape.turn.up.left", action: action)
    }
    static func edit(_ action: @escaping () -> Void) -> MessageAction {
        MessageAction(title: "Edit", subtitle: "Changes the text. Everyone sees the new version.", systemImage: "pencil", action: action)
    }
    static func deleteForEveryone(_ action: @escaping () -> Void) -> MessageAction {
        MessageAction(title: "Delete for Everyone", subtitle: "Removes it from this room for everyone using K.", systemImage: "trash", tint: .red, action: action)
    }
    static func copyMessage(_ action: @escaping () -> Void) -> MessageAction {
        MessageAction(title: "Copy Message", subtitle: "Copies the text to your clipboard.", systemImage: "doc.on.doc", action: action)
    }
    static func copyLink(_ action: @escaping () -> Void) -> MessageAction {
        MessageAction(title: "Copy Link", subtitle: "Copies the address to your clipboard.", systemImage: "link", action: action)
    }
    static func explorer(_ url: URL) -> MessageAction {
        MessageAction(title: "View in Explorer", subtitle: "Opens this transaction in the block explorer.", systemImage: "safari") {
            // K Explorer's own links open inside K, never through iOS (audit 2026-12-10-6)
            Task { @MainActor in KaChatLinkRouter.openAnywhere(url) }
        }
    }
    static func reactions(count: Int, _ action: @escaping () -> Void) -> MessageAction {
        MessageAction(title: String(format: AppLocalization.string("Reactions (%lld)"), count), subtitle: "Who reacted, and with what.", systemImage: "heart", action: action)
    }
    static func retry(_ action: @escaping () -> Void) -> MessageAction {
        MessageAction(title: "Retry Send", subtitle: "Sends this message again.", systemImage: "arrow.clockwise", action: action)
    }
    static func select(_ action: @escaping () -> Void) -> MessageAction {
        MessageAction(title: "Select", subtitle: "Pick several messages at once.", systemImage: "checkmark.circle", action: action)
    }
    // KaPosts and Public Chats rooms (from KaPost, 2026-11-21)
    static func report(_ action: @escaping () -> Void) -> MessageAction {
        MessageAction(title: "Report", subtitle: "Report abusive or objectionable content. Opens an email with this message attached.", systemImage: "flag", action: action)
    }
    static func openLink(_ action: @escaping () -> Void) -> MessageAction {
        MessageAction(title: "Open Link", subtitle: "Opens it in your browser.", systemImage: "safari", action: action)
    }
    static func translate(into language: String, _ action: @escaping () -> Void) -> MessageAction {
        MessageAction(title: "Translate", subtitle: String(format: AppLocalization.string("Shows this message in %@."), language), systemImage: "character.bubble", action: action)
    }
    static func showOriginal(_ action: @escaping () -> Void) -> MessageAction {
        MessageAction(title: "Show Original", subtitle: "Back to the text as it was sent.", systemImage: "arrow.uturn.backward", action: action)
    }
    static func showTranslation(_ action: @escaping () -> Void) -> MessageAction {
        MessageAction(title: "Show Translation", subtitle: "The translated text again.", systemImage: "character.bubble", action: action)
    }
}

// MARK: - Coin list failure

/// In place of an empty coin list when the node could not be asked. An outage used to render
/// as "no coins", which is the wrong thing to believe.
struct UtxoLoadFailureRow: View {
    let detail: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Couldn't load the coins at this address", systemImage: "exclamationmark.triangle")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.red)
            Text(detail)
                .font(.caption)
                .foregroundColor(.secondary)
            Button("Try Again", action: retry)
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Type that follows the user's text size

extension Font {
    /// A fixed point size, scaled by the user's Dynamic Type setting the way the system text
    /// styles are. 173 places in the views set a point size directly and stayed that size
    /// however large the person set their text; this keeps the design's proportions and
    /// grows with the setting.
    static func scaled(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(size: UIFontMetrics.default.scaledValue(for: size), weight: weight, design: design)
    }
}

// MARK: - Delivery status

/// The state of an outgoing message, said in words next to its glyph: "Sending", "Sent",
/// "Failed · Tap to retry". The glyph alone was a colour-coded dot that VoiceOver read as
/// nothing and a colour-blind reader could not tell apart. `retry` makes the failed state a
/// button.
/// The line under a message: its time, and - for your own messages - the delivery status right
/// after it ("10:57  ✓ Sent"). Every chat shows this under every message; it replaced the
/// swipe-left-to-reveal times (5.2).
struct MessageTimeLine<Status: View>: View {
    let date: Date
    /// In a long feed, a message from another day says which ("Yesterday,
    /// 9:41 AM", "Sep 28, 9:41 AM"). Threads keep the bare time under their day separators.
    var showsDay: Bool = false
    @ViewBuilder var status: () -> Status

    var body: some View {
        HStack(spacing: 6) {
            status()
            Text(text)
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }

    private var text: String {
        let time = SharedFormatting.chatTime.string(from: date)
        guard showsDay, !Calendar.current.isDateInToday(date) else { return time }
        let day = Calendar.current.isDateInYesterday(date)
            ? AppLocalization.string("Yesterday")
            : SharedFormatting.chatDayLabel(date)
        return "\(day), \(time)"
    }
}

struct DeliveryStatusLabel: View {
    enum Status {
        /// `unconfirmed`: our send whose outcome is unknown. It may have landed, so no Retry.
        case pending, sent, failed, warning, unconfirmed

        init(_ status: ChatMessage.DeliveryStatus, isOutgoing: Bool) {
            switch status {
            case .sent: self = .sent
            case .pending: self = .pending
            case .failed: self = .failed
            case .warning: self = isOutgoing ? .unconfirmed : .warning
            }
        }
    }

    let status: Status
    var retry: (() -> Void)? = nil
    /// The chat list's smaller, secondary rendering.
    var compact: Bool = false

    var body: some View {
        if status == .failed, let retry {
            Button(action: retry) { content }
                .buttonStyle(.plain)
                .accessibilityLabel("Failed to send. Tap to retry.")
        } else {
            content.accessibilityLabel(Text(LocalizedStringKey(accessibilityText)))
        }
    }

    private var content: some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
            Text(LocalizedStringKey(text))
        }
        .font(.caption2)
        .foregroundColor(color)
    }

    private var icon: String {
        switch status {
        case .sent: return compact ? "checkmark" : "checkmark.circle.fill"
        case .pending: return "clock"
        case .failed: return "exclamationmark.circle.fill"
        case .warning: return "exclamationmark.circle.fill"
        case .unconfirmed: return "questionmark.circle"
        }
    }

    private var text: String {
        switch status {
        case .sent: return "Sent"
        case .pending: return "Sending"
        case .failed: return retry == nil ? "Failed" : "Failed · Tap to retry"
        case .warning: return "Needs attention"
        case .unconfirmed: return "Not confirmed"
        }
    }

    private var color: Color {
        switch status {
        case .sent: return compact ? .secondary : .green
        case .pending: return .secondary
        case .failed: return .red
        case .warning, .unconfirmed: return .orange
        }
    }

    private var accessibilityText: String {
        switch status {
        case .sent: return "Sent"
        case .pending: return "Sending"
        case .failed: return "Failed to send"
        case .warning: return "Needs attention"
        case .unconfirmed: return "Not confirmed yet. It may still go through."
        }
    }
}

// MARK: - Chat header tap band

/// The header row over a 1:1 or group thread: the avatar-over-name chip, centred
/// in a full-width band. Taps over the chip - and a margin either side of it - open the info
/// screen; taps on the dead space further out jump to the first message.
///
/// The chip's own Button is not enough. The row is pulled up into the navigation bar's row,
/// so the avatar sits inside the bar, and taps there reached the band behind the chip instead
/// of the chip - tapping the avatar jumped to the top of the thread. The band now decides by
/// where the tap landed, so wherever a tap on the chip ends up, it opens the info screen.
///
/// The band alone still missed the avatar's top half: that part is drawn inside the navigation
/// bar, and the bar takes the touch before anything underneath sees it. An invisible principal
/// item fills the bar's middle, over the avatar, and opens the info screen too.
private struct ChatHeaderTapBand: ViewModifier {
    let onChip: () -> Void
    let onBand: () -> Void
    @State private var chipWidth: CGFloat = 0

    /// Extra reach either side of the chip, so a tap just off the pill still counts.
    private let chipMargin: CGFloat = 40
    /// Pressed through the bar's tap area (the photo's half): the chip dims there too.
    @State private var barPressed = false

    func body(content: Content) -> some View {
        content
            .opacity(barPressed ? 0.6 : 1)
            .scaleEffect(barPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: barPressed)
            .background(
                GeometryReader { chip in
                    Color.clear.preference(key: ChatHeaderChipWidthKey.self, value: chip.size.width)
                }
            )
            .onPreferenceChange(ChatHeaderChipWidthKey.self) { chipWidth = $0 }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    // The photo half of the chip sits inside the navigation bar, which takes the
                    // touches there: this catches them. A press (not just a tap) so the chip
                    // answers the moment a finger lands, and a small slide still counts
                    // (2026-11-24: "hard to click, sometimes no click happens").
                    Color.clear
                        .frame(width: max(chipWidth, 120) + chipMargin * 2, height: 44)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { _ in if !barPressed { barPressed = true } }
                                .onEnded { value in
                                    barPressed = false
                                    if abs(value.translation.width) < 30, abs(value.translation.height) < 30 {
                                        Haptics.selection()
                                        onChip()
                                    }
                                }
                        )
                        // the chip below already says what this does
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity)
            // A BACKGROUND, not a ZStack layer: `Color.clear` in a ZStack is flexible in both
            // axes and would size the whole inset to the proposed height, swallowing the screen.
            // As a background it takes exactly the row's frame.
            .background(
                GeometryReader { band in
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            SpatialTapGesture().onEnded { tap in
                                let reach = chipWidth / 2 + chipMargin
                                if abs(tap.location.x - band.size.width / 2) <= reach {
                                    Haptics.selection()
                                    onChip()
                                } else {
                                    onBand()
                                }
                            }
                        )
                        .accessibilityLabel(Text("Go to the first message"))
                        .accessibilityAddTraits(.isButton)
                }
            )
    }
}

private struct ChatHeaderChipWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

extension View {
    /// Centres a chat header chip in a full-width tap band - see `ChatHeaderTapBand`.
    func chatHeaderTapBand(onChip: @escaping () -> Void, onBand: @escaping () -> Void) -> some View {
        modifier(ChatHeaderTapBand(onChip: onChip, onBand: onBand))
    }
}

// MARK: - Fixed list header

/// A dock tab's title, and its list's search field, drawn above the list so neither scrolls away. The
/// system's large title collapsed into the navigation bar on a scroll, where the balance (the
/// toolbar's principal item) took its place, so it came back from another tab with no title. The
/// screen sets `.navigationBarTitleDisplayMode(.inline)` and keeps a principal item, so the bar
/// doesn't show the title a second time.
struct PinnedListHeader: View {
    let title: LocalizedStringKey
    /// Nil on a screen with nothing to search (Settings).
    var search: Binding<String>? = nil
    var prompt: LocalizedStringKey = ""
    var showsSearch = true
    /// In place of the title (Chats' filter, `TitlePicker`).
    var titleView: AnyView? = nil
    /// Chats' field is always there with no Cancel beside it (owner, 2026-12-25): the keyboard's Search key or a
    /// scroll puts the keyboard away, the field's own x clears it.
    var showsCancel = true

    @FocusState private var searchFocused: Bool

    var body: some View {
        // no backup card here: it's on Profile only (owner's call, 2026-11-23)
        titleAndSearch
    }

    private var titleAndSearch: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if let titleView {
                    titleView
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(title)
                        .font(.largeTitle.weight(.bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
            if showsSearch, let search {
                HStack(spacing: 10) {
                    searchField(search)
                    if showsCancel, searchFocused {
                        Button("Cancel") {
                            search.wrappedValue = ""
                            searchFocused = false
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func searchField(_ search: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
            TextField(prompt, text: search)
                .focused($searchFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if !search.wrappedValue.isEmpty {
                Button {
                    search.wrappedValue = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalization.string("Clear"))  // (audit 2026-12-10-3 L11)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Capsule().fill(Color(.tertiarySystemFill)))
    }
}

// MARK: - Title picker

/// A screen's title that is also its filter (owner, 2026-12-02): tap it for a menu of what to show, or
/// hold it, slide to one and let go. The tab beside it names the one you're in. Posts' feeds and the
/// Chats list use it; it replaced their cycle buttons, which made you tap through the ones in between.
/// The menu is the action button's panel, never the system's glass one: the screen draws it over
/// everything with `PanelMenuOverlay`, sharing one `PanelMenu`.
struct TitlePicker<Option: Hashable>: View {
    let title: LocalizedStringKey
    let options: [Option]
    @Binding var selection: Option
    /// An option's name, a localization key.
    let name: (Option) -> String
    let icon: (Option) -> String
    let menu: PanelMenu

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.largeTitle.weight(.bold))
                    .foregroundColor(.primary)
                Image(systemName: "chevron.down")
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(.secondary)
            }
            .fixedSize()
            Text(LocalizedStringKey(name(selection)))
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.accentColor)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.accentColor.opacity(0.15)))
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(LocalizedStringKey(name(selection))))
        .accessibilityHint(Text("Choose what to show"))
        .accessibilityAddTraits(.isButton)
        .contentShape(Rectangle())
        // last, so its accessibility action is on the element above
        .panelMenuPress(menu, placement: .below, selected: name(selection)) { choices }
    }

    private var choices: [FloatingActionMenu.Item] {
        options.map { option in
            FloatingActionMenu.Item(title: name(option), icon: icon(option)) {
                guard option != selection else { return }
                withAnimation(.easeInOut(duration: 0.25)) { selection = option }
            }
        }
    }
}

// MARK: - Panel menu

extension View {
    /// Makes this the button of a `PanelMenu`: tap it and then a choice, or hold it, slide to a choice
    /// and let go. The screen draws the panel over everything with `PanelMenuOverlay`. `onOpen` runs
    /// first (the message box's keyboard going down).
    func panelMenuPress(_ menu: PanelMenu, placement: PanelMenu.Placement, selected: String? = nil,
                        onOpen: @escaping () -> Void = {},
                        items: @escaping () -> [FloatingActionMenu.Item]) -> some View {
        modifier(PanelMenuPress(menu: menu, placement: placement, selected: selected, onOpen: onOpen, items: items))
    }
}

extension View {
    /// A `PanelMenu`'s button inside a scroll view (Arcade > Chess's Play, audit M13): a tap, or a hold,
    /// opens the panel and a tap picks. No press gesture of its own, so a scroll or a pull to refresh that
    /// starts on it is the scroll's.
    func panelMenuTap(_ menu: PanelMenu, placement: PanelMenu.Placement,
                      items: @escaping () -> [FloatingActionMenu.Item]) -> some View {
        modifier(PanelMenuTap(menu: menu, placement: placement, items: items))
    }
}

private struct PanelMenuTap: ViewModifier {
    let menu: PanelMenu
    let placement: PanelMenu.Placement
    let items: () -> [FloatingActionMenu.Item]

    @State private var frame: CGRect = .zero

    func body(content: Content) -> some View {
        content
            .background(GeometryReader { geo in
                Color.clear
                    .onAppear { frame = geo.frame(in: .global) }
                    .onChange(of: geo.frame(in: .global)) { moved in
                        frame = moved
                        menu.follow(moved)
                    }
            })
            .onTapGesture { open() }
            .onLongPressGesture(minimumDuration: 0.3) { open() }
            .accessibilityAction { open() }
    }

    private func open() {
        guard !menu.isOpen else { return }
        Haptics.impact(.light)
        menu.open(items(), selected: nil, at: frame, placement: placement)
    }
}

private struct PanelMenuPress: ViewModifier {
    let menu: PanelMenu
    let placement: PanelMenu.Placement
    let selected: String?
    let onOpen: () -> Void
    let items: () -> [FloatingActionMenu.Item]

    @State private var frame: CGRect = .zero
    @State private var holdTask: Task<Void, Never>?
    @State private var sliding = false
    /// Back to false by itself however the press ends, a cancelled one included.
    @GestureState private var pressing = false

    func body(content: Content) -> some View {
        content
            .background(GeometryReader { geo in
                Color.clear
                    .onAppear { frame = geo.frame(in: .global) }
                    .onChange(of: geo.frame(in: .global)) { moved in
                        frame = moved
                        // the keyboard went down under an open panel: it follows its button
                        menu.follow(moved)
                    }
            })
            .opacity(pressing ? 0.6 : 1)
            .animation(.easeOut(duration: 0.12), value: pressing)
            .gesture(press)
            .onChange(of: pressing) { down in
                guard !down else { return }
                // after the gesture's own end; a cancelled press only gets here
                DispatchQueue.main.async {
                    holdTask?.cancel()
                    holdTask = nil
                    sliding = false
                    menu.slide(to: nil)
                }
            }
            .accessibilityAction { open() }
    }

    private var press: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($pressing) { _, state, _ in state = true }
            .onChanged { value in
                if holdTask == nil {
                    holdTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 220_000_000)
                        guard !Task.isCancelled else { return }
                        beginSliding()
                    }
                }
                let distance = hypot(value.translation.width, value.translation.height)
                if !sliding, distance > 10 { beginSliding() }
                // Nothing lights up until the finger has moved: a panel can come to rest under it.
                if sliding { menu.slide(to: distance > Self.picksFrom ? value.location : nil) }
            }
            .onEnded { value in
                holdTask?.cancel()
                holdTask = nil
                guard sliding else { open(); return }
                sliding = false
                let distance = hypot(value.translation.width, value.translation.height)
                menu.release(at: distance > Self.picksFrom ? value.location : nil, movedAway: distance > 40)
            }
    }

    private static let picksFrom: CGFloat = 16

    private func beginSliding() {
        guard !sliding else { return }
        sliding = true
        open()
    }

    private func open() {
        guard !menu.isOpen else { return }
        Haptics.impact(.light)
        onOpen()
        menu.open(items(), selected: selected, at: frame, placement: placement)
    }
}

/// One panel at a time, app-wide (audit 2026-12-05-2 M11): a question doesn't cover the navigation bar, so
/// without this a bar button's panel could open over another one already up. A panel menu or question
/// that tries to open while another is up is refused (its binding put back); a notice still shows.
@MainActor
final class PanelPresence {
    static let shared = PanelPresence()

    private weak var holder: AnyObject?
    private var holderIsUp: () -> Bool = { false }

    /// True when `who` may show its panel: nothing else is up (or it's `who`'s own).
    func claim(_ who: AnyObject, isUp: @escaping () -> Bool) -> Bool {
        if let holder, holder !== who, holderIsUp() { return false }
        holder = who
        holderIsUp = isUp
        return true
    }

    func release(_ who: AnyObject) {
        guard holder === who else { return }
        holder = nil
        holderIsUp = { false }
    }

    /// A panel menu or question is up somewhere (the starter tips wait for it, audit 2026-12-10 L1).
    var isAnyUp: Bool { holder != nil && holderIsUp() }
}

/// What a panel drawn by a SwiftUI value (a question, an action button) holds its place with.
final class PanelSlot {
    var isUp = false {
        didSet { if isUp { raisedAt = Date() } }
    }
    private var raisedAt = Date.distantPast
    /// Behind a question's panel (`PanelSlotProbe`): whether the panel is really on screen.
    weak var probe: UIView?

    /// A question holds the place only while someone can see it. One raised on a screen that isn't showing (Posts' error
    /// under another tab, a screen beneath a pushed chat) held it unseen, and every question asked elsewhere was refused
    /// without a word: a chat's trash did nothing (owner, 2026-12-25).
    @MainActor var isSeen: Bool {
        guard isUp else { return false }
        // just raised: not laid out yet
        guard Date().timeIntervalSince(raisedAt) > 0.6 else { return true }
        guard let probe else { return false }
        return Self.isOnTop(probe)
    }

    /// On screen, with no sheet or cover over its own screen.
    @MainActor static func isOnTop(_ probe: UIView) -> Bool {
        guard let window = probe.window else { return false }
        // covered by a sheet or cover over its own screen; one drawn straight over the window isn't
        var chain: [UIViewController] = []
        var next = window.rootViewController
        while let controller = next, !controller.isBeingDismissed {
            chain.append(controller)
            next = controller.presentedViewController
        }
        guard let top = chain.last, !probe.isDescendant(of: top.view) else { return true }
        return !chain.contains { probe.isDescendant(of: $0.view) }
    }
}

private struct PanelSlotProbe: UIViewRepresentable {
    let slot: PanelSlot

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        slot.probe = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { slot.probe = view }
}

/// Behind a pop-up's panel: while it's up, only the panel takes touches (owner, 2026-12-25: a pop-up closes only from one of
/// its options). The dimmed backdrop is under the bars, so Back, the dock and a swipe back went past it and took the
/// pop-up with them. What stops them is asked at each touch, and goes with the panel: it can't be left behind.
struct PanelGuard: UIViewRepresentable {
    let isUp: @MainActor () -> Bool

    func makeUIView(context: Context) -> GuardView {
        let view = GuardView()
        view.isUserInteractionEnabled = false
        view.isUp = isUp
        return view
    }

    func updateUIView(_ view: GuardView, context: Context) { view.isUp = isUp }

    /// The panel's own place, which stays open.
    final class GuardView: UIView {
        var isUp: @MainActor () -> Bool = { false }
        private let shield = Shield()
        private let swipes = SwipeStop()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            shield.removeFromSuperview()
            swipes.view?.removeGestureRecognizer(swipes)
            guard let window else { return }
            shield.panel = self
            shield.frame = window.bounds
            shield.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            window.addSubview(shield)
            swipes.panel = self
            swipes.delegate = swipes
            window.addGestureRecognizer(swipes)
        }

        /// The panel's frame in the window while it's really up; nil lets everything through.
        fileprivate var openFrame: CGRect? {
            guard let window, isUp(), PanelSlot.isOnTop(self) else { return nil }
            let frame = convert(bounds, to: window)
            return frame.width > 1 && frame.height > 1 ? frame : nil
        }
    }

    /// Over the whole window, bars included: takes every touch outside the panel and does nothing with it.
    private final class Shield: UIView {
        weak var panel: GuardView?

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            guard let open = panel?.openFrame else { return false }
            return !open.contains(convert(point, to: nil))
        }
    }

    /// A sideways swipe that starts on the panel itself: the swipe back waits for this one, which takes it.
    private final class SwipeStop: UIGestureRecognizer, UIGestureRecognizerDelegate {
        weak var panel: GuardView?
        private var start: CGPoint = .zero

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            guard state == .possible, panel?.openFrame != nil, let touch = touches.first else { state = .failed; return }
            start = touch.location(in: nil)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            guard let touch = touches.first else { return }
            if state == .began || state == .changed { state = .changed; return }
            guard state == .possible else { return }
            let point = touch.location(in: nil)
            let x = abs(point.x - start.x), y = abs(point.y - start.y)
            guard max(x, y) > 6 else { return }
            state = x > y ? .began : .failed
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            state = state == .possible ? .failed : .ended
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            state = state == .possible ? .failed : .cancelled
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer && panel?.openFrame != nil
        }
    }
}

/// A panel's title, note or row: a localization key is translated, anything else (a name someone chose)
/// is drawn as it is, never read as Markdown or as another string's key (audit 2026-12-05-2 L16).
func panelText(_ text: String) -> Text {
    guard !text.isEmpty else { return Text(verbatim: "") }
    let missing = "\u{1}panel-missing"
    let found = AppLocalization.bundle.localizedString(forKey: text, value: missing, table: nil)
    if found == missing, Bundle.main.localizedString(forKey: text, value: missing, table: nil) == missing {
        return Text(verbatim: text)
    }
    return Text(LocalizedStringKey(text))
}

/// An open panel menu, shared by its button (`panelMenuPress`: a title, a message's +) and the overlay
/// that draws it. Hold it in `@State`: only the overlay follows it, so opening it redraws nothing behind.
@MainActor
final class PanelMenu: ObservableObject {
    @Published private(set) var items: [FloatingActionMenu.Item] = []
    @Published private(set) var selected: String?
    @Published private(set) var isOpen = false
    /// The choice under a finger still down.
    @Published private(set) var highlighted: String?
    /// Below its button from the leading edge (a title), above it from the trailing one (a composer's +),
    /// or from the trailing one on whichever side has the room (a card's ⋮).
    enum Placement { case below, above, card }
    /// What an open panel asks, over its rows (Remove?): localization keys.
    struct Question: Equatable {
        let title: String
        let note: String
        /// Orange, with a warning sign, under the note (Storage's sync trouble).
        var warning = ""
        /// A pop-up, not a menu with a note: only one of its choices closes it, never a tap outside (owner, 2026-12-25).
        var mustAnswer = false
    }
    @Published private(set) var question: Question?
    @Published private(set) var placement: Placement = .below
    /// The button's place, in the window.
    @Published private(set) var buttonFrame: CGRect = .zero
    /// The panel's place in the window, and its rows' in it.
    var panelFrame: CGRect = .zero
    var rowFrames: [String: CGRect] = [:]
    /// The rows a choice's own (`next`) took the place of.
    private var before: [FloatingActionMenu.Item]?
    /// The open panel has changed its rows: its new height eases in.
    private(set) var hasStepped = false
    /// When it last did: the second tap of a double tap would land on whatever row came up there.
    private var steppedAt = Date.distantPast

    func open(_ items: [FloatingActionMenu.Item], selected: String?, at frame: CGRect, placement: Placement, question: Question? = nil) {
        // another panel is up: this one waits its turn (M11)
        guard PanelPresence.shared.claim(self, isUp: { [weak self] in self?.isOpen ?? false }) else { return }
        self.items = items
        self.question = question
        self.selected = selected
        self.placement = placement
        before = nil
        hasStepped = false
        buttonFrame = frame
        highlighted = nil
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { isOpen = true }
    }

    func follow(_ frame: CGRect) {
        guard isOpen, frame != buttonFrame else { return }
        withAnimation(.easeOut(duration: 0.25)) { buttonFrame = frame }
    }

    func close() {
        guard isOpen else { return }
        highlighted = nil
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { isOpen = false }
        PanelPresence.shared.release(self)
    }

    /// The screen's choices changed while the panel is up (a balance came in, audit M10): the rows on show
    /// are drawn again from them, a choice's next step too.
    func refresh(_ newItems: [FloatingActionMenu.Item]) {
        guard isOpen, question == nil else { return }
        if before != nil {
            guard let back = items.first(where: \.isBack),
                  let parent = newItems.first(where: { $0.title == back.title }),
                  let next = parent.next else { return }
            before = newItems
            items = [back] + next
        } else {
            items = newItems
        }
    }

    func slide(to point: CGPoint?) {
        let under = point.flatMap { item(at: $0) }.flatMap { $0.isDisabled ? nil : $0.id }
        guard under != highlighted else { return }
        if under != nil { Haptics.selection() }
        highlighted = under
    }

    /// On a choice it's picked; away from them all it closes; on the button the menu stays, to be tapped.
    func release(at point: CGPoint?, movedAway: Bool) {
        if let item = point.flatMap({ item(at: $0) }) { pick(item) } else if movedAway { close() }
    }

    func pick(_ item: FloatingActionMenu.Item) {
        guard !item.isDisabled, Date().timeIntervalSince(steppedAt) > 0.4 else { return }
        Haptics.impact(.light)
        if item.isBack {
            step(to: before ?? items)
            before = nil
            return
        }
        if let next = item.next {
            before = items
            let back = FloatingActionMenu.Item(title: item.title, hint: item.nextNote, icon: "chevron.backward",
                                               showsHint: !item.nextNote.isEmpty, isBack: true)
            step(to: [back] + next)
            return
        }
        close()
        item.action()
    }

    private func step(to rows: [FloatingActionMenu.Item]) {
        highlighted = nil
        hasStepped = true
        steppedAt = Date()
        withAnimation(Self.stepping) { items = rows }
    }

    static let stepping = Animation.spring(response: 0.3, dampingFraction: 0.9)

    private func item(at point: CGPoint) -> FloatingActionMenu.Item? {
        guard isOpen, panelFrame.insetBy(dx: -24, dy: 0).contains(point) else { return nil }
        let y = point.y - panelFrame.minY
        return items.first { item in
            guard let frame = rowFrames[item.id] else { return false }
            return y >= frame.minY - 1 && y <= frame.maxY + 1
        }
    }
}

/// Draws a panel menu over the screen, growing out of its button. Lay it over the whole screen.
struct PanelMenuOverlay: View {
    @ObservedObject var menu: PanelMenu
    @Environment(\.hubSectionHidden) private var hubHidden
    /// K's language's direction, for the panel's own rows; it's placed by window frames, left to right.
    @Environment(\.layoutDirection) private var appDirection

    @State private var panelHeight: CGFloat = 0

    /// Asked at each touch, holding on to nothing.
    private static func mustAnswer(_ menu: PanelMenu) -> @MainActor () -> Bool {
        { [weak menu] in menu?.isOpen == true && menu?.question?.mustAnswer == true }
    }

    /// Wider for rows with a line under their name.
    private var width: CGFloat { menu.question != nil || menu.items.contains { $0.showsHint } ? 310 : 236 }

    var body: some View {
        GeometryReader { geo in
            let area = geo.frame(in: .global)
            let button = menu.buttonFrame.offsetBy(dx: -area.minX, dy: -area.minY)
            let trailing = menu.placement != .below
            let above = menu.placement == .above || (menu.placement == .card && button.midY > area.height * 0.55)
            let room = above ? button.minY - 16 : area.height - button.maxY - 14
            let x = min(max(trailing ? button.maxX - width : button.minX, 16), max(16, area.width - width - 16))
            let y = above ? max(8, button.minY - 8 - panelHeight) : max(0, button.maxY + 6)
            ZStack(alignment: .topLeading) {
                // a tap outside closes a menu, never a question
                Color.black.opacity(menu.isOpen ? 0.35 : 0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { if menu.question?.mustAnswer != true { menu.close() } }
                    .accessibilityHidden(true)
                FloatingActionPanel(items: menu.items, width: width, highlighted: menu.highlighted,
                                    selected: menu.selected, maxHeight: max(120, room), question: menu.question) { menu.pick($0) }
                    .environment(\.layoutDirection, appDirection)
                    .onPreferenceChange(FloatingActionRowFrames.self) { menu.rowFrames = $0 }
                    .background(PanelGuard(isUp: Self.mustAnswer(menu)))
                    .background(GeometryReader { panel in
                        // Where it rests, as one value taken from the change itself: values the closure
                        // captured are the last pass's, so a panel that moved (the keyboard going down)
                        // picked the row that was there before.
                        let rest = CGRect(x: area.minX + x, y: area.minY + y, width: panel.size.width, height: panel.size.height)
                        Color.clear
                            .onAppear { note(rest) }
                            .onChange(of: rest) { note($0) }
                    })
                    .scaleEffect(menu.isOpen ? 1 : 0.4, anchor: UnitPoint(x: trailing ? 1 : 0, y: above ? 1 : 0))
                    .opacity(menu.isOpen ? 1 : 0)
                    .offset(x: x, y: y)
                    .accessibilityHidden(!menu.isOpen)
                    // VoiceOver stays in the open panel, and the two-finger scrub closes it (L22)
                    .accessibilityAddTraits(menu.isOpen ? .isModal : [])
                    .accessibilityAction(.escape) { menu.close() }
            }
            .frame(width: area.width, height: area.height, alignment: .topLeading)
        }
        // The offsets are window (physical) coordinates: never mirrored in a right-to-left
        // language (audit 2026-12-10-3 L10).
        .environment(\.layoutDirection, .leftToRight)
        // always in the tree, taking taps as soon as it opens (audit 2026-12-10-5 L7)
        .allowsHitTesting(menu.isOpen)
        .onDisappear { menu.close() }
        .onChange(of: hubHidden) { hidden in if hidden { menu.close() } }
    }

    private func note(_ rest: CGRect) {
        if abs(rest.height - panelHeight) > 0.5 {
            withAnimation(menu.hasStepped ? PanelMenu.stepping : nil) { panelHeight = rest.height }
        }
        menu.panelFrame = rest
    }
}

/// A card's ⋮ in a list (owner, 2026-12-03; a half sheet before): tap it, or hold it and slide to a
/// choice. In UIKit for the touches, as a pinned chat's circle: the list still scrolls from it, and the
/// card under it isn't tapped. The screen draws the panel with `PanelMenuOverlay`.
struct PanelMenuDots: View {
    let menu: PanelMenu
    /// A card's ⋮, the options in a navigation bar (level, in the bar's color), or a card's red trash.
    enum Look { case card, bar, trash }
    var look: Look = .card
    /// Asked over the rows. A hold does nothing then: the answer is always a tap of its own.
    var question: PanelMenu.Question? = nil
    let items: () -> [FloatingActionMenu.Item]

    var body: some View {
        Dots(menu: menu, look: look, question: question, items: items)
            // a finger's width to press, in the dots' own space
            .frame(width: 44, height: 44)
            .padding(-7)
    }

    private struct Dots: UIViewRepresentable {
        let menu: PanelMenu
        let look: Look
        let question: PanelMenu.Question?
        let items: () -> [FloatingActionMenu.Item]

        func makeUIView(context: Context) -> DotsView {
            let view = DotsView()
            view.setUp(look, holds: question == nil)
            updateUIView(view, context: context)
            return view
        }

        func updateUIView(_ view: DotsView, context: Context) {
            view.menu = menu
            view.items = items
            view.question = question
            view.accessibilityLabel = AppLocalization.string(look == .bar ? "Address Actions" : look == .trash ? "Remove" : "More")
        }
    }

    private final class DotsView: UIView {
        var menu: PanelMenu?
        var items: () -> [FloatingActionMenu.Item] = { [] }
        var question: PanelMenu.Question?
        private let dots = UIImageView()
        private var start: CGPoint = .zero

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isAccessibilityElement = true
            accessibilityTraits = .button
            dots.contentMode = .center
            addSubview(dots)
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(open)))
        }

        required init?(coder: NSCoder) { nil }

        func setUp(_ look: Look, holds: Bool) {
            let size: UIImage.SymbolConfiguration
            switch look {
            case .card: size = .init(pointSize: 18, weight: .bold)
            case .bar: size = .init(pointSize: 17, weight: .regular)
            case .trash: size = .init(pointSize: 16, weight: .semibold)
            }
            dots.image = UIImage(systemName: look == .trash ? "trash" : "ellipsis", withConfiguration: size)
            dots.tintColor = look == .card ? .secondaryLabel : look == .bar ? UIColor(Color.accentColor) : .systemRed
            dots.transform = look == .card ? CGAffineTransform(rotationAngle: .pi / 2) : .identity
            guard holds else { return }
            let press = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
            press.minimumPressDuration = 0.22
            addGestureRecognizer(press)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            dots.bounds = bounds
            dots.center = CGPoint(x: bounds.midX, y: bounds.midY)
        }

        override func accessibilityActivate() -> Bool {
            open()
            return true
        }

        @objc private func open() {
            guard let menu else { return }
            // a bar's isn't covered by the open panel: tapped again, it closes
            guard !menu.isOpen else { menu.close(); return }
            Haptics.impact(.light)
            menu.open(items(), selected: nil, at: convert(bounds.insetBy(dx: 7, dy: 7), to: nil), placement: .card, question: question)
        }

        @objc private func held(_ press: UILongPressGestureRecognizer) {
            let point = press.location(in: nil)
            let distance = hypot(point.x - start.x, point.y - start.y)
            switch press.state {
            case .began:
                start = point
                open()
            case .changed: menu?.slide(to: distance > 16 ? point : nil)
            case .ended: menu?.release(at: distance > 16 ? point : nil, movedAway: distance > 40)
            // a call or the like: the menu stays, nothing picked
            case .cancelled: menu?.slide(to: nil)
            default: break
            }
        }

        // Not passed on: the card's row would take the touch as its own tap.
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { dots.alpha = 0.4 }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { dots.alpha = 1 }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { dots.alpha = 1 }
    }
}

// MARK: - Panel question

extension View {
    /// An alert in the app's panel (owner, 2026-12-03), in the middle of the screen: for a question or a notice no
    /// button on screen asks for. Only one of its choices closes it, never a tap outside (owner, 2026-12-25), so there's
    /// always one that backs out, last. `note` is a localization key, or text as it is.
    func panelQuestion(_ title: String, note: String, warning: String = "", isPresented: Binding<Bool>,
                       choices: [FloatingActionMenu.Item]) -> some View {
        modifier(PanelQuestion(question: .init(title: title, note: note, warning: warning), isPresented: isPresented,
                               choices: choices, waitsItsTurn: false))
    }

    /// "Use a High Fee?" as the app's panel, never a system alert (audit 2026-12-08-4 L28). Shown while `isPresented`;
    /// each choice clears what it was about itself.
    func highFeeQuestion(isPresented: Bool, note: String, onUse: @escaping () -> Void, onCancel: @escaping () -> Void) -> some View {
        // a picked choice clears its own state; a refused one (another panel up, a hidden Hub section) is a Cancel, a turn
        // later, so the question never stays pending unseen (audit 2026-12-08-5 L15)
        let answer = HighFeeAnswer()
        return panelQuestion("Use a High Fee?", note: note, isPresented: Binding(get: { isPresented }, set: { shown in
            guard !shown else { return }
            DispatchQueue.main.async { if !answer.given { onCancel() } }
        }), choices: [
            .init(title: "Use It", icon: "checkmark", action: { answer.given = true; onUse() }),
            .init(title: "Cancel", icon: "xmark", action: { answer.given = true; onCancel() }),
        ])
    }

    /// "Fee Too High" as the app's panel (L28).
    func feeTooHighNotice(isPresented: Binding<Bool>, onDismiss: @escaping () -> Void = {}) -> some View {
        panelNotice("Fee Too High", Binding(
            get: { isPresented.wrappedValue ? KaspaUnit.label(AppLocalization.string("A message fee can be at most 1 KAS.")) : nil },
            set: { if $0 == nil { isPresented.wrappedValue = false; onDismiss() } }
        ))
    }

    /// Something went wrong: what, and OK. Shown even with another panel up: it isn't asked for by a tap.
    func panelNotice(_ title: String, _ message: Binding<String?>) -> some View {
        modifier(PanelQuestion(question: .init(title: title, note: message.wrappedValue ?? ""),
                               isPresented: Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } }),
                               choices: [.init(title: "OK", icon: "checkmark")], waitsItsTurn: true))
    }
}

/// Whether "Use a High Fee?" was answered by a pick (`highFeeQuestion`), not refused.
final class HighFeeAnswer {
    var given = false
}

private struct PanelQuestion: ViewModifier {
    let question: PanelMenu.Question
    @Binding var isPresented: Bool
    let choices: [FloatingActionMenu.Item]
    /// A notice: shown whatever else is up. A question asked while another panel is up is refused (M11).
    let waitsItsTurn: Bool

    @State private var slot = PanelSlot()

    /// Asked at each touch, holding on to nothing.
    private static func isUp(_ slot: PanelSlot) -> @MainActor () -> Bool {
        { [weak slot] in slot?.isUp ?? false }
    }

    @State private var shown = false
    /// Kept alive, hidden in Kaspa Hub: a question there is closed, or it held every other panel off (audit 2026-12-08-3 M7).
    @Environment(\.hubSectionHidden) private var hubHidden

    func body(content: Content) -> some View {
        content
            .accessibilityHidden(shown)
            .overlay {
                GeometryReader { geo in
                    ZStack {
                        if shown {
                            Color.black.opacity(0.45)
                                .ignoresSafeArea()
                                .contentShape(Rectangle())
                                // taken, so nothing behind gets it, but it closes nothing (owner, 2026-12-25)
                                .onTapGesture {}
                                .background(PanelSlotProbe(slot: slot))
                                .accessibilityHidden(true)
                                .transition(.opacity)
                            FloatingActionPanel(items: choices, width: min(320, geo.size.width - 40), maxHeight: geo.size.height - 40,
                                                question: question) { pick($0) }
                                .background(PanelGuard(isUp: Self.isUp(slot)))
                                .transition(.scale(scale: 0.85).combined(with: .opacity))
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    // VoiceOver stays in the question (L22)
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(shown ? .isModal : [])
                    .accessibilityAction(.escape) { if shown, let last = choices.last { pick(last) } }
                    .animation(.spring(response: 0.3, dampingFraction: 0.85), value: shown)
                }
            }
            .onAppear { if isPresented { present() } }
            .onChange(of: isPresented) { up in
                if up { present() } else { withdraw() }
            }
            .onChange(of: hubHidden) { hidden in
                // back on screen: a notice raised meanwhile shows now (audit 2026-12-08-4 L31)
                if !hidden {
                    if isPresented, waitsItsTurn { present() }
                    return
                }
                guard shown || isPresented else { return }
                withdraw()
                // a notice waits to be read; a question goes
                if !waitsItsTurn { isPresented = false }
            }
            .onDisappear { withdraw() }
    }

    private func present() {
        guard !shown else { return }
        // hidden in Kaspa Hub: a question asked now is put back; a notice waits for the section to show (L31)
        if hubHidden {
            if !waitsItsTurn { DispatchQueue.main.async { isPresented = false } }
            return
        }
        let slot = slot
        let claimed = PanelPresence.shared.claim(slot, isUp: { [weak slot] in slot?.isSeen ?? false })
        guard claimed || waitsItsTurn else {
            // another panel is up (a bar button beside it): this one is refused, its binding put back
            DispatchQueue.main.async { isPresented = false }
            return
        }
        slot.isUp = true
        shown = true
    }

    private func withdraw() {
        slot.isUp = false
        PanelPresence.shared.release(slot)
        if shown { shown = false }
    }

    private func pick(_ choice: FloatingActionMenu.Item) {
        guard isPresented, shown, !choice.isDisabled else { return }
        Haptics.impact(.light)
        isPresented = false
        withdraw()
        choice.action()
    }
}

// MARK: - Floating action menu

/// A floating button at the bottom right whose tap raises its choices out of it in a glass panel (owner, 2026-12-02): Posts' and Profile's pencil, the + in
/// Chats and in Portfolio, Wallet's Send, Receive, Swap and Buy. Tap it and then a choice, or hold it, slide to a choice and let go (it
/// lights up under the finger). It keeps its own open state, so opening it redraws nothing behind. Lay it
/// over the whole screen (an overlay): it draws the dimmed backdrop too.
struct FloatingActionMenu: View {
    struct Item: Identifiable {
        /// Localization keys; the hint is VoiceOver's.
        let title: String
        var hint: String = ""
        let icon: String
        /// A line above it, setting it apart from the ones before.
        var startsGroup = false
        /// Red, as Delete.
        var isDestructive = false
        /// A picture in place of the icon (the Kaspa logo).
        var image: String? = nil
        /// The Kaspa and kUSDT logos together in place of the icon: a choice of what to send (owner, 2026-12-08).
        var showsAssetLogos = false
        /// A token's own logo in place of the icon (kUSDT's, owner 2026-12-08).
        var token: WalletToken? = nil
        /// Chess' own icon, as in Arcade: SF Symbols has no chess pieces.
        var isChess = false
        /// Shows the hint as a line under the name.
        var showsHint = false
        /// What it asks next, in the same panel (a `PanelMenu`'s only): picked, these take the rows'
        /// place under its name, which goes back.
        var next: [Item]? = nil
        /// A line under its name there, a localization key.
        var nextNote = ""
        /// The row that goes back from those.
        var isBack = false
        /// Dimmed and can't be picked: shown so it's plain the choice exists (Manage Name's, L20).
        var isDisabled = false
        /// What tells it apart from the others, when its title may not (a portfolio's name): the title
        /// by default (L15).
        var key: String? = nil
        var action: () -> Void = {}
        var id: String { isBack ? "back" : key ?? title }
    }

    var icon = "plus"
    /// The button's name for VoiceOver, a localization key.
    let label: String
    var width: CGFloat = 220
    /// Set, the button is a wide pill with this name (a localization key) at the bottom center, and
    /// its panel rises over it (Wallet, owner 2026-12-02).
    var pillTitle: String? = nil
    let items: [Item]
    /// A warning under the choices, a localization key.
    var warning = ""
    /// The last choice is still being worked on: a spinner, and no taps.
    var isBusy = false
    /// Dimmed, and no taps.
    var isDisabled = false
    /// Changed by the screen to open the panel itself.
    var openRequest = 0
    /// Run first on a tap that would open it: true when the screen handled the tap another way.
    var interceptTap: () -> Bool = { false }

    @State private var isOpen = false
    /// The choice under a sliding finger.
    @State private var highlighted: String?
    /// The press has become hold-and-slide: it opened the panel, and letting go picks.
    @State private var sliding = false
    /// The panel was closed when the press began sliding.
    @State private var openedByPress = false
    /// This press was the screen's own (`interceptTap`): nothing more happens with it.
    @State private var pressHandled = false
    @State private var holdTask: Task<Void, Never>?
    /// Back to false by itself however the press ends, a cancelled one included.
    @GestureState private var pressing = false
    @State private var containerSize: CGSize = .zero
    @State private var panelSize: CGSize = .zero
    /// Each row's place in the panel, measured inside its scaling so opening doesn't skew it.
    @State private var rowFrames: [String: CGRect] = [:]
    @Environment(\.hubSectionHidden) private var hubHidden
    /// Its place among the app's panels: one up at a time (M11).
    @State private var slot = PanelSlot()

    private static let panelTrailing: CGFloat = 20
    private static let panelBottom: CGFloat = 84
    private static let space = "floatingActionMenu"

    private var isPill: Bool { pillTitle != nil }
    private var alignment: Alignment { isPill ? .bottom : .bottomTrailing }

    var body: some View {
        ZStack(alignment: alignment) {
            // a tap outside closes it
            Color.black.opacity(isOpen ? 0.35 : 0)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { setOpen(false) }
                .allowsHitTesting(isOpen)
                .accessibilityHidden(true)

            // always in the tree, taking taps as soon as it opens
            panel
                .padding(.trailing, isPill ? 0 : Self.panelTrailing)
                .padding(.bottom, Self.panelBottom)
                .scaleEffect(isOpen ? 1 : 0.4, anchor: isPill ? .bottom : .bottomTrailing)
                .opacity(isOpen ? 1 : 0)
                .allowsHitTesting(isOpen)
                .accessibilityHidden(!isOpen)

            button
                .padding(.trailing, isPill ? 0 : 20)
                .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { containerSize = geo.size }
                .onChange(of: geo.size) { containerSize = $0 }
        })
        .coordinateSpace(name: Self.space)
        .onDisappear {
            holdTask?.cancel()
            holdTask = nil
            isOpen = false
            releaseSlot()
            highlighted = nil
            sliding = false
        }
        .onChange(of: hubHidden) { hidden in if hidden { isOpen = false; releaseSlot() } }
        .onChange(of: openRequest) { _ in setOpen(true) }
        .onChange(of: pressing) { down in
            guard !down else { return }
            // after the gesture's own end; a cancelled press only gets here
            DispatchQueue.main.async {
                holdTask?.cancel()
                holdTask = nil
                highlighted = nil
                sliding = false
                pressHandled = false
            }
        }
    }

    private var button: some View {
        HStack(spacing: 10) {
            if isBusy {
                ProgressView()
            } else {
                Image(systemName: isOpen ? "xmark" : icon)
                    .font(.scaled(size: isPill ? 19 : 22, weight: .semibold))
            }
            if let pillTitle {
                Text(LocalizedStringKey(isOpen ? "Close" : pillTitle))
                    .font(.headline)
                    .lineLimit(1)
            }
        }
            .foregroundColor(.accentColor)
            .padding(.horizontal, isPill ? 24 : 0)
            .frame(minWidth: isPill ? 200 : 56, minHeight: 56, maxHeight: 56)
            // a capsule as tall as it's wide is the round button
            .background(
                Capsule()
                    .fill(.regularMaterial)
                    .overlay(Capsule().stroke(KPalette.hairline, lineWidth: 0.8))
                    .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
            )
            .contentShape(Capsule())
            .scaleEffect(pressing ? 0.93 : 1)
            .animation(.easeOut(duration: 0.12), value: pressing)
            .gesture(press)
            .opacity(isDisabled ? 0.5 : 1)
            .allowsHitTesting(!isBusy && !isDisabled)
            .accessibilityElement()
            .accessibilityLabel(Text(LocalizedStringKey(isOpen ? "Close" : label)))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if !isBusy, !isDisabled { tapped() } }
    }

    /// One gesture for both: let go quickly and it's a tap; held a moment, or moved, the panel opens
    /// under the finger and letting go over a choice picks it.
    private var press: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
            .updating($pressing) { _, state, _ in state = true }
            .onChanged { value in
                if holdTask == nil {
                    holdTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 220_000_000)
                        guard !Task.isCancelled else { return }
                        beginSliding()
                    }
                }
                if !sliding, hypot(value.translation.width, value.translation.height) > 10 { beginSliding() }
                guard sliding else { return }
                let under = item(at: value.location)
                if under?.id != highlighted {
                    if under != nil { Haptics.selection() }
                    highlighted = under?.id
                }
            }
            .onEnded { value in
                holdTask?.cancel()
                holdTask = nil
                defer {
                    highlighted = nil
                    sliding = false
                    pressHandled = false
                }
                guard !pressHandled else { return }
                guard sliding else { tapped(); return }
                if let item = item(at: value.location) {
                    pick(item)
                } else if !openedByPress || hypot(value.translation.width, value.translation.height) > 40 {
                    // let go away from every choice, or a slow press on the X: closed
                    setOpen(false)
                }
                // opened by this press and let go on the button itself: it stays, to be tapped
            }
    }

    private func beginSliding() {
        guard !sliding, !pressHandled else { return }
        openedByPress = !isOpen
        if !isOpen {
            Haptics.impact(.light)
            if interceptTap() {
                pressHandled = true
                return
            }
            guard setOpen(true) else {
                pressHandled = true
                return
            }
        }
        sliding = true
    }

    private func tapped() {
        Haptics.impact(.light)
        if !isOpen, interceptTap() { return }
        setOpen(!isOpen)
    }

    /// The choice at a point of the screen, the panel being where it rests when open. A little wide
    /// of the panel counts too, so a thumb sliding up its edge doesn't miss.
    private func item(at point: CGPoint) -> Item? {
        let left = isPill
            ? (containerSize.width - panelSize.width) / 2
            : containerSize.width - Self.panelTrailing - panelSize.width
        let x = point.x - left
        let y = point.y - (containerSize.height - Self.panelBottom - panelSize.height)
        guard x > -24, x < panelSize.width + Self.panelTrailing else { return nil }
        return items.first { item in
            guard let frame = rowFrames[item.id] else { return false }
            return y >= frame.minY - 1 && y <= frame.maxY + 1
        }
    }

    private func pick(_ item: Item) {
        guard !item.isDisabled else { return }
        Haptics.impact(.light)
        // Closed first, quickly: Posts' screens slide in over a picture of this one, which must not
        // have the panel in it.
        withAnimation(.easeOut(duration: 0.12)) { isOpen = false }
        releaseSlot()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { item.action() }
    }

    private var panel: some View {
        // larger text or a short screen: the rows close up, then scroll, never past the top (audit 2026-12-28 M15)
        FloatingActionPanel(items: items, width: width, highlighted: highlighted,
                            maxHeight: containerSize.height > 0 ? max(120, containerSize.height - Self.panelBottom - 8) : nil,
                            warning: warning, onPick: pick)
            .onPreferenceChange(FloatingActionRowFrames.self) { rowFrames = $0 }
            .background(GeometryReader { geo in
                Color.clear
                    .onAppear { panelSize = geo.size }
                    .onChange(of: geo.size) { panelSize = $0 }
            })
    }

    /// False when another panel is up and this one couldn't open.
    @discardableResult
    private func setOpen(_ open: Bool) -> Bool {
        if open, !isOpen {
            // another panel is up: this one waits its turn
            let slot = slot
            guard PanelPresence.shared.claim(slot, isUp: { [weak slot] in slot?.isUp ?? false }) else { return false }
            slot.isUp = true
        }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { isOpen = open }
        if !open { releaseSlot() }
        return true
    }

    private func releaseSlot() {
        slot.isUp = false
        PanelPresence.shared.release(slot)
    }
}

/// The panel of choices itself: an action button's, a held chat's or pin's (`ChatHoldOverlay`), a
/// title's and a message's + (`PanelMenuOverlay`).
/// It reports each row's place in it (`FloatingActionRowFrames`), for a finger sliding over them.
struct FloatingActionPanel: View {
    let items: [FloatingActionMenu.Item]
    var width: CGFloat = 220
    var highlighted: String? = nil
    /// The choice already in effect, with a check.
    var selected: String? = nil
    /// With more choices than fit in it, the rows close up, then the list scrolls.
    var maxHeight: CGFloat? = nil
    /// A warning under the choices, a localization key.
    var warning = ""
    /// What the choices answer, over them.
    var question: PanelMenu.Question? = nil
    let onPick: (FloatingActionMenu.Item) -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    private static let space = "floatingActionPanel"

    var body: some View {
        Group {
            if let maxHeight {
                CappedHeight(limit: maxHeight) {
                    ViewThatFits(in: .vertical) {
                        // whole names at the accessibility sizes, but never at the cost of a choice below the edge
                        if typeSize.isAccessibilitySize {
                            rows(padding: 7, lines: 2)
                        }
                        rows(padding: 7)
                        rows(padding: 2)
                        ScrollView { rows(padding: 4) }
                    }
                }
            } else {
                rows(padding: 7)
            }
        }
        .frame(width: width)
        .coordinateSpace(name: Self.space)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(KPalette.hairline, lineWidth: 0.8)
                )
                .shadow(color: Color.black.opacity(0.25), radius: 18, x: 0, y: 8)
        )
    }

    private func rows(padding: CGFloat, lines: Int = 1) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let question {
                VStack(alignment: .leading, spacing: 4) {
                    panelText(question.title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    if !question.note.isEmpty {
                        panelText(question.note)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    if !question.warning.isEmpty {
                        Label { panelText(question.warning) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                            .font(.footnote)
                            .foregroundColor(.orange)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                Divider()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
            }
            ForEach(items) { item in
                if item.startsGroup {
                    Divider()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                }
                row(item, padding: padding, lines: lines)
                    // rows changing in an open panel: the old ones are gone before the new ones show
                    .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.18).delay(0.1)),
                                            removal: .opacity.animation(.easeOut(duration: 0.1))))
            }
            if !warning.isEmpty {
                Divider()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                Label(LocalizedStringKey(warning), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 6)
    }

    private func row(_ item: FloatingActionMenu.Item, padding: CGFloat, lines: Int) -> some View {
        let tint: Color = item.isDestructive ? .red : .accentColor
        return Button {
            onPick(item)
        } label: {
            HStack(spacing: 12) {
                if item.showsAssetLogos {
                    ZStack(alignment: .topLeading) {
                        Image("KaspaLogo")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 24, height: 24)
                            .zIndex(1)
                        TokenIcon(token: .kusdt, size: 24, showsBadge: false)
                            .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 1.5))
                            .offset(x: 10, y: 10)
                    }
                    .frame(width: 34, height: 34, alignment: .topLeading)
                } else if let token = item.token {
                    TokenIcon(token: token, size: 34)
                } else if let image = item.image {
                    Image(image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 34, height: 34)
                } else if item.isChess {
                    ChessTabIcon.view(side: 20)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(tint.opacity(0.18)))
                } else {
                    // no larger than its circle: at the accessibility sizes it ran into the words (2026-12-28)
                    Image(systemName: item.icon)
                        .font(.system(size: min(20, UIFontMetrics.default.scaledValue(for: 16)), weight: .semibold))
                        .foregroundColor(tint)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(tint.opacity(0.18)))
                }
                VStack(alignment: .leading, spacing: 1) {
                    panelText(item.title)
                        .font(.body.weight(.medium))
                        .foregroundColor(item.isDestructive ? .red : .primary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(lines)
                        .minimumScaleFactor(0.7)
                    if item.showsHint {
                        panelText(item.hint)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 4)
                if selected == item.id {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(.accentColor)
                        .padding(.trailing, 4)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, padding)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(tint.opacity(highlighted == item.id ? 0.22 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(item.isDisabled)
        .opacity(item.isDisabled ? 0.4 : 1)
        .background(GeometryReader { geo in
            Color.clear.preference(key: FloatingActionRowFrames.self,
                                   value: [item.id: geo.frame(in: .named(Self.space))])
        })
        .accessibilityLabel(item.isBack ? Text("Back") : panelText(item.title))
        .accessibilityHint(panelText(item.hint))
        .accessibilityAddTraits(selected == item.id ? .isSelected : [])
    }
}

/// Offers its one view `limit` of height and takes only what the view uses (a frame's maxHeight takes it
/// all).
private struct CappedHeight: Layout {
    let limit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: limit)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: limit))
    }
}

struct FloatingActionRowFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

// MARK: - Page cycle bar

/// The app's switch between pages inside a screen (an address's History / UTXOs / Domains, a Cold
/// Storage account, Stats): the cycle button (`CycleCapsuleButton`), leading, each tap fading to
/// the next page. It replaced the underline tabs (owner, 2026-11-24), as KaPost's feeds, Chess's
/// pages and the leaderboards have it.
struct PageCycleBar<Tab: Hashable>: View {
    let tabs: [(tab: Tab, title: String)]
    @Binding var selection: Tab

    var body: some View {
        HStack {
            CycleCapsuleButton(
                options: tabs.map(\.tab),
                selection: $selection,
                title: { tab in tabs.first { $0.tab == tab }?.title ?? "" },
                hint: "Switches to the next page"
            )
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
    }
}

/// Renaming something, in a half sheet.
///
/// A system alert with a text field is the platform's default for this, and it is the wrong
/// shape: it steals the whole screen for one word, and its field is a cramped afterthought. This
/// is the same sheet every other cold-storage action already uses.
struct RenameSheet: View {
    let title: String
    var subtitle: String?
    var fieldLabel: String = "Name"
    @Binding var text: String
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 12) {
            VStack(spacing: 4) {
                Text(LocalizedStringKey(title))
                    .font(.headline)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.top, 20)
            .padding(.bottom, 4)

            TextField(LocalizedStringKey(fieldLabel), text: $text)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focused)
                .onSubmit(save)
                .padding(14)
                .background(glassBackground(cornerRadius: 16))

            HStack(spacing: 12) {
                Button("Cancel") { dismiss() }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .foregroundColor(.primary)
                    .background(glassBackground(cornerRadius: 16))

                Button("Save", action: save)
                    .font(.subheadline.weight(.bold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .foregroundColor(.black)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.accentColor.opacity(trimmed.isEmpty ? 0.4 : 1))
                    )
                    .disabled(trimmed.isEmpty)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .fittedSheetDetents(260)
        .presentationDragIndicator(.visible)
        // A turn later: the field does not exist yet on the tap that presented this.
        .onAppear { DispatchQueue.main.async { focused = true } }
    }

    private func save() {
        guard !trimmed.isEmpty else { return }
        onSave(trimmed)
        Haptics.success()
        dismiss()
    }
}

// MARK: - Cycle button

/// One see-through capsule with an accent border that steps through a few choices: each tap fades
/// to the next (and round again), and the dots say which one it is. KaPost's feeds (owner's call,
/// 2026-11-23) and the leaderboards' This Month / All Time (2026-11-24) use it in place of tabs or
/// a segmented picker.
struct CycleCapsuleButton<Value: Hashable>: View {
    let options: [Value]
    @Binding var selection: Value
    /// The localization key shown for a choice.
    let title: (Value) -> String
    let hint: LocalizedStringKey
    /// On a profile: the glass its other buttons have (owner, 2026-12-25), not the accent's outline.
    var isGlass = false

    var body: some View {
        Button {
            Haptics.selection()
            guard !options.isEmpty else { return }
            let next = options[((options.firstIndex(of: selection) ?? 0) + 1) % options.count]
            withAnimation(.easeInOut(duration: 0.25)) { selection = next }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.subheadline.weight(.bold))
                Text(LocalizedStringKey(title(selection)))
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(isGlass ? .primary : .accentColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .id(selection)
                    .transition(.opacity)
                if options.count <= 6 {
                    HStack(spacing: 3) {
                        ForEach(options, id: \.self) { option in
                            Circle()
                                .fill(Color.accentColor.opacity(option == selection ? 1 : 0.3))
                                .frame(width: 5, height: 5)
                        }
                    }
                } else {
                    // too many for dots: where it is, as "3/14"
                    Text(verbatim: "\((options.firstIndex(of: selection) ?? 0) + 1)/\(options.count)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .opacity(0.7)
                        .fixedSize()
                }
            }
            .foregroundColor(.accentColor)
            .padding(.horizontal, 14)
            .padding(.vertical, isGlass ? 7 : 9)
            .background {
                if isGlass {
                    GlassCapsule()
                } else {
                    Capsule().fill(Color.accentColor.opacity(0.12))
                        .overlay(Capsule().stroke(Color.accentColor, lineWidth: 1.5))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(LocalizedStringKey(title(selection))))
        .accessibilityHint(Text(hint))
    }
}

extension ChessLeaderboardPeriod {
    /// The cycle button's label ("This month" / "All time", the chess boards' existing keys).
    var cycleTitle: String {
        switch self {
        case .month: return "This month"
        case .allTime: return "All time"
        }
    }
}

/// A chat header chip's press: it dims and shrinks a little under the finger and taps lightly,
/// so a tap that landed is felt at once (the plain style showed nothing).
struct ChatHeaderChipButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Starter tips

/// Two tips in the app's panel when K opens (owner, 2026-12-10): first, to an account with no username, that one makes
/// it easier for people to recognize you; then that public chats are where to find other people to talk to. Each has
/// Don't Show Again (per account) and shows at most once a day. Never over the Welcome Guide, a sheet or another panel,
/// and never in the launch the Welcome Guide ran in: someone new may have come with a gift to open, and the tips would
/// get in its way. They first come once K has been closed and opened again (`heldThisLaunch`).
/// Debug builds launched with `KACHAT_SHOW_TIPS=1` show both every launch, owning a username or not.
struct StarterTipsPresenter: ViewModifier {
    let isHeld: Bool

    @State private var showUsername = false
    @State private var showPublicChats = false
    @State private var task: Task<Void, Never>?
    /// K went to the background since the tips were last looked at: only a real return asks again, never one from Control
    /// Center or Face ID (`.inactive`, audit 2026-12-10-6 B4).
    @State private var cameBackFromBackground = false
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .panelQuestion("Get a Username", note: "A username makes it easier for people to recognize you and find you on K.",
                           isPresented: $showUsername, choices: [
                .init(title: "Claim a Username", icon: "at") {
                    StarterTips.username.markShown()
                    NotificationCenter.default.post(name: .openKachatName, object: nil)
                },
                .init(title: "Don't Show Again", icon: "eye.slash") { StarterTips.username.neverAgain(); askPublicChatsNext() },
                .init(title: "Not Now", icon: "xmark") { StarterTips.username.markShown(); askPublicChatsNext() },
            ])
            .panelQuestion("Find People to Talk To", note: "Public chats are where to meet other people on K and talk about anything.",
                           isPresented: $showPublicChats, choices: [
                .init(title: "Find Public Chats", icon: "number") { StarterTips.publicChats.markShown(); AddPublicChatRoute.open() },
                .init(title: "Don't Show Again", icon: "eye.slash") { StarterTips.publicChats.neverAgain() },
                .init(title: "Not Now", icon: "xmark") { StarterTips.publicChats.markShown() },
            ])
            .onAppear { schedule(held: isHeld) }
            // the new value, passed in: `self` in this closure is the view as it was before the change, so reading
            // `isHeld` there still saw the Welcome Guide up when it closed, and nothing came
            .onChange(of: isHeld) { held in schedule(held: held) }
            .onChange(of: scenePhase) { phase in
                if phase == .background { cameBackFromBackground = true }
                guard phase == .active, cameBackFromBackground else { return }
                cameBackFromBackground = false
                schedule(held: isHeld)
            }
            .onDisappear { task?.cancel() }
    }

    /// The username tip closed with Not Now or Don't Show Again: the public chats one comes next. Get a Username
    /// leaves for Usernames, so nothing follows it.
    private func askPublicChatsNext() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let wallet = WalletManager.shared.currentWallet?.publicAddress else { return }
            if StarterTips.publicChats.isDue(), await StarterTips.lacksPublicChat(wallet: wallet) == true, StarterTips.screenIsFree() {
                showPublicChats = true
                markShownOnceUp(.publicChats) { showPublicChats }
            }
        }
    }

    /// A tip counts as today's showing only once its panel is up: a question refused (another panel came first) puts its
    /// binding back a turn later, and must not use up the day (audit 2026-12-10 L1). Answering it marks it too.
    private func markShownOnceUp(_ tip: StarterTips, isUp: @escaping @MainActor () -> Bool) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            if isUp() { tip.markShown() }
        }
    }

    private func schedule(held: Bool) {
        guard !held, !StarterTips.heldThisLaunch, !WalletOnly.isOn, task == nil else { return }
        // neither tip can come (shown today, turned off or settled): no task at all (B4). With no account loaded yet the
        // task looks again once it is.
        if WalletManager.shared.currentWallet != nil, !StarterTips.username.isDue(), !StarterTips.publicChats.isDue() { return }
        task = Task { @MainActor in
            defer { task = nil }
            // the tabs settle first: a launch's routes, a notification's screen
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            // the backup is asked first; Back Up Now's sheet keeps the tips away, Do Later doesn't
            while !Task.isCancelled, BackupReminderPresenter.isAsking { try? await Task.sleep(nanoseconds: 700_000_000) }
            // read live, never `isHeld`: a task outlives the view value it started from (the guide is a cover, which
            // `screenIsFree` sees)
            guard !Task.isCancelled, !StarterTips.heldThisLaunch, !WelcomeGuideView.isOnboardingRunPending,
                  UIApplication.shared.applicationState == .active,
                  let wallet = WalletManager.shared.currentWallet?.publicAddress else { return }
            let usernameDue = StarterTips.username.isDue()
            let lacks = usernameDue ? await StarterTips.lacksUsername(wallet: wallet) : nil
            // owns one: this tip is done for the account (B4)
            if lacks == false { StarterTips.username.settle() }
            let lacksName = lacks == true
            AppLog.log("[Tips] username due=%@ lacks=%@ free=%@", "\(usernameDue)", "\(lacksName)", "\(StarterTips.screenIsFree())")
            if lacksName {
                guard !Task.isCancelled, StarterTips.screenIsFree(),
                      WalletManager.shared.currentWallet?.publicAddress == wallet else { return }
                showUsername = true
                markShownOnceUp(.username) { showUsername }
                return
            }
            let roomsDue = StarterTips.publicChats.isDue()
            let lacksAnyRoom = roomsDue ? await StarterTips.lacksPublicChat(wallet: wallet) : nil
            // joined one: done for the account (B4)
            if lacksAnyRoom == false { StarterTips.publicChats.settle() }
            let lacksRoom = lacksAnyRoom == true
            AppLog.log("[Tips] public chats due=%@ lacks=%@ free=%@", "\(roomsDue)", "\(lacksRoom)", "\(StarterTips.screenIsFree())")
            guard lacksRoom, !Task.isCancelled, StarterTips.screenIsFree(),
                  WalletManager.shared.currentWallet?.publicAddress == wallet else { return }
            showPublicChats = true
            markShownOnceUp(.publicChats) { showPublicChats }
        }
    }
}

enum StarterTips: String {
    case username
    case publicChats = "public_chats"

    /// The Welcome Guide ran in this launch (a new account, or one whose guide was cut short): no tips until K is
    /// closed and opened again.
    @MainActor static var heldThisLaunch = false

    #if DEBUG
    static let alwaysShow = ProcessInfo.processInfo.environment["KACHAT_SHOW_TIPS"] == "1"
    #else
    static let alwaysShow = false
    #endif

    @MainActor private var wallet: String? { WalletManager.shared.currentWallet?.publicAddress.lowercased() }
    @MainActor private var neverKey: String? { wallet.map { "kachat_tip_never_\(rawValue)_\($0)" } }
    @MainActor private var shownKey: String? { wallet.map { "kachat_tip_shown_\(rawValue)_\($0)" } }
    /// The account has what the tip is for (a username, a public chat): it never shows again (audit 2026-12-10-6 B4).
    @MainActor private var settledKey: String? { wallet.map { "kachat_tip_settled_\(rawValue)_\($0)" } }

    /// Not turned off or settled, and not shown in the last 20 hours.
    @MainActor
    func isDue() -> Bool {
        if Self.alwaysShow { return true }
        guard let neverKey, let shownKey, !UserDefaults.standard.bool(forKey: neverKey) else { return false }
        if let settledKey, UserDefaults.standard.bool(forKey: settledKey) { return false }
        let last = UserDefaults.standard.double(forKey: shownKey)
        return Date().timeIntervalSince1970 - last > 20 * 60 * 60
    }

    @MainActor
    func markShown() {
        // the debug switch shows them without counting it as today's showing
        guard !Self.alwaysShow, let shownKey else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: shownKey)
    }

    @MainActor
    func neverAgain() {
        guard let neverKey else { return }
        UserDefaults.standard.set(true, forKey: neverKey)
    }

    @MainActor
    func settle() {
        guard !Self.alwaysShow, let settledKey else { return }
        UserDefaults.standard.set(true, forKey: settledKey)
    }

    /// Accounts whose names read failed in this launch: not asked again until K is opened again (B4).
    @MainActor private static var namesReadFailed: Set<String> = []

    /// True once a complete read of the account's names says it holds none, false when it holds one, nil unknown (a
    /// failed read asks nothing). One read a launch: a load already running (the dock's) is waited for, up to 30 s, with
    /// no read of its own (audit 2026-12-10-6 B4; it read again every 2 s, 15 times).
    @MainActor
    static func lacksUsername(wallet: String) async -> Bool? {
        if alwaysShow { return true }
        guard KachatNamesService.isLaunched else { return nil }
        let key = wallet.lowercased()
        let model = KachatExpiredNamesModel.shared
        // `ownsAny` alone may still be the last account's, kept from before a switch: only a read for this one counts
        if model.ownershipKnownFor?.lowercased() == key { return !model.ownsAny }
        guard !namesReadFailed.contains(key) else { return nil }
        await model.load()
        for _ in 0..<15 {
            if model.ownershipKnownFor?.lowercased() == key { return !model.ownsAny }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, WalletManager.shared.currentWallet?.publicAddress == wallet else { return nil }
        }
        namesReadFailed.insert(key)
        return nil
    }

    /// The public chats tip only while this account has joined no public chat (true; false once it has, nil unknown):
    /// read from its own room store, once that's open for it (up to 20 s; the list on screen can still be the last
    /// account's). Unknown asks nothing.
    @MainActor
    static func lacksPublicChat(wallet: String) async -> Bool? {
        if alwaysShow { return true }
        let store = PublicChatStore.shared
        for _ in 0..<20 {
            if store.isReady, store.currentWalletAddress?.lowercased() == wallet.lowercased() {
                return !store.joinedChannels().contains { !PublicChatService.isReservedRoom($0.channelName) }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, WalletManager.shared.currentWallet?.publicAddress == wallet else { return nil }
        }
        return nil
    }

    /// Nothing over the tabs: no sheet or cover, and no other panel (K's own panels and the accounts menu aren't
    /// presented controllers, so they're asked for by name, audit 2026-12-10 L1). Nor over an open chat of any kind, or
    /// while something is being typed (owner, 2026-12-28): the backup's and the other wallet's questions wait until it's
    /// left, a tip for the next time K opens.
    @MainActor
    static func screenIsFree() -> Bool {
        guard !PanelPresence.shared.isAnyUp, !AccountMenuState.shared.isPresented,
              ChatService.shared.activeConversationAddress == nil, GroupChatService.shared.activeGroupId == nil,
              !PublicChatService.shared.isRoomOnScreen, !UIResponder.isTyping else { return false }
        let root = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.rootViewController
        return root?.presentedViewController == nil
    }
}

private extension UIResponder {
    private static weak var reported: UIResponder?

    /// A text field has the keyboard, wherever it is.
    @MainActor static var isTyping: Bool {
        reported = nil
        UIApplication.shared.sendAction(#selector(kReportFirstResponder), to: nil, from: nil, for: nil)
        return reported is UITextInput
    }

    @objc func kReportFirstResponder() {
        UIResponder.reported = self
    }
}

/// Add Public Chat from outside Chats (the public chats tip): Chats comes up and opens it.
enum AddPublicChatRoute {
    @MainActor static var pending = false

    @MainActor
    static func open() {
        pending = true
        PendingTabRoute.pending = .chats
        NotificationCenter.default.post(name: .openHubSection, object: nil)
        NotificationCenter.default.post(name: .openAddPublicChat, object: nil)
    }
}

extension Notification.Name {
    static let openAddPublicChat = Notification.Name("openAddPublicChat")
}

/// Chats' side of `AddPublicChatRoute`: opens Add Public Chat once Chats is up.
struct AddPublicChatRouteTaker: ViewModifier {
    let open: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .openAddPublicChat)) { _ in take() }
            .onAppear { take() }
    }

    private func take() {
        guard AddPublicChatRoute.pending else { return }
        AddPublicChatRoute.pending = false
        // after Chats comes up (the route's tap on it closes what was open)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { open() }
    }
}

// MARK: - Full-screen viewers

extension View {
    /// A photo, file or avatar viewer over black: dark whatever the theme, its bar and status bar too (audit 2026-12-10-6
    /// UI2). SwiftUI's environment, not `preferredColorScheme`: `WindowAppearance` re-stamps every presented controller's
    /// style with the Theme.
    func darkViewer() -> some View {
        self.environment(\.colorScheme, .dark)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarBackground(Color.black, for: .navigationBar)
    }
}

// MARK: - Theme-aware colors

/// Colors that follow the theme (owner, 2026-12-10: Light is back beside Dark). Code written while K was dark only
/// used near-black and faint white for these; on a white screen those vanished.
enum KPalette {
    /// A card's base, under its tint (Wallet's squares, Kaspa Hub's cards, the Welcome Guide's cards).
    static let cardBase = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.08, alpha: 1) : .white })
    /// A faint line around a card, field or button.
    static let hairline = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.12) : UIColor(white: 0, alpha: 0.10) })
    /// A faint fill behind a field, a row or a quiet button.
    static let subtleFill = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.06) : UIColor(white: 0, alpha: 0.05) })
}

