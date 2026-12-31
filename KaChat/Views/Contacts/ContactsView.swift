import SwiftUI
import WebKit
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit
import PhotosUI
import ImageIO
import UniformTypeIdentifiers


/// Your Usernames, one of the Wallet tab's squares (owner's call, 2026-11-19: it moved there from
/// Profile, beside the Chatting Address card, as KaPay has it). Only .kachat names since
/// 2026-11-23 (owner's call: every other name service is gone): the row counts the account's
/// names and opens them (`KachatLiveDomainsTab`: claim, renew, list, set as primary).
struct YourDomainsCard: View {
    var onToast: (String, ToastStyle) -> Void = { _, _ in }
    @EnvironmentObject var walletManager: WalletManager
    @ObservedObject private var kachatRegistry = KachatNamesRegistry.shared
    /// Names of yours in grace: a red warning beside the count until they're renewed.
    @ObservedObject private var expiredNames = KachatExpiredNamesModel.shared
    /// The account's .kachat names (in grace included, lapsed not). 0 where the registry isn't
    /// launched.
    @State private var kachatOwnedCount = 0

    var body: some View {
        if let walletAddress = walletManager.currentWallet?.publicAddress {
            NavigationLink {
                KachatLiveDomainsTab(walletAddress: walletAddress)
                    .navigationTitle("Your Usernames")
                    .navigationBarTitleDisplayMode(.inline)
            } label: {
                WalletSquare(
                    title: "Your Usernames",
                    systemImage: "at",
                    detail: AnyView(Text(verbatim: "\(max(kachatOwnedCount, expiredNames.expired.count))")),
                    badge: expiredNames.expired.isEmpty ? nil : AnyView(expiredBadge),
                    tint: WalletSquare.Tint.usernames
                )
            }
            .buttonStyle(WalletSquarePressStyle())
            // Reloads whenever the registry moves (a name bought, renewed or transferred lands).
            .task(id: "\(walletAddress)-\(kachatRegistry.revision)") {
                await loadKachatOwnedCount(walletAddress)
            }
        }
    }

    /// One of them expired and is in grace (owner, 2026-11-27).
    private var expiredBadge: some View {
        Text(verbatim: expiredNames.expired.count == 1
             ? AppLocalization.string("1 Expired")
             : String(format: AppLocalization.string("%lld Expired"), expiredNames.expired.count))
            .font(.caption.weight(.bold))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.red))
    }

    private func loadKachatOwnedCount(_ address: String) async {
        guard KachatNamesService.isLaunched, let key = KachatNamesRegistry.keyOf(address) else {
            kachatOwnedCount = 0
            return
        }
        await kachatRegistry.refreshIfStale(maxAge: 300)
        // the same names Your Domains lists: a lapsed one isn't yours any more
        guard let names = try? await kachatRegistry.heldNames(owner: key) else { return }
        kachatOwnedCount = names.count
        // and one that lapses while the Wallet tab is open comes off the count right then
        await kachatRegistry.dropLapsed(from: names) { kachatOwnedCount = $0.count }
    }
}

/// A chat-only account's Profile, where the posts would be (owner, 2026-12-31): its Chatting Address with what it holds,
/// its Kaspa Gifts and its usernames, on Wallet's squares. It has no Wallet tab.
struct ChatOnlyProfileCards: View {
    @EnvironmentObject private var walletManager: WalletManager
    @ObservedObject private var gifts = KaspaGiftManager.shared

    var body: some View {
        VStack(spacing: 12) {
            if let wallet = walletManager.currentWallet {
                NavigationLink {
                    ChattingAddressManageView(address: wallet.publicAddress, showsSendReceive: true)
                } label: {
                    WalletSquare(title: "Chatting Address", systemImage: "bubble.left.and.bubble.right.fill",
                                 detail: AnyView(Text(verbatim: wallet.balanceSompi.map { "\(KaspaUnit.plain($0)) \(KaspaUnit.symbol)" } ?? "--")))
                        .frame(minHeight: 116)
                }
                .buttonStyle(WalletSquarePressStyle())
            }
            HStack(spacing: 12) {
                NavigationLink {
                    KaspaGiftsView()
                } label: {
                    // what the gifts nobody has opened yet hold
                    WalletSquare(title: "Kaspa Gifts", systemImage: "gift.fill",
                                 detail: AnyView(Text(verbatim: "\(KaspaUnit.plain(gifts.lockedSompi)) \(KaspaUnit.symbol)")))
                        .frame(minHeight: 116)
                }
                .buttonStyle(WalletSquarePressStyle())
                YourDomainsCard()
                    .frame(minHeight: 116)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 24)
    }
}

/// Share Profile: K's QR screen with your picture and username (owner, 2026-12-02), as a Posts
/// profile's QR and User Info's Show QR: tap anywhere to copy your Chatting Address. Copy Share
/// Link is pinned at the bottom: it puts your profile link (the one User Info > Share sends: it
/// previews with your name and avatar) on the clipboard and says so.
struct ShareProfileSheet: View {
    let address: String
    let shareURL: URL
    @Environment(\.dismiss) private var dismiss
    /// Your name and picture, when they land while this is up.
    @ObservedObject private var identityTicker = IdentityChangeTicker.shared
    @State private var toastMessage: String?
    @State private var toastToken = UUID()

    var body: some View {
        NavigationStack {
            AddressReceiveView(
                title: ContactsManager.shared.displayName(for: address),
                address: address,
                addressLabel: AppLocalization.string("Chatting Address"),
                notes: [ReceiveNotes.ownAddress],
                icon: { KNSAvatarView(avatarURLString: nil, fallbackText: "", size: 30, contactAddress: address) }
            )
            .safeAreaInset(edge: .bottom) {
                Button {
                    UIPasteboard.general.string = shareURL.absoluteString
                    Haptics.success()
                    showToast(AppLocalization.string("Share link copied."))
                } label: {
                    Label("Copy Share Link", systemImage: "link")
                        .font(.headline)
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Capsule().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(QRScreenStyle.background.ignoresSafeArea())
            }
            .navigationTitle("Share Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .toast(message: toastMessage)
        }
        .presentationDetents([.large])
    }

    private func showToast(_ message: String) {
        let token = UUID()
        toastToken = token
        withAnimation(.easeOut(duration: 0.2)) { toastMessage = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) { toastMessage = nil }
            }
        }
    }
}

/// The Receive QR's address, decided ahead of the tap.
///
/// A plain box rather than state on a view: the value is warmed by the Profile screen and read
/// by the QR screen, which is presented by a NavigationLink and so has no chance to run anything
/// before its first frame. Process-lifetime only - it is a head start, never a source of truth,
/// and `freshReceiveAddress` re-confirms it on every open.
enum ReceiveAddressWarmCache {
    /// Kept with the account it was worked out for: another account, or the other network, must
    /// never open on this address.
    @MainActor private static var entry: (account: String, address: String)?

    @MainActor static func address(for account: String?) -> String? {
        guard let entry, entry.account == account else { return nil }
        return entry.address
    }

    @MainActor static func store(_ address: String?, for account: String?) {
        entry = address.flatMap { address in account.map { (account: $0, address: address) } }
    }
}

/// The teal name card, for any name service: the name, and an optional corner badge
/// ("Primary" on KNS, "Settling" on a `.kaspa` name still inside its settling window).
struct DomainNameCardView: View {
    let title: String
    var badge: String? = nil
    /// A small line in the bottom-right corner (Your Domains > .kachat: when it expires).
    var footnote: String? = nil
    /// The badge is a warning (an expired name in grace): red, with a warning sign, so it isn't
    /// missed (owner, 2026-11-27).
    var badgeIsWarning = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.accentColor)
                .frame(height: 100)
                .overlay(
                    Text(title)
                        .font(.title2.weight(.bold))
                        .foregroundColor(.black)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, 20)
                )

            if let badge {
                HStack(spacing: 4) {
                    if badgeIsWarning {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    Text(badge)
                }
                .font(.caption2)
                .fontWeight(.bold)
                .foregroundColor(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(badgeIsWarning ? Color.red : Color.black.opacity(0.35)))
                .padding(10)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let footnote {
                Text(verbatim: footnote)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.black.opacity(0.65))
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            }
        }
    }
}

/// Transaction history for the chatting (identity) address, reached from its dropdown in
/// Profile. Same pattern as ManageAddressesView's SpendingAddressTransactionHistoryView: tapping
/// a transaction opens it directly on whichever block explorer is selected in Settings >
/// Connection > Kaspa Explorer, rather than showing an in-app detail screen.
/// Full-featured detail screen for the wallet's own chatting/identity address — field-for-field
/// the same screen as ManageAddressesView's SpendingAddressTransactionHistoryView (balance,
/// Transaction History/UTXOs tabs, Compound UTXOs, Export private key, Explorer, Receive/Send),
/// just address-based instead of index-based. Reached from the Profile screen's Chatting Address
/// section's "Manage Address" row.
struct ChattingAddressManageView: View {
    let address: String
    /// Send and Receive at the bottom: only where Manage Addresses' card isn't behind the page
    /// (a tapped address-activity notification).
    var showsSendReceive = false

    /// The tapped transaction, while its actions are up (`transactionActionsPanel`).
    @State private var transactionActionTarget: KaspaFullTransactionResponse?

    @EnvironmentObject var chatService: ChatService
    @EnvironmentObject var settingsViewModel: SettingsViewModel

    private enum Tab: String, CaseIterable {
        case transactions = "History"
        case utxos = "UTXOs"
        case kachatDomains = "Domains"
    }

    @State private var selectedTab: Tab = .transactions
    @State private var transactions: [KaspaFullTransactionResponse] = []
    /// The last history fetch gave up partway. Kept separate from `transactions.isEmpty` because
    /// the two mean opposite things and used to render identically: a rate-limited request looked
    /// exactly like an address that has never been used.
    @State private var historyIncomplete = false
    @State private var isLoading = false
    @State private var utxos: [UTXO] = []
    @State private var isLoadingUtxos = false
    /// See `CoinControlView.loadError`.
    @State private var utxoLoadError: String?
    @State private var showReceiveSheet = false
    @State private var showSendSheet = false
    @State private var showCompoundSheet = false
    @State private var showPrivateKeySheet = false
    /// The options at the top right (`PanelMenuOverlay` draws them). Held, not observed.
    @State private var optionsMenu = PanelMenu()
    @State private var showPublicKeySheet = false
    @State private var utxoLabels: [String: String] = [:]
    /// The coin being renamed in its row (audit 2026-12-10-6 UI4: in place, never a pop-up).
    @State private var renamingUtxo: UTXO?
    @State private var renameUtxoText = ""
    @FocusState private var utxoNameFocused: Bool
    /// The coin whose rename field held the keyboard: only its losing focus ends a rename, so starting another coin's
    /// (which takes the first field away) leaves the new one open (audit 2026-12-10-7).
    @State private var utxoFocusKey: String?

    /// The wallet's own balance for this address (Manage Addresses shows the same number), so the
    /// card and Send don't sit at 0 while the UTXOs load; the UTXOs' sum only when it isn't known.
    private var balanceSompi: UInt64 {
        if let wallet = WalletManager.shared.currentWallet, wallet.publicAddress == address,
           let balance = wallet.balanceSompi {
            return balance
        }
        return utxos.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
    }

    private func outpointKey(_ utxo: UTXO) -> String {
        "\(utxo.outpoint.transactionId):\(utxo.outpoint.index)"
    }

    /// Plain names - History, UTXOs - the way the user asked for them.
    /// The .kachat page is called Usernames (owner, 2026-11-24), like the Wallet's card.
    private func tabLabel(_ tab: Tab) -> String {
        tab == .kachatDomains ? "Usernames" : tab.rawValue
    }

    private var optionItems: [FloatingActionMenu.Item] {
        var items = [AddressOptions.privateKey {
            if settingsViewModel.settings.biometricSeedPhraseEnabled {
                DeviceAuth.authenticate(reason: "Unlock to view this address's private key") {
                    showPrivateKeySheet = true
                }
            } else {
                showPrivateKeySheet = true
            }
        }]
        items.append(AddressOptions.publicKey { showPublicKeySheet = true })
        return items + AddressOptions.explorer(settingsViewModel.settings.kaspaExplorer.addressURL(for: address))
    }

