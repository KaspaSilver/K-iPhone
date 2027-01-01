import Combine
import P256K
import SwiftUI
import UIKit

// The Explorer tab (Kaspa Hub): search, the network live, the newest blocks and transactions, and a
// page for every transaction, block and address, all from kaspa.stream's API (`ExplorerAPI`,
// owner 2026-11-25). K Activity and the fee totals aren't in that API: they stay demo data and say so.

// MARK: - Explorer home

/// True where the Explorer's live pieces (the BlockDAG card, the live dot, the DAA counter, the
/// rows' ages) must stand still: the Explorer isn't showing, its Hub section is hidden or the app
/// isn't active (audit 2026-11-25 B2, E3).
private struct ExplorerPausedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var explorerPaused: Bool {
        get { self[ExplorerPausedKey.self] }
        set { self[ExplorerPausedKey.self] = newValue }
    }
}

struct ExplorerView: View {
    @ObservedObject private var walletManager = WalletManager.shared
    /// Not observed here: it publishes with every block, and the whole home redrew each second.
    /// `ExplorerStatsObserver` and `ExplorerFeedObserver` watch it for the parts that change
    /// (smoothness audit L9).
    private var live: ExplorerLive { ExplorerLive.shared }
    @ObservedObject private var kStats = ExplorerKStats.shared
    @State private var searching = false
    /// What the text typed so far matches, looked up as you type.
    @State private var typedMatch: TypedMatch = .none
    enum TypedMatch: Equatable {
        case none, lookingUp
        case username(name: String, address: String)
        case noUsername(String)
        /// A valid address, with its .kachat name and balance once known.
        case address(String, name: String?, balance: UInt64?)
        case notAnAddress
        case transaction(String, kind: ExplorerTxKind)
        case block(String)
        case notFound
        /// kaspa.stream couldn't be asked, so it isn't known whether the id exists.
        case unreachable
        /// A 64-character id: asked about only on Search or a tap, never as you type, since it
        /// could be a pasted private key (audit 2026-11-27 L5).
        case idToLookUp(String)
        /// One of this wallet's own private keys: never sent anywhere.
        case privateKey
    }
    @State private var path: [ExplorerRoute] = []
    @State private var query = ""
    @State private var recentSearches: [String] = []
    @State private var notFound = false
    @State private var page: Page = .blocks
    /// The K activity card's window (its cycle button).
    @State private var kPeriod: ExplorerKPeriod = .day
    /// The Network Activity card's.
    @State private var networkPeriod: ExplorerKPeriod = .day
    /// On screen with its Hub section showing (`onScreenPresence`).
    @State private var onScreen = false
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var searchFocused: Bool

