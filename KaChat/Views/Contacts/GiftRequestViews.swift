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

// MARK: - Kaspa Gifts' first screen

/// What Wallet's Kaspa Gifts opens on (owner, 2026-12-05): send a gift or receive one, your gift request link, and the
/// gifts you've given under them (`GiftRequests.isPreview` is the one switch; off, Wallet opens `KaspaGiftsView`).
struct KaspaGiftsHomeView: View {
    @ObservedObject private var manager = KaspaGiftManager.shared
    @ObservedObject private var requests = GiftRequestManager.shared
    @EnvironmentObject private var walletManager: WalletManager
    @State private var showsRequests = false
    @State private var isGiving = false
    @State private var isReceiving = false
    @State private var showsGiven = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SendStepQuestion(text: "What do you want to do?")
                ActionSheetRow(title: "Send a Kaspa Gift",
                               subtitle: "A link or QR code with Kaspa in it. The first to open it gets it.",
                               systemImage: "gift.fill") { isGiving = true }
                ActionSheetRow(title: "Receive a Kaspa Gift",
                               subtitle: "Scan or paste a gift someone gave you.",
                               systemImage: "qrcode.viewfinder") { isReceiving = true }
                ActionSheetRow(title: "Create or View Your Gift Request Link",
                               subtitle: requests.waiting.isEmpty
                                   ? "A permanent link for others to request a gift from you."
                                   : Lf("A permanent link for others to request a gift from you. %d waiting for you.", requests.waiting.count),
                               systemImage: "hand.raised.fill") { showsRequests = true }
                Text(verbatim: L("Gifts You've Given"))
                    .font(.headline)
                    .padding(.top, 10)
                ActionSheetRow(title: manager.sent.isEmpty ? L("None Yet") : Lf("%d Given", manager.sent.count),
                               subtitle: manager.lockedSompi > 0
                                   ? Lf("%@ waiting to be opened", "\(KaspaUnit.plain(manager.lockedSompi)) \(KaspaUnit.symbol)")
                                   : L("Each gift shows here until it's opened, or yours again."),
                               systemImage: "tray.full.fill") { showsGiven = true }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .navigationTitle("Kaspa Gifts")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showsGiven) { KaspaGiftsView() }
        .navigationDestination(isPresented: $showsRequests) { GiftRequestsView() }
        .sheet(isPresented: $isGiving) {
            if let wallet = walletManager.currentWallet {
                WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: wallet.balanceSompi, isGift: true)
            }
        }
        .sheet(isPresented: $isReceiving) { KaspaGiftReceiveView() }
        .task {
            manager.load()
            await requests.refresh()
        }
    }
}

// MARK: - The owner's side: Kaspa Gifts > Gift Requests

/// Your gift request link, the pot that pays for requests, and the requests themselves.
struct GiftRequestsView: View {
    @ObservedObject private var store = GiftRequestManager.shared
    @EnvironmentObject private var walletManager: WalletManager
    @State private var showsQR = false
    @State private var showsHelp = false
    @State private var asksClearAll = false
    @State private var asksTakeOut = false
    @State private var isAdding = false
    @State private var copied = false
    @State private var problem: String?
    @State private var asksIgnore: GiftRequestManager.Request?
    @State private var giftingTo: GiftRequestManager.Request?
    /// `.link` is the screen Kaspa Gifts opens: the link, the pot, and a square for each kind of request with its count
    /// (owner, 2026-12-05), each opening this screen on its list.
    var page: Page = .link

    enum Page: CaseIterable {
        case waiting, gifted, ignored, link

        var name: String {
            switch self {
            case .waiting: return "Waiting"
            case .gifted: return "Gifted"
            case .ignored: return "Ignored"
            case .link: return "Your Link"
            }
        }

        var icon: String {
            switch self {
            case .waiting: return "hourglass"
            case .gifted: return "gift.fill"
            case .ignored: return "hand.raised.slash"
            case .link: return "link"
            }
        }
    }

