import SwiftUI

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
                }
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
        .onAppear { takeGiftsRoute() }
        .onReceive(NotificationCenter.default.publisher(for: .openGifts)) { _ in takeGiftsRoute() }
        .task {
            gifts.load()
            await manager.run()
        }
    }

    private func takeGiftsRoute() {
        guard GiftsRoute.pending else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard GiftsRoute.pending else { return }
            GiftsRoute.pending = false
            // already there: nothing to push; on Waiting Period: back first
            guard !showGifts else { return }
            if showWaiting {
                showWaiting = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { showGifts = true }
            } else {
                showGifts = true
            }
        }
    }

    /// `dot`: a red dot on its icon, as the dock's Wallet has (Kaspa on hold to send, owner 2026-12-14).
    private func row(title: LocalizedStringKey, systemImage: String, detail: String?, dot: Bool = false) -> some View {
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
            Image(systemName: "chevron.forward")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 20))
        .contentShape(RoundedRectangle(cornerRadius: 20))
    }
}

/// The waiting periods set up, each with what it holds, and the sends on hold.
struct WaitingPeriodsView: View {
    @ObservedObject private var manager = WaitingPeriodManager.shared
    @ObservedObject private var priceModel = KasPriceModel.shared
    @State private var sheet: Sheet?
    @State private var cancelling: WaitingPeriodManager.Hold?
    /// Sweep asked for, for this vault: its question first.
    @State private var sweeping: Int?
    @State private var problem: String?
    @State private var notice: String?
    @StateObject private var menu = PanelMenu()

    private enum Sheet: Identifiable {
        /// The Recovery Phrase first, then the delay (owner, 2026-12-14).
        case recovery
        case setUp
        case add(Int)
        case send(Int)
        /// To your own Chatting Address: the way out of a rule, through its wait like any other.
        case takeOut(Int)
        /// The Recovery Phrase typed in to cancel one withdrawal.
        case cancel(WaitingPeriodManager.Hold)
        /// The Recovery Phrase typed in to sweep the vault to the Safe Address.
        case sweep(Int)
        /// What a vault is, again: the bottom right's "?" (owner, 2026-12-14).
        case about

        var id: String {
            switch self {
            case .recovery: return "recovery"
            case .setUp: return "setUp"
            case .add(let wait): return "add\(wait)"
            case .send(let wait): return "send\(wait)"
            case .takeOut(let wait): return "takeOut\(wait)"
            case .cancel(let hold): return "cancel\(hold.txId)"
            case .sweep(let wait): return "sweep\(wait)"
            case .about: return "about"
            }
        }
    }

    private var hasKeys: Bool { VaultRecovery.keys(account: WalletManager.shared.currentWallet?.publicAddress) != nil }

    /// Create a Vault: the Recovery Phrase first, unless this account has one.
    private func create() {
        sheet = VaultRecovery.keys(account: WalletManager.shared.currentWallet?.publicAddress) == nil ? .recovery : .setUp
    }