    var body: some View {
        VStack(spacing: 0) {
            KaspaAddressBalanceCard(label: AppLocalization.string("Chatting Address"), address: address, sompi: balanceSompi)

            // Right above what it switches, the way Chats has it.
            PageCycleBar(
                tabs: Tab.allCases.map { (tab: $0, title: tabLabel($0)) },
                selection: $selectedTab
            )

            switch selectedTab {
            case .transactions:
                transactionsList
            case .utxos:
                utxosList
            case .kachatDomains:
                AddressDomainsTab(address: address)
            }
        }
        .navigationTitle(accountWord("Chatting Address"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                AddressOptionsButton(menu: optionsMenu) { optionItems }
            }
        }
        .overlay { PanelMenuOverlay(menu: optionsMenu) }
        .sheet(isPresented: $showPublicKeySheet) {
            AddressPublicKeyView(address: address, note: accountWord("This is the public half of your chatting address. It identifies you and cannot spend anything."))
        }
        // Send and Receive are on Manage Addresses' card (owner, 2026-11-26); only a page opened
        // from a notification, with no card behind it, keeps them.
        .safeAreaInset(edge: .bottom) {
            if showsSendReceive {
            HStack(spacing: 12) {
                Button {
                    showSendSheet = true
                } label: {
                    Label("Send", systemImage: "arrow.up.circle.fill")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .foregroundColor(.black)
                        .background(Capsule().fill(Color.accentColor))
                }
                .disabled(balanceSompi == 0)
                .opacity(balanceSompi == 0 ? 0.5 : 1)
                Button {
                    showReceiveSheet = true
                } label: {
                    Label("Receive", systemImage: "qrcode")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .foregroundColor(.black)
                        .background(Capsule().fill(Color.accentColor))
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 16)
            }
        }
        // a tapped transaction's actions, over the whole page
        .transactionActionsPanel($transactionActionTarget, address: address,
                                 row: { .init(shown($0).info, moved: shown($0).moved) },
                                 onOpenExplorer: { openInExplorer($0) })
        .sheet(isPresented: $showReceiveSheet) {
            NavigationStack {
                ChattingAddressQRView(address: address, balanceSompi: balanceSompi)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) {
                            Button("Close") { showReceiveSheet = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showSendSheet) {
            WithdrawKaspaView(fromAddress: address, availableBalanceSompi: balanceSompi,
                              lockedSource: .chatting) {
                Task {
                    await loadTransactions()
                    await loadUtxos()
                }
            }
        }
        .sheet(isPresented: $showCompoundSheet) {
            WithdrawKaspaView(fromAddress: address, availableBalanceSompi: balanceSompi, isCompoundMode: true) {
                Task {
                    await loadTransactions()
                    await loadUtxos()
                }
            }
        }
        .sheet(isPresented: $showPrivateKeySheet) {
            ChattingAddressPrivateKeyView(address: address)
        }
        // a route elsewhere closes them, as Manage Addresses' address page (audit 2026-12-10-2 M6)
        .closesOnRoute { showPublicKeySheet = false; showReceiveSheet = false; showSendSheet = false; showCompoundSheet = false; showPrivateKeySheet = false }
        // the keyboard going away (Done, return, a tap elsewhere) ends a coin's rename
        .onChange(of: utxoNameFocused) { focused in
            if focused {
                utxoFocusKey = renamingUtxo.map { outpointKey($0) }
            } else if let held = utxoFocusKey {
                utxoFocusKey = nil
                if renamingUtxo.map({ outpointKey($0) }) == held { finishUtxoRename() }
            }
        }
        .task {
            utxoLabels = WalletManager.shared.loadSpendingUtxoLabels(address: address)
            await loadTransactions()
            await loadUtxos()
        }
    }

    private var transactionsList: some View {
        List {
            if isLoading && transactions.isEmpty {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
            } else if transactions.isEmpty && historyIncomplete {
                // A failed fetch is not an empty history. Saying "No transactions yet." here was
                // a confident answer about someone's money that the app had not actually got.
                VStack(alignment: .leading, spacing: 8) {
                    Text("Could not load transactions.")
                        .foregroundColor(.secondary)
                    Button("Try Again") {
                        Task { await loadTransactions() }
                    }
                    .font(.subheadline.weight(.semibold))
                }
            } else if transactions.isEmpty {
                Text("No transactions yet.")
                    .foregroundColor(.secondary)
            } else {
                if historyIncomplete {
                    // Some pages landed, some did not. Say so rather than letting a truncated
                    // list read as the whole history.
                    Text("Some transactions could not be loaded. Pull to refresh to try again.")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
                ForEach(transactions, id: \.transactionId) { tx in
                    Button {
                        Haptics.impact(.light)
                        // Tapping a transaction asks what to do with it.
                        transactionActionTarget = tx
                    } label: {
                        transactionRow(tx)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            await loadTransactions()
        }
    }

    private var utxosList: some View {
        List {
            if utxos.count > 1 {
                Section {
                    Button {
                        showCompoundSheet = true
                    } label: {
                        HStack {
                            Image(systemName: "arrow.triangle.merge")
                            Text("Compound UTXOs")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                } footer: {
                    Text("Combines all UTXOs at this address into a single one, to reduce the number of inputs a future send needs.")
                }
            }
            if isLoadingUtxos && utxos.isEmpty {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
            } else if utxos.isEmpty {
                if let utxoLoadError {
                    UtxoLoadFailureRow(detail: utxoLoadError) {
                        Task { await loadUtxos() }
                    }
                } else {
                    Text("No UTXOs.")
                        .foregroundColor(.secondary)
                }
            } else {
                ForEach(Array(utxos.enumerated()), id: \.offset) { _, utxo in
                    utxoRow(utxo)
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            await loadUtxos()
        }
    }

    /// Saved once, when the rename ends (an empty name clears the label).
    private func finishUtxoRename() {
        guard let utxo = renamingUtxo else { return }
        renamingUtxo = nil
        WalletManager.shared.setSpendingUtxoLabel(address: address, outpointKey: outpointKey(utxo), label: renameUtxoText)
        utxoLabels = WalletManager.shared.loadSpendingUtxoLabels(address: address)
    }

    private func utxoRow(_ utxo: UTXO) -> some View {
        let isRenaming = renamingUtxo.map { outpointKey($0) } == outpointKey(utxo)
        return HStack(spacing: 12) {
            Image(systemName: utxo.isCoinbase ? "cube.fill" : "circle.grid.2x2.fill")
                .font(.title2)
                .foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                if isRenaming {
                    InlineRenameField(placeholder: AppLocalization.string("Name"), draft: $renameUtxoText,
                                      focused: $utxoNameFocused, font: .caption.weight(.bold)) {
                        utxoNameFocused = false
                    }
                } else if let label = utxoLabels[outpointKey(utxo)], !label.isEmpty {
                    Text(label)
                        .font(.caption)
                        .fontWeight(.bold)
                        .foregroundColor(.accentColor)
                }
                Text(verbatim: "\(formatKasExact(utxo.amount)) \(KaspaUnit.symbol)")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Text("\(utxo.outpoint.transactionId):\(utxo.outpoint.index)")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if utxo.isCoinbase {
                Text("Coinbase")
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundColor(.secondary)
            }
            Button {
                if isRenaming {
                    utxoNameFocused = false
                    // ended here too: a field that never took the keyboard has no focus to lose
                    finishUtxoRename()
                    return
                }
                // another coin's rename ends (and saves) first
                finishUtxoRename()
                renameUtxoText = utxoLabels[outpointKey(utxo)] ?? ""
                renamingUtxo = utxo
                // a turn later: the field doesn't exist yet on this tap
                DispatchQueue.main.async { utxoNameFocused = true }
            } label: {
                Image(systemName: isRenaming ? "checkmark" : "pencil")
                    .foregroundColor(.accentColor)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // icon only: a name for VoiceOver (audit 2026-12-10-6 L14)
            .accessibilityLabel(Text(isRenaming ? "Done" : "Rename"))
        }
        .padding(.vertical, 4)
    }

    private func loadUtxos() async {
        isLoadingUtxos = true
        do {
            utxos = try await NodePoolService.shared.getUtxosByAddresses([address])
            utxoLoadError = nil
        } catch {
            // The list keeps what it had; an outage is not an empty address.
            utxoLoadError = UserFacingError.message(for: error)
        }
        isLoadingUtxos = false
    }

    /// What a transaction did to this address, as its row shows it and its panel tells it (audit 2026-12-05-2 M9: the
    /// panel had worked it out its own way, from the smallest outside output).
    private func shown(_ tx: KaspaFullTransactionResponse) -> (info: (isOutgoing: Bool, amountSompi: UInt64)?, moved: Bool, change: [(label: String, sompi: UInt64)]) {
        var info = tx.direction(for: address)
        // As Manage Addresses' history (owner, 2026-11-22): Sent counts what went to other
        // people, each of this wallet's other addresses that got change has its own line, and
        // all of it to our own addresses is Moved.
        var toOthers: UInt64 = 0
        var change: [(label: String, sompi: UInt64)] = []
        if info?.isOutgoing == true {
            let this = address.lowercased()
            for output in tx.outputs {
                guard let to = output.scriptPublicKeyAddress?.lowercased(), !to.isEmpty, to != this else { continue }
                if let label = WalletManager.shared.ownAddressLabel(for: to) {
                    if let index = change.firstIndex(where: { $0.label == label }) {
                        change[index].sompi = change[index].sompi.addingSaturated(output.amount)
                    } else {
                        change.append((label, output.amount))
                    }
                } else {
                    toOthers = toOthers.addingSaturated(output.amount)
                }
            }
        }
        var changeTotal = change.reduce(UInt64(0)) { $0 + $1.sompi }
        // A swap also spends the pool's coins: count only what left this wallet (several of its
        // addresses funding one send each show the whole send).
        if info?.isOutgoing == true,
           let own = tx.ownHistoryAmount(for: address, toOthers: toOthers, ownChange: changeTotal,
                                         isOwnAddress: { WalletManager.shared.ownAddressLabel(for: $0) != nil }) {
            if own.isOutgoing {
                toOthers = own.amountSompi
            } else {
                info = (isOutgoing: false, amountSompi: own.amountSompi)
                change = []
                changeTotal = 0
            }
        }
        let moved = info?.isOutgoing == true && toOthers == 0 && changeTotal > 0
        if info?.isOutgoing == true {
            info!.amountSompi = moved ? changeTotal : toOthers
        }
        return (info, moved, change)
    }

    private func transactionRow(_ tx: KaspaFullTransactionResponse) -> some View {
        let (info, moved, change) = shown(tx)
        let row = AddressHistoryKind(kind: tx.kind, isOutgoing: info?.isOutgoing, isMoved: moved, tint: info?.isOutgoing == true ? .red : .green)
        return HStack(spacing: 12) {
            row.icon

            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(row.color)
                ForEach(Array(change.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: moved
                         ? String(format: AppLocalization.string("To %@"), line.label)
                         : String(format: AppLocalization.string("Change %@ to %@"),
                                  "\(formatKasExact(line.sompi)) \(KaspaUnit.symbol)", line.label))
                        .font(.caption2.weight(.medium))
                        .foregroundColor(.orange)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Text(tx.transactionId)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let blockTime = tx.blockTime {
                    Text(Date(timeIntervalSince1970: Double(blockTime) / 1000).formatted(Self.blockTimeFormat))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                if let info {
                    Text(verbatim: "\(info.isOutgoing ? "-" : "+")\(formatKasExact(info.amountSompi)) \(KaspaUnit.symbol)")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .foregroundColor(info.isOutgoing ? .red : .green)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .layoutPriority(1)
                }
                // The network fee this transaction paid (inputs minus outputs).
                if let fee = tx.feeText() {
                    Text(fee)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Image(systemName: "arrow.up.right.square")
                    .font(.caption)
                    .foregroundColor(.accentColor)
            }
        }
        .padding(.vertical, 4)
    }

    /// Built once: `Date.formatted(date:time:)` resolves a fresh style per call, and this runs
    /// for every transaction row on every render of the list.
    private static let blockTimeFormat = Date.FormatStyle(date: .abbreviated, time: .shortened)

    private func loadTransactions() async {
        isLoading = true
        // Confirmed live against api.kaspa.org that limit=500 works fine in a single call
        // (~0.7s) - cuts this from up to 4 sequential round trips down to 1.
        let result = await chatService.fetchFullTransactionsResult(for: address, pageSize: 200, maxTransactions: 200)
        // block rewards the chain never accepted paid nothing: not history
        transactions = result.transactions.filter(\.belongsInHistory)
        historyIncomplete = !result.complete
        isLoading = false
    }

    private func openInExplorer(_ tx: KaspaFullTransactionResponse) {
        guard let url = settingsViewModel.settings.kaspaExplorer.txURL(for: tx.transactionId) else { return }
        KaChatLinkRouter.openAnywhere(url)
    }
}

/// Private-key reveal for the wallet's own chatting/identity address — mirrors
/// SpendingAddressPrivateKeyView, but reads the wallet's own root private key rather than a
/// derived spending key, since the identity address isn't part of the spending-chain derivation.
/// Gated by `biometricSeedPhraseEnabled` (not `biometricSpendingKeyEnabled`) since this is the
/// wallet's primary key, matching the same higher-stakes gate as Settings > Account.
private struct ChattingAddressPrivateKeyView: View {
    let address: String
    @Environment(\.dismiss) private var dismiss

    @State private var isRevealed = false
    @State private var revealToken = UUID()
    @State private var toastMessage: String?
    @State private var toastToken = UUID()

    private var privateKeyHex: String {
        WalletManager.shared.getPrivateKey()?.hexString ?? "Unavailable"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Security Warning", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundColor(.orange)
                    Text("Anyone with this address's private key can spend its funds. Never share it with anyone.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .padding()
                .background(Color.orange.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 12))

                if isRevealed {
                    SecureView {
                        Text(privateKeyHex)
                            .font(.system(.footnote, design: .monospaced))
                            .multilineTextAlignment(.center)
                            .padding()
                            .frame(maxWidth: .infinity)
                            .background(Color(.systemGray6))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    Button {
                        copySensitiveToClipboard(privateKeyHex)
                        Haptics.success()
                        showToast("Private key copied. Clipboard will clear in 30s.")
                    } label: {
                        Label("Copy Private Key Hex", systemImage: "doc.on.doc")
                    }
                    .padding(.top)
                } else {
                    Button {
                        isRevealed = true
                        let token = UUID()
                        revealToken = token
                        DispatchQueue.main.asyncAfter(deadline: .now() + 7) {
                            if revealToken == token {
                                isRevealed = false
                            }
                        }
                    } label: {
                        VStack(spacing: 12) {
                            Image(systemName: "eye.slash.fill")
                                .font(.largeTitle)
                            Text("Tap to reveal private key")
                                .font(.subheadline)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(60)
                        .background(Color(.systemGray6))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .foregroundColor(.secondary)
                }

                Spacer()
            }
            .padding()
            .navigationTitle(accountWord("Chatting Address"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Close") { dismiss() }
                }
            }
            .toast(message: toastMessage)
        }
    }

    /// Sensitive copy: hard 30s system expiration + localOnly (no Universal Clipboard sync);
    /// the asyncAfter wipe is an in-app belt-and-suspenders clear (see SettingsView's twin).
    private func copySensitiveToClipboard(_ value: String) {
        UIPasteboard.general.setItems(
            [["public.utf8-plain-text": value]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(30)]
        )
        // cleared only if nothing was copied since, judged by the change count: reading the clipboard
        // would read what another app put there (audit 2026-12-10-4 L4)
        let copiedChange = UIPasteboard.general.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
            if UIPasteboard.general.changeCount == copiedChange {
                UIPasteboard.general.items = []
            }
        }
    }

    private func showToast(_ message: String) {
        let token = UUID()
        toastToken = token
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }
}

/// An address's public key, from the Address Actions sheet.
///
/// Nothing is derived or unlocked to show this: a Kaspa P2PK address IS its public key in bech32,
/// so this decodes the address the screen already has. No reveal gate and no clipboard expiry
/// either - unlike the private key alongside it, this is a value you hand out on purpose.
struct AddressPublicKeyView: View {
    let address: String
    let note: LocalizedStringKey
    @Environment(\.dismiss) private var dismiss

    @State private var toastMessage: String?
    @State private var toastToken = UUID()

    /// nil only for an address shape that carries no key (script-hash), which the wallet's own
    /// chatting address never is.
    private var publicKeyHex: String? {
        KaspaAddress.publicKey(from: address)?.hexString
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Safe to share", systemImage: "checkmark.seal.fill")
                        .font(.headline)
                        .foregroundColor(.accentColor)
                    Text(note)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .padding()
                .background(Color.accentColor.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 12))

                if let publicKeyHex {
                    Text(publicKeyHex)
                        .font(.system(.footnote, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .padding()
                        .frame(maxWidth: .infinity)
                        .background(Color(.systemGray6))
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                    Button {
                        UIPasteboard.general.string = publicKeyHex
                        Haptics.success()
                        showToast("Public key copied")
                    } label: {
                        Label("Copy Public Key", systemImage: "doc.on.doc")
                    }
                } else {
                    Text("This address does not carry a public key.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }

                Spacer()
            }
            .padding()
            .navigationTitle("Public Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Close") { dismiss() }
                }
            }
            .toast(message: toastMessage)
        }
    }

    private func showToast(_ message: String) {
        let token = UUID()
        toastToken = token
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }
}

/// The Chatting Address's receive page, on the shared receive screen (`AddressReceiveView`,
/// owner's design 2026-11-19, as in KaPay): its QR on white, the note that it shows your .kachat
/// name, what may be sent there, and what it's for. A tap anywhere copies it. What is this? says in a few words what the
/// address is and how much Kaspa it needs (owner, 2026-12-25).
struct ChattingAddressQRView: View {
    let address: String
    let balanceSompi: UInt64?
    var showsBalance = true
    var subtitle: String = "Use for chatting and acquiring usernames."
    @State private var asksWhat = false

    /// A text costs about 0.0018 KAS (INVITES.md), so 1 KAS is some 500 of them.
    private var explanation: String {
        [
            AppLocalization.string("It's the address you chat from. Your messages and posts come from it, so people know it's you."),
            String(format: AppLocalization.string("Each message is a Kaspa transaction with a small network fee: about %@ for a text, more for photos and voice notes."),
                   KaspaUnit.groupedAmount(200_000)),
            String(format: AppLocalization.string("%@ is plenty to start. It covers hundreds of messages."), KaspaUnit.groupedAmount(100_000_000)),
            AppLocalization.string("Keep only what you need for chatting here, and the rest on your other addresses in Wallet."),
        ].joined(separator: "\n\n")
    }

    var body: some View {
        AddressReceiveView(
            title: AppLocalization.string("Chatting Address"),
            address: address,
            balanceLine: showsBalance ? balanceSompi.map(KaspaUnit.groupedAmount) : nil,
            privacyNote: ReceiveNotes.chattingAddress,
            notes: [
                ReceiveNotes.ownAddress,
                // Looked up, not shown verbatim - it read English in every language.
                ReceiveNote(kind: .info, text: AppLocalization.string(subtitle)),
            ],
            icon: { KaspaLogoIcon() },
            choices: { whatIsThis }
        )
        .navigationBarTitleDisplayMode(.inline)
        .panelQuestion("What Is the Chatting Address?", note: explanation, isPresented: $asksWhat,
                       choices: [.init(title: "OK", icon: "checkmark")])
    }

    /// Not on a wallet-only account: nobody chats from its Main Address.
    @ViewBuilder
    private var whatIsThis: some View {
        if !WalletOnly.isOn {
            Button {
                Haptics.impact(.light)
                asksWhat = true
            } label: {
                Label("What is this?", systemImage: "questionmark.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 36)
                    .background(Capsule().fill(Color.accentColor.opacity(0.16)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }
}

/// Fee-priority tiers for the Withdraw Kaspa flow — each tier is a multiplier applied to the
/// already-estimated base (Normal) fee, letting the user pay extra during network congestion
/// without a second network round-trip per tier.
enum WithdrawFeeTier: String, CaseIterable, Identifiable, Hashable {
    case normal = "Normal"
    case fast = "Fast"
    case priority = "Priority"

    var id: String { rawValue }

    var multiplier: UInt64 {
        switch self {
        case .normal: return 1
        case .fast: return 2
        case .priority: return 5
        }
    }
}

/// Custom success card replacing a plain alert so the transaction id can be a real tappable
/// link (native SwiftUI alerts can't embed interactive text in their message) - shared by every
/// "you just sent Kaspa" flow (chatting-address withdraw, Manage Addresses' per-address send).
/// Sends a plain KAS transfer from the wallet's chatting (identity) address to an arbitrary
/// recipient address. Reuses AddContactView's address-entry conventions (paste/QR scan,
/// live validation) but with an amount field instead of a contact-name field, since this
/// isn't creating a contact.
struct WithdrawKaspaView: View {
    let fromAddress: String
    let availableBalanceSompi: UInt64?
    /// Pre-fills the recipient with `fromAddress` itself (a self-send) and auto-fills Max, for
    /// the "Compound UTXOs" entry point - merges every UTXO at this address into one. Locks the
    /// recipient field instead of just pre-filling it, matching SpendingAddressWithdrawView's
    /// identical Compound UTXOs behavior.
    var isCompoundMode: Bool = false
    /// Pre-fills the recipient (Address Book > Send KAS); it stays editable.
    var prefillAddress: String? = nil
    /// What the pre-filled address is called, when nothing else names it (a vault, the Shared Pot).
    var prefillName: String? = nil
    /// Someone's payment request (a tapped or pasted link): its address is locked in, its amount
    /// and memo filled in. A request pasted into the recipient field does the same.
    var paymentRequest: PaymentRequest? = nil
    /// A swap's deposit to ChangeNOW: address, amount and From were all settled on the order, so it
    /// opens on the Review.
    var isSwapDeposit = false
    /// Gift Kaspa (Wallet's Send, owner 2026-12-04): no one to name. It opens on the amount, with how long there is to
    /// open it, the Kaspa goes to a contract address made for the link (`gift`), and it ends on its QR code.
    var isGift = false
    /// Covenants: what's sent leaves from this rule, which puts it on hold first. There is no From to pick, and the
    /// fee is the network's.
    var rule: VaultID? = nil
    /// The pre-filled recipient can't be changed (Kaspa put under a rule, a pot, a requester).
    var recipientIsFixed = false
    /// What a fixed recipient is. Only Kaspa put under a waiting period gets that rule's minimum,
    /// title and warning; a gift for someone who asked had all three by mistake ("Add at least
    /// 0.5 KAS" for a 0.2 KAS gift, owner 2026-12-06).
    /// No default: each caller says which, and nil (the invite pot) gets none of them (audit 2026-12-06 L6).
    enum FixedRecipient { case giftRequestPot, person }
    var fixedRecipient: FixedRecipient? = nil
    /// The fixed recipient is everyone's invite pot (`InvitesView`).
    var isForInvites = false
    /// Opened from one address's history (its Send button): the Kaspa leaves from that address
    /// and the From section offers no other.
    var lockedSource: SendSource? = nil
    /// A website's `sendKaspa` in K's browser (`KaChatSiteWallet`): its host. The send opens on
    /// the Review (address, amount and From are fixed), says who asked, and hands the txid back
    /// through `onSent`.
    var siteHost: String? = nil
    var onComplete: (() -> Void)? = nil
    /// After `onComplete` so a trailing closure still means `onComplete`.
    var onSent: ((String) -> Void)? = nil
    /// The send went out but the network's answer was lost (`SendOutcomeUnknownError`): it may
    /// land. A site's request is answered "may have been sent" (4002) with the txid, and Swap's
    /// deposit is marked sent, so neither invites paying again (audit 2026-11-27 M1, M3).
    var onOutcomeUnknown: ((String) -> Void)? = nil
    /// Right before it leaves.
    var onWillSend: (() -> Void)? = nil
    /// Under a 1:1 chat's composer (owner, 2026-12-08: a chat's + > Send > Kaspa Gift, keyboard-sized as Send Kaspa's):
    /// slim steps, a tap to send instead of the swipe, and no QR screen at the end: the gift's link goes to the chat
    /// (`onGiftLink`), then the panel closes (`onClose`).
    var inlineChat = false
    var onGiftLink: ((KaspaGiftLink) -> Void)? = nil
    var onClose: (() -> Void)? = nil
    /// The chat's guard for this panel: it says when the chat closed the panel (`cancelled`) and reads whether a send runs
    /// (`isSending`). Set by the chat, never by this view going off screen, which a tab switch does too (audit 2026-12-08-5
    /// H1).
    var giftGuard: GiftSendGuard? = nil
    /// What a send that ended with its panel gone says, for the chat to show (M4).
    var onGiftNotice: ((String) -> Void)? = nil
    @State private var ownGuard = GiftSendGuard()
    private var sendGuard: GiftSendGuard { giftGuard ?? ownGuard }
    /// The gift's send got no answer: its Review is final (Done), never a second send to the same address (M1).
    @State private var giftOutcomeUnknown = false

    /// Cancel and Done: the panel's own close in a chat, else this sheet's.
    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
    /// A site's send ended "may have been sent" (4002): this sheet sends nothing more. A second
    /// transaction's id would never reach the page (audit 2026-12-01 L6).
    @State private var siteSendSettled = false

    /// The gift's link and address, made again whenever its day changes.
    @State private var gift: KaspaGiftDraft?
    /// The account the gift's draft was made for: its keys are that account's, so no other account's Kaspa funds it
    /// (audit 2026-12-08-6 M1).
    @State private var giftOwner: String?
    /// The send a rule put on hold: what the last screen says about it.
    @State private var ruleHold: WaitingPeriodManager.Hold?
    /// What the Review was priced at, sompi a gram: the withdrawal is built at the same.
    @State private var ruleRate: Double?
    /// How long they have to open it, or the day picked instead.
    @State private var giftLifetime: TimeInterval? = KaspaGift.usualLifetime
    /// Expires shows the calendar (a date, not a length).
    @State private var choosingGiftDate = false
    @State private var giftDay = Self.earliestGiftDay

    /// The request this send pays, if any (`paymentRequest`, or one pasted in).
    @State private var activeRequest: PaymentRequest?
    /// Where the Kaspa leaves from (the From section): the chatting address by default.
    @State private var source: SendSource = .chatting
    /// The From addresses ticked (`allowsSeveral`): one is `source`, two or more a Multi Send (owner, 2026-12-15).
    @State private var picks: [SendSource] = []
    /// Ticked or unticked by hand: nothing is ticked for them after that.
    @State private var wasTicked = false
    /// What a Multi Send spends from each, as priced for the Review.
    @State private var multiPlan: MultiSendPlan?
    /// The From address's balance, loaded by the From step.
    @State private var sourceBalanceSompi: UInt64?
    /// The From balance couldn't be read; Retry bumps the count to read again (audit 2026-12-10-4 L5).
    @State private var sourceBalanceFailed = false
    @State private var sourceBalanceRetry = 0
    /// A step slide in progress (`StepSlideState`).
    @State private var stepSlide = StepSlideState()

    /// Unobserved: only their methods are called, and observing them redrew Send Kaspa on every
    /// chat change, during the step slides and the swipe-up lift too (smoothness audit L3).
    private var chatService: ChatService { ChatService.shared }
    private var contactsManager: ContactsManager { ContactsManager.shared }
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var priceModel = KasPriceModel.shared
    @StateObject private var fiatAmountState = KaspaFiatAmountState()

    @State private var addressInput = ""
    /// To's Your Other Addresses (owner, 2026-12-17): its dropdown, the addresses in it, and the one picked with its name.
    @State private var ownMenu = PanelMenu()
    @State private var ownEntries: [SpendingAddressEntry] = []
    @State private var ownPick: (address: String, name: String)?
    @State private var isFindingOwn = false
    @State private var ownProblem: String?
    @State private var isValidAddress = false
    @State private var amountInput = ""
    @State private var showQRScanner = false
    @State private var isSending = false
    @State private var errorMessage: String?
    /// The completed send, driving the sent-confirmation half sheet.
    @State private var sentTransaction: SentTransaction?
    /// Out, and still not in a block (`SlowSends`); its fee being raised takes the screen's place.
    @State private var stillWaiting: SwipeUpWaiting?
    /// The Still Waiting look that's current: an older one waking on the beat stops (audit 2026-12-21 B3).
    @State private var waitingRound = 0
    @State private var raising: String?

    @State private var isResolvingKNS = false
    @State private var resolvedAddress: String?
    @State private var resolvedDomain: String?
    /// Every service's answer for a typed name and the one in use: the rest go under "Other domains".
    @State private var nameResolutions: [NameResolution] = []
    @State private var selectedTLD: NameServiceTLD?
    @State private var knsError: String?

    @State private var feeTier: WithdrawFeeTier = .normal
    @State private var normalFeeSompi: UInt64?
    /// The fee this exact send pays at the chosen speed (network fee, extra and any change too
    /// small to keep), from an estimate made with that extra; nil until it is known.
    @State private var builtFeeSompi: UInt64?
    @State private var isEstimatingFee = false
    @State private var isEstimatingMax = false
    /// The Max on screen is what one transaction can carry, not the whole balance (the address
    /// holds more coins than one transaction can spend).
    @State private var maxCapped = false
    /// The latest Max request: an older one finishing later (a speed tapped twice fast) is dropped.
    @State private var maxRequest = UUID()
    @State private var customExtraFeeSompi: UInt64?
    /// A speed picked: it drops any custom fee, even when it's the speed already lit (audit 2026-12-10-4 M11).
    private var feeTierBinding: Binding<WithdrawFeeTier> {
        Binding(get: { feeTier }, set: { tier in
            customExtraFeeSompi = nil
            isEditingFee = false
            feeTier = tier
            if usedMax { setMaxAmount() }
        })
    }
    @State private var isEditingFee = false
    @State private var customFeeText = ""

    @State private var manualUtxos: [UTXO]?
    @State private var showCoinControl = false
    /// A quantum source's coins one transaction can't carry (audit 2026-12-01 M2): they stay
    /// behind the key this send reveals, and the Review says so.
    @State private var coinsLeftBehind = 0
    /// The send comes from a quantum (KIP-22) spending address.
    private var sourceIsQuantum: Bool {
        (source.spendingIndex ?? -1) >= WalletManager.quantumIndexBase
    }

    /// The step on screen; nil until the first move (then `initialStep`).
    @State private var step: Step?
    /// A gift's amount step has been on screen: From has a Back to it.
    @State private var giftAmountSeen = false
    /// The last move went forward: the next step comes in from the right.
    @State private var stepForward = true
    /// The amount is Max: a fee or coin change works it out again.
    @State private var usedMax = false
    /// Why the fee couldn't be worked out (usually: not enough Kaspa for the amount and fee).
    @State private var feeError: String?
    /// The fee being typed on the fee screen, in KAS.
    @State private var feeDraft = ""


    /// The actual address to use (resolved from a KNS domain, or the direct input).
    private var effectiveAddress: String {
        gift?.address ?? resolvedAddress ?? addressInput
    }

    private var amountSompi: UInt64? {
        guard let sompi = KaspaUnit.sompi(fromUserText: amountInput), sompi > 0 else { return nil }
        return sompi
    }

    /// True once we have a usable recipient — either a resolved KNS domain or a directly
    /// valid Kaspa address (mirrors AddContactView.canAdd's precedence).
    private var hasValidRecipient: Bool {
        if isGift { return gift != nil }
        if resolvedAddress != nil { return true }
        return isValidAddress && !isResolvingKNS
    }

    /// The swipe waits for the amount and the fee it shows to be the ones that will be sent: not
    /// while Max or the fee is being worked out again, and not when the fee couldn't be.
    private var canSend: Bool {
        hasValidRecipient && amountSompi != nil && !isSending && giftProblem == nil
            && !isEstimatingMax && !isEstimatingFee && feeError == nil && totalFeeSompi != nil
    }

    /// Extra priority tip on top of the base (Normal-tier) fee, for network congestion.
    /// A manually-entered custom fee (tapped on the Network Fee row) overrides the tier
    /// multiplier until a tier is tapped again.
    private var extraFeeSompi: UInt64 {
        guard let normalFeeSompi else { return 0 }
        if let customExtraFeeSompi { return customExtraFeeSompi }
        return normalFeeSompi * (feeTier.multiplier - 1)
    }

    private var totalFeeSompi: UInt64? {
        guard normalFeeSompi != nil else { return nil }
        return builtFeeSompi
    }

    /// Debounce/cancellation key. The speed and a custom fee are in it: a bigger extra can make the
    /// send take another coin, or no longer leave change worth keeping, so the fee shown is worked
    /// out with the extra actually paid rather than added on top of the Normal estimate.
    /// Bumped when a send stopped because its fee went up: the Review works the fee out again.
    @State private var feeRefresh = 0

    /// Where it leaves from, for the tasks that depend on it.
    private var sourceKey: String {
        isMulti ? picks.compactMap(\.address).sorted().joined(separator: ",") : "\(source.spendingIndex ?? -1)"
    }

    private var feeEstimationKey: String {
        let manualKey = manualUtxos?.map { "\($0.outpoint.transactionId):\($0.outpoint.index)" }.sorted().joined(separator: ",") ?? ""
        return "\(hasValidRecipient ? effectiveAddress : "")|\(amountSompi ?? 0)|\(manualKey)|\(sourceKey)|\(feeTier.rawValue)|\(customExtraFeeSompi.map { String($0) } ?? "")|\(feeRefresh)"
    }

    /// The three steps of a send: who it goes to, how much (on the app's own keypad, so no
    /// keyboard stays up), and a review where only the fee and coin control can change before
    /// swiping up to send.
    private enum Step: Int { case recipient, expiry, from, amount, review, fee, link }

    /// The step a send opens on: Compound UTXOs straight to the review (its recipient and amount
    /// are set), a payment request or a pre-filled recipient to From (or the amount, when From
    /// is fixed).
    private var initialStep: Step {
        if isCompoundMode || siteHost != nil || isSwapDeposit { return .review }
        // a gift starts on where it comes from (owner, 2026-12-06), then the amount
        if isGift { return onlySource == nil ? .from : .amount }
        if paymentRequest != nil || prefillAddress != nil { return afterRecipient }
        return .recipient
    }

    /// The step after To: From, unless the send's From is fixed (an address's own Send).
    private var afterRecipient: Step { onlySource == nil && rule == nil ? .from : .amount }

    /// The one address it can leave from: the one it was opened for, or a chat-only account's Chatting Address, its only one
    /// (owner, 2026-12-31). No From step then.
    private var onlySource: SendSource? { lockedSource ?? (ChatOnly.isOn && rule == nil ? .chatting : nil) }

    private var currentStep: Step { step ?? initialStep }

    private var screenTitle: String {
        if isGift { return "Kaspa Gift" }
        if isForInvites { return "Add to the Pot" }
        if recipientIsFixed { return fixedRecipient == .person ? "Gift Kaspa" : "Add Kaspa" }
        return isCompoundMode ? "Compound UTXOs" : (activeRequest != nil && siteHost == nil && !isSwapDeposit ? "Payment Request" : "Send Kaspa")
    }

    /// Where Back goes from a step; nil for the first one. A payment request opened from a link
    /// has no recipient step (its address is fixed).
    private func backStep(from step: Step) -> Step? {
        switch step {
        case .recipient: return nil
        case .expiry: return .amount
        // a gift's From opened from its amount goes back to it (audit 2026-12-06 L12)
        case .from: return isGift ? (giftAmountSeen ? .amount : nil) : (paymentRequest != nil || recipientIsFixed ? nil : .recipient)
        case .amount:
            if isGift { return onlySource == nil ? .from : nil }
            if onlySource == nil, rule == nil { return .from }
            return (isCompoundMode || paymentRequest != nil || recipientIsFixed && rule == nil) ? nil : .recipient
        case .review: return (isCompoundMode || siteHost != nil || isSwapDeposit) ? nil : .amount
        case .fee: return .review
        case .link: return nil
        }
    }

    private func go(to next: Step) {
        stepSlide.begin()
        dismissSystemKeyboard()
        if next == .recipient, activeRequest != nil, paymentRequest == nil {
            // back from a pasted request: start the recipient over
            activeRequest = nil
            addressInput = ""
            amountInput = ""
            fiatAmountState.reset()
            usedMax = false
        }
        if isGift, next == .amount { giftAmountSeen = true }
        // a gift's calendar is opened from the amount, and goes back to it
        stepForward = isGift && next == .expiry ? true
            : isGift && currentStep == .expiry ? false : next.rawValue > currentStep.rawValue
        // The leaving step re-renders with the new direction before it animates out.
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { step = next }
        }
    }

    private var stepTransition: AnyTransition {
        .asymmetric(insertion: .move(edge: stepForward ? .trailing : .leading),
                    removal: .move(edge: stepForward ? .leading : .trailing))
    }

    /// The amount is more than the From address holds.
    private var exceedsBalance: Bool {
        guard let amountSompi, let sourceBalanceSompi else { return false }
        return amountSompi > sourceBalanceSompi
    }

    private var canContinueFromAmount: Bool {
        hasValidRecipient && amountSompi != nil && !exceedsBalance && !isEstimatingMax && giftProblem == nil
            && (rule == nil || feeError == nil)
    }

    /// Too little to be given as a gift, or put under a rule.
    private var giftProblem: String? {
        if let vaultProblem { return vaultProblem }
        let least: UInt64? = isForInvites ? InviteContracts.leastAddedSompi
            : paysOwnVault ? WaitingPeriod.minimumDepositSompi
            // what takes requests: a coin's least plus one request's fee (audit 2026-12-06 L3)
            : fixedRecipient == .giftRequestPot ? GiftRequestPot.least + GiftRequestPot.maxFee : nil
        if recipientIsFixed || paysOwnVault, let least, let amountSompi, amountSompi < least {
            return String(format: AppLocalization.string("Add at least %@."), WaitingPeriodText.amount(least))
        }
        guard isGift, let amountSompi, amountSompi < KaspaGift.minimumSompi else { return nil }
        return String(format: AppLocalization.string("A gift needs at least %@."), "\(KaspaUnit.plain(KaspaGift.minimumSompi)) \(KaspaUnit.symbol)")
    }

    var body: some View {
        if let raising {
            RaiseFeeView(id: raising, onDone: {
                close()
                onComplete?()
            }, onReplaced: { txId in if isSwapDeposit { onSent?(txId) } })
            .sendKaspaSheetSizing()
            .interactiveDismissDisabled()
            .transition(.move(edge: .leading))
        } else if inlineChat {
            stepsView
                // whether a send runs, for the chat: it doesn't close the panel under one (audit 2026-12-08-5 M3)
                .onChange(of: isSending) { sendGuard.isSending = $0 }
        } else {
            NavigationStack {
                stepsView
                    .toolbar(.hidden, for: .navigationBar)
            }
            .sendKaspaSheetSizing()
            .interactiveDismissDisabled()
            // a route may close it until something is going out (audit 2026-12-08-5 M2)
            .idleSendSheet(busy: isSending && stillWaiting == nil)
            .onDisappear {
                // closed by a route while it said it's waiting
                guard stillWaiting != nil else { return }
                stillWaiting = nil
                SlowSends.shared.leaveAll()
            }
        }
    }

    private var stepsView: some View {
            ZStack {
                switch currentStep {
                case .recipient:
                    recipientStep.transition(stepTransition)
                case .expiry:
                    expiryStep.transition(stepTransition)
                case .from:
                    fromStep.transition(stepTransition)
                case .amount:
                    amountStep.transition(stepTransition)
                case .review:
                    reviewStep.transition(stepTransition)
                case .fee:
                    feeStep.transition(stepTransition)
                case .link:
                    giftLinkStep.transition(stepTransition)
                }
            }
            .ignoresKeyboardWhileSliding(stepSlide)
            // The recipient card only shows the lookup; this screen runs it.
            .onChange(of: addressInput) { handleInputChange($0) }
            // what it costs depends on the address it goes to (audit 2026-12-17 M6)
            .onChange(of: effectiveAddress) { _ in
                if usedMax, hasValidRecipient, !allowsSeveral || !picks.isEmpty { setMaxAmount() }
            }
            // coins picked on one address can't pay from another
            .onChange(of: source) { _ in
                manualUtxos = nil
                if usedMax { setMaxAmount() }
            }
            .onChange(of: picks) { _ in
                multiPlan = nil
                manualUtxos = nil
                if usedMax, !picks.isEmpty { setMaxAmount() }
            }
            // the From address's balance: the amount's Available and its check
            .task(id: isMulti ? "\(sourceKey)|\(sourceBalanceRetry)" : "\(source)|\(sourceBalanceRetry)") {
                sourceBalanceSompi = nil
                sourceBalanceFailed = false
                if isMulti {
                    guard !picks.isEmpty else { return }
                    // taps on the list come fast: one read once they stop
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    guard !Task.isCancelled else { return }
                    let balance = try? await chatService.multiSendBalance(picks)
                    guard !Task.isCancelled else { return }
                    sourceBalanceSompi = balance
                    sourceBalanceFailed = balance == nil
                    return
                }
                if let rule {
                    await WaitingPeriodManager.shared.refresh()
                    guard !Task.isCancelled else { return }
                    sourceBalanceSompi = WaitingPeriodManager.shared.balances[rule]
                    return
                }
                guard let address = source.address else { return }
                // A failed read says nothing about the balance: left unknown, not shown as 0; nor an empty answer only the
                // REST API gave (audit 2026-12-08-6 L6)
                guard let read = try? await NodePoolService.shared.getUtxosByAddressesSourced([address]), !Task.isCancelled,
                      !(read.fromRest && read.utxos.isEmpty) else {
                    // said, with a retry, never a spinner for good (audit 2026-12-10-4 L5)
                    if !Task.isCancelled { sourceBalanceFailed = true }
                    return
                }
                sourceBalanceSompi = read.utxos.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            }
            // a speed is applied by `feeTierBinding`, never an onChange: picking the lit one drops a custom fee too
            // (audit 2026-12-10-4 M11)
            .onChange(of: customExtraFeeSompi) { _ in
                if usedMax { setMaxAmount() }
            }
            .sheet(isPresented: $showQRScanner) {
                QRScannerView { code in
                    handleScannedQRCode(code)
                }
            }
            .sheet(isPresented: $showCoinControl) {
                CoinControlView(fromAddress: isCompoundMode ? fromAddress : (source.address ?? fromAddress), initialSelection: manualUtxos) { selection in
                    manualUtxos = selection
                    if usedMax { setMaxAmount() }
                }
            }
            // The confirmation is the swipe-up's own full screen (SwipeUpToSendScrollView).
            .task(id: feeEstimationKey) {
                guard hasValidRecipient, let amountSompi, !isMulti || !picks.isEmpty else {
                    normalFeeSompi = nil
                    builtFeeSompi = nil
                    multiPlan = nil
                    feeError = nil
                    isEstimatingFee = false
                    return
                }
                isEstimatingFee = true
                // a new estimate clears an old error, so a failed one shows its Try Again; never the note that a send
                // may have gone out (audit 2026-12-10-4 L5)
                if let old = errorMessage, !old.hasPrefix(SendOutcomeUnknownError.message) { errorMessage = nil }
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled else { return }
                if let rule {
                    do {
                        let quote = try await WaitingPeriodManager.shared.quote(rule, amount: amountSompi, to: effectiveAddress)
                        guard !Task.isCancelled else { return }
                        ruleRate = quote.feeRate
                        normalFeeSompi = quote.fee
                        builtFeeSompi = quote.fee
                        feeError = nil
                    } catch {
                        guard !Task.isCancelled else { return }
                        normalFeeSompi = nil
                        builtFeeSompi = nil
                        feeError = UserFacingError.message(for: error)
                    }
                    isEstimatingFee = false
                    return
                }
                let index = source.spendingIndex
                let recipient = effectiveAddress
                let coins = manualUtxos
                let request = activeRequest
                let picked = picks
                let several = isMulti
                var plan: MultiSendPlan?
                func estimate(extra: UInt64) async throws -> SendFeeEstimate {
                    if several {
                        let made = try await chatService.planMultiSend(from: picked, to: recipient, amountSompi: amountSompi, extraFeeSompi: extra)
                        plan = made
                        return made.estimate
                    }
                    // A request to a chatting address goes out as a chat payment (see `send`),
                    // its memo encrypted inside: priced as that, not as a plain transfer.
                    // (a wallet-only account has no chats: a plain send, audit 2026-12-16 WO-2)
                    if let request, request.toChattingAddress, !WalletOnly.isOn, request.address.lowercased() == recipient.lowercased() {
                        let contact = await contactsManager.getContact(byAddress: recipient) ?? Contact(address: recipient)
                        return try await chatService.estimatePaymentFee(to: contact, amountSompi: amountSompi, note: request.memo, sourceSpendingIndex: index, manualUtxos: coins, extraFeeSompi: extra)
                    }
                    if let index {
                        return try await chatService.estimateSpendingAddressWithdrawalFee(index: index, toAddress: recipient, amountSompi: amountSompi, manualUtxos: coins, extraFeeSompi: extra)
                    }
                    return try await chatService.estimateWithdrawalFee(toAddress: recipient, amountSompi: amountSompi, manualUtxos: coins, extraFeeSompi: extra)
                }
                do {
                    // The Normal fee is the base the speeds multiply (and the editor's minimum).
                    let base = try await estimate(extra: 0)
                    guard !Task.isCancelled else { return }
                    let extra = customExtraFeeSompi ?? base.networkFee * (feeTier.multiplier - 1)
                    // With the extra in, the estimate builds the same shape the send will: its
                    // network fee already holds the extra, and change too small to keep goes on top.
                    var paid = base
                    if extra > 0 { paid = try await estimate(extra: extra) }
                    guard !Task.isCancelled else { return }
                    normalFeeSompi = base.networkFee
                    builtFeeSompi = paid.networkFee + paid.foldedChange
                    coinsLeftBehind = paid.coinsLeftBehind
                    multiPlan = plan
                    feeError = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    normalFeeSompi = nil
                    builtFeeSompi = nil
                    coinsLeftBehind = 0
                    multiPlan = nil
                    feeError = UserFacingError.message(for: error)
                }
                isEstimatingFee = false
            }
            .task {
                if let lockedSource, source != lockedSource {
                    source = lockedSource
                }
                if isGift, gift == nil { makeGift() }
                if isCompoundMode {
                    addressInput = fromAddress
                    isValidAddress = true
                    setMaxAmount()
                } else if let paymentRequest, activeRequest == nil {
                    apply(paymentRequest)
                } else if let prefillAddress, addressInput.isEmpty {
                    addressInput = prefillAddress
                }
            }
    }

    // MARK: Step 1 - To

    /// A vault's address this can't go to (owner, 2026-12-16): a Timed Vault's Kaspa to the vault itself or to an Inheritance
    /// Vault, and anyone's to an Inheritance Vault's address whose date has passed.
    private var vaultProblem: String? {
        guard !isGift, hasValidRecipient else { return nil }
        if let rule {
            if WaitingPeriodManager.shared.isOwn(effectiveAddress, of: rule) { return WaitingPeriodManager.Failure.ownAddress.errorDescription }
            return InheritanceManager.shared.isVaultAddress(effectiveAddress) ? WaitingPeriodManager.Failure.inheritance.errorDescription
                : InheritanceManager.shared.refusal(effectiveAddress)?.localizedDescription
        }
        return InheritanceManager.shared.refusal(effectiveAddress)?.localizedDescription
    }

    /// A fixed quantum-protected source sent to itself: refused here, since the From step that refuses it is skipped
    /// (audit 2026-12-21 L-Sends).
    private var lockedQuantumPaysItself: Bool {
        guard hasValidRecipient, let lockedSource, let index = lockedSource.spendingIndex, WalletManager.isQuantumIndex(index),
              let from = lockedSource.address?.lowercased() else { return false }
        return from == recipientTrimmed.lowercased()
    }

    private var recipientStep: some View {
        let vaultProblem = vaultProblem
            ?? (lockedQuantumPaysItself ? AppLocalization.string("A quantum-protected address can't be used here.") : nil)
        return SendStepScreen(title: Text(LocalizedStringKey(screenTitle)), onCancel: { close() },
                       canContinue: hasValidRecipient && vaultProblem == nil, compact: inlineChat) {
            go(to: afterRecipient)
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SendStepQuestion(text: "Who are you sending to?")
                    SendRecipientCard(
                        input: $addressInput,
                        isResolving: isResolvingKNS,
                        resolvedAddress: resolvedAddress,
                        resolvedName: resolvedDomain,
                        lookupError: vaultProblem ?? knsError,
                        isValidAddress: isValidAddress,
                        onScan: { showQRScanner = true },
                        nameResolutions: nameResolutions,
                        selectedTLD: selectedTLD,
                        onSelectResolution: selectResolution,
                        focusOnAppear: true,
                        ownMenu: ChatOnly.isOn ? nil : ownMenu,
                        ownChoices: { ownChoices },
                        isFindingOwn: isFindingOwn
                    )
                    if let ownProblem {
                        Text(verbatim: ownProblem)
                            .font(.footnote)
                            .foregroundColor(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .overlay { PanelMenuOverlay(menu: ownMenu) }
        // the saved balances at once, then the node's
        .task {
            guard !ChatOnly.isOn else { return }
            if ownEntries.isEmpty { ownEntries = WalletManager.shared.cachedSpendingAddressList() }
            let live = await WalletManager.shared.recentSpendingAddressList()
            guard !Task.isCancelled else { return }
            ownEntries = live
            ownMenu.refresh(ownChoices)
        }
    }

    /// Your Other Addresses: the ones holding Kaspa, the most first, then a fresh one. Never the address it's sent from when
    /// that's fixed; the Chatting Address only then, being what a send leaves from otherwise.
    private var ownChoices: [FloatingActionMenu.Item] {
        func held(_ sompi: UInt64) -> String { "\(KaspaUnit.plain(sompi)) \(KaspaUnit.symbol)" }
        let fixedFrom = lockedSource?.address?.lowercased()
        var items: [FloatingActionMenu.Item] = []
        if let fixedFrom, let wallet = WalletManager.shared.currentWallet, wallet.publicAddress.lowercased() != fixedFrom,
           let balance = wallet.balanceSompi, balance > 0 {
            let name = AppLocalization.string("Chatting Address")
            items.append(.init(title: name, hint: held(balance), icon: "bubble.left.and.bubble.right", showsHint: true, key: wallet.publicAddress) {
                pickOwn(wallet.publicAddress, name: name)
            })
        }
        for entry in ownEntries.filter({ $0.balanceSompi > 0 && $0.address.lowercased() != fixedFrom }).sorted(by: { $0.balanceSompi > $1.balanceSompi }) {
            // a quantum one that has sent has its key on chain: said here, as every address list does
            let isExposed = entry.isQuantum && WalletManager.shared.isQuantumAddressSpentLocally(entry.address)
            // its own line: the two never fit on one, and the dot hung at its end
            let tag = !entry.isQuantum ? "" : "\n" + AppLocalization.string(isExposed ? "Not Quantum Protected" : "Quantum Protected")
            items.append(.init(title: entry.displayLabel, hint: held(entry.balanceSompi) + tag,
                               icon: !entry.isQuantum ? "wallet.pass" : isExposed ? "shield.slash" : "shield.fill",
                               showsHint: true, key: entry.address) { pickOwn(entry.address, name: entry.displayLabel) })
        }
        items.append(.init(title: "Fresh Address", hint: "Quantum Protected", icon: "plus", startsGroup: !items.isEmpty, showsHint: true, key: "fresh") { pickFresh() })
        return items
    }

    private func pickOwn(_ address: String, name: String) {
        ownProblem = nil
        ownPick = (address, name)
        addressInput = address
    }

    private func pickFresh() {
        guard !isFindingOwn else { return }
        isFindingOwn = true
        ownProblem = nil
        let typed = addressInput
        Task {
            let fresh = await WalletManager.shared.freshSelfSendAddress()
            isFindingOwn = false
            // something else typed, or the step left, meanwhile
            guard currentStep == .recipient, addressInput == typed else { return }
            guard let fresh else {
                ownProblem = AppLocalization.string("Couldn't reach the network. Try again in a moment.")
                return
            }
            pickOwn(fresh, name: AppLocalization.string("Fresh Address"))
        }
    }

    // MARK: Step 3 - Amount

    private var amountStep: some View {
        SendStepScreen(title: Text(LocalizedStringKey(screenTitle)),
                       onBack: backStep(from: .amount).map { back in { go(to: back) } },
                       onCancel: { close() }, continueTitle: "Review",
                       canContinue: canContinueFromAmount, compact: inlineChat) {
            // its time counts from now, not from when this opened
            if isGift, !makeGift() { return }
            go(to: .review)
        } content: {
            VStack(spacing: 0) {
                if isGift {
                    if inlineChat { giftSetupSlim } else { giftSetup }
                } else {
                    VStack(spacing: 8) {
                        recipientChip
                        fromChip
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
                }

                if let activeRequest, !activeRequest.isAnyAmount {
                    // A request's amount is fixed: no keypad, the request itself instead (Any Amount has the keypad).
                    ScrollView {
                        VStack(spacing: 18) {
                            reviewAmount
                            requestSummary(activeRequest)
                            if exceedsBalance {
                                Text("This is more than the address you're sending from holds.")
                                    .font(.footnote)
                                    .foregroundColor(.red)
                                    .multilineTextAlignment(.center)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 24)
                    }
                } else {
                    KaspaKeypadAmountEntry(
                        fiatAmountState: fiatAmountState,
                        onAmountChange: { amountInput = $0 },
                        isEstimatingMax: isEstimatingMax,
                        maxEnabled: hasValidRecipient,
                        footnote: amountFootnote,
                        footnoteIsError: exceedsBalance || errorMessage != nil || giftProblem != nil || (rule != nil && feeError != nil),
                        onMax: setMaxAmount,
                        onKeyTyped: {
                            usedMax = false
                            maxCapped = false
                            errorMessage = nil
                            // a Max still being worked out must not replace what was just typed
                            maxRequest = UUID()
                            isEstimatingMax = false
                        },
                        compact: inlineChat
                    )
                }
            }
        }
    }

    /// Under the typed amount: what's wrong with it, else what's available.
    private var amountFootnote: String? {
        if let errorMessage { return errorMessage }
        if exceedsBalance {
            return isMulti ? AppLocalization.string("This is more than the addresses you picked hold.")
                : AppLocalization.string("This is more than the address you're sending from holds.")
        }
        if let giftProblem { return giftProblem }
        if rule != nil, amountSompi != nil, let feeError { return feeError }
        if usedMax && maxCapped { return maxCappedNote }
        guard let sourceBalanceSompi else { return nil }
        return KaspaUnit.label(String(format: AppLocalization.string("Available: %@ KAS"), locale: AppLocalization.locale, formatKasTrimmed(sourceBalanceSompi)))
    }

    /// Why Max isn't the whole balance: one transaction spends at most
    /// `maxInputsPerTransaction` coins, and this address holds more.
    private var maxCappedNote: String {
        let limit = KasiaTransactionBuilder.maxInputsPerTransaction
        if isMulti {
            return String(format: AppLocalization.string("Max is what one transaction can carry: %d coins. Send again for the rest."),
                          locale: AppLocalization.locale, limit)
        }
        if isCompoundMode {
            return String(format: AppLocalization.string("One transaction can combine %d coins, so this combines the largest %d. Compound again for the rest."),
                          locale: AppLocalization.locale, limit, limit)
        }
        return String(format: AppLocalization.string("Max is what one transaction can carry: its largest %d coins. Compound UTXOs combines the rest."),
                      locale: AppLocalization.locale, limit)
    }

    // MARK: A gift's setup, its calendar and its QR code

    /// Over the keypad: where the Kaspa leaves from and when the gift expires, a pill each; a tap on either goes to its own
    /// step and back (owner, 2026-12-08: time frames are never a row of pills).
    private var giftSetupSlim: some View {
        giftPills(compact: true)
            .padding(.top, 4)
    }

    private var giftSetup: some View {
        giftPills(compact: false)
            .padding(.top, 4)
    }

    private func giftPills(compact: Bool) -> some View {
        HStack(spacing: 8) {
            if onlySource == nil { giftSetupPill(label: "From", value: sourceTitle, compact: compact) { go(to: .from) } }
            giftSetupPill(label: "Expires", value: giftExpiryTitle, compact: compact) {
                // the calendar open when a date is what's picked
                choosingGiftDate = giftLifetime == nil
                go(to: .expiry)
            }
        }
        .padding(.horizontal, 16)
    }

    /// What the Expires pill says: the length picked, or the date.
    private var giftExpiryTitle: String {
        if let giftLifetime { return KaspaGiftText.length(giftLifetime) }
        return KaspaGiftText.shortDay(gift?.link.expiresAt ?? UInt64(giftExpiry.timeIntervalSince1970) * 1000)
    }

    private func giftSetupPill(label: LocalizedStringKey, value: String, compact: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            HStack(spacing: 6) {
                Text(label).foregroundColor(.secondary)
                Text(verbatim: value).fontWeight(.semibold).foregroundColor(.primary).lineLimit(1).minimumScaleFactor(0.8)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundColor(.accentColor)
            }
            .font(compact ? .caption : .subheadline)
            .padding(.horizontal, compact ? 12 : 14)
            .padding(.vertical, compact ? 8 : 9)
            .background(sendKaspaGlass(cornerRadius: compact ? 16 : 18))
        }
        .buttonStyle(.plain)
    }

    /// One of Expires' choices, a row with a check on the one picked.
    private func expiryRow(_ title: String, isPicked: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            HStack(spacing: 12) {
                Text(verbatim: title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                Spacer(minLength: 8)
                if isPicked {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(.accentColor)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: inlineChat ? 42 : 48)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.regularMaterial)
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(isPicked ? Color.accentColor : KPalette.hairline, lineWidth: isPicked ? 1.5 : 0.8))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }

    /// Expires: each length a row, picked and back to the amount; Choose a Date opens the calendar here, Done takes it.
    private var expiryStep: some View {
        SendStepScreen(title: Text("Expires"),
                       onBack: {
                           // Back keeps what was set: a date moved on the calendar isn't taken (audit 2026-12-08-4 L11)
                           if giftLifetime == nil, let gift {
                               giftDay = Date(timeIntervalSince1970: Double(gift.link.expiresAt) / 1000)
                           }
                           go(to: .amount)
                       }, onCancel: { close() }, continueTitle: "Done", canContinue: true,
                       compact: inlineChat) {
            if choosingGiftDate {
                giftLifetime = nil
                makeGift()
            }
            go(to: .amount)
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !inlineChat { SendStepQuestion(text: "How long do they have to open it?") }
                    ForEach(KaspaGift.lifetimes, id: \.self) { lifetime in
                        expiryRow(KaspaGiftText.length(lifetime), isPicked: !choosingGiftDate && giftLifetime == lifetime) {
                            choosingGiftDate = false
                            giftLifetime = lifetime
                            makeGift()
                            go(to: .amount)
                        }
                    }
                    expiryRow(AppLocalization.string("Choose a Date"), isPicked: choosingGiftDate) {
                        guard !choosingGiftDate else { return }
                        // no date picked yet: the calendar opens on today (owner, 2026-12-04)
                        if giftLifetime != nil { giftDay = Self.earliestGiftDay }
                        withAnimation(.easeInOut(duration: 0.2)) { choosingGiftDate = true }
                    }
                    if choosingGiftDate {
                        QuarterHourCalendar(date: $giftDay, range: Self.earliestGiftDay...Date().addingTimeInterval(KaspaGift.longest))
                            .padding(10)
                            .background(sendKaspaGlass(cornerRadius: 16))
                        // the calendar is when it ends, not now
                        if let ends = KaspaGiftManager.shared.freeExpiry(from: pickedGiftDay) {
                            Text(verbatim: String(format: AppLocalization.string("Not opened by %@, it's yours again."), KaspaGiftText.day(Self.yoursAgain(ends))))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, inlineChat ? 6 : 12)
                .padding(.bottom, 24)
            }
        }
    }

    private var giftExpiry: Date {
        giftLifetime.map { Date().addingTimeInterval($0) } ?? pickedGiftDay
    }

    /// The day and time picked, unless it's all but here by now.
    private var pickedGiftDay: Date {
        giftDay > Date().addingTimeInterval(KaspaGift.shortest / 2) ? giftDay : Self.earliestGiftDay
    }

    /// When an unopened gift is yours again: its end plus the network clock's lag, as Kaspa Gifts
    /// says it (`KaspaGiftManager.isExpired`; audit 2026-12-06 L4).
    private static func yoursAgain(_ expiresAt: UInt64) -> UInt64 { expiresAt + 180_000 }

    /// The first quarter of an hour at least five minutes away.
    private static var earliestGiftDay: Date {
        Date(timeIntervalSince1970: Double(KaspaGiftSlots.quarter(from: Date().addingTimeInterval(KaspaGift.shortest))) / 1000)
    }

    /// What it all was for: the code to scan beside you, and the link for anyone else.
    private var giftLinkStep: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Your Gift Is Ready"))
            ScrollView {
                VStack(spacing: 18) {
                    if let gift {
                        VStack(spacing: 4) {
                            if let amountSompi {
                                Text(verbatim: "\(formatKasTrimmed(amountSompi)) \(KaspaUnit.symbol)")
                                    .font(.system(size: 36, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.5)
                            }
                            Text(verbatim: String(format: AppLocalization.string("Not opened by %@, it's yours again."), KaspaGiftText.day(Self.yoursAgain(gift.link.expiresAt))))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        KaspaGiftQR(link: gift.link)
                        Text(accountWord("You'll find it again in Wallet > Covenants > Kaspa Gifts."))
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
            }
        }
        .qrScreenBackground()
        .safeAreaInset(edge: .bottom) {
            SendContinueButton(title: "Done", isEnabled: true) {
                close()
                onComplete?()
            }
        }
    }

    // MARK: Step 2 - From

    /// "Where are you sending from?": one list of the addresses holding Kaspa, no pills (owner, 2026-12-17). Tick one, or
    /// several to spend from them all in one transaction (`isMulti`); a gift, a request and a fixed recipient take one.
    private var fromStep: some View {
        SendStepScreen(title: Text(LocalizedStringKey(screenTitle)),
                       onBack: backStep(from: .from).map { back in { go(to: back) } },
                       onCancel: { close() },
                       canContinue: (allowsSeveral ? !picks.isEmpty && !(excludesChatting && picks.contains(.chatting)) : !(excludesChatting && source == .chatting)) && !quantumPaysItself,
                       compact: inlineChat) {
            go(to: .amount)
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SendStepQuestion(text: "Where are you sending from?")
                    Text(allowsSeveral ? "Pick every address the Kaspa may leave from. Sending from several at once shows on chain that they belong to the same person."
                         : "Pick which of your addresses the Kaspa leaves from.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    // a failed read says so, with a retry (audit 2026-12-10-4 L5)
                    if sourceBalanceFailed, !allowsSeveral || !picks.isEmpty {
                        HStack(spacing: 10) {
                            Text("No Kaspa node answered. Try again in a moment.")
                                .font(.footnote)
                                .foregroundColor(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Button("Retry") { sourceBalanceRetry += 1 }
                                .font(.footnote.weight(.semibold))
                        }
                    }
                    if allowsSeveral {
                        OwnAddressList(selected: nil, onlyFunded: true, excludeChatting: excludesChatting, isOneList: true,
                                       recipient: recipientTrimmed, picks: Binding(get: { picks }, set: {
                                           wasTicked = true
                                           setPicks($0)
                                       }), onLoaded: { pickable, isSure in
                                           // one that's empty now isn't in the list any more, so it can't stay ticked (audit 2026-12-17 M4)
                                           let kept = isSure ? picks.filter { pick in pickable.contains { $0.address == pick.address } } : picks
                                           if kept != picks { setPicks(kept) }
                                           // nothing ticked to start with: a second tap would spend from both. Only one holds any: it is. By what the nodes
                                           // say now, never the list kept from before (audit 2026-12-17 M1)
                                           if picks.isEmpty, !wasTicked, isSure, pickable.count == 1 { setPicks(pickable) }
                                       })
                    } else {
                        OwnAddressList(selected: excludesChatting && source == .chatting ? nil : source.address, onlyFunded: true,
                                       excludeChatting: excludesChatting, isOneList: true, recipient: recipientTrimmed) { picked in
                            picks = []
                            source = picked
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
        }
        .onAppear {
            // picked before the recipient became that same quantum-protected address: it isn't in the list any more
            if quantumPaysItself {
                setPicks(picks.filter { !WalletManager.isQuantumIndex($0.spendingIndex ?? -1) || $0.address?.lowercased() != recipientTrimmed.lowercased() })
            }
            guard allowsSeveral else { return }
            // one of your vaults never takes Kaspa from the Chatting Address, picked before the recipient changed or not
            if excludesChatting, picks.contains(.chatting) { setPicks(picks.filter { $0 != .chatting }) }
        }
    }

    private var recipientTrimmed: String { effectiveAddress.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// From can be several addresses: a plain send, wherever it goes.
    private var allowsSeveral: Bool {
        rule == nil && !isGift && !isCompoundMode && !isSwapDeposit && !isForInvites && !recipientIsFixed && !inlineChat
            && siteHost == nil && onlySource == nil && activeRequest == nil && paymentRequest == nil
    }

    /// Two addresses or more: one transaction spends from them all (Multi Send). One is an ordinary send from it.
    private var isMulti: Bool { allowsSeveral && picks.count > 1 }

    /// One address ticked is the send's `source`; with several, `source` is out of it.
    private func setPicks(_ next: [SendSource]) {
        picks = next
        source = next.count == 1 ? next[0] : .chatting
    }

    /// "From Chatting Address" (or the picked address), on the amount step.
    private var fromChip: some View {
        SendStepChip(label: "From", value: sourceTitle)
    }

    /// "To alice.kachat" (or the address), so the amount step says where it is going.
    private var recipientChip: some View {
        SendStepChip(label: "To", value: recipientName ?? effectiveAddress, isAddress: recipientName == nil)
    }

    /// The recipient's name: the domain it resolved from, else its Address Book name.
    private var recipientName: String? {
        return resolvedDomain ?? AddressBookManager.shared.entry(for: effectiveAddress)?.customName
            ?? (effectiveAddress == prefillAddress || isSwapDeposit ? prefillName : nil)
            ?? (ownPick.flatMap { $0.address == effectiveAddress ? $0.name : nil })
    }

    // MARK: Step 4 - Review

    @ViewBuilder
    private var reviewStep: some View {
        if inlineChat { inlineReviewStep } else { swipeReviewStep }
    }

    /// A chat's panel: what the gift is and costs, and Send, a tap, as a staged payment's (owner, 2026-12-08).
    private var inlineReviewStep: some View {
        SendStepScreen(title: Text("Review"),
                       // while it sends, nothing that would make another gift or leave it (audit 2026-12-08-4 H1)
                       onBack: isSending || giftOutcomeUnknown ? nil : backStep(from: .review).map { back in { go(to: back) } },
                       onCancel: { close() }, continueTitle: giftOutcomeUnknown ? "Done" : "Send",
                       canContinue: giftOutcomeUnknown || (canSend && !isSending), compact: true, isBusy: isSending) {
            // an answer lost: final, never sent again here (M1)
            if giftOutcomeUnknown { close() } else { send() }
        } content: {
            ScrollView {
                VStack(spacing: 10) {
                    reviewAmount
                    if let gift {
                        Text(verbatim: String(format: AppLocalization.string("Not opened by %@, it's yours again."),
                                              KaspaGiftText.day(Self.yoursAgain(gift.link.expiresAt))))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Text("Network Fee").foregroundColor(.secondary)
                        Spacer()
                        if isEstimatingFee {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(verbatim: totalFeeSompi.map { KaspaUnit.amount($0) } ?? "--").monospacedDigit()
                        }
                    }
                    .font(.subheadline)
                    // a quantum source's coins left behind the key it reveals, as the full Review says (L12)
                    if coinsLeftBehind > 0 {
                        Text(String(format: AppLocalization.string("This address holds more coins than one transaction can spend: %lld stay behind the key this send puts on chain. Send them on in another transaction right after."),
                                    locale: AppLocalization.locale, Int64(coinsLeftBehind)))
                            .font(.caption)
                            .foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if isSending {
                        ProgressView().controlSize(.small)
                    }
                    if giftOutcomeUnknown {
                        Text(accountWord("You'll find it again in Wallet > Covenants > Kaspa Gifts."))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if let message = errorMessage ?? feeError {
                        Text(verbatim: message)
                            .font(.caption)
                            .foregroundColor(.red)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
        }
    }

    /// Every address a Multi Send spends from, with what leaves it (the fee included: they add up to Total), then what
    /// happens to the rest.
    @ViewBuilder
    private var multiReviewFrom: some View {
        if let plan = multiPlan {
            let leaving = plan.leaving
            ForEach(leaving, id: \.address) { item in
                // what leaves it on a line of its own: beside the address, a long amount squeezed that into six lines (2026-12-17)
                VStack(alignment: .trailing, spacing: 6) {
                    SendReviewParty(label: "From", address: item.address, fallbackName: pickTitle(item.address))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(verbatim: "\(KaspaUnit.plain(item.sompi)) \(KaspaUnit.symbol)")
                        .fontWeight(.semibold)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
            if plan.changeGoesToFresh, let owner = plan.changeOwner {
                multiNote(String(format: AppLocalization.string("The other %@ on %@ moves to a new quantum-protected address of yours, because this send puts its key on chain."),
                                 "\(KaspaUnit.plain(plan.change)) \(KaspaUnit.symbol)", pickTitle(owner)))
            }
            let idle = picks.count - leaving.count
            if idle > 0 {
                multiNote(String(format: AppLocalization.string("Addresses you picked that this amount doesn't need: %lld. Nothing leaves them."),
                                 locale: AppLocalization.locale, Int64(idle)))
            }
        } else {
            reviewRow("From") {
                if feeError == nil { ProgressView().controlSize(.small) } else { Text(verbatim: sourceTitle).fontWeight(.semibold) }
            }
        }
    }

    private func multiNote(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.footnote)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// What one of the picked addresses is called.
    private func pickTitle(_ address: String) -> String {
        if case .spending(_, _, let label)? = picks.first(where: { $0.address == address }) { return label }
        return AppLocalization.string("Chatting Address")
    }

    private var swipeReviewStep: some View {
        SwipeUpToSendScrollView(
            screenTitle: isCompoundMode ? "Compound UTXOs" : "Review",
            onCancel: { close() },
            onBack: backStep(from: .review).map { back in { go(to: back) } },
            title: isCompoundMode ? "Swipe up to Consolidate" : "Swipe up to Send",
            isBusy: isSending,
            isEnabled: canSend,
            amountSompi: amountSompi,
            recipient: isCompoundMode || isGift ? nil : (resolvedDomain ?? effectiveAddress),
            sent: sentTransaction,
            failureMessage: errorMessage,
            labels: rule == nil ? .send : .hold,
            outcome: ruleHold.map { AnyView(WaitingPeriodOutcome(hold: $0)) },
            waiting: stillWaiting,
            onDone: {
                sentTransaction = nil
                close()
                onComplete?()
            },
            action: send
        ) {
            VStack(spacing: 18) {
                reviewAmount
                    .padding(.top, 8)

                VStack(alignment: .leading, spacing: 14) {
                    // both sides with their picture, name and full address (owner, 2026-12-01)
                    if isCompoundMode {
                        reviewRow("To") {
                            Text("This address (consolidating)")
                        }
                    } else if isGift {
                        reviewRow("To") {
                            Text("Whoever Opens It First").fontWeight(.semibold)
                        }
                    } else {
                        SendReviewParty(label: "To", address: effectiveAddress, name: recipientName, isRecipient: true)
                    }
                    Divider()
                    if isMulti {
                        multiReviewFrom
                    } else if let rule {
                        reviewRow("From") { Text(verbatim: WaitingPeriodText.title(rule.wait)).fontWeight(.semibold) }
                    } else if let address = isCompoundMode ? fromAddress : source.address {
                        SendReviewParty(label: "From", address: address, fallbackName: sourceTitle)
                    } else {
                        reviewRow("From") {
                            Text(verbatim: sourceTitle).fontWeight(.semibold)
                        }
                    }
                    Divider()
                    reviewRow("Total") {
                        if let amountSompi, let totalFeeSompi {
                            Text(verbatim: "\(formatKasTrimmed(amountSompi + totalFeeSompi)) \(KaspaUnit.symbol)")
                                .fontWeight(.semibold)
                                .monospacedDigit()
                        } else if isEstimatingFee || isEstimatingMax {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(verbatim: "—").foregroundColor(.secondary)
                        }
                    }
                }
                .font(.subheadline)
                .padding(14)
                .background(sendKaspaGlass(cornerRadius: 20))

                if let activeRequest, !isSwapDeposit {
                    requestSummary(activeRequest)
                }

                if let gift {
                    Label {
                        Text(verbatim: String(format: AppLocalization.string("Not opened by %@, it's yours again."), KaspaGiftText.day(Self.yoursAgain(gift.link.expiresAt))))
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "gift.fill").foregroundColor(.accentColor)
                    }
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let rule {
                    ruleNote(String(format: AppLocalization.string("It waits for %@ first. Until it leaves you can cancel it in Wallet > Covenants."), WaitingPeriodText.length(rule.wait)))
                } else if isForInvites {
                    ruleNote(AppLocalization.string("It becomes invites for new people. Nobody can take it out again, and that goes for you too."))
                } else if let note = isGift ? nil : InheritanceManager.shared.depositNote(effectiveAddress) {
                    ruleNote(note)
                } else if paysOwnVault {
                    ruleNote(AppLocalization.string("From then on it can only be sent from Covenants, and always waits first. That goes for you too."))
                }

                // The only things that can still change: the fee and the coins it spends.
                if rule == nil { SendFeeControls(
                    feeTier: feeTierBinding,
                    isEditingFee: $isEditingFee,
                    customFeeText: $customFeeText,
                    isEstimatingFee: isEstimatingFee,
                    feeText: totalFeeSompi.map { "\(formatKasTrimmed($0)) \(KaspaUnit.symbol)" },
                    onStartEditing: startEditingFee,
                    onCommit: commitCustomFee,
                    // A quantum source spends every coin it has (M2), so there's nothing to pick.
                    showsCoinControl: !sourceIsQuantum && !isMulti,
                    coinControlSummary: coinControlSummary(manualUtxos),
                    onCoinControl: { showCoinControl = true },
                    onEditFee: openFeeEditor,
                    // a custom fee lights no speed (audit 2026-12-10-4 M11)
                    isCustomFee: customExtraFeeSompi != nil
                ) }

                if coinsLeftBehind > 0 {
                    Text(String(format: AppLocalization.string("This address holds more coins than one transaction can spend: %lld stay behind the key this send puts on chain. Send them on in another transaction right after."),
                                locale: AppLocalization.locale, Int64(coinsLeftBehind)))
                        .font(.footnote)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let message = errorMessage ?? feeError {
                    Text(message)
                        .font(.footnote)
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                    // A failed estimate holds the swipe: never for good, whatever other error shows (audit 2026-12-10-4 L5).
                    if let feeError {
                        if errorMessage != nil, feeError != errorMessage {
                            Text(feeError)
                                .font(.footnote)
                                .foregroundColor(.red)
                                .multilineTextAlignment(.center)
                        }
                        Button("Try Again") { feeRefresh += 1 }
                            .font(.footnote.weight(.semibold))
                    }
                } else if usedMax && maxCapped {
                    Text(maxCappedNote)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: Network fee (from the review)

    /// The fee editor: the whole fee typed on the keypad, Confirm back to the review.
    private var feeStep: some View {
        SendFeeEditorScreen(draft: $feeDraft, minimumSompi: normalFeeSompi,
                            onCancel: { go(to: .review) }) { typed in
            // never under the network's minimum
            guard normalFeeSompi != nil else { return }
            // past 1 KAS it asks first; Cancel keeps the fee it had (audit 2026-12-10-6 MO4)
            if typed > MessageFeeLimit.maxSompi {
                pendingHighFee = typed
                return
            }
            applyTypedFee(typed)
        }
        .highFeeQuestion(isPresented: pendingHighFee != nil,
                         note: AppLocalization.string("This is much more than the network needs."),
                         onUse: {
                             if let typed = pendingHighFee { applyTypedFee(typed) }
                             pendingHighFee = nil
                         },
                         onCancel: { pendingHighFee = nil })
    }

    /// A typed fee past 1 KAS, waiting for "Use a High Fee?" (audit 2026-12-10-6 MO4).
    @State private var pendingHighFee: UInt64?

    private func applyTypedFee(_ typed: UInt64) {
        guard let normalFeeSompi else { return }
        customExtraFeeSompi = typed > normalFeeSompi ? typed - normalFeeSompi : 0
        go(to: .review)
    }

    private func ruleNote(_ text: String) -> some View {
        Label {
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "hourglass").foregroundColor(.accentColor)
        }
        .font(.footnote)
        .foregroundColor(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func openFeeEditor() {
        guard let totalFeeSompi else { return }
        feeDraft = formatKasTrimmed(totalFeeSompi)
        go(to: .fee)
    }

    /// The amount being sent, big, with its value in your currency under it.
    private var reviewAmount: some View {
        VStack(spacing: 6) {
            Text(isCompoundMode ? "Consolidating" : gift != nil ? "You're giving" : "You're sending")
                .font(.subheadline)
                .foregroundColor(.secondary)
            if let amountSompi {
                Text(verbatim: "\(formatKasTrimmed(amountSompi)) \(KaspaUnit.symbol)")
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                if let price = priceModel.currentPriceUsd, price > 0 {
                    Text(verbatim: formatFiatAmount(Double(amountSompi) / 100_000_000.0 * price,
                                                    currency: priceModel.currentCurrency))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            } else {
                ProgressView()
                    .frame(height: 48)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func reviewRow<Value: View>(_ label: LocalizedStringKey, @ViewBuilder value: () -> Value) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .foregroundColor(.secondary)
            Spacer(minLength: 12)
            value()
                .multilineTextAlignment(.trailing)
        }
    }

    private var sourceTitle: String {
        if isCompoundMode { return AppLocalization.string("This address") }
        if let rule { return WaitingPeriodText.title(rule.wait) }
        if isMulti {
            return String(format: AppLocalization.string("%lld addresses"), locale: AppLocalization.locale, Int64(picks.count))
        }
        switch source {
        case .chatting: return AppLocalization.string("Chatting Address")
        case .spending(_, _, let label): return label
        }
    }

    private func handleInputChange(_ input: String) {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // An all-uppercase address (a compact QR code's "KASPA:QR...") is the same address in
        // lowercase: shown and used that way. The field's change runs this again, as a no-op.
        let trimmed = KaspaAddress.hasAddressPrefix(raw) ? KaspaAddress.normalizedCase(raw) : raw
        if trimmed != raw { addressInput = trimmed }

        resolvedAddress = nil
        resolvedDomain = nil
        knsError = nil
        isResolvingKNS = false
        nameResolutions = []
        selectedTLD = nil

        guard !trimmed.isEmpty else {
            isValidAddress = false
            return
        }

        // A payment request pasted in fills in everything it carries: only when the paste is the
        // link and nothing else, never one found inside some longer text.
        if !isCompoundMode, !isGift, let match = KaChatInternalLink.match(in: trimmed), match.coversWholeMessage,
           case .paymentRequest(let request) = match.link {
            // a send on hold only pays an address: nothing of the request goes with it
            if rule != nil {
                addressInput = request.address
                return
            }
            apply(request)
            if currentStep == .recipient { go(to: afterRecipient) }
            return
        }

        if KaspaAddress.hasAddressPrefix(trimmed) {
            // the other network's address is the same key on another chain: refused
            isValidAddress = KaspaAddress.isValidOnActiveNetwork(trimmed)
            return
        }

        if NameServicesClient.looksLikeName(trimmed) {
            isValidAddress = false
            resolveKNSDomain(trimmed)
        } else {
            isValidAddress = false
        }
    }

    /// The request's card: a payment request's, or the website that asked for this send.
    @ViewBuilder
    private func requestSummary(_ request: PaymentRequest) -> some View {
        if let siteHost {
            SiteRequestNote(host: siteHost)
        } else {
            PaymentRequestSummary(request: request)
        }
    }

    /// Fills in a payment request: the address (locked), the exact amount and the memo.
    private func apply(_ request: PaymentRequest) {
        activeRequest = request
        // The request's amount is the amount: a Max from before it, or one still being worked
        // out, must not replace it when the speed, From or coins change.
        usedMax = false
        maxCapped = false
        maxRequest = UUID()
        isEstimatingMax = false
        addressInput = request.address
        isValidAddress = KaspaAddress.isValidOnActiveNetwork(request.address)
        // Any Amount: the payer types it on the keypad (owner, 2026-12-14)
        guard !request.isAnyAmount else { return }
        // the exact amount is what's sent; the field shows it in whichever unit it is in
        amountInput = request.amountText
        _ = fiatAmountState.setMaxSompi(request.amountSompi, priceInCurrency: priceModel.currentPriceUsd)
    }

    /// Sending to yourself is allowed (owner, 2026-12-09; the sixth 12-08 audit's L7 had refused it as a fee for
    /// nothing), except a quantum-protected address paying itself: the send puts its key on chain, so what came back
    /// would sit on an exposed key.
    /// Kaspa for a Timed Vault never leaves the Chatting Address (owner, 2026-12-15): nothing on chain ties it to a vault.
    private var excludesChatting: Bool { paysOwnVault }

    /// Going to one of this account's own Timed Vaults: its Receive address, pasted or scanned.
    private var paysOwnVault: Bool {
        guard rule == nil, !isGift else { return false }
        // a fixed one from the first frame, before it's in the field: the Chatting Address is never offered, not for a moment
        let address = recipientIsFixed ? prefillAddress ?? effectiveAddress : effectiveAddress
        return WaitingPeriodManager.shared.isVaultAddress(address) || InheritanceManager.shared.isVaultAddress(address)
    }

    private var quantumPaysItself: Bool {
        if isMulti {
            let to = effectiveAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return picks.contains { WalletManager.isQuantumIndex($0.spendingIndex ?? -1) && $0.address?.lowercased() == to }
        }
        guard let index = source.spendingIndex, WalletManager.isQuantumIndex(index),
              let from = source.address?.lowercased() else { return false }
        return from == effectiveAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Use one service's answer (the priority one, or a pick from "Other domains").
    private func selectResolution(_ resolution: NameResolution) {
        // A name service's answer must be a valid address on this network (NameResolution drops
        // others too; checked again here, where it becomes the address used).
        guard let address = resolution.address, KaspaAddress.isValidOnActiveNetwork(address) else { return }
        resolvedAddress = address
        resolvedDomain = resolution.display
        selectedTLD = resolution.tld
        knsError = nil
    }

    private func resolveKNSDomain(_ domain: String) {
        isResolvingKNS = true

        // On the main actor: the check below must read the field as it is now. Read from a
        // background task while typing fast, it could see an older value, take this lookup for a
        // stale one and stop - leaving "Looking up domain..." up for good.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)

            guard addressInput.trimmingCharacters(in: .whitespacesAndNewlines) == domain else {
                return
            }

            // Every name service, in priority: the ending typed, else .kachat only (the others wait under Other domains)
            // (see NameServicesClient). The resolved line names which one answered; the others
            // are offered under "Other domains".
            let results = await NameServicesClient.shared.resolveEverywhere(domain)
            await MainActor.run {
                guard addressInput.trimmingCharacters(in: .whitespacesAndNewlines) == domain else { return }
                nameResolutions = results
                isResolvingKNS = false
                if let resolution = NameServicesClient.primary(of: results, typed: domain), resolution.address != nil {
                    selectResolution(resolution)
                } else {
                    resolvedAddress = nil
                    resolvedDomain = nil
                    selectedTLD = nil
                    knsError = NameServicesClient.notFoundMessage(typed: domain, results: results)
                }
            }
        }
    }

    private func handleScannedQRCode(_ code: String) {
        var address = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if KaspaAddress.hasAddressPrefix(address) {
            if let queryIndex = address.firstIndex(of: "?") {
                address = String(address[..<queryIndex])
            }
            // After the query is gone: an all-uppercase QR address becomes lowercase
            address = KaspaAddress.normalizedCase(address)
        }
        addressInput = address
        handleInputChange(address)
    }

    private func setMaxAmount() {
        guard hasValidRecipient else { return }
        usedMax = true
        isEstimatingMax = true
        errorMessage = nil
        let recipient = effectiveAddress
        let customExtra = customExtraFeeSompi
        let multiplier = feeTier.multiplier
        let spendingIndex = isCompoundMode ? nil : source.spendingIndex
        let coins = manualUtxos
        let picked = picks
        let several = isMulti
        let request = UUID()
        maxRequest = request
        // an Any Amount request to a chatting address goes out as a chat payment, from any address: Max is priced as one (audit
        // 2026-12-16 MON-4; from another address it was priced as a plain send and refused at the swipe, audit 2026-12-28)
        let chatRequest = activeRequest.flatMap { $0.toChattingAddress && !WalletOnly.isOn && $0.address.lowercased() == recipient.lowercased() ? $0 : nil }
        if let rule {
            Task {
                do {
                    let most = try await WaitingPeriodManager.shared.quote(rule, amount: nil, to: recipient)
                    guard maxRequest == request else { return }
                    amountInput = fiatAmountState.setMaxSompi(most.amount, priceInCurrency: priceModel.currentPriceUsd)
                } catch {
                    guard maxRequest == request else { return }
                    errorMessage = UserFacingError.message(for: error)
                }
                isEstimatingMax = false
            }
            return
        }
        Task {
            do {
                func maxSend(extra: UInt64) async throws -> (amountSompi: UInt64, cappedAtInputLimit: Bool) {
                    if several {
                        let plan = try await chatService.planMultiSend(from: picked, to: recipient, amountSompi: nil, extraFeeSompi: extra)
                        return (plan.amount, plan.isCapped)
                    }
                    if let chatRequest {
                        let payee = await contactsManager.getContact(byAddress: recipient) ?? Contact(address: recipient)
                        return try await chatService.estimateMaxPaymentAmount(to: payee, note: chatRequest.memo, sourceSpendingIndex: spendingIndex, manualUtxos: coins, extraFeeSompi: extra)
                    }
                    if let index = spendingIndex {
                        return try await chatService.estimateMaxSpendingAddressAmount(index: index, toAddress: recipient, manualUtxos: coins, extraFeeSompi: extra)
                    }
                    return try await chatService.estimateMaxWithdrawalAmount(toAddress: recipient, manualUtxos: coins, extraFeeSompi: extra)
                }
                // The speed's extra is priced from what Max sends, never from the typed amount's
                // fee: that send's fee is smaller, and the send charges the extra on this one's.
                var tipSompi = customExtra ?? 0
                if customExtra == nil, multiplier > 1 {
                    let provisional = try await maxSend(extra: 0)
                    let base: SendFeeEstimate
                    if several {
                        base = try await chatService.planMultiSend(from: picked, to: recipient, amountSompi: provisional.amountSompi).estimate
                    } else if let chatRequest {
                        let payee = contactsManager.getContact(byAddress: recipient) ?? Contact(address: recipient)
                        base = try await chatService.estimatePaymentFee(to: payee, amountSompi: provisional.amountSompi, note: chatRequest.memo, sourceSpendingIndex: spendingIndex, manualUtxos: coins)
                    } else if let index = spendingIndex {
                        base = try await chatService.estimateSpendingAddressWithdrawalFee(index: index, toAddress: recipient, amountSompi: provisional.amountSompi, manualUtxos: coins)
                    } else {
                        base = try await chatService.estimateWithdrawalFee(toAddress: recipient, amountSompi: provisional.amountSompi, manualUtxos: coins)
                    }
                    tipSompi = base.networkFee * (multiplier - 1)
                }
                let result = try await maxSend(extra: tipSompi)
                await MainActor.run {
                    // a newer Max (another speed tapped meanwhile) decides the amount
                    guard maxRequest == request else { return }
                    // a gift leaves enough behind for the note that brings it back from the words
                    let reserve = KaspaGift.messageReserveSompi.addingSaturated(1_000_000)
                    let kept = isGift && source == .chatting && !result.cappedAtInputLimit
                        && result.amountSompi >= reserve.addingSaturated(KaspaGift.minimumSompi) ? reserve : 0
                    amountInput = fiatAmountState.setMaxSompi(result.amountSompi > kept ? result.amountSompi - kept : 0, priceInCurrency: priceModel.currentPriceUsd)
                    maxCapped = result.cappedAtInputLimit
                    isEstimatingMax = false
                }
            } catch {
                await MainActor.run {
                    guard maxRequest == request else { return }
                    errorMessage = UserFacingError.message(for: error)
                    maxCapped = false
                    isEstimatingMax = false
                }
            }
        }
    }

    private func startEditingFee() {
        guard let totalFeeSompi else { return }
        customFeeText = formatKasTrimmed(totalFeeSompi)
        isEditingFee = true
    }

    /// Commits the manually-typed total fee. Values below the network-computed minimum are
    /// clamped up to that minimum rather than rejected outright — a transaction can't
    /// actually be submitted under the minimum, so silently flooring it is friendlier than
    /// an error for a value the user almost certainly meant as "as low as possible."
    private func commitCustomFee() {
        defer { isEditingFee = false }
        guard let normalFeeSompi, let totalSompi = KaspaUnit.sompi(fromUserText: customFeeText) else { return }
        // past 1 KAS it asks first, on the fee editor, where the question is (audit 2026-12-10-6 MO4)
        if totalSompi > MessageFeeLimit.maxSompi {
            feeDraft = formatKasTrimmed(totalSompi)
            go(to: .fee)
            pendingHighFee = totalSompi
            return
        }
        customExtraFeeSompi = totalSompi > normalFeeSompi ? totalSompi - normalFeeSompi : 0
    }

    /// The link and its address, for the time picked.
    /// The gift's address was looked at once before its send (`send`).
    @State private var giftAddressChecked = false

    /// Kept on Sending until it's in a block, ten seconds at most. Still only waiting by then, the screen says so and this takes over: raised,
    /// left, or through by itself while it's read (owner, 2026-12-17).
    private func showsWaiting(_ txId: String, amountSompi: UInt64, name: String) async -> Bool {
        guard await SlowSends.shared.landing(of: txId) == .waiting, let item = SlowSends.shared.pending(txId) else { return false }
        sendGuard.isSending = false
        let quote = await SlowSends.shared.quote(item)
        stillWaiting = SwipeUpWaiting(text: SlowSends.waitingText(seconds: quote?.seconds), onRaise: quote == nil ? nil : {
            stillWaiting = nil
            raising = item.id
        }, onLeave: {
            stillWaiting = nil
            SlowSends.shared.leave(item.id)
            close()
            onComplete?()
        })
        waitingRound += 1
        let round = waitingRound
        var quickLooks = 4
        while stillWaiting != nil {
            // after its first ten seconds, four looks five seconds apart (a payment just landing turns to Sent soon), then one on
            // the shared beat, only while K is active (audit 2026-12-21 B3)
            if quickLooks > 0 {
                quickLooks -= 1
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            } else {
                await ForegroundBeat.sleepUntilNextBeat(offset: 4)
            }
            await AppActiveGate.untilActive()
            guard stillWaiting != nil, waitingRound == round else { break }
            if case .landed(let landed) = await SlowSends.shared.landing(of: txId, within: 0.5), stillWaiting != nil, waitingRound == round {
                stillWaiting = nil
                sentTransaction = SentTransaction(txId: landed, amountSompi: SlowSends.shared.landedSompi(landed) ?? amountSompi, recipient: name)
                isSending = false
            }
        }
        return true
    }

    @discardableResult
    private func makeGift() -> Bool {
        guard let draft = KaspaGiftDraft(until: giftExpiry) else {
            Haptics.error()
            errorMessage = AppLocalization.string("Sign in again to do this.")
            return false
        }
        errorMessage = nil
        gift = draft
        giftOwner = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        giftAddressChecked = false
        return true
    }

    private func send() {
        // one send at a time: a second swipe or activation must never build a second transaction
        guard let amountSompi, !isSending else { return }
        // its date may have passed while the Review was up
        if let vaultProblem {
            Haptics.error()
            errorMessage = vaultProblem
            return
        }
        // a gift only ever goes to the address made for it, from the account it was made for (audit 2026-12-08-6 M1)
        guard !isGift || gift != nil else { return }
        if isGift, giftOwner != WalletManager.shared.currentWallet?.publicAddress.lowercased() {
            Haptics.error()
            errorMessage = AppLocalization.string("This address isn't part of the account you're signed in to.")
            return
        }
        // left on the Review until a gift for a few minutes was nearly over: its time starts again, before the check
        // below, so the new address is checked too (audit 2026-12-06 L13)
        if !giftAddressChecked, let gift, Double(gift.link.expiresAt) / 1000 < Date().timeIntervalSince1970 + KaspaGift.shortest / 2 {
            // a date picked is picked again (L11)
            if giftLifetime == nil {
                choosingGiftDate = true
                giftDay = Self.earliestGiftDay
                go(to: .expiry)
                return
            }
            if !makeGift() { return }
        }
        // and never to one with a history (audit 2026-12-05 M1, L1): another phone of this account, or a reinstall, may have
        // given one for the same moment. Checked once, then the send goes on with it, or a new one.
        if let draft = gift, !giftAddressChecked {
            guard !isSending else { return }
            isSending = true
            Task {
                var draft = draft
                var skipped: Set<UInt64> = []
                // a read that fails is never "unused", and the last draft made is checked too (audit 2026-12-06 L13)
                var problem: String?
                for attempt in 0..<5 {
                    var used = await ChatService.shared.spendingAddressUsedState(draft.address, skipSessionCache: true)
                    if used == nil {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        used = await ChatService.shared.spendingAddressUsedState(draft.address, skipSessionCache: true)
                    }
                    guard let used else {
                        problem = AppLocalization.string("Couldn't reach the network. Try again in a moment.")
                        break
                    }
                    if !used { break }
                    skipped.insert(draft.link.expiresAt)
                    guard attempt < 4, let next = KaspaGiftDraft(until: giftExpiry, excluding: skipped) else {
                        problem = AppLocalization.string("K couldn't make a new address for this gift, so nothing was sent. Pick another time.")
                        break
                    }
                    draft = next
                }
                // the panel closed by the chat while it checked: nothing goes (audit 2026-12-08-4 H2), and nothing is left
                // spinning (2026-12-08-5 H1); nor from another account than the gift's (2026-12-08-6 M1)
                guard !sendGuard.cancelled, giftOwner == WalletManager.shared.currentWallet?.publicAddress.lowercased() else {
                    isSending = false
                    sendGuard.isSending = false
                    return
                }
                isSending = false
                if let problem {
                    Haptics.error()
                    errorMessage = problem
                    return
                }
                gift = draft
                giftAddressChecked = true
                send()
            }
            return
        }
        // a site's payment that may already have gone out is never sent a second time from here
        guard !siteSendSettled else { return }
        // the source is acted on by index: refuse if that index isn't the address shown (an
        // account switched under a locked source; audit 2026-11-28 L7)
        if case .spending(let index, let address, _) = source,
           WalletManager.shared.spendingAddress(at: index)?.lowercased() != address.lowercased() {
            errorMessage = AppLocalization.string("This address isn't part of the account you're signed in to.")
            return
        }
        isSending = true
        errorMessage = nil
        // left on the Review until a gift for a few minutes was nearly over: its time starts again, and the new
        // address goes through the check above first (audit 2026-12-06 L13)
        if let gift, Double(gift.link.expiresAt) / 1000 < Date().timeIntervalSince1970 + KaspaGift.shortest / 2 {
            isSending = false
            // a date picked: its time is the person's, so it's picked again, never moved and sent unseen (audit
            // 2026-12-08-4 L11); a length counts from now
            if giftLifetime == nil {
                choosingGiftDate = true
                giftDay = Self.earliestGiftDay
                go(to: .expiry)
                return
            }
            if makeGift() { send() }
            return
        }
        let recipient = effectiveAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        WalletManager.shared.usedSelfSendAddress(recipient)
        let tipSompi = extraFeeSompi
        // what the Review showed: a send rebuilt at the swipe that would pay more doesn't go
        let expectedFee = totalFeeSompi
        let request = activeRequest
        let spendingIndex = source.spendingIndex
        if let rule {
            let name = recipientName
            Task {
                do {
                    try await SendFailureSimulation.failIfEnabled()
                    let hold = try await WaitingPeriodManager.shared.start(rule, amount: amountSompi, to: recipient, name: name, expectedFee: expectedFee, feeRate: ruleRate)
                    ruleHold = hold
                    isSending = false
                    sentTransaction = SentTransaction(txId: hold.txId, amountSompi: amountSompi, recipient: name ?? recipient)
                } catch {
                    isSending = false
                    errorMessage = error is SendOutcomeUnknownError ? SendOutcomeUnknownError.message : UserFacingError.message(for: error)
                    if error is SendFeeChangedError { feeRefresh += 1 }
                }
            }
            return
        }
        // the gift this send funds, kept: Back, Review or Expires make a new draft meanwhile, and its link would be handed
        // over in place of this one (audit 2026-12-08-4 H1)
        let sendingGift = gift
        if let sendingGift { KaspaGiftManager.shared.willSend(sendingGift, amountSompi: amountSompi) }
        // what's left on the Chatting Address after it: too little to send a message, the link shows here as a QR code
        // instead of waiting in a composer that can't send it (M9)
        // the Chatting Address's balance now, not when the panel opened (audit 2026-12-08-5 L6)
        let chattingNow = WalletManager.shared.currentWallet?.balanceSompi ?? sourceBalanceSompi ?? 0
        let leavesChatTooLittle = source == .chatting
            && chattingNow < amountSompi.addingSaturated(expectedFee ?? 0).addingSaturated(1_000_000)
        // the From step never offers it; refused here too
        guard !(excludesChatting && (isMulti ? picks.contains(.chatting) : source == .chatting)) else {
            isSending = false
            errorMessage = AppLocalization.string("You need to send this from an address that is not your Chatting Address.")
            return
        }
        let picked = picks
        let reviewedFrom = multiPlan.map { Set($0.leaving.map(\.address)) }
        let guardRef = sendGuard
        guardRef.isSending = true
        onWillSend?()
        Task {
            do {
                try await SendFailureSimulation.failIfEnabled()
                let txId: String
                if isMulti {
                    txId = try await chatService.sendMulti(from: picked, to: recipient, amountSompi: amountSompi, extraFeeSompi: tipSompi, expectedFeeSompi: expectedFee,
                                                              expectedFrom: reviewedFrom)
                } else if let request, request.toChattingAddress, !WalletOnly.isOn, request.address.lowercased() == recipient.lowercased(),
                   let contact = (try? contactsManager.addContact(address: recipient, alias: "", isAutoAdded: true))
                    ?? contactsManager.getContact(byAddress: recipient) {
                    // A chatting address: a chat payment, the memo encrypted to them inside it -
                    // it lands in your chat with them like any payment from the chat.
                    let paid = try await chatService.sendPayment(
                        to: contact, amountSompi: amountSompi, note: request.memo,
                        extraFeeSompi: tipSompi, sourceSpendingIndex: spendingIndex, manualUtxos: manualUtxos,
                        expectedFeeSompi: expectedFee
                    )
                    // nil means deferred (no confirmed inputs yet): the retry timer owns it and
                    // the bubble is already in the chat, but nothing has been sent to confirm.
                    guard let paid, !paid.isEmpty else {
                        await MainActor.run {
                            isSending = false
                            close()
                            onComplete?()
                        }
                        return
                    }
                    txId = paid
                } else if let spendingIndex {
                    txId = try await chatService.sendFromSpendingAddress(index: spendingIndex, toAddress: recipient, amountSompi: amountSompi, manualUtxos: manualUtxos, extraFeeSompi: tipSompi, expectedFeeSompi: expectedFee, expectedAddress: source.address)
                } else {
                    txId = try await chatService.sendWithdrawal(toAddress: recipient, amountSompi: amountSompi, manualUtxos: manualUtxos, extraFeeSompi: tipSompi, expectedFeeSompi: expectedFee)
                }
                // a website hears of one id only, so that one is never replaced
                if siteHost != nil { SlowSends.shared.forget(txId) }
                // the exchange was made for this amount: a raised fee comes only out of what's left over (audit 2026-12-17-2)
                if isSwapDeposit { SlowSends.shared.keepAmount(of: txId) }
                if sendingGift == nil, !inlineChat, siteHost == nil {
                    onSent?(txId)
                    if await showsWaiting(txId, amountSompi: amountSompi, name: recipientName ?? recipient) { return }
                }
                await MainActor.run {
                    isSending = false
                    guardRef.isSending = false
                    if sendingGift != nil || inlineChat || siteHost != nil { onSent?(txId) }
                    if let sendingGift {
                        KaspaGiftManager.shared.didSend(sendingGift, txId: txId)
                        gift = sendingGift
                        // in a chat: its link goes to the chat from here, whether or not the panel is still up (H2). The panel
                        // gone, nothing here is shown and nothing is closed: a newer panel may be up (audit 2026-12-08-5 M4)
                        if inlineChat, guardRef.cancelled {
                            if leavesChatTooLittle {
                                onGiftNotice?(AppLocalization.string("You'll find it again in Wallet > Covenants > Kaspa Gifts."))
                            } else {
                                onGiftLink?(sendingGift.link)
                            }
                            return
                        }
                        if inlineChat, !leavesChatTooLittle {
                            onGiftLink?(sendingGift.link)
                            close()
                            return
                        }
                        // straight to its QR code and link, no Sent in between
                        go(to: .link)
                        return
                    }
                    sentTransaction = SentTransaction(
                        txId: txId,
                        amountSompi: amountSompi,
                        // what the screens before called it, otherwise the address itself
                        recipient: recipientName ?? recipient
                    )
                }
            } catch {
                await MainActor.run {
                    isSending = false
                    guardRef.isSending = false
                    // the panel gone: the chat says what happened (audit 2026-12-08-5 M4)
                    if inlineChat, guardRef.cancelled {
                        if let sendingGift, error is SendOutcomeUnknownError { KaspaGiftManager.shared.didLose(sendingGift) }
                        onGiftNotice?(error is SendOutcomeUnknownError
                            ? SendOutcomeUnknownError.message + "\n" + AppLocalization.string("You'll find it again in Wallet > Covenants > Kaspa Gifts.")
                            : UserFacingError.message(for: error))
                        return
                    }
                    if let unknown = error as? SendOutcomeUnknownError {
                        // exactly this sentence: the sending screen then reads "Not confirmed"
                        // ("check your balance before sending again") with Done, which closes,
                        // never Try Again. For a site it's final: the page gets 4002 with this
                        // txid, and a second send would be one it never hears of (L6).
                        errorMessage = SendOutcomeUnknownError.message
                        if siteHost != nil { siteSendSettled = true }
                        onOutcomeUnknown?(unknown.txId)
                        // its address says whether it went; the message follows if it did
                        if let sendingGift {
                            KaspaGiftManager.shared.didLose(sendingGift)
                            giftOutcomeUnknown = true
                        }
                    } else {
                        errorMessage = UserFacingError.message(for: error)
                    }
                    // nothing went out; Try Again goes back to a Review with the fee of today's coins
                    if error is SendFeeChangedError { feeRefresh += 1 }
                }
            }
        }
    }
}

/// Whether a chat's gift panel went away while its send was being checked (`WithdrawKaspaView`): a reference, so the
/// check's Task sees it once the view is gone (audit 2026-12-08-4 H2).
final class GiftSendGuard {
    /// The chat closed the panel: nothing waiting to send goes, and the outcome is the chat's to show.
    var cancelled = false
    /// A send (its address check included) runs.
    var isSending = false
}

/// A 1:1 chat screen's gift link waiting for its composer: whether the screen is in view, and the link held. A box, so a
/// gift finishing after the screen went (Back mid-send) still lands: placed when the screen comes back, else in the
/// chat's draft once the screen is gone for good (audit 2026-12-08-6 M1, L3).
final class ChatGiftLinkHold {
    var onScreen = false
    var pending: (chat: String, url: String)?

    deinit {
        guard let pending else { return }
        Task { @MainActor in ChatGiftLinkHold.appendToDraft(pending.url, chat: pending.chat) }
    }

    /// The link at the end of the chat's saved draft, once.
    @MainActor static func appendToDraft(_ url: String, chat: String) {
        let draft = ChatService.shared.draft(for: chat).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.contains(url) else { return }
        ChatService.shared.setDraft(draft.isEmpty ? url : draft + "\n" + url, for: chat)
    }
}

enum ProfileQRCodeCache {
    static let context = CIContext()
    /// At most 32 QR images: it had no limit (audit 2026-11-27).
    static let imageCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 32
        return cache
    }()
    static let renderQueue = DispatchQueue(label: "kasia.profile.qr.render", qos: .utility)

    static func cachedImage(for address: String) -> UIImage? {
        let uri = receiveURI(for: address)
        let key = uri as NSString
        return imageCache.object(forKey: key)
    }

    static func preload(address: String, completion: ((UIImage?) -> Void)?) {
        let uri = receiveURI(for: address)
        let key = uri as NSString

        if let cached = imageCache.object(forKey: key) {
            guard let completion else { return }
            DispatchQueue.main.async {
                completion(cached)
            }
            return
        }

        renderQueue.async {
            let image = generateImage(uri: uri)
            if let image {
                imageCache.setObject(image, forKey: key)
            }
            guard let completion else { return }
            DispatchQueue.main.async {
                completion(image)
            }
        }
    }

    private static func generateImage(uri: String) -> UIImage? {
        let data = Data(uri.utf8)
        let filter = CIFilter.qrCodeGenerator()
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private static func receiveURI(for address: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("kaspa:") {
            return trimmed
        }
        return "kaspa:\(trimmed)"
    }
}



// MARK: - Profile Help screen

/// All the app's guides in one place, reached from Settings > Help & About. There is no Welcome Guide any more (owner,
/// 2026-12-30): a new account opens straight away, and language and currency are in Settings > Appearance.
struct HelpGuidesSection: View {
    /// The Usernames Guide, KaPay's (back 2026-11-21 with the .kachat market), full screen.
    @State private var showKachatSetupGuide = false

    var body: some View {
            Section("Help") {
                // KaPay's two guides (2026-11-21, all-in-one)
                helpRow(
                    icon: "person.text.rectangle",
                    title: "Usernames Guide",
                    subtitle: "Claim a username, make it yours, and keep it."
                ) {
                    showKachatSetupGuide = true
                }
                .fullScreenCover(isPresented: $showKachatSetupGuide) {
                    KachatSetupGuideView { showKachatSetupGuide = false }
                }
                NavigationLink {
                    TokenGuideView()
                } label: {
                    helpRowLabel(icon: "dollarsign.circle", title: "kUSDT Guide",
                                 subtitle: "What kUSDT is, where it lives, and how sending works.",
                                 showsChevron: false)
                }
                NavigationLink {
                    QuantumSafeChatsView()
                } label: {
                    helpRowLabel(icon: "lock.shield", title: "Quantum-Safe Chats",
                                 subtitle: "How private chats are kept safe from quantum computers.",
                                 showsChevron: false)
                }
            }
    }

    private func helpRow(
        icon: String,
        title: String,
        subtitle: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            helpRowLabel(icon: icon, title: title, subtitle: subtitle, showsChevron: true)
        }
        .buttonStyle(.plain)
    }

    /// A row's icon, title and line; a NavigationLink draws its own chevron.
    private func helpRowLabel(icon: String, title: String, subtitle: String, showsChevron: Bool) -> some View {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.scaled(size: 20, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text(LocalizedStringKey(title))
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                    Text(LocalizedStringKey(subtitle))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if showsChevron {
                    Image(systemName: "chevron.forward")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
    }
}


// MARK: - Claim Testnet Kaspa (Wallet's Transact, testnet only)

/// "Claim Testnet Kaspa", in Wallet's Transact on testnet (owner, 2026-12-14; a card on Wallet before). The official TN10
/// faucet sits behind a Cloudflare check, so it can't be claimed in the background: the choice copies the chatting address
/// (`kaspatest:` form) and opens the faucet in the in-app browser, with a strip saying it's copied, where you paste it,
/// pass the check and claim the most it offers. The faucet allows one claim a day, so once the address's balance goes up
/// after a visit the choice is off for 24 hours (kept per address), saying when it's back.
@MainActor
enum TestnetFaucet {
    static let faucetURL = URL(string: "https://faucet-tn10.kaspa.stream")!
    private static let lockInterval: TimeInterval = 24 * 60 * 60

    static var notice: String {
        AppLocalization.string("Your TN10 chatting address is copied. Paste it into the faucet's address field.")
    }

    private static func defaultsKey(_ address: String) -> String { "kachat_tn10_faucet_claimed_\(address.lowercased())" }

    /// The chatting address in its TN10 (`kaspatest:`) form - what the faucet's address field takes.
    static func tn10Address(_ address: String) -> String {
        guard let a = KaspaAddress(address: address.lowercased()), a.hrp != "kaspatest" else { return address }
        let converted = KaspaAddress(hrp: "kaspatest", type: a.type, payload: a.payload).address
        return converted.isEmpty ? address : converted
    }

    /// When it can be claimed again; nil when it can now.
    static func unlockDate(for address: String, now: Date = Date()) -> Date? {
        guard let claimedAt = UserDefaults.standard.object(forKey: defaultsKey(address)) as? Date else { return nil }
        let until = claimedAt.addingTimeInterval(lockInterval)
        return until > now ? until : nil
    }

    /// "Claimed. You can claim again in 15h 21m."
    static func lockedNote(until: Date, now: Date = Date()) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = until.timeIntervalSince(now) >= 3600 ? [.hour, .minute] : [.minute]
        f.unitsStyle = .abbreviated
        f.calendar?.locale = AppLocalization.locale
        let left = f.string(from: max(60, until.timeIntervalSince(now))) ?? ""
        return String(format: AppLocalization.string("Claimed. You can claim again in %@."), left)
    }

    /// Copies the address before the faucet opens.
    static func prepare(address: String) {
        UIPasteboard.general.string = tn10Address(address)
        Haptics.success()
    }

    /// After the faucet closes: the payment usually lands within seconds, so the chatting balance is watched for up to a
    /// minute. A rise means the claim went through: off for 24 hours. True when it did.
    static func checkForClaim(address: String, balanceBefore: UInt64?) async -> Bool {
        guard let before = balanceBefore else { return false }
        let walletManager = WalletManager.shared
        for attempt in 0..<12 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 5_000_000_000) }
            guard walletManager.currentWallet?.publicAddress == address else { return false }
            if let now = try? await walletManager.refreshBalance(force: true), now > before {
                UserDefaults.standard.set(Date(), forKey: defaultsKey(address))
                Haptics.success()
                return true
            }
        }
        return false
    }
}

/// The page's reload, for the refresh button at the top right of every in-app website (owner,
/// 2026-11-26): `InAppBrowserScreen` (Websites, Kasshi, the explorer, the faucet) and
/// `TrestlyWebView` (Trestly, Buy Kaspa). The web view registers itself when it's made.
@MainActor
final class WebPageReloader: ObservableObject {
    weak var webView: WKWebView?
    /// Where the page started, for a first load that never got anywhere (`reload()` needs a page).
    var startURL: URL?

    func reload() {
        guard let webView else { return }
        if webView.url == nil, let startURL {
            webView.load(URLRequest(url: startURL))
        } else {
            webView.reload()
        }
    }
}

/// A web page's own `alert()` and `confirm()` for K's web views (audit 2026-12-10-3 L13: with no UI
/// delegate they did nothing). These are the page's dialogs, so they are the system's alert, not
/// K's panel, shown from the web view's own screen.
/// - Each completion is called exactly once, as WebKit requires, or WebKit raises an exception K
///   can't catch: a call-once box answers the default when the alert goes away without a tap, when
///   `present` is refused, or when the web view's screen goes (audit 2026-12-10-4 U2).
/// - Only the main frame of the site itself may show one, titled with the frame's own host as
///   Safari does; an iframe is answered "cancel" with nothing shown. After 3 dialogs in 10 s the
///   page's dialogs stop showing. `prompt()` is always refused: a page could ask for recovery words
///   in K's look (audit 2026-12-10-4 U3).
enum WebPageDialogs {
    /// Calls the page's completion exactly once; the default if nothing else answered by the time
    /// it goes away (audit 2026-12-10-4 U2).
    final class Answer<Value> {
        private var completion: ((Value) -> Void)?
        private let fallback: Value

        init(fallback: Value, _ completion: @escaping (Value) -> Void) {
            self.fallback = fallback
            self.completion = completion
        }

        func send(_ value: Value) {
            guard let completion else { return }
            self.completion = nil
            completion(value)
        }

        func sendDefault() { send(fallback) }

        deinit {
            if let completion {
                self.completion = nil
                completion(fallback)
            }
        }
    }

    /// The alert, answering the default a moment after it leaves the screen untapped (a tap's
    /// handler runs first, so it wins) (audit 2026-12-10-4 U2).
    private final class PageAlertController: UIAlertController {
        var onGone: (() -> Void)?

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            guard let onGone else { return }
            self.onGone = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: onGone)
        }
    }

    /// Recent dialogs of one page, for the 3-in-10-seconds limit (audit 2026-12-10-4 U3).
    private final class PageDialogLog {
        /// The site's origin (scheme, host, port) the count is for.
        var origin: String?
        var shown: [Date] = []
        var blocked = false
        /// The last dialog the page asked for, shown or not: a block lifts after 60 s with none, so a kept-alive
        /// page (Kasshi) isn't silenced for good (audit 2026-12-10-6 R10).
        var lastAsked: Date?
    }
    private static let blockQuietSeconds: TimeInterval = 60
    private static var logKey: UInt8 = 0

    @MainActor
    static func alert(_ message: String, frame: WKFrameInfo, from webView: WKWebView,
                      completion: @escaping () -> Void) {
        let answer = Answer<Void>(fallback: ()) { _ in completion() }
        guard let title = mayShow(frame, in: webView) else { answer.sendDefault(); return }
        let alert = PageAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: AppLocalization.string("OK"), style: .default) { _ in answer.send(()) })
        alert.onGone = { answer.sendDefault() }
        present(alert, from: webView) { answer.sendDefault() }
    }

    @MainActor
    static func confirm(_ message: String, frame: WKFrameInfo, from webView: WKWebView,
                        completion: @escaping (Bool) -> Void) {
        let answer = Answer<Bool>(fallback: false, completion)
        guard let title = mayShow(frame, in: webView) else { answer.sendDefault(); return }
        let alert = PageAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: AppLocalization.string("Cancel"), style: .cancel) { _ in answer.send(false) })
        alert.addAction(UIAlertAction(title: AppLocalization.string("OK"), style: .default) { _ in answer.send(true) })
        alert.onGone = { answer.sendDefault() }
        present(alert, from: webView) { answer.sendDefault() }
    }

    /// Never shown: a page's text field in K's own alert could ask for anything, recovery words
    /// included (audit 2026-12-10-4 U3).
    @MainActor
    static func prompt(_ message: String, defaultText: String?, frame: WKFrameInfo, from webView: WKWebView,
                       completion: @escaping (String?) -> Void) {
        completion(nil)
    }

    /// The title for a dialog `frame` may show (its own host), or nil when it may not: not the
    /// main frame, not the site's own host, or the page is over its limit (audit 2026-12-10-4 U3).
    @MainActor
    private static func mayShow(_ frame: WKFrameInfo, in webView: WKWebView) -> String? {
        guard frame.isMainFrame else { return nil }
        let origin = frame.securityOrigin.host.lowercased()
        guard !origin.isEmpty, let site = webView.url?.host?.lowercased(), origin == site else { return nil }
        let log: PageDialogLog
        if let saved = objc_getAssociatedObject(webView, &logKey) as? PageDialogLog {
            log = saved
        } else {
            log = PageDialogLog()
            objc_setAssociatedObject(webView, &logKey, log, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        // Another site starts with a clean slate; the same site's pages share one count, so a page
        // can't reset it by changing its hash or reloading (audit 2026-12-10-5 L1).
        let securityOrigin = frame.securityOrigin
        let pageOrigin = "\(securityOrigin.protocol.lowercased())://\(origin):\(securityOrigin.port)"
        if log.origin != pageOrigin {
            log.origin = pageOrigin
            log.shown = []
            log.blocked = false
        }
        let now = Date()
        defer { log.lastAsked = now }
        // quiet for a minute: the block lifts; every ask while blocked starts that minute over (R10)
        if log.blocked, let last = log.lastAsked, now.timeIntervalSince(last) >= blockQuietSeconds {
            log.blocked = false
            log.shown = []
        }
        guard !log.blocked else { return nil }
        log.shown = log.shown.filter { now.timeIntervalSince($0) < 10 }
        if log.shown.count >= 3 {
            log.blocked = true
            return nil
        }
        log.shown.append(now)
        return frame.securityOrigin.host
    }

    /// The top screen over the web view's own; `unavailable` when there's none, it's busy, or it
    /// refused the alert (audit 2026-12-10-4 U2).
    @MainActor
    private static func present(_ alert: UIAlertController, from webView: WKWebView, unavailable: () -> Void) {
        var responder: UIResponder? = webView
        var host: UIViewController?
        while let next = responder?.next {
            if let controller = next as? UIViewController { host = controller; break }
            responder = next
        }
        guard var top = host ?? webView.window?.rootViewController else { unavailable(); return }
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        guard !top.isBeingDismissed, top.viewIfLoaded?.window != nil else { unavailable(); return }
        top.present(alert, animated: true)
        if alert.presentingViewController == nil { unavailable() }
    }
}

/// The "couldn't reach the site" state over a web view whose page failed to load (audit
/// 2026-12-10-3 L13: it stayed blank). A UIKit view inside the web view, so every screen that has
/// one gets it without its own state. Try Again loads the page again.
final class WebPageFailureView: UIView {
    private let label = UILabel()
    private let button = UIButton(type: .system)
    private weak var webView: WKWebView?
    private var retryURL: URL?

    /// Shows the failure for `error`, unless it's only a cancelled or replaced load.
    @MainActor
    static func show(in webView: WKWebView, error: Error, url: URL?) {
        let ns = error as NSError
        // A load stopped for another (a tap, a redirect, a refused navigation) isn't a failure.
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && (ns.code == 102 || ns.code == 101) { return }
        let view = webView.subviews.compactMap { $0 as? WebPageFailureView }.first ?? {
            let made = WebPageFailureView(webView: webView)
            made.translatesAutoresizingMaskIntoConstraints = false
            webView.addSubview(made)
            NSLayoutConstraint.activate([
                made.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
                made.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
                made.topAnchor.constraint(equalTo: webView.topAnchor),
                made.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
            ])
            return made
        }()
        let failedURL = (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? url ?? webView.url
        view.retryURL = failedURL
        let host = failedURL?.host ?? ""
        view.label.text = String(format: AppLocalization.string("Couldn't reach %@."), host)
        view.button.setTitle(AppLocalization.string("Try Again"), for: .normal)
        view.isHidden = false
        webView.bringSubviewToFront(view)
    }

    /// The page loaded: the failure goes.
    @MainActor
    static func hide(in webView: WKWebView) {
        webView.subviews.compactMap { $0 as? WebPageFailureView }.forEach { $0.isHidden = true }
    }

    private init(webView: WKWebView) {
        self.webView = webView
        super.init(frame: .zero)
        backgroundColor = .systemBackground
        label.numberOfLines = 0
        label.textAlignment = .center
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        button.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.addTarget(self, action: #selector(retry), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [label, button])
        stack.axis = .vertical
        stack.spacing = 12
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -32),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func retry() {
        guard let webView else { return }
        isHidden = true
        if let retryURL {
            webView.load(URLRequest(url: retryURL))
        } else {
            webView.reload()
        }
    }
}

/// The top right of an in-app website: reload, showing a spinner while the page loads (still a
/// button then, so a page stuck loading can be loaded again).
struct WebPageRefreshButton: View {
    let isLoading: Bool
    var size: CGFloat = 34
    var tint: Color = .primary
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            ZStack {
                if isLoading {
                    ProgressView()
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.scaled(size: 16, weight: .semibold))
                }
            }
            .foregroundColor(tint)
            .frame(width: size, height: size)
            .background(Circle().fill(.regularMaterial))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Reload"))
    }
}

/// Full-screen in-app browser: the X in the top-left is the ONLY way out (full-screen cover,
/// so there's no slide-down to dismiss).
///
/// While the browser is up, the app powers down like it was backgrounded: node discovery
/// pauses, the chat poll timer stops, and (in
/// remote-push mode) the UTXO subscription is released so notifications arrive via push -
/// exactly the closed-app path. All of it resumes when the X is tapped.
struct InAppBrowserScreen: View {
    let url: URL
    /// Optional strip under the top bar (Claim Testnet Kaspa: "your address is copied").
    var notice: String? = nil
    /// Pause the node and chat polling while it's up, as for a backgrounded app. Off for Kasshi's
    /// Kaspa Hub card, which pays through K's wallet and goes back to the Hub, not a closed cover.
    var powersDown = true
    /// Ask which address to sign in with before the page does (Kasshi from Kaspa Hub, owner
    /// 2026-11-27): the site's connect then answers at once and its sign-in is signed with no
    /// second sheet (`KaChatSiteWallet.preConnect`). Cancel browses signed out.
    var signInFirst = false
    /// Bumped by `KasshiSection` for every link it loads here, so the same link tapped again loads again (audit
    /// 2026-12-10-7 Links).
    var loadTick = 0
    let onClose: () -> Void

    /// What `onChange` loads: the page, and the tick, so a repeated link counts.
    private struct PageLoad: Equatable {
        let url: URL
        let tick: Int
    }

    /// K's own sign-in sheet, up when the page opens (`signInFirst`).
    @State private var showSignIn = false
    @State private var signInError: String?
    @State private var signInAsked = false
    /// The sign-in sheet is on its way (`onAppear`): the page's own requests wait for it.
    @State private var signInWaiting = false
    @State private var isLoading = true
    @StateObject private var reloader = WebPageReloader()
    /// K as the page's wallet (`window.kachat`), on the sites `KaChatSiteWallet` allows (Kasshi).
    @StateObject private var siteWallet = KaChatSiteWallet()
    /// The site's request on screen. Kept apart from `siteWallet.pending` so a send's Sent screen
    /// stays up after the txid went back to the page.
    @State private var siteSheet: KaChatSiteWallet.Request?
    /// The page on screen now, not the site it opened on: a link or redirect that left the site
    /// would otherwise sit under the first site's name (audit 2026-11-21, #2).
    @State private var currentURL: URL?

    private var headerHost: String {
        let shown = currentURL ?? url
        let host = shown.host ?? ""
        return shown.scheme?.lowercased() == "https" ? host : "http://" + host
    }

    private func powerDownForBrowsing() {
        Task { @MainActor in
            await NodePoolService.shared.pauseDiscoveryForBrowsing()
            ChatService.shared.stopPollingTimerOnly()
            if AppSettings.load().notificationMode == .remotePush {
                ChatService.shared.pauseUtxoSubscriptionForRemotePush()
            }
        }
    }

    private func powerUpAfterBrowsing() {
        Task { @MainActor in
            // only the browsing pause: a tab that paused discovery keeps it paused (audit
            // 2026-12-01 L20)
            await NodePoolService.shared.resumeDiscoveryAfterBrowsing()
            // The fallback poll only where the tab logic would run it: off Chats it stays
            // stopped, and switching to Chats starts it (audit 2026-12-01-2 L33).
            if MainTabView.chatsOnScreenNow { ChatService.shared.startPolling() }
            if AppSettings.load().notificationMode == .remotePush {
                await ChatService.shared.resumeUtxoSubscriptionForRemotePush()
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    Haptics.impact(.light)
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.scaled(size: 16, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(.regularMaterial))
                }
                .buttonStyle(.plain)
                // icon only: a name for VoiceOver (audit 2026-12-10-6 L14)
                .accessibilityLabel(Text("Close"))
                Spacer()
                Text(verbatim: headerHost)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                WebPageRefreshButton(isLoading: isLoading) { reloader.reload() }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            if let notice {
                HStack(spacing: 8) {
                    Image(systemName: "doc.on.clipboard.fill")
                        .foregroundColor(.accentColor)
                    Text(verbatim: notice)
                        .font(.footnote.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color.accentColor.opacity(0.15))
            }
            Divider()
            InAppWebView(url: url, isLoading: $isLoading, currentURL: $currentURL,
                         siteWallet: KaChatSiteWallet.isAllowed(host: url.host) ? siteWallet : nil,
                         reloader: reloader)
                .ignoresSafeArea(edges: .bottom)
        }
        .background(Color(uiColor: .systemBackground))
        .onChange(of: siteWallet.pending?.id) { _ in
            // not while K's own sign-in sheet is up: it answers a connect itself, and anything
            // else is shown once it closes (audit 2026-11-27 L1)
            if let request = siteWallet.pending, !showSignIn, !signInWaiting {
                siteWallet.sheetOpen = true
                siteSheet = request
            }
        }
        .sheet(item: $siteSheet, onDismiss: {
            // closed without an answer: declined
            if siteWallet.pending != nil { siteWallet.decline() }
            siteWallet.sheetOpen = false
        }) { request in
            SiteWalletSheet(wallet: siteWallet, request: request)
        }
        // Only reopened here: a browser hidden behind another tab keeps its page, and it is
        // closed for good when the web view goes (`InAppWebView.dismantleUIView`).
        .onAppear {
            siteWallet.reopen()
            // kasshi.io itself only: another subdomain's own connect raises the usual Connect sheet (audit 2026-12-10-7)
            if signInFirst, !signInAsked, siteWallet.connection == nil,
               KaChatSiteWallet.signInHosts.contains(url.host?.lowercased() ?? "") {
                signInAsked = true
                // a moment after the screen is up, not in the same pass that builds it and the
                // web view, so the Hub's close and the sheet's rise don't stall each other
                // (smoothness audit T1)
                signInWaiting = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    signInWaiting = false
                    showSignIn = true
                }
            }
        }
        // a Kasshi link tapped while Kasshi is open (`KasshiSection`, same site): that page here. Signed in, it stays so;
        // not yet, K asks which address again (owner, 2026-12-10)
        .onChange(of: PageLoad(url: url, tick: loadTick)) { load in
            let next = load.url
            reloader.startURL = next
            reloader.webView?.load(URLRequest(url: next))
            guard signInFirst, siteWallet.connection == nil,
                  KaChatSiteWallet.signInHosts.contains(next.host?.lowercased() ?? ""),
                  !showSignIn, !signInWaiting, siteSheet == nil else { return }
            siteWallet.startingNewPage()
            showSignIn = true
        }
        .sheet(isPresented: $showSignIn, onDismiss: {
            // a request the page made while K's own sheet was up is shown now
            if let request = siteWallet.pending, siteSheet == nil {
                siteWallet.sheetOpen = true
                siteSheet = request
            }
        }) {
            SiteConnectView(host: url.host ?? "", signIn: true, onConnect: { source in
                do {
                    try siteWallet.preConnect(source: source, host: url.host?.lowercased() ?? "")
                } catch {
                    // nothing connected: say so, rather than a silent sign-in that never happened
                    signInError = AppLocalization.string("K couldn't use this address to sign in. Try another one.")
                }
                showSignIn = false
            }, onDecline: { showSignIn = false })
        }
        // the app's panel, never a system alert (audit 2026-12-10-6 UI4)
        .panelNotice("Couldn't Sign In", $signInError)
        .onAppear { if powersDown { powerDownForBrowsing() } }
        .onDisappear { if powersDown { powerUpAfterBrowsing() } }
    }
}

/// The browser stays on the site it opened (its host and that host's subdomains, "www." aside):
/// a link or redirect to any other http(s) site opens in Safari, and other schemes are refused
/// but for what a page itself needs (about:, blob:, and data: in frames). Its cookies and
/// storage last only while it's open (`.nonPersistent()`), so nothing carries across accounts
/// (audit 2026-11-21, #2).
private struct InAppWebView: UIViewRepresentable {
    let url: URL
    @Binding var isLoading: Bool
    @Binding var currentURL: URL?
    /// K as the page's wallet, on an allowed site only.
    var siteWallet: KaChatSiteWallet? = nil
    /// The header's refresh button.
    var reloader: WebPageReloader? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        siteWallet?.install(in: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        siteWallet?.attach(webView)
        webView.navigationDelegate = context.coordinator
        // the page's alert(), confirm() and prompt() (audit 2026-12-10-3 L13)
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.observe(webView)
        reloader?.webView = webView
        reloader?.startURL = url
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.urlObservation = nil
        // the browser is gone: a sheet still up is declined, and the page gets no more answers
        coordinator.parent.siteWallet?.close()
        // the bridge holds its handler strongly
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: KaChatSiteWallet.handlerName, contentWorld: .page)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        fileprivate let parent: InAppWebView
        /// The site the browser was opened on, without a leading "www.".
        private let siteHost: String
        var urlObservation: NSKeyValueObservation?

        init(_ parent: InAppWebView) {
            self.parent = parent
            let host = parent.url.host?.lowercased() ?? ""
            self.siteHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }

        /// Follows the page's address as it changes (links, redirects, history), for the header.
        func observe(_ webView: WKWebView) {
            urlObservation = webView.observe(\.url, options: [.initial, .new]) { [weak self] webView, _ in
                let now = webView.url
                DispatchQueue.main.async {
                    guard let self, let now, now.scheme?.lowercased() != "about" else { return }
                    self.parent.currentURL = now
                }
            }
        }

        private func isOnSite(_ url: URL) -> Bool {
            guard !siteHost.isEmpty, let host = url.host?.lowercased() else { return false }
            return host == siteHost || host.hasSuffix("." + siteHost)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let target = navigationAction.request.url,
                  let scheme = target.scheme?.lowercased() else {
                decisionHandler(.cancel)
                return
            }
            // nil: a new window (target="_blank", window.open)
            let frame = navigationAction.targetFrame
            let isMainFrame = frame?.isMainFrame ?? true
            switch scheme {
            case "http", "https":
                if !isMainFrame {
                    // a frame inside the page (a captcha, an embed): it can't replace the page or its header
                    decisionHandler(.allow)
                } else if isOnSite(target) {
                    if frame == nil {
                        // a new window on the same site opens here instead
                        webView.load(navigationAction.request)
                        decisionHandler(.cancel)
                    } else {
                        decisionHandler(.allow)
                    }
                } else {
                    // another site: Safari, never under this site's name. Only for a tapped link,
                    // a new window or the very first load's redirect, so a page's script can't
                    // keep throwing the person out to Safari.
                    let tapped = navigationAction.navigationType == .linkActivated || frame == nil
                    let firstLoad = webView.backForwardList.currentItem == nil
                    // a kasshi.io link opens Kasshi in K, never Safari (audit 2026-12-10-7 Links)
                    if tapped || firstLoad, !MainActor.assumeIsolated({ KasshiRoute.open(target) }) {
                        UIApplication.shared.open(target)
                    }
                    decisionHandler(.cancel)
                }
            case "about", "blob":
                decisionHandler(frame == nil ? .cancel : .allow)
            case "data":
                decisionHandler(isMainFrame ? .cancel : .allow)
            default:
                decisionHandler(.cancel)
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.isLoading = false
            WebPageFailureView.hide(in: webView)
            // signed in from K's own sheet before the page was there: tell the page now
            parent.siteWallet?.pageLoaded()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
            // a page that stopped part way is said, not left blank (audit 2026-12-10-3 L13)
            WebPageFailureView.show(in: webView, error: error, url: webView.url ?? parent.url)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
            WebPageFailureView.show(in: webView, error: error, url: webView.url ?? parent.url)
        }

        // The page's own dialogs (audit 2026-12-10-3 L13).
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            WebPageDialogs.alert(message, frame: frame, from: webView, completion: completionHandler)
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            WebPageDialogs.confirm(message, frame: frame, from: webView, completion: completionHandler)
        }

        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                     defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (String?) -> Void) {
            WebPageDialogs.prompt(prompt, defaultText: defaultText, frame: frame, from: webView, completion: completionHandler)
        }
    }
}

/// "Edit KaChat Profile": the live address profile editor (`KachatLiveProfileEditor`) on both
/// networks - it writes the `kchat:1:profile:` record, a self-send that needs no registry, so it
/// saves on mainnet too; only the primary name waits for mainnet's registry.
struct KaChatProfileEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        if KachatNamesService.isEnabled {
            KachatLiveProfileEditor()
        } else {
            comingSoonEditor
        }
    }

    private var comingSoonEditor: some View {
        NavigationStack {
            Form {
                Section("Avatar") {
                    Label("Choose Avatar", systemImage: "photo")
                        .foregroundColor(.secondary)
                }

                Section("Banner") {
                    Label("Choose Banner", systemImage: "photo.on.rectangle")
                        .foregroundColor(.secondary)
                }

                Section("Profile") {
                    ForEach(["Bio", "X handle", "Website", "Telegram", "Discord user id", "Email", "GitHub", "Redirect URL"], id: \.self) { field in
                        Text(LocalizedStringKey(field))
                            .foregroundColor(.secondary)
                    }
                }

                Section {
                    HStack {
                        Text("Name")
                        Spacer()
                        Text("None yet")
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text(".kachat Name")
                }
            }
            .navigationTitle("Edit KaChat Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
