import SwiftUI
import UniformTypeIdentifiers

enum WaitingPeriodText {
    /// "1 day", in the app's language.
    static func length(_ seconds: Int) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = AppLocalization.locale
        let formatter = DateComponentsFormatter()
        formatter.calendar = calendar
        formatter.unitsStyle = .full
        // a wait picked on the wheel can be "1 day, 2 hours, 30 minutes" (owner, 2026-12-14); whole weeks stay weeks
        formatter.allowedUnits = seconds >= 604_800 && seconds % 604_800 == 0 ? [.weekOfMonth] : [.day, .hour, .minute]
        return formatter.string(from: TimeInterval(seconds)) ?? ""
    }

    /// How many of days, hours and minutes it names: one reads "10 Minute Wait", more "1 Day, 2 Hours Wait".
    private static func unitCount(_ seconds: Int) -> Int {
        guard !(seconds >= 604_800 && seconds % 604_800 == 0) else { return 1 }
        return [seconds / 86_400, seconds % 86_400 / 3600, seconds % 3600 / 60].filter { $0 > 0 }.count
    }

    /// A rule's name: "1 Day Wait".
    static func title(_ seconds: Int) -> String {
        let length = heading(seconds)
        // "10 Minute Wait"
        let isPlural = AppLocalization.locale.identifier.hasPrefix("en") && unitCount(seconds) == 1 && length.hasSuffix("s")
        return String(format: AppLocalization.string("%@ Wait"), isPlural ? String(length.dropLast()) : length)
    }

    /// The length where it stands alone: "1 Day".
    static func heading(_ seconds: Int) -> String {
        AppLocalization.locale.identifier.hasPrefix("en") ? length(seconds).capitalized : length(seconds)
    }

    /// "23 hours, 12 minutes"; nothing left is nil.
    static func left(until date: Date, now: Date) -> String? {
        let seconds = date.timeIntervalSince(now)
        guard seconds > 0 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = AppLocalization.locale
        let formatter = DateComponentsFormatter()
        formatter.calendar = calendar
        formatter.unitsStyle = .short
        formatter.maximumUnitCount = 2
        formatter.allowedUnits = seconds >= 86_400 ? [.day, .hour] : seconds >= 3600 ? [.hour, .minute] : [.minute]
        return formatter.string(from: max(60, seconds))
    }

    static func day(_ date: Date) -> String { KaspaGiftText.day(UInt64(max(0, date.timeIntervalSince1970) * 1000)) }

    static func amount(_ sompi: UInt64) -> String { "\(KaspaUnit.plain(sompi)) \(KaspaUnit.symbol)" }
}

/// Covenants (owner, 2026-12-04; a Kaspa Hub section since 2026-12-07, a Wallet square before): rules for your Kaspa
/// that the network itself keeps, a row for each kind. Kaspa Gifts
/// first (owner, 2026-12-07: the gifts you've given live here, so you can see the Kaspa under that covenant), then
/// Waiting Period once it's out or while it holds Kaspa.
struct MoneyRulesView: View {
    @ObservedObject private var manager = WaitingPeriodManager.shared
    @ObservedObject private var gifts = KaspaGiftManager.shared
    /// Kaspa Gifts asked for from a notification or a bell row (`GiftsRoute`).
    @State private var showGifts = false
    @State private var showWaiting = false
    @State private var showInheritance = false
    @ObservedObject private var inheritance = InheritanceManager.shared
    @EnvironmentObject private var settingsViewModel: SettingsViewModel

    var body: some View {
        let total = manager.totalSompi
        let showsWaiting = !WaitingPeriodManager.isComingSoon || manager.hasKaspaUnderRules
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Rules for your Kaspa that Kaspa's network itself keeps, so nobody can get around them.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                // pushed by state, so a route to Kaspa Gifts never stacks a second one (audit 2026-12-07-3 L17)
                Button { showGifts = true } label: {
                    row(title: "Kaspa Gifts", systemImage: "gift.fill",
                        detail: gifts.lockedSompi > 0
                            ? String(format: AppLocalization.string("%@ waiting to be opened"), WaitingPeriodText.amount(gifts.lockedSompi))
                            : gifts.sent.isEmpty ? nil : String(format: AppLocalization.string("%d Given"), gifts.sent.count))
                }
                .buttonStyle(.plain)
                if showsWaiting {
                    // the Vault (owner, 2026-12-14), where Waiting Period was
                    Button { showWaiting = true } label: {
                        row(title: "Timed Vaults", systemImage: "lock.shield.fill",
                            detail: total > 0 ? WaitingPeriodText.amount(total) : nil, dot: !manager.waiting.isEmpty)
                    }
                    .buttonStyle(.plain)
                    // (owner, 2026-12-16)
                    Button { showInheritance = true } label: {
                        row(title: "Inheritance Vaults", systemImage: "person.2.fill",
                            detail: inheritance.totalSompi > 0 ? WaitingPeriodText.amount(inheritance.totalSompi) : nil,
                            dot: inheritance.needsLook)
                    }
                    .buttonStyle(.plain)
                } else {
                    // on mainnet: there to see, marked Testnet Only, opening nothing (owner, 2026-12-20)
                    row(title: "Timed Vaults", systemImage: "lock.shield.fill", detail: nil, testnetOnly: true)
                    row(title: "Inheritance Vaults", systemImage: "person.2.fill", detail: nil, testnetOnly: true)
                }
                testnetSwitch
                    .padding(.top, 8)
            }
            .padding(16)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .navigationTitle("Covenants")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showGifts) {
            KaspaGiftsView()
        }
        .navigationDestination(isPresented: $showWaiting) {
            WaitingPeriodsView()
        }
        .navigationDestination(isPresented: $showInheritance) {
            InheritanceView()
        }
        .onAppear { takeGiftsRoute() }
        .onReceive(NotificationCenter.default.publisher(for: .openGifts)) { _ in takeGiftsRoute() }
        .task {
            gifts.load()
            await manager.run()
            await inheritance.run()
        }
    }

    private func takeGiftsRoute() {
        guard GiftsRoute.pending else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard GiftsRoute.pending else { return }
            GiftsRoute.pending = false
            // already there: nothing to push; on Waiting Period: back first
            guard !showGifts else { return }
            if showWaiting || showInheritance {
                showWaiting = false
                showInheritance = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { showGifts = true }
            } else {
                showGifts = true
            }
        }
    }

    /// Settings > Advanced's Testnet switch, here too (owner, 2026-12-20): the vaults are on Testnet only for now. As there,
    /// the switch applies when K opens next (`PendingNetworkSwitch`).
    private var testnetSwitch: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(
                get: { settingsViewModel.selectedNetworkType == .testnet },
                set: { on in
                    settingsViewModel.switchNetwork(to: on ? .testnet : .mainnet)
                    Haptics.success()
                }
            )) {
                Label("Testnet", systemImage: "testtube.2")
                    .font(.headline)
            }
            .tint(.orange)
            Text("Try Timed Vaults and Inheritance Vaults on Testnet, with Kaspa that has no value.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if settingsViewModel.selectedNetworkType != settingsViewModel.launchNetworkType {
                Label {
                    Text(settingsViewModel.selectedNetworkType == .testnet
                         ? LocalizedStringKey("Close K completely and open it again to finish switching to Testnet.")
                         : LocalizedStringKey("Close K completely and open it again to finish switching back to Mainnet."))
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .foregroundColor(.orange)
                }
                .font(.subheadline)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 20))
    }

    /// `dot`: a red dot on its icon, as the dock's Wallet has (Kaspa on hold to send, owner 2026-12-14).
    /// `testnetOnly`: shown on mainnet, dimmed with a Testnet Only tag and no chevron.
    private func row(title: LocalizedStringKey, systemImage: String, detail: String?, dot: Bool = false, testnetOnly: Bool = false) -> some View {
        HStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.title3.weight(.semibold))
                .foregroundColor(.accentColor)
                .frame(width: 48, height: 48)
                .background(Circle().fill(Color.accentColor.opacity(0.18)))
                .overlay(alignment: .topTrailing) { if dot { RedDot().offset(x: 3, y: -3) } }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                    .foregroundColor(.primary)
                if let detail {
                    Text(verbatim: detail)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.accentColor)
                        .monospacedDigit()
                }
            }
            Spacer(minLength: 4)
            if testnetOnly {
                Text("Testnet Only")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.orange.opacity(0.15)))
            } else {
                Image(systemName: "chevron.forward")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(testnetOnly ? 0.6 : 1)
        .background(sendKaspaGlass(cornerRadius: 20))
        .contentShape(RoundedRectangle(cornerRadius: 20))
        .accessibilityElement(children: .combine)
    }
}

/// The waiting periods set up, each with what it holds, and the sends on hold.
struct WaitingPeriodsView: View {
    @ObservedObject private var manager = WaitingPeriodManager.shared
    @ObservedObject private var priceModel = KasPriceModel.shared
    @State private var sheet: Sheet?
    @State private var cancelling: WaitingPeriodManager.Hold?
    /// Send It asked for, on one this phone didn't start.
    @State private var sendingNow: WaitingPeriodManager.Hold?
    @State private var sendProblem: String?
    /// Sweep asked for, for this vault: its question first.
    @State private var sweeping: VaultID?
    /// The vault whose history is open.
    @State private var opened: VaultID?
    @State private var showDetails = false
    @State private var showAddresses = false
    @State private var isScanning = false
    /// What a scan for past vaults had to say.
    @State private var scanResult: String?
    @StateObject private var menu = PanelMenu()