    var body: some View {
        ScrollView {
            // a vault made before the Safe Address became quantum resistant has no keys this build can use: a new one
            if manager.waits.isEmpty || !hasKeys {
                intro
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    let waiting = manager.waiting
                    if !waiting.isEmpty {
                        header("On Hold")
                        ForEach(waiting) { holdCard($0) }
                    }
                    header("Timed Vaults")
                    ForEach(manager.waits, id: \.self) { ruleCard($0) }
                }
                .padding(16)
                .padding(.bottom, 96)
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            if manager.waits.isEmpty || !hasKeys, !WaitingPeriodManager.isComingSoon {
                SendContinueButton(title: "Create a Timed Vault", isEnabled: true) { create() }
            }
        }
        // another vault: a pill at the bottom middle, as Wallet's Transact (owner, 2026-12-14; a + at the top right before)
        .overlay(alignment: .bottom) {
            if hasKeys, !manager.waits.isEmpty {
                ZStack {
                    if !WaitingPeriodManager.isComingSoon, manager.waits.count < VaultRecovery.maxListedWaits { addVaultPill }
                    // the explanation the empty screen shows, again (owner, 2026-12-14)
                    HStack {
                        Spacer()
                        aboutButton
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }
        }
        .navigationTitle("Timed Vaults")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // the Safe Address and the history live behind it (owner, 2026-12-14)
            ToolbarItem(placement: .navigationBarTrailing) {
                if manager.safeAddress != nil || !manager.past.isEmpty {
                    NavigationLink { VaultDetailsView() } label: { Image(systemName: "info.circle") }
                        .accessibilityLabel(Text("Timed Vault Details"))
                }
            }
        }
        // left for another tab or section (Covenants is kept alive): its sheet goes, or it covered the screen a route
        // opened (audit 2026-12-07-3 L17)
        .onHubSectionLeft { sheet = nil }
        // on Wallet's stack onHubSectionLeft never fires: a route closes it (audit 2026-12-10 M4)
        .closesOnRoute { sheet = nil }
        .sheet(item: $sheet, onDismiss: { Task { await manager.run() } }) { sheet in
            switch sheet {
            case .recovery:
                VaultRecoverySetupView {
                    self.sheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.sheet = .setUp }
                }
            case .cancel(let hold):
                RecoveryPhraseEntryView(title: "Cancel the Send") { words in try await manager.cancel(hold, recoveryWords: words) }
            case .sweep(let wait):
                RecoveryPhraseEntryView(title: "Sweep to Safe Address") { words in
                    let swept = try await manager.sweep(wait, recoveryWords: words)
                    notice = String(format: AppLocalization.string("Swept %@ to your Safe Address."), WaitingPeriodText.amount(swept))
                }
            case .about:
                VStack(spacing: 0) {
                    SendStepHeader(titleText: Text("Timed Vaults"), onCancel: { self.sheet = nil })
                    ScrollView { intro }
                }
                .background(Color(.systemBackground).ignoresSafeArea())
            case .setUp: WaitingPeriodSetUpView()
            case .add(let wait): WaitingPeriodAddView(wait: wait)
            case .send(let wait): WaitingPeriodSendView(wait: wait, toSelf: false)
            case .takeOut(let wait): WaitingPeriodSendView(wait: wait, toSelf: true)
            }
        }
        .overlay { PanelMenuOverlay(menu: menu) }
        .panelQuestion("Cancel This Send?", note: cancelling.map {
            String(format: AppLocalization.string("%1$@ goes to your Safe Address and never reaches %2$@. You'll need your Recovery Phrase."),
                   WaitingPeriodText.amount($0.sompi), WaitingPeriodManager.title(of: $0))
        } ?? "", isPresented: Binding(get: { cancelling != nil }, set: { if !$0 { cancelling = nil } }), choices: [
            .init(title: "Cancel the Send", icon: "xmark.circle", isDestructive: true) { [hold = cancelling] in
                if let hold { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { sheet = .cancel(hold) } }
            },
            .init(title: "Let It Go Ahead", icon: "hourglass"),
        ])
        .panelQuestion("Sweep Everything to Your Safe Address?",
                       note: "Every withdrawal on hold is cancelled and everything in the vault goes to your Safe Address. Do this if your account's words may have leaked.",
                       isPresented: Binding(get: { sweeping != nil }, set: { if !$0 { sweeping = nil } }), choices: [
            .init(title: "Sweep to Safe Address", icon: "lock.shield", isDestructive: true) { [wait = sweeping] in
                if let wait { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { sheet = .sweep(wait) } }
            },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ])
        .panelNotice("That Didn't Work", $problem)
        .panelNotice("Timed Vault", $notice)
        // on Wallet's stack, never hidden in Kaspa Hub (audit 2026-12-10-2 L16)
        .task {
            while !Task.isCancelled {
                // nothing asked while K isn't active (audit 2026-12-10-2 L10)
                if UIApplication.shared.applicationState == .active { await manager.run() }
                await ForegroundBeat.sleepUntilNextBeat(offset: 3)
            }
        }
    }

