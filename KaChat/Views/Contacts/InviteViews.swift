import SwiftUI

/// Invites (owner, 2026-12-04, INVITES.md): how many a username has ready, the links made, and the pot they come out of.
struct InvitesView: View {
    /// "Checking…" or that no node answered (audit 2026-12-08-2 L23)
    @ObservedObject private var nodeWatch = NodeAnswerWatch.shared
    @ObservedObject private var manager = InviteManager.shared
    @EnvironmentObject private var walletManager: WalletManager
    @Environment(\.dismiss) private var dismiss
    @State private var shown: InviteManager.Made?
    @State private var isAdding = false
    @State private var isGifting = false
    @State private var problem: String?
    @State private var asksAboutPot = false

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                ready
                pot
                let sent = manager.sent
                if !sent.isEmpty {
                    Text("Your Invites")
                        .font(.headline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 10)
                    ForEach(sent) { item in
                        Button {
                            Haptics.impact(.light)
                            shown = item
                        } label: { row(item) }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(16)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .navigationTitle("Invites")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // not while an invite is being made, as a swipe can't close it then (audit 2026-12-10-4 L5)
            ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() }.disabled(manager.isMaking) }
        }
        .safeAreaInset(edge: .bottom) { bottom }
        .sheet(item: $shown) { InviteDetailView(address: $0.address) }
        .sheet(isPresented: $isAdding) { InvitePotAddView() }
        .sheet(isPresented: $isGifting) {
            if let wallet = walletManager.currentWallet {
                WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: wallet.balanceSompi, isGift: true)
            }
        }
        // a route elsewhere closes them, so none stays over what it opens (audit 2026-12-10 M5)
        .closesOnRoute {
            shown = nil
            isAdding = false
            isGifting = false
        }
        .panelNotice("Couldn't Make an Invite", $problem)
        .panelQuestion("Shared Pot", note: AppLocalization.string("Every invite comes out of it. Anyone can add to it, and the network lets nothing out of it but invites: one a week for each username, up to 5 saved. An invite nobody opens in 30 days goes back. Renewing, listing or moving a username starts its count over."),
                       isPresented: $asksAboutPot, choices: potChoices)
        .interactiveDismissDisabled(manager.isMaking)
        .task {
            manager.load()
            // reads histories from the REST API, which can be slow: what counts comes from the nodes
            Task { await manager.run() }
            // on the foreground beat, and nothing while K isn't active (audit 2026-12-10 L3)
            while !Task.isCancelled {
                if !manager.isMaking, UIApplication.shared.applicationState == .active { await manager.refresh() }
                await ForegroundBeat.sleepUntilNextBeat(offset: 4)
            }
        }
        // a pull looks for links made on any device too, not only the counts (owner, 2026-12-10)
        .refreshable { await manager.rescan() }
    }

    // MARK: How many

    private var ready: some View {
        VStack(spacing: 6) {
            Text("Invites Ready")
                .font(.subheadline)
                .foregroundColor(.secondary)
            Text(verbatim: manager.isLoaded || manager.readyCount > 0 ? "\(manager.readyCount)" : "…")
                .font(.system(size: 52, weight: .bold, design: .rounded))
                .monospacedDigit()
            Text(verbatim: line)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(18)
        .background(sendKaspaGlass(cornerRadius: 20))
    }

    private var line: String {
        let given = "\(KaspaUnit.plain(InviteContracts.givenSompi)) \(KaspaUnit.symbol)"
        let what = String(format: AppLocalization.string("Each gives someone new %@ to start with, out of the shared pot."), given)
        // not read yet because no node answers: said so, never "…" for the whole outage (audit 2026-12-08-2 L23)
        guard manager.isLoaded else { return nodeWatch.noNode ? what + "\n" + ChatService.noNodeAnsweredMessage : what }
        guard manager.hasUsername || manager.savedCount > 0 else {
            return what + "\n" + AppLocalization.string("Own a username to make them: one a week, up to 5 saved.")
        }
        guard let next = manager.nextDate else { return what }
        return what + "\n" + String(format: AppLocalization.string("The next one comes %@."), KaspaGiftText.shortDay(UInt64(max(0, next.timeIntervalSince1970) * 1000)))
    }

    /// The pot's address in the chosen explorer (owner, 2026-12-09), then OK.
    private var potChoices: [FloatingActionMenu.Item] {
        var items: [FloatingActionMenu.Item] = []
        if let address = manager.potAddress, let url = AppSettings.load().kaspaExplorer.addressURL(for: address) {
            items.append(.init(title: "View in Explorer", icon: "globe") { Task { @MainActor in KaChatLinkRouter.openAnywhere(url) } })
        }
        return items + [.init(title: "OK", icon: "checkmark")]
    }

    private var pot: some View {
        HStack(spacing: 14) {
            Button {
                Haptics.impact(.light)
                asksAboutPot = true
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text("Shared Pot")
                        Image(systemName: "info.circle")
                    }
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    Text(verbatim: manager.potSompi.map { "\(KaspaUnit.plain($0)) \(KaspaUnit.symbol)" } ?? "…")
                        .font(.title3.weight(.semibold))
                        .foregroundColor(.primary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                Haptics.impact(.light)
                isAdding = true
            } label: {
                Label("Add", systemImage: "plus")
                    .font(.headline)
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 18)
                    .frame(height: 44)
                    .background(Capsule().fill(Color.accentColor.opacity(0.18)))
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(sendKaspaGlass(cornerRadius: 20))
    }

    private func row(_ item: InviteManager.Made) -> some View {
        let state = manager.state(of: item.address)
        return HStack(spacing: 14) {
            Image(systemName: InviteText.symbol(state))
                .font(.headline)
                .foregroundColor(state.isOver ? .secondary : .accentColor)
                .frame(width: 44, height: 44)
                .background(Circle().fill((state.isOver ? Color.secondary : Color.accentColor).opacity(0.18)))
            Text(verbatim: InviteText.line(item, state))
                .font(.subheadline)
                .foregroundColor(.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Text(verbatim: item.createdAt.formatted(.dateTime.month(.abbreviated).day().locale(AppLocalization.locale)))
                .font(.caption)
                .foregroundColor(.secondary)
            Image(systemName: "chevron.forward")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 20))
        .contentShape(RoundedRectangle(cornerRadius: 20))
    }

    // MARK: Making one

    @ViewBuilder
    private var bottom: some View {
        if manager.isLoaded, !manager.hasUsername, manager.savedCount == 0 {
            SendContinueButton(title: "Get a Username", isEnabled: true) {
                dismiss()
                PendingTabRoute.pending = .kachatNames
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    NotificationCenter.default.post(name: .openKachatName, object: nil)
                }
            }
        } else if manager.isLoaded, manager.potIsLow {
            // the same thing out of one's own Kaspa, which needs no pot
            SendContinueButton(title: "Add to the Pot", isEnabled: true,
                               secondaryTitle: "Gift Kaspa", secondaryIcon: "gift.fill", onSecondary: { isGifting = true }) { isAdding = true }
        } else {
            SendContinueButton(title: manager.isMaking ? "Making…" : "Invite Someone", isEnabled: manager.readyCount > 0 && !manager.isMaking, action: make)
        }
    }

    private func make() {
        Haptics.impact(.medium)
        Task {
            do {
                let item = try await manager.make()
                Haptics.success()
                shown = item
            } catch {
                guard !(error is CancellationError) else { return }
                Haptics.error()
                problem = UserFacingError.message(for: error)
            }
            await manager.refresh()
        }
    }
}