    private enum Sheet: Identifiable {
        /// The Recovery Phrase first, then the delay (owner, 2026-12-14).
        case recovery
        case setUp
        case add(VaultID)
        case send(VaultID)
        /// To a fresh quantum-protected address of yours: the way out of a rule, through its wait like any other.
        case takeOut(VaultID)
        /// The Recovery Phrase typed in to cancel one withdrawal.
        case cancel(WaitingPeriodManager.Hold)
        /// The Recovery Phrase typed in to send one now (owner, 2026-12-16).
        case hurry(WaitingPeriodManager.Hold)
        /// One back into its vault: the account's words are enough.
        case back(WaitingPeriodManager.Hold)
        /// The Recovery Phrase typed in to sweep the vault to the Safe Address.
        case sweep(VaultID)
        /// Their Reviews (owner, 2026-12-15): what goes on chain, from where to where, before it does.
        case delete(VaultID)
        /// A vault of a setup whose Recovery Phrase was let go of, to its Trusted Address.
        case escape(VaultID)
        case repair
        /// Everything let go of for a new Recovery Phrase (owner, 2026-12-16).
        case reset
        /// What a vault is, again: the button's How Timed Vaults Work (owner, 2026-12-14).
        case about

        var id: String {
            switch self {
            case .recovery: return "recovery"
            case .setUp: return "setUp"
            case .add(let vault): return "add\(vault.raw)"
            case .send(let vault): return "send\(vault.raw)"
            case .takeOut(let vault): return "takeOut\(vault.raw)"
            case .cancel(let hold): return "cancel\(hold.txId)"
            case .hurry(let hold): return "hurry\(hold.txId)"
            case .back(let hold): return "back\(hold.txId)"
            case .sweep(let vault): return "sweep\(vault.raw)"
            case .delete(let vault): return "delete\(vault.raw)"
            case .escape(let vault): return "escape\(vault.raw)"
            case .repair: return "repair"
            case .reset: return "reset"
            case .about: return "about"
            }
        }
    }

    private var hasVaults: Bool { !manager.vaults.isEmpty }
    private var canAdd: Bool {
        !WaitingPeriodManager.isComingSoon
            && manager.vaults.filter { $0.generation == manager.generation }.count < VaultRecovery.maxVaults
    }

    /// The addresses, the backup, Reset and what's past.
    private var hasDetails: Bool { manager.hasSetup || !manager.past.isEmpty }

    /// Create a Vault: the Recovery Phrase first, unless this account has one.
    private func create() {
        sheet = VaultRecovery.keys(account: WalletManager.shared.currentWallet?.publicAddress) == nil ? .recovery : .setUp
    }