    private func header(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.headline)
            .padding(.horizontal, 4)
            .padding(.top, 4)
    }

    private var aboutButton: some View {
        Button {
            Haptics.impact(.light)
            sheet = .about
        } label: {
            Image(systemName: "questionmark")
                .font(.scaled(size: 20, weight: .semibold))
                .foregroundColor(.accentColor)
                .frame(width: 56, height: 56)
                .background(
                    Circle()
                        .fill(.regularMaterial)
                        .overlay(Circle().stroke(KPalette.hairline, lineWidth: 0.8))
                        .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
                )
                .contentShape(Circle())
        }
        .buttonStyle(WalletSquarePressStyle())
        .accessibilityLabel(Text("What is a timed vault?"))
    }

    private var addVaultPill: some View {
        Button {
            Haptics.impact(.light)
            create()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "plus").font(.scaled(size: 19, weight: .semibold))
                Text("Add Timed Vault").font(.headline).lineLimit(1)
            }
            .foregroundColor(.accentColor)
            .padding(.horizontal, 24)
            .frame(minWidth: 200, minHeight: 56, maxHeight: 56)
            .background(
                Capsule()
                    .fill(.regularMaterial)
                    .overlay(Capsule().stroke(KPalette.hairline, lineWidth: 0.8))
                    .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(WalletSquarePressStyle())
    }

    private var intro: some View {
        VStack(spacing: 22) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 52, weight: .semibold))
                .foregroundColor(.accentColor)
                .frame(width: 124, height: 124)
                .background(Circle().fill(Color.accentColor.opacity(0.16)))
                .padding(.top, 28)
            Text("A Timed Vault for Your Kaspa")
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
            VStack(alignment: .leading, spacing: 16) {
                point("hourglass", "Every withdrawal from your vault waits first: 10 minutes, a day, up to a week.")
                point("key.fill", "Only your Recovery Phrase can cancel a withdrawal, or move everything to your Safe Address.")
                point("square.and.pencil", "Your Recovery Phrase is 12 words of its own. Write it down and keep it apart from your account's words.")
                point("checkmark.shield.fill", "If someone gets your account's words or your phone, they still can't get your Kaspa out before you stop them.")
            }
            .padding(18)
            .background(sendKaspaGlass(cornerRadius: 20))
            Text("Lose your Recovery Phrase and you can still take your Kaspa out, through the wait. Lose both phrases and nobody can.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 24)
    }

    private func point(_ icon: String, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundColor(.accentColor)
                .frame(width: 24)
            Text(text)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func worth(_ sompi: UInt64) -> String? {
        guard AppSettings.load().networkType == .mainnet, let price = priceModel.currentPriceUsd, price > 0 else { return nil }
        return formatFiatAmount(Double(sompi) / 100_000_000 * price, currency: priceModel.currentCurrency)
    }

    private func ruleCard(_ wait: Int) -> some View {
        let held = manager.balances[wait]
        let isEmpty = held == 0 && !manager.waiting.contains { $0.wait == wait }
        let left = manager.addressesLeft(wait)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: WaitingPeriodText.title(wait))
                    .font(.headline)
                Spacer(minLength: 4)
                if isEmpty {
                    PanelMenuDots(menu: menu) {
                        [.init(title: "Remove", icon: "trash", isDestructive: true) { manager.remove(wait: wait) }]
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
            if left == 0 || left <= WaitingPeriodManager.fewAddressesLeft {
                chainEndNote(left: left, holdsKaspa: (held ?? 0) > 0)
                    .padding(.top, 8)
            }
            HStack(spacing: 0) {
                if !WaitingPeriodManager.isComingSoon {
                    AddressCardActionButton(title: "Add Kaspa", systemImage: "plus", isDisabled: left == 0) { sheet = .add(wait) }
                }
                AddressCardActionButton(title: "Send", systemImage: "arrow.up", isDisabled: (held ?? 0) == 0) { sheet = .send(wait) }
                AddressCardActionButton(title: "Take Out", systemImage: "tray.and.arrow.up", isDisabled: (held ?? 0) == 0) { sheet = .takeOut(wait) }
                AddressCardActionButton(title: "Sweep", systemImage: "lock.shield", isDisabled: (held ?? 0) == 0 && !manager.waiting.contains { $0.wait == wait }) {
                    sweeping = wait
                }
            }
            .padding(.top, 12)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BalanceCardBackground())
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
                HStack(spacing: 6) {
                    Text("To").foregroundColor(.secondary)
                    Text(verbatim: WaitingPeriodManager.title(of: hold))
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.subheadline)
                ProgressView(value: min(1, max(0, context.date.timeIntervalSince(hold.startedAt) / Double(hold.wait))))
                    .tint(.orange)
                Text(verbatim: line(hold, now: context.date))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    Haptics.impact(.light)
                    cancelling = hold
                } label: {
                    Group {
                        if isBusy { ProgressView() } else { Text("Cancel the Send").font(.headline) }
                    }
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(Capsule().fill(Color.red.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(sendKaspaGlass(cornerRadius: 20))
        }
    }

    private func line(_ hold: WaitingPeriodManager.Hold, now: Date) -> String {
        if hold.isUnsure { return AppLocalization.string("Checking…") }
        guard let left = WaitingPeriodText.left(until: hold.leavesAt, now: now) else { return AppLocalization.string("Its wait is over. K is sending it.") }
        return String(format: AppLocalization.string("Leaves in %@"), left)
    }

}

/// What's behind the Vaults screen's top right (owner, 2026-12-14): the Safe Address and every withdrawal that ended.
struct VaultDetailsView: View {
    @ObservedObject private var manager = WaitingPeriodManager.shared
    @State private var movingFromSafe = false
    @State private var notice: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let safe = manager.safeAddress { safeCard(safe) }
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
        .navigationBarTitleDisplayMode(.inline)
        .closesOnRoute { movingFromSafe = false }
        .sheet(isPresented: $movingFromSafe, onDismiss: { Task { await manager.run() } }) {
            SafeAddressMoveView { _ in notice = AppLocalization.string("Moved from your Safe Address.") }
        }
        .panelNotice("Timed Vault", $notice)
    }

    /// The Safe Address: where a cancel or a sweep goes, the Recovery Phrase's own address.
    private func safeCard(_ address: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "lock.shield.fill").foregroundColor(.accentColor)
                Text("Safe Address").font(.headline)
                Spacer(minLength: 4)
                Button {
                    UIPasteboard.general.string = address
                    Haptics.success()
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
            Text("Only your Recovery Phrase can move Kaspa from here. It's a quantum-resistant address: its key stays hidden until it spends.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Haptics.impact(.light)
                movingFromSafe = true
            } label: {
                Label("Move from Safe Address", systemImage: "arrow.up.right")
                    .font(.subheadline.weight(.semibold))
            }
            .padding(.top, 4)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 20))
    }

    private func pastRow(_ hold: WaitingPeriodManager.Hold) -> some View {
        HStack(spacing: 14) {
            // cancelled: it went to the Safe Address, never back into the vault (owner, 2026-12-14)
            Image(systemName: hold.outcome == .sent ? "checkmark" : "lock.shield.fill")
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
                     : AppLocalization.string("Cancelled. Now in your Safe Address."))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Text(verbatim: (hold.endedAt ?? hold.pendingAt ?? hold.startedAt).formatted(.dateTime.month(.abbreviated).day().locale(AppLocalization.locale)))
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 18))
    }

}

