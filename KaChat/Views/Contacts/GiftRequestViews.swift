import SwiftUI
import UIKit

// MARK: - Gift requests (owner, 2026-12-05)
//
// The screens of Gift Requests (GiftRequestPot.swift is the contract and its transactions).

/// Translated text (the app's own language), and a translated format with its values.
private func L(_ key: String) -> String { AppLocalization.string(key) }
private func Lf(_ key: String, _ args: CVarArg...) -> String {
    String(format: AppLocalization.string(key), locale: AppLocalization.locale, arguments: args)
}

enum GiftRequests {
    /// The screens and the link: on in every build since 2026-12-05 (owner: "we do mainnet cause we are still in
    /// TestFlight"). One switch, should it ever need to come back out.
    static let isPreview = true

    /// About what a request costs the pot, for "About N requests": a note of a few words is 0.0011 KAS at the network's
    /// least, a full one about 0.002.
    static let usualFeeSompi: UInt64 = 150_000
    /// Version 2's note is a quantum-safe box, about 1,160 bytes more: about 0.0037 KAS a request.
    static func usualFeeSompi(version: Int) -> UInt64 { version == 2 ? 375_000 : usualFeeSompi }

    static func short(_ address: String) -> String {
        let bare = address.hasPrefix("kaspa:") ? String(address.dropFirst(6)) : address
        guard bare.count > 14 else { return bare }
        return "\(bare.prefix(6))…\(bare.suffix(6))"
    }
}

/// A gift request link: whose it is. `https://share.kdigitalfreedom.app/ask/<address>`, `kachat://ask/<address>`. The
/// pot's address comes from it alone (`GiftRequestPot(ownerAddress:)`).
struct GiftAskLink: Equatable, Identifiable {
    let address: String
    var id: Data { Data(address.utf8) }

    init(address: String) { self.address = address.lowercased() }

    init?(rawAddress: String) {
        let raw = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.count <= 100, let address = KaspaAddress.onActiveNetwork(raw) else { return nil }
        self.address = address.lowercased()
    }

    var url: URL? {
        let bare = address.hasPrefix("kaspa:") ? String(address.dropFirst(6)) : address
        return URL(string: "https://share.kdigitalfreedom.app/ask/\(bare)")
    }
}

// MARK: - The owner's side: Kaspa Gifts > Gift Requests

/// Your gift request link and the pot that pays for requests (the requests themselves are chats).
struct GiftRequestsView: View {
    @ObservedObject private var store = GiftRequestManager.shared
    @EnvironmentObject private var walletManager: WalletManager
    @State private var showsQR = false
    @State private var showsHelp = false
    @State private var asksTakeOut = false
    @State private var isAdding = false
    @State private var copied = false
    @State private var problem: String?
    /// When the pot takes its next request: a coin just added (or just used) waits 10 minutes first, and a test right
    /// after Add Kaspa counted down for no reason the owner could see (owner, 2026-12-06).
    @State private var potTurnAt: Date?

    private var link: GiftAskLink? { store.link }

