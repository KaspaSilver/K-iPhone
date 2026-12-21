import SwiftUI

// Everything a Timed Vault puts on chain (owner, 2026-12-15: "the same review screen like normal send transactions, so you
// know exactly what is paying from what address"): the Review first, with who pays what to whom and every transaction it
// takes, then a swipe up, each transaction as it goes out, and its link once it's done. What's shown is what's sent: the
// plan (`VaultPlan`) is worked out before the Review.

/// A plan's transactions going out, one after another.
@MainActor
final class VaultRun: ObservableObject {
    enum State: Equatable {
        case waiting
        case working
        case sent(String)
        case failed(String)
    }

    @Published private(set) var states: [State] = []
    @Published private(set) var isBusy = false
    @Published private(set) var succeeded = false
    @Published private(set) var allSent = false
    @Published private(set) var error: String?
    /// What else to say once it's over.
    @Published private(set) var outcome: String?
    /// One got no answer: it may have gone.
    @Published private(set) var isUnsure = false
    /// It failed, and for certain nothing went out: another address can still pay.
    @Published private(set) var nothingWent = false
    /// The one going out has been at it a while: a busy network.
    @Published private(set) var isSlow = false

    func reset(_ plan: VaultPlan) {
        states = Array(repeating: .waiting, count: plan.steps.count)
        error = nil
        isUnsure = false
        nothingWent = false
    }

    func state(_ index: Int) -> State { states.indices.contains(index) ? states[index] : .waiting }

    func start(_ plan: VaultPlan) {
        guard !isBusy, !succeeded else { return }
        reset(plan)
        isBusy = true
        let manager = WaitingPeriodManager.shared
        manager.beginAction()
        Task {
            // a lock or a moment away halfway leaves payments half made (audit 2026-12-16 VA-4)
            let background = MediaPartsBackgroundTask(name: "vault-action")
            let idleBefore = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
            defer {
                UIApplication.shared.isIdleTimerDisabled = idleBefore
                background.end()
            }
            do { try await plan.recheck?() } catch {
                self.error = UserFacingError.message(for: error)
                manager.endAction()
                isBusy = false
                return
            }
            var sent = 0
            // before anything goes, so what stops halfway is known
            plan.onFirst?()
            if plan.steps.isEmpty { plan.afterFirst?() }
            for (index, step) in plan.steps.enumerated() {
                states[index] = .working
                let slow = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 8_000_000_000)
                    if !Task.isCancelled { self?.isSlow = true }
                }
                defer {
                    slow.cancel()
                    isSlow = false
                }
                do {
                    try await SendFailureSimulation.failIfEnabled()
                    let txId = try await step.send()
                    states[index] = .sent(txId)
                    if sent == 0 { plan.afterFirst?() }
                    sent += 1
                } catch {
                    let message = error is SendOutcomeUnknownError ? SendOutcomeUnknownError.message : UserFacingError.message(for: error)
                    if error is SendOutcomeUnknownError { isUnsure = true }
                    if case WaitingPeriodManager.BackupFailure.stillWaiting = error { nothingWent = false } else { nothingWent = sent == 0 && !isUnsure }
                    states[index] = .failed(message)
                    self.error = message
                    if plan.isChained { break }
                }
            }
            allSent = sent == plan.steps.count
            if sent > 0 || plan.steps.isEmpty { outcome = plan.onEnd?(allSent) }
            // some of it out, each on its own: over, and the list says which didn't go
            succeeded = allSent || (sent > 0 && !plan.isChained)
            manager.endAction()
            isBusy = false
        }
    }
}

/// One vault action: its Review, then its transactions going out.
struct VaultActionView: View {
    /// Works the plan out, again after a failed try.
    let make: () async throws -> VaultPlan
    /// Worked out already (it needed the Recovery Phrase).
    var ready: VaultPlan? = nil
    var onBack: (() -> Void)? = nil
    let onCancel: () -> Void
    /// Its transactions are going out, or done: for a sheet that can't be swiped away (`idleSendSheet`).
    var onBusy: (Bool) -> Void = { _ in }
    /// Change, on the From row: picks another address to pay (owner, 2026-12-15). The plan is worked out again after it.
    var onChangeFrom: (() -> Void)? = nil
    /// Done, with whether every transaction went.
    let onDone: (VaultPlan, Bool) -> Void

