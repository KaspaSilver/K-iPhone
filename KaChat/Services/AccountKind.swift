import Combine
import SwiftUI

/// What kind of account this phone has (owner, 2026-12-16), picked when it's made or imported. The words say nothing of it: the
/// same ones imported again can be another kind.
enum AccountKind: String, CaseIterable {
    /// Everything: chats, posts, rooms, games, the whole wallet. Shown as All Features.
    case social
    /// Chats alone (owner, 2026-12-31): private, group and public chats and bots, on one Chatting Address, with Kaspa and
    /// Kaspa Gifts to send. No Posts, Arcade, Websites, Wallet tab, kUSDT, other addresses or notifications screen.
    case chatOnly
    /// The wallet alone: its own dock (`AppTab.walletOnlyDock`), no Chatting Address, nothing social read, shown or pushed.
    case walletOnly

    private static let lock = NSLock()
    private static var now = AccountKind.social
    private static var active: String?

    /// The signed-in account's, from any thread.
    static var current: AccountKind {
        lock.lock()
        defer { lock.unlock() }
        return now
    }

    /// Neither kind but All Features has Posts, Arcade, Websites and the rest of Kaspa Hub.
    static var isWhole: Bool { current == .social }

    @MainActor
    static func of(_ address: String) -> AccountKind {
        let names = Set(WalletManager.accountAddressVariants(address).map { $0.lowercased() })
        if !AccountKindList.walletOnly.saved.isDisjoint(with: names) { return .walletOnly }
        return AccountKindList.chatOnly.saved.isDisjoint(with: names) ? .social : .chatOnly
    }

    /// Kept before the account goes live: its tabs are built from it.
    @MainActor
    static func set(_ kind: AccountKind, for address: String) {
        let names = Set(WalletManager.accountAddressVariants(address).map { $0.lowercased() })
        AccountKindList.walletOnly.change(names, isIn: kind == .walletOnly)
        AccountKindList.chatOnly.change(names, isIn: kind == .chatOnly)
        if active == address { activate(address, again: true) }
    }

    /// The signed-in account, right before `WalletManager.currentWallet` changes. Signed out, the last one's stays: its screens
    /// are still on their way out.
    @MainActor
    static func activate(_ address: String?, again: Bool = false) {
        guard let address, address != active || again else { return }
        active = address
        let kind = of(address)
        lock.lock()
        let changed = now != kind
        now = kind
        lock.unlock()
        if changed || again { DockLayout.shared.accountKindChanged() }
    }

    // MARK: What people see

    /// What a link or a notification to something this kind doesn't have says.
    @MainActor
    static func sayNotHere() {
        AppToast.show(AppLocalization.string(current == .walletOnly ? "This account is wallet only, so it can't open that."
                                             : "This account is chat only, so it can't open that."), style: .error)
    }

    /// Its name (a localization key).
    var title: String {
        switch self {
        case .social: return "All Features"
        case .chatOnly: return "Chat Only"
        case .walletOnly: return "Wallet Only"
        }
    }
    /// What it has, in a line (a localization key).
    var summary: String {
        switch self {
        case .social: return "Everything in K: chats, posts, public chats, games and your wallet."
        case .chatOnly: return "Private, group and public chats. Send Kaspa and gifts to anyone you chat with."
        case .walletOnly: return "Just your Kaspa and usernames. No chats, posts or anything else social."
        }
    }
    var icon: String {
        switch self {
        case .social: return "square.grid.2x2"
        case .chatOnly: return "bubble.left.and.bubble.right"
        case .walletOnly: return "wallet.pass"
        }
    }
}

/// The accounts of one kind saved on this phone.
/// In the Keychain too, as the accounts' keys are: deleting K and putting it back signs the account in again with the settings gone,
/// and a wallet-only one came back social (audit 2026-12-17 R2).
@MainActor
private final class AccountKindList {
    static let walletOnly = AccountKindList(key: "kachat_wallet_only_accounts", keychainAccount: "wallet-only")
    static let chatOnly = AccountKindList(key: "kachat_chat_only_accounts", keychainAccount: "chat-only")

    private let key: String
    private let keptQuery: [String: Any]
    /// Whether this launch has made the Keychain copy match UserDefaults' list (`saved`).
    private var keptChecked = false