    var body: some View {
        // the link and the pot alone: requests are chats (owner, 2026-12-06), so the Waiting / Gifted / Ignored lists
        // are gone (audit 2026-12-10, dead code)
        ScrollView {
            VStack(spacing: 14) {
                linkCard
                potCard
                // the gifts you've given moved to Wallet > Covenants > Kaspa Gifts (owner, 2026-12-07)
            }
            .padding(16)
        }
        .refreshable { await store.refresh(force: true) }
        .background(Color(.systemBackground).ignoresSafeArea())
        .navigationTitle(L("Referral Link"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { showsHelp = true } label: { Image(systemName: "questionmark.circle") }
                    .accessibilityLabel(Text(verbatim: L("How Gift Requests Work")))
            }
        }
        .panelQuestion("Take Everything Out?",
                       note: L("Your pot's Kaspa goes to your Chatting Address, and your link stops accepting requests until you add Kaspa again."),
                       isPresented: $asksTakeOut,
                       choices: [
                           .init(title: "Take It Out", icon: "arrow.uturn.backward", action: takeOut),
                           .init(title: "Cancel", icon: "xmark"),
                       ])
        .panelNotice("Couldn't Do That", $problem)
        // a route elsewhere closes these (audit 2026-12-08-4 M7)
        .closesOnRoute { showsHelp = false; showsQR = false; isAdding = false }
        .sheet(isPresented: $showsHelp) { GiftRequestsHelpView() }
        .sheet(isPresented: $showsQR) {
            VStack(spacing: 0) {
                SendStepHeader(titleText: Text(verbatim: L("Gift Request Link")))
                Spacer(minLength: 0)
                GiftLinkQR(url: link?.url, label: "Gift Request Link",
                           note: "Put it in your bio, or show it. Someone new scans it, makes a K account and asks you for a gift.")
                    .padding(.horizontal, 24)
                Spacer(minLength: 0)
            }
            .qrScreenBackground()
            .safeAreaInset(edge: .bottom) {
                SendContinueButton(title: "Done", isEnabled: true) { showsQR = false }
            }
        }
        // Add Kaspa: an ordinary send to the pot's address
        .sheet(isPresented: $isAdding) {
            if let wallet = walletManager.currentWallet, let pot = store.pot?.address {
                WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: wallet.balanceSompi,
                                  prefillAddress: pot, prefillName: L("Gift Request Pot"), recipientIsFixed: true,
                                  fixedRecipient: .giftRequestPot,
                                  onSent: { _ in store.addedToPot() })
            }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            copied = false
        }
        .task {
            // opening the screen reads the pot; people's histories keep their 10-minute rule, a pull asks them (L22)
            await store.refresh(force: true, scansGifts: false)
            while !Task.isCancelled {
                // on the foreground beat, not a timer of its own (audit 2026-12-07 L12)
                await ForegroundBeat.sleepUntilNextBeat(offset: 2.6)
                guard !Task.isCancelled else { return }
                // nothing asked while K isn't active (audit 2026-12-10-2 L10)
                guard UIApplication.shared.applicationState == .active else { continue }
                // the pot every beat; people's histories only every 10 minutes (audit 2026-12-08-3 L20)
                await store.refresh(force: true, scansGifts: false)
            }
        }
    }

    private func takeOut() {
        Task {
            do {
                try await store.takeOut()
                Haptics.success()
            } catch {
                Haptics.error()
                problem = UserFacingError.message(for: error)
            }
        }
    }

    // MARK: Link

    private var linkCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "link")
                    .font(.headline)
                    .foregroundColor(.accentColor)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Color.accentColor.opacity(0.18)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: L("Your Referral Link"))
                        .font(.headline)
                    Text(verbatim: L("For your bio. You decide who gets a gift."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                pill(copied ? "Copied" : "Copy Link", icon: copied ? "checkmark" : "doc.on.doc", isFilled: true) {
                    guard let url = link?.url else { return }
                    UIPasteboard.general.string = url.absoluteString
                    Haptics.success()
                    copied = true
                }
                pill("QR Code", icon: "qrcode", isFilled: false) { showsQR = true }
            }
            if store.potSompi != nil, !store.isTaking {
                Label("Your pot is empty, so your link isn't accepting requests. Add Kaspa to open it again.",
                      systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(sendKaspaGlass(cornerRadius: 20))
    }

    // MARK: Pot

    private var potCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: L("Request Pot"))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Text(verbatim: store.potSompi.map { "\(KaspaUnit.plain($0)) \(KaspaUnit.symbol)" } ?? "–")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .monospacedDigit()
                }
                Spacer(minLength: 8)
                if let pot = store.potSompi, store.isTaking {
                    Text(verbatim: Lf("About %@ requests", (pot / GiftRequests.usualFeeSompi(version: store.pot?.version ?? 1)).formatted()))
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                }
            }
            Text(verbatim: L("Pays each request's fee. The rest only ever comes back to you."))
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let potTurnAt, potTurnAt > Date(), store.isTaking {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let left = max(0, Int(potTurnAt.timeIntervalSince(context.date).rounded(.up)))
                    Label(Lf("Your link takes its next request in %@.", String(format: "%d:%02d", left / 60, left % 60)),
                          systemImage: "hourglass")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                pill("Add Kaspa", icon: "plus", isFilled: false) { isAdding = true }
                pill(store.isTakingOut ? "Taking Out…" : "Take Out", icon: "arrow.uturn.backward", isFilled: false) {
                    guard !store.isTakingOut, (store.potSompi ?? 0) > 0 else { return }
                    asksTakeOut = true
                }
                .opacity((store.potSompi ?? 0) > 0 ? 1 : 0.45)
            }
        }
        .padding(14)
        .background(sendKaspaGlass(cornerRadius: 20))
        // the pot's next turn, read again when its Kaspa changes and while one is coming
        .task(id: store.potSompi) {
            guard let owner = walletManager.currentWallet?.publicAddress else { return }
            while !Task.isCancelled {
                // nothing asked while K isn't active (audit 2026-12-10-2 L10)
                await AppActiveGate.untilActive()
                guard !Task.isCancelled else { return }
                let next = await GiftRequestAsker.status(of: GiftAskLink(address: owner)).readyAt
                potTurnAt = next
                guard let next else { return }
                // the turn itself when it comes before the shared foreground beat, else the beat: no 60 s timer of its
                // own (audit 2026-12-10-6 B6)
                let untilTurn = max(next.timeIntervalSinceNow + 2, 5)
                let untilBeat = ForegroundBeat.delayToNextBeat(interval: ForegroundBeat.interval, offset: 3, now: Date())
                if untilTurn < untilBeat {
                    try? await Task.sleep(nanoseconds: UInt64(untilTurn * 1_000_000_000))
                } else {
                    await ForegroundBeat.sleepUntilNextBeat(offset: 3)
                }
            }
        }
    }

    private func pill(_ title: String, icon: String, isFilled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            Label(L(title), systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundColor(isFilled ? .black : .accentColor)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background(Capsule().fill(isFilled ? Color.accentColor : Color.accentColor.opacity(0.18)))
        }
        .buttonStyle(.plain)
    }
}