    var body: some View {
        Group {
            if !hasVaults {
                intro.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if manager.isBackupGone { VaultBackupCard(isGone: true) { sheet = .reset } }
                        if manager.needsBackup { VaultBackupCard { sheet = .repair } }
                        // a stranger's coin at a hold address too, to put back or send to the Safe Address (audit 2026-12-21 M2)
                        let waiting = manager.waiting + manager.strays
                        if !waiting.isEmpty {
                            header("On Hold")
                            ForEach(waiting) { holdCard($0) }
                        }
                        ForEach(manager.left) { leftCard($0) }
                        ForEach(manager.vaults, id: \.self) { ruleCard($0) }
                        if manager.onSafe > 0 { safeRow }
                    }
                    .padding(16)
                    .padding(.bottom, 96)
                }
                .refreshable {
                    await manager.lookAgain()
                    _ = await manager.safeHoldings()
                }
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            if !hasVaults, !WaitingPeriodManager.isComingSoon {
                VaultActionsRoom(isLooking: !manager.hasSetup && !manager.hasLooked && !isScanning)
            }
        }
        // everything that isn't one vault's, in one button, with no vault yet too (owner, 2026-12-16 and 2026-12-17)
        .overlay(alignment: .bottom) {
            if hasVaults || !WaitingPeriodManager.isComingSoon || hasDetails {
                FloatingActionMenu(icon: "slider.horizontal.3", label: "Vault Actions", width: 280,
                                   pillTitle: isScanning ? "Scanning…" : "Vault Actions", items: options, isBusy: isScanning)
            }
        }
        .navigationTitle("Timed Vaults")
        .navigationBarTitleDisplayMode(.inline)
        // left for another tab or section (Covenants is kept alive): its sheet goes, or it covered the screen a route
        // opened (audit 2026-12-07-3 L17)
        .onHubSectionLeft { sheet = nil }
        .navigationDestination(isPresented: Binding(get: { opened != nil }, set: { if !$0 { opened = nil } })) {
            if let opened { VaultHistoryView(vault: opened) }
        }
        .navigationDestination(isPresented: $showDetails) { VaultDetailsView() }
        .navigationDestination(isPresented: $showAddresses) {
            VaultAddressesView(vaults: manager.vaults.map { vault in
                .init(id: vault.raw, title: WaitingPeriodText.title(vault.wait), lines: { await manager.addressLines(of: vault) }, balances: { try await manager.addressBalances(of: vault) })
            }, note: "All 1,000 addresses this vault can use. Opening this page checks them all, and any Kaspa found is part of your vault again. To add Kaspa, always use Receive.")
        }
        // on Wallet's stack onHubSectionLeft never fires: a route closes it (audit 2026-12-10 M4)
        .closesOnRoute { sheet = nil }
        .sheet(item: $sheet, onDismiss: { Task { await manager.run(); _ = await manager.safeHoldings() } }) { sheet in
            switch sheet {
            case .recovery:
                VaultRecoverySetupView {
                    self.sheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.sheet = .setUp }
                }
            case .cancel(let hold):
                VaultPhraseActionView(title: "Cancel the Send", make: { try await manager.planCancel(hold, recoveryWords: $0) }) { _, _ in self.sheet = nil }
            case .hurry(let hold):
                VaultPhraseActionView(title: "Speed Up", make: { try await manager.planHurry(hold, recoveryWords: $0) }) { _, _ in self.sheet = nil }
            case .back(let hold): action { try await manager.planBack(hold) }
            case .sweep(let vault):
                VaultPhraseActionView(title: "Sweep to Safe Address", make: { try await manager.planSweep(vault, recoveryWords: $0) }) { _, _ in self.sheet = nil }
            case .delete(let vault): action { try await manager.planDelete(vault) }
            case .escape(let vault): action { try await manager.planEscape(vault) }
            case .repair: action { try await manager.planRepair() }
            case .reset: VaultResetView()
            case .about:
                VStack(spacing: 0) {
                    SendStepHeader(titleText: Text("Timed Vaults"), onCancel: { self.sheet = nil })
                    intro.frame(maxHeight: .infinity, alignment: .top)
                }
                .background(Color(.systemBackground).ignoresSafeArea())
            case .setUp: WaitingPeriodSetUpView()
            case .add(let vault): WaitingPeriodReceiveView(vault: vault)
            case .send(let vault): WaitingPeriodSendView(vault: vault, toSelf: false)
            case .takeOut(let vault): WaitingPeriodSendView(vault: vault, toSelf: true)
            }
        }
        .overlay { PanelMenuOverlay(menu: menu) }
        .panelNotice("Scan for Past Vaults", $scanResult)
        .panelNotice("Not Sent Yet", $sendProblem)
        .panelQuestion("Send This Now?", note: sendingNow.map {
            String(format: AppLocalization.string($0.wasStartedHere ? "%1$@ goes to %2$@ and can't be cancelled after that."
                                                                    : "%1$@ goes to %2$@ and can't be cancelled after that. It wasn't started on this phone."),
                   WaitingPeriodText.amount($0.sompi), WaitingPeriodManager.title(of: $0))
        } ?? "", isPresented: Binding(get: { sendingNow != nil }, set: { if !$0 { sendingNow = nil } }), choices: [
            .init(title: "Send It", icon: "arrow.up") { [hold = sendingNow] in
                if let hold { Task { sendProblem = await manager.sendNow(hold) } }
            },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ])
        .panelQuestion(cancelling?.stray == true ? "Where should this Kaspa go?" : "Cancel This Send?", note: cancelling.map {
            $0.stray == true ? "" : String(format: AppLocalization.string("%1$@ never reaches %2$@. Put it back in the vault, or, if your account's words may have leaked, send it to a Safe Address with your Recovery Phrase."),
                   WaitingPeriodText.amount($0.sompi), WaitingPeriodManager.title(of: $0))
        } ?? "", isPresented: Binding(get: { cancelling != nil }, set: { if !$0 { cancelling = nil } }), choices: ([
            // none on the last rule: there's no address after it (audit 2026-12-21 L-Vaults)
            .init(title: "Put Back in Vault", icon: "arrow.uturn.backward") { [hold = cancelling] in if let hold { open(.back(hold)) } },
            .init(title: "Send to Safe Address", icon: "lock.shield", isDestructive: true) { [hold = cancelling] in if let hold { open(.cancel(hold)) } },
            cancelling?.stray == true ? .init(title: "Cancel", icon: "xmark", startsGroup: true)
                : .init(title: "Let It Go Ahead", icon: "hourglass", startsGroup: true),
        ] as [FloatingActionMenu.Item]).filter { $0.title != "Put Back in Vault" || (cancelling?.index ?? 0) < WaitingPeriod.chainLength - 1 })
        .panelQuestion("Sweep Everything to Your Safe Address?",
                       note: "Every withdrawal on hold is cancelled and everything in the vault goes to your Safe Address. Do this if your account's words may have leaked.",
                       isPresented: Binding(get: { sweeping != nil }, set: { if !$0 { sweeping = nil } }), choices: [
            .init(title: "Sweep to Safe Address", icon: "lock.shield", isDestructive: true) { [vault = sweeping] in
                if let vault { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { sheet = .sweep(vault) } }
            },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ])
        .onAppear { manager.isListShown = true }
        .onDisappear { manager.isListShown = false }
        // on Wallet's stack, never hidden in Kaspa Hub (audit 2026-12-10-2 L16)
        .task {
            var isFirst = true
            while !Task.isCancelled {
                // nothing asked while K isn't active (audit 2026-12-10-2 L10); after the first look, on the manager's own pace
                // (audit 2026-12-21 B8)
                if UIApplication.shared.applicationState == .active, isFirst || manager.isDueOnBeat {
                    isFirst = false
                    await manager.run()
                    _ = await manager.safeHoldings()
                }
                await ForegroundBeat.sleepUntilNextBeat(offset: 3)
            }
        }
    }

    /// A vault swept or a withdrawal cancelled reads 0 TKAS right above this (audit 2026-12-17): where it went. Details has the rest.
    private var safeRow: some View {
        Button {
            Haptics.impact(.light)
            showDetails = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill").font(.title3).foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Safe Address").font(.headline).foregroundColor(.primary)
                    Text("Move from Safe Address").font(.caption).foregroundColor(.secondary)
                }
                Spacer(minLength: 4)
                Text(verbatim: WaitingPeriodText.amount(manager.onSafe))
                    .font(.headline.monospacedDigit())
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundColor(.secondary)
            }
            .padding(18)
            .background(sendKaspaGlass(cornerRadius: 20))
        }
        .buttonStyle(.plain)
    }

    private func action(_ make: @escaping () async throws -> VaultPlan) -> some View {
        VaultActionView(make: make, onCancel: { sheet = nil }) { _, _ in sheet = nil }
    }

    /// After the panel it came from has gone.
    private func open(_ next: Sheet) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { sheet = next } }

    private func header(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.headline)
            .padding(.horizontal, 4)
            .padding(.top, 4)
    }

    private func scan() {
        guard !isScanning else { return }
        isScanning = true
        Task {
            let message = await vaultScanMessage { try await manager.scanForPast() }
            isScanning = false
            if let message { scanResult = message }
        }
    }

    private var options: [FloatingActionMenu.Item] {
        var items: [FloatingActionMenu.Item] = []
        if canAdd { items.append(.init(title: hasVaults ? "Add Timed Vault" : "Create a Timed Vault", icon: "plus") { create() }) }
        // with a setup on this phone its vaults are kept up with anyway
        if !manager.hasSetup, !WaitingPeriodManager.isComingSoon { items.append(.init(title: "Scan for Past Vaults", icon: "arrow.clockwise") { scan() }) }
        if hasDetails { items.append(.init(title: "Timed Vault Details", icon: "info.circle") { showDetails = true }) }
        if !manager.vaults.isEmpty { items.append(.init(title: "Vault Addresses", icon: "list.number") { showAddresses = true }) }
        // the empty screen is that page
        if hasVaults { items.append(.init(title: "How Timed Vaults Work", icon: "questionmark.circle") { sheet = .about }) }
        // always there with a setup: until everything is empty it says what isn't (owner, 2026-12-16; in Details before)
        if manager.hasSetup { items.append(.init(title: "Reset Timed Vaults", icon: "arrow.counterclockwise", startsGroup: true, isDestructive: true) { sheet = .reset }) }
        return items
    }

    /// What a Timed Vault is, on one screen with no scrolling (owner, 2026-12-15): the icon shrinks, then goes, on a smaller
    /// phone; only very large text ever scrolls.
    private var intro: some View {
        ViewThatFits(in: .vertical) {
            introPage(icon: 104)
            introPage(icon: 64)
            introPage(icon: 0)
            introPage(icon: 0, words: .footnote)
            introPage(icon: 0, words: .caption)
            introPage(icon: 0, words: .caption2)
            ScrollView { introPage(icon: 0, words: .caption2) }
        }
    }

    /// `words`: smaller ones for a small phone or a long language.
    private func introPage(icon size: CGFloat, words: Font = .subheadline) -> some View {
        let isTight = words != .subheadline
        return VStack(spacing: size > 70 ? 18 : isTight ? 8 : 12) {
            if size > 0 {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(width: size, height: size)
                    .background(Circle().fill(Color.accentColor.opacity(0.16)))
                    .padding(.top, size > 70 ? 12 : 4)
            }
            Text("A Timed Vault for Your Kaspa")
                .font(isTight ? .title3.weight(.bold) : .title2.weight(.bold))
                .multilineTextAlignment(.center)
            VStack(alignment: .leading, spacing: size > 70 ? 14 : isTight ? 5 : 10) {
                point("hourglass", "Every withdrawal waits first, from 10 minutes to 30 days.")
                point("key.fill", "Your 12-word Recovery Phrase can stop one, or send it right away. Keep it apart from your account's words.")
                point("checkmark.shield.fill", "Someone with your phone or your words can't get your Kaspa out before you stop them.")
                point("person.badge.shield.checkmark.fill", "If you lose your Recovery Phrase, everything can go to your Trusted Address.")
                point("smallcircle.filled.circle", "About 10 KAS is kept on chain as a backup, so your account's words alone restore your vaults. It comes back when you reset.")
            }
            .font(words)
            .padding(.horizontal, isTight ? 12 : 16)
            .padding(.vertical, isTight ? 10 : 16)
            .background(sendKaspaGlass(cornerRadius: 20))
        }
        .padding(.horizontal, 20)
        .padding(.bottom, isTight ? 4 : 12)
    }

    private func point(_ icon: String, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundColor(.accentColor)
                .frame(width: 24)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func worth(_ sompi: UInt64) -> String? {
        guard AppSettings.load().networkType == .mainnet, let price = priceModel.currentPriceUsd, price > 0 else { return nil }
        return formatFiatAmount(Double(sompi) / 100_000_000 * price, currency: priceModel.currentCurrency)
    }

    private func ruleCard(_ vault: VaultID) -> some View {
        let held = manager.balances[vault]
        let isWaiting = manager.waiting.contains { $0.vault == vault }
        let isEmpty = held == 0 && !isWaiting
        let left = manager.addressesLeft(vault)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: WaitingPeriodText.title(vault.wait))
                    .font(.headline)
                Spacer(minLength: 4)
                if isEmpty {
                    PanelMenuDots(menu: menu) {
                        [.init(title: "Delete for Good", icon: "trash", isDestructive: true) { open(.delete(vault)) }]
                    }
                }
            }
            // it moves on to an address nobody has seen the key of with every send, until the chain is used up: the last
            // one's key is on chain (owner, 2026-12-14)
            QuantumProtectionTag(state: left > 0 ? .protected : ((held ?? 0) > 0 ? .revealedWithFunds : .notProtected))
            Text(verbatim: held.map(WaitingPeriodText.amount) ?? "--")
                .font(.title.weight(.bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            if let held, let worth = worth(held) {
                Text(verbatim: worth)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            if left <= WaitingPeriodManager.fewAddressesLeft {
                chainEndNote(left: left, holdsKaspa: (held ?? 0) > 0)
                    .padding(.top, 8)
            }
            if manager.isRetired(vault) {
                if (held ?? 0) > 0 || isWaiting || (manager.retiredSafe[vault] ?? 0) > 0 {
                    Button {
                        Haptics.impact(.light)
                        sheet = .escape(vault)
                    } label: {
                        Text("Send to Trusted Address")
                        .font(.headline)
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(Capsule().fill(Color.accentColor))
                    }
                    .buttonStyle(.borderless)
                    .padding(.top, 12)
                }
            } else {
                HStack(spacing: 0) {
                    AddressCardActionButton(title: "Send", systemImage: "arrow.up", isDisabled: (held ?? 0) == 0) { sheet = .send(vault) }
                    if !WaitingPeriodManager.isComingSoon {
                        AddressCardActionButton(title: "Receive", systemImage: "arrow.down", isDisabled: left == 0) { sheet = .add(vault) }
                    }
                    AddressCardActionButton(title: "Take Out", systemImage: "tray.and.arrow.up", isDisabled: (held ?? 0) == 0) { sheet = .takeOut(vault) }
                    AddressCardActionButton(title: "Sweep", systemImage: "lock.shield", isDisabled: (held ?? 0) == 0 && !isWaiting && !manager.isMissingKaspa(vault)) { sweeping = vault }
                }
                .padding(.top, 12)
            }
            HStack(spacing: 4) {
                Spacer()
                Text("Tap to View History")
                Image(systemName: "chevron.forward")
                    .font(.caption2.weight(.semibold))
                Spacer()
            }
            .font(.caption.weight(.semibold))
            .foregroundColor(.accentColor)
            .padding(.top, 8)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BalanceCardBackground())
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onTapGesture {
            Haptics.impact(.light)
            opened = vault
        }
        .accessibilityAction(named: Text("Tap to View History")) { opened = vault }
    }

    /// Near the end of a vault's 1,000 addresses, and once it's used up (owner, 2026-12-14): one address goes with every send.
    private func chainEndNote(left: Int, holdsKaspa: Bool) -> some View {
        let usedUp = left == 0
        let text: String = usedUp
            ? AppLocalization.string(holdsKaspa
                ? "This vault is used up, and its last address's key is on chain. Sweep its Kaspa to your Safe Address, and make a new Timed Vault."
                : "This vault is used up. Make a new Timed Vault for more Kaspa.")
            : String(format: AppLocalization.string(left == 1
                ? "Last address left: the next send must send everything. Make a new Timed Vault soon."
                : "%d addresses left: each send uses one. Make a new Timed Vault soon."), left)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(usedUp && holdsKaspa ? .red : .orange)
            Text(verbatim: text)
                .font(.caption)
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill((usedUp && holdsKaspa ? Color.red : Color.orange).opacity(0.14)))
    }

    private func holdCard(_ hold: WaitingPeriodManager.Hold) -> some View {
        TimelineView(.everyMinute) { context in
            let isBusy = manager.busy.contains(hold.txId)
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: WaitingPeriodText.amount(hold.sompi))
                        .font(.title2.weight(.bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Spacer(minLength: 8)
                    Image(systemName: "hourglass").foregroundColor(.orange)
                }
                if hold.stray == true {
                    Text("Someone else sent this here. It isn't a withdrawal of yours, and it's yours to move.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack(spacing: 6) {
                        Text("To").foregroundColor(.secondary)
                        Text(verbatim: WaitingPeriodManager.title(of: hold))
                            .fontWeight(.semibold)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(.subheadline)
                }
                // someone else's coin on the hold address: no countdown and no alarm, only a way to move it (audit 2026-12-21 review)
                if hold.stray != true {
                    ProgressView(value: min(1, max(0, context.date.timeIntervalSince(hold.startedAt) / Double(hold.wait))))
                        .tint(.orange)
                    Text(verbatim: line(hold, now: context.date))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !hold.wasStartedHere, hold.stray != true {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                        Text("This wasn't started on this phone. If it wasn't you, cancel it now.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.footnote.weight(.semibold))
                }
                HStack(spacing: 10) {
                    // who it was for isn't known: it can only come back
                    if hold.isKnown {
                        // K never lets through by itself what it didn't start (audit 2026-12-17 V1)
                        // nor what a stop was tried on (audit 2026-12-20 M10)
                        if !hold.letsThroughBySelf, hold.leavesAt <= context.date {
                            holdButton("Send It", tint: .accentColor, isBusy: false) { sendingNow = hold }
                        } else {
                            holdButton("Speed Up", tint: .accentColor, isBusy: false) { sheet = .hurry(hold) }
                        }
                    }
                    if hold.stray == true {
                        holdButton("Move It", tint: .accentColor, isBusy: isBusy) { cancelling = hold }
                    } else {
                        holdButton("Cancel", tint: .red, isBusy: isBusy) { cancelling = hold }
                    }
                }
                .disabled(isBusy)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(sendKaspaGlass(cornerRadius: 20))
        }
    }

    /// One that's gone: nothing can stop it any more.
    private func leftCard(_ hold: WaitingPeriodManager.Hold) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ProgressView()
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: WaitingPeriodText.amount(hold.sompi)).font(.headline).monospacedDigit()
                Text("It left your vault. K is finding out where it went.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 20))
    }

    private func holdButton(_ title: LocalizedStringKey, tint: Color, isBusy: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            Group {
                if isBusy { ProgressView() } else { Text(title).font(.headline).lineLimit(1).minimumScaleFactor(0.7) }
            }
            .foregroundColor(tint)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(Capsule().fill(tint.opacity(0.14)))
        }
        .buttonStyle(.plain)
    }

    private func line(_ hold: WaitingPeriodManager.Hold, now: Date) -> String {
        guard hold.isKnown else { return AppLocalization.string("K can't find who this was for. Put it back in the vault, then send it again.") }
        if hold.isUnsure { return AppLocalization.string("Checking…") }
        guard let left = WaitingPeriodText.left(until: hold.leavesAt, now: now) else {
            return AppLocalization.string(hold.letsThroughBySelf ? "Its wait is over. K is sending it." : "Its wait is over, so it can leave at any moment.")
        }
        return String(format: AppLocalization.string("Leaves in %@"), left)
    }

}