    private init(key: String, keychainAccount: String) {
        self.key = key
        keptQuery = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.kachat.app.accountkinds",
                     kSecAttrAccount as String: keychainAccount]
    }

    var saved: Set<String> {
        if let list = UserDefaults.standard.stringArray(forKey: key) {
            let known = Set(list)
            // Once per launch: an account made wallet only before the Keychain copy existed was never copied there
            // (audit 2026-12-17-2). One look a launch: a Keychain that can't say is tried again next launch.
            if !keptChecked {
                keptChecked = true
                if let kept = readKept(), kept != known { keep(known) }
            }
            return known
        }
        guard let kept = readKept() else { return [] }
        UserDefaults.standard.set(kept.sorted(), forKey: key)
        return kept
    }

    func change(_ names: Set<String>, isIn: Bool) {
        let before = saved
        let all = isIn ? before.union(names) : before.subtracting(names)
        UserDefaults.standard.set(all.sorted(), forKey: key)
        keep(all)
    }

    /// Nil when the Keychain can't say.
    private func readKept() -> Set<String>? {
        var item = keptQuery
        item[kSecReturnData as String] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &found)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = found as? Data else { return nil }
        return (try? JSONDecoder().decode([String].self, from: data)).map { Set($0) }
    }

    private func keep(_ all: Set<String>) {
        guard let data = try? JSONEncoder().encode(all.sorted()) else { return }
        if SecItemUpdate(keptQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess { return }
        guard !all.isEmpty else { return }
        var item = keptQuery
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}

/// Whether the signed-in account is chat only. Anything about Posts, the wallet's other addresses, kUSDT or Kaspa Hub asks this.
enum ChatOnly {
    /// From any thread.
    static var isOn: Bool { AccountKind.current == .chatOnly }
}

/// Whether the signed-in account is wallet only. Anything social asks this before it reads, shows, files or registers.
///
/// Its first address (the one other wallets open these words with, the Chatting Address of a social account) is just its Main
/// Address: `word` swaps the wording, for `AppLocalization.string` everywhere and for `Text` through `accountWord`.
enum WalletOnly {
    /// From any thread.
    static var isOn: Bool { AccountKind.current == .walletOnly }

    /// What a wallet-only account reads in place of a text about the Chatting Address (and a chat-only one in place of a text
    /// naming a place it doesn't have).
    static func word(_ text: String) -> String {
        switch AccountKind.current {
        case .social: return text
        case .walletOnly: return words[text] ?? text
        case .chatOnly: return chatWords[text] ?? text
        }
    }

    private static let chatWords: [String: String] = [
        "You'll find it again in Wallet > Covenants > Kaspa Gifts.": "You'll find it again in Profile > Kaspa Gifts.",
        "Send Kaspa, kUSDT or a Kaspa Gift.": "Send Kaspa or a Kaspa Gift.",
        "It's the address you chat from. Your messages and posts come from it, so people know it's you.":
            "It's the address you chat from. Your messages come from it, so people know it's you.",
        "Keep only what you need for chatting here, and the rest on your other addresses in Wallet.":
            "Keep only what you need for chatting and gifts here.",
        "Your names are in Wallet > Your Usernames.": "Your names are in Usernames, under Your Names.",
    ]

    private static let words: [String: String] = [
        "Chatting Address": "Main Address",
        "Generate one below to start sending payments from a separate address than the one you chat from.":
            "Add one below to receive and send from another address.",
        "Your Chatting Address": "Your Main Address",
        "Chatting address balance": "Main Address balance",
        "Send to Chatting Address": "Send to Main Address",
        "Use My Chatting Address": "Use My Main Address",
        "Paid to your chatting address": "Paid to your Main Address",
        "Moves Kaspa from this address to your Chatting Address.": "Moves Kaspa from this address to your Main Address.",
        "Moves kUSDT from this address to your Chatting Address.": "Moves kUSDT from this address to your Main Address.",
        "Manage Addresses starts over with only your chatting address. Nothing is lost: bring any address back here, and its Kaspa still counts in your total.":
            "Manage Addresses starts over with only your Main Address. Nothing is lost: bring any address back here, and its Kaspa still counts in your total.",
        "Manage %@ starts over with only your Chatting Address. Nothing is lost: bring any address back here, and its %@ still counts in your total.":
            "Manage %@ starts over with only your Main Address. Nothing is lost: bring any address back here, and its %@ still counts in your total.",
        "You need around %1$lld %2$@ in an address that is not your Chatting Address.": "You need around %1$lld %2$@ in an address that is not your Main Address.",
        "You need around 15 %@ in an address that is not your Chatting Address.": "You need around 15 %@ in an address that is not your Main Address.",
        "You need around 1 %@ in an address that is not your Chatting Address.": "You need around 1 %@ in an address that is not your Main Address.",
        "You need to send this from an address that is not your Chatting Address.": "You need to send this from an address that is not your Main Address.",
        "Its link and QR code stop working, and the Kaspa goes to your Chatting Address.": "Its link and QR code stop working, and the Kaspa goes to your Main Address.",
        "It's yours. It's on your Chatting Address.": "It's yours. It's on your Main Address.",
        "It's yours. It's on your Chatting Address, and pays for your first messages.": "It's yours. It's on your Main Address.",
        "Swap gives you an address and QR code to pay from your other wallet. If ChangeNOW has to send the Kaspa back, it goes to your Chatting Address.":
            "Swap gives you an address and QR code to pay from your other wallet. If ChangeNOW has to send the Kaspa back, it goes to your Main Address.",
        "Not enough KAS on your chatting address for this name.": "Not enough KAS on your Main Address for this name.",
        "Not enough KAS on your chatting address for this.": "Not enough KAS on your Main Address for this.",
        "You don't have enough funds. Please send at least 1 KAS to your chatting address.": "You don't have enough funds. Please send at least 1 KAS to your Main Address.",
        "Saved on chain from your chatting address to itself.": "Saved on chain from your Main Address to itself.",
        "Your name lives on the Kaspa network, held by your chatting address. Nobody can take it or change it while it's yours.":
            "Your name lives on the Kaspa network, held by your Main Address. Nobody can take it or change it while it's yours.",
        "Your Chatting Address shows your .kachat name and identity: whoever pays here can see it's you.": "Your Main Address can show your username: whoever pays here can see it's you.",
        "Your Chatting Address and your regular addresses can hold kUSDT. Quantum-resistant addresses can't. Receive gives you a fresh regular address, so a payment isn't tied to your .kachat name.":
            "Your Main Address and your regular addresses can hold kUSDT. Quantum-resistant addresses can't. Receive gives you a fresh regular address.",
        "Anyone who opens it in K gets Send Kaspa with this filled in, and sees it was made by your chatting address (signed with its key).":
            "Anyone who opens it in K gets Send Kaspa with this filled in, and sees it was made by your Main Address (signed with its key).",
        "Your TN10 chatting address is copied. Paste it into the faucet's address field.": "Your TN10 Main Address is copied. Paste it into the faucet's address field.",
        "This is the public half of your chatting address. It identifies you and cannot spend anything.": "This is the public half of your Main Address. It cannot spend anything.",
        "The account other wallets open with your words. It holds your Chatting Address.": "The account other wallets open with your words. It holds your Main Address.",
        "Your 12 or 24 words are ordinary words that work as the master key to your account. Your wallet, your chatting address and your messages all come from them.":
            "Your 12 or 24 words are ordinary words that work as the master key to your account. All of your addresses come from them.",
        "Your Chatting Address, or a fresh quantum-resistant address.": "A new address each time, for Kaspa only.",
        "Add your chatting address with + to count the network fees it has paid.": "Add your Main Address with + to count the network fees it has paid.",
        "When a spending address receives Kaspa from someone else.": "When one of your addresses receives Kaspa from someone else.",
        "When someone likes, replies to or shares your posts, or Kaspa or kUSDT arrives in your wallet, it shows up here.":
            "When Kaspa or kUSDT arrives in your wallet, or one of your usernames needs you, it shows up here.",
        "A new address that has never been used, so this purchase stays apart from your username and chats.":
            "A new address that has never been used, so this purchase stays apart from your username.",
        "Use for chatting and acquiring usernames.":
            "Use it for Kaspa, kUSDT and your usernames.",
        "Only your contacts are backed up here, encrypted. Your messages and group chats come back with your seed phrase.":
            "Only your contacts are backed up here, encrypted.",
        "The payment lands in your chat with whoever pays, with the memo.":
            "The memo shows to whoever pays, but doesn't travel with the payment.",
        "Signs out of this account. Wallet and message data stay on this device.": "Signs out of this account. Its data stays on this device.",
    ]
}

/// A text that names the Chatting Address, for `Text` and whatever else takes a key.
func accountWord(_ text: String) -> LocalizedStringKey { LocalizedStringKey(WalletOnly.word(text)) }

extension AppTab {
    /// A wallet-only account's dock: Wallet in the middle (owner, 2026-12-16).
    static let walletOnlyDock: [AppTab] = [.kachatNames, .addressBook, .wallet, .notifications, .settings]
    /// Its name on that dock: five tabs leave no room for the longest ones in some languages (German, Russian, Spanish).
    var walletOnlyDockLabel: String {
        switch self {
        case .kachatNames: return "Usernames (dock)"
        case .notifications: return "Notifications (dock)"
        default: return label
        }
    }
    /// A chat-only account's dock: Chats in the middle, Settings and Profile a tab each, no notifications screen (owner, 2026-12-31).
    static let chatOnlyDock: [AppTab] = [.kachatNames, .addressBook, .chats, .settings, .profile]

    /// Its name on the signed-in account's dock.
    var dockLabel: String { AccountKind.isWhole ? label : walletOnlyDockLabel }

    /// The tab the signed-in account opens on.
    static var landing: AppTab { WalletOnly.isOn ? .wallet : .chats }

    /// Where a route goes on the signed-in account; nil for what its kind doesn't have. A wallet-only one's Settings has what
    /// Profile had; a chat-only one has Chats for what a notifications screen would list.
    var onThisAccount: AppTab? {
        switch AccountKind.current {
        case .social: return self
        case .walletOnly:
            switch self {
            case .chats, .kaposts, .hub, .games, .apps, .kasshi: return nil
            case .profile: return .settings
            default: return self
            }
        case .chatOnly:
            switch self {
            case .wallet, .portfolio, .coldStorage, .covenants, .kaposts, .hub, .games, .apps, .kasshi, .trestly: return nil
            case .notifications: return .chats
            default: return self
            }
        }
    }
}

/// Everything the account holds in Kaspa: a wallet-only account's top bar (owner, 2026-12-16). The Wallet tab, which reads every
/// address, hands it the part that isn't on the Main Address; until then the last list read says it.
@MainActor
final class TotalKaspa: ObservableObject {
    static let shared = TotalKaspa()
    @Published private(set) var sompi: UInt64?
    private var account: String?
    private var main: UInt64?
    private var others: UInt64?
    private var watch: AnyCancellable?

    private init() {
        watch = WalletManager.shared.$currentWallet.sink { [weak self] wallet in self?.take(wallet) }
    }

    private func take(_ wallet: Wallet?) {
        if wallet?.publicAddress != account {
            account = wallet?.publicAddress
            others = nil
        }
        main = wallet?.balanceSompi
        work()
    }

    func noteOthers(_ sompi: UInt64?, account of: String?) {
        guard of == account, let sompi else { return }
        others = sompi
        work()
    }

    private func work() {
        let saved = others ?? { () -> UInt64? in
            let list = WalletManager.shared.cachedSpendingAddressList()
            return list.isEmpty ? nil : list.reduce(UInt64(0)) { $0.addingSaturated($1.balanceSompi) }
        }()
        // a new account's other addresses hold nothing until they're read; one part alone is never shown as the whole
        let total = main.flatMap { main in saved.map { main.addingSaturated($0) } }
        if total != sompi { sompi = total }
    }
}

/// The Kaspa logo and the total, where a social account has its Chatting Address's balance. `isMasked`: Wallet's eye.
struct TotalKaspaLabel: View {
    var isMasked = false
    @ObservedObject private var total = TotalKaspa.shared

    var body: some View {
        HStack(spacing: 6) {
            Image("KaspaLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 15, height: 15)
            Text(verbatim: isMasked ? PortfolioFormat.masked : total.sompi.map(KaspaUnit.amount) ?? "-- \(KaspaUnit.symbol)")
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .foregroundColor(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Total Balance"))
        .accessibilityValue(Text(verbatim: isMasked ? PortfolioFormat.masked : total.sompi.map(KaspaUnit.amount) ?? "--"))
    }
}