    private var link: GiftAskLink? { store.link }

    var body: some View {
        Group {
            switch page {
            case .link:
                ScrollView {
                    VStack(spacing: 14) {
                        linkCard
                        potCard
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                            countTile(.waiting, count: store.waiting.count)
                            countTile(.gifted, count: store.gifted.count)
                            countTile(.ignored, count: store.ignored.count)
                        }
                    }
                    .padding(16)
                }
                .refreshable { await store.refresh(force: true) }
            case .waiting:
                requestList(store.waiting, empty: "No requests waiting. Share your link to get some.", icon: "tray")
            case .gifted:
                requestList(store.gifted, empty: "Nobody gifted yet. Who you gift shows here.", icon: "gift")
            case .ignored:
                requestList(store.ignored, empty: "Nothing ignored. Requests you ignore show here, and you can still gift them.",
                            icon: "hand.raised.slash")
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .navigationTitle(L(page == .link ? "Gift Requests" : page.name))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if page == .link {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showsHelp = true } label: { Image(systemName: "questionmark.circle") }
                        .accessibilityLabel(Text(verbatim: L("How Gift Requests Work")))
                }
            }
            if page == .ignored, !store.ignored.isEmpty {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Clear All") { asksClearAll = true }
                }
            }
        }
        .panelQuestion("Delete All Ignored Requests?",
                       note: L("They leave this list for good. Someone who asks again shows up as a new request."),
                       isPresented: $asksClearAll,
                       choices: [
                           .init(title: "Delete All", icon: "trash", isDestructive: true) {
                               Haptics.success()
                               withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { store.clearIgnored() }
                           },
                           .init(title: "Cancel", icon: "xmark"),
                       ])
        .panelQuestion("Take Everything Out?",
                       note: L("Your pot's Kaspa goes to your Chatting Address, and your link stops accepting requests until you add Kaspa again."),
                       isPresented: $asksTakeOut,
                       choices: [
                           .init(title: "Take It Out", icon: "arrow.uturn.backward", action: takeOut),
                           .init(title: "Cancel", icon: "xmark"),
                       ])
        .panelQuestion("Ignore This Request?",
                       note: L("They aren't told. It moves to Ignored, where you can still gift them."),
                       isPresented: Binding(get: { asksIgnore != nil }, set: { if !$0 { asksIgnore = nil } }),
                       choices: [
                           .init(title: "Ignore", icon: "hand.raised.slash", isDestructive: true) { [id = asksIgnore?.id] in
                               // the request as the panel opened: closing it clears `asksIgnore` before this runs
                               guard let id else { return }
                               withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { store.answer(id, .ignored) }
                           },
                           .init(title: "Cancel", icon: "xmark"),
                       ])
        .panelNotice("Couldn't Do That", $problem)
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
        // Gift: Send Kaspa to their Chatting Address, from whichever address and as much as you like
        .sheet(item: $giftingTo) { request in
            if let wallet = walletManager.currentWallet {
                WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: wallet.balanceSompi,
                                  prefillAddress: request.address, prefillName: request.username.map { "@\($0)" } ?? L("Someone New"),
                                  recipientIsFixed: true, fixedRecipient: .person,
                                  onSent: { txId in
                                      withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                                          store.answer(request.id, .gifted(sompi: 0, txId: txId))
                                      }
                                      Task {
                                          try? await Task.sleep(nanoseconds: 4_000_000_000)
                                          await store.refresh(force: true)
                                      }
                                  })
            }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            copied = false
        }
        .task {
            await store.refresh(force: true)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard !Task.isCancelled else { return }
                await store.refresh(force: true)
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

    /// Waiting, Gifted or Ignored with how many, as Wallet's squares (`WalletSquare`, owner 2026-12-05), each opening
    /// its list.
    private func countTile(_ kind: Page, count: Int) -> some View {
        NavigationLink { GiftRequestsView(page: kind) } label: {
            WalletSquare(title: LocalizedStringKey(kind.name), systemImage: kind.icon,
                         detail: AnyView(Text(verbatim: "\(count)")
                             .foregroundColor(kind == .waiting && count > 0 ? .accentColor : .secondary)))
        }
        .buttonStyle(.plain)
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
                    Text(verbatim: L("Your Gift Request Link"))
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
                    Text(verbatim: Lf("About %@ requests", (pot / GiftRequests.usualFeeSompi).formatted()))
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
    }

    // MARK: Requests

    @ViewBuilder
    private func requestList(_ requests: [GiftRequestManager.Request], empty: String, icon: String) -> some View {
        if requests.isEmpty {
            ScrollView {
                VStack(spacing: 10) {
                    Image(systemName: icon)
                        .font(.scaled(size: 36))
                        .foregroundColor(.secondary)
                    Text(verbatim: empty)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 24)
                .padding(.top, 96)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await store.refresh(force: true) }
        } else {
            // a List for the swipe: Ignored's rows slide left to Delete (owner, 2026-12-05)
            List {
                ForEach(requests) { request in
                    requestCard(request)
                        .padding(.vertical, 6)
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            if request.isIgnored {
                                Button(role: .destructive) {
                                    Haptics.impact(.medium)
                                    withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { store.delete(request.id) }
                                } label: {
                                    Label("Delete", systemImage: "trash.fill")
                                }
                                .tint(.red)
                            }
                        }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .refreshable { await store.refresh(force: true) }
        }
    }

    private func requestCard(_ request: GiftRequestManager.Request) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                KNSAvatarView(avatarURLString: nil, fallbackText: request.username ?? "?", size: 44, contactAddress: request.address)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: request.username.map { "@\($0)" } ?? GiftRequests.short(request.address))
                        .font(.headline)
                        .lineLimit(1)
                    Text(verbatim: request.at.formatted(.relative(presentation: .named).locale(AppLocalization.locale)))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
            }
            if !request.message.isEmpty {
                Text(verbatim: request.message)
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.07)))
            }
            GiftRequestFacts(request: request)
            switch request.answer {
            case .waiting:
                HStack(spacing: 8) {
                    pill("Gift", icon: "gift.fill", isFilled: true) { giftingTo = request }
                    pill("Ignore", icon: "hand.raised.slash", isFilled: false) { asksIgnore = request }
                }
            case .gifted(let sompi, _):
                HStack(spacing: 8) {
                    Label(sompi > 0 ? Lf("Gifted %@", "\(KaspaUnit.plain(sompi)) \(KaspaUnit.symbol)") : L("Gifted"), systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.green)
                    Spacer()
                    Button("View Profile") { KaChatLinkRouter.open(.profile(address: request.address)) }
                        .font(.subheadline.weight(.semibold))
                }
            case .ignored:
                HStack(spacing: 8) {
                    Label("Ignored", systemImage: "hand.raised.slash")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("Gift Anyway") { giftingTo = request }
                        .font(.subheadline.weight(.semibold))
                }
            }
        }
        .padding(16)
        .background(sendKaspaGlass(cornerRadius: 20))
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

    private let parts: [Part] = [
        .init(icon: "link", title: "What It Is",
              text: "A link that never runs out, for your bio or anywhere you post. Someone new to K taps it, makes an account and asks you for a gift. You see each request and decide who gets Kaspa. Nothing is paid until you say so."),
        .init(icon: "person.badge.plus", title: "What Someone New Does",
              text: "They tap your link, install K and create an account. K offers to ask you for a gift as part of getting started, with a short message if they like. They need no Kaspa to ask. The pot takes one request every 10 minutes, so a request may wait its turn; K counts it down."),
        .init(icon: "sparkles", title: "Only Brand-New Accounts",
              text: "An account that has already received or sent anything can't ask. It's for welcoming people to K, not for anyone who wants free Kaspa."),
        .init(icon: "checklist", title: "What You See",
              text: "Each request shows their new address, their username if they have one, their message and when they asked. Each is signed by the address it names, so nobody can ask in someone else's name. Tags help you decide: New Account or Has History, Username, and Asked Before when the same person or phone asked earlier."),
        .init(icon: "gift.fill", title: "Gifting",
              text: "Pick Gift on a request, choose which of your addresses it comes from and how much, then swipe up to send. It goes straight to their Chatting Address, with no link to open, and they get a notification. Or Ignore it: they aren't told, and you can still gift them later."),
        .init(icon: "drop.fill", title: "The Request Pot",
              text: "Someone new has no Kaspa, and every request needs a small network fee. Your pot pays it, about 0.001 to 0.002 KAS a request, one request every 10 minutes. K keeps your pot as one coin. Its rules are kept by Kaspa's network itself: whatever isn't spent on fees can only ever come back to you, so nobody can take it, not even with your link. Add Kaspa to it whenever you like, or take it out. While it holds Kaspa your link accepts requests; once it's empty, your link says it isn't accepting requests right now."),
        .init(icon: "shield.lefthalf.filled", title: "If Someone Abuses It",
              text: "A program can send fake requests, but it can never take Kaspa: you decide every gift. The worst it can do is fill your list and use up some of your pot in fees, about 0.36 KAS a day at most, since the pot pays for one request every 10 minutes at 0.0025 KAS at most. Keep the pot small and top it up. Take your Kaspa out of the pot at any time and your link stops accepting requests."),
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

/// What K knows about whoever asked, so the decision is quick: new or not, a username or not, asked before.
private struct GiftRequestFacts: View {
    let request: GiftRequestManager.Request

    var body: some View {
        HStack(spacing: 6) {
            switch request.isNewAccount {
            case true?: chip("New Account", icon: "sparkles", color: .green)
            case false?: chip("Has History", icon: "clock.arrow.circlepath", color: .orange)
            case nil: chip("Checking…", icon: "ellipsis", color: .secondary)
            }
            if request.username != nil {
                chip("Username", icon: "at", color: .accentColor)
            }
            if request.askedBefore {
                chip("Asked Before", icon: "exclamationmark.triangle.fill", color: .orange)
            }
            Spacer(minLength: 0)
        }
    }

    private func chip(_ title: String, icon: String, color: Color) -> some View {
        Label(L(title), systemImage: icon)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .foregroundColor(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(color.opacity(0.15)))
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
                      : Lf("This link takes one request every 10 minutes. The next turn is in %@: ask now and it goes out then.", clock),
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
            SendContinueButton(title: "Done", isEnabled: true) { close(leftUnopened: false) }
        }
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
        // The pot's turn is a while off: nobody sits on this screen for it (owner, 2026-12-06). It waits by itself, with
        // a countdown over every screen (`GiftRequestCountdown`), and the Welcome Guide goes on.
        if let turnAt, turnAt.timeIntervalSinceNow > 5 {
            guard GiftRequestCountdown.shared.start(request, turnAt: turnAt) else {
                problem = UserFacingError.message(for: GiftRequestAsker.Failure.anotherWaiting)
                return
            }
            close(leftUnopened: false)
            return
        }
        guard let sending = GiftRequestAsker.start(request, onWait: { next in turnAt = next }) else {
            problem = UserFacingError.message(for: GiftRequestAsker.Failure.anotherWaiting)
            return
        }
        phase = .sending
        // a little time from iOS if K is left in the middle of the wait (what's left goes the next time K opens)
        let background = GiftRequestBackgroundTime()
        Task {
            defer { background.end() }
            do {
                _ = try await sending.value
                Haptics.success()
                turnAt = nil
                phase = .sent
            } catch {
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
            turnAt = await GiftRequestAsker.status(of: link).readyAt
        }
    }

    private func close(leftUnopened: Bool) {
        if let onDone { onDone(leftUnopened) } else { dismiss() }
    }
}


// MARK: - A request waiting for its turn, counted down over every screen

/// A gift request waiting for the pot's next turn (one request every 10 minutes), sent by itself when it comes: a
/// toast at the top of every screen, the Welcome Guide's too, says when (owner, 2026-12-06). In a window of its own
/// that takes no touches, so it sits above full-screen screens and never in the way.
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
    private var window: UIWindow?
    private var hiding: Task<Void, Never>?

    /// A prepared request on its way, counted down: false when one is already going, and then the toast is left as it
    /// is (audit 2026-12-06 L5).
    @discardableResult
    func start(_ request: GiftRequestAsker.Prepared, turnAt: Date? = nil) -> Bool {
        guard let sending = GiftRequestAsker.start(request, onWait: { [weak self] next in self?.phase = .waiting(next) }) else {
            return false
        }
        hiding?.cancel()
        phase = .waiting(turnAt)
        show()
        // a little time from iOS if K is left; what's left goes the next time K opens
        let background = GiftRequestBackgroundTime()
        Task {
            defer { background.end() }
            do {
                _ = try await sending.value
                Haptics.success()
                phase = .sent
                hide(after: 4)
            } catch {
                if GiftRequestAsker.pending(for: request.account) != nil {
                    phase = .later
                } else {
                    // the screen has closed: said here, or nobody hears it (audit 2026-12-06 M2)
                    Haptics.error()
                    phase = .failed(UserFacingError.message(for: error))
                }
                hide(after: 6)
            }
        }
        return true
    }

    private func hide(after seconds: Double) {
        hiding?.cancel()
        hiding = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.25)) { self.phase = nil }
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, self.phase == nil else { return }
            self.window?.isHidden = true
            self.window = nil
        }
    }

    private func show() {
        guard window == nil else { return }
        // At launch (a request resumed as K opens) the app's scene isn't up yet: try again shortly, while there's
        // still something to show.
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else {
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.phase != nil else { return }
                self.show()
            }
            return
        }
        let window = TouchlessWindow(windowScene: scene)
        window.windowLevel = .alert - 1
        let host = UIHostingController(rootView: GiftRequestCountdownToast().preferredColorScheme(.dark))
        host.view.backgroundColor = .clear
        window.rootViewController = host
        window.isHidden = false
        self.window = window
    }

    /// Takes no touches: everything under it works as if it weren't there.
    private final class TouchlessWindow: UIWindow {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
    }
}

