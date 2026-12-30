import SwiftUI
import WebKit

// Managing a token, the way Manage Addresses manages Kaspa (owner's design, 2026-11-19, ported
// from KaPay): the addresses holding it, each with its own page (its history of just that token,
// Receive and Send), and a floating options button at the bottom right. KaChat holds, receives and
// sends kUSDT only: buying, swapping and the pool are K's (Trestly's site opens there, never
// here).

// MARK: - Manage kUSDT

/// "Manage kUSDT": the total, then every address holding it (the Chatting Address and regular
/// spending addresses), each on Manage Addresses' card (`ManagedAddressCard`, owner 2026-11-26:
/// "the same setup") opening `TokenAddressView`. As there: Address Visibility at the top right, a
/// floating + for a fresh address (a regular one: kUSDT never lives on quantum addresses), and a
/// pull down is Discover kUSDT Addresses.
struct TokenManageView: View {
    let token: WalletToken
    @ObservedObject private var tokens = TokenWallet.shared
    @EnvironmentObject private var walletManager: WalletManager

    /// Spending slots Manage Addresses knows as used (any history, or KAS on them now), for each
    /// row's Used / Unused.
    @State private var usedSpendingIndices: Set<Int> = []
    /// The "Bridged by Trestly" pill under the balance: the details, in a sheet.
    @State private var showAbout = false
    /// Open Trestly, a pill on the balance card (owner's call, 2026-11-23; on the card since
    /// 2026-12-01): the address it should use,
    /// then Trestly's site inside K (`TrestlyConnectSheet`), for its pool and everything else there.
    @State private var showTrestly = false
    @State private var showVisibility = false
    /// The cards' ⋮ panel (`PanelMenuOverlay` draws it). Held, not observed.
    @State private var cardMenu = PanelMenu()
    @State private var qrTarget: TokenHolding?
    /// A card's Send.
    @State private var sendTarget: TokenHolding?
    /// Combine Coins from a row's ⋮.
    @State private var combineTarget: TokenHolding?
    /// Send to Chatting Address from a row's ⋮: that address's kUSDT, the Chatting Address filled in.
    @State private var sendToChattingTarget: TokenHolding?
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var isGenerating = false
    @State private var isHidingEmpty = false
    /// Discover kUSDT Addresses, run by pulling down: how far it is, under the total.
    @State private var isDiscovering = false
    @State private var discoveryChecking = 0
    @State private var discoveryFound = 0

