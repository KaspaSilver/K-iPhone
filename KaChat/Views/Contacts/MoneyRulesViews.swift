import SwiftUI

enum WaitingPeriodText {
    /// "1 day", in the app's language.
    static func length(_ seconds: Int) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = AppLocalization.locale
        let formatter = DateComponentsFormatter()
        formatter.calendar = calendar
        formatter.unitsStyle = .full
        formatter.allowedUnits = seconds >= 604_800 ? [.weekOfMonth] : seconds >= 86_400 ? [.day] : seconds >= 3600 ? [.hour] : [.minute]
        return formatter.string(from: TimeInterval(seconds)) ?? ""
    }

    /// A rule's name: "1 Day Wait".
    static func title(_ seconds: Int) -> String {
        let length = heading(seconds)
        // "10 Minute Wait"
        let isPlural = AppLocalization.locale.identifier.hasPrefix("en") && length.hasSuffix("s")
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
                    Button { showWaiting = true } label: {
                        row(title: "Waiting Period", systemImage: "hourglass",
                            detail: total > 0 ? WaitingPeriodText.amount(total) : nil)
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

    private func row(title: LocalizedStringKey, systemImage: String, detail: String?) -> some View {
        HStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.title3.weight(.semibold))
                .foregroundColor(.accentColor)
                .frame(width: 48, height: 48)
                .background(Circle().fill(Color.accentColor.opacity(0.18)))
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
    @State private var problem: String?
    @StateObject private var menu = PanelMenu()

    private enum Sheet: Identifiable {
        case setUp
        case add(Int)
        case send(Int)
        /// To your own Chatting Address: the way out of a rule, through its wait like any other.
        case takeOut(Int)

        var id: String {
            switch self {
            case .setUp: return "setUp"
            case .add(let wait): return "add\(wait)"
            case .send(let wait): return "send\(wait)"
            case .takeOut(let wait): return "takeOut\(wait)"
            }
        }
    }

    var body: some View {
        ScrollView {
            if manager.waits.isEmpty {
                intro
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    let waiting = manager.waiting
                    if !waiting.isEmpty {
                        header("On Hold")
                        ForEach(waiting) { holdCard($0) }
                    }
                    header("Your Waiting Periods")
                    ForEach(manager.waits, id: \.self) { ruleCard($0) }
                    let past = manager.past
                    if !past.isEmpty {
                        header("History")
                        ForEach(past) { pastRow($0) }
                    }
                }
                .padding(16)
                .padding(.bottom, 80)
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            if manager.waits.isEmpty, !WaitingPeriodManager.isComingSoon {
                SendContinueButton(title: "Set Up a Waiting Period", isEnabled: true) { sheet = .setUp }
            }
        }
        .navigationTitle("Waiting Period")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if !WaitingPeriodManager.isComingSoon, !manager.waits.isEmpty, manager.waits.count < WaitingPeriod.choices.count {
                    Button { sheet = .setUp } label: { Image(systemName: "plus") }
                        .accessibilityLabel(Text("Set Up a Waiting Period"))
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
            case .setUp: WaitingPeriodSetUpView()
            case .add(let wait): WaitingPeriodAddView(wait: wait)
            case .send(let wait): WaitingPeriodSendView(wait: wait, toSelf: false)
            case .takeOut(let wait): WaitingPeriodSendView(wait: wait, toSelf: true)
            }
        }
        .overlay { PanelMenuOverlay(menu: menu) }
        .panelQuestion("Cancel This Send?", note: cancelling.map {
            String(format: AppLocalization.string("%1$@ goes back under your %2$@ and never reaches %3$@."),
                   WaitingPeriodText.amount($0.sompi), WaitingPeriodText.title($0.wait), WaitingPeriodManager.title(of: $0))
        } ?? "", isPresented: Binding(get: { cancelling != nil }, set: { if !$0 { cancelling = nil } }), choices: [
            .init(title: "Cancel the Send", icon: "xmark.circle", isDestructive: true) { [hold = cancelling] in if let hold { cancel(hold) } },
            .init(title: "Let It Go Ahead", icon: "hourglass"),
        ])
        .panelNotice("That Didn't Work", $problem)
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

    private var intro: some View {
        VStack(spacing: 22) {
            Image(systemName: "hourglass")
                .font(.system(size: 52, weight: .semibold))
                .foregroundColor(.accentColor)
                .frame(width: 124, height: 124)
                .background(Circle().fill(Color.accentColor.opacity(0.16)))
                .padding(.top, 28)
            Text("Time to Change Your Mind")
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
            VStack(alignment: .leading, spacing: 16) {
                point("lock.fill", "Put some Kaspa under a waiting period: 10 minutes, a day, up to a week.")
                point("hourglass", "Every send from it waits that long first. Nothing can skip the wait.")
                point("xmark.circle.fill", "Wrong address, or it wasn't you? Cancel it before it leaves and the Kaspa comes back.")
                point("checkmark.circle.fill", "When the wait is over, K sends it on the next time it's open.")
            }
            .padding(18)
            .background(sendKaspaGlass(cornerRadius: 20))
            Text("It protects against mistakes and against someone using your phone. It can't protect you from someone who has your 12 or 24 words.")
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
            // it moves on to an address nobody has seen the key of with every send
            QuantumProtectionTag(state: .protected)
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
            HStack(spacing: 0) {
                if !WaitingPeriodManager.isComingSoon {
                    AddressCardActionButton(title: "Add Kaspa", systemImage: "plus") { sheet = .add(wait) }
                }
                AddressCardActionButton(title: "Send", systemImage: "arrow.up", isDisabled: (held ?? 0) == 0) { sheet = .send(wait) }
                AddressCardActionButton(title: "Take Out", systemImage: "tray.and.arrow.up", isDisabled: (held ?? 0) == 0) { sheet = .takeOut(wait) }
            }
            .padding(.top, 12)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BalanceCardBackground())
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

    private func pastRow(_ hold: WaitingPeriodManager.Hold) -> some View {
        HStack(spacing: 14) {
            Image(systemName: hold.outcome == .sent ? "checkmark" : "arrow.uturn.backward")
                .font(.headline)
                .foregroundColor(.secondary)
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color.secondary.opacity(0.18)))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: WaitingPeriodText.amount(hold.sompi))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                Text(verbatim: String(format: AppLocalization.string(hold.outcome == .sent ? "Sent to %@" : "Cancelled, was for %@"), WaitingPeriodManager.title(of: hold)))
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

    private func cancel(_ hold: WaitingPeriodManager.Hold) {
        Task {
            do {
                try await manager.cancel(hold)
                Haptics.success()
            } catch {
                Haptics.error()
                problem = UserFacingError.message(for: error)
            }
        }
    }
}

/// How long every send should wait, then the Kaspa that goes under it.
struct WaitingPeriodSetUpView: View {
    @ObservedObject private var manager = WaitingPeriodManager.shared
    @State private var wait: Int?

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

    var body: some View {
        ZStack {
            if let wait {
                WaitingPeriodAddView(wait: wait).transition(.move(edge: .trailing))
            } else {
                StepChoiceSheet(title: "Waiting Period", question: "How long should every send wait?") {
                    ForEach(WaitingPeriod.choices.filter { !manager.waits.contains($0) }, id: \.self) { choice in
                        Button {
                            Haptics.impact(.light)
                            withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { wait = choice }
                        } label: {
                            HStack(spacing: 14) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: WaitingPeriodText.heading(choice))
                                        .font(.headline)
                                        .foregroundColor(.primary)
                                    Text(Self.detail(choice))
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.forward")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .padding(16)
                            .background(sendKaspaGlass(cornerRadius: 18))
                            .contentShape(RoundedRectangle(cornerRadius: 18))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .transition(.move(edge: .leading))
            }
        }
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
                StepChoiceSheet(title: "Waiting Period", question: deposit == .unreachable ? "Couldn't reach the network. Try again in a moment." : "Sign in again to do this.") { EmptyView() }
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