/// One vault's page (owner, 2026-12-15): what it holds and every transaction it ever had, as any address's history, across
/// all the addresses its chain has used and its withdrawals.
struct VaultHistoryView: View {
    let vault: VaultID
    @ObservedObject private var manager = WaitingPeriodManager.shared
    @State private var moves: [WaitingPeriodManager.VaultMove]
    @State private var incomplete = false
    @State private var isLoading = false
    @State private var target: KaspaFullTransactionResponse?
    /// The one it's on now; it moves on after every withdrawal.
    @State private var address: String?

    init(vault: VaultID) {
        self.vault = vault
        _address = State(initialValue: WaitingPeriodManager.shared.knownAddress(vault))
        // the last list read, drawn at once while a fresh read runs
        _moves = State(initialValue: WaitingPeriodManager.shared.knownHistory(of: vault) ?? [])
    }

    var body: some View {
        VStack(spacing: 0) {
            // the full address too, as Manage Addresses' history has it (owner, 2026-12-15)
            KaspaAddressBalanceCard(label: WaitingPeriodText.title(vault.wait), address: address, sompi: manager.balances[vault] ?? 0)
            List {
                if isLoading && moves.isEmpty {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                } else if moves.isEmpty && incomplete {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Could not load transactions.")
                            .foregroundColor(.secondary)
                        Button("Try Again") { Task { await load() } }
                            .font(.subheadline.weight(.semibold))
                    }
                } else if moves.isEmpty {
                    Text("No transactions yet.")
                        .foregroundColor(.secondary)
                } else {
                    if incomplete {
                        Text("Some transactions could not be loaded. Pull to refresh to try again.")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                    ForEach(moves) { move in
                        Button {
                            Haptics.impact(.light)
                            target = move.tx
                        } label: {
                            row(move)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .refreshable { await load() }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.inline)
        .transactionActionsPanel($target, address: "", row: { _ in .moved }) { tx in
            guard let url = AppSettings.load().kaspaExplorer.txURL(for: tx.transactionId) else { return }
            KaChatLinkRouter.openAnywhere(url)
        }
        .task(id: manager.addressesLeft(vault)) { address = await manager.currentAddress(vault) }
        .task {
            isLoading = true
            // the push lands first, as an address's page does
            try? await Task.sleep(nanoseconds: 420_000_000)
            await load()
        }
    }

    private func load() async {
        isLoading = true
        let read = await manager.history(of: vault)
        // a read that failed with nothing keeps what's shown
        if read.complete || !read.moves.isEmpty { moves = read.moves }
        incomplete = !read.complete
        isLoading = false
        address = await manager.currentAddress(vault)
    }

    private func title(_ kind: WaitingPeriodManager.VaultMove.Kind) -> LocalizedStringKey {
        switch kind {
        case .received: return "Received"
        case .started: return "Withdrawal Started"
        case .sent: return "Sent"
        case .cancelled: return "Withdrawal Cancelled"
        case .swept: return "Swept"
        case .escaped: return "Sent"
        case .moved: return "Moved"
        case .back: return "Put Back in Vault"
        }
    }

    /// Where it went, under the title.
    private func place(_ move: WaitingPeriodManager.VaultMove) -> String? {
        switch move.kind {
        case .received: return nil
        case .started, .sent:
            guard let to = move.to else { return nil }
            let name = WalletManager.shared.ownAddressLabel(for: to)
                ?? ContactsManager.shared.getContact(byAddress: to).map { ContactsManager.shared.displayName(for: $0) }
                ?? "\(to.prefix(12))...\(to.suffix(6))"
            return String(format: AppLocalization.string("To %@"), name)
        case .cancelled, .swept: return String(format: AppLocalization.string("To %@"), AppLocalization.string("Safe Address"))
        case .escaped: return String(format: AppLocalization.string("To %@"), AppLocalization.string("Trusted Address"))
        // its key was shown: the rest went along to the next address, still in the vault
        case .moved: return AppLocalization.string("To the vault's next address")
        // straight to the address the vault is on now, which may be several on (owner, 2026-12-21)
        case .back: return AppLocalization.string("To the vault's current address")
        }
    }

    private func row(_ move: WaitingPeriodManager.VaultMove) -> some View {
        let isIn = move.kind == .received
        let stays = move.kind == .started || move.kind == .moved || move.kind == .back
        let tint: Color = isIn ? .green : move.kind == .started ? .orange : stays ? .secondary : .red
        let icon = isIn ? "arrow.down.circle.fill" : move.kind == .started ? "hourglass.circle.fill"
            : stays ? "arrow.left.arrow.right.circle.fill" : "arrow.up.circle.fill"
        return HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title(move.kind))
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(tint)
                if let place = place(move) {
                    Text(verbatim: place)
                        .font(.caption2.weight(.medium))
                        .foregroundColor(.orange)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Text(verbatim: move.tx.transactionId)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let blockTime = move.tx.blockTime, blockTime > 0 {
                    Text(Date(timeIntervalSince1970: Double(blockTime) / 1000).formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(verbatim: "\(stays ? "" : isIn ? "+" : "-")\(KaspaUnit.plain(move.sompi)) \(KaspaUnit.symbol)")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundColor(tint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .layoutPriority(1)
                if let fee = move.tx.feeText() {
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
        .contentShape(Rectangle())
    }
}

/// What's behind the Vaults screen's top right (owner, 2026-12-14): the Safe Address and every withdrawal that ended.
struct VaultDetailsView: View {
    @ObservedObject private var manager = WaitingPeriodManager.shared
    private enum Sheet: String, Identifiable {
        case moveFromSafe
        /// I Lost My Recovery Phrase (owner, 2026-12-15): everything to the Trusted Address, then the reset.
        case escape
        case repair
        case reset
        var id: String { rawValue }
    }
    @State private var sheet: Sheet?
    /// The Safe Addresses holding Kaspa; nil until a node answered.
    @State private var onSafe: [(address: String, sompi: UInt64)]?
    /// "Copied", after either copy button (owner, 2026-12-15).
    @State private var toastMessage: String?
    @State private var toastToken = UUID()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if manager.hasSetup { safeCard }
                if let trusted = manager.trustedAddress { trustedCard(trusted) }
                // only when a backup coin is missing and couldn't be paid for again (owner, 2026-12-15: a vault is always
                // made with its backup, so there's nothing to say when it's there)
                if manager.isBackupGone { VaultBackupCard(isGone: true) { sheet = .reset } }
                if manager.needsBackup { VaultBackupCard { sheet = .repair } }
                if manager.hasSetup || !manager.vaults.isEmpty { backupLink }
                Text("History")
                    .font(.headline)
                    .padding(.horizontal, 4)
                    .padding(.top, 4)
                let past = manager.past
                if past.isEmpty {
                    Text("No history yet.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 4)
                } else {
                    ForEach(past) { pastRow($0) }
                }
            }
            .padding(16)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .navigationTitle("Timed Vault Details")
        // whether the backup is all there
        .task {
            await manager.checkBackup()
        }
        // again on the beat while it's up, and after anything done here
        .task(id: sheet == nil) {
            while !Task.isCancelled {
                if UIApplication.shared.applicationState == .active, let read = await manager.safeHoldings(), !Task.isCancelled { onSafe = read }
                await ForegroundBeat.sleepUntilNextBeat(offset: 5)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .closesOnRoute { sheet = nil }
        .sheet(item: $sheet, onDismiss: { Task { await manager.run() } }) { sheet in
            switch sheet {
            case .moveFromSafe:
                SafeAddressMoveView { self.sheet = nil }
            case .escape:
                action({ try await manager.planEscape(nil) }) { allSent in
                    // only once nothing is left behind
                    if allSent { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.sheet = .reset } }
                }
            case .repair: action { try await manager.planRepair() }
            case .reset: VaultResetView()
            }
        }
        .toast(message: toastMessage)
    }

    /// The Kaspa kept on chain for the vaults, and its addresses.
    private var backupLink: some View {
        VaultBackupLink(detail: "Your Kaspa kept on chain so your words restore your vaults, and its addresses.") { VaultBackupView() }
    }

    private func action(_ make: @escaping () async throws -> VaultPlan, then: @escaping (Bool) -> Void = { _ in }) -> some View {
        VaultActionView(make: make, onCancel: { sheet = nil }) { _, allSent in
            sheet = nil
            then(allSent)
        }
    }

    private func copy(_ address: String) {
        UIPasteboard.general.string = address
        Haptics.success()
        let token = UUID()
        toastToken = token
        withAnimation(.easeOut(duration: 0.2)) { toastMessage = AppLocalization.string("Copied") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token { withAnimation(.easeIn(duration: 0.2)) { toastMessage = nil } }
        }
    }

    /// Where I Lost My Recovery Phrase sends everything, and the button itself.
    private func trustedCard(_ address: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "person.badge.shield.checkmark.fill").foregroundColor(.accentColor)
                Text("Trusted Address").font(.headline)
                Spacer(minLength: 4)
                Button {
                    copy(address)
                } label: {
                    Image(systemName: "doc.on.doc").font(.subheadline.weight(.semibold))
                }
                .accessibilityLabel(Text("Copy Address"))
            }
            Text(verbatim: address)
                .font(.caption.monospaced())
                .foregroundColor(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Text("If your Recovery Phrase is lost, your account's words can send everything in your vaults here at once, and nowhere else.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Haptics.impact(.light)
                sheet = .escape
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                    Text("I Lost My Recovery Phrase")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.orange)
            }
            .padding(.top, 4)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 20))
    }

    /// What cancels and sweeps put on Safe Addresses (owner, 2026-12-16: a new one every time, all from the Recovery Phrase):
    /// the total, and each one holding some.
    private var safeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "lock.shield.fill").foregroundColor(.accentColor)
                Text("Safe Address").font(.headline)
                Spacer(minLength: 4)
                Text(verbatim: onSafe.map { WaitingPeriodText.amount($0.reduce(UInt64(0)) { $0.addingSaturated($1.sompi) }) } ?? "--")
                    .font(.headline.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            ForEach(onSafe ?? [], id: \.address) { held in
                HStack(alignment: .top, spacing: 10) {
                    Text(verbatim: held.address)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button {
                        copy(held.address)
                    } label: {
                        Image(systemName: "doc.on.doc").font(.subheadline.weight(.semibold))
                    }
                    .accessibilityLabel(Text("Copy Address"))
                }
            }
            Text("Every cancel or sweep goes to a new Safe Address from your Recovery Phrase. Only that phrase can move Kaspa from there, or your account's words to your Trusted Address.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Haptics.impact(.light)
                sheet = .moveFromSafe
            } label: {
                Label("Move from Safe Address", systemImage: "arrow.up.right")
                    .font(.subheadline.weight(.semibold))
            }
            .disabled(onSafe?.isEmpty ?? false)
            .padding(.top, 4)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 20))
    }

    /// A tap opens what ended it (the cancel or the send) in the explorer set in Settings, K Explorer by default (owner,
    /// 2026-12-15); the hold's own transaction while the end isn't known yet.
    private func pastRow(_ hold: WaitingPeriodManager.Hold) -> some View {
        Button {
            guard let url = AppSettings.load().kaspaExplorer.txURL(for: hold.endTxId ?? hold.txId) else { return }
            Haptics.impact(.light)
            KaChatLinkRouter.openAnywhere(url)
        } label: {
            pastRowContent(hold)
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("View in Explorer"))
    }

    private func pastRowContent(_ hold: WaitingPeriodManager.Hold) -> some View {
        HStack(spacing: 14) {
            // cancelled: it went to the Safe Address, never back into the vault (owner, 2026-12-14)
            Image(systemName: hold.outcome == .sent ? "checkmark" : hold.outcome == .escaped ? "arrow.up.forward"
                  : hold.outcome == .back ? "arrow.uturn.backward" : "lock.shield.fill")
                .font(.headline)
                .foregroundColor(.secondary)
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color.secondary.opacity(0.18)))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: WaitingPeriodText.amount(hold.sompi))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                Text(verbatim: hold.outcome == .sent
                     ? String(format: AppLocalization.string("Sent to %@"), WaitingPeriodManager.title(of: hold))
                     : hold.outcome == .escaped ? AppLocalization.string("Sent to your Trusted Address.")
                     : hold.outcome == .back ? AppLocalization.string("Put back in your vault.")
                     : AppLocalization.string("Cancelled. Now in your Safe Address."))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Text(verbatim: (hold.endedAt ?? hold.pendingAt ?? hold.startedAt).formatted(.dateTime.month(.abbreviated).day().locale(AppLocalization.locale)))
                .font(.caption)
                .foregroundColor(.secondary)
            Image(systemName: "chevron.forward")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary.opacity(0.6))
        }
        .contentShape(Rectangle())
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 18))
    }

}