private struct GiftRequestCountdownToast: View {
    @ObservedObject private var countdown = GiftRequestCountdown.shared

    var body: some View {
        VStack {
            Spacer()
            if let phase = countdown.phase {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    HStack(spacing: 8) {
                        Image(systemName: icon(phase))
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.accentColor)
                        Text(verbatim: text(phase, now: context.date))
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                            .foregroundColor(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(Capsule().fill(Color(white: 0.13)))
                    .overlay(Capsule().stroke(Color.accentColor.opacity(0.35), lineWidth: 1))
                    .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                }
                .padding(.horizontal, 20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // just above the dock (owner, 2026-12-06), and above the Welcome Guide's buttons
        .padding(.bottom, 76)
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: countdown.phase)
    }

    private func icon(_ phase: GiftRequestCountdown.Phase) -> String {
        switch phase {
        case .waiting: return "hourglass"
        case .sent: return "checkmark.circle.fill"
        case .later: return "clock.arrow.circlepath"
        case .failed: return "exclamationmark.circle.fill"
        }
    }

    private func text(_ phase: GiftRequestCountdown.Phase, now: Date) -> String {
        switch phase {
        case .waiting(let at):
            guard let at, at > now else { return L("Sending your gift request…") }
            let left = max(0, Int(at.timeIntervalSince(now).rounded(.up)))
            return Lf("Request your gift in %@", String(format: "%d:%02d", left / 60, left % 60))
        case .sent: return L("Gift request sent")
        case .later: return L("Your gift request goes out the next time you open K.")
        case .failed(let why): return why
        }
    }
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