/// How long every send should wait, then the Kaspa that goes under it.
struct WaitingPeriodSetUpView: View {
    @ObservedObject private var manager = WaitingPeriodManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var wait: Int?
    // a day to start with (owner, 2026-12-14: a wheel for days, hours and minutes, not a list of buttons)
    @State private var days = 1
    @State private var hours = 0
    @State private var minutes = 0

    private var picked: Int { days * 86_400 + hours * 3600 + minutes * 60 }

    /// Why Continue is off, or nil.
    private var problem: LocalizedStringKey? {
        if picked < WaitingPeriod.minimumWait { return "A wait is at least 10 minutes." }
        if picked > WaitingPeriod.maximumWait { return "A wait is at most 30 days." }
        if manager.waits.contains(picked) { return "You already have a vault with this wait." }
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
            if let wait {
                WaitingPeriodAddView(wait: wait).transition(.move(edge: .trailing))
            } else {
                SendStepScreen(title: Text("Timed Vault"), onCancel: { dismiss() }, canContinue: problem == nil, onContinue: {
                    Haptics.impact(.light)
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { wait = picked }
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

/// Kaspa from one of your addresses, under the rule.
struct WaitingPeriodAddView: View {
    let wait: Int
    @EnvironmentObject private var walletManager: WalletManager
    /// Where it goes now; nil until worked out.
    @State private var deposit: WaitingPeriodManager.Deposit?

    var body: some View {
        Group {
            if let wallet = walletManager.currentWallet, case .address(let address)? = deposit {
                WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: wallet.balanceSompi,
                                  prefillAddress: address, prefillName: WaitingPeriodText.title(wait), recipientIsFixed: true,
                                  fixedRecipient: .waitingPeriod,
                                  // before it leaves: K closed in the middle of it still shows where it went
                                  onWillSend: { WaitingPeriodManager.shared.add(wait: wait) })
            } else if deposit == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                StepChoiceSheet(title: "Timed Vault", question: deposit == .unreachable ? "Couldn't reach the network. Try again in a moment."
                                : deposit == .usedUp ? "This vault is used up. Make a new Timed Vault for more Kaspa."
                                : "Sign in again to do this.") { EmptyView() }
            }
        }
        .background(Color(.systemBackground))
        .task { if deposit == nil { deposit = await WaitingPeriodManager.shared.depositAddress(wait) } }
    }
}

/// A send from under the rule. `toSelf`: to your own Chatting Address.
struct WaitingPeriodSendView: View {
    let wait: Int
    let toSelf: Bool
    @EnvironmentObject private var walletManager: WalletManager

    var body: some View {
        if let wallet = walletManager.currentWallet {
            WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: WaitingPeriodManager.shared.balances[wait],
                              prefillAddress: toSelf ? wallet.publicAddress : nil,
                              prefillName: toSelf ? AppLocalization.string("Chatting Address") : nil, rule: wait)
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

/// Making the vault's Recovery Phrase: its 12 words once, three of them typed back, then its public key kept here and on
/// chain (sealed to the account's words, `VaultRecovery.record`). The words themselves are never kept.
struct VaultRecoverySetupView: View {
    var onDone: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var made: (words: [String], keys: VaultRecovery.Keys)?
    @State private var checking = false
    @State private var asked: [Int] = []
    @State private var typed: [String] = ["", "", ""]
    @State private var wrong = false
    @State private var saving = false
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Recovery Phrase"), onBack: checking ? { withAnimation { checking = false; wrong = false } } : nil,
                           onCancel: { dismiss() })
            if let made, checking {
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
            SendContinueButton(title: checking ? "Continue" : "I Wrote It Down",
                               isEnabled: made != nil && !saving && (!checking || typed.allSatisfy { !$0.isEmpty })) {
                if checking { save() } else { startCheck() }
            }
            .padding(.bottom, 8)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .interactiveDismissDisabled(saving)
        .task { if made == nil { made = VaultRecovery.make() } }
    }

    private func words(_ made: (words: [String], keys: VaultRecovery.Keys)) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            SendStepQuestion(text: "Write Down Your Recovery Phrase")
            Text("These 12 words cancel withdrawals and sweep your vault. K doesn't keep them. Write them down and keep them apart from your account's words.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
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
            .privacySensitive()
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
                Text("That's not the word. Look at what you wrote down.")
                    .font(.footnote)
                    .foregroundColor(.red)
            }
            if saving {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Saving your vault…").font(.subheadline).foregroundColor(.secondary)
                }
            }
        }
    }

    private func startCheck() {
        asked = Array((0..<VaultRecovery.wordCount).shuffled().prefix(3)).sorted()
        typed = ["", "", ""]
        wrong = false
        withAnimation { checking = true }
    }

    private func save() {
        guard let made, let account = WalletManager.shared.currentWallet?.publicAddress else { return }
        let right = zip(asked, typed).allSatisfy { made.words[$0.0] == $0.1.lowercased().trimmingCharacters(in: .whitespaces) }
        guard right else {
            Haptics.error()
            wrong = true
            return
        }
        wrong = false
        saving = true
        failure = nil
        // kept here first: the vault works at once; on chain so the words bring it back (tried again by K if this fails)
        VaultRecovery.setKeys(made.keys, account: account)
        Task {
            do {
                try await VaultRecovery.record(keys: made.keys)
            } catch {
                AppLog.log("[Vault] record not saved yet: %@", error.localizedDescription)
            }
            saving = false
            Haptics.success()
            onDone()
        }
    }
}

/// The vault's Recovery Phrase typed in, for one cancel or sweep: checked against the vault, then handed on and never kept.
struct RecoveryPhraseEntryView: View {
    let title: LocalizedStringKey
    /// Shown above the phrase (Move from Safe Address: where it goes).
    var header: () -> AnyView = { AnyView(EmptyView()) }
    var onWords: ([String]) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var slots = Array(repeating: "", count: VaultRecovery.wordCount)
    @State private var working = false
    @State private var failure: String?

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
                    Text(verbatim: "\(words.count)/\(VaultRecovery.wordCount)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundColor(allValid ? .green : .secondary)
                }
                SeedPhraseKeyboardView(words: $slots, wordCount: VaultRecovery.wordCount)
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
                dismiss()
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
    var onMoved: (String) -> Void
    @EnvironmentObject private var walletManager: WalletManager
    @State private var destination = ""

    var body: some View {
        RecoveryPhraseEntryView(title: "Move from Safe Address", header: {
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
                    if let wallet = walletManager.currentWallet {
                        Button("Chatting Address") { destination = wallet.publicAddress }
                    }
                }
                .font(.footnote.weight(.semibold))
            })
        }) { words in
            let txId = try await WaitingPeriodManager.shared.moveFromSafe(to: destination.trimmingCharacters(in: .whitespacesAndNewlines), recoveryWords: words)
            onMoved(txId)
        }
    }
}