/// How long every send should wait, then the Kaspa that goes under it.
struct WaitingPeriodSetUpView: View {
    @ObservedObject private var manager = WaitingPeriodManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var made: VaultID?
    // a day to start with (owner, 2026-12-14: a wheel for days, hours and minutes, not a list of buttons)
    @State private var days = 1
    @State private var hours = 0
    @State private var minutes = 0
    /// The wait picked: the Review of its backup coin (owner, 2026-12-15: restorable from the start, and nothing paid unseen).
    @State private var reviewing: Int?
    /// Who pays its backup coin, asked after the wait (owner, 2026-12-16): nothing picked to start with.
    @State private var choosingPayer = false
    @State private var payers: [SpendingAddressEntry] = []
    @State private var loadedPayers = false
    @State private var payerIndex: Int?
    @State private var isSending = false

    private var picked: Int { days * 86_400 + hours * 3600 + minutes * 60 }

    /// Why Continue is off, or nil.
    private var problem: LocalizedStringKey? {
        if picked < WaitingPeriod.minimumWait { return "A wait is at least 10 minutes." }
        if picked > WaitingPeriod.maximumWait { return "A wait is at most 30 days." }
        if manager.vaults.contains(where: { $0.wait == picked }) { return "You already have a vault with this wait." }
        return nil
    }

    private static func detail(_ wait: Int) -> LocalizedStringKey {
        switch wait {
        case ..<3600: return "Catch a wrong address or amount."
        case ..<43_200: return "Time to look again."
        case ..<86_400: return "Sleep on it."
        case ..<259_200: return "A good fit for savings."
        case ..<604_800: return "For Kaspa you rarely move."
        default: return "For Kaspa you plan to leave alone."
        }
    }