    @StateObject private var run = VaultRun()
    @State private var plan: VaultPlan?
    @State private var problem: String?
    @State private var isPlanning = false
    /// Something may have gone out: the payer stays, so a payment whose answer was lost is never made twice from two addresses.
    @State private var tried = false
    /// One of the account's addresses paid, or may have: Back would let another pay a second time (audit 2026-12-16 VA-16).
    @State private var payerTried = false
    @ObservedObject private var priceModel = KasPriceModel.shared

    var body: some View {
        Group {
            if let plan {
                review(plan)
            } else {
                VStack(spacing: 0) {
                    SendStepHeader(titleText: Text("Review"), onBack: payerTried ? nil : onBack, onCancel: onCancel)
                    VStack(spacing: 14) {
                        if let problem {
                            Image(systemName: "exclamationmark.triangle.fill").font(.title).foregroundColor(.orange)
                            Text(verbatim: problem)
                                .font(.subheadline)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Try Again") { Task { await work() } }
                                .font(.subheadline.weight(.semibold))
                            // nothing went out yet: another address can pay (audit 2026-12-17 T-D)
                            if let onChangeFrom, !tried {
                                Button("Change") { onChangeFrom() }
                                    .font(.subheadline.weight(.semibold))
                            }
                        } else {
                            ProgressView()
                            Text("Working out the transactions…")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.horizontal, 32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .onChange(of: run.isBusy) { onBusy($0) }
        .task {
            guard plan == nil else { return }
            if let ready { show(ready) } else { await work() }
        }
    }

    private func show(_ made: VaultPlan) {
        run.reset(made)
        plan = made
        problem = nil
    }

    private func work() async {
        guard !isPlanning else { return }
        isPlanning = true
        problem = nil
        do { show(try await make()) } catch { problem = UserFacingError.message(for: error) }
        isPlanning = false
    }

    private func amount(_ sompi: UInt64) -> String { "\(KaspaUnit.plain(sompi)) \(KaspaUnit.symbol)" }

    private func review(_ plan: VaultPlan) -> some View {
        SwipeUpToSendScrollView(
            screenTitle: "Review",
            onCancel: onCancel,
            onBack: payerTried ? nil : onBack,
            title: plan.steps.isEmpty ? "Swipe up to Confirm" : "Swipe up to Send",
            isBusy: run.isBusy,
            isEnabled: !isPlanning && problem == nil,
            amountSompi: plan.steps.isEmpty ? nil : plan.sompi,
            recipient: plan.steps.isEmpty ? nil : (plan.to.name.isEmpty ? plan.to.address : plan.to.name),
            sent: nil,
            failureMessage: run.error,
            labels: SwipeUpLabels(release: plan.steps.isEmpty ? "Release to Confirm" : "Release to Send", done: "Done"),
            succeeded: run.succeeded,
            outcome: AnyView(outcome(plan)),
            working: plan.steps.isEmpty ? nil : AnyView(VaultStepsList(plan: plan, run: run)),
            // a try that failed is worked out again: what did go isn't sent twice
            onReturn: {
                // refused outright: it can be paid from somewhere else, not only from the address that was refused (2026-12-17)
                if run.nothingWent {
                    tried = false
                    payerTried = false
                }
                Task { await work() }
            },
            onDone: { onDone(plan, run.allSent) },
            action: {
                tried = true
                if plan.fromCanChange { payerTried = true }
                run.start(plan)
            }
        ) {
            VStack(spacing: 18) {
                VStack(spacing: 6) {
                    Text(plan.headline)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    if !plan.steps.isEmpty {
                        Text(verbatim: amount(plan.sompi))
                            .font(.system(size: 40, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                        if AppSettings.activeNetwork == .mainnet, let price = priceModel.currentPriceUsd, price > 0 {
                            Text(verbatim: formatFiatAmount(Double(plan.sompi) / 100_000_000 * price, currency: priceModel.currentCurrency))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 8)

                if plan.steps.isEmpty {
                    Text("Nothing is sent: no transaction is needed.")
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                } else {
                    if let paidBy = plan.paidBy {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "lock.shield.fill").foregroundColor(.accentColor)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Paid by the Vault's Own Backup").font(.subheadline.weight(.semibold))
                                Text(verbatim: paidBy)
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                                Text("Nothing is taken from your addresses. See it in Timed Vault Details > Vault Backup.")
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 16).fill(Color.accentColor.opacity(0.12)))
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        party("To", plan.to)
                        ForEach(plan.from) { from in
                            Divider()
                            party("From", from, onChange: plan.fromCanChange && !tried ? onChangeFrom : nil)
                        }
                        if let through = plan.through {
                            Divider()
                            party("Through", .init(name: AppLocalization.string("A temporary address made from your account's words"), address: through, icon: "arrow.triangle.branch",
                                                   detail: AppLocalization.string("Only your words can spend from it. Your address pays it once, and it pays each backup coin, so your address isn't tied directly to your vault.")))
                        }
                        Divider()
                        row("Network Fee", amount(plan.fee))
                        if plan.leavesYou { row("Total", amount(plan.sompi.addingSaturated(plan.fee)), strong: true) }
                    }
                    .font(.subheadline)
                    .padding(14)
                    .background(sendKaspaGlass(cornerRadius: 20))

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Transactions").font(.headline)
                            Spacer()
                            Text(verbatim: "\(plan.steps.count)").font(.headline.monospacedDigit()).foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 4)
                        VaultStepsList(plan: plan, run: run)
                    }
                }

                if !plan.note.isEmpty {
                    Text(verbatim: plan.note)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if isPlanning { ProgressView() }
                if let problem {
                    VStack(spacing: 8) {
                        Text(verbatim: problem)
                            .font(.footnote)
                            .foregroundColor(.red)
                            .multilineTextAlignment(.center)
                        Button("Try Again") { Task { await work() } }
                            .font(.footnote.weight(.semibold))
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
    }

    private func outcome(_ plan: VaultPlan) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if !plan.steps.isEmpty { VaultStepsList(plan: plan, run: run) }
            // with no answer, what went isn't known: its line says so (audit 2026-12-16 VA-15)
            if !run.allSent, !run.isUnsure {
                Text("Some transactions didn't go out. What didn't go is still where it was.")
                    .font(.footnote)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let words = run.outcome {
                Text(verbatim: words)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Who pays or is paid, with the address in full, as a send's Review shows it. Nothing is looked up for these: they're this
    /// account's own, and asking a server about them would tie them together.
    private func party(_ label: LocalizedStringKey, _ party: VaultPlan.Party, onChange: (() -> Void)? = nil) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: party.icon)
                .font(.headline)
                .foregroundColor(.accentColor)
                .frame(width: 44, height: 44)
                .background(Circle().fill(Color.accentColor.opacity(0.18)))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(label)
                        .foregroundColor(.secondary)
                    Spacer(minLength: 8)
                    if let onChange {
                        Button {
                            Haptics.impact(.light)
                            onChange()
                        } label: {
                            Text("Change")
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.accentColor)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Change Address"))
                    }
                }
                if !party.name.isEmpty {
                    Text(verbatim: party.name)
                        .fontWeight(.semibold)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let address = party.address { SendReviewAddress(address: address) }
                if let detail = party.detail {
                    Text(verbatim: detail)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func row(_ label: LocalizedStringKey, _ value: String, strong: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundColor(.secondary)
            Spacer(minLength: 12)
            Text(verbatim: value)
                .fontWeight(strong ? .semibold : .regular)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        }
    }
}

/// A plan's transactions, a line for each kind: waiting on the Review, then as each goes out, with its link to the explorer.
/// Many of one kind are one line with how many are out, and open into their list once they are.
struct VaultStepsList: View {
    let plan: VaultPlan
    @ObservedObject var run: VaultRun
    @State private var opened: Set<Int> = []

    private struct Line: Identifiable {
        let id: Int
        let title: String
        let steps: [Int]
    }

    private var lines: [Line] {
        plan.groups.indices.compactMap { group in
            let steps = plan.steps.indices.filter { plan.steps[$0].group == group }
            return steps.isEmpty ? nil : Line(id: group, title: plan.groups[group], steps: steps)
        }
    }

    var body: some View {
        let lines = lines
        VStack(spacing: 0) {
            ForEach(lines) { line in
                content(line)
                if line.id != lines.last?.id { Divider().padding(.leading, 46) }
            }
        }
        .background(sendKaspaGlass(cornerRadius: 16))
    }

    private func txId(_ step: Int) -> String? {
        if case .sent(let id) = run.state(step) { return id }
        return nil
    }

    @ViewBuilder
    private func content(_ line: Line) -> some View {
        let sent = line.steps.compactMap(txId)
        let failure = line.steps.lazy.compactMap { step -> String? in
            if case .failed(let message) = run.state(step) { return message }
            return nil
        }.first
        // it may have gone: never a failure's red cross, and the screen says why above (2026-12-17)
        let isUnsure = failure == SendOutcomeUnknownError.message
        let isWorking = line.steps.contains { run.state($0) == .working }
        let isOpen = opened.contains(line.id)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Group {
                    if isUnsure {
                        Image(systemName: "questionmark.circle.fill").foregroundColor(.orange)
                    } else if failure != nil {
                        Image(systemName: "xmark.circle.fill").foregroundColor(.red)
                    } else if sent.count == line.steps.count {
                        Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    } else if isWorking || !sent.isEmpty {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "circle").foregroundColor(.secondary.opacity(0.5))
                    }
                }
                .font(.title3)
                .frame(width: 22, height: 22)
                Text(verbatim: line.title)
                    .font(.subheadline.weight(isWorking ? .semibold : .regular))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if line.steps.count > 1 {
                    Text(verbatim: sent.isEmpty && !isWorking && failure == nil ? "\(line.steps.count)"
                         : String(format: AppLocalization.string("%lld of %lld"), sent.count, line.steps.count))
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                    if sent.count > 1, !isWorking {
                        Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.secondary)
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                guard line.steps.count > 1, sent.count > 1, !isWorking else { return }
                withAnimation(.easeInOut(duration: 0.2)) { if isOpen { opened.remove(line.id) } else { opened.insert(line.id) } }
            }
            if line.steps.count > 1, !sent.isEmpty || isWorking {
                ProgressView(value: Double(sent.count), total: Double(line.steps.count))
                    .tint(failure == nil ? .accentColor : .orange)
                    .animation(.easeInOut(duration: 0.25), value: sent.count)
            }
            if isWorking, run.isSlow {
                Text("The network is busy. K is waiting for it, so keep this screen open.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let failure, !isUnsure {
                Text(verbatim: failure)
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if line.steps.count == 1 || isOpen {
                ForEach(sent, id: \.self) { link($0) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
    }

    private func link(_ id: String) -> some View {
        Button {
            guard let url = AppSettings.load().kaspaExplorer.txURL(for: id) else { return }
            Haptics.impact(.light)
            KaChatLinkRouter.openAnywhere(url)
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: id)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "arrow.up.right.square").font(.caption)
                Spacer(minLength: 0)
            }
            .foregroundColor(.accentColor)
            .padding(.leading, 34)
            .contentShape(Rectangle())
        }
        // the K Explorer's page closes what's up: not while it still sends
        .disabled(run.isBusy)
        .buttonStyle(.plain)
        .accessibilityHint(Text("View in Explorer"))
    }
}

/// An action only the Recovery Phrase can sign: the phrase first, checked against the vault and never kept, then its Review.
struct VaultPhraseActionView: View {
    let title: LocalizedStringKey
    var header: () -> AnyView = { AnyView(EmptyView()) }
    let make: ([String]) async throws -> VaultPlan
    let onDone: (VaultPlan, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    /// Once the words were right: the plan, and how to work it out again while this is up.
    @State private var ready: VaultPlan?
    @State private var again: (() async throws -> VaultPlan)?

    var body: some View {
        ZStack {
            if let ready, let again {
                VaultActionView(make: again, ready: ready, onCancel: { dismiss() }, onDone: onDone)
                    .transition(.move(edge: .trailing))
            } else {
                RecoveryPhraseEntryView(title: title, header: header, dismisses: false) { words in
                    let plan = try await make(words)
                    again = { try await make(words) }
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { ready = plan }
                }
                .transition(.move(edge: .leading))
            }
        }
    }
}

/// The vault backup (owner, 2026-12-15): the Kaspa kept on chain so the account's words restore the vaults, what each coin is
/// for, and every address it's on, opening in the explorer.
struct VaultBackupView: View {
    var body: some View {
        VaultBackupList(note: "This is your Kaspa, paid when you made your vaults. It lets your account's words alone restore them on any phone. A vault's coin comes back when you delete that vault, and the rest when you reset.") {
            await WaitingPeriodManager.shared.backupEntries()?.map { entry in
                .init(id: entry.id, icon: entry.vault == nil ? "key.fill" : "lock.shield.fill",
                      title: entry.vault.map { WaitingPeriodText.title($0.wait) } ?? AppLocalization.string("Recovery Phrase and Trusted Address"),
                      detail: entry.vault == nil ? "Only their public part, scrambled with your account's words." : nil, coins: entry.coins)
            }
        }
    }
}

/// What a kind of vault keeps on chain: how much in all, what each part is for, and its addresses (Timed and Inheritance Vaults').
struct VaultBackupList: View {
    struct Line: Identifiable {
        let id: String
        let icon: String
        let title: String
        let detail: LocalizedStringKey?
        let coins: [(address: String, sompi: UInt64)]
        var sompi: UInt64 { coins.reduce(UInt64(0)) { $0.addingSaturated($1.sompi) } }
    }
    let note: LocalizedStringKey
    /// Nil when no node answered.
    let read: () async -> [Line]?
    @State private var entries: [Line]?
    @State private var failed = false
    @State private var opened: Set<String> = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let entries {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Kept on Chain").font(.subheadline).foregroundColor(.secondary)
                        Text(verbatim: WaitingPeriodText.amount(entries.reduce(UInt64(0)) { $0.addingSaturated($1.sompi) }))
                            .font(.title.weight(.bold))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                        Text(note)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(BalanceCardBackground())
                    if entries.isEmpty {
                        Text("No vault backup yet.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 4)
                    }
                    ForEach(entries) { card($0) }
                } else if failed {
                    VStack(spacing: 8) {
                        Text("No Kaspa node answered. Try again in a moment.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Try Again") { Task { await load() } }.font(.subheadline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
                }
            }
            .padding(16)
        }
        .refreshable { await load() }
        .background(Color(.systemBackground).ignoresSafeArea())
        .navigationTitle("Vault Backup")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        failed = false
        if let found = await read() { entries = found } else { failed = entries == nil }
    }

    private func card(_ entry: Line) -> some View {
        let isOpen = entry.coins.count == 1 || opened.contains(entry.id)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: entry.icon)
                    .foregroundColor(.accentColor)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: entry.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                    if let detail = entry.detail {
                        Text(detail)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Text(verbatim: WaitingPeriodText.amount(entry.sompi)).font(.subheadline.weight(.semibold).monospacedDigit())
            }
            if entry.coins.count > 1 {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { if isOpen { opened.remove(entry.id) } else { opened.insert(entry.id) } }
                } label: {
                    HStack(spacing: 6) {
                        Text(verbatim: String(format: AppLocalization.string("%lld addresses"), entry.coins.count))
                        Image(systemName: isOpen ? "chevron.up" : "chevron.down").font(.caption2.weight(.semibold))
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.accentColor)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if isOpen {
                ForEach(Array(entry.coins.enumerated()), id: \.offset) { _, coin in
                    Button {
                        guard let url = AppSettings.load().kaspaExplorer.addressURL(for: coin.address) else { return }
                        Haptics.impact(.light)
                        KaChatLinkRouter.openAnywhere(url)
                    } label: {
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                SendReviewAddress(address: coin.address)
                                if entry.coins.count > 1 {
                                    Text(verbatim: WaitingPeriodText.amount(coin.sompi)).font(.caption2.monospacedDigit()).foregroundColor(.secondary)
                                }
                            }
                            Image(systemName: "arrow.up.right.square").font(.caption).foregroundColor(.accentColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text("View in Explorer"))
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 18))
    }
}

// MARK: - Vault Addresses (owner, 2026-12-16): every address a vault has, in case Kaspa is on one K isn't looking at

struct VaultAddressLine: Identifiable {
    enum State { case used, current, unused, onHold, safe }
    /// Lowercased.
    let address: String
    let title: String
    /// Nil: nothing to say about it.
    let state: State?
    var id: String { address }
}

/// One vault's addresses, or first which vault. To look at: nothing here is an address to put Kaspa in.
struct VaultAddressesView: View {
    struct Vault: Identifiable {
        let id: Int
        let title: String
        let lines: () async -> [VaultAddressLine]
        /// What each holds, and addresses that only show when they hold some. Throws when no node answered.
        let balances: () async throws -> (lines: [VaultAddressLine], at: [String: UInt64])
    }
    /// As they were when this opened: a list that changes under it would take the open one away.
    @State private var vaults: [Vault]
    private let note: LocalizedStringKey

    init(vaults: [Vault], note: LocalizedStringKey) {
        _vaults = State(initialValue: vaults)
        self.note = note
    }

    var body: some View {
        Group {
            if vaults.count == 1, let only = vaults.first {
                VaultAddressList(vault: only, note: note)
            } else {
                List(vaults) { vault in
                    NavigationLink { VaultAddressList(vault: vault, note: note) } label: {
                        Text(verbatim: vault.title).font(.body.weight(.medium)).padding(.vertical, 6)
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("Vault Addresses")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct VaultAddressList: View {
    let vault: VaultAddressesView.Vault
    let note: LocalizedStringKey
    @State private var lines: [VaultAddressLine] = []
    /// Addresses that show only while they hold some.
    @State private var extra: [VaultAddressLine] = []
    @State private var held: [String: UInt64]?
    @State private var problem: String?
    @State private var isChecking = true

    var body: some View {
        let holding = (extra + lines).filter { held?[$0.address] != nil }
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    if isChecking {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Checking…").foregroundColor(.secondary)
                        }
                    } else if let problem {
                        Text(verbatim: problem).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
                        Button("Try Again") { Task { await check() } }.font(.subheadline.weight(.semibold))
                    } else {
                        Text(verbatim: WaitingPeriodText.amount(holding.reduce(UInt64(0)) { $0.addingSaturated(held?[$1.address] ?? 0) }))
                            .font(.title2.weight(.bold))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                    }
                    Text(note).font(.footnote).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .font(.subheadline)
                .padding(.vertical, 4)
            }
            if !holding.isEmpty {
                Section("Holding Kaspa") { ForEach(holding) { row($0) } }
            }
            Section("All Addresses") { ForEach(lines) { row($0) } }
        }
        .listStyle(.insetGrouped)
        .refreshable { await check() }
        .navigationTitle(Text(verbatim: vault.title))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard lines.isEmpty else { return }
            // the push lands first, as an address's page does
            try? await Task.sleep(nanoseconds: 420_000_000)
            lines = await vault.lines()
            await check()
        }
    }

    private func check() async {
        isChecking = true
        defer { isChecking = false }
        do {
            let found = try await vault.balances()
            problem = nil
            held = found.at
            extra = found.lines
            // it may have moved along
            lines = await vault.lines()
        } catch { problem = UserFacingError.message(for: error) }
    }

    private func row(_ line: VaultAddressLine) -> some View {
        Button {
            guard let url = AppSettings.load().kaspaExplorer.addressURL(for: line.address) else { return }
            Haptics.impact(.light)
            KaChatLinkRouter.openAnywhere(url)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(verbatim: line.title).font(.subheadline.weight(.semibold)).monospacedDigit()
                    if let state = line.state {
                        Text(Self.name(state)).font(.caption.weight(.semibold)).foregroundColor(Self.color(state))
                    }
                    Spacer(minLength: 8)
                    if let sompi = held?[line.address] {
                        Text(verbatim: WaitingPeriodText.amount(sompi)).font(.subheadline.weight(.semibold)).monospacedDigit().lineLimit(1)
                    }
                }
                Text(verbatim: line.address)
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("View in Explorer"))
    }

    private static func name(_ state: VaultAddressLine.State) -> LocalizedStringKey {
        switch state {
        case .used: return "Used"
        case .current: return "Current"
        case .unused: return "Unused"
        case .onHold: return "On Hold"
        case .safe: return "Safe Address"
        }
    }
    private static func color(_ state: VaultAddressLine.State) -> Color {
        switch state {
        case .used, .onHold: return .orange
        case .current, .safe: return .accentColor
        case .unused: return .green
        }
    }
}

/// The way to it on a details screen.
struct VaultBackupLink<Destination: View>: View {
    let detail: LocalizedStringKey
    @ViewBuilder let destination: () -> Destination

    var body: some View {
        NavigationLink(destination: destination) {
            HStack(spacing: 12) {
                Image(systemName: "externaldrive.fill.badge.checkmark").foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Vault Backup").font(.headline).foregroundColor(.primary)
                    Text(detail)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.forward").font(.caption).foregroundColor(.secondary)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(sendKaspaGlass(cornerRadius: 20))
        }
        .buttonStyle(.plain)
    }
}

/// Part of the backup isn't on chain (`needsBackup`): said, with a way to send it again, never paid for by itself.
struct VaultBackupCard: View {
    /// None of it is there any more: reset on another phone, or spent. Its button resets here too (audit 2026-12-16 VA-3).
    var isGone = false
    let onTap: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.icloud")
                .foregroundColor(.orange)
                .font(.title3)
            VStack(alignment: .leading, spacing: 6) {
                Text(isGone ? "Your Vaults' Backup Is Gone" : "Not Restorable Yet").font(.headline)
                Text(isGone ? "If you reset your vaults on another phone, reset them here too. Don't put more Kaspa in them."
                     : "Part of your vaults' backup isn't on chain, so your account's words alone wouldn't bring them all back.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(isGone ? "Reset Timed Vaults" : "Back Up Again") {
                    Haptics.impact(.light)
                    onTap()
                }
                .font(.subheadline.weight(.semibold))
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 20))
    }
}

// MARK: Reset (owner, 2026-12-16)

/// Starting over with a new Recovery Phrase, guided: what still holds Kaspa (nothing may), the Review, then the new setup
/// right here. Opened by Timed Vault Details' red Reset and after I Lost My Recovery Phrase; never asked for.
struct VaultResetView: View {
    @ObservedObject private var manager = WaitingPeriodManager.shared
    @Environment(\.dismiss) private var dismiss
    private enum Step { case check, review, done, recovery, setUp }
    @State private var step = Step.check
    /// Nil until a node answered.
    @State private var places: [WaitingPeriodManager.ResetPlace]?
    @State private var failed = false
    /// Said yes to losing these vaults: Continue waits for it.
    @State private var understands = false

    private var isClear: Bool { places?.allSatisfy(\.isClear) ?? false }

    var body: some View {
        ZStack {
            switch step {
            case .check: check.transition(.move(edge: .leading))
            case .review:
                VaultActionView(make: { try await manager.planReset() }, onBack: { go(.check) }, onCancel: { dismiss() }) { _, allSent in
                    // nor a reset that didn't all go (audit 2026-12-20)
                    if allSent { go(.done) } else { dismiss() }
                }
                    .transition(.move(edge: .trailing))
            case .done: done.transition(.move(edge: .trailing))
            case .recovery: VaultRecoverySetupView { go(.setUp) }.transition(.move(edge: .trailing))
            case .setUp: WaitingPeriodSetUpView().transition(.move(edge: .trailing))
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
    }

    private func go(_ next: Step) {
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { step = next }
    }

    private var check: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Reset Timed Vaults"), onCancel: { dismiss() })
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SendStepQuestion(text: isClear ? "Ready to Reset" : "Move All Kaspa Out First")
                    if let places {
                        VStack(spacing: 0) {
                            ForEach(Array(places.enumerated()), id: \.element.id) { index, place in
                                if index > 0 { Divider().padding(.leading, 48) }
                                row(place)
                            }
                        }
                        .background(sendKaspaGlass(cornerRadius: 18))
                    } else {
                        HStack(spacing: 10) {
                            if !failed { ProgressView() }
                            Text(failed ? "No Kaspa node answered. Try again in a moment." : "Checking…")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        point("arrow.uturn.backward", "The Kaspa used for your backup comes back to you, about 10 KAS.")
                        point("key.fill", "Then you write down a new Recovery Phrase and pick a Trusted Address for your next vault.")
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(sendKaspaGlass(cornerRadius: 18))
                    VaultLossWarning(showsTick: isClear, understands: $understands)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            SendContinueButton(title: "Continue", isEnabled: isClear && understands) { go(.review) }
                .padding(.bottom, 8)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        // again on the shared beat while it's up: Kaspa on its way out is seen to have gone (audit 2026-12-20: its own 10 s timer before)
        .task {
            while !Task.isCancelled {
                if UIApplication.shared.applicationState == .active {
                    let read = await manager.resetPlaces()
                    if Task.isCancelled { return }
                    if let read { withAnimation { places = read } }
                    failed = read == nil
                }
                await ForegroundBeat.sleepUntilNextBeat(offset: 4)
            }
        }
    }

    private func row(_ place: WaitingPeriodManager.ResetPlace) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: place.isClear ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.title3)
                .foregroundColor(place.isClear ? .green : .orange)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: place.title).font(.subheadline.weight(.semibold))
                if !place.isClear {
                    Text(place.kind == .safe ? "Use Move from Safe Address in Timed Vault Details."
                         : place.isWaiting ? "A withdrawal is waiting. It leaves once its wait is over."
                         : "Use Take Out on this vault.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Text(verbatim: WaitingPeriodText.amount(place.sompi))
                .font(.subheadline.monospacedDigit())
                .foregroundColor(place.isClear ? .secondary : .primary)
        }
        .padding(14)
        .accessibilityElement(children: .combine)
    }

    private func point(_ icon: String, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundColor(.accentColor)
                .frame(width: 24)
            Text(text)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The old setup gone: on to the new one, or later from Timed Vaults.
    private var done: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Reset Timed Vaults"))
            VStack(spacing: 16) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 56, weight: .semibold))
                    .foregroundColor(.accentColor)
                Text("Start a New Timed Vault?")
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                Text("Your new vault gets its own Recovery Phrase and Trusted Address. You can also do this later.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            SendContinueButton(title: "Create a Timed Vault", isEnabled: true, secondaryTitle: "Not Now", onSecondary: { dismiss() }) { go(.recovery) }
                .padding(.bottom, 8)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
    }
}

/// What a reset costs, impossible to miss, and a yes to it (owner, 2026-12-16): Timed Vaults' and Inheritance's.
struct VaultLossWarning: View {
    /// Only once everything is empty.
    let showsTick: Bool
    @Binding var understands: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red).frame(width: 24)
                VStack(alignment: .leading, spacing: 6) {
                    Text("You Can't Recover These Vaults After This").font(.headline)
                    Text("K and your account's words can't find them again. Kaspa sent to one of their addresses later can be lost for good.")
                        .font(.subheadline)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            if showsTick {
                Divider()
                Button {
                    Haptics.impact(.light)
                    understands.toggle()
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: understands ? "checkmark.square.fill" : "square")
                            .font(.title3)
                            .foregroundColor(understands ? .red : .secondary)
                            .frame(width: 24)
                        Text("I understand that I can't recover these vaults.")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(understands ? .isSelected : [])
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18).fill(Color.red.opacity(0.14)))
    }
}

/// The room an empty vaults screen leaves under its words for the Vault Actions button (owner, 2026-12-17: one button, not
/// Create, Vault Options and Scan under each other), saying so above it while K looks for past vaults by itself.
struct VaultActionsRoom: View {
    let isLooking: Bool

    var body: some View {
        VStack(spacing: 0) {
            if isLooking {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Scanning…").font(.footnote).foregroundColor(.secondary)
                }
                .frame(height: 24)
            }
            Color.clear.frame(height: 84)
        }
        .allowsHitTesting(false)
    }
}

/// Scan for Past Vaults (owner, 2026-12-16), in Vault Actions: the account's vaults looked for on chain now. Found, they're
/// simply there (nil); else what to say.
@MainActor
func vaultScanMessage(_ scan: () async throws -> VaultScanResult) async -> String? {
    do {
        switch try await scan() {
        case .found:
            Haptics.success()
            return nil
        case .nothing: return AppLocalization.string("This account has no past vaults on the Kaspa network.")
        case .returning: return AppLocalization.string("K found a vault backup that was never finished. Its Kaspa is coming back to you.")
        case .recentDay: return AppLocalization.string("K found a vault backup that isn't finished, paid for a short while ago. If you're not making it on another phone, scan again tomorrow and its Kaspa comes back.")
        case .recent: return AppLocalization.string("K found a vault backup that isn't finished, paid for a short while ago. If you're not making it on another phone, scan again in half an hour and its Kaspa comes back.")
        }
    } catch { return UserFacingError.message(for: error) }
}