    /// Open Trestly, a pill on the Total Balance card beside "Bridged by Trestly" (owner,
    /// 2026-12-01; it was a row under the card): Trestly's site inside K, connected to the address
    /// picked first.
    private var openTrestlyPill: some View {
        Button {
            Haptics.impact(.light)
            showTrestly = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "safari")
                    .font(.caption2.weight(.semibold))
                Text("Open Trestly")
            }
            .font(.caption.weight(.semibold))
            .foregroundColor(.accentColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
        }
        .buttonStyle(.plain)
    }

    /// The card's pills: side by side, or stacked when a language's words don't fit one line.
    private var balancePills: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                bridgedPill
                if token == .kusdt, ExchangeAvailability.allows(.kusdtPool) { openTrestlyPill }
            }
            VStack(alignment: .leading, spacing: 8) {
                bridgedPill
                if token == .kusdt, ExchangeAvailability.allows(.kusdtPool) { openTrestlyPill }
            }
        }
    }

    var body: some View {
        List {
            summary
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

            discoveryStatus
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)


            let rows = tokens.listedHoldings(of: token)
            let hiddenCount = tokens.holdings(of: token).filter { !tokens.isListed($0, of: token) }.count
            if rows.isEmpty && hiddenCount == 0 {
                emptyState
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else {
                // Swipe left to hide, as on Manage Addresses (owner, 2026-12-01): a partial swipe
                // shows the Hide button, a full swipe hides at once. The same rule as the ⋮'s Hide
                // Address; never the Chatting Address.
                ForEach(rows) { holding in
                    addressRow(holding)
                        .padding(.vertical, 6)
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            if !holding.isChatting {
                                Button {
                                    Haptics.impact(.medium)
                                    if tokens.isListed(holding, of: token) { tokens.toggleListed(holding, of: token) }
                                } label: {
                                    Label("Hide", systemImage: "eye.slash.fill")
                                }
                                .tint(.orange)
                            }
                        }
                }
                if hiddenCount > 0 {
                    Button {
                        showVisibility = true
                    } label: {
                        Text(verbatim: String(format: AppLocalization.string("%d hidden: they still count in the total."), hiddenCount))
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }

        }
        .listStyle(.plain)
        // a pull is Discover kUSDT Addresses: every address to 20 past the last, revealing any
        // holding some (its own button is gone, owner 2026-11-26)
        .refreshable { await discover() }
        // every revealed address here (the regular look asks about fewer, for privacy)
        .task { await tokens.refreshIfStale(everyAddress: true) }
        .task {
            // the snapshot first, then the live list (it carries what Manage Addresses has probed)
            usedSpendingIndices = Self.usedIndices(walletManager.cachedSpendingAddressList())
            usedSpendingIndices.formUnion(Self.usedIndices(await walletManager.getSpendingAddressList()))
        }
        // Room to scroll the last row out from under Address Actions, and its shadow.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear.frame(height: 88)
        }
        .overlay { addressActions }
        .overlay { PanelMenuOverlay(menu: cardMenu) }
        .navigationTitle(Text(verbatim: String(format: AppLocalization.string("Manage %@"), token.symbol)))
        .navigationBarTitleDisplayMode(.inline)
        // a route elsewhere closes these (audit 2026-12-08-4 M7)
        .closesOnRoute { showVisibility = false; sendTarget = nil; qrTarget = nil; combineTarget = nil; sendToChattingTarget = nil; showAbout = false; showTrestly = false }
        .sheet(isPresented: $showVisibility) {
            TokenAddressVisibilityView(token: token)
        }
        .sheet(item: $sendTarget) { holding in
            TokenSendView(token: token, startFrom: holding)
        }
        .sheet(item: $qrTarget) { holding in
            TokenReceiveSheet(token: token, chattingAddress: "", fixedHolding: holding)
        }
        .sheet(item: $combineTarget) { holding in
            TokenCombineView(token: token, holding: holding)
        }
        .sheet(item: $sendToChattingTarget) { holding in
            TokenSendView(token: token, startFrom: holding,
                          prefillRecipient: WalletManager.shared.currentWallet?.publicAddress,
                          prefillName: AppLocalization.string("Chatting Address"))
        }
        .toast(message: toastMessage)
        .sheet(isPresented: $showAbout) {
            TokenAboutSheet(token: token)
        }
        .sheet(isPresented: $showTrestly) {
            TrestlyConnectSheet(token: token)
        }
    }

    /// "Bridged by Trestly": the token's details, in a sheet.
    private var bridgedPill: some View {
        Button {
            Haptics.impact(.light)
            showAbout = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "building.columns")
                    .font(.caption2.weight(.semibold))
                Text(verbatim: String(format: AppLocalization.string("Bridged by %@"), token.issuer))
                Image(systemName: "info.circle")
                    .font(.caption2.weight(.semibold))
            }
            .font(.caption.weight(.semibold))
            .foregroundColor(.accentColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
        }
        .buttonStyle(.plain)
    }

    private var summary: some View {
        let total = tokens.balance(of: token)
        // the same card as Manage Addresses' total and an address's own page
        return AddressBalanceCard(
            label: AppLocalization.string("Total Balance"),
            amount: total.map { TokenAmount.amount($0, token: token) } ?? "--",
            detail: total.flatMap { TokenAmount.dollars($0, token: token) }
        ) {
            balancePills
                .padding(.top, 8)
            if let error = tokens.lastError {
                Label(String(format: AppLocalization.string("Couldn't check %@ just now: %@ Pull down to try again."), token.symbol, error),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            } else if tokens.isRefreshing && total == nil {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: String(format: AppLocalization.string("Checking your %@..."), token.symbol))
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.top, 6)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            TokenIcon(token: token, size: 48)
            Text(verbatim: String(format: AppLocalization.string("No %@ Yet"), token.symbol))
                .font(.headline)
            Text("Receive it on any of your regular addresses.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .padding(.horizontal, 24)
    }

    private static func usedIndices(_ entries: [SpendingAddressEntry]) -> Set<Int> {
        Set(entries.filter { $0.everUsed || $0.balanceSompi > 0 }.map(\.index))
    }

    /// Used, as Manage Addresses says it (owner's call, 2026-11-20, as KaPay has it): the Chatting
    /// Address always; another address once it holds or has held kUSDT on this phone, or has any
    /// Kaspa history. No "Checking": it shows what's known now.
    private func isUsed(_ holding: TokenHolding) -> Bool {
        guard let index = holding.spendingIndex else { return true }
        return holding.units > 0 || holding.coins > 0 || usedSpendingIndices.contains(index)
            || !tokens.activity(of: token, at: holding).isEmpty
    }

    /// One address holding the token, on Manage Addresses' card: its name, the amount, its worth
    /// and the KAS held with it, Used or Unused, then Copy, Send, Receive and Rename (none on the
    /// Chatting Address) and Tap to View History.
    private func addressRow(_ holding: TokenHolding) -> some View {
        ManagedAddressCard(
            name: holding.label,
            amount: TokenAmount.amount(holding.units, token: token),
            canSend: holding.units > 0,
            used: isUsed(holding) ? .used : .unused,
            ownsUsername: false,
            quantum: nil,
            nameAccessory: {
                if holding.isChatting, !WalletOnly.isOn {
                    Image(systemName: "bubble.left.and.bubble.right.fill")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                }
            },
            detail: {
                VStack(alignment: .leading, spacing: 2) {
                    if let dollars = TokenAmount.dollars(holding.units, token: token) {
                        Text(verbatim: dollars)
                    }
                    Text(verbatim: String(format: AppLocalization.string("%@ held with it"),
                                          KaspaUnit.amount(UInt64(holding.coins) * token.kasPerCoinSompi)))
                        .font(.caption)
                }
            },
            onCopy: {
                UIPasteboard.general.string = holding.address
                Haptics.success()
                showToast(holding.address.addressCopiedToastText)
            },
            onSend: { sendTarget = holding },
            onReceive: { qrTarget = holding },
            // In place (owner, 2026-11-27), saved under the address's Kaspa name, which Manage
            // Addresses shows too; empty goes back to "Address #n". The stored name itself, so a
            // name like "Address #5 savings" isn't taken for the default, and the default's number
            // as the card shows it (audit 2026-11-27 L14).
            rename: holding.isChatting || holding.spendingIndex == nil ? nil : {
                let index = holding.spendingIndex ?? 0
                return InlineRename(current: WalletManager.shared.spendingAddressLabel(index: index) ?? "",
                                    placeholder: "Address #\(WalletManager.addressNumber(forIndex: index))") { text in
                    WalletManager.shared.setSpendingAddressLabel(index: index, label: text)
                    tokens.objectWillChange.send()
                }
            }(),
            // the Chatting Address's ⋮ has only Combine Coins, so none with one coin
            more: holding.isChatting && holding.coins <= 1 ? nil : .menu(cardMenu) { moreItems(holding) }
        ) {
            TokenAddressView(token: token, holding: holding)
        }
    }

    /// What an address's ⋮ offers (Copy, Receive and Rename are on the card).
    private func moreItems(_ holding: TokenHolding) -> [FloatingActionMenu.Item] {
        var items: [FloatingActionMenu.Item] = []
        // as Kaspa's Manage Addresses: this address's kUSDT, the Chatting Address filled in
        if !holding.isChatting, holding.units > 0 {
            items.append(.init(title: WalletOnly.word("Send to Chatting Address"), hint: WalletOnly.word("Moves kUSDT from this address to your Chatting Address."),
                               icon: "arrow.up.circle", showsHint: true) {
                sendToChattingTarget = holding
            })
        }
        // more than one coin: each holds 1.5 KAS, merging them gives the extra back
        if holding.coins > 1 {
            items.append(.init(title: "Combine Coins", hint: "Merges its coins into one and gives the extra KAS back.",
                               icon: "arrow.triangle.merge", showsHint: true) {
                combineTarget = holding
            })
        }
        // as unchecking it in kUSDT Address Visibility; it still counts in the total
        if !holding.isChatting {
            items.append(.init(title: "Hide Address",
                               hint: String(format: AppLocalization.string("Removes it from this list. Re-enable it in %@ Address Visibility."), token.symbol),
                               icon: "eye.slash", showsHint: true) {
                if tokens.isListed(holding, of: token) { tokens.toggleListed(holding, of: token) }
            })
        }
        return items
    }

    /// A new regular address on the list, with Manage Addresses' "Address #n is ready."
    private func generateFresh() {
        guard !isGenerating else { return }
        isGenerating = true
        Task { @MainActor in
            defer { isGenerating = false }
            guard let number = await tokens.generateFreshAddress(for: token) else { return }
            Haptics.success()
            showToast(String(format: AppLocalization.string("Address #%d is ready."), locale: AppLocalization.locale, number))
        }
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

    /// Address Actions, Manage Addresses' pill (owner, 2026-12-25; a + in the corner and a top right icon before): a fresh
    /// regular address, since kUSDT never lives on a quantum-protected one, then the list's own two.
    private var addressActions: some View {
        FloatingActionMenu(
            label: "Address Actions",
            width: 312,
            pillTitle: "Address Actions",
            items: [
                .init(title: "Regular Address", hint: "Works with everything: Kaspa and kUSDT.",
                      icon: "plus", showsHint: true) {
                    generateFresh()
                },
                .init(title: "Hide Empty Used Addresses", hint: "Takes every used address with nothing on it off this list.",
                      icon: "eye.slash", startsGroup: true, showsHint: true) {
                    hideEmptyUsed()
                },
                .init(title: "Address Visibility", hint: "Choose which addresses show on this list.",
                      icon: "checklist", showsHint: true) {
                    showVisibility = true
                },
            ],
            warning: "kUSDT can't be sent to or received on a quantum-protected address.",
            isBusy: isGenerating || isHidingEmpty,
            // not while a pull-down Discover is still writing the list
            isDisabled: isDiscovering
        )
    }

    /// Hide Empty Used Addresses: every used address here with none of the token, off this list alone. One that holds some
    /// by a look made now stays; Manage Addresses keeps its own list, and Address Visibility brings any back.
    private func hideEmptyUsed() {
        guard !isHidingEmpty, let owner = walletManager.currentWallet?.publicAddress else { return }
        isHidingEmpty = true
        Task { @MainActor in
            defer { isHidingEmpty = false }
            let held = await tokens.freshHoldingIndices(of: token)
            guard walletManager.currentWallet?.publicAddress == owner else { return }
            guard let held else {
                showToast(AppLocalization.string("Couldn't reach the network. Try again in a moment."))
                return
            }
            let empty = Set(tokens.listedHoldings(of: token).filter { $0.units == 0 && isUsed($0) }.compactMap(\.spendingIndex))
                .subtracting(held)
            guard !empty.isEmpty else {
                showToast(AppLocalization.string("No empty used addresses to hide."))
                return
            }
            withAnimation(.easeInOut(duration: 0.25)) {
                tokens.setShownEmptyIndices(tokens.shownEmptyIndices(of: token).subtracting(empty), of: token)
            }
            Haptics.success()
            showToast(String(format: AppLocalization.string("Addresses hidden: %lld."), locale: AppLocalization.locale, Int64(empty.count)))
        }
    }

    /// While a pull-down scan runs: how far it is, under the total.
    @ViewBuilder
    private var discoveryStatus: some View {
        if isDiscovering {
            HStack(spacing: 8) {
                ProgressView()
                Text(verbatim: String(format: AppLocalization.string("Checking address #%d"), discoveryChecking))
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Text(verbatim: discoveryFound == 0
                     ? String(format: AppLocalization.string("No addresses with %@ yet"), token.symbol)
                     : String(format: AppLocalization.string("%d found so far"), discoveryFound))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 6)
        }
    }

    /// Discover kUSDT Addresses, run by pulling down: walks the addresses for the token, showing
    /// how far it is, and says what it found in a toast. The pull's spinner stays until it's done.
    private func discover() async {
        guard !isDiscovering else { return }
        isDiscovering = true
        discoveryChecking = 0
        discoveryFound = 0
        // asked for here: every address and 20 past the last (audit 2026-12-10-6, privacy)
        let found = await tokens.discoverHoldings(of: token, userAsked: true) { checking, soFar in
            discoveryChecking = checking
            discoveryFound = soFar
        }
        isDiscovering = false
        Haptics.success()
        showToast(found == 0
            ? String(format: AppLocalization.string("No addresses with %@ found."), token.symbol)
            : String(format: AppLocalization.string("Found %d addresses with %@."), found, token.symbol))
    }
}

// MARK: - Address Visibility

/// kUSDT Address Visibility: laid out and behaving as Kaspa's Address Visibility list
/// (`AddressVisibilityChainList` in ManageAddressesView.swift; owner, 2026-12-01), for the token.
/// Tokens never live on quantum addresses, so there's no chain to choose. Every regular address in
/// pages of 50 (#0 the Chatting Address, always on, dimmed), a checkmark per row (checked = on
/// Manage kUSDT's list), the address's name when it has one, and on the right what it holds: its
/// kUSDT, its KAS, then Used or Unused. Balances come from what K already holds (TokenWallet's
/// lookup, Manage Addresses' list): one not known yet shows nothing, never 0. A tap saves at once;
/// Hide All starts the list over with only the Chatting Address.
struct TokenAddressVisibilityView: View {
    let token: WalletToken
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var walletManager: WalletManager
    @ObservedObject private var tokens = TokenWallet.shared

    @State private var page = 0
    @State private var pageRows: [TokenHolding] = []
    @State private var showHideAllConfirm = false
    /// Manage Addresses' list by slot (the saved snapshot, then the live one): each row's KAS, its
    /// name and whether it was ever used. Read once for the screen, not per row.
    @State private var spendingByIndex: [Int: SpendingAddressEntry] = [:]
    /// KAS balances the last read couldn't learn: shown as nothing, never 0.
    @State private var unknownKas: Set<String> = []
    /// History probes for rows nothing else marks used (address -> ever used), as Kaspa's list.
    @State private var usedByAddress: [String: Bool] = [:]
    private let pageSize = 50

    var body: some View {
        NavigationStack {
            List {
                if pageRows.isEmpty {
                    Text("These addresses couldn't be derived right now. Go back a page or reopen this screen to retry.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .listRowSeparator(.hidden)
                }
                if page == 0, let wallet = walletManager.currentWallet {
                    chattingRow(wallet)
                }
                ForEach(pageRows) { holding in
                    row(holding)
                }
            }
            .listStyle(.plain)
            // A new identity per page: a fresh list, scrolled to the top.
            .id(page)
            .safeAreaInset(edge: .bottom) {
                pagerBar
            }
            .navigationTitle(Text(verbatim: String(format: AppLocalization.string("%@ Address Visibility"), token.symbol)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Hide All") { showHideAllConfirm = true }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            // the app's panel, never a system alert (audit 2026-12-08-5 L40)
            .panelQuestion("Hide All Addresses?",
                           note: String(format: AppLocalization.string("Manage %@ starts over with only your Chatting Address. Nothing is lost: bring any address back here, and its %@ still counts in your total."), token.symbol, token.symbol),
                           isPresented: $showHideAllConfirm, choices: [
                               .init(title: "Hide All", icon: "eye.slash", isDestructive: true) { tokens.hideAllListed(of: token) },
                               .init(title: "Cancel", icon: "xmark"),
                           ])
            .onAppear { rebuildPage() }
            .onChange(of: page) { _ in rebuildPage() }
            // a lookup that lands while the screen is open fills the amounts in
            .onReceive(tokens.$holdings) { _ in rebuildPage() }
            .task { await loadSpendingList() }
        }
    }

    /// Manage Addresses' list: the saved snapshot at once, then the live one (reused for 20 s).
    private func loadSpendingList() async {
        let owner = walletManager.currentWallet?.publicAddress
        apply(walletManager.cachedSpendingAddressList())
        let live = await walletManager.recentSpendingAddressList()
        guard walletManager.currentWallet?.publicAddress == owner else { return }
        apply(live)
    }

    private func apply(_ entries: [SpendingAddressEntry]) {
        var byIndex = spendingByIndex
        for entry in entries where !entry.isQuantum {
            // the live list leaves `everUsed` false (Manage Addresses fills it in itself), so a
            // "used" the saved list knew is kept: used never goes back
            var merged = entry
            if byIndex[entry.index]?.address == entry.address, byIndex[entry.index]?.everUsed == true {
                merged.everUsed = true
            }
            byIndex[entry.index] = merged
        }
        spendingByIndex = byIndex
        // this list's own flags, never another read's (audit 2026-12-08-6 L20)
        unknownKas = Set(entries.filter { $0.balanceUnknown == true }.map(\.address))
    }

    /// The page's regular addresses (#1 on: #0 is the Chatting Address), derived in one go, with
    /// the token's amount where they hold some.
    private func rebuildPage() {
        let held = Dictionary(tokens.holdings(of: token).compactMap { h in h.spendingIndex.map { ($0, h) } },
                              uniquingKeysWith: { first, _ in first })
        let range = (page * pageSize)..<(page * pageSize + pageSize)
        let derived = walletManager.spendingAddresses(inRange: range)
        pageRows = range.compactMap { index in
            if let holding = held[index] { return holding }
            guard let address = derived[index] else { return nil }
            return TokenHolding(spendingIndex: index, address: address, units: 0, coins: 0)
        }
    }

    /// Bottom pager: "#start - #end" with arrows; the right arrow never runs out.
    private var pagerBar: some View {
        HStack {
            Button {
                page = max(0, page - 1)
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.headline)
                    .frame(width: 44, height: 36)
            }
            .accessibilityLabel(Text("Previous"))
            .disabled(page == 0)
            Spacer()
            Text(verbatim: "#\(page == 0 ? 0 : WalletManager.addressNumber(forIndex: page * pageSize)) - #\(WalletManager.addressNumber(forIndex: page * pageSize + pageSize - 1))")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
            Spacer()
            Button {
                page += 1
            } label: {
                Image(systemName: "chevron.forward")
                    .font(.headline)
                    .frame(width: 44, height: 36)
            }
            .accessibilityLabel(Text("Next"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.thinMaterial)
    }

    /// #0: always on Manage kUSDT, so it's checked, dimmed, and a tap does nothing.
    private func chattingRow(_ wallet: Wallet) -> some View {
        let units = tokens.holdings(of: token).first(where: \.isChatting)?.units ?? 0
        return HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.scaled(size: 20))
                .foregroundColor(.accentColor)
                .opacity(0.45)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(verbatim: "#0")
                        .font(.subheadline.weight(.bold))
                        .monospacedDigit()
                    Text(accountWord("Chatting Address"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Text(verbatim: "\(wallet.publicAddress.prefix(16))…\(wallet.publicAddress.suffix(6))")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            // the Chatting Address is always Used
            balanceTags(units: units, used: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isSelected)
        .listRowSeparatorTint(Color.secondary.opacity(0.2))
    }

    private func row(_ holding: TokenHolding) -> some View {
        let listed = tokens.isListed(holding, of: token)
        let index = holding.spendingIndex ?? 0
        let entry = spendingByIndex[index]
        let name = entry?.label?.trimmingCharacters(in: .whitespaces)
        let used = knownUsed(holding, entry: entry)
        // a Button with its state, so VoiceOver reads it as one you can switch (audit 2026-12-01-2 L40)
        return Button {
            Haptics.impact(.light)
            tokens.toggleListed(holding, of: token)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: listed ? "checkmark.circle.fill" : "circle")
                    .font(.scaled(size: 20))
                    .foregroundColor(listed ? .accentColor : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(verbatim: "#\(WalletManager.addressNumber(forIndex: index))")
                            .font(.subheadline.weight(.bold))
                            .monospacedDigit()
                        if let name, !name.isEmpty {
                            Text(verbatim: name)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Text(verbatim: "\(holding.address.prefix(16))…\(holding.address.suffix(6))")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                balanceTags(units: holding.units, used: used ?? usedByAddress[holding.address])
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(listed ? .isSelected : [])
        .listRowSeparatorTint(Color.secondary.opacity(0.2))
        // As Kaspa's list: one history probe for a row nothing else marks used. The List is lazy,
        // so only the rows on screen ask (about a dozen, not the page's 50; audit 2026-12-01-2
        // L10), and a slot not on Manage Addresses' list is asked too: it may have been used
        // from another wallet with the same words, and skipping it left the row blank. Keyed on
        // whether `used` is known too: the saved list can say "used" and the live one, landing
        // a moment later, not, and a probe skipped on the first draw left the row on "…".
        .task(id: "\(holding.address)|\(used == nil)") {
            guard used == nil, usedByAddress[holding.address] == nil else { return }
            if let probed = await ChatService.shared.spendingAddressUsedState(holding.address) {
                usedByAddress[holding.address] = probed
            }
        }
    }

    /// Used when anything K knows says so (the token on it now or before, its coins, Manage
    /// Addresses' used flag or KAS, kUSDT history on this phone); nil when that can't tell.
    private func knownUsed(_ holding: TokenHolding, entry: SpendingAddressEntry?) -> Bool? {
        if holding.units > 0 || holding.coins > 0 { return true }
        // a KAS balance counts only when it's known now, not a stale cached one (K Desktop, D2)
        if let entry, entry.everUsed || (entry.balanceSompi > 0 && !unknownKas.contains(entry.address)) { return true }
        if !tokens.activity(of: token, at: holding).isEmpty { return true }
        return nil
    }

    /// The right side, as Kaspa's list does for KAS but kUSDT only (owner, 2026-12-01): the
    /// address's kUSDT when it holds some (the balance says it's used), else Used (orange) or
    /// Unused. No KAS here. "…" while Used is still being checked (or the check failed), as
    /// Kaspa's list shows it.
    @ViewBuilder
    private func balanceTags(units: UInt64, used: Bool?) -> some View {
        Group {
            if tokens.holdingsKnown, units > 0 {
                Text(verbatim: TokenAmount.amount(units, token: token))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.accentColor)
            } else if let used {
                Text(used ? "Used" : "Unused")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(used ? .orange : .secondary)
            } else {
                Text(verbatim: "…")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .lineLimit(1)
    }
}

// MARK: - One address's page

/// One address holding the token, like a spending address's page in Manage Addresses: its
/// balance, its history of just this token, and Receive and Send at the bottom (from this
/// address). The options button at the top right has Combine Coins (more than one coin) and the
/// explorer.
struct TokenAddressView: View {
    let token: WalletToken
    let holding: TokenHolding
    @ObservedObject private var tokens = TokenWallet.shared
    @EnvironmentObject private var settingsViewModel: SettingsViewModel

    /// The options at the top right (`PanelMenuOverlay` draws them). Held, not observed.
    @State private var optionsMenu = PanelMenu()
    @State private var showCombine = false

    /// The address as it is now (its amount changes after a send).
    private var current: TokenHolding {
        tokens.holdings(of: token).first(where: { $0.id == holding.id }) ?? holding
    }

    var body: some View {
        let rows = tokens.activity(of: token, at: holding)
        VStack(spacing: 0) {
            // the same card as a Kaspa address's page
            // the full address under the name, as a Kaspa address's page
            AddressBalanceCard(
                label: holding.label,
                address: holding.address,
                amount: TokenAmount.amount(current.units, token: token),
                detail: String(format: AppLocalization.string("%@ held with it"),
                               KaspaUnit.amount(UInt64(current.coins) * token.kasPerCoinSompi))
            ) {
                EmptyView()
            }

            Text(verbatim: String(format: AppLocalization.string("%@ History"), token.symbol))
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 6)

            if rows.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    // Trestly's API keeps no history: this phone keeps what it sees from now on
                    Text(verbatim: String(format: AppLocalization.string("No %@ activity yet."), token.symbol))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Text("Sends, receives and combines on this phone show here from now on.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // the same list as a Kaspa address's transactions (Manage Addresses)
                List {
                    ForEach(rows) { row in
                        TokenActivityRow(token: token, row: row)
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle(Text(verbatim: holding.label))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                AddressOptionsButton(menu: optionsMenu) { optionItems }
            }
        }
        // Send and Receive are on Manage kUSDT's card (owner, 2026-11-26)
        .overlay { PanelMenuOverlay(menu: optionsMenu) }
        // a route elsewhere closes these (audit 2026-12-08-4 M7)
        .closesOnRoute { showCombine = false }
        .sheet(isPresented: $showCombine) {
            TokenCombineView(token: token, holding: current)
        }
    }

    private var optionItems: [FloatingActionMenu.Item] {
        var items: [FloatingActionMenu.Item] = []
        if current.coins > 1 {
            items.append(.init(title: "Combine Coins", hint: "Merges its coins into one and gives the extra KAS back.",
                               icon: "arrow.triangle.merge", showsHint: true) { showCombine = true })
        }
        return items + AddressOptions.explorer(settingsViewModel.settings.kaspaExplorer.addressURL(for: holding.address))
    }
}

// MARK: - What the token is

/// The "Bridged by Trestly" pill's sheet: the details about the token and who stands behind it.
struct TokenAboutSheet: View {
    let token: WalletToken
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                TokenAboutCard(token: token)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
            }
            .navigationTitle(Text(verbatim: String(format: AppLocalization.string("About %@"), token.symbol)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// "Bridged by Trestly": what the token is, the not-audited warning, the KAS each coin holds,
/// and a link to the vault. No link into Trestly's site: that's K's.
struct TokenAboutCard: View {
    let token: WalletToken

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "building.columns")
                    .foregroundColor(.accentColor)
                Text(verbatim: String(format: AppLocalization.string("Bridged by %@"), token.issuer))
                    .font(.headline)
            }
            Text("kUSDT is USDT from Ethereum and BNB Chain, held 1:1 in Trestly's vault and issued as a token on Kaspa. It isn't issued by Tether, and only Trestly can turn it back into USDT.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                Text("Not independently audited yet. Hold only what you can afford to lose.")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.orange.opacity(0.12)))
            Text("Every kUSDT coin holds 1.5 KAS. It goes along with the kUSDT when you send it.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                linkPill("View the Vault", systemImage: "checkmark.seal", url: token.backingURL)
                Spacer(minLength: 0)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 18))
    }

    private func linkPill(_ title: LocalizedStringKey, systemImage: String, url: URL) -> some View {
        Link(destination: url) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.accentColor)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.accentColor.opacity(0.15)))
        }
    }
}

// MARK: - Trestly, inside KaChat (from KaPay, 2026-11-21)

/// The address Trestly's site works with while it's open.
struct TrestlyTarget: Identifiable, Equatable {
    let label: String
    let address: String
    /// nil: the Chatting Address; else the regular spending slot, whose key signs the site's trades.
    let spendingIndex: Int?
    /// The token on it, shown on its row in the address picker (`TrestlyConnectSheet`).
    var units: UInt64 = 0
    var id: String { address }

    @MainActor init(holding: TokenHolding) {
        label = holding.label
        address = holding.address
        spendingIndex = holding.spendingIndex
        units = holding.units
    }

    init(label: String, address: String, spendingIndex: Int?, units: UInt64 = 0) {
        self.label = label
        self.address = address
        self.spendingIndex = spendingIndex
        self.units = units
    }
}

/// Swap Stablecoins' kUSDT (`BuyStablecoinsSheet`, the only way in): which address the site works
/// with (the Chatting Address, every address holding the token, regular addresses holding KAS,
/// or a fresh one), then the site itself inside K.
struct TrestlyConnectSheet: View {
    let token: WalletToken
    /// Kaspa Hub's Trestly itself, not a sheet (owner, 2026-12-30): Cancel, and Done on the site, go back to Kaspa Hub.
    var isSection = false
    /// The no-Hub cover's close (`MainTabView.sectionWithoutHub`), which has a Close of its own; nil in Kaspa Hub.
    var onClose: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var walletManager: WalletManager
    @ObservedObject private var tokens = TokenWallet.shared
    @State private var pickedID: String?
    @State private var fresh: (index: Int, address: String)?
    @State private var openTarget: TrestlyTarget?
    /// Each spending address's KAS (Manage Addresses' list), shown under its kUSDT; nil until read.
    @State private var kasByAddress: [String: UInt64]?
    @State private var kasUnknown: Set<String> = []
    /// Regular spending addresses holding KAS (hidden ones too), offered beside those holding kUSDT
    /// (owner's call, 2026-11-20: every address with a balance of either). Never a quantum one:
    /// Trestly's code trades only from plain Schnorr addresses.
    @State private var kasAddresses: [SpendingAddressEntry] = []

    /// An address's KAS: the wallet's own balance for the Chatting Address, the spending list's
    /// for the rest (a fresh address has none yet).
    private func kasBalance(_ address: String) -> UInt64? {
        if let wallet = walletManager.currentWallet, wallet.publicAddress == address {
            return wallet.balanceSompi
        }
        guard let kasByAddress else { return nil }
        // a balance the read couldn't get is unknown, never 0 (audit 2026-12-08-6 L20)
        return kasByAddress[address] ?? (kasUnknown.contains(address) ? nil : 0)
    }

    private var choices: [TrestlyTarget] {
        var list: [TrestlyTarget] = []
        let held = tokens.holdings(of: token)
        if let chatting = walletManager.currentWallet?.publicAddress {
            list.append(TrestlyTarget(label: AppLocalization.string("Chatting Address"), address: chatting, spendingIndex: nil,
                                      units: held.first(where: \.isChatting)?.units ?? 0))
        }
        for holding in held where !holding.isChatting {
            list.append(TrestlyTarget(holding: holding))
        }
        // and every regular address holding KAS, in address order
        for entry in kasAddresses where !list.contains(where: { $0.address == entry.address }) {
            list.append(TrestlyTarget(label: entry.displayLabel, address: entry.address, spendingIndex: entry.index))
        }
        // one row per address: a fresh one that somehow matched a listed address isn't offered twice
        if let fresh, !list.contains(where: { $0.address == fresh.address }) {
            list.append(TrestlyTarget(label: AppLocalization.string("Fresh Address"), address: fresh.address, spendingIndex: fresh.index))
        }
        return list
    }

    private var picked: TrestlyTarget? { choices.first(where: { $0.id == pickedID }) }

    private func close() {
        if let onClose { onClose() } else if isSection { HubRouter.shared.close() } else { dismiss() }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SendStepQuestion(text: "Which address should Trestly use?")
                    Text("Everything you do on Trestly's site, swapping or adding to the pool, happens on this address. Only it is shown to the site.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(choices) { choice in
                        choiceRow(choice)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .navigationTitle("Open Trestly")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if onClose == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { close() }
                    }
                }
                if isSection {
                    ToolbarItem(placement: .principal) { BalanceToolbarLabel() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    guard let picked else { return }
                    if picked.address == fresh?.address, let fresh {
                        Task { await TokenWallet.shared.revealFreshReceiveAddress(fresh.index) }
                    }
                    openTarget = picked
                } label: {
                    Text("Open Trestly")
                        .font(.headline)
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 56)
                        .background(Capsule().fill(Color.accentColor.opacity(picked == nil ? 0.4 : 1)))
                }
                .buttonStyle(.plain)
                .disabled(picked == nil)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
        .onAppear {
            if fresh == nil { fresh = TokenWallet.shared.freshReceiveAddress(for: .trestlyOpen) }
        }
        // found used on chain while shown: the next one instead (audit 2026-12-08-2 L13)
        .onReceive(NotificationCenter.default.publisher(for: .freshSlotPassedOver)) { note in
            guard openTarget == nil,
                  note.userInfo?["purpose"] as? String == WalletManager.FreshSlotPurpose.trestlyOpen.rawValue,
                  note.userInfo?["index"] as? Int == fresh?.index else { return }
            fresh = TokenWallet.shared.freshReceiveAddress(for: .trestlyOpen)
        }
        .onDisappear {
            // the fresh address wasn't the one opened: other screens may give it out (audit 2026-11-29)
            if openTarget?.address != fresh?.address || fresh == nil {
                TokenWallet.shared.releaseFreshReceiveAddress(for: .trestlyOpen)
            }
        }
        .task {
            let entries = await walletManager.getSpendingAddressList()
            kasUnknown = Set(entries.filter { $0.balanceUnknown == true }.map(\.address))
            kasByAddress = Dictionary(entries.filter { $0.balanceUnknown != true }.map { ($0.address, $0.balanceSompi) },
                                      uniquingKeysWith: { first, _ in first })
            kasAddresses = entries.filter { !$0.isQuantum && $0.balanceSompi > 0 }.sorted { $0.index < $1.index }
        }
        .fullScreenCover(item: $openTarget) { target in
            TrestlyBrowserView(target: target)
        }
        .onReceive(NotificationCenter.default.publisher(for: .trestlyDone)) { _ in close() }
        // a sheet goes with the screen that opened it
        .closesOnRoute { if isSection { openTarget = nil } }
    }

    private func choiceRow(_ choice: TrestlyTarget) -> some View {
        let selected = pickedID == choice.id
        let isChatting = choice.address == walletManager.currentWallet?.publicAddress
        return Button {
            Haptics.impact(.light)
            pickedID = choice.id
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(selected ? .accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: choice.label)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                        Image(systemName: isChatting ? "person.crop.circle.fill" : "eye.slash.fill")
                            .font(.caption2)
                            .foregroundColor(isChatting ? .orange : .green)
                    }
                    Text(verbatim: choice.address)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                // both balances: the kUSDT to trade, and the KAS to swap or pay the fee with
                let kas = kasBalance(choice.address)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(verbatim: TokenAmount.amount(choice.units, token: token))
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(choice.units > 0 ? .primary : .secondary)
                    // unknown: "--", as every unknown balance (audit 2026-12-01-2 L41)
                    Text(verbatim: kas.map { KaspaUnit.amount($0) } ?? "--")
                        .font(.caption.weight(.semibold))
                        .foregroundColor((kas ?? 0) > 0 ? .primary : .secondary)
                }
                .monospacedDigit()
                .lineLimit(1)
                .layoutPriority(1)
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.regularMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(selected ? Color.accentColor : KPalette.hairline, lineWidth: selected ? 1.5 : 0.8)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
    }
}

/// Trestly's site inside K, full screen, working with one address: Done, the site, and a
/// strip saying which address it's connected to.
///
/// The page gets K's wallet provider (`TrestlyProvider`, kusdt-open SPEC section 14) for `target`
/// only: it connects, reads the network and that address's balances, and swaps or moves liquidity
/// through Trestly's own code after K's Approve. Send and redeem are answered 4200. The page
/// can't leave Trestly's site (`TrestlyWebView.Coordinator`).
struct TrestlyBrowserView: View {
    let target: TrestlyTarget
    @Environment(\.dismiss) private var dismiss
    @State private var isLoading = true
    @StateObject private var reloader = WebPageReloader()
    /// The page's wallet provider, kept for as long as the browser is open; its `approval` is the
    /// trade waiting for an answer.
    @StateObject private var provider: TrestlyProvider

    init(target: TrestlyTarget) {
        self.target = target
        _provider = StateObject(wrappedValue: TrestlyProvider(target: target, siteURL: Self.siteURL))
    }

    /// Settings > Advanced > Connection Settings > Trestly (this network's own by default).
    static var siteURL: URL {
        URL(string: AppSettings.load().trestlySiteURL) ?? URL(string: AppSettings.defaultTrestlySiteURL(for: .mainnet))!
    }

    /// Where the site opens: its Swap page (KAS ⇄ kUSDT), what most people come for first (owner's
    /// call, 2026-11-19). The site's menu has Bridge, Swap, Pool, Portfolio, Reserves and Activity.
    static var startURL: URL { siteURL.appendingPathComponent("swap") }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button("Done") {
                    dismiss()
                    // straight back to the Wallet tab, not the screen Trestly was opened from
                    NotificationCenter.default.post(name: .trestlyDone, object: nil)
                }
                    .font(.headline)
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                    Text(verbatim: Self.siteURL.host ?? "trestly.io")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundColor(.secondary)
                Spacer(minLength: 0)
                WebPageRefreshButton(isLoading: isLoading, tint: .accentColor) { reloader.reload() }
                    .frame(width: 44)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)

            HStack(spacing: 8) {
                Image(systemName: "link")
                    .font(.caption.weight(.bold))
                    .foregroundColor(.accentColor)
                Text(verbatim: String(format: AppLocalization.string("Connected: %@"), target.label))
                    .font(.caption.weight(.semibold))
                Text(verbatim: "\(target.address.prefix(14))...\(target.address.suffix(6))")
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.accentColor.opacity(0.12))

            TrestlyWebView(url: Self.startURL, provider: provider, reloader: reloader, isLoading: $isLoading)
                // the web view moves its own page for the keyboard; SwiftUI shrinking it as well made
                // the page jump on every tap in Stripe's card and code fields, so Paste, AutoFill and
                // a texted code couldn't land (owner, 2026-11-26)
                .ignoresSafeArea(.keyboard, edges: .bottom)
        }
        .background(Color(.systemBackground))
        // a completed swap, over the page (`TrestlyProvider.announceSwap`)
        .toast(message: provider.banner)
        .sheet(item: $provider.approval) { request in
            TrestlyApprovalSheet(request: request) { approved in
                provider.approval = nil
                request.respond(approved)
            }
            .interactiveDismissDisabled(false)
            .onDisappear { request.respond(false) }
        }
        // Done or any other way out: a sheet still up is declined and the page can't ask again
        .onDisappear { provider.close() }
    }
}

/// The page itself: a `WKWebView` with its own data store (nothing shared with the app) and K's
/// wallet provider (`TrestlyProvider`) for `target`, on the Trestly site only. Buy Kaspa's page
/// also gets K's Ethereum side (`CardBuyEthereumProvider`).
struct TrestlyWebView: UIViewRepresentable {
    let url: URL
    let provider: TrestlyProvider
    var ethereum: CardBuyEthereumProvider? = nil
    /// The header's refresh button.
    var reloader: WebPageReloader? = nil
    @Binding var isLoading: Bool

    func makeCoordinator() -> Coordinator { Coordinator(isLoading: $isLoading, siteURL: url) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // Stripe's identity check (Buy Kaspa) shows the camera in the page, not full screen
        configuration.allowsInlineMediaPlayback = true
        provider.install(in: configuration)
        ethereum?.install(in: configuration)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        reloader?.webView = view
        reloader?.startURL = url
        context.coordinator.keepOffCardPurchase(view)
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        @Binding var isLoading: Bool
        private var addressWatch: NSKeyValueObservation?
        /// The only origin the page may be: the bar above it says this site, and the wallet
        /// provider answers only here.
        let host: String
        let port: Int
        init(isLoading: Binding<Bool>, siteURL: URL) {
            _isLoading = isLoading
            host = siteURL.host?.lowercased() ?? ""
            port = siteURL.port ?? 443
        }

        private func isTrestly(_ url: URL?) -> Bool {
            guard let url, url.scheme == "https", url.host?.lowercased() == host else { return false }
            return (url.port ?? 443) == port
        }

        /// Trestly's card purchase, which K shows only where it offers card buying.
        private func isRefusedCardPurchase(_ url: URL?) -> Bool {
            // at the top of the site, or under a language ("/de/buy")
            guard isTrestly(url), let parts = url?.path.lowercased().split(separator: "/"),
                  let page = parts.first?.count == 2 ? parts.dropFirst().first : parts.first,
                  page == "buy" || page.hasPrefix("buy-api") else { return false }
            return !MainActor.assumeIsolated { ExchangeAvailability.allows(.cardBuy) }
        }

        /// The site moves between its own pages with `history.pushState`, which never asks `decidePolicyFor`: its address is
        /// watched too, and the page goes back (audit 2026-12-28 M4).
        func keepOffCardPurchase(_ view: WKWebView) {
            addressWatch = view.observe(\.url, options: [.new]) { [weak self] view, _ in
                guard let self, self.isRefusedCardPurchase(view.url) else { return }
                view.stopLoading()
                if let back = view.backForwardList.backItem, !self.isRefusedCardPurchase(back.url) {
                    view.goBack()
                } else if let home = URL(string: "https://\(self.host):\(self.port)/") {
                    view.load(URLRequest(url: home))
                }
            }
        }

        /// The page stays on Trestly's site (audit, 2026-11-20): a link or redirect anywhere else
        /// would show another site under the "trestly.io" bar, inside the wallet. A link the user
        /// tapped opens in Safari instead; anything else off the site is stopped. Frames inside the
        /// page may load (they can't reach the wallet provider).
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let url = navigationAction.request.url
            let mainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            // Trestly's card purchase only where K offers card buying (nowhere since 3.1.5(iii), audit 2026-12-19): the
            // site linking to it doesn't bring it into K
            if mainFrame, isRefusedCardPurchase(url) {
                decisionHandler(.cancel)
                return
            }
            if !mainFrame || isTrestly(url) || url?.scheme == "about" {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
            if navigationAction.navigationType == .linkActivated, let url, url.scheme == "https" {
                // a kasshi.io link opens Kasshi in K (audit 2026-12-10-7 Links)
                if !MainActor.assumeIsolated({ KasshiRoute.open(url) }) { UIApplication.shared.open(url) }
            }
        }

        /// A link meant for a new window: Trestly's own pages load here, others open in Safari.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url {
                if isTrestly(url) {
                    webView.load(URLRequest(url: url))
                } else if url.scheme == "https" {
                    // a kasshi.io link opens Kasshi in K (audit 2026-12-10-7 Links)
                    if !MainActor.assumeIsolated({ KasshiRoute.open(url) }) { UIApplication.shared.open(url) }
                }
            }
            return nil
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { isLoading = true }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoading = false
            WebPageFailureView.hide(in: webView)
        }
        // A failed page says so, with Try Again, not left blank (audit 2026-12-10-3 L13).
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            isLoading = false
            WebPageFailureView.show(in: webView, error: error, url: webView.url)
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            isLoading = false
            WebPageFailureView.show(in: webView, error: error, url: webView.url)
        }

        // The page's own alert(), confirm() and prompt() (audit 2026-12-10-3 L13).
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

extension Notification.Name {
    /// Trestly's site closed (Done): back to the Wallet tab, not the screen it was opened from.
    static let trestlyDone = Notification.Name("trestlyDone")
}