    /// "3 days", "12 hr", "45 min": a wheel's rows, in the app's language.
    private static func row(_ value: Int, _ unit: NSCalendar.Unit) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = AppLocalization.locale
        let formatter = DateComponentsFormatter()
        formatter.calendar = calendar
        formatter.unitsStyle = .short
        formatter.allowedUnits = [unit]
        formatter.zeroFormattingBehavior = .pad
        let seconds = unit == .day ? 86_400 : unit == .hour ? 3600 : 60
        return formatter.string(from: TimeInterval(value * seconds)) ?? "\(value)"
    }

    var body: some View {
        ZStack {
            if let made {
                WaitingPeriodReceiveView(vault: made).transition(.move(edge: .trailing))
            } else if let wait = reviewing, let payerIndex {
                VaultActionView(make: { try await manager.planCreate(wait: wait, payerIndex: payerIndex) }, onBack: { withAnimation { reviewing = nil } }, onCancel: { dismiss() },
                                onBusy: { isSending = $0 }, onChangeFrom: { withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { reviewing = nil } }) { plan, allSent in
                    guard allSent, let vault = plan.made else { return dismiss() }
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { made = vault }
                }
                .transition(.move(edge: .trailing))
            } else if choosingPayer {
                payerStep.transition(.move(edge: .trailing))
            } else {
                SendStepScreen(title: Text("Timed Vault"), onCancel: { dismiss() }, canContinue: problem == nil, onContinue: {
                    Haptics.impact(.light)
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { choosingPayer = true }
                }) {
                    VStack(alignment: .leading, spacing: 18) {
                        SendStepQuestion(text: "How long should every withdrawal wait?")
                        HStack(spacing: 0) {
                            wheel($days, 0...30, .day)
                            wheel($hours, 0...23, .hour)
                            wheel($minutes, 0...59, .minute)
                        }
                        .frame(height: 200)
                        .background(sendKaspaGlass(cornerRadius: 18))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: picked > 0 ? WaitingPeriodText.heading(picked) : "–")
                                .font(.headline)
                            if let problem {
                                Text(problem)
                                    .font(.subheadline)
                                    .foregroundColor(.red)
                            } else {
                                Text(Self.detail(picked))
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .background(sendKaspaGlass(cornerRadius: 18))
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                }
                .transition(.move(edge: .leading))
            }
        }
        // only Cancel closes it until the vault is made (owner, 2026-12-15), never a swipe down; a route still may, unless
        // something is going out
        .interactiveDismissDisabled(made == nil)
        .idleSendSheet(busy: made != nil || isSending)
    }

    private var canPay: Bool { payers.contains { $0.index == payerIndex && $0.balanceSompi >= WaitingPeriodManager.markerPayerSompi } }

    private var payerStep: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Backup"), onBack: { withAnimation { choosingPayer = false } }, onCancel: { dismiss() })
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SendStepQuestion(text: "Which address pays for this vault's backup?")
                    Text("This small coin stays on chain so your account's words can always find this vault. It comes back when you delete the vault.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    VaultPayerList(payers: payers.filter { $0.balanceSompi >= WaitingPeriodManager.markerPayerSompi }, isLoaded: loadedPayers,
                                   needs: WalletOnly.word("You need around 1 %@ in an address that is not your Chatting Address."), payerIndex: $payerIndex)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            SendContinueButton(title: "Review", isEnabled: canPay) {
                let chosen = picked
                withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { reviewing = chosen }
            }
            .padding(.bottom, 8)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        // the balances, again on the shared beat while it's up, so Kaspa sent to one shows (audit 2026-12-20: its own 10 s timer before)
        .task {
            while !Task.isCancelled {
                if !loadedPayers || UIApplication.shared.applicationState == .active {
                    payers = await manager.backupPayers()
                    loadedPayers = true
                }
                await ForegroundBeat.sleepUntilNextBeat(offset: 4)
            }
        }
    }

    private func wheel(_ value: Binding<Int>, _ range: ClosedRange<Int>, _ unit: NSCalendar.Unit) -> some View {
        Picker("", selection: value) {
            ForEach(range, id: \.self) { n in
                Text(verbatim: Self.row(n, unit)).tag(n)
            }
        }
        .pickerStyle(.wheel)
        .labelsHidden()
        .frame(maxWidth: .infinity)
        // wheels side by side take each other's touches unless clipped
        .clipped()
        .contentShape(Rectangle())
    }
}

