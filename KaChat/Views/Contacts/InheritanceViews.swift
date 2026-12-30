import SwiftUI

// Inheritance (owner, 2026-12-16; Wallet > Covenants, testnet first): vaults that go to a Trusted Address if their owner stops
// checking in, the way to make one, and the side of whoever it's left to. `InheritanceManager` does the work; every action shows
// its transactions first (`VaultActionView`).

/// The vaults, and what's been left to someone here.
struct InheritanceView: View {
    @ObservedObject private var manager = InheritanceManager.shared
    @ObservedObject private var priceModel = KasPriceModel.shared
    @StateObject private var menu = PanelMenu()
    @State private var sheet: Sheet?
    @State private var ending: InheritanceID?
    @State private var removing: InheritanceManager.Left?
    @State private var showDetails = false
    @State private var showAddresses = false
    /// Moves with a testnet vault's minutes, so its card keeps up.
    @State private var tick = 0
    /// Check In asked of one that has its whole limit.
    @State private var early: InheritanceID?
    /// The vault whose history is open.
    @State private var opened: InheritanceID?
    @State private var isScanning = false
    /// What a scan for past vaults had to say.
    @State private var scanResult: String?

    private enum Sheet: Identifiable {
        case create
        case receive(InheritanceID)
        case checkIn(InheritanceID)
        case end(InheritanceID)
        case claimOwn(InheritanceID)
        case delete(InheritanceID)
        case lookUp
        case claim(InheritanceManager.Left)
        case about
        case reset
        case repair

        var id: String {
            switch self {
            case .create: return "create"
            case .receive(let id): return "receive\(id.raw)"
            case .checkIn(let id): return "checkIn\(id.raw)"
            case .end(let id): return "end\(id.raw)"
            case .claimOwn(let id): return "claimOwn\(id.raw)"
            case .delete(let id): return "delete\(id.raw)"
            case .lookUp: return "lookUp"
            case .claim(let left): return "claim" + left.id
            case .about: return "about"
            case .reset: return "reset"
            case .repair: return "repair"
            }
        }
    }

    private var isEmpty: Bool { manager.vaults.isEmpty && manager.left.isEmpty }