/// The question mark on Gift Requests (owner, 2026-12-05): everything about it, in full.
private struct GiftRequestsHelpView: View {
    @Environment(\.dismiss) private var dismiss

    private struct Part: Identifiable {
        let icon: String
        let title: String
        let text: String
        var id: String { title }
    }

    // where requests land and how often the pot takes one, as it really works (audit 2026-12-10-4 L5)
    private let parts: [Part] = [
        .init(icon: "link", title: "What It Is",
              text: "A link that never runs out, for your bio or anywhere you post. Someone new to K taps it, makes an account and asks you for a gift. You see each request and decide who gets Kaspa. Nothing is paid until you say so."),
        .init(icon: "person.badge.plus", title: "What Someone New Does",
              text: "They tap your link, install K and create an account. K offers to ask you for a gift as part of getting started, with a short message if they like. They need no Kaspa to ask. The pot takes up to 5 requests back to back, then about one every 2 minutes, so a request may wait its turn; K counts it down."),
        .init(icon: "sparkles", title: "Only Brand-New Accounts",
              text: "An account that has already received or sent anything can't ask. It's for welcoming people to K, not for anyone who wants free Kaspa."),
        .init(icon: "checklist", title: "What You See",
              text: "Each request comes into Message & Gift Requests as a message from whoever asked, with what they wrote. Each is signed by the address it names, so nobody can ask in someone else's name. A line on it helps you decide: New Account, their username, and Asked Before when the same person or phone asked earlier."),
        .init(icon: "gift.fill", title: "Gifting",
              text: "Tap Send a Gift on the request, choose which of your addresses it comes from and how much, then swipe up to send. It shows in your chat with them. Or tap Ignore: they aren't told, and you can still send them Kaspa later."),
        .init(icon: "drop.fill", title: "The Request Pot",
              text: "Someone new has no Kaspa, and every request needs a small network fee. Your pot pays it, about 0.001 to 0.002 KAS a request. It takes up to 5 requests back to back, then about one every 2 minutes. K keeps your pot as up to 5 coins. Its rules are kept by Kaspa's network itself: whatever isn't spent on fees can only ever come back to you, so nobody can take it, not even with your link. Add Kaspa to it whenever you like, or take it out. While it holds Kaspa your link accepts requests; once it's empty, your link says it isn't accepting requests right now."),
        .init(icon: "shield.lefthalf.filled", title: "If Someone Abuses It",
              text: "A program can send fake requests, but it can never take Kaspa: you decide every gift. The worst it can do is fill your list and use up some of your pot in fees, about 1.8 KAS a day at most. Keep the pot small and top it up. If your link is being spammed, tap Take Out: your link stops accepting requests until you add Kaspa again."),
        .init(icon: "lock.fill", title: "Privacy",
              text: "A request's message and address are sealed so only you can read them. Anyone can see on the network that your pot paid for a request, but not who asked or what they said."),
        .init(icon: "server.rack", title: "No Server",
              text: "Requests travel on Kaspa's network, not through a K server. K reads your pot from the network and its history from Kaspa's public explorer API, which anyone can run. With K closed, K's push service tells you a request came in: it watches your pot's address and nothing more."),
    ]