/// The addresses that can pay a vault's backup, the one picked checked; with none, what's needed and the way to Manage
/// Addresses, where Kaspa is moved between them (owner, 2026-12-15).
struct VaultPayerList: View {
    let payers: [SpendingAddressEntry]
    let isLoaded: Bool
    /// Said when none holds enough, the ticker in its %@; nil: the screen says it already.
    let needs: String?
    @Binding var payerIndex: Int?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if !isLoaded {
            ProgressView().frame(maxWidth: .infinity)
        } else if payers.isEmpty {
            if let needs {
                Text(verbatim: String(format: AppLocalization.string(needs), KaspaUnit.symbol))
                    .font(.body.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            // a chat-only account has no Manage Addresses to go to
            if !ChatOnly.isOn {
                Button {
                    Haptics.impact(.light)
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { ManageAddressesRoute.open() }
                } label: {
                    Text("Go to Manage Addresses")
                        .font(.headline)
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(Capsule().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
            }
        }
        ForEach(payers) { payer in
            let isPicked = payerIndex == payer.index
            Button {
                Haptics.impact(.light)
                payerIndex = payer.index
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                        .foregroundColor(isPicked ? .accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        // the balance under the name: beside it, a long one cut the name to "Address…" (2026-12-17)
                        Text(verbatim: payer.label ?? payer.displayTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(verbatim: "\(KaspaUnit.plain(payer.balanceSompi)) \(KaspaUnit.symbol)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        // the whole of it, cut once in the middle to whatever room there is
                        Text(verbatim: payer.address)
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(sendKaspaGlass(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(isPicked ? Color.accentColor : .clear, lineWidth: 1.5))
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isPicked ? .isSelected : [])
        }
    }
}

/// A vault's Receive (owner, 2026-12-15: Add Kaspa, a send from inside the vault, before): the address Kaspa goes to now,
/// its QR code and what the vault holds. It moves on after every withdrawal, so it's worked out each time. Paying it from
/// Wallet's Send leaves the Chatting Address out (`WithdrawKaspaView.paysOwnVault`).
struct WaitingPeriodReceiveView: View {
    let vault: VaultID
    @ObservedObject private var manager = WaitingPeriodManager.shared
    @Environment(\.dismiss) private var dismiss
    /// Where it goes now; nil until worked out.
    @State private var deposit: WaitingPeriodManager.Deposit?
    /// Add Kaspa: a send here from one of K's own addresses (owner, 2026-12-15).
    @State private var isAdding = false
    /// The vault's place and balance when `deposit` was worked out: another phone's withdrawal moves it on while this is
    /// up, so it's worked out again when either changes, and again right before Add Kaspa (vault test 2026-12-20).
    @State private var shownFor: String?
    @EnvironmentObject private var walletManager: WalletManager

    private var stateKey: String { "\(manager.currentIndex(vault))|\(manager.balances[vault].map(String.init) ?? "-")" }

    private func workOut() async {
        let key = stateKey
        deposit = await manager.depositAddress(vault)
        shownFor = key
    }

    var body: some View {
        Group {
            if case .address(let address)? = deposit {
                NavigationStack {
                    AddressReceiveView(
                        title: AppLocalization.string("Receive Kaspa"), address: address, addressLabel: WaitingPeriodText.title(vault.wait),
                        balanceLine: manager.balances[vault].map(WaitingPeriodText.amount),
                        notes: [
                            ReceiveNotes.kaspaOnly,
                            ReceiveNote(kind: .info, text: AppLocalization.string("What arrives here can only leave after this vault's wait. That goes for you too.")),
                            ReceiveNote(kind: .warning, text: AppLocalization.string("This address changes after every withdrawal. Don't use it once you've deleted this vault.")),
                        ],
                        icon: { KaspaLogoIcon() }, choices: { EmptyView() }
                    )
                    .environment(\.receiveFitsScreen, true)
                    .safeAreaInset(edge: .bottom) {
                        Button {
                            Haptics.impact(.light)
                            // where it goes at this moment, never where it went when this opened
                            Task {
                                await workOut()
                                if case .address = deposit { isAdding = true }
                            }
                        } label: {
                            Label("Add Kaspa", systemImage: "plus")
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
                    // any address of the account but the Chatting Address (`paysOwnVault`)
                    .sheet(isPresented: $isAdding, onDismiss: { Task { await manager.refresh(); await workOut() } }) {
                        if let wallet = walletManager.currentWallet {
                            WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: wallet.balanceSompi,
                                              prefillAddress: address, prefillName: WaitingPeriodText.title(vault.wait), recipientIsFixed: true)
                        }
                    }
                    .closesOnRoute { isAdding = false }
                    .navigationTitle("Receive Kaspa")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
                }
                // what arrives shows while it's up
                .task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 8_000_000_000)
                        guard !Task.isCancelled else { return }
                        if UIApplication.shared.applicationState == .active {
                            await manager.refresh()
                            if !isAdding, stateKey != shownFor { await workOut() }
                        }
                    }
                }
            } else if deposit == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                StepChoiceSheet(title: "Timed Vault", question: deposit == .unreachable ? "Couldn't reach the network. Try again in a moment."
                                : deposit == .usedUp ? "This vault is used up. Make a new Timed Vault for more Kaspa."
                                : deposit == .backingUp ? "This vault's backup is still on its way to the network. Receive opens by itself once it's there."
                                : deposit == .notBackedUp ? "Part of your vaults' backup isn't on chain, so your account's words alone wouldn't bring them all back."
                                : "Sign in again to do this.") { EmptyView() }
            }
        }
        .background(Color(.systemBackground))
        .task {
            // for as long as this is up: its backup may take a moment to land, the network may be back in one (audit 2026-12-31-2 L)
            while !Task.isCancelled {
                if deposit == nil || deposit == .backingUp || deposit == .unreachable || deposit == .notBackedUp { await workOut() }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await AppActiveGate.untilActive()
            }
        }
    }
}

/// A send from under the rule. `toSelf` (Take Out): to a fresh quantum-protected address of this account, never its
/// Chatting Address (owner, 2026-12-15).
struct WaitingPeriodSendView: View {
    let vault: VaultID
    let toSelf: Bool
    @EnvironmentObject private var walletManager: WalletManager
    @State private var own: String?
    @State private var failed = false

    var body: some View {
        Group {
            if let wallet = walletManager.currentWallet, !toSelf || own != nil {
                WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: WaitingPeriodManager.shared.balances[vault],
                                  prefillAddress: own,
                                  prefillName: toSelf ? AppLocalization.string("Fresh Quantum-Resistant Address") : nil, rule: vault)
            } else if failed {
                StepChoiceSheet(title: "Take Out", question: "Couldn't reach the network. Try again in a moment.") { EmptyView() }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(.systemBackground))
        .task {
            guard toSelf, own == nil else { return }
            own = await WaitingPeriodManager.shared.freshTakeOutAddress()
            failed = own == nil
        }
    }
}

/// Under "On Hold": when it leaves, and that it can still be stopped.
struct WaitingPeriodOutcome: View {
    let hold: WaitingPeriodManager.Hold

    var body: some View {
        VStack(spacing: 8) {
            Text(verbatim: String(format: AppLocalization.string("Leaves %@"), WaitingPeriodText.day(hold.leavesAt)))
                .font(.headline)
            Text("Changed your mind? Cancel it in Wallet > Covenants before then. K sends it on when it's open after that, and reminds you.")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Vault: the Recovery Phrase (owner, 2026-12-14)

/// Setting up Timed Vaults: who pays for the backup, the Trusted Address (before the phrase, owner, 2026-12-17: nobody writes
/// one down only to find they have no address yet), the Recovery Phrase's 12 words once, three of them typed back, then the
/// Review. The public keys and the Trusted Address are kept on this phone (`VaultRecovery.setKeys`). The words themselves are never kept.
struct VaultRecoverySetupView: View {
    var onDone: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var made: (words: [String], keys: VaultRecovery.Keys)?
    @State private var checking = false
    @State private var asked: [Int] = []
    @State private var typed: [String] = ["", "", ""]
    @State private var wrong = false
    @State private var failure: String?
    /// The phrase as a SeedQR, to keep on a KasSigner and scan back in when it's needed (owner, 2026-12-15).
    @State private var showSeedQR = false
    /// Testnet's Copy was just tapped.
    @State private var copiedWords = false
    /// Before the words: where everything goes if the phrase is ever lost (owner, 2026-12-15).
    @State private var choosingTrusted = false
    @State private var trustedText = ""
    /// Read from the field itself: kept apart, typing fast left an earlier letter's on screen (audit 2026-12-17).
    private var trustedProblem: String? {
        guard let account = WalletManager.shared.currentWallet?.publicAddress,
              !trustedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return VaultRecovery.trustedScript(for: trustedText, account: account).problem
    }
    @State private var scanningTrusted = false
    /// First, the address that pays for the backup (owner, 2026-12-15: a vault is always restorable, and that's checked
    /// before anything else, so nobody gets to the end unable to pay). Its data coins go out at Save Vault, the last step.
    @State private var choosingPayer = true
    @State private var payers: [SpendingAddressEntry] = []
    @State private var loadedPayers = false
    @State private var payerIndex: Int?
    /// The Review of the backup: what pays, and every coin (owner, 2026-12-15).
    @State private var reviewing: VaultRecovery.Keys?
    /// Change on that Review (owner, 2026-12-15): the payers again, and who paid before, for Back.
    @State private var changingPayer = false
    @State private var payerBefore: Int?
    @State private var isSending = false
    /// What the paying address must hold: less what a try that stopped left on chain (audit 2026-12-16 VA-4).
    @State private var needs = WaitingPeriodManager.backupMostSompi
    @State private var showScreenshotWarning = false

    var body: some View {
        ZStack {
            if reviewing != nil, changingPayer {
                payerChange.transition(.move(edge: .leading))
            } else if let keys = reviewing, let payerIndex {
                // the vault is saved once its backup is all on chain: never one that can't be restored
                VaultActionView(make: { try await WaitingPeriodManager.shared.planBackup(keys: keys, payerIndex: payerIndex) },
                                onBack: { withAnimation { reviewing = nil } }, onCancel: { dismiss() },
                                onBusy: { isSending = $0 },
                                onChangeFrom: {
                                    payerBefore = payerIndex
                                    withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { changingPayer = true }
                                }) { _, allSent in
                    // a backup that didn't all go never moves setup on: it's finished or given back (audit 2026-12-20)
                    if allSent { onDone() } else { dismiss() }
                }
                    .transition(.move(edge: .trailing))
            } else {
                steps.transition(.move(edge: .leading))
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        // only Cancel closes it (owner, 2026-12-15): a swipe down lost the words being written down
        .interactiveDismissDisabled()
        .idleSendSheet(busy: isSending)
        // one that stopped halfway isn't taken back while it's being gone on with
        .onAppear { WaitingPeriodManager.shared.isSettingUp = true }
        .onDisappear { WaitingPeriodManager.shared.isSettingUp = false }
        // iOS can't stop a screenshot, only say so afterwards, as the account's backup steps do (audit 2026-12-16 S7)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
            if made != nil, !showSeedQR, !choosingPayer, !checking, !choosingTrusted, reviewing == nil { showScreenshotWarning = true }
        }
        .panelNotice("Delete That Screenshot", Binding(
            get: { showScreenshotWarning ? "A screenshot of your 12 or 24 words can end up online. Delete it from your photos and write the words on paper instead." : nil },
            set: { if $0 == nil { showScreenshotWarning = false } }
        ))
    }

    /// Another address to pay the backup, from its Review: Continue works the Review out again, Back leaves it as it was.
    private var payerChange: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Backup"), onBack: {
                payerIndex = payerBefore
                withAnimation { changingPayer = false }
            }, onCancel: { dismiss() })
            ScrollView {
                backupStep
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
            }
            SendContinueButton(title: "Continue", isEnabled: canPay) {
                withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { changingPayer = false }
            }
            .padding(.bottom, 8)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
    }

    private var steps: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text(choosingPayer ? "Backup" : choosingTrusted ? "Trusted Address" : "Recovery Phrase"),
                           onBack: choosingPayer ? nil
                               : choosingTrusted ? { withAnimation { choosingTrusted = false; choosingPayer = true } }
                               : checking ? { withAnimation { checking = false; wrong = false } }
                               : { withAnimation { choosingTrusted = true } },
                           onCancel: { dismiss() })
            if choosingPayer {
                ScrollView {
                    backupStep
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                }
            } else if choosingTrusted {
                ScrollView {
                    trustedStep
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                }
            } else if let made, checking {
                // the words typed on K's own keyboard, only real words (owner, 2026-12-14: as importing an account)
                check(made)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .frame(maxHeight: .infinity, alignment: .top)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let made {
                            words(made)
                        } else {
                            ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
                        }
                        failureText
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
            }
            SendContinueButton(title: choosingPayer ? "Continue" : choosingTrusted ? "Continue" : checking ? "Continue" : "I Wrote It Down",
                               isEnabled: made != nil && (choosingPayer ? canPay
                                                                     : choosingTrusted ? trustedScript != nil && canPay
                                                                     : !checking || typed.allSatisfy { !$0.isEmpty })) {
                if choosingPayer { withAnimation { choosingPayer = false; choosingTrusted = true } }
                else if choosingTrusted {
                    dismissSystemKeyboard()
                    withAnimation { choosingTrusted = false }
                } else if checking { checkWords() } else { startCheck() }
            }
            .padding(.bottom, 8)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .task { if made == nil { made = VaultRecovery.make() } }
        .sheet(isPresented: $scanningTrusted) {
            QRScannerView { scanned in
                // the address alone: a QR may carry "?amount=" after it
                trustedText = String(scanned.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "?").first ?? "")
                scanningTrusted = false
            }
        }
    }

    /// The Trusted Address typed, when it will do: its script.
    private var trustedScript: Data? {
        guard let account = WalletManager.shared.currentWallet?.publicAddress,
              !trustedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return VaultRecovery.trustedScript(for: trustedText, account: account).script
    }

    private var trustedStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            SendStepQuestion(text: "Choose a Trusted Address")
            Text("If you ever lose your Recovery Phrase, your account's words can send everything in this vault here, and nowhere else. Use an address this account's words can't reach, like your KasSigner's or another wallet's. It can't be changed later.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // the whole address, never scrolled inside the field (owner, 2026-12-15)
            TextField(AppLocalization.string("kaspa:…"), text: $trustedText, axis: .vertical)
                .font(.subheadline.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .lineLimit(1...8)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .background(sendKaspaGlass(cornerRadius: 12))
            HStack(spacing: 10) {
                Button {
                    if let pasted = UIPasteboard.general.string { trustedText = pasted.trimmingCharacters(in: .whitespacesAndNewlines) }
                } label: {
                    Label("Paste", systemImage: "doc.on.clipboard").font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
                Button { scanningTrusted = true } label: {
                    Label("Scan QR", systemImage: "qrcode.viewfinder").font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
            }
            if let trustedProblem {
                Text(verbatim: trustedProblem)
                    .font(.footnote)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            failureText
        }
    }

    private func words(_ made: (words: [String], keys: VaultRecovery.Keys)) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            SendStepQuestion(text: "Write Down Your Recovery Phrase")
            Text("These 12 words cancel withdrawals and sweep your vault. K doesn't keep them. Write them down and keep them apart from your account's words.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SecureView {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    ForEach(Array(made.words.enumerated()), id: \.offset) { index, word in
                        HStack(spacing: 8) {
                            Text(verbatim: "\(index + 1)")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                                .frame(width: 22, alignment: .trailing)
                            Text(verbatim: word)
                                .font(.body.monospaced().weight(.semibold))
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 10)
                        .padding(.horizontal, 12)
                        .background(sendKaspaGlass(cornerRadius: 12))
                    }
                }
            }
            .privacySensitive()
            // testnet only (owner, 2026-12-17), to try vaults without writing words down: never on mainnet, where the
            // phrase is never put on the clipboard
            if AppSettings.activeNetwork == .testnet {
                Button {
                    // this phone only, and gone after a minute: a phrase left on the clipboard reaches every app and synced device (audit 2026-12-20)
                    UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: SeedPhrase.numbered(made.words)]],
                                                  options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
                    Haptics.success()
                    copiedWords = true
                    Task {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        copiedWords = false
                    }
                } label: {
                    Label(copiedWords ? "Copied" : "Copy", systemImage: copiedWords ? "checkmark" : "doc.on.doc")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
            }
            Button {
                showSeedQR = true
            } label: {
                Label("Show SeedQR for KasSigner", systemImage: "qrcode")
                    .font(.subheadline.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .sheet(isPresented: $showSeedQR) {
                SeedQRView(words: made.words, hasPassphrase: false,
                           warning: "This code is your vault's Recovery Phrase. Anyone who scans it can sweep your vault and take it. Show it only to your KasSigner.")
            }
        }
    }

    @ViewBuilder private var failureText: some View {
        if let failure {
            Text(verbatim: failure)
                .font(.footnote)
                .foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func check(_ made: (words: [String], keys: VaultRecovery.Keys)) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SendStepQuestion(text: "Check Your Recovery Phrase")
            Text("Tap each box and type that word from what you wrote down, to be sure your copy is right.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SeedPhraseKeyboardView(words: $typed, wordCount: asked.count, slotNumbers: asked.map { $0 + 1 })
            failureText
            if wrong {
                Text("Those aren't the words. Look at what you wrote down.")
                    .font(.footnote)
                    .foregroundColor(.red)
            }
        }
    }

    private func startCheck() {
        asked = Array((0..<VaultRecovery.wordCount).shuffled().prefix(3)).sorted()
        typed = ["", "", ""]
        wrong = false
        withAnimation { checking = true }
    }

    /// The three words right: on to the backup's Review.
    private func checkWords() {
        guard let made else { return }
        let right = zip(asked, typed).allSatisfy { made.words[$0.0] == $0.1.lowercased().trimmingCharacters(in: .whitespaces) }
        guard right else {
            Haptics.error()
            wrong = true
            return
        }
        wrong = false
        guard let keys else {
            // an address that won't do any more: picked again
            withAnimation { checking = false; choosingTrusted = true }
            return
        }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { reviewing = keys }
    }

    private var keys: VaultRecovery.Keys? {
        guard let made, let trusted = trustedScript else { return nil }
        var keys = made.keys
        keys.trusted = trusted
        return keys
    }

    private var canPay: Bool {
        guard let payerIndex, let payer = payers.first(where: { $0.index == payerIndex }) else { return false }
        return payer.balanceSompi >= needs
    }

    private func loadPayers() async {
        needs = await WaitingPeriodManager.shared.backupNeeds()
        payers = await WaitingPeriodManager.shared.backupPayers()
        loadedPayers = true
        // the fullest that can pay, to start with
        if payerIndex == nil || !payers.contains(where: { $0.index == payerIndex }) {
            payerIndex = payers.first(where: { $0.balanceSompi >= needs })?.index ?? payers.first?.index
        }
    }

    private var backupStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            SendStepQuestion(text: "Back Up Your Vault")
            // one clear line (owner, 2026-12-15); the check itself is `backupMostSompi`
            Text(String(format: AppLocalization.string("You need around 15 %@ in an address that is not your Chatting Address."), KaspaUnit.symbol))
                .font(.body.weight(.medium))
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
            VaultPayerList(payers: payers.filter { $0.balanceSompi >= needs }, isLoaded: loadedPayers, needs: nil, payerIndex: $payerIndex)
        }
        // the balances, again on the shared beat while it's up, so Kaspa sent here shows (audit 2026-12-20)
        .task {
            while !Task.isCancelled {
                if !loadedPayers || UIApplication.shared.applicationState == .active { await loadPayers() }
                await ForegroundBeat.sleepUntilNextBeat(offset: 4)
            }
        }
    }
}

/// The vault's Recovery Phrase typed in, for one cancel or sweep: checked against the vault, then handed on and never kept.
struct RecoveryPhraseEntryView: View {
    let title: LocalizedStringKey
    /// Shown above the phrase (Move from Safe Address: where it goes).
    var header: () -> AnyView = { AnyView(EmptyView()) }
    /// False: what comes next is in the same sheet (its Review).
    var dismisses = true
    var onWords: ([String]) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var slots = Array(repeating: "", count: VaultRecovery.wordCount)
    @State private var working = false
    @State private var failure: String?
    /// A SeedQR of the phrase, scanned from KasSigner (owner, 2026-12-15).
    @State private var showScanner = false
    @State private var showScreenshotWarning = false