    var body: some View {
        Group {
            if isEmpty {
                intro.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        // as Timed Vaults' (audit 2026-12-16 I11)
                        if manager.needsBackup { VaultBackupCard { sheet = .repair } }
                        ForEach(manager.vaults, id: \.self) { vaultCard($0) }
                        if !manager.left.isEmpty {
                            Text("Left to You")
                                .font(.headline)
                                .padding(.horizontal, 4)
                                .padding(.top, 4)
                            ForEach(manager.left) { leftCard($0) }
                        }
                    }
                    .padding(16)
                    .padding(.bottom, 96)
                }
                .refreshable {
                    await manager.lookAgain()
                }
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            if isEmpty, !InheritanceManager.isComingSoon {
                VaultActionsRoom(isLooking: !manager.hasSetup && !manager.hasLooked && !isScanning)
            }
        }
        // everything that isn't one vault's, in one button, as Timed Vaults' (owner, 2026-12-16)
        .overlay(alignment: .bottom) {
            if !isEmpty || !InheritanceManager.isComingSoon {
                FloatingActionMenu(icon: "slider.horizontal.3", label: "Vault Actions", width: 300,
                                   pillTitle: isScanning ? "Scanning…" : "Vault Actions", items: options, isBusy: isScanning)
            }
        }
        .navigationTitle("Inheritance Vaults")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showDetails) { InheritanceDetailsView() }
        .navigationDestination(isPresented: $showAddresses) {
            VaultAddressesView(vaults: manager.vaults.map { id in
                .init(id: id.raw, title: InheritanceText.title(id), lines: { await manager.addressLines(of: id) }, balances: { ([], try await manager.addressBalances(of: id)) })
            }, note: "Every address this vault has had, one for each end date. Opening this page checks them all, and any Kaspa found is part of your vault again. To add Kaspa, always use Receive.")
        }
        .navigationDestination(isPresented: Binding(get: { opened != nil }, set: { if !$0 { opened = nil } })) {
            if let opened { InheritanceHistoryView(id: opened) }
        }
        .onHubSectionLeft { sheet = nil }
        .closesOnRoute { sheet = nil }
        .sheet(item: $sheet, onDismiss: { Task { await manager.run() } }) { sheet in
            switch sheet {
            case .create: InheritanceCreateView()
            case .receive(let id): InheritanceReceiveView(id: id)
            case .checkIn(let id): action { try await manager.planCheckIn(id) }
            case .end(let id): action { try await manager.planEnd(id) }
            case .claimOwn(let id):
                action {
                    guard let contract = manager.contract(id) else { throw WaitingPeriodManager.Failure.signedOut }
                    return try await manager.planClaim(contract, vault: id, id: id)
                }
            case .delete(let id): action { try await manager.planDelete(id) }
            case .lookUp: InheritanceLookUpView()
            case .claim(let left):
                action {
                    guard let contract = left.contract else { throw InheritanceManager.Failure.nothing }
                    return try await manager.planClaim(contract, vault: left.vault)
                }
            case .about:
                VStack(spacing: 0) {
                    SendStepHeader(titleText: Text("Inheritance Vaults"), onCancel: { self.sheet = nil })
                    intro.frame(maxHeight: .infinity, alignment: .top)
                }
                .background(Color(.systemBackground).ignoresSafeArea())
            case .reset: InheritanceResetView()
            case .repair: InheritanceRepairView()
            }
        }
        .overlay { PanelMenuOverlay(menu: menu) }
        .panelNotice("Scan for Past Vaults", $scanResult)
        .panelQuestion("Nothing to Check In Yet",
                       note: InheritanceText.nextCheckIn(early?.clock ?? .days) + (early?.months == InheritanceID.testDay ? "\n\n" + AppLocalization.string("To try it now, receive a little more Kaspa here. In a test vault it ends a day sooner, so you can check it in right away.") : ""),
                       isPresented: Binding(get: { early != nil }, set: { if !$0 { early = nil } }),
                       choices: (early?.months == InheritanceID.testDay ? [.init(title: "Receive", icon: "arrow.down") { [id = early] in if let id { open(.receive(id)) } }] : [])
                           + [.init(title: "OK", icon: "checkmark", startsGroup: early?.months == InheritanceID.testDay)])
        .panelQuestion("End This Vault Early?", note: AppLocalization.string("Everything in this vault goes to your Reset Address now."),
                       isPresented: Binding(get: { ending != nil }, set: { if !$0 { ending = nil } }), choices: [
            .init(title: "End Early", icon: "arrow.uturn.backward", isDestructive: true) { [id = ending] in if let id { open(.end(id)) } },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ])
        .panelQuestion("Remove This Inheritance?", note: AppLocalization.string("K stops following it. You can look up its Trusted Address again later."),
                       isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), choices: [
            .init(title: "Remove", icon: "trash", isDestructive: true) { [left = removing] in if let left { manager.stopFollowing(left) } },
            .init(title: "Cancel", icon: "xmark", startsGroup: true),
        ])
        .task {
            var first = true
            while !Task.isCancelled {
                if UIApplication.shared.applicationState == .active {
                    await manager.run(look: first)
                    first = false
                }
                await ForegroundBeat.sleepUntilNextBeat(offset: 7)
            }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard UIApplication.shared.applicationState == .active, (manager.vaults + manager.left.map(\.vault)).contains(where: { $0.clock == .minutes }) else { continue }
                await manager.refresh()
                await manager.refreshLeft()
                tick &+= 1
            }
        }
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
        if !InheritanceManager.isComingSoon { items.append(.init(title: "Create an Inheritance Vault", icon: "plus") { sheet = .create }) }
        if !manager.hasSetup, !InheritanceManager.isComingSoon { items.append(.init(title: "Scan for Past Vaults", icon: "arrow.clockwise") { scan() }) }
        // with vaults or without (owner, 2026-12-17; an icon at the top right before)
        if !InheritanceManager.isComingSoon { items.append(.init(title: "Look Up a Trusted Address", icon: "magnifyingglass") { sheet = .lookUp }) }
        if manager.hasSetup { items.append(.init(title: "Inheritance Vault Details", icon: "info.circle") { showDetails = true }) }
        if !manager.vaults.isEmpty { items.append(.init(title: "Vault Addresses", icon: "list.number") { showAddresses = true }) }
        // the empty screen is that page
        if !isEmpty { items.append(.init(title: "How Inheritance Vaults Work", icon: "questionmark.circle") { sheet = .about }) }
        // until everything is empty it says what isn't
        if manager.hasSetup { items.append(.init(title: "Reset Inheritance Vaults", icon: "arrow.counterclockwise", startsGroup: true, isDestructive: true) { sheet = .reset }) }
        return items
    }

    private func action(_ make: @escaping () async throws -> VaultPlan) -> some View {
        VaultActionView(make: make, onCancel: { sheet = nil }) { _, _ in sheet = nil }
    }

    /// After the panel it came from has gone.
    private func open(_ next: Sheet) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { sheet = next } }

    private func worth(_ sompi: UInt64) -> String? {
        guard AppSettings.load().networkType == .mainnet, let price = priceModel.currentPriceUsd, price > 0 else { return nil }
        return formatFiatAmount(Double(sompi) / 100_000_000 * price, currency: priceModel.currentCurrency)
    }

    /// On one screen with no scrolling, as Timed Vaults' (owner, 2026-12-16): the icon shrinks, then goes, then the words do; only
    /// very large text ever scrolls.
    private var intro: some View {
        ViewThatFits(in: .vertical) {
            introPage(icon: 96)
            introPage(icon: 60)
            introPage(icon: 0)
            introPage(icon: 0, words: .footnote)
            introPage(icon: 0, words: .caption)
            introPage(icon: 0, words: .caption2)
            ScrollView { introPage(icon: 0, words: .caption2) }
        }
    }

    private func introPage(icon size: CGFloat, words: Font = .subheadline) -> some View {
        let isTight = words != .subheadline
        return VStack(spacing: size > 70 ? 18 : isTight ? 8 : 12) {
            if size > 0 {
                Image(systemName: "person.2.fill")
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(width: size, height: size)
                    .background(Circle().fill(Color.accentColor.opacity(0.16)))
                    .padding(.top, size > 70 ? 12 : 4)
            }
            Text("Leave Your Kaspa to Someone")
                .font(isTight ? .title3.weight(.bold) : .title2.weight(.bold))
                .multilineTextAlignment(.center)
            VStack(alignment: .leading, spacing: size > 70 ? 14 : isTight ? 5 : 10) {
                point("hourglass", "Pick a limit, from 1 month to 2 years. Until it ends, the Kaspa can't be spent.")
                point("checkmark.circle.fill", "Check in any time to start the limit again.")
                point("person.badge.shield.checkmark.fill", "If you stop checking in, it can go to the Trusted Address you chose for that vault, and nowhere else.")
                point("arrow.uturn.backward", "Changed your mind? End early sends it to your Reset Address.")
                point("magnifyingglass", "There's nothing to hand over. K finds the vault from the Trusted Address alone, on the Kaspa network, and it can be claimed there.")
                point("smallcircle.filled.circle", "About 8 KAS is kept on chain for each vault as its backup, and about 3 KAS more for the first one. It comes back when you delete the vault or reset.")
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

    private func vaultCard(_ id: InheritanceID) -> some View {
        let balance = manager.balance(id)
        let standing = manager.standing(id)
        let day = standing?.day
        let ended = standing?.ended ?? 0
        let holds = (balance ?? 0) > 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: InheritanceText.title(id)).font(.headline)
                Spacer(minLength: 4)
                if balance == 0 {
                    PanelMenuDots(menu: menu) { [.init(title: "Delete for Good", icon: "trash", isDestructive: true) { open(.delete(id)) }] }
                }
            }
            Text(verbatim: balance.map(WaitingPeriodText.amount) ?? "--")
                .font(.title.weight(.bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            if let balance, let worth = worth(balance) {
                Text(verbatim: worth).font(.subheadline).foregroundColor(.secondary)
            }
            if let trusted = manager.trustedAddress(id) {
                Text(verbatim: String(format: AppLocalization.string("Goes to %@"), InheritanceText.who(trusted)))
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            if let day, holds {
                endLine(day, id)
                soonerLine(standing, id)
                if ended > 0 {
                    // all of it, or only what's on a day that has ended (audit 2026-12-16 I10)
                    Text(verbatim: ended == balance ? AppLocalization.string("It has ended and can go to your Trusted Address now. Check in to keep it.")
                         : String(format: AppLocalization.string("%@ of it has ended and can go to your Trusted Address now. Check in to keep it."), WaitingPeriodText.amount(ended)))
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if balance == 0 {
                Text("Add Kaspa to start.").font(.footnote).foregroundColor(.secondary)
            }
            HStack(spacing: 0) {
                AddressCardActionButton(title: "Check In", systemImage: "checkmark.circle", isDisabled: !holds) { if manager.canCheckIn(id) { sheet = .checkIn(id) } else { early = id } }
                AddressCardActionButton(title: "Receive", systemImage: "arrow.down") { sheet = .receive(id) }
                AddressCardActionButton(title: "End Early", systemImage: "arrow.uturn.backward", isDisabled: !holds) { ending = id }
            }
            .padding(.top, 10)
            if ended > 0 {
                Button("Send to Trusted Address") {
                    Haptics.impact(.light)
                    sheet = .claimOwn(id)
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderless)
                .frame(maxWidth: .infinity)
                .padding(.top, 6)
            }
            HStack(spacing: 4) {
                Spacer()
                Text("Tap to View History")
                Image(systemName: "chevron.forward").font(.caption2.weight(.semibold))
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
            opened = id
        }
        .accessibilityAction(named: Text("Tap to View History")) { opened = id }
    }

    /// "Ends Jun 18, 2028" with what's left, and how much of the limit has gone.
    private func endLine(_ day: Int, _ id: InheritanceID) -> some View {
        _ = tick
        let left = InheritanceText.left(until: day, id.clock)
        let gone = left == nil ? 1 : 1 - id.clock.date(day).timeIntervalSinceNow / (Double(max(1, InheritanceID.firstDays(months: id.months))) * Double(id.clock.millis) / 1000)
        let isNear = day - id.clock.now() <= min(30, id.limitDays / 3)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: String(format: AppLocalization.string(left == nil ? "Ended %@" : "Ends %@"), InheritanceText.day(day, id.clock)))
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if let left { Text(verbatim: left).font(.footnote).foregroundColor(isNear ? .orange : .secondary) }
            }
            ProgressView(value: min(1, max(0, gone))).tint(left == nil ? .red : isNear ? .orange : .accentColor)
            if left == nil, let wait = InheritanceText.wait(day, id.clock) {
                Text(verbatim: String(format: AppLocalization.string("The Kaspa network's clock runs a little behind. It can be claimed in %@."), wait))
                    .font(.footnote)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 4)
    }

    /// A small part on an earlier day's address: said, never taken for the vault's own end.
    @ViewBuilder
    private func soonerLine(_ standing: InheritanceStanding?, _ id: InheritanceID) -> some View {
        if let standing, let day = standing.soonerDay, standing.sooner > 0 {
            Text(verbatim: String(format: AppLocalization.string("%1$@ of it ends sooner, on %2$@."), WaitingPeriodText.amount(standing.sooner), InheritanceText.day(day, id.clock)))
                .font(.footnote)
                .foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func leftCard(_ left: InheritanceManager.Left) -> some View {
        let held = manager.leftHeld[left.id]
        let sompi = held.map { $0.values.reduce(UInt64(0)) { $0.addingSaturated($1) } }
        let standing = manager.standing(left)
        let day = standing?.day
        let ended = standing?.ended ?? 0
        let isOver = ended > 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: sompi.map(WaitingPeriodText.amount) ?? "--")
                    .font(.title2.weight(.bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                Spacer(minLength: 4)
                // one looked up by hand; what's left to an address of theirs is theirs to see
                if manager.isWatched(left) {
                    PanelMenuDots(menu: menu) {
                        [.init(title: "Remove", icon: "trash", isDestructive: true) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { removing = left } }]
                    }
                }
            }
            if let day { endLine(day, left.vault) }
            soonerLine(standing, left.vault)
            if let address = left.contract?.trustedAddress {
                Text(verbatim: String(format: AppLocalization.string("Goes to %@"), "\(address.prefix(16))…\(address.suffix(6))"))
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
            }
            let isWaiting = !isOver && day.map { left.vault.clock.date($0) <= Date() } ?? false
            if !isWaiting {
                Text(verbatim: !isOver ? AppLocalization.string("It can be claimed once it ends, unless its owner checks in again.")
                     : ended == sompi ? AppLocalization.string("Its owner didn't check in. You can claim it now.")
                     : String(format: AppLocalization.string("%@ has ended and can be claimed now. The rest can be claimed once it ends, unless its owner checks in again."), WaitingPeriodText.amount(ended)))
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // there as soon as it has ended, and live once the network says so too
            if isOver || isWaiting, (sompi ?? 0) > 0 {
                Button {
                    Haptics.impact(.light)
                    sheet = .claim(left)
                } label: {
                    Text("Claim")
                        .font(.headline)
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(Capsule().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
                .disabled(isWaiting)
                .opacity(isWaiting ? 0.4 : 1)
                .padding(.top, 8)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 20))
    }
}

/// A reminder: Inheritance Vaults, whatever else is up.
enum InheritanceRoute {
    static var pending = false

    @MainActor
    static func open() {
        pending = true
        PendingTabRoute.pending = .wallet
        NotificationCenter.default.post(name: .openHubSection, object: nil)
        NotificationCenter.default.post(name: .openInsideTab, object: nil)
    }
}

// MARK: - Making one

/// Who pays for its backup, who it's left to (each vault has its own Trusted Address: owner, 2026-12-16), the first time the Reset
/// Address all of them share, the limit, one Review for everything, and where Kaspa goes in.
struct InheritanceCreateView: View {
    @ObservedObject private var manager = InheritanceManager.shared
    @Environment(\.dismiss) private var dismiss
    private enum Step: Int { case payer, trusted, reset, limit, review, made }
    @State private var step: Step = .payer
    /// The first vault: its backup has the Reset Address's part too. As it was when this opened.
    @State private var isFirst = !InheritanceManager.shared.hasSetup
    /// Back from the Review to change who pays: Continue goes straight back to it.
    @State private var changingPayer = false
    /// What the backup can cost over the usual while the network is busy.
    @State private var busyExtra: UInt64 = 0
    @State private var payers: [SpendingAddressEntry] = []
    @State private var loadedPayers = false
    @State private var payer: Int?
    @State private var trustedText = ""
    @State private var resetText = ""
    @State private var years = 1
    @State private var months = 0
    /// Testnet only: a vault that ends after five minutes, to go through everything.
    @State private var isTest = false
    @State private var made: InheritanceID?
    @State private var isSending = false

    private var account: String { WalletManager.shared.currentWallet?.publicAddress ?? "" }
    private var limit: Int { isTest ? InheritanceID.testMinutes : years * 12 + months }
    private var isLimitValid: Bool { isTest || (1...InheritanceID.longestNewMonths).contains(limit) }
    private var trusted: (script: Data?, problem: String?) {
        guard !trustedText.isEmpty else { return (nil, nil) }
        let typed = VaultRecovery.trustedScript(for: trustedText, account: account)
        // never the Reset Address too (owner, 2026-12-16)
        let reset = isFirst ? validReset : manager.resetAddress.flatMap { KaspaAddress.scriptPublicKey(from: $0) }
        guard let script = typed.script, script == reset else { return typed }
        return (nil, InheritanceManager.Failure.sameAddress.errorDescription)
    }
    /// Any address will do; one of this account's own gives up what it's for, and is said to.
    private var resetScript: Data? { validReset.flatMap { isResetRefused($0) ? nil : $0 } }
    private var resetProblem: String? {
        guard !resetText.isEmpty else { return nil }
        guard let script = validReset else { return AppLocalization.string("That isn't a Kaspa address.") }
        guard isResetRefused(script) else { return nil }
        return (InheritanceManager.isVault(script) ? InheritanceManager.Failure.vaultAddress : .sameAddress).errorDescription
    }
    /// Who it's left to, or one of this account's vaults (owner, 2026-12-16).
    private func isResetRefused(_ script: Data) -> Bool {
        InheritanceManager.isVault(script) || KaspaAddress.scriptPublicKey(from: trustedText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) == script
    }
    private var validReset: Data? {
        let typed = resetText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return KaspaAddress.isValidOnActiveNetwork(typed) ? KaspaAddress.scriptPublicKey(from: typed) : nil
    }
    private var resetIsOwn: Bool { resetScript != nil && VaultRecovery.trustedScript(for: resetText, account: account).script == nil }

    var body: some View {
        ZStack {
            switch step {
            case .payer: payerStep.transition(.move(edge: .leading))
            case .trusted: trustedStep.transition(.move(edge: .trailing))
            case .reset: resetStep.transition(.move(edge: .trailing))
            case .limit: limitStep.transition(.move(edge: .trailing))
            case .review:
                VaultActionView(make: {
                    guard let trusted = trusted.script, let payer else { throw WaitingPeriodManager.BackupFailure.notEnough }
                    return try await manager.planCreate(trusted: trusted, reset: isFirst ? resetScript : nil, months: limit, payerIndex: payer)
                }, onBack: { go(.limit) }, onCancel: { dismiss() }, onBusy: { isSending = $0 }, onChangeFrom: { changingPayer = true; go(.payer) }) { plan, allSent in
                    guard allSent, let id = plan.madeInheritance else { return dismiss() }
                    made = id
                    go(.made)
                }
                .transition(.move(edge: .trailing))
            case .made: if let made { InheritanceReceiveView(id: made).transition(.move(edge: .trailing)) }
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        // only Cancel closes it until it's made, as a Timed Vault's
        .interactiveDismissDisabled(step != .made)
        .idleSendSheet(busy: step == .made || isSending)
        // the balances, again on the shared beat, so Kaspa sent to one shows: only while they're on screen (audit 2026-12-16 BAT-9,
        // 2026-12-20: its own 10 s timer before)
        .task(id: step == .payer) {
            while step == .payer, !Task.isCancelled {
                await AppActiveGate.untilActive()
                payers = await WaitingPeriodManager.shared.backupPayers()
                // the Trusted Address's coins, what tells it and the marker, and the Reset Address's the first time
                busyExtra = await WaitingPeriodManager.shared.busyExtra(payments: isFirst ? 33 : 21)
                loadedPayers = true
                await ForegroundBeat.sleepUntilNextBeat(offset: 4)
            }
        }
    }

    private func go(_ next: Step) { withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { step = next } }

    private func holds(_ index: Int?, _ sompi: UInt64) -> Bool { payers.contains { $0.index == index && $0.balanceSompi >= sompi } }

    private func frame<Content: View>(_ title: LocalizedStringKey, onBack: (() -> Void)?, continueTitle: LocalizedStringKey = "Continue", isEnabled: Bool,
                                      next: @escaping () -> Void, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text(title), onBack: onBack, onCancel: { dismiss() })
            ScrollView {
                VStack(alignment: .leading, spacing: 14, content: content)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
            }
            SendContinueButton(title: continueTitle, isEnabled: isEnabled) { next() }
                .padding(.bottom, 8)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
    }

    private func explain(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var payerStep: some View {
        let most = InheritanceManager.mostSompi(first: isFirst).addingSaturated(busyExtra)
        return frame("Backup", onBack: changingPayer ? { changingPayer = false; go(.review) } : nil, isEnabled: holds(payer, most),
                     next: { go(changingPayer ? .review : .trusted); changingPayer = false }) {
            SendStepQuestion(text: "Back Up Your Vault")
            Text(verbatim: String(format: AppLocalization.string("You need around %1$lld %2$@ in an address that is not your Chatting Address."),
                                  Int((most + 99_999_999) / 100_000_000), KaspaUnit.symbol))
                .font(.body.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            // the payer is the one thing left that could tie them together (audit 2026-12-16 I4)
            if !isFirst { explain("To keep your vaults apart, pay from an address that hasn't paid for another vault.") }
            VaultPayerList(payers: payers.filter { $0.balanceSompi >= most }, isLoaded: loadedPayers, needs: nil, payerIndex: $payer)
        }
    }

    private var trustedStep: some View {
        frame("Trusted Address", onBack: { go(.payer) }, isEnabled: trusted.script != nil, next: { go(isFirst ? .reset : .limit) }) {
            SendStepQuestion(text: "Who will inherit the Kaspa?")
            explain("If you stop checking in, your Kaspa can go to this Trusted Address, and nowhere else. Use an address of the person you're leaving it to. It can't be changed later.")
            explain("Every vault has its own Trusted Address, so you can leave each one to someone else.")
            explain("They don't need anything from you: K finds the vault from this address alone. Anyone who knows the address can see what the vault holds and when it ends.")
            InheritanceAddressField(text: $trustedText, problem: trusted.problem, warning: nil)
        }
    }

    private var resetStep: some View {
        frame("Reset Address", onBack: { go(.trusted) }, isEnabled: resetScript != nil, next: { go(.limit) }) {
            SendStepQuestion(text: "Choose a Reset Address")
            explain("End Early sends everything here, and nowhere else. Best is an address this account's words can't reach, like your KasSigner's or another wallet's. It can't be changed later.")
            explain("You only choose this once: it works for all your vaults. The first check-in or early end shows it to everyone, so vaults that share it can then be linked by anyone who looks.")
            InheritanceAddressField(text: $resetText, problem: resetProblem,
                                    warning: resetIsOwn ? AppLocalization.string("This address is on this account. Anyone with your account's words could end the vault early and take the Kaspa from here.") : nil)
        }
    }

    private var limitStep: some View {
        frame("Inheritance Vaults", onBack: { go(isFirst ? .reset : .trusted) }, continueTitle: "Review", isEnabled: isLimitValid, next: { go(.review) }) {
            SendStepQuestion(text: "How long without a check-in?")
            HStack(spacing: 0) {
                wheel($years, 0...(InheritanceID.longestNewMonths / 12), year: true)
                wheel($months, 0...11, year: false)
            }
            .frame(height: 200)
            .background(sendKaspaGlass(cornerRadius: 18))
            .opacity(isTest ? 0.4 : 1)
            .disabled(isTest)
            if AppSettings.activeNetwork != .mainnet {
                Toggle(isOn: $isTest) { Text("End after 5 minutes, for testing").font(.subheadline) }
                    .tint(.accentColor)
                    .padding(14)
                    .background(sendKaspaGlass(cornerRadius: 18))
            }
            VStack(alignment: .leading, spacing: 4) {
                if limit < 1 {
                    Text("A limit is at least 1 month.").font(.subheadline).foregroundColor(.red)
                } else if !isLimitValid {
                    Text("A limit is at most 2 years.").font(.subheadline).foregroundColor(.red)
                } else {
                    Text(verbatim: InheritanceText.length(months: limit)).font(.headline)
                    Text(verbatim: String(format: AppLocalization.string("Made today, it would end on %@. Every check-in starts it again."),
                                          InheritanceText.day(InheritanceID.clock(months: limit).now() + InheritanceID.firstDays(months: limit), InheritanceID.clock(months: limit))))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(sendKaspaGlass(cornerRadius: 18))
        }
    }

    private func wheel(_ value: Binding<Int>, _ range: ClosedRange<Int>, year: Bool) -> some View {
        Picker("", selection: value) {
            ForEach(range, id: \.self) { n in
                Text(verbatim: Self.row(n, year: year)).tag(n)
            }
        }
        .pickerStyle(.wheel)
        .labelsHidden()
        .frame(maxWidth: .infinity)
        // wheels side by side take each other's touches unless clipped
        .clipped()
        .contentShape(Rectangle())
    }

    private static func row(_ value: Int, year: Bool) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = AppLocalization.locale
        let formatter = DateComponentsFormatter()
        formatter.calendar = calendar
        formatter.unitsStyle = .full
        formatter.allowedUnits = year ? [.year] : [.month]
        formatter.zeroFormattingBehavior = .pad
        return formatter.string(from: year ? DateComponents(year: value) : DateComponents(month: value)) ?? "\(value)"
    }

}

/// An address typed, pasted or scanned, whole, with what's wrong with it under it.
private struct InheritanceAddressField: View {
    @Binding var text: String
    let problem: String?
    let warning: String?
    @State private var scanning = false

    var body: some View {
        TextField(AppLocalization.string("kaspa:…"), text: $text, axis: .vertical)
            .font(.subheadline.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .lineLimit(1...8)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .background(sendKaspaGlass(cornerRadius: 12))
        HStack(spacing: 10) {
            Button {
                if let pasted = UIPasteboard.general.string { text = pasted.trimmingCharacters(in: .whitespacesAndNewlines) }
            } label: {
                Label("Paste", systemImage: "doc.on.clipboard").font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.bordered)
            Button { scanning = true } label: {
                Label("Scan QR", systemImage: "qrcode.viewfinder").font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.bordered)
        }
        .sheet(isPresented: $scanning) {
            QRScannerView { scanned in
                // the address alone: a QR may carry "?amount=" after it
                text = String(scanned.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "?").first ?? "")
                scanning = false
            }
        }
        if let problem {
            Text(verbatim: problem)
                .font(.footnote)
                .foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let warning {
            Label { Text(verbatim: warning) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                .font(.footnote)
                .foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Kaspa in, and what's left to an address that isn't in K

/// Where Kaspa goes in now. The address changes with the end date, so it's worked out each time.
struct InheritanceReceiveView: View {
    let id: InheritanceID
    @ObservedObject private var manager = InheritanceManager.shared
    @EnvironmentObject private var walletManager: WalletManager
    @Environment(\.dismiss) private var dismiss
    @State private var deposit: (address: String, day: Int)?
    @State private var problem: String?
    @State private var isAdding = false
    /// Where the vault's Kaspa sat when `deposit` was worked out: a check-in (here or on another phone) moves it to a new end
    /// date, and the address shown would end at the old one, so it's worked out again (vault test 2026-12-20).
    @State private var shownFor: String?

    private var stateKey: String {
        (manager.held[id] ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
    }

    /// Worked out again; a failure takes the address away rather than leave an old one up.
    private func workOut() async {
        let key = stateKey
        do {
            deposit = try await manager.depositAddress(id)
            problem = nil
            shownFor = key
        } catch {
            deposit = nil
            problem = UserFacingError.message(for: error)
        }
    }

    var body: some View {
        Group {
            if let deposit {
                NavigationStack {
                    AddressReceiveView(
                        title: AppLocalization.string("Receive Kaspa"), address: deposit.address, addressLabel: InheritanceText.title(id),
                        balanceLine: manager.balance(id).map(WaitingPeriodText.amount),
                        notes: [
                            ReceiveNotes.kaspaOnly,
                            ReceiveNote(kind: .info, text: String(format: AppLocalization.string("What arrives here ends on %@ unless you check in. Before that it can only go to your Reset Address."), InheritanceText.day(deposit.day, id.clock))),
                            ReceiveNote(kind: .warning, text: AppLocalization.string("This address changes after every check-in. Don't save it for later.")),
                        ],
                        icon: { KaspaLogoIcon() }, choices: { EmptyView() }
                    )
                    .environment(\.receiveFitsScreen, true)
                    .safeAreaInset(edge: .bottom) {
                        Button {
                            Haptics.impact(.light)
                            // the end date counts from now: worked out at the tap, never when this opened
                            Task {
                                await workOut()
                                // the one just worked out, not the one this button was drawn with
                                if self.deposit != nil { isAdding = true }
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
                    .sheet(isPresented: $isAdding, onDismiss: { Task { await manager.refresh(); await workOut() } }) {
                        if let wallet = walletManager.currentWallet {
                            WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: wallet.balanceSompi,
                                              prefillAddress: deposit.address, prefillName: InheritanceText.title(id), recipientIsFixed: true)
                        }
                    }
                    .closesOnRoute { isAdding = false }
                    .navigationTitle("Receive Kaspa")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
                }
                .task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 8_000_000_000)
                        await AppActiveGate.untilActive()
                        guard !Task.isCancelled else { return }
                        await manager.refresh()
                        // moved by a check-in, or the address shown has reached its end
                        if !isAdding, let shown = self.deposit, stateKey != shownFor || id.clock.now() >= shown.day { await workOut() }
                    }
                }
            } else if let problem {
                StepChoiceSheet(title: "Inheritance Vaults", question: LocalizedStringKey(problem)) { EmptyView() }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(.systemBackground))
        .task {
            while deposit == nil, !Task.isCancelled {
                do {
                    let key = stateKey
                    deposit = try await manager.depositAddress(id)
                    shownFor = key
                } catch {
                    problem = UserFacingError.message(for: error)
                    // its backup may take a moment to land
                    guard case InheritanceManager.Failure.backingUp = error else { return }
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            }
        }
    }
}

/// A Trusted Address that isn't in K, another wallet's or somebody else's: what's left to it, found on chain.
struct InheritanceLookUpView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var problem: String?
    @State private var isLooking = false

    var body: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Inheritance Vaults"), onCancel: { dismiss() })
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SendStepQuestion(text: "Look Up a Trusted Address")
                    Text("K already checks this account's addresses, its Cold Storage and its multisig wallets. This is for an address in another wallet. An ended vault can be sent on from any K: it can only go to its Trusted Address.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    InheritanceAddressField(text: $text, problem: problem, warning: nil)
                        .onChange(of: text) { _ in problem = nil }
                    if isLooking { ProgressView().frame(maxWidth: .infinity) }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            SendContinueButton(title: "Look Up", isEnabled: !text.isEmpty && !isLooking) {
                isLooking = true
                Task {
                    defer { isLooking = false }
                    do {
                        try await InheritanceManager.shared.lookUp(text)
                        Haptics.success()
                        dismiss()
                    } catch { problem = UserFacingError.message(for: error) }
                }
            }
            .padding(.bottom, 8)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
    }
}

/// What's kept on chain for the vaults, part by part (owner, 2026-12-16: as Timed Vaults').
struct InheritanceBackupView: View {
    var body: some View {
        VaultBackupList(note: "This is your Kaspa, paid when you made your vaults. With it, your account's words find every vault on any Kaspa full node, and a vault's Trusted Address finds that vault. Your words and keys are never in it. A vault's part comes back when you delete it, and the rest when you reset.") {
            await InheritanceManager.shared.backupLines()?.map { line in
                switch line.kind {
                case .reset:
                    return .init(id: line.id, icon: "arrow.uturn.backward", title: AppLocalization.string("Reset Address"),
                                 detail: "Scrambled with your account's words, so only you can read it. It works for all your vaults.", coins: line.coins)
                case .vault(let id):
                    return .init(id: line.id, icon: "hourglass", title: InheritanceText.title(id),
                                 detail: "Its Trusted Address, scrambled so only you can read it, its limit and the day it was made, and what lets its Trusted Address find it.", coins: line.coins)
                }
            }
        }
    }
}

// MARK: - History

/// One transaction: what it was, what came of it, when, and how much. A tap opens it in the explorer.
private struct InheritanceMoveRow: View {
    let move: InheritanceManager.Move
    /// In Details, where every vault's are together.
    var showsVault = false

    private var title: LocalizedStringKey {
        switch move.kind {
        case .received: return "Received"
        case .checkedIn: return "Checked In"
        case .claimed: return "Claimed"
        case .ended: return "Ended Early"
        }
    }
    private var place: String? {
        switch move.kind {
        case .received: return nil
        case .checkedIn: return move.day.map { String(format: AppLocalization.string("Ends %@"), InheritanceText.day($0, InheritanceID(raw: move.vault).clock)) }
        case .claimed: return String(format: AppLocalization.string("To %@"), AppLocalization.string("Trusted Address"))
        case .ended: return String(format: AppLocalization.string("To %@"), AppLocalization.string("Reset Address"))
        }
    }
    private var tint: Color { move.kind == .received ? .green : move.kind == .checkedIn ? .accentColor : .red }
    private var icon: String {
        move.kind == .received ? "arrow.down.circle.fill" : move.kind == .checkedIn ? "checkmark.circle.fill" : "arrow.up.circle.fill"
    }

    var body: some View {
        Button {
            guard let url = AppSettings.load().kaspaExplorer.txURL(for: move.txId) else { return }
            Haptics.impact(.light)
            KaChatLinkRouter.openAnywhere(url)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.title2).foregroundColor(tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.caption.weight(.semibold)).foregroundColor(tint)
                    if showsVault { Text(verbatim: move.name).font(.caption2.weight(.medium)).foregroundColor(.primary) }
                    if let place { Text(verbatim: place).font(.caption2.weight(.medium)).foregroundColor(.secondary).lineLimit(1).minimumScaleFactor(0.8) }
                    Text(verbatim: move.txId)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let at = move.at {
                        Text(verbatim: Date(timeIntervalSince1970: Double(at) / 1000).formatted(.dateTime.year().month(.abbreviated).day().hour().minute().locale(AppLocalization.locale)))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(verbatim: "\(move.kind == .checkedIn ? "" : move.kind == .received ? "+" : "-")\(KaspaUnit.plain(move.sompi)) \(KaspaUnit.symbol)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(tint)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .layoutPriority(1)
                    Image(systemName: "arrow.up.right.square").font(.caption).foregroundColor(.accentColor)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("View in Explorer"))
    }
}

/// Every transaction of one vault, as a Timed Vault's.
struct InheritanceHistoryView: View {
    let id: InheritanceID
    @ObservedObject private var manager = InheritanceManager.shared
    @State private var incomplete = false
    @State private var isLoading = false
    @State private var copied = false

    var body: some View {
        let moves = manager.moves(of: id)
        VStack(spacing: 0) {
            // where its Kaspa is now: it moves with every check-in
            KaspaAddressBalanceCard(label: InheritanceText.title(id), address: manager.endDay(id).flatMap { manager.contract(id)?.address(day: $0) }, sompi: manager.balance(id) ?? 0)
            List {
                if let trusted = manager.trustedAddress(id) {
                    Section {
                        Button {
                            UIPasteboard.general.string = trusted
                            Haptics.success()
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: "person.badge.shield.checkmark.fill").foregroundColor(.accentColor)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Trusted Address").font(.subheadline.weight(.semibold)).foregroundColor(.primary)
                                    SendReviewAddress(address: trusted)
                                    Text("Where this vault goes if you stop checking in.").font(.footnote).foregroundColor(.secondary)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.subheadline.weight(.semibold)).foregroundColor(.accentColor)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(Text("Copy Address"))
                    }
                }
                if isLoading && moves.isEmpty {
                    HStack { Spacer(); ProgressView(); Spacer() }
                } else if moves.isEmpty && incomplete {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Could not load transactions.").foregroundColor(.secondary)
                        Button("Try Again") { Task { await load() } }.font(.subheadline.weight(.semibold))
                    }
                } else if moves.isEmpty {
                    Text("No transactions yet.").foregroundColor(.secondary)
                } else {
                    if isLoading {
                        HStack { Spacer(); ProgressView(); Spacer() }
                    } else if incomplete {
                        Text("Some transactions could not be loaded. Pull to refresh to try again.").font(.caption).foregroundColor(.orange)
                    }
                    ForEach(moves) { InheritanceMoveRow(move: $0) }
                }
            }
            .listStyle(.insetGrouped)
            .refreshable { await load() }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            isLoading = true
            // the push lands first, as an address's page does
            try? await Task.sleep(nanoseconds: 420_000_000)
            await load()
        }
    }

    private func load() async {
        isLoading = true
        incomplete = await !manager.readHistory(of: id)
        isLoading = false
    }
}

// MARK: - Details, and reset

/// The Reset Address, the backup, and every vault's history, deleted ones' too. Who each is left to is on its own card.
struct InheritanceDetailsView: View {
    @ObservedObject private var manager = InheritanceManager.shared
    @State private var repairing = false
    @State private var toastMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if manager.needsBackup { VaultBackupCard { repairing = true } }
                if let reset = manager.resetAddress {
                    card("arrow.uturn.backward", "Reset Address", reset, "Where End Early sends a vault. It works for all your vaults.")
                }
                if manager.hasSetup {
                    VaultBackupLink(detail: "Your Kaspa kept on chain so your words and each vault's Trusted Address can find it, and what each part is for.") { InheritanceBackupView() }
                }
                Text("History")
                    .font(.headline)
                    .padding(.horizontal, 4)
                    .padding(.top, 4)
                let moves = manager.allMoves
                if moves.isEmpty {
                    Text("No history yet.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 4)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(moves) { move in
                            InheritanceMoveRow(move: move, showsVault: true).padding(.vertical, 6)
                            if move.id != moves.last?.id { Divider() }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(sendKaspaGlass(cornerRadius: 20))
                }
            }
            .padding(16)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .navigationTitle("Inheritance Vault Details")
        .task { for id in manager.vaults { _ = await manager.readHistory(of: id) } }
        .refreshable { for id in manager.vaults { _ = await manager.readHistory(of: id) } }
        .navigationBarTitleDisplayMode(.inline)
        .closesOnRoute { repairing = false }
        .sheet(isPresented: $repairing, onDismiss: { Task { await manager.run() } }) { InheritanceRepairView() }
        .toast(message: toastMessage)
    }

    private func card(_ icon: String, _ title: LocalizedStringKey, _ address: String, _ detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: icon).foregroundColor(.accentColor)
                Text(title).font(.headline)
                Spacer(minLength: 4)
                Button {
                    UIPasteboard.general.string = address
                    Haptics.success()
                    withAnimation(.easeOut(duration: 0.2)) { toastMessage = AppLocalization.string("Copied") }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { withAnimation(.easeIn(duration: 0.2)) { toastMessage = nil } }
                } label: {
                    Image(systemName: "doc.on.doc").font(.subheadline.weight(.semibold))
                }
                .accessibilityLabel(Text("Copy Address"))
            }
            Text(verbatim: address)
                .font(.caption.monospaced())
                .foregroundColor(.secondary)
                .textSelection(.enabled)
            Text(detail)
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 20))
    }
}

/// A part of the backup missing: which address pays to send it again, then its Review.
private struct InheritanceRepairView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var payers: [SpendingAddressEntry] = []
    @State private var loaded = false
    @State private var payer: Int?
    @State private var reviewing = false
    private var need: UInt64 { max(InheritanceManager.shared.missingSompi, WaitingPeriodManager.markerPayerSompi) }

    var body: some View {
        if reviewing, let payer {
            VaultActionView(make: { try await InheritanceManager.shared.planRepair(payerIndex: payer) }, onBack: { reviewing = false }, onCancel: { dismiss() }) { _, _ in dismiss() }
        } else {
            VStack(spacing: 0) {
                SendStepHeader(titleText: Text("Back Up Again"), onCancel: { dismiss() })
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        // what's missing: from a coin to everything of a vault (audit 2026-12-16 I11)
                        Text(verbatim: String(format: AppLocalization.string("You need around %1$lld %2$@ in an address that is not your Chatting Address."),
                                              Int((need + 99_999_999) / 100_000_000), KaspaUnit.symbol))
                            .font(.body.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                        VaultPayerList(payers: payers.filter { $0.balanceSompi >= need }, isLoaded: loaded, needs: nil, payerIndex: $payer)
                    }
                    .padding(20)
                }
                SendContinueButton(title: "Review", isEnabled: payer != nil) { reviewing = true }.padding(.bottom, 8)
            }
            .background(Color(.systemBackground).ignoresSafeArea())
            .task {
                payers = await WaitingPeriodManager.shared.backupPayers()
                loaded = true
            }
        }
    }
}

/// Reset (as Timed Vaults'): only with every vault empty, and a yes to what it costs.
private struct InheritanceResetView: View {
    @ObservedObject private var manager = InheritanceManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var reviewing = false
    @State private var understands = false

    private var own: [InheritanceID] { manager.vaults }
    private var isClear: Bool { own.allSatisfy { manager.balance($0) == 0 } }

    var body: some View {
        if reviewing {
            VaultActionView(make: { try await manager.planReset() }, onBack: { reviewing = false }, onCancel: { dismiss() }) { _, _ in dismiss() }
        } else {
            VStack(spacing: 0) {
                SendStepHeader(titleText: Text("Reset Inheritance Vaults"), onCancel: { dismiss() })
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        SendStepQuestion(text: isClear ? "Ready to Reset" : "Move All Kaspa Out First")
                        if !own.isEmpty {
                            VStack(spacing: 0) {
                                ForEach(own, id: \.self) { id in
                                    let balance = manager.balance(id)
                                    HStack(alignment: .top, spacing: 12) {
                                        Image(systemName: balance == 0 ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                            .font(.title3)
                                            .foregroundColor(balance == 0 ? .green : .orange)
                                            .frame(width: 24)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(verbatim: InheritanceText.title(id)).font(.subheadline.weight(.semibold))
                                            if balance != 0 { Text("Use End Early on this vault.").font(.footnote).foregroundColor(.secondary) }
                                        }
                                        Spacer(minLength: 8)
                                        Text(verbatim: balance.map(WaitingPeriodText.amount) ?? "--").font(.subheadline.monospacedDigit()).foregroundColor(.secondary)
                                    }
                                    .padding(14)
                                }
                            }
                            .background(sendKaspaGlass(cornerRadius: 18))
                        }
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "arrow.uturn.backward").foregroundColor(.accentColor).frame(width: 24)
                            Text("The Kaspa used for your backup comes back to you. Your next vault starts with a new Reset Address.")
                                .font(.subheadline)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(16)
                        .background(sendKaspaGlass(cornerRadius: 18))
                        VaultLossWarning(showsTick: isClear, understands: $understands)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
                SendContinueButton(title: "Continue", isEnabled: isClear && understands) { reviewing = true }.padding(.bottom, 8)
            }
            .background(Color(.systemBackground).ignoresSafeArea())
            .task { await manager.lookAgain() }
        }
    }
}