/// On a username's own page, while it has invites ready: everything the owner can do to it starts their count over.
struct InviteKeepNote: View {
    let name: String
    @ObservedObject private var manager = InviteManager.shared

    var body: some View {
        if let count = manager.earners.first(where: { $0.id == name })?.count, count > 0 {
            VStack(alignment: .leading, spacing: 12) {
                Label {
                    Text(verbatim: String(format: AppLocalization.string("Invites ready: %@. Renewing, listing or moving this username starts its count over, so keep them first."), "\(count)"))
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "envelope.fill").foregroundColor(.accentColor)
                }
                .font(.subheadline)
                Button {
                    Haptics.impact(.medium)
                    Task {
                        do {
                            try await manager.keep(from: name)
                            Haptics.success()
                        } catch {
                            Haptics.error()
                            manager.keepProblem = UserFacingError.message(for: error)
                        }
                    }
                } label: {
                    Text(manager.isMaking ? "Keeping…" : "Keep Them")
                        .font(.headline)
                        .foregroundColor(.accentColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                }
                .buttonStyle(.plain)
                .disabled(manager.isMaking)
            }
            .padding(16)
            .background(sendKaspaGlass(cornerRadius: 20))
            .padding(.horizontal, 16)
        }
    }
}

/// On that page itself: the note is nothing at all until there's something to say, and a view that isn't there loads nothing.
struct InviteKeeping: ViewModifier {
    let isOwner: Bool
    @ObservedObject private var manager = InviteManager.shared