    private var words: [String] { slots.map { $0.lowercased().trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    private var allValid: Bool { words.count == VaultRecovery.wordCount && words.allSatisfy { BIP39.shared.isValidWord($0) } }

    var body: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text(title), onCancel: { dismiss() })
            // typed on K's own keyboard, only real words (owner, 2026-12-14: as importing an account)
            VStack(alignment: .leading, spacing: 12) {
                header()
                SendStepQuestion(text: "Enter Your Recovery Phrase")
                HStack {
                    Text("Type the 12 words of your vault's Recovery Phrase.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button { paste() } label: {
                        Label("Paste", systemImage: "doc.on.clipboard").font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button { showScanner = true } label: {
                        Label("Scan", systemImage: "qrcode.viewfinder").font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(Text("Scan SeedQR"))
                    Text(verbatim: "\(words.count)/\(VaultRecovery.wordCount)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundColor(allValid ? .green : .secondary)
                }
                SecureView { SeedPhraseKeyboardView(words: $slots, wordCount: VaultRecovery.wordCount) }
                    .privacySensitive()
                if let failure {
                    Text(verbatim: failure)
                        .font(.footnote)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxHeight: .infinity, alignment: .top)
            SendContinueButton(title: "Continue", isEnabled: allValid && !working) { go() }
                .padding(.bottom, 8)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .interactiveDismissDisabled(working)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
            if !words.isEmpty { showScreenshotWarning = true }
        }
        .panelNotice("Delete That Screenshot", Binding(
            get: { showScreenshotWarning ? "A screenshot of your 12 or 24 words can end up online. Delete it from your photos and write the words on paper instead." : nil },
            set: { if $0 == nil { showScreenshotWarning = false } }
        ))
        .fullScreenCover(isPresented: $showScanner) {
            SeedQRScannerView { scanned in
                // a Recovery Phrase is 12 words: a 24-word code is an account's, not this
                guard scanned.count == VaultRecovery.wordCount else {
                    failure = AppLocalization.string("Type the 12 words of your vault's Recovery Phrase.")
                    return
                }
                failure = nil
                slots = scanned
            }
        }
    }

    /// A phrase on the clipboard fills the boxes; the clipboard is cleared either way, as importing an account does.
    private func paste() {
        guard let raw = UIPasteboard.general.string else { failure = AppLocalization.string("Nothing to paste."); return }
        UIPasteboard.general.string = ""
        let pasted = raw.lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".)")) }
            .filter { !$0.isEmpty && !$0.allSatisfy(\.isNumber) }
        guard pasted.count == VaultRecovery.wordCount, pasted.allSatisfy({ BIP39.shared.isValidWord($0) }) else {
            failure = AppLocalization.string("Type the 12 words of your vault's Recovery Phrase.")
            return
        }
        failure = nil
        slots = pasted
    }

    private func go() {
        working = true
        failure = nil
        let words = words
        Task {
            do {
                try await onWords(words)
                Haptics.success()
                slots = Array(repeating: "", count: VaultRecovery.wordCount)
                if dismisses { dismiss() }
            } catch {
                Haptics.error()
                failure = UserFacingError.message(for: error)
            }
            working = false
        }
    }
}

/// Kaspa out of the Safe Address (owner, 2026-12-14): where it goes, then the Recovery Phrase, typed in and never kept. The
/// Safe Address is quantum resistant, so most Kaspa wallets can't open it: K does, with the phrase.
struct SafeAddressMoveView: View {
    var onDone: () -> Void
    @State private var destination = ""
    @State private var reserving = false

    var body: some View {
        VaultPhraseActionView(title: "Move from Safe Address", header: {
            AnyView(VStack(alignment: .leading, spacing: 8) {
                Text("Where should it go?")
                    .font(.subheadline.weight(.semibold))
                TextField("kaspa:…", text: $destination)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())
                    .padding(12)
                    .background(sendKaspaGlass(cornerRadius: 12))
                HStack(spacing: 10) {
                    Button("Paste") { destination = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? destination }
                    // never the Chatting Address: it would tie it to the vault (owner, 2026-12-15)
                    Button("Fresh Quantum-Resistant Address") {
                        reserving = true
                        Task {
                            if let fresh = await WaitingPeriodManager.shared.freshTakeOutAddress() { destination = fresh }
                            reserving = false
                        }
                    }
                    .disabled(reserving)
                }
                .font(.footnote.weight(.semibold))
            })
        }, make: { words in
            try await WaitingPeriodManager.shared.planMoveFromSafe(to: destination.trimmingCharacters(in: .whitespacesAndNewlines), recoveryWords: words)
        }) { _, _ in onDone() }
    }
}
