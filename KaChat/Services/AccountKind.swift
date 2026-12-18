import Combine
import SwiftUI

/// What kind of account this phone has (owner, 2026-12-16), picked when it's made or imported. The words say nothing of it: the
/// same ones imported again can be the other kind.
enum AccountKind: String {
    /// Everything: chats, posts, rooms, games.
    case social
    /// The wallet alone: its own dock (`AppTab.walletOnlyDock`), no Chatting Address, nothing social read, shown or pushed.
    case walletOnly
}

/// Whether the signed-in account is wallet only. Anything social asks this before it reads, shows, files or registers.
///
/// Its first address (the one other wallets open these words with, the Chatting Address of a social account) is just its Main
/// Address: `word` swaps the wording, for `AppLocalization.string` everywhere and for `Text` through `accountWord`.
enum WalletOnly {
    private static let key = "kachat_wallet_only_accounts"
    private static let lock = NSLock()
    private static var on = false
    private static var active: String?

    /// From any thread.
    static var isOn: Bool {
        lock.lock()
        defer { lock.unlock() }
        return on
    }

    @MainActor
    private static func names(_ address: String) -> [String] { WalletManager.accountAddressVariants(address).map { $0.lowercased() } }
    /// In the Keychain too, as the account's keys are: deleting K and putting it back signs the account in again with the settings gone,
    /// and a wallet-only one came back social (audit 2026-12-17 R2).
    private static var saved: Set<String> {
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
    /// Whether this launch has made the Keychain copy match UserDefaults' list (`saved`).
    private static var keptChecked = false
    private static let keptQuery: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.kachat.app.accountkinds",
                                                   kSecAttrAccount as String: "wallet-only"]
    /// Nil when the Keychain can't say.
    private static func readKept() -> Set<String>? {
        var item = keptQuery
        item[kSecReturnData as String] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &found)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = found as? Data else { return nil }
        return (try? JSONDecoder().decode([String].self, from: data)).map { Set($0) }
    }
    private static func keep(_ all: Set<String>) {
        guard let data = try? JSONEncoder().encode(all.sorted()) else { return }
        if SecItemUpdate(keptQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess { return }
        guard !all.isEmpty else { return }
        var item = keptQuery
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }

    @MainActor
    static func contains(_ address: String) -> Bool { !saved.isDisjoint(with: names(address)) }

    /// Kept before the account goes live: its tabs are built from it.
    @MainActor
    static func set(_ kind: AccountKind, for address: String) {
        var all = saved
        if kind == .walletOnly { all.formUnion(names(address)) } else { all.subtract(names(address)) }
        UserDefaults.standard.set(all.sorted(), forKey: key)
        keep(all)
        if active == address { activate(address, again: true) }
    }

    /// The signed-in account, right before `WalletManager.currentWallet` changes. Signed out, the last one's stays: its screens
    /// are still on their way out.
    @MainActor
    static func activate(_ address: String?, again: Bool = false) {
        guard let address, address != active || again else { return }
        active = address
        let now = contains(address)
        lock.lock()
        let changed = on != now
        on = now
        lock.unlock()
        if changed || again { DockLayout.shared.accountKindChanged() }
    }

    /// What a wallet-only account reads in place of a text about the Chatting Address.
    static func word(_ text: String) -> String { isOn ? words[text] ?? text : text }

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
        "Show your Chatting Address's QR code to be paid, or copy the address.": "Show your Main Address's QR code to be paid, or copy the address.",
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
    /// Where a route goes on a wallet-only account: Settings has what Profile had. Nil for what it doesn't have.
    var onWalletOnly: AppTab? {
        switch self {
        case .chats, .kaposts, .hub, .games, .apps, .kasshi: return nil
        case .profile: return .settings
        default: return self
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