    var body: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text(verbatim: L("How Gift Requests Work")))
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(parts) { part in
                        HStack(alignment: .top, spacing: 14) {
                            Image(systemName: part.icon)
                                .font(.headline)
                                .foregroundColor(.accentColor)
                                .frame(width: 40, height: 40)
                                .background(Circle().fill(Color.accentColor.opacity(0.18)))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: L(part.title))
                                    .font(.headline)
                                Text(verbatim: L(part.text))
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            SendContinueButton(title: "Done", isEnabled: true) { dismiss() }
        }
    }
}

// MARK: - The newcomer's side: the link tapped

/// A gift request link tapped or scanned: whose it is, a message, and Ask for a Gift. In the Welcome Guide of a new
/// account it's one of the guide's steps (`onDone`), as a gift's is. The pot takes one request every ten minutes: one
/// that comes during a wait counts down to its turn, and goes out the next time K opens if K is closed before then.
struct GiftAskView: View {
    let link: GiftAskLink
    var onDone: ((_ leftUnopened: Bool) -> Void)? = nil
    @EnvironmentObject private var walletManager: WalletManager
    @Environment(\.dismiss) private var dismiss
    @State private var username: String?
    @State private var message = ""
    @State private var phase: Phase = .ready
    @State private var status: GiftRequestAsker.Status = .checking
    /// Whether this account has never received or sent anything: nil while it's checked or when that couldn't be told.
    @State private var isNew: Bool?
    @State private var couldntCheck = false
    @State private var problem: String?
    /// When the pot's next turn is, while this request waits for it.
    @State private var turnAt: Date?
    @State private var checks = 0
    /// Following a request that went on waiting without this screen, for as long as the screen is up.
    @State private var following = false
    @FocusState private var typing: Bool

    private enum Phase { case ready, sending, sent }

    private var pot: GiftRequestPot? { GiftRequestPot(ownerAddress: link.address) }
    private var isOwn: Bool { link.address == walletManager.currentWallet?.publicAddress.lowercased() }
    private var askedBefore: Bool { pot?.address.map(GiftRequestPhone.hasAsked) ?? false }
    private var who: String { username.map { "@\($0)" } ?? GiftRequests.short(link.address) }
    private var canAsk: Bool { !isOwn && !askedBefore && isNew == true && status != .closed && status != .checking }