    enum Page: Hashable { case blocks, transactions, kActivity }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 16) {
                    searchBar
                    ExplorerStatsObserver { _, failed in
                        if failed {
                            Label("kaspa.stream can't be reached right now.", systemImage: "wifi.exclamationmark")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                    if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                        liveResults
                    } else if searchFocused {
                        suggestions
                    } else {
                        ExplorerStatsObserver { stats, _ in
                            Group {
                                liveCard
                                statsGrid
                            }
                            .redacted(reason: stats == nil ? .placeholder : [])
                        }
                        PageCycleBar(
                            tabs: [(tab: Page.blocks, title: "Blocks"),
                                   (tab: Page.transactions, title: "Transactions"),
                                   (tab: Page.kActivity, title: "K Activity")],
                            selection: $page
                        )
                        ExplorerFeedObserver { latestList }
                        Text("Live blocks from K's node · data from kaspa.stream")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.top, 4)
                    }
                }
                .padding(.bottom, 28)
                .animation(.easeInOut(duration: 0.2), value: searchFocused)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Explorer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { BalanceToolbarLabel() }
            }
            .navigationDestination(for: ExplorerRoute.self) { route in
                // its route as its identity: a link that swaps the page on top for another
                // address kept the old page's loaded data (2026-11-30)
                ExplorerPage(route: route)
                    .id(route)
            }
            // the app's panel, never a system alert (audit 2026-12-10-6 UI4)
            .panelNotice("Nothing Found", Binding(
                get: { notFound ? "Search for an address, a transaction or block ID, or a .kachat username." : nil },
                set: { if $0 == nil { notFound = false } }
            ))
            .onHubSectionLeft { notFound = false }
            .onChange(of: scenePhase) { _ in updateLive() }
            // a K Explorer link (`ExplorerDeepLink`): its transaction or address
            .onAppear { takeDeepLink() }
            .onReceive(NotificationCenter.default.publisher(for: .explorerDeepLink)) { _ in takeDeepLink() }
        }
        // the live numbers tick only while the Explorer shows (a hidden Hub section is gone) and the app is active.
        // On the stack, not its root: a page pushed in the Explorer keeps the feed live and its "12s ago" ticking,
        // where it stopped and resubscribed on every push (audit 2026-12-10 L4)
        .onScreenPresence(appear: { onScreen = true; updateLive(); ExplorerAPI.warmMarketCap() },
                          disappear: { onScreen = false; updateLive() })
        .environment(\.explorerPaused, !running)
    }

    /// Only the background stops it: Control Center or the shade (`.inactive`) stopped and resubscribed it each time
    /// (audit 2026-12-10-2 L10).
    private var running: Bool { onScreen && scenePhase != .background }

    /// The page a K Explorer link asked for, on top of the Explorer's home.
    private func takeDeepLink() {
        guard let route = ExplorerDeepLink.pending else { return }
        ExplorerDeepLink.pending = nil
        query = ""
        searchFocused = false
        path = [route]
    }

    private func updateLive() {
        if running { live.start() } else { live.stop() }
    }

    // MARK: Search

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
            TextField("Search Kaspa", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit { runSearch(query) }
            if searching {
                ProgressView()
            } else if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .accessibilityLabel(Text("Clear"))
            } else {
                Button {
                    if let pasted = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !pasted.isEmpty {
                        query = pasted
                        runSearch(pasted)
                    }
                } label: {
                    Text("Paste")
                        .font(.subheadline.weight(.semibold))
                }
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
        .padding(.horizontal, 16)
    }

    private var suggestions: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let own = walletManager.currentWallet?.publicAddress {
                ExplorerSectionTitle("Your Account")
                ExplorerCard {
                    Button {
                        open(.address(own))
                    } label: {
                        HStack(spacing: 12) {
                            ExplorerOwnAvatar(size: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(accountWord("Chatting Address"))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.primary)
                                ExplorerMonoText(own, middle: true)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                        }
                        .padding(14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
            }
            if !recentSearches.isEmpty {
                HStack {
                    ExplorerSectionTitle("Recent")
                    Spacer()
                    Button("Clear") { recentSearches = [] }
                        .font(.footnote.weight(.semibold))
                        .padding(.trailing, 20)
                }
                ExplorerCard {
                    ForEach(Array(recentSearches.enumerated()), id: \.offset) { index, item in
                        if index > 0 { Divider().padding(.leading, 46) }
                        Button {
                            query = item
                            runSearch(item)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .foregroundColor(.secondary)
                                    .frame(width: 22)
                                ExplorerMonoText(item, middle: true)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
            Text("Search for an address, a transaction or block ID, or a .kachat username.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .padding(.horizontal, 20)
        }
    }

    /// Results for what's typed, as you type: a .kachat username's address, or the address,
    /// transaction or block id itself.
    private var liveResults: some View {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        return VStack(alignment: .leading, spacing: 10) {
            ExplorerCard {
                switch typedMatch {
                case .username(let name, let address):
                    matchRow(name: name, title: "@\(name)", detail: address, trailing: nil) {
                        openTyped(.address(address))
                    }
                case .address(let address, let name, let balance):
                    matchRow(name: name ?? "K", title: name.map { "@\($0)" } ?? AppLocalization.string("Address"),
                             detail: address, trailing: balance.map { KaspaUnit.amount($0) }) {
                        openTyped(.address(address))
                    }
                case .transaction(let id, let kind):
                    Button { openTyped(.transaction(id)) } label: {
                        HStack(spacing: 12) {
                            ExplorerKindBadge(kind: kind, size: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(kind.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.primary)
                                ExplorerMonoText(id, middle: true)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                        }
                        .padding(14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                case .block(let hash):
                    resultRow(icon: "cube.fill", title: "Block", detail: hash) { openTyped(.block(hash)) }
                case .idToLookUp(let id):
                    resultRow(icon: "magnifyingglass", title: "Look Up This ID", detail: id) {
                        Task { await identifyTyped(id) }
                    }
                case .privateKey:
                    typedNote("That's one of your private keys. K never sends it anywhere: don't share it.")
                case .noUsername(let name):
                    typedNote("No username \(name)")
                case .notAnAddress:
                    typedNote("That isn't a valid Kaspa address.")
                case .notFound:
                    typedNote("No transaction or block with that ID.")
                case .unreachable:
                    typedNote("kaspa.stream can't be reached right now.")
                case .lookingUp, .none:
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Looking up \(text)…")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(14)
                }
            }
            .padding(.horizontal, 16)
            Text("Search for an address, a transaction or block ID, or a .kachat username.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .padding(.horizontal, 20)
        }
        // looked up a moment after typing stops
        .task(id: lower) { await lookUpTyped(text) }
    }

    private func openTyped(_ route: ExplorerRoute) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        recentSearches.removeAll { $0 == text }
        recentSearches.insert(text, at: 0)
        if recentSearches.count > 6 { recentSearches.removeLast() }
        searchFocused = false
        query = ""
        open(route)
    }

    private func typedNote(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundColor(.secondary)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A found address: its picture, name (or "Address"), the address, and its balance.
    private func matchRow(name: String, title: String, detail: String, trailing: String?,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                KNSAvatarView(avatarURLString: nil, fallbackText: name, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                    ExplorerMonoText(detail, middle: true)
                }
                Spacer(minLength: 0)
                if let trailing {
                    Text(verbatim: trailing)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
            }
            .padding(14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func resultRow(icon: String, title: LocalizedStringKey, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 20))
                    .foregroundColor(.accentColor)
                    .frame(width: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                    ExplorerMonoText(detail, middle: true)
                }
                Spacer(minLength: 0)
                if searching { ProgressView() } else {
                    Image(systemName: "chevron.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                }
            }
            .padding(14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Works out what's typed, a moment after typing stops: an address (checked, with its name
    /// and balance), a transaction or block id, or a .kachat username.
    /// A Kaspa address anywhere in pasted text ("send to kaspa:qq…, thanks").
    static func addressIn(_ text: String) -> String? {
        let lower = text.lowercased()
        guard let range = lower.range(of: #"kaspa(test)?:[a-z0-9]{50,70}"#, options: .regularExpression) else { return nil }
        return String(lower[range])
    }

    private func lookUpTyped(_ text: String) async {
        let typed = text.lowercased()
        let lower = Self.addressIn(typed) ?? typed
        guard !lower.isEmpty else { return }
        typedMatch = .lookingUp
        try? await Task.sleep(nanoseconds: 350_000_000)
        guard !Task.isCancelled else { return }
        let match: TypedMatch
        if lower.hasPrefix("kaspa:") || lower.hasPrefix("kaspatest:") {
            guard KaspaAddress.isValid(lower) else { typedMatch = .notAnAddress; return }
            typedMatch = .address(lower, name: KachatLive.identityName(lower), balance: nil)
            async let balance = try? ExplorerAPI.get(ExplorerAPI.BalanceAnswer.self, "/addresses/\(lower)/balance")
            async let identity = KachatNamesRegistry.shared.refreshIdentity(address: lower)
            let name = (await identity)?.label.map(KachatNameLabel.display) ?? KachatLive.identityName(lower)
            match = .address(lower, name: name, balance: (await balance)?.balance)
        } else if lower.count == 64, lower.allSatisfy(\.isHexDigit) {
            // nothing leaves the phone until it's asked for (Search, or the row's tap)
            match = Self.isOwnPrivateKey(lower) ? .privateKey : .idToLookUp(lower)
        } else {
            let found = await NameServicesClient.shared.resolveEverywhere(text).first
            if let found, let address = found.address {
                match = .username(name: found.display, address: address)
            } else {
                match = .noUsername(text)
            }
        }
        guard !Task.isCancelled else { return }
        typedMatch = match
    }

    /// What a 64-character id is (light calls: not the whole transaction or block), once asked.
    private func identifyTyped(_ id: String) async {
        guard !Self.isOwnPrivateKey(id) else { typedMatch = .privateKey; return }
        typedMatch = .lookingUp
        let match: TypedMatch
        do {
            switch try await ExplorerAPI.identify(id) {
            case .transaction(let kind): match = .transaction(id, kind: kind)
            case .block: match = .block(id)
            case .notFound: match = .notFound
            }
        } catch {
            match = .unreachable
        }
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == id else { return }
        typedMatch = match
    }

    /// The chatting key or a listed spending address's key, as hex.
    /// The typed hex as a key, its public key compared with this account's addresses: deriving every address's private
    /// key to compare froze the screen on each paste (audit 2026-12-05 L20). One multiplication, remembered per text.
    static func isOwnPrivateKey(_ hex: String) -> Bool {
        let wanted = hex.lowercased()
        let wallet = WalletManager.shared
        // remembered per account and address count: another account's answer, or one from before an address was added,
        // let a pasted own key through (audit 2026-12-07-2 L25)
        // the account and how far each chain reaches, as `ownAddressSetLowercased` is keyed (audit 2026-12-07-3 L21)
        let context = "\(wallet.currentWallet?.publicAddress.lowercased() ?? "")|\(wallet.maxSpendingAddressIndex)|\(wallet.maxQuantumAddressIndex)"
        if let known = ownKeyMemo, known.hex == wanted, known.context == context { return known.isOwn }
        var isOwn = false
        if let data = Data(hexString: wanted), let key = try? P256K.Schnorr.PrivateKey(dataRepresentation: data) {
            let xonly = Data(key.xonly.bytes)
            // Both addresses the key can have (audit 2026-12-07 M11): regular, and quantum (KIP-22's
            // `<P> OP_CHECKSIG` behind P2SH, as `quantumAddress(at:)` builds it), against every
            // address of the account, not only the balance-filtered cache.
            let candidates = [
                KaspaAddress(hrp: KachatNamesService.addressPrefix, type: .pubKey, payload: xonly).address,
                KachatNamesService.p2shAddress(script: KachatNames.Codec.p2shScript(KachatNames.Codec.p2pkScript(xonly))),
            ].compactMap { $0?.lowercased() }.filter { !$0.isEmpty }
            let own = wallet.ownAddressSetLowercased()
                .union(wallet.cachedSpendingAddressList().map { $0.address.lowercased() })
            isOwn = candidates.contains { own.contains($0) }
        }
        ownKeyMemo = (wanted, context, isOwn)
        return isOwn
    }

    private static var ownKeyMemo: (hex: String, context: String, isOwn: Bool)?

    private func runSearch(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !searching else { return }
        if trimmed.count == 64, trimmed.allSatisfy(\.isHexDigit), Self.isOwnPrivateKey(trimmed) {
            typedMatch = .privateKey
            Haptics.error()
            return
        }
        searching = true
        Task {
            let match = await ExplorerAPI.search(trimmed)
            searching = false
            switch match {
            case .route(let route):
                recentSearches.removeAll { $0 == trimmed }
                recentSearches.insert(trimmed, at: 0)
                if recentSearches.count > 6 { recentSearches.removeLast() }
                searchFocused = false
                query = ""
                open(route)
            case .notFound:
                Haptics.error()
                notFound = true
            }
        }
    }

    private func open(_ route: ExplorerRoute) {
        Haptics.selection()
        searchFocused = false
        path.append(route)
    }

    // MARK: Live network

    /// kaspa.stream's numbers; zeros (drawn as placeholders) until the first answer. The DAA
    /// score runs on in `ExplorerDAAScore`, which alone redraws every second (audit 2026-11-25 E3).
    private var stats: ExplorerNetworkStats { live.stats ?? .empty }

    private var liveCard: some View {
        let stats = stats
        return ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [Color.accentColor.opacity(0.55), Color(red: 0.02, green: 0.16, blue: 0.16)],
                           startPoint: .topTrailing, endPoint: .bottomLeading)
            // 30 fps is plenty for the card; still while the Explorer doesn't show (audit B2)
            BlockDAGAnimationView(highlight: false, paused: !running, minimumInterval: 1.0 / 30)
                .frame(height: 118)
                .opacity(0.55)
            LinearGradient(colors: [Color.black.opacity(0), Color.black.opacity(0.45)],
                           startPoint: .top, endPoint: .bottom)
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        ExplorerLiveDot()
                        Text("Live")
                            .font(.caption.weight(.bold))
                            .textCase(.uppercase)
                    }
                    ExplorerDAAScore()
                    Text("DAA Score")
                        .font(.caption)
                        .opacity(0.8)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    Text(verbatim: String(format: "%.1f", stats.blocksPerSecond))
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text("blocks / second")
                        .font(.caption)
                        .opacity(0.8)
                }
            }
            .foregroundColor(.white)
            .padding(14)
        }
        .frame(height: 118)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 16)
    }

    /// What the Network Fee tile's number is: K's indexer's rolling 24 hours, Kaspalytics' last
    /// full day, or the demo.
    private var feeTileDetail: LocalizedStringKey {
        switch kStats.averageFee?.source {
        case .indexer: return "average, last 24 hours"
        case .kaspalytics: return "average, yesterday"
        default:
            #if DEBUG
            return "demo: not served yet"
            #else
            return "not served yet"
            #endif
        }
    }

    /// The tile's fee: the served average, else the demo's in Debug and "–" in Release (a wallet
    /// doesn't show made-up numbers).
    private func feeTileValue(_ stats: ExplorerNetworkStats) -> String {
        if let served = kStats.averageFee?.sompi {
            return ExplorerChartMetric.networkFees.format(Double(served) / 100_000_000)
        }
        #if DEBUG
        return ExplorerChartMetric.networkFees.format(Double(stats.averageFee24h) / 100_000_000)
        #else
        return "–"
        #endif
    }

    /// K Activity before K's indexer answers: the demo in Debug, "–" in Release.
    private static func kActivityFallback(_ period: ExplorerKPeriod) -> ExplorerKActivity {
        #if DEBUG
        return ExplorerDemo.kActivity(period, at: Date())
        #else
        return ExplorerKActivity(period: period, counts: [:], unavailable: true)
        #endif
    }

    private var statsGrid: some View {
        let stats = stats
        let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
        return VStack(spacing: 12) {
            LazyVGrid(columns: columns, spacing: 12) {
                Button { open(.chart(.hashrate)) } label: {
                    ExplorerStatTile(icon: "bolt.fill", color: .accentColor, title: "Hashrate",
                                     value: ExplorerFormat.hashrate(stats.hashrate),
                                     detail: "whole network", showsChevron: true)
                }
                .buttonStyle(ChatHeaderChipButtonStyle())
                ExplorerStatTile(icon: "tray.full.fill", color: .accentColor, title: "Mempool",
                                 value: ExplorerFormat.grouped(UInt64(max(0, stats.mempoolSize))),
                                 detail: "transactions waiting")
                Button { open(.chart(.networkFees)) } label: {
                    ExplorerStatTile(icon: SystemSymbol.name("gauge.with.dots.needle.33percent", else: "gauge"), color: .accentColor, title: "Network Fee",
                                     value: feeTileValue(stats),
                                     detail: feeTileDetail,
                                     showsChevron: true)
                }
                .buttonStyle(ChatHeaderChipButtonStyle())
                // Market Cap in the KAS Price tile's place: the price's chart is Wallet's (owner, 2026-12-14)
                Button { open(.chart(.marketCap)) } label: {
                    ExplorerStatTile(icon: "chart.bar.fill", color: .accentColor, title: "Market Cap",
                                     value: ExplorerFormat.compactUSD(Double(stats.circulatingSupply) / 100_000_000 * stats.priceUSD),
                                     detail: "US dollars", showsChevron: true)
                }
                .buttonStyle(ChatHeaderChipButtonStyle())
                Button { open(.chart(.blockReward)) } label: {
                    ExplorerStatTile(icon: "hammer.fill", color: .accentColor, title: "Block Reward",
                                     value: ExplorerFormat.rewardKAS(stats.blockReward),
                                     detail: "per block, lower in \(ExplorerFormat.daysUntil(stats.nextRewardDrop, now: Date()))", showsChevron: true)
                }
                .buttonStyle(ChatHeaderChipButtonStyle())
                // and the richest addresses where Market Cap was (owner, 2026-12-14)
                Button { open(.topAddresses) } label: {
                    ExplorerStatTile(icon: "list.number", color: .accentColor, title: "Top Addresses",
                                     value: "1,000",
                                     detail: "holding the most Kaspa", showsChevron: true)
                }
                .buttonStyle(ChatHeaderChipButtonStyle())
            }
            supplyCard(stats)
            // K's indexer's numbers; until they first arrive, the demo (Debug) or "–" (Release)
            let periods = kStats.periods
            let shown = periods.contains(kPeriod) ? kPeriod : (periods.first ?? .day)
            ExplorerKActivityCard(period: $kPeriod, periods: periods,
                                  activity: kStats.activity[shown] ?? Self.kActivityFallback(shown))
            // and the whole network's under it (owner, 2026-12-29)
            ExplorerNetworkActivityCard(period: $networkPeriod, activity: kStats.networkActivity[networkPeriod])
        }
        .padding(.horizontal, 16)
    }

    private func supplyCard(_ stats: ExplorerNetworkStats) -> some View {
        let mined = Double(stats.circulatingSupply) / Double(max(stats.maxSupply, 1))
        return ExplorerCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label {
                        Text("Circulating Supply").foregroundColor(.primary)
                    } icon: {
                        Image(systemName: "circle.hexagongrid.fill").foregroundColor(.accentColor)
                    }
                    .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(verbatim: String(format: "%.2f%%", mined * 100))
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
                ProgressView(value: mined)
                    .tint(.accentColor)
                HStack {
                    Text(verbatim: ExplorerFormat.compactKAS(stats.circulatingSupply))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                    Spacer()
                    Text("of \(ExplorerFormat.compactKAS(stats.maxSupply))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(14)
        }
    }

    // MARK: Latest

    @ViewBuilder
    private var latestList: some View {
        switch page {
        case .blocks:
            ExplorerCard {
                if live.latestBlocks.isEmpty { ExplorerLoadingRow() }
                ForEach(Array(live.latestBlocks.enumerated()), id: \.element.id) { index, block in
                    if index > 0 { Divider().padding(.leading, 62) }
                    Button { open(.block(block.id)) } label: { ExplorerBlockRow(block: block) }
                        .buttonStyle(ExplorerRowStyle())
                }
            }
            .padding(.horizontal, 16)
        case .transactions, .kActivity:
            ExplorerCard {
                let txs = Array((page == .kActivity ? live.latestTransactions.filter { $0.kind.isK } : live.latestTransactions).prefix(25))
                if txs.isEmpty {
                    if page == .kActivity && !live.latestTransactions.isEmpty {
                        Text("No K transactions in the newest blocks yet. They show here as they land.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .padding(16)
                    } else {
                        ExplorerLoadingRow()
                    }
                }
                ForEach(Array(txs.enumerated()), id: \.element.id) { index, tx in
                    if index > 0 { Divider().padding(.leading, 62) }
                    Button { open(.transaction(tx.id)) } label: { ExplorerTransactionRow(tx: tx) }
                        .buttonStyle(ExplorerRowStyle())
                }
            }
            .padding(.horizontal, 16)
        }
    }
}

// MARK: - Pages

/// Each route's page.
struct ExplorerPage: View {
    let route: ExplorerRoute

    var body: some View {
        switch route {
        case .transaction(let id):
            ExplorerLoader(title: "Transaction", load: { try await ExplorerAPI.transaction(id: id) }) {
                ExplorerTransactionView(transaction: $0)
            }
        case .block(let hash):
            ExplorerLoader(title: "Block", load: { try await ExplorerAPI.block(hash: hash) }) {
                ExplorerBlockView(block: $0)
            }
        case .address(let address):
            ExplorerLoader(title: "Address", load: { try await ExplorerAPI.address(address) }) {
                ExplorerAddressView(info: $0)
            }
        case .chart(let metric): ExplorerChartView(metric: metric)
        case .topAddresses:
            ExplorerLoader(title: "Top Addresses", load: { try await ExplorerAPI.topAddresses() }) {
                ExplorerTopAddressesView(list: $0)
            }
        }
    }
}

/// The 1,000 addresses holding the most Kaspa, from kaspa.stream's ranking (owner, 2026-12-14). A tap opens the address.
struct ExplorerTopAddressesView: View {
    let list: ExplorerAPI.TopAddresses

    var body: some View {
        List {
            Section {
                ForEach(list.rows) { row in
                    NavigationLink(value: ExplorerRoute.address(row.address)) {
                        HStack(spacing: 12) {
                            Text(verbatim: "\(row.rank)")
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundColor(.secondary)
                                .frame(minWidth: 36, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: row.address)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(verbatim: "\(ExplorerFormat.grouped(row.kas)) KAS")
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                            }
                        }
                    }
                }
            } footer: {
                if let updated = list.updated {
                    Text(verbatim: "Ranked by kaspa.stream, \(updated.formatted(date: .abbreviated, time: .shortened)).")
                }
            }
        }
        .listStyle(.insetGrouped)
    }
}

/// Loads a page's data from kaspa.stream, with a spinner, and an error and Try Again if it fails.
struct ExplorerLoader<Value, Content: View>: View {
    let title: LocalizedStringKey
    let load: () async throws -> Value
    @ViewBuilder let content: (Value) -> Content
    @State private var value: Value?
    @State private var failure: String?

    var body: some View {
        Group {
            if let value {
                content(value)
            } else if let failure {
                VStack(spacing: 14) {
                    Image(systemName: SystemSymbol.name("exclamationmark.magnifyingglass", else: "magnifyingglass"))
                        .font(.system(size: 38))
                        .foregroundColor(.accentColor)
                    Text(failure)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Try Again") { Task { await run() } }
                        .buttonStyle(.borderedProminent)
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task { if value == nil { await run() } }
    }

    private func run() async {
        failure = nil
        do {
            value = try await load()
        } catch {
            // a sentence, translated, never the raw error (audit 2026-12-10-5 L6)
            failure = UserFacingError.message(for: error)
        }
    }
}

/// A list still waiting for its first answer.
struct ExplorerLoadingRow: View {
    var body: some View {
        HStack {
            Spacer()
            ProgressView()
            Spacer()
        }
        .padding(20)
    }
}

// MARK: Transaction

struct ExplorerTransactionView: View {
    let transaction: ExplorerTransaction
    @State private var toast: String?
    @State private var showPayload = false
    /// The payload shown as text, when it reads as text (owner, 2026-12-14).
    @State private var payloadDecoded = false
    /// Read in `body` so the USD line redraws when a price lands (`ExplorerPriceRedraw`).
    @State private var priceStamp = 0
    private var own: String? { WalletManager.shared.currentWallet?.publicAddress }

    var body: some View {
        let tx = transaction
        let _ = priceStamp
        ScrollView {
            VStack(spacing: 16) {
                hero(tx)
                whatItIs(tx)
                details(tx)
                if !tx.inputs.isEmpty {
                    ioCard(title: "From", items: tx.inputs)
                }
                ioCard(title: "To", items: tx.outputs, marksChange: true)
                if !tx.payloadHex.isEmpty { payloadCard(tx) }
            }
            .padding(.bottom, 28)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Transaction")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                ShareLink(item: tx.id) { Image(systemName: "square.and.arrow.up") }
            }
        }
        .toast(message: toast)
        .modifier(ExplorerPriceRedraw(stamp: $priceStamp))
    }

    private func hero(_ tx: ExplorerTransaction) -> some View {
        VStack(spacing: 8) {
            ExplorerKindBadge(kind: tx.kind, size: 58)
            Text(tx.kind.title)
                .font(.headline)
            Text(verbatim: ExplorerFormat.amountLine(tx))
                .font(.system(size: 32, weight: .heavy, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            if tx.tokenUnits == nil, let moved = tx.movedAmount {
                Text(verbatim: ExplorerFormat.usd(moved))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            ExplorerStatusPill(confirmations: tx.confirmations, inMempool: tx.isInMempool, accepted: tx.isAccepted)
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.top, 6)
    }

    private func whatItIs(_ tx: ExplorerTransaction) -> some View {
        ExplorerCard {
            VStack(alignment: .leading, spacing: 10) {
                Label {
                    Text(tx.kind.explanation)
                        .font(.subheadline)
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(tx.kind.color)
                }
                if tx.isNotAccepted {
                    Label {
                        Text(tx.kind == .coinbase
                             ? "Not accepted, so it paid nothing. Every block that merges a found block carries a reward for it; only one of them is accepted."
                             : "Not accepted by the network, so it moved nothing.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "xmark.seal.fill")
                            .foregroundColor(.secondary)
                    }
                }
                if let decoded = tx.decoded {
                    Text(verbatim: decoded)
                        .font(tx.kind == .kapost ? .body : .system(.body, design: .monospaced))
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tx.kind.color.opacity(0.12)))
                }
            }
            .padding(14)
        }
        .padding(.horizontal, 16)
    }

    private func details(_ tx: ExplorerTransaction) -> some View {
        ExplorerCard {
            ExplorerDetailRow(title: "Transaction ID") {
                ExplorerCopyValue(tx.id) { copied() }
            }
            Divider().padding(.leading, 14)
            if let block = tx.blockHash {
                NavigationLink(value: ExplorerRoute.block(block)) {
                    ExplorerDetailRow(title: "Block", chevron: true) { ExplorerMonoText(block, middle: true) }
                }
                .buttonStyle(ExplorerRowStyle())
                Divider().padding(.leading, 14)
            }
            ExplorerDetailRow(title: "Time") {
                Text(tx.time, format: .dateTime.day().month().year().hour().minute().second())
                    .font(.subheadline)
            }
            Divider().padding(.leading, 14)
            ExplorerDetailRow(title: "Network Fee") {
                Text(verbatim: tx.fee.map { KaspaUnit.amount($0) } ?? "–").font(.subheadline).monospacedDigit()
            }
            Divider().padding(.leading, 14)
            ExplorerDetailRow(title: "Mass") {
                Text(verbatim: ExplorerFormat.grouped(tx.mass)).font(.subheadline).monospacedDigit()
            }
        }
        .padding(.horizontal, 16)
    }

    private func ioCard(title: LocalizedStringKey, items: [ExplorerIO], marksChange: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ExplorerSectionTitle(title)
            ExplorerCard(lazy: true) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, io in
                    if index > 0 { Divider().padding(.leading, 60) }
                    if io.address.isEmpty {
                        // not known (read off the node) or no address (a script): nothing to open
                        ExplorerUnknownIORow(label: marksChange ? "Output #\(io.index)" : "Input #\(io.index)",
                                             amount: marksChange ? io.amount : nil)
                    } else {
                        NavigationLink(value: ExplorerRoute.address(io.address)) {
                            ExplorerAddressRow(address: io.address, amount: io.amount,
                                               isYou: io.address.lowercased() == own?.lowercased(),
                                               isChange: marksChange && io.index > 0 && io.address == transaction.inputs.first?.address)
                        }
                        .buttonStyle(ExplorerRowStyle())
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func payloadCard(_ tx: ExplorerTransaction) -> some View {
        ExplorerCard {
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showPayload.toggle() }
                } label: {
                    HStack {
                        Text("Payload")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                        Text("\(tx.payloadHex.count / 2) bytes")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.secondary)
                            .rotationEffect(.degrees(showPayload ? 180 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showPayload {
                    let decoded = ExplorerFormat.payloadText(tx.payloadHex)
                    let showsText = payloadDecoded && decoded != nil
                    Text(verbatim: showsText ? (decoded ?? "") : tx.payloadHex)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(showsText ? .primary : .secondary)
                        .textSelection(.enabled)
                    HStack(spacing: 20) {
                        Button {
                            UIPasteboard.general.string = showsText ? decoded : tx.payloadHex
                            copied()
                        } label: {
                            Label(showsText ? "Copy Text" : "Copy Payload", systemImage: "doc.on.doc")
                                .font(.footnote.weight(.semibold))
                        }
                        // the bytes as text, when they are text (a K message is sealed: only its prefix reads)
                        if decoded != nil {
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) { payloadDecoded.toggle() }
                            } label: {
                                Label(payloadDecoded ? "Show Hex" : "Decode",
                                      systemImage: payloadDecoded ? "number" : "text.alignleft")
                                    .font(.footnote.weight(.semibold))
                            }
                        }
                    }
                }
            }
            .padding(14)
        }
        .padding(.horizontal, 16)
    }

    private func copied() {
        Haptics.success()
        toast = AppLocalization.string("Copied")
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            toast = nil
        }
    }
}

// MARK: Block

struct ExplorerBlockView: View {
    let block: ExplorerBlock
    @State private var toast: String?
    @State private var page: Page = .transactions

    enum Page: Hashable { case transactions, parents, children }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                hero
                details
                PageCycleBar(
                    tabs: [(tab: Page.transactions, title: AppLocalization.string("Transactions") + " · \(block.transactionIds.count)"),
                           (tab: Page.parents, title: AppLocalization.string("Parents") + " · \(block.parents.count)"),
                           (tab: Page.children, title: AppLocalization.string("Children") + " · \(block.children.count)")],
                    selection: $page
                )
                list
            }
            .padding(.bottom, 28)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Block")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                ShareLink(item: block.id) { Image(systemName: "square.and.arrow.up") }
            }
        }
        .toast(message: toast)
    }

    private var hero: some View {
        VStack(spacing: 8) {
            Image(systemName: "cube.transparent.fill")
                .font(.system(size: 26, weight: .semibold))
                // black on the accent, in Light and Dark (audit 2026-12-10-6 UI3)
                .foregroundColor(.black)
                .frame(width: 58, height: 58)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.accentColor))
            Text(verbatim: ExplorerFormat.grouped(block.blueScore))
                .font(.system(size: 30, weight: .heavy, design: .rounded))
                .monospacedDigit()
            Text("Blue Score")
                .font(.subheadline)
                .foregroundColor(.secondary)
            HStack(spacing: 8) {
                ExplorerPill(text: block.isChainBlock ? "Chain Block" : "Merged Block",
                             icon: block.isChainBlock ? "link" : "arrow.triangle.merge",
                             color: block.isChainBlock ? .accentColor : .secondary)
                ExplorerPill(text: ExplorerFormat.ago(block.time, now: Date()), icon: "clock", color: .secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
    }

    private var details: some View {
        ExplorerCard {
            ExplorerDetailRow(title: "Block Hash") {
                ExplorerCopyValue(block.id) { copied() }
            }
            Divider().padding(.leading, 14)
            ExplorerDetailRow(title: "DAA Score") {
                Text(verbatim: ExplorerFormat.grouped(block.daaScore)).font(.subheadline).monospacedDigit()
            }
            Divider().padding(.leading, 14)
            ExplorerDetailRow(title: "Time") {
                Text(block.time, format: .dateTime.day().month().year().hour().minute().second())
                    .font(.subheadline)
            }
            Divider().padding(.leading, 14)
            ExplorerDetailRow(title: "Merge Set") {
                Text("\(block.mergeSetBlues) blue · \(block.mergeSetReds) red")
                    .font(.subheadline)
            }
            Divider().padding(.leading, 14)
            ExplorerDetailRow(title: "Difficulty") {
                Text(verbatim: ExplorerFormat.difficulty(block.difficulty)).font(.subheadline).monospacedDigit()
            }
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private var list: some View {
        switch page {
        case .transactions:
            ExplorerCard(lazy: true) {
                ForEach(Array(block.transactions.enumerated()), id: \.element.id) { index, tx in
                    if index > 0 { Divider().padding(.leading, 62) }
                    NavigationLink(value: ExplorerRoute.transaction(tx.id)) {
                        ExplorerTransactionRow(tx: tx, showsAge: false)
                    }
                    .buttonStyle(ExplorerRowStyle())
                }
            }
            .padding(.horizontal, 16)
        case .parents, .children:
            let hashes = page == .parents ? block.parents : block.children
            if hashes.isEmpty {
                Text(page == .children ? "No children yet: newer blocks will point to this one." : "No parents.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                    .padding(.top, 8)
            } else {
                ExplorerCard {
                    ForEach(Array(hashes.enumerated()), id: \.element) { index, hash in
                        if index > 0 { Divider().padding(.leading, 52) }
                        NavigationLink(value: ExplorerRoute.block(hash)) {
                            HStack(spacing: 12) {
                                Image(systemName: "cube")
                                    .foregroundColor(.accentColor)
                                    .frame(width: 26)
                                ExplorerMonoText(hash, middle: true)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.forward")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(ExplorerRowStyle())
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func copied() {
        Haptics.success()
        toast = AppLocalization.string("Copied")
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            toast = nil
        }
    }
}

// MARK: Address

struct ExplorerAddressView: View {
    let info: ExplorerAddress
    /// `info.transactions` as shown, filtered once here rather than on every read in `body`.
    private let firstPage: [ExplorerTransaction]

    init(info: ExplorerAddress) {
        self.info = info
        self.firstPage = Self.shown(info.transactions)
    }

    @State private var toast: String?
    @State private var page: Page = .history
    @State private var showQR = false
    /// Read in `body` so the USD lines redraw when a price lands (`ExplorerPriceRedraw`).
    @State private var priceStamp = 0

    /// History and Assets (owner, 2026-11-25: the Coins page is gone).
    enum Page: Hashable { case history, assets }

    private var isYou: Bool {
        info.address.lowercased() == WalletManager.shared.currentWallet?.publicAddress.lowercased()
    }

    /// Pages of history loaded after the first, already filtered (`shown`).
    @State private var morePages: [ExplorerTransaction] = []
    @State private var nextBefore: Int64??
    @State private var loadingMore = false
    /// Load More failed: said under the list, with a retry (audit 2026-12-10-5 L6: it failed silently).
    @State private var loadMoreFailure: String?

    /// Unaccepted mining rewards are left out (owner, 2026-11-25): every block merging a found
    /// block carries one, and only one counts. Other unaccepted transactions stay, marked.
    private static func shown(_ txs: [ExplorerTransaction]) -> [ExplorerTransaction] {
        txs.filter { !($0.kind == .coinbase && $0.isNotAccepted) }
    }
    private var history: [ExplorerTransaction] { firstPage + morePages }
    private var cursor: Int64? { nextBefore ?? info.nextPageBefore }

    /// The transaction count, and Load More while there's older history.
    @ViewBuilder
    private var historyFooter: some View {
        VStack(spacing: 10) {
            if cursor != nil {
                if let loadMoreFailure, !loadingMore {
                    VStack(spacing: 4) {
                        Text("Couldn't load more")
                            .font(.subheadline.weight(.semibold))
                        Text(loadMoreFailure)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                }
                Button {
                    loadMore()
                } label: {
                    if loadingMore {
                        ProgressView()
                    } else {
                        Text(loadMoreFailure == nil ? LocalizedStringKey("Load More") : LocalizedStringKey("Try Again"))
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
                .padding(.horizontal, 16)
                .disabled(loadingMore)
            }
            if let total = info.transactionCount {
                Text("\(history.count) of \(total) transactions")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    private func loadMore() {
        guard let before = cursor, !loadingMore else { return }
        loadingMore = true
        loadMoreFailure = nil
        Task {
            do {
                let (txs, next) = try await ExplorerAPI.addressPage(info.address, before: before)
                let known = Set(history.map(\.id))
                morePages += Self.shown(txs.filter { !known.contains($0.id) })
                nextBefore = .some(next)
            } catch {
                loadMoreFailure = UserFacingError.message(for: error)
            }
            loadingMore = false
        }
    }

    var body: some View {
        let _ = priceStamp
        ScrollView {
            VStack(spacing: 16) {
                hero
                balanceCard
                summaryRow
                PageCycleBar(
                    tabs: [(tab: Page.history, title: AppLocalization.string("History")),
                           (tab: Page.assets, title: AppLocalization.string("Assets"))],
                    selection: $page
                )
                list
                if page == .history {
                    historyFooter
                }
            }
            .padding(.bottom, 28)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Address")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                ShareLink(item: info.address) { Image(systemName: "square.and.arrow.up") }
            }
        }
        .sheet(isPresented: $showQR) { qrSheet }
        // hidden in Kaspa Hub: the QR doesn't stay over the tab routed to (audit 2026-12-08 M11)
        .onHubSectionLeft { showQR = false }
        .toast(message: toast)
        .modifier(ExplorerPriceRedraw(stamp: $priceStamp))
    }

    private var hero: some View {
        VStack(spacing: 10) {
            if isYou {
                ExplorerOwnAvatar(size: 72)
            } else {
                KNSAvatarView(avatarURLString: nil, fallbackText: info.username ?? "K", size: 72)
            }
            if let name = info.username {
                Text(verbatim: "@\(name)")
                    .font(.title3.weight(.bold))
            } else if isYou {
                Text(accountWord("Your Chatting Address"))
                    .font(.title3.weight(.bold))
            }
            // two even lines, never hyphenated
            Text(verbatim: ExplorerFormat.twoLines(info.address))
                .font(.system(.footnote, design: .monospaced))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20)
                .textSelection(.enabled)
            ExplorerKeyExposureTag(address: info.address, loaded: info.transactions,
                                   nextPageBefore: info.nextPageBefore)
            HStack(spacing: 10) {
                ExplorerActionChip(title: "Copy", icon: "doc.on.doc") {
                    UIPasteboard.general.string = info.address
                    Haptics.success()
                    toast = AppLocalization.string("Copied")
                    Task {
                        try? await Task.sleep(nanoseconds: 1_600_000_000)
                        toast = nil
                    }
                }
                ExplorerActionChip(title: "QR Code", icon: "qrcode") { showQR = true }
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
    }

    private var balanceCard: some View {
        ExplorerCard {
            VStack(alignment: .leading, spacing: 6) {
                Text("Balance")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                    .textCase(.uppercase)
                Text(verbatim: KaspaUnit.amount(info.balance))
                    .font(.system(size: 28, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                Text(verbatim: ExplorerFormat.usd(info.balance))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                if let kusdt = info.kusdtUnits {
                    Divider().padding(.vertical, 4)
                    HStack {
                        TokenIcon(token: .kusdt, size: 20)
                        Text(verbatim: ExplorerFormat.kusdt(kusdt))
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                        Spacer()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .padding(.horizontal, 16)
    }

    private var summaryRow: some View {
        HStack(spacing: 12) {
            // complete when the first page of history reaches back 30 days
            ExplorerStatTile(icon: "arrow.down.left", color: .accentColor, title: "Received",
                             value: ExplorerFormat.compactKAS(info.received30d),
                             detail: info.summaryCoversMonth ? "last 30 days" : "newest \(info.transactions.count) transactions")
            ExplorerStatTile(icon: "arrow.up.right", color: .accentColor, title: "Sent",
                             value: ExplorerFormat.compactKAS(info.sent30d),
                             detail: info.summaryCoversMonth ? "last 30 days" : "newest \(info.transactions.count) transactions")
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private var list: some View {
        switch page {
        case .history:
            ExplorerCard(lazy: true) {
                if history.isEmpty {
                    Text("No transactions yet.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .padding(16)
                }
                ForEach(Array(history.enumerated()), id: \.element.id) { index, tx in
                    if index > 0 { Divider().padding(.leading, 62) }
                    NavigationLink(value: ExplorerRoute.transaction(tx.id)) {
                        ExplorerTransactionRow(tx: tx, perspective: info.address)
                    }
                    .buttonStyle(ExplorerRowStyle())
                }
            }
            .padding(.horizontal, 16)
        case .assets:
            // Kaspa and kUSDT, always both: kUSDT shows at 0 too (owner, 2026-11-25)
            ExplorerCard {
                assetRow(name: "Kaspa", detail: "Kaspa's own coin",
                         amount: KaspaUnit.amount(info.balance), value: ExplorerFormat.usd(info.balance)) {
                    Image("KaspaLogo").resizable().scaledToFit().frame(width: 36, height: 36)
                }
                Divider().padding(.leading, 62)
                // a lookup that failed is "–", never 0 or $0.00 (audit 2026-12-08 L18)
                let units = info.kusdtUnits
                assetRow(name: "kUSDT", detail: "A dollar token on Kaspa",
                         amount: units.map(ExplorerFormat.kusdt) ?? "–",
                         value: units.map { (Double($0) / 1_000_000).formatted(.currency(code: "USD")) } ?? "–") {
                    TokenIcon(token: .kusdt, size: 36)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    /// One asset the address holds: its logo, name, amount and dollar value.
    private func assetRow<Icon: View>(name: String, detail: LocalizedStringKey, amount: String, value: String,
                                      @ViewBuilder icon: () -> Icon) -> some View {
        HStack(spacing: 12) {
            icon()
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(verbatim: amount)
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(verbatim: value)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    /// The QR screen everything else in K uses (`AddressReceiveView`: tap anywhere to copy), as a profile's Show QR.
    private var qrSheet: some View {
        NavigationStack {
            AddressReceiveView(title: "Address", address: info.address, icon: { KaspaLogoIcon() })
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showQR = false }
                    }
                }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - Rows

struct ExplorerBlockRow: View {
    let block: ExplorerBlock

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "cube.transparent.fill")
                .font(.system(size: 16, weight: .semibold))
                // black on the accent (audit 2026-12-10-6 UI3)
                .foregroundColor(.black)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.accentColor))
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: ExplorerFormat.grouped(block.blueScore))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .foregroundColor(.primary)
                ExplorerMonoText(block.id, middle: true)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                Text(block.transactionIds.count == 1 ? "1 transaction" : "\(block.transactionIds.count) transactions")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.primary)
                ExplorerAgoText(date: block.time)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

struct ExplorerTransactionRow: View {
    let tx: ExplorerTransaction
    var showsAge = true
    /// An address page: the amount is what the transaction did to that address, in (+) or
    /// out (-): its outputs to it less its inputs from it (audit 2026-11-25 C4).
    var perspective: String? = nil

    private var outgoing: Bool {
        guard let perspective else { return false }
        return !tx.net(for: perspective).isIncoming
    }

    var body: some View {
        HStack(spacing: 12) {
            ExplorerKindBadge(kind: tx.kind, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(tx.kind.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                    if tx.isInMempool {
                        Text("Pending")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.orange.opacity(0.15)))
                    }
                }
                HStack(spacing: 6) {
                    ExplorerMonoText(tx.id, middle: true)
                    // beside the id, so the title keeps one line
                    if tx.isNotAccepted {
                        Text("Not Accepted")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                Text(verbatim: amountText)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundColor(perspective == nil || tx.isNotAccepted ? .primary : (outgoing ? .primary : .green))
                    .strikethrough(tx.isNotAccepted)
                    .lineLimit(1)
                if showsAge {
                    ExplorerAgoText(date: tx.time)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        // an unaccepted copy moved nothing: dimmed, its amount struck through
        .opacity(tx.isNotAccepted ? 0.5 : 1)
        .contentShape(Rectangle())
    }

    private var amountText: String {
        guard let perspective, tx.tokenUnits == nil else { return ExplorerFormat.amountLine(tx, short: true) }
        let net = tx.net(for: perspective)
        return (net.isIncoming ? "+" : "−") + ExplorerFormat.shortKAS(net.amount)
    }
}

/// An input or output with no address to open: an input read off the node (its coin's address
/// isn't in the block) or an output to a script with none (audit 2026-11-25 C11).
struct ExplorerUnknownIORow: View {
    let label: String
    /// Nil when not known (an input read off the node).
    let amount: UInt64?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "questionmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.secondary)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.secondary.opacity(0.15)))
            Text(verbatim: label)
                .font(.subheadline)
                .foregroundColor(.secondary)
            Spacer(minLength: 8)
            Text(verbatim: amount.map { KaspaUnit.amount($0) } ?? "–")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundColor(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// "12s ago", run on once a second while the Explorer shows; one small view per row, so the
/// home itself doesn't redraw every second (audit 2026-11-25 E3).
struct ExplorerAgoText: View {
    let date: Date
    @Environment(\.explorerPaused) private var paused

    var body: some View {
        TimelineView(.animation(minimumInterval: 1, paused: paused)) { context in
            Text(verbatim: ExplorerFormat.ago(date, now: context.date))
        }
    }
}

/// Redraws `content` only when the network numbers or the can't-reach flag change, not with
/// every block the live feed adds (smoothness audit L9).
private struct ExplorerStatsObserver<Content: View>: View {
    @ViewBuilder let content: (ExplorerNetworkStats?, Bool) -> Content
    @State private var stats = ExplorerLive.shared.stats
    @State private var failed = ExplorerLive.shared.failed

    var body: some View {
        content(stats, failed)
            .onReceive(ExplorerLive.shared.$stats) { if $0 != stats { stats = $0 } }
            .onReceive(ExplorerLive.shared.$failed) { if $0 != failed { failed = $0 } }
    }
}

/// Redraws `content` with every change to the live feed: the newest blocks and transactions.
private struct ExplorerFeedObserver<Content: View>: View {
    @ObservedObject private var live = ExplorerLive.shared
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

/// The live card's DAA score, run on from the newest block at the measured rate, once a second.
struct ExplorerDAAScore: View {
    @ObservedObject private var live = ExplorerLive.shared
    @Environment(\.explorerPaused) private var paused

    var body: some View {
        TimelineView(.animation(minimumInterval: 1, paused: paused)) { context in
            let score = live.stats == nil ? 0 : live.daaScore(at: context.date)
            Text(verbatim: ExplorerFormat.grouped(score))
                .font(.system(size: 26, weight: .heavy, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(.easeOut(duration: 0.35), value: score)
        }
    }
}

/// Whether an address shows its public key or is quantum resistant (owner, 2026-11-30): a small
/// tag under the address on its Explorer page, no explanation (owner: "just something simple").
/// - a regular (P2PK) address IS its public key: Public Key Exposed from the start;
/// - a script-hash (P2SH, e.g. K's KIP-22 quantum addresses) hides its script and key behind a
///   hash until it SENDS something out: an input spending from it puts them on chain for good.
///   Receiving, however often, reveals nothing.
/// The P2SH answer walks the history for a spend (a few pages at most, then "Couldn't Check"
/// rather than a guess). English only, as the rest of the Explorer for now.
/// - a contract with no key at all (no signature check in its script: the invite pot, owner 2026-12-09) shows
///   nothing breakable when spent: Quantum Resistant, spent or not.
struct ExplorerKeyExposureTag: View {
    let address: String
    let loaded: [ExplorerTransaction]
    let nextPageBefore: Int64?

    enum Exposure: Equatable {
        case checking
        /// A regular address: the address is the key.
        case regular
        /// A script hash that has never sent anything out.
        case hidden
        /// A script hash that has sent something out.
        case exposedBySpend
        /// A contract whose script checks no signature: no key exists, whatever a spend shows.
        case keyless
        /// Too much history to walk, or it couldn't be read.
        case unknown
    }

    @State private var exposure: Exposure = .checking

    /// How many more pages of history the check reads before it gives up.
    private static let maxPages = 25

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
            Text(verbatim: title)
                .font(.caption.weight(.semibold))
        }
        .foregroundColor(color)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(0.15)))
        .task(id: address) {
            let result = await Self.check(address, loaded: loaded, next: nextPageBefore)
            // a page left (or another address opened) mid-walk: its answer isn't this one's
            guard !Task.isCancelled else { return }
            exposure = result
        }
    }

    /// What the walk found per address while K runs, so coming back to an address page doesn't
    /// walk its history again (audit 2026-12-01 L15). A spend is for good; "never spent" is
    /// kept 10 minutes (and the newest page is still checked); Couldn't Check isn't kept.
    @MainActor private static var memory: [String: (exposure: Exposure, at: Date)] = [:]
    private static let hiddenKeptFor: TimeInterval = 600

    private var title: String {
        switch exposure {
        case .checking: return "Checking…"
        case .regular, .exposedBySpend: return "Public Key Exposed"
        case .hidden, .keyless: return "Quantum Resistant"
        case .unknown: return "Couldn't Check"
        }
    }

    private var icon: String {
        switch exposure {
        case .checking: return "shield"
        case .regular, .exposedBySpend: return "lock.open.fill"
        case .hidden, .keyless: return "lock.shield.fill"
        case .unknown: return "questionmark.circle"
        }
    }

    private var color: Color {
        switch exposure {
        case .checking, .unknown: return .secondary
        case .regular: return .red
        case .exposedBySpend: return .orange
        case .hidden, .keyless: return .green
        }
    }

    @MainActor
    private static func check(_ address: String, loaded: [ExplorerTransaction], next: Int64?) async -> Exposure {
        guard let parsed = KaspaAddress(address: address) else { return .unknown }
        switch parsed.type {
        case .pubKey, .pubKeyECDSA:
            return .regular
        case .scriptHash:
            break
        }
        let lowered = address.lowercased()
        // Any spend counts, accepted or not: a transaction in a block shows its scripts either way.
        // What it shows decides: a contract with no signature check has no key to expose.
        func spend(_ txs: [ExplorerTransaction]) -> Exposure? {
            for tx in txs {
                guard let input = tx.inputs.first(where: { $0.address.lowercased() == lowered }) else { continue }
                if let script = input.signatureScript, revealsKey(signatureScript: script) == false { return .keyless }
                return .exposedBySpend
            }
            return nil
        }
        // An input kaspa.stream left unresolved (no address) could be this address's spend, so
        // "never spent" can't be said (audit 2026-12-01 L14).
        func unresolved(_ txs: [ExplorerTransaction]) -> Bool {
            txs.contains { tx in tx.inputs.contains { $0.address.isEmpty } }
        }
        if let found = spend(loaded) {
            memory[lowered] = (found, Date())
            return found
        }
        if let kept = memory[lowered],
           kept.exposure == .exposedBySpend || kept.exposure == .keyless || Date().timeIntervalSince(kept.at) < hiddenKeptFor {
            return kept.exposure
        }
        var sawUnresolved = unresolved(loaded)
        var cursor = next
        var pages = 0
        while let before = cursor {
            guard pages < maxPages, !Task.isCancelled,
                  let (txs, following) = try? await ExplorerAPI.addressPage(address, before: before) else {
                return .unknown
            }
            if let found = spend(txs) {
                memory[lowered] = (found, Date())
                return found
            }
            if unresolved(txs) { sawUnresolved = true }
            cursor = following
            pages += 1
        }
        if Task.isCancelled || sawUnresolved { return .unknown }
        memory[lowered] = (.hidden, Date())
        return .hidden
    }

    /// Whether a script-hash spend's contract (its signature script's last push) checks a signature, so has a key in
    /// play. Nil when the script can't be read. Pushes are stepped over, so key or hash bytes never read as opcodes.
    nonisolated static func revealsKey(signatureScript hex: String) -> Bool? {
        guard let data = Data(hexString: hex), let redeem = pushes(of: [UInt8](data))?.last, !redeem.isEmpty,
              let opcodes = opcodes(of: redeem) else { return nil }
        // OpCheckMultiSigECDSA, OpCheckSigECDSA, OpCheckSig, OpCheckSigVerify, OpCheckMultiSig, OpCheckMultiSigVerify
        let signatureChecks: Set<UInt8> = [0xa9, 0xab, 0xac, 0xad, 0xae, 0xaf]
        return opcodes.contains { signatureChecks.contains($0) }
    }

    /// The data a script pushes, in order; nil if it does anything but push.
    private nonisolated static func pushes(of bytes: [UInt8]) -> [[UInt8]]? {
        var out: [[UInt8]] = []
        var at = 0
        while at < bytes.count {
            guard let (count, header) = pushLength(bytes, at) else {
                // OP_0 and small numbers push no bytes we need
                if bytes[at] == 0x00 || (0x51...0x60).contains(bytes[at]) || bytes[at] == 0x4f { at += 1; continue }
                return nil
            }
            guard at + header + count <= bytes.count else { return nil }
            out.append(Array(bytes[(at + header)..<(at + header + count)]))
            at += header + count
        }
        return out
    }

    /// A script's opcodes, with what they push skipped; nil if a push runs past the end.
    private nonisolated static func opcodes(of bytes: [UInt8]) -> [UInt8]? {
        var out: [UInt8] = []
        var at = 0
        while at < bytes.count {
            if let (count, header) = pushLength(bytes, at) {
                guard at + header + count <= bytes.count else { return nil }
                at += header + count
            } else {
                out.append(bytes[at])
                at += 1
            }
        }
        return out
    }

    /// A data push at `at`: how many bytes it pushes and how long its header is.
    private nonisolated static func pushLength(_ bytes: [UInt8], _ at: Int) -> (count: Int, header: Int)? {
        let op = bytes[at]
        switch op {
        case 0x01...0x4b: return (Int(op), 1)
        case 0x4c where at + 1 < bytes.count: return (Int(bytes[at + 1]), 2)
        case 0x4d where at + 2 < bytes.count: return (Int(bytes[at + 1]) | Int(bytes[at + 2]) << 8, 3)
        case 0x4e where at + 4 < bytes.count:
            return (Int(bytes[at + 1]) | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3]) << 16 | Int(bytes[at + 4]) << 24, 5)
        default: return nil
        }
    }
}

struct ExplorerAddressRow: View {
    let address: String
    let amount: UInt64
    let isYou: Bool
    /// An output back to the sender.
    var isChange = false

    var body: some View {
        HStack(spacing: 12) {
            if isYou {
                ExplorerOwnAvatar(size: 34)
            } else {
                KNSAvatarView(avatarURLString: nil, fallbackText: String(address.suffix(2)).uppercased(), size: 34)
            }
            VStack(alignment: .leading, spacing: 3) {
                if isYou || isChange {
                    HStack(spacing: 6) {
                        if isYou {
                            Text("You")
                                .font(.caption.weight(.bold))
                                .foregroundColor(.accentColor)
                        }
                        if isChange {
                            Text("Change")
                                .font(.caption.weight(.bold))
                                .foregroundColor(.secondary)
                        }
                    }
                }
                // never cut: the amount beside it shrinks first
                ExplorerMonoText(address, middle: true)
                    .fixedSize()
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            Text(verbatim: KaspaUnit.amount(amount))
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundColor(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

// MARK: - Pieces

/// This account's own picture, as the account switcher shows it.
struct ExplorerOwnAvatar: View {
    let size: CGFloat
    @ObservedObject private var walletManager = WalletManager.shared

    var body: some View {
        if let wallet = walletManager.currentWallet {
            SavedAccountAvatar(publicKey: wallet.publicKey, name: wallet.alias, size: size)
        } else {
            KNSAvatarView(avatarURLString: nil, fallbackText: "K", size: size)
        }
    }
}

/// Says the page shows made-up data, until real data is wired in.
struct ExplorerDemoPill: View {
    var body: some View {
        Label("Demo Data", systemImage: "paintbrush.pointed.fill")
            .font(.caption.weight(.semibold))
            .foregroundColor(.orange)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.orange.opacity(0.14)))
            .padding(.top, 6)
    }
}

struct ExplorerCard<Content: View>: View {
    /// Rows built as they scroll in, for long lists (an address's history, a block's
    /// transactions, a transaction's inputs and outputs; smoothness audit L8).
    var lazy = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        Group {
            if lazy {
                LazyVStack(alignment: .leading, spacing: 0) { content() }
            } else {
                VStack(spacing: 0) { content() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

struct ExplorerSectionTitle: View {
    let title: LocalizedStringKey
    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundColor(.secondary)
            .textCase(.uppercase)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ExplorerStatTile: View {
    let icon: String
    let color: Color
    let title: LocalizedStringKey
    let value: String
    var detail: LocalizedStringKey? = nil
    /// A tile that opens its chart shows a chevron.
    var showsChevron = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if icon == "KaspaLogo" {
                    // the Kaspa logo is its own teal disc
                    Image("KaspaLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 22, height: 22)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .bold))
                        // black on the accent (audit 2026-12-10-6 UI3)
                        .foregroundColor(.black)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(color))
                }
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if showsChevron {
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(Color(.tertiaryLabel))
                }
            }
            Text(verbatim: value)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundColor(.primary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .contentTransition(.numericText())
            if let detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }
}

/// K's activity on the Explorer's home (it replaced the Stats tile, owner 2026-11-25): every
/// transaction K's protocols made in the window the cycle button picks (24 hours, 7 days, 30 days,
/// all time), how that compares with the window before, a bar per hour, day or month, and each
/// protocol's count.
struct ExplorerKActivityCard: View {
    @Binding var period: ExplorerKPeriod
    /// The periods there are numbers for.
    let periods: [ExplorerKPeriod]
    let activity: ExplorerKActivity

    var body: some View {
        ExplorerCard {
            VStack(alignment: .leading, spacing: 14) {
                header
                if activity.isDemo {
                    Label("Demo numbers until K's indexer answers", systemImage: "paintbrush.pointed.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.orange)
                }
                ExplorerActivityTotal(total: activity.unavailable ? nil : UInt64(activity.total), meaning: "transactions",
                                      period: activity.period, change: activity.change)
                // the bars, active addresses and fees once K's indexer serves them
                if let bars = activity.bars { ExplorerActivityBars(bars: bars, period: activity.period) }
                Divider()
                kinds
                if activity.activeAddresses != nil || activity.fees != nil {
                    Divider()
                    footer
                }
            }
            .padding(14)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image("KLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 22, height: 22)
                .clipShape(Circle())
            Text("K Activity")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 8)
            CycleCapsuleButton(options: periods, selection: Binding(
                get: { activity.period },
                set: { period = $0 }
            ), title: { $0.title }, hint: "Switches the time period")
        }
    }

    private var kinds: some View {
        let ranked = activity.ranked
        let top = max(ranked.first?.count ?? 1, 1)
        return VStack(spacing: 10) {
            ForEach(ranked, id: \.kind) { item in
                HStack(spacing: 10) {
                    ExplorerKindBadge(kind: item.kind, size: 26)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(item.kind.plural)
                                .font(.subheadline)
                            Spacer()
                            Text(verbatim: ExplorerFormat.grouped(UInt64(item.count)))
                                .font(.subheadline.weight(.semibold))
                                .monospacedDigit()
                                .contentTransition(.numericText())
                        }
                        GeometryReader { geo in
                            Capsule()
                                .fill(Color.accentColor.opacity(0.5))
                                .frame(width: max(4, geo.size.width * CGFloat(item.count) / CGFloat(top)))
                        }
                        .frame(height: 3)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if let active = activity.activeAddresses {
                footerStat(icon: "person.2.fill", value: ExplorerFormat.grouped(UInt64(active)),
                           title: "active addresses")
            }
            Spacer()
            if let fees = activity.fees {
                footerStat(icon: "flame.fill", value: ExplorerFormat.compactKAS(fees), title: "paid in fees")
            }
        }
    }

    private func footerStat(icon: String, value: String, title: LocalizedStringKey) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption.weight(.bold))
                .foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: value)
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                Text(title)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A window's transactions, and how they compare with the window before.
struct ExplorerActivityTotal: View {
    /// Nil reads "–".
    let total: UInt64?
    let meaning: LocalizedStringKey
    let period: ExplorerKPeriod
    let change: Double?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: total.map(ExplorerFormat.grouped) ?? "–")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .contentTransition(.numericText())
                Text(meaning)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            if let change, let comparison = period.comparison {
                VStack(alignment: .trailing, spacing: 2) {
                    Label {
                        Text(verbatim: String(format: "%.1f%%", abs(change)))
                            .monospacedDigit()
                    } icon: {
                        Image(systemName: change >= 0 ? "arrow.up.right" : "arrow.down.right")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.accentColor)
                    Text(comparison)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }
}

struct ExplorerActivityBars: View {
    let bars: [Int]
    let period: ExplorerKPeriod
    /// What the last bar is, when it isn't the period's own (full days end yesterday).
    var end: LocalizedStringKey? = nil

    var body: some View {
        let peak = max(bars.max() ?? 1, 1)
        VStack(spacing: 4) {
            HStack(alignment: .bottom, spacing: bars.count > 24 ? 2 : 3) {
                ForEach(Array(bars.enumerated()), id: \.offset) { index, count in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Color.accentColor.opacity(index == bars.count - 1 ? 1 : 0.55))
                        .frame(height: max(3, 44 * CGFloat(count) / CGFloat(peak)))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 44, alignment: .bottom)
            HStack {
                Text(period.chartStart)
                Spacer()
                Text(end ?? period.chartEnd)
            }
            .font(.caption2)
            .foregroundColor(.secondary)
        }
        .animation(.easeInOut(duration: 0.25), value: period)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(period.barMeaning))
    }
}

/// Every transaction on Kaspa, whoever made it: K Activity's look, for the whole network (owner, 2026-12-29).
struct ExplorerNetworkActivityCard: View {
    @Binding var period: ExplorerKPeriod
    /// Nil until it's read: "–".
    let activity: ExplorerNetworkActivity?

    private var source: LocalizedStringKey {
        activity?.source == .kaspalytics ? "Full days, block rewards left out. Data: Kaspalytics"
            : "Block rewards left out. Data: kaspa.stream"
    }

    var body: some View {
        ExplorerCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image("KaspaLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 22, height: 22)
                        .clipShape(Circle())
                    Text("Network Activity")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    CycleCapsuleButton(options: ExplorerKStats.cardPeriods, selection: $period,
                                       title: { $0.title }, hint: "Switches the time period")
                }
                ExplorerActivityTotal(total: activity?.total, meaning: "unique transactions", period: period, change: activity?.change)
                if let bars = activity?.bars {
                    ExplorerActivityBars(bars: bars, period: period, end: activity?.source == .kaspalytics ? "yesterday" : nil)
                }
                Text(source)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
        }
    }
}

struct ExplorerKindBadge: View {
    let kind: ExplorerTxKind
    let size: CGFloat

    var body: some View {
        Group {
            if kind == .chessMove {
                // chess' own icon, as in Arcade
                Image(uiImage: ChessTabIcon.image(side: size * 0.44)).renderingMode(.template)
            } else {
                Image(systemName: kind.icon).font(.system(size: size * 0.42, weight: .bold))
            }
        }
            // black on the accent, every kind's color (audit 2026-12-10-6 UI3)
            .foregroundColor(.black)
            .frame(width: size, height: size)
            .background(Circle().fill(kind.color))
            .accessibilityHidden(true)
    }
}

struct ExplorerStatusPill: View {
    let confirmations: Int
    let inMempool: Bool
    var accepted: Bool? = nil

    var body: some View {
        if accepted == false {
            ExplorerPill(text: AppLocalization.string("Not Accepted"), icon: "xmark.seal.fill", color: .secondary)
        } else if inMempool {
            ExplorerPill(text: AppLocalization.string("In the Mempool"), icon: "hourglass", color: .orange)
        } else if confirmations == 0 {
            // seconds old: in a block, not yet counted by kaspa.stream
            ExplorerPill(text: AppLocalization.string("In a Block"), icon: "checkmark.seal.fill", color: .green)
        } else {
            ExplorerPill(text: String(format: AppLocalization.string("Confirmed · %@ confirmations"),
                                      ExplorerFormat.grouped(UInt64(max(0, confirmations)))),
                         icon: "checkmark.seal.fill", color: .green)
        }
    }
}

struct ExplorerPill: View {
    let text: String
    let icon: String
    let color: Color

    var body: some View {
        Label {
            Text(verbatim: text)
        } icon: {
            Image(systemName: icon)
        }
        .font(.caption.weight(.semibold))
        .foregroundColor(color)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(color.opacity(0.14)))
    }
}

struct ExplorerActionChip: View {
    let title: LocalizedStringKey
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color(.secondarySystemGroupedBackground)))
        }
        .buttonStyle(.plain)
        .foregroundColor(.accentColor)
    }
}

struct ExplorerDetailRow<Value: View>: View {
    let title: LocalizedStringKey
    var chevron = false
    @ViewBuilder let value: () -> Value

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.subheadline)
                .foregroundColor(.secondary)
            Spacer(minLength: 12)
            value()
                .foregroundColor(.primary)
            if chevron {
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }
}

/// A long id cut in the middle, with a copy button.
struct ExplorerCopyValue: View {
    let value: String
    let onCopied: () -> Void
    init(_ value: String, onCopied: @escaping () -> Void) {
        self.value = value
        self.onCopied = onCopied
    }

    var body: some View {
        Button {
            UIPasteboard.general.string = value
            onCopied()
        } label: {
            HStack(spacing: 6) {
                ExplorerMonoText(value, middle: true)
                Image(systemName: "doc.on.doc")
                    .font(.caption)
                    .foregroundColor(.accentColor)
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Copies it"))
    }
}

struct ExplorerMonoText: View {
    let text: String
    var middle = false
    init(_ text: String, middle: Bool = false) {
        self.text = text
        self.middle = middle
    }

    var body: some View {
        Text(verbatim: middle ? ExplorerFormat.short(text) : text)
            .font(.system(.caption, design: .monospaced))
            .foregroundColor(.secondary)
            .lineLimit(1)
    }
}

/// A green dot whose ring pulses every 1.2 s while the Explorer shows, and stands still (no
/// ring) while it doesn't: a timeline that pauses, not a `repeatForever` that runs on in a hidden
/// Hub section (audit 2026-11-25 B2).
struct ExplorerLiveDot: View {
    @Environment(\.explorerPaused) private var paused

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: paused)) { context in
            // 0 to 1 over each 1.2 s, eased out as the old animation was
            let linear = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2) / 1.2
            let phase = paused ? 1 : 1 - (1 - linear) * (1 - linear)
            Circle()
                .fill(Color.green)
                .frame(width: 8, height: 8)
                .overlay(
                    Circle()
                        .stroke(Color.green.opacity(0.6), lineWidth: 2)
                        .scaleEffect(1 + 1.2 * phase)
                        .opacity(1 - phase)
                )
        }
    }
}

/// Rows that dim while pressed, as the Chats list's do.
struct ExplorerRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Color(.systemGray5) : Color.clear)
    }
}

// MARK: - Formatting

/// Bumps `stamp` when a price the USD lines read lands: the Explorer's own (its network numbers)
/// or the app's saved one. A page reads `stamp` in its body, so a "–" becomes the worth once a
/// price arrives (audit 2026-12-01-3 R6). Prices land every few minutes at most, so redrawing the
/// page then costs nothing; a new block doesn't redraw it.
private struct ExplorerPriceRedraw: ViewModifier {
    @Binding var stamp: Int

    func body(content: Content) -> some View {
        content
            .onReceive(ExplorerLive.shared.$stats.map { $0?.priceUSD }.removeDuplicates().dropFirst()) { _ in stamp &+= 1 }
            .onReceive(KasPriceModel.shared.$currentPriceUsd.removeDuplicates().dropFirst()) { _ in stamp &+= 1 }
            .onReceive(KasPriceModel.shared.$otherCurrencyPriceRevision.removeDuplicates().dropFirst()) { _ in stamp &+= 1 }
    }
}

enum ExplorerFormat {
    private static let groupedFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()

    static func grouped(_ value: UInt64) -> String {
        groupedFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    /// An address split into two even lines.
    static func twoLines(_ text: String) -> String {
        guard text.count > 30 else { return text }
        let half = text.index(text.startIndex, offsetBy: (text.count + 1) / 2)
        return "\(text[..<half])\n\(text[half...])"
    }

    /// "kaspa:qpzpfw…g75psp", "a805f2…9eb9ae".
    static func short(_ text: String) -> String {
        guard text.count > 18 else { return text }
        let body: Substring
        let prefix: String
        if let colon = text.firstIndex(of: ":") {
            prefix = String(text[...colon])
            body = text[text.index(after: colon)...]
        } else {
            prefix = ""
            body = Substring(text)
        }
        guard body.count > 14 else { return text }
        // an address reads "kaspa:qzkw...q6w9" (owner, 2026-11-25); ids keep six each side
        if !prefix.isEmpty { return "\(prefix)\(body.prefix(4))...\(body.suffix(4))" }
        return "\(prefix)\(body.prefix(6))…\(body.suffix(6))"
    }

    /// One formatter for every row, made again only when the app's language changes (audit
    /// 2026-11-25 E3).
    @MainActor private static var relative: (locale: Locale, formatter: RelativeDateTimeFormatter)?

    /// "12/01/2026 1:00PM": past an hour, the full date and time, 12-hour (owner, 2026-12-14: "1 day ago" said too little).
    private static let fullDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM/dd/yyyy h:mma"
        return formatter
    }()

    @MainActor static func ago(_ date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 5 { return AppLocalization.string("just now") }
        if seconds >= 3600 { return fullDate.string(from: date) }
        let locale = AppLocalization.locale
        let formatter: RelativeDateTimeFormatter
        if let relative, relative.locale == locale {
            formatter = relative.formatter
        } else {
            formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated
            formatter.locale = locale
            relative = (locale, formatter)
        }
        return formatter.localizedString(for: date, relativeTo: now)
    }

    /// A payload's bytes as text, when they're UTF-8 and mostly readable; nil otherwise (owner, 2026-12-14: Decode).
    static func payloadText(_ hex: String) -> String? {
        guard !hex.isEmpty, hex.count % 2 == 0, hex.count <= 200_000, let data = Data(hexString: hex),
              let text = String(data: data, encoding: .utf8), !text.isEmpty else { return nil }
        let scalars = text.unicodeScalars
        let readable = scalars.filter { scalar in
            if scalar == "\n" || scalar == "\t" || scalar == "\r" { return true }
            let category = scalar.properties.generalCategory
            return category != .control && category != .format && category != .unassigned && category != .privateUse
        }.count
        guard Double(readable) / Double(scalars.count) >= 0.9 else { return nil }
        return text
    }

    static func hashrate(_ hashesPerSecond: Double) -> String {
        let units = ["H/s", "kH/s", "MH/s", "GH/s", "TH/s", "PH/s", "EH/s", "ZH/s"]
        var value = hashesPerSecond
        var index = 0
        while value >= 1000, index < units.count - 1 {
            value /= 1000
            index += 1
        }
        return String(format: "%.2f %@", value, units[index])
    }

    static func difficulty(_ value: Double) -> String {
        String(format: "%.3e", value)
    }

    /// "26.18B KAS".
    /// A block reward: up to 4 decimals ("1.9446 KAS").
    static func rewardKAS(_ sompi: UInt64) -> String {
        let kas = Double(sompi) / 100_000_000
        return "\(kas.formatted(.number.precision(.fractionLength(2...4)))) \(KaspaUnit.symbol)"
    }

    static func compactUSD(_ dollars: Double) -> String {
        "$" + dollars.formatted(.number.notation(.compactName).precision(.fractionLength(0...2)))
    }

    /// "6 days", "1 day" or "hours" until `date`.
    static func daysUntil(_ date: Date, now: Date) -> String {
        let days = Int(min(max(0, date.timeIntervalSince(now)) / 86_400, 36_500))
        switch days {
        case 0: return String(localized: "hours")
        case 1: return String(localized: "1 day")
        default: return String(localized: "\(days) days")
        }
    }

    static func compactKAS(_ sompi: UInt64) -> String {
        let kas = Double(sompi) / 100_000_000
        return "\(kas.formatted(.number.notation(.compactName).precision(.fractionLength(0...2)))) \(KaspaUnit.symbol)"
    }

    /// The Explorer's own price once its network numbers have loaded, else the app's saved USD
    /// price (an address or transaction opened straight from a link, before the Explorer home
    /// ran, read "$0.00" for a funded address). "–" when neither knows a price: an unknown
    /// value is never shown as 0.
    @MainActor static func usd(_ sompi: UInt64) -> String {
        let explorerPrice = ExplorerLive.shared.stats?.priceUSD ?? 0
        let price = explorerPrice > 0 ? explorerPrice : (savedUSDPrice() ?? 0)
        guard price > 0 else { return "–" }
        return (Double(sompi) / 100_000_000 * price).formatted(.currency(code: "USD"))
    }

    /// How old the app's saved USD price may be and still stand in: a page shows "–" rather
    /// than a worth from a price saved weeks ago (audit 2026-12-01-3 R6).
    private static let savedPriceMaxAge: TimeInterval = 24 * 3600
    /// The price model's state when it last had no recent USD price. `freshPrice` starts a
    /// fetch when it has none, and this is read from view bodies, so it's asked again only once
    /// a price landed (the state moved) or a minute passed.
    @MainActor private static var noSavedPrice: (at: Date, currentPrice: Double?, revision: Int)?

    @MainActor private static func savedUSDPrice() -> Double? {
        let model = KasPriceModel.shared
        if let none = noSavedPrice, Date().timeIntervalSince(none.at) < 60,
           none.currentPrice == model.currentPriceUsd, none.revision == model.otherCurrencyPriceRevision {
            return nil
        }
        if let price = model.freshPrice(in: .usDollar, maxAge: savedPriceMaxAge) {
            noSavedPrice = nil
            return price
        }
        noSavedPrice = (Date(), model.currentPriceUsd, model.otherCurrencyPriceRevision)
        return nil
    }

    /// What a transaction moved: kUSDT for a token transaction, else KAS; "–" when it can't be
    /// told (a transaction read off the node, whose change isn't known).
    static func amountLine(_ tx: ExplorerTransaction, short: Bool = false) -> String {
        if let units = tx.tokenUnits { return kusdt(units) }
        guard let sompi = tx.movedAmount else { return "–" }
        return short ? shortKAS(sompi) : KaspaUnit.amount(sompi)
    }

    /// A row's amount: "1.25 KAS", "12.3K KAS". Under 0.01 KAS by its first digits
    /// ("0.0001 KAS"): a post's or handshake's net is only its fee, which read "−0 KAS"
    /// (release audit).
    static func shortKAS(_ sompi: UInt64) -> String {
        let kas = Double(sompi) / 100_000_000
        let text: String
        if kas >= 1000 {
            text = kas.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))
        } else if sompi > 0, kas < 0.01 {
            text = kas.formatted(.number.precision(.significantDigits(1...3)))
        } else {
            text = kas.formatted(.number.precision(.fractionLength(0...2)))
        }
        return "\(text) \(KaspaUnit.symbol)"
    }

    /// kUSDT to the cent ("2.66 kUSDT"), as the app's dollar amounts read; an amount under a
    /// cent keeps its digits rather than reading 0 (release audit: "2.659812").
    static func kusdt(_ units: UInt64) -> String {
        let token = WalletToken.kusdt
        guard token.decimals > 2 else { return TokenAmount.amount(units, token: token) }
        let step = TokenAmount.pow10(token.decimals - 2)
        let cents = units / step + (units % step >= step / 2 ? 1 : 0)
        guard cents > 0 else { return TokenAmount.amount(units, token: token) }
        return TokenAmount.amount(cents * step, token: token)
    }
}