    func body(content: Content) -> some View {
        content
            .panelNotice("Something Went Wrong", $manager.keepProblem)
            .task(id: isOwner) { if isOwner { await manager.refresh() } }
    }
}

/// Under Select on Chats, for whoever owns a username (owner, 2026-12-04: the only way to Invites).
struct InviteChatsButton: View {
    @ObservedObject private var names = KachatExpiredNamesModel.shared
    @State private var isShown = false

    private func takeRoute() {
        guard InvitesRoute.pending else { return }
        InvitesRoute.pending = false
        isShown = true
    }

    private var isOwner: Bool {
        #if DEBUG
        if InviteManager.isFake { return true }
        #endif
        return names.ownsAny
    }

    var body: some View {
        if isOwner {
            Button {
                Haptics.impact(.light)
                isShown = true
            } label: {
                // the name of what's shown can take the room (Private Chats): then the envelope alone
                ViewThatFits(in: .horizontal) {
                    label { HStack(spacing: 6) { Image(systemName: "envelope.fill"); Text("Invite") } }
                    label { Image(systemName: "envelope.fill") }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Invite"))
            // read ahead, so Invites opens with its numbers (owner, 2026-12-06)
            .task { await InviteManager.shared.refreshIfStale() }
            .sheet(isPresented: $isShown) { NavigationStack { InvitesView() } }
            // a route elsewhere closes Invites (audit 2026-12-10 M5)
            .closesOnRoute { isShown = false }
            // an invite's notification (`InvitesRoute`)
            .onAppear { takeRoute() }
            .onReceive(NotificationCenter.default.publisher(for: .openInvites)) { _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { takeRoute() }
            }
        }
    }

    private func label<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .font(.subheadline.weight(.semibold))
            .foregroundColor(.accentColor)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
            .padding(.vertical, 6)
    }
}

/// Kaspa for everyone's invites, from one of your addresses.
struct InvitePotAddView: View {
    @EnvironmentObject private var walletManager: WalletManager

    var body: some View {
        if let wallet = walletManager.currentWallet, let pot = InviteManager.shared.potAddress {
            WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: wallet.balanceSompi,
                              prefillAddress: pot, prefillName: AppLocalization.string("Shared Pot"), recipientIsFixed: true, isForInvites: true)
        }
    }
}

@MainActor
enum InviteText {
    static func symbol(_ state: InviteManager.State) -> String {
        switch state {
        case .opened: return "checkmark"
        case .returned: return "arrow.uturn.backward"
        case .unknown, .empty, .waiting: return "envelope.fill"
        }
    }

    static func line(_ item: InviteManager.Made, _ state: InviteManager.State) -> String {
        switch state {
        case .unknown: return NodeAnswerWatch.checking
        case .empty: return AppLocalization.string("On its way…")
        case .waiting:
            let ends = item.createdAt.addingTimeInterval(Double(InviteContracts.current.linkBack) / 10)
            guard ends > Date() else { return AppLocalization.string("Not opened. It's going back to the pot.") }
            return String(format: AppLocalization.string("Not opened yet. Back to the pot on %@."), KaspaGiftText.shortDay(UInt64(ends.timeIntervalSince1970 * 1000)))
        case .opened: return AppLocalization.string("Opened")
        case .returned: return AppLocalization.string("Back in the pot")
        }
    }
}

/// One invite made: its QR code and link for as long as it opens something.
private struct InviteDetailView: View {
    /// "Checking…" or that no node answered (audit 2026-12-08-2 L23)
    @ObservedObject private var nodeWatch = NodeAnswerWatch.shared
    let address: String
    @ObservedObject private var manager = InviteManager.shared
    @EnvironmentObject private var settingsViewModel: SettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var asksCancel = false
    @State private var problem: String?