    var body: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text(verbatim: L("Ask for a Gift")))
            ScrollView {
                VStack(spacing: 18) {
                    ZStack(alignment: .bottomTrailing) {
                        KNSAvatarView(avatarURLString: nil, fallbackText: username ?? "K", size: 104, contactAddress: link.address)
                        Image(systemName: phase == .sent ? "checkmark.circle.fill" : "gift.fill")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundColor(.black)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill(phase == .sent ? Color.green : Color.accentColor))
                            .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 3))
                            .offset(x: 4, y: 4)
                    }
                    .padding(.top, 28)
                    Text(verbatim: who)
                        .font(.title2.weight(.bold))
                    content
                    if let problem {
                        Text(verbatim: problem)
                            .font(.footnote)
                            .foregroundColor(.red)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .safeAreaInset(edge: .bottom) { bottomBar }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: phase)
        .interactiveDismissDisabled(phase == .sending)
        .task(id: checks) { await check() }
        // ends with the screen (audit 2026-12-06 M4)
        .task(id: following) {
            guard following else { return }
            await followWaiting()
            following = false
        }
    }

    /// Whose link it is, whether its pot is open (and when its next turn is), and whether this account is brand new:
    /// asked of the network every time, in the Welcome Guide too, since an import runs the guide as well.
    private func check() async {
        couldntCheck = false
        async let name = KachatNamesRegistry.shared.verifiedUsername(address: link.address)
        async let state = GiftRequestAsker.status(of: link)
        if onDone != nil, !walletManager.justImportedWallet {
            // made a moment ago in this Welcome Guide: nothing to ask the network
            isNew = true
        } else if let me = walletManager.currentWallet?.publicAddress {
            let unused = await GiftRequestAsker.isUnused(me)
            isNew = unused
            couldntCheck = unused == nil
        }
        let (open, next) = await state
        status = open
        if phase != .sending { turnAt = next }
        // A request of this account to this link is already waiting (K left or closed mid-wait): the screen shows it
        // going out, not the form again.
        if phase == .ready, let waiting = GiftRequestAsker.pending, waiting.owner == link.address,
           waiting.account == walletManager.currentWallet?.publicAddress.lowercased() {
            phase = .sending
            turnAt = next
            following = true
        }
        username = await name
        // nil is both "no username" and "couldn't check": a few more tries before the address alone stands
        var attempt = 0
        while username == nil, attempt < 5, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(5 + attempt * 5) * 1_000_000_000)
            attempt += 1
            username = await KachatNamesRegistry.shared.verifiedUsername(address: link.address)
        }
    }

    @ViewBuilder
    private var content: some View {
        if isOwn {
            line(L("This is your own gift request link. Someone new who taps it can ask you for a gift."))
        } else if phase == .sent {
            VStack(spacing: 10) {
                Text(verbatim: L("Asked"))
                    .font(.title3.weight(.semibold))
                line(Lf("If %@ sends you Kaspa, it lands on your Chatting Address and you'll get a notification. Nothing more to do.", who))
            }
            .transition(.opacity)
        } else if askedBefore {
            line(Lf("You've already asked %@ for a gift. If they send you Kaspa, it lands on your Chatting Address.", who))
        } else if couldntCheck {
            line(L("K couldn't check your account just now. Check your connection and try again."))
        } else if isNew == nil || status == .checking {
            ProgressView().padding(.top, 8)
        } else if isNew == false {
            line(L("Gift requests are for brand-new K accounts, and this one has been used."))
        } else if status == .closed {
            line(L("This link isn't accepting requests right now."))
        } else {
            line(Lf("%@ gives Kaspa to people new to K. Ask, and they decide.", who))
            VStack(alignment: .leading, spacing: 6) {
                TextField(L("Say hi (optional)"), text: $message, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($typing)
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.primary.opacity(0.07)))
                    .onChange(of: message) { text in
                        // characters and bytes both: a note has to fit the pot's fee (audit 2026-12-05-2 L5)
                        var cut = String(text.prefix(GiftRequestNote.messageLimit))
                        while cut.utf8.count > GiftRequestNote.messageBytes { cut.removeLast() }
                        if cut != text { message = cut }
                    }
                HStack {
                    Text(verbatim: Lf("Only %@ can read it, with your new address.", who))
                    Spacer()
                    Text(verbatim: "\(message.count)/\(GiftRequestNote.messageLimit)")
                        .monospacedDigit()
                }
                .font(.caption)
                .foregroundColor(.secondary)
                turnNote
            }
            .padding(.top, 4)
            .disabled(phase == .sending)
        }
    }

    /// The pot's turn, counted down: before asking ("the next turn is in 7 minutes"), and while waiting for it.
    @ViewBuilder
    private var turnNote: some View {
        if let turnAt, turnAt > Date() {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = max(0, Int(turnAt.timeIntervalSince(context.date).rounded(.up)))
                let clock = String(format: "%d:%02d", left / 60, left % 60)
                Label(phase == .sending
                      ? Lf("Your request goes out in %@, when the pot's next turn comes. Keep K open, or it goes the next time you open K.", clock)
                      : Lf("This link is busy right now. The next turn is in %@: ask now and it goes out then.", clock),
                      systemImage: "hourglass")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        if couldntCheck, phase != .sent, !isOwn {
            SendContinueButton(title: "Try Again", isEnabled: true, onCancel: { close(leftUnopened: true) }) { checks += 1 }
        } else if canAsk, phase != .sent {
            SendContinueButton(title: phase == .sending ? (turnAt == nil ? "Asking…" : "Waiting for Its Turn…") : "Ask for a Gift",
                               isEnabled: phase == .ready, onCancel: { close(leftUnopened: true) }, action: ask)
        } else {
            // In the Welcome Guide a link that could still be used comes up again after it (audit 2026-12-10-4 L5)
            SendContinueButton(title: "Done", isEnabled: true) { close(leftUnopened: !linkIsSpent) }
        }
    }

    /// Nothing more this link can do for this account: asked, its own, closed, asked before, or the account is used.
    private var linkIsSpent: Bool {
        phase == .sent || isOwn || status == .closed || askedBefore || isNew == false
    }

    private func line(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.body)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The request goes out through the owner's pot: no Kaspa of this account's own. If its turn hasn't come, it waits
    /// (counted down); left, it stays pending and K sends it later.
    private func ask() {
        typing = false
        problem = nil
        // checked and sealed before anything closes, so what's wrong is said here (audit 2026-12-06 M2, M3)
        let request: GiftRequestAsker.Prepared
        do {
            request = try GiftRequestAsker.prepare(link, message: message)
        } catch {
            Haptics.error()
            problem = UserFacingError.message(for: error)
            return
        }
        Haptics.impact(.medium)
        // The pot's turn is a while off: nobody sits on this screen for it (owner, 2026-12-06). It waits by itself,
        // counted down in the link owner's chat (`GiftRequestCountdown`), and the Welcome Guide goes on.
        if let turnAt, turnAt.timeIntervalSinceNow > 5 {
            guard GiftRequestCountdown.shared.start(request, turnAt: turnAt) else {
                problem = UserFacingError.message(for: GiftRequestAsker.Failure.anotherWaiting)
                return
            }
            close(leftUnopened: false)
            return
        }
        // A wait found only after the tap goes to the countdown in the chat too, and the screen closes: nobody sits
        // through a whole turn here (audit 2026-12-10-4 L5).
        let handOver = GiftRequestHandOver()
        guard let sending = GiftRequestAsker.start(request, onWait: { next in
            if handOver.done { GiftRequestCountdown.shared.waiting(next); return }
            turnAt = next
            guard let next, next.timeIntervalSinceNow > 5, let task = handOver.task else { return }
            handOver.done = true
            GiftRequestCountdown.shared.adopt(request, sending: task, turnAt: next)
            close(leftUnopened: false)
        }) else {
            problem = UserFacingError.message(for: GiftRequestAsker.Failure.anotherWaiting)
            return
        }
        handOver.task = sending
        phase = .sending
        // a little time from iOS if K is left in the middle of the wait (what's left goes the next time K opens)
        let background = GiftRequestBackgroundTime()
        Task {
            defer { background.end() }
            do {
                _ = try await sending.value
                guard !handOver.done else { return }
                Haptics.success()
                turnAt = nil
                phase = .sent
            } catch {
                guard !handOver.done else { return }
                Haptics.error()
                problem = UserFacingError.message(for: error)
                if case GiftRequestAsker.Failure.closed = error { status = .closed }
                phase = .ready
            }
        }
    }

    /// A request that went on waiting without this screen: on with it if nothing is sending it, and the screen follows it.
    private func followWaiting() async {
        if !GiftRequestAsker.isRunning { GiftRequestAsker.resumePending() }
        // what's local is looked at every 2 s; the node only on the foreground beat, or once when the turn comes, and
        // never while K isn't active (audit 2026-12-10-2 L10: a UTXO read and the DAA every 2 s)
        func nextBeat() -> Date {
            let now = Date()
            return now.addingTimeInterval(ForegroundBeat.delayToNextBeat(interval: ForegroundBeat.interval, offset: 2.6, now: now))
        }
        var nextRead = nextBeat()
        var turnRead: Date?
        while phase == .sending, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            guard GiftRequestAsker.pending != nil else {
                phase = askedBefore ? .sent : .ready
                return
            }
            // nothing is sending it (its wait ran out, or the account changed): kept for the next time K opens, and the
            // screen doesn't sit on "Waiting for Its Turn…" for good (audit 2026-12-06 M4)
            guard GiftRequestAsker.isRunning else {
                phase = .ready
                problem = L("Your gift request goes out the next time you open K.")
                return
            }
            let now = Date()
            let turnCame = turnAt.map { $0 <= now && $0 != turnRead } ?? false
            guard now >= nextRead || turnCame, UIApplication.shared.applicationState == .active else { continue }
            turnRead = turnAt
            nextRead = nextBeat()
            turnAt = await GiftRequestAsker.status(of: link).readyAt
        }
    }

    private func close(leftUnopened: Bool) {
        if let onDone { onDone(leftUnopened) } else { dismiss() }
    }
}


// MARK: - A request waiting for its turn, counted down in the chat

/// A gift request waiting for the pot's next turn (each of its coins takes one every 10 minutes), sent by itself when it
/// comes. It's a message in the link owner's chat from the moment it's asked, and that message counts down (owner,
/// 2026-12-06: a toast over every screen before; the request is a chat now). This holds the state the row reads.
@MainActor
final class GiftRequestCountdown: ObservableObject {
    static let shared = GiftRequestCountdown()

    enum Phase: Equatable {
        /// When it goes out; nil while it's being sent.
        case waiting(Date?)
        case sent
        /// It couldn't go out yet: it's kept, and goes the next time K opens.
        case later
        /// It can't go: why, in a few words (audit 2026-12-06 M2).
        case failed(String)
    }

    @Published private(set) var phase: Phase?
    /// Whose request it is: another account signed in on this phone sees nothing of it.
    @Published private(set) var account: String?
    /// The asker's row in the owner's chat (`GiftRequestChat.askId`).
    @Published private(set) var rowId: String?

    /// Its row settled elsewhere (found to have gone, or let go): the countdown no longer speaks for it (audit
    /// 2026-12-08-5 L19).
    func settled(_ row: String) {
        guard rowId == row else { return }
        phase = nil
        rowId = nil
    }