    var body: some View {
        let item = manager.made.first { $0.address == address }
        let state = manager.state(of: address)
        let isBusy = manager.working.contains(address)
        let link = item.flatMap { manager.link($0) }
        let canCancel: Bool = { if case .waiting = state { return link != nil } else { return false } }()
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Invite"))
            GeometryReader { space in
                ScrollView {
                    VStack(spacing: 18) {
                        if let item {
                            VStack(spacing: 6) {
                                if !state.isOver {
                                    Text(verbatim: String(format: AppLocalization.string("%@ for someone new"), "\(KaspaUnit.plain(InviteContracts.givenSompi)) \(KaspaUnit.symbol)"))
                                        .font(.title2.weight(.bold))
                                        .multilineTextAlignment(.center)
                                }
                                Text(verbatim: InviteText.line(item, state))
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            if !state.isOver, let link {
                                GiftLinkQR(url: link.url, label: "Invite Link",
                                           note: "Send the link to someone who isn't on K yet, or let them scan it. The first to open it gets the Kaspa, so don't post it in public.")
                            }
                            if let problem {
                                Text(verbatim: problem)
                                    .font(.footnote)
                                    .foregroundColor(.red)
                                    .multilineTextAlignment(.center)
                            }
                            if let txId = item.txId, let url = settingsViewModel.settings.kaspaExplorer.txURL(for: txId) {
                                Button("View in Explorer") { openURL(url) }
                                    .font(.subheadline.weight(.semibold))
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, minHeight: space.size.height)
                }
            }
        }
        .qrScreenBackground()
        .safeAreaInset(edge: .bottom) {
            SendContinueButton(title: "Done", isEnabled: !isBusy,
                               secondaryTitle: canCancel ? "Cancel This Invite" : nil, secondaryIcon: "arrow.uturn.backward",
                               onSecondary: canCancel ? { asksCancel = true } : nil) { dismiss() }
        }
        .panelQuestion("Cancel This Invite?", note: AppLocalization.string("Its link and QR code stop working, and the Kaspa goes back to the shared pot, not to you."),
                       isPresented: $asksCancel, choices: [
                           .init(title: "Cancel This Invite", icon: "arrow.uturn.backward", action: cancel),
                           .init(title: "Not Now", icon: "xmark"),
                       ])
        .interactiveDismissDisabled(isBusy)
        .task {
            while !Task.isCancelled {
                guard let item = manager.made.first(where: { $0.address == address }), let link = manager.link(item) else { return }
                // nothing asked while K isn't active (audit 2026-12-10 L3)
                if UIApplication.shared.applicationState == .active, await manager.refresh(link).isOver { return }
                // on the shared beat, not a timer of its own (audit 2026-12-20)
                await ForegroundBeat.sleepUntilNextBeat(offset: 2)
            }
        }
    }

    private func cancel() {
        guard let item = manager.made.first(where: { $0.address == address }), let link = manager.link(item) else { return }
        problem = nil
        Task {
            do {
                try await manager.cancel(link)
                Haptics.success()
            } catch {
                Haptics.error()
                problem = UserFacingError.message(for: error)
            }
        }
    }
}

/// An invite link tapped or scanned: who it's from, and Open. Then a first person to write to.
struct InviteOpenView: View {
    /// "Checking…" or that no node answered (audit 2026-12-08-2 L23)
    @ObservedObject private var nodeWatch = NodeAnswerWatch.shared
    let link: InviteLink
    @ObservedObject private var manager = InviteManager.shared
    @ObservedObject private var registry = KachatNamesRegistry.shared
    /// Inside the Welcome Guide (owner, 2026-12-05): see `KaspaGiftLinkView.onDone`.
    var onDone: ((_ leftUnopened: Bool) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?
    @State private var justOpened = false
    /// From the tap on: what comes before the send takes a moment too.
    @State private var isOpening = false
    /// Still "Checking…" after a while: the network didn't answer yet, and the screen says so.
    @State private var isSlow = false

    var body: some View {
        let address = link.address ?? ""
        let state = manager.state(of: address)
        let isBusy = manager.working.contains(address)
        let isOwn = manager.isOwn(link)
        let isOurs = manager.openedHere.contains(address)
        let inviter = KachatLive.identityName(link.inviterAddress)
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Invite"))
            Spacer(minLength: 0)
            VStack(spacing: 18) {
                ZStack {
                    Circle().fill(Color.accentColor.opacity(0.16)).frame(width: 148, height: 148)
                    if case .opened = state, isOurs {
                        Image("KaspaLogo").resizable().scaledToFit().frame(width: 104, height: 104)
                            .transition(.scale(scale: 0.2).combined(with: .opacity))
                    } else {
                        Image(systemName: "envelope.fill")
                            .font(.system(size: 62, weight: .semibold))
                            .foregroundColor(.accentColor)
                            .transition(.scale(scale: 1.6).combined(with: .opacity))
                    }
                }
                .scaleEffect(justOpened ? 1.1 : 1)
                if case .opened(let sompi) = state, isOurs, let sompi {
                    Text(verbatim: "\(KaspaUnit.plain(sompi)) \(KaspaUnit.symbol)")
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                }
                Text(verbatim: line(state, isOwn: isOwn, isOurs: isOurs, inviter: inviter))
                    .font(isOurs ? .body : .title3.weight(.semibold))
                    .foregroundColor(isOurs ? .secondary : .primary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if state == .unknown, isSlow, problem == nil {
                    Text("Still checking. If this doesn't change, check your connection.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let problem {
                    Text(verbatim: problem)
                        .font(.footnote)
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 32)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground).ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            if case .waiting = state, !isOwn, !manager.isNotNew {
                let isBusy = isBusy || isOpening
                SendContinueButton(title: isBusy ? "Opening…" : "Open", isEnabled: !isBusy, onCancel: { close(leftUnopened: true) }, action: open)
            } else if isOurs {
                if WalletOnly.isOn {
                    // no chats to say it in
                    SendContinueButton(title: "Done", isEnabled: true) { onDone != nil ? close(leftUnopened: false) : dismiss() }
                } else if onDone != nil {
                    // in the guide: a chat can't open over it, so Say Hi opens it once the guide is done (audit 2026-12-05-2 M14)
                    SendContinueButton(title: "Done", isEnabled: true, secondaryTitle: "Say Hi", secondaryIcon: "bubble.left.fill",
                                       onSecondary: {
                                           InviteSayHi.pending = link.inviterAddress
                                           close(leftUnopened: false)
                                       }) { close(leftUnopened: false) }
                } else {
                    SendContinueButton(title: "Done", isEnabled: true, secondaryTitle: "Say Hi", secondaryIcon: "bubble.left.fill", onSecondary: sayHi) { dismiss() }
                }
            } else {
                SendContinueButton(title: state.isOver ? "Done" : "Close", isEnabled: true) { close(leftUnopened: !state.isOver) }
            }
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.6), value: state)
        .interactiveDismissDisabled(isBusy || isOpening)
        .task {
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            isSlow = true
        }
        .task {
            manager.checkIsNew()
            // every few seconds while one on its way could land; a dead link isn't asked about for ever
            var looks: UInt64 = 0
            while !Task.isCancelled {
                // nothing asked while K isn't active (audit 2026-12-10-2 L10)
                await AppActiveGate.untilActive()
                guard !Task.isCancelled else { return }
                let state = await manager.refresh(link)
                if state.isOver { return }
                looks += 1
                // one waiting is looked at on the shared foreground beat, never a 15 s timer of its own
                // (audit 2026-12-10-6 B6)
                if state == .unknown || state == .empty {
                    try? await Task.sleep(nanoseconds: min(60, looks < 10 ? 3 : looks * 2) * 1_000_000_000)
                } else {
                    await ForegroundBeat.sleepUntilNextBeat(offset: 2.5)
                }
            }
        }
    }

    private func line(_ state: InviteManager.State, isOwn: Bool, isOurs: Bool, inviter: String?) -> String {
        switch state {
        case .unknown: return NodeAnswerWatch.checking
        case .empty: return AppLocalization.string("This invite is still on its way. Give it a moment.")
        case .waiting:
            if isOwn { return AppLocalization.string("This is your own invite. Send it to someone new.") }
            if manager.isNotNew { return AppLocalization.string("Invites are for people who are new. You already have a username.") }
            let given = "\(KaspaUnit.plain(InviteContracts.givenSompi)) \(KaspaUnit.symbol)"
            if let inviter { return String(format: AppLocalization.string("%@ invited you to K, with %@ to start with."), "@" + inviter, given) }
            return String(format: AppLocalization.string("You're invited to K, with %@ to start with."), given)
        case .opened:
            if isOurs { return AppLocalization.string("It's yours. It's on your Chatting Address, and pays for your first messages.") }
            return AppLocalization.string("This invite has already been opened.")
        case .returned: return AppLocalization.string("This invite wasn't opened in time, so it went back.")
        }
    }

    private func open() {
        guard !isOpening else { return }
        isOpening = true
        problem = nil
        Haptics.impact(.medium)
        Task {
            defer { isOpening = false }
            do {
                try await manager.open(link)
                Haptics.success()
                withAnimation(.spring(response: 0.3, dampingFraction: 0.45)) { justOpened = true }
                try? await Task.sleep(nanoseconds: 350_000_000)
                withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) { justOpened = false }
            } catch {
                Haptics.error()
                // the screen itself says that one
                if case InviteManager.Failure.notNew = error {} else { problem = UserFacingError.message(for: error) }
                await manager.refresh(link)
            }
        }
    }

    private func close(leftUnopened: Bool) {
        if let onDone { onDone(leftUnopened) } else { dismiss() }
    }

    private func sayHi() {
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { KaChatLinkRouter.openChat(address: link.inviterAddress) }
    }
}

/// An invite opened in the Welcome Guide whose Say Hi was tapped: the inviter's chat opens once the guide is done.
@MainActor
enum InviteSayHi {
    static var pending: String?
}