    /// A prepared request on its way: false when one is already going.
    @discardableResult
    func start(_ request: GiftRequestAsker.Prepared, turnAt: Date? = nil) -> Bool {
        guard let sending = GiftRequestAsker.start(request, onWait: { [weak self] next in self?.phase = .waiting(next) }) else {
            return false
        }
        adopt(request, sending: sending, turnAt: turnAt)
        return true
    }

    /// The pot's next turn, heard by a request the ask screen started and handed over (audit 2026-12-10-4 L5).
    func waiting(_ next: Date?) {
        guard rowId != nil, phase != .sent else { return }
        phase = .waiting(next)
    }

    /// A request already on its way (`sending`), followed from here: the row in the owner's chat and its countdown.
    /// The ask screen hands one over when it finds the wait only after the tap (audit 2026-12-10-4 L5).
    func adopt(_ request: GiftRequestAsker.Prepared, sending: Task<String, Error>, turnAt: Date?) {
        let row = GiftRequestChat.askId(account: request.account, owner: request.link.address, message: request.message)
        account = request.account.lowercased()
        rowId = row
        phase = .waiting(turnAt)
        // the owner's chat, with the request in it, at once: the countdown is there
        if WalletManager.shared.currentWallet?.publicAddress.lowercased() == request.account.lowercased() {
            GiftRequestChat.post(txId: row, with: request.link.address, message: request.message, at: Date(), isOutgoing: true)
        }
        // a little time from iOS if K is left; what's left goes the next time K opens
        let background = GiftRequestBackgroundTime()
        Task {
            defer { background.end() }
            do {
                _ = try await sending.value
                Haptics.success()
                phase = .sent
            } catch {
                if GiftRequestAsker.pending(for: request.account) != nil {
                    phase = .later
                } else {
                    // the screen has closed: said in the chat, or nobody hears it (audit 2026-12-06 M2)
                    let why = UserFacingError.message(for: error)
                    phase = .failed(why)
                    GiftRequestChat.markFailed(row, why: why, account: request.account)
                }
            }
        }
    }
}

/// The ask screen's request, once the countdown took it over (audit 2026-12-10-4 L5).
@MainActor
private final class GiftRequestHandOver {
    var task: Task<String, Error>?
    var done = false
}

/// A little time from iOS when K is left in the middle of a wait, given back when the wait ends or when iOS asks for it,
/// whichever comes first, and only once: with no expiration handler iOS ended K (audit 2026-12-06 H3).
@MainActor
private final class GiftRequestBackgroundTime {
    private var id: UIBackgroundTaskIdentifier = .invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "gift-request") { [weak self] in
            // on the main thread, and ended before this returns
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}


