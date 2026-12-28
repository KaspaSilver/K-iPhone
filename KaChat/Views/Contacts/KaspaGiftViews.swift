import SwiftUI
import UniformTypeIdentifiers

/// The calendar with its time in quarters of an hour, the moments a gift can end on: SwiftUI's own offers every minute.
struct QuarterHourCalendar: UIViewRepresentable {
    @Binding var date: Date
    let range: ClosedRange<Date>

    func makeCoordinator() -> Coordinator { Coordinator(date: $date) }

    func makeUIView(context: Context) -> UIDatePicker {
        let picker = UIDatePicker()
        picker.datePickerMode = .dateAndTime
        picker.preferredDatePickerStyle = .inline
        picker.minuteInterval = 15
        picker.locale = AppLocalization.locale
        picker.minimumDate = range.lowerBound
        picker.maximumDate = range.upperBound
        picker.date = date
        picker.setContentHuggingPriority(.required, for: .vertical)
        picker.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        return picker
    }

    func updateUIView(_ picker: UIDatePicker, context: Context) {
        context.coordinator.date = $date
        if abs(picker.date.timeIntervalSince(date)) >= 1 { picker.date = date }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIDatePicker, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let fitting = uiView.systemLayoutSizeFitting(CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                                                     withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        return CGSize(width: width, height: fitting.height)
    }

    final class Coordinator: NSObject {
        var date: Binding<Date>
        init(date: Binding<Date>) { self.date = date }
        @objc func changed(_ picker: UIDatePicker) { date.wrappedValue = picker.date }
    }
}

enum KaspaGiftText {
    static func day(_ ms: UInt64) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000)
            .formatted(.dateTime.weekday(.wide).month(.wide).day().hour().minute().locale(AppLocalization.locale))
    }

    /// With the time when it's close.
    static func shortDay(_ ms: UInt64) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let day = Date.FormatStyle.dateTime.month(.abbreviated).day().locale(AppLocalization.locale)
        return date.formatted(abs(date.timeIntervalSinceNow) < 2 * 86_400 ? day.hour().minute() : day)
    }

    /// "3 days", in the app's language.
    static func length(_ seconds: TimeInterval) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = AppLocalization.locale
        let formatter = DateComponentsFormatter()
        formatter.calendar = calendar
        formatter.unitsStyle = .full
        var parts = DateComponents()
        switch seconds {
        case 30 * 86_400: parts.month = 1
        case 7 * 86_400: parts.weekOfMonth = 1
        case 86_400...: parts.day = Int(seconds / 86_400)
        case 3600...: parts.hour = Int(seconds / 3600)
        default: parts.minute = Int(seconds / 60)
        }
        formatter.allowedUnits = [.month, .weekOfMonth, .day, .hour, .minute]
        let text = formatter.string(from: parts) ?? ""
        return AppLocalization.locale.identifier.hasPrefix("en") ? text.capitalized : text
    }
}

/// A gift's QR code and its link to copy: for someone beside you with K, and for anyone else.
struct KaspaGiftQR: View {
    let link: KaspaGiftLink
    @ObservedObject private var slow = SlowSends.shared

    var body: some View {
        VStack(spacing: 16) {
            // its Kaspa isn't in a block yet, so nobody can open it (owner, 2026-12-17)
            if let item = slow.waiting.last(where: { $0.isTold && $0.recipient == link.gift.address }) {
                Button { SlowSends.open(item.id) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "hourglass").font(.title3).foregroundColor(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Raise the Fee").font(.subheadline.weight(.semibold)).foregroundColor(.primary)
                            Text("This payment is still waiting. A higher fee sends it sooner.").font(.caption).foregroundColor(.secondary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                    }
                    .padding(14)
                    .background(sendKaspaGlass(cornerRadius: 16))
                }
                .buttonStyle(.plain)
            }
            GiftLinkQR(url: link.url, label: "Gift Link",
                       note: "Scan it in K with Transact > Receive > Kaspa Gift, or send the link: it works without K too. The first to open it gets the Kaspa.")
        }
    }
}

/// A link's QR code with Copy Link under it: a gift's, and an invite's.
struct GiftLinkQR: View {
    let url: URL?
    let label: LocalizedStringKey
    let note: LocalizedStringKey
    @State private var image: UIImage?
    @State private var copied = false

    var body: some View {
        VStack(spacing: 20) {
            Group {
                if let image {
                    Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                } else {
                    ProgressView().tint(.black)
                }
            }
            .frame(width: 236, height: 236)
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white))
            // an edge, so the white card shows on a white page in Light (audit 2026-12-10-6 UI)
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(KPalette.hairline, lineWidth: 1))
            .accessibilityLabel(Text(label))
            Text(note)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                guard let url else { return }
                if url.fragment?.isEmpty == false {
                    // a gift's or invite's link holds its key after the #: gone from the clipboard after 30 minutes, and
                    // never to other devices, as K's other secrets (Android's audit 2026-12-07, 19)
                    UIPasteboard.general.setItems([[UTType.plainText.identifier: url.absoluteString]],
                                                  options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(30 * 60)])
                } else {
                    UIPasteboard.general.string = url.absoluteString
                }
                Haptics.success()
                copied = true
            } label: {
                Label(copied ? "Copied" : "Copy Link", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .font(.headline)
                    .foregroundColor(.black)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(Capsule().fill(Color.accentColor))
            }
            .buttonStyle(.plain)
        }
        .task(id: url) {
            guard let text = url?.absoluteString else { return }
            let made = await Task.detached(priority: .userInitiated) { AddressReceiveView<EmptyView, EmptyView>.qrImage(for: text) }.value
            guard !Task.isCancelled else { return }
            image = made
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// Kaspa Gifts, under Wallet > Covenants (owner, 2026-12-07): every gift given, and how much Kaspa is still out there waiting to be opened.
struct KaspaGiftsView: View {
    @ObservedObject private var manager = KaspaGiftManager.shared
    @EnvironmentObject private var walletManager: WalletManager
    @State private var isGiving = false
    @State private var isReceiving = false

    var body: some View {
        let gifts = manager.sent
        ScrollView {
            if gifts.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "gift.fill")
                        .font(.scaled(size: 44))
                        .foregroundColor(.accentColor)
                    Text("No Gifts Yet")
                        .font(.headline)
                    Text("Give one with Send. It shows here until it's opened, or yours again.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 32)
                .padding(.top, 96)
                .frame(maxWidth: .infinity)
            } else {
                GivenGiftsSection()
                .padding(16)
            }
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .navigationTitle("Kaspa Gifts")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isGiving) {
            if let wallet = walletManager.currentWallet {
                WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: wallet.balanceSompi, isGift: true)
            }
        }
        .sheet(isPresented: $isReceiving) { KaspaGiftReceiveView() }
        // left for another tab or section (Covenants is kept alive): its sheets go, or they covered the screen a route
        // opened (audit 2026-12-07-3 L17). A gift being sent goes on; its QR is on its row.
        .onHubSectionLeft {
            isGiving = false
            isReceiving = false
        }
        // Covenants is on Wallet's stack now, where onHubSectionLeft never fires: a route closes them (audit 2026-12-10 M4)
        .closesOnRoute {
            isGiving = false
            isReceiving = false
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 12) {
                button("Send", icon: "arrow.up", isFilled: true) { isGiving = true }
                button("Receive", icon: "arrow.down", isFilled: false) { isReceiving = true }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(.bar)
        }
        // on Wallet's stack, never hidden in Kaspa Hub (audit 2026-12-10-2 L16)
        .task {
            manager.load()
            while !Task.isCancelled {
                // nothing asked while K isn't active (audit 2026-12-10-2 L10)
                if UIApplication.shared.applicationState == .active { await manager.run() }
                // the foreground beat, as every poll (audit 2026-12-07-2 L4)
                await ForegroundBeat.sleepUntilNextBeat(offset: 3)
            }
        }
    }

    private func button(_ title: LocalizedStringKey, icon: String, isFilled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundColor(isFilled ? .black : .accentColor)
                .frame(maxWidth: .infinity)
                .frame(height: 54)
                .background(Capsule().fill(isFilled ? Color.accentColor : Color.accentColor.opacity(0.18)))
        }
        .buttonStyle(.plain)
    }
}

/// Every gift given, with what's still waiting to be opened: on Kaspa Gifts, under Wallet > Covenants (owner, 2026-12-07;
/// on the Referral Link screen for a day before). Tap one for its QR code again and Take It Back.
struct GivenGiftsSection: View {
    /// "Checking…" or that no node answered (audit 2026-12-08-2 L23)
    @ObservedObject private var nodeWatch = NodeAnswerWatch.shared
    @ObservedObject private var manager = KaspaGiftManager.shared
    @State private var opened: KaspaGiftManager.Given?

    var body: some View {
        let gifts = manager.sent
        VStack(spacing: 12) {
            if gifts.isEmpty {
                VStack(spacing: 6) {
                    Text("No Gifts Yet")
                        .font(.headline)
                    Text("Give one with Send. It shows here until it's opened, or yours again.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(18)
                .background(sendKaspaGlass(cornerRadius: 20))
            } else {
                VStack(spacing: 4) {
                    Text("Waiting to Be Opened")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    // never an amount nobody has checked: 0.6 KAS showed for three gifts long over (owner, 2026-12-28)
                    Text(verbatim: manager.isChecking ? "--" : "\(KaspaUnit.plain(manager.lockedSompi)) \(KaspaUnit.symbol)")
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                }
                .frame(maxWidth: .infinity)
                .padding(18)
                .background(sendKaspaGlass(cornerRadius: 20))
                ForEach(gifts) { gift in
                    Button {
                        Haptics.impact(.light)
                        opened = gift
                    } label: { row(gift) }
                    .buttonStyle(.plain)
                }
            }
        }
        .sheet(item: $opened) { KaspaGiftDetailView(address: $0.address) }
        .onHubSectionLeft { opened = nil }
        // on Wallet's stack onHubSectionLeft never fires (audit 2026-12-10 M4)
        .closesOnRoute { opened = nil }
        // its only screen, Kaspa Gifts, runs the gifts itself (audit 2026-12-10-2 L16: `keepsCurrent` was always false)
    }

    private func row(_ gift: KaspaGiftManager.Given) -> some View {
        let state = manager.state(of: gift.address)
        return HStack(spacing: 14) {
            Image(systemName: state.symbol)
                .font(.headline)
                .foregroundColor(state.isOver ? .secondary : .accentColor)
                .frame(width: 44, height: 44)
                .background(Circle().fill((state.isOver ? Color.secondary : Color.accentColor).opacity(0.18)))
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: "\(KaspaUnit.plain(state.sompi ?? gift.amountSompi)) \(KaspaUnit.symbol)")
                    .font(.headline)
                    .foregroundColor(.primary)
                    .monospacedDigit()
                Text(verbatim: KaspaGiftText.line(gift, state))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Text(verbatim: gift.createdAt.formatted(.dateTime.month(.abbreviated).day().locale(AppLocalization.locale)))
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
}

/// One gift given: its QR code and link again for as long as it opens something, and taking it back early.
private struct KaspaGiftDetailView: View {
    /// "Checking…" or that no node answered (audit 2026-12-08-2 L23)
    @ObservedObject private var nodeWatch = NodeAnswerWatch.shared
    let address: String
    @ObservedObject private var manager = KaspaGiftManager.shared
    @EnvironmentObject private var settingsViewModel: SettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var asksTakeBack = false
    @State private var problem: String?

    var body: some View {
        let gift = manager.given.first { $0.address == address }
        let state = manager.state(of: address)
        let isBusy = manager.busy.contains(address)
        let canTakeBack: Bool = { if case .waiting = state { return true } else { return false } }()
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Kaspa Gift"))
            // centered between the title and Done; scrolls only when it doesn't fit
            GeometryReader { space in
            ScrollView {
                VStack(spacing: 18) {
                    if let gift {
                        VStack(spacing: 4) {
                            Text(verbatim: "\(KaspaUnit.plain(state.sompi ?? gift.amountSompi)) \(KaspaUnit.symbol)")
                                .font(.system(size: 36, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                            Text(verbatim: KaspaGiftText.line(gift, state))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        if !state.isOver, let link = manager.ownLink(expiresAt: gift.expiresAt) {
                            KaspaGiftQR(link: link)
                        }
                        if let problem {
                            Text(verbatim: problem)
                                .font(.footnote)
                                .foregroundColor(.red)
                                .multilineTextAlignment(.center)
                        }
                        if let txId = gift.txId, let url = settingsViewModel.settings.kaspaExplorer.txURL(for: txId) {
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
                               secondaryTitle: canTakeBack ? "Take It Back" : nil,
                               secondaryIcon: "arrow.uturn.backward",
                               onSecondary: canTakeBack ? { asksTakeBack = true } : nil) { dismiss() }
        }
        .panelQuestion("Take This Gift Back?", note: AppLocalization.string("Its link and QR code stop working, and the Kaspa goes to your Chatting Address."),
                       isPresented: $asksTakeBack, choices: [
                           .init(title: "Take It Back", icon: "arrow.uturn.backward", action: takeBack),
                           .init(title: "Cancel", icon: "xmark"),
                       ])
        .interactiveDismissDisabled(isBusy)
    }

    private func takeBack() {
        guard let gift = manager.given.first(where: { $0.address == address }), let link = manager.ownLink(expiresAt: gift.expiresAt) else { return }
        problem = nil
        Task {
            do {
                try await manager.open(link)
                Haptics.success()
            } catch {
                Haptics.error()
                problem = UserFacingError.message(for: error)
            }
        }
    }
}

/// Receive Kaspa Gift, from Receive: the camera on the gift's QR code, or its link pasted, then the gift itself.
struct KaspaGiftReceiveView: View {
    @State private var link: KaspaGiftLinkRouter.Link?

    var body: some View {
        ZStack {
            if let link {
                GiftOrInviteView(link: link).transition(.move(edge: .trailing))
            } else {
                QRScannerView(title: "Receive Kaspa Gift", hint: "Scan the gift's QR code, or paste its link", isStep: true,
                              refusal: { Self.link(in: $0) == nil ? AppLocalization.string("This isn't a Kaspa gift.") : nil }) { code in
                    guard let found = Self.link(in: code) else { return }
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { link = found }
                }
                .transition(.move(edge: .leading))
            }
        }
    }

    private static func link(in text: String) -> KaspaGiftLinkRouter.Link? {
        switch KaChatInternalLink.match(in: text.trimmingCharacters(in: .whitespacesAndNewlines))?.link {
        case .gift(let link): return .gift(link)
        case .invite(let link): return .invite(link)
        case .giftAsk(let link): return .ask(link)
        default: return nil
        }
    }
}

extension KaspaGiftManager.State {
    /// What's in it, or was, when known.
    var sompi: UInt64? {
        switch self {
        case .waiting(let sompi): return sompi
        case .opened(let sompi), .returned(let sompi): return sompi
        case .unknown, .empty: return nil
        }
    }

    var symbol: String {
        switch self {
        case .opened: return "checkmark"
        case .returned: return "arrow.uturn.backward"
        case .unknown, .empty, .waiting: return "gift.fill"
        }
    }
}

extension KaspaGiftText {
    /// A gift of one's own, in a line.
    @MainActor
    static func line(_ gift: KaspaGiftManager.Given, _ state: KaspaGiftManager.State) -> String {
        switch state {
        case .unknown: return NodeAnswerWatch.checking
        case .empty: return AppLocalization.string("On its way…")
        case .waiting:
            if KaspaGiftManager.shared.isExpired(gift.expiresAt) { return AppLocalization.string("Not opened. It's coming back to you.") }
            // when it can really come back: the network's clock runs 3 minutes behind (`isExpired`), so
            // "7:48" left a gift unreturned at 7:50 (owner, 2026-12-06)
            return String(format: AppLocalization.string("Not opened yet. Yours again on %@."), shortDay(gift.expiresAt + 180_000))
        case .opened: return AppLocalization.string("Opened")
        case .returned: return AppLocalization.string("Yours again")
        }
    }
}

/// A gift link tapped anywhere, or its QR code scanned: the gift, and Open. The one who made it can take it back here
/// before its day.
struct KaspaGiftLinkView: View {
    /// "Checking…" or that no node answered (audit 2026-12-08-2 L23)
    @ObservedObject private var nodeWatch = NodeAnswerWatch.shared
    let link: KaspaGiftLink
    /// Inside the Welcome Guide (owner, 2026-12-05): its buttons go on with the guide instead of closing it. True when
    /// it was left without being opened.
    var onDone: ((_ leftUnopened: Bool) -> Void)? = nil
    @ObservedObject private var manager = KaspaGiftManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?
    @State private var justOpened = false
    /// Who gave it (owner, 2026-12-07: never just "Someone"): your name for them, else "@name" once the registry
    /// confirms the giver's address holds it. The giver's address is in the gift's own script.
    @State private var giverName: String?
    @State private var asksTakeBack = false

    private var isOwn: Bool { link.gift.senderAddress == WalletManager.shared.currentWallet?.publicAddress }

    var body: some View {
        let address = link.gift.address ?? ""
        let state = manager.state(of: address)
        let isBusy = manager.busy.contains(address)
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Kaspa Gift"))
            Spacer(minLength: 0)
            VStack(spacing: 18) {
                ZStack {
                    Circle().fill(Color.accentColor.opacity(0.16)).frame(width: 148, height: 148)
                    if case .opened = state {
                        Image("KaspaLogo").resizable().scaledToFit().frame(width: 104, height: 104)
                            .transition(.scale(scale: 0.2).combined(with: .opacity))
                    } else {
                        Image(systemName: "gift.fill")
                            .font(.system(size: 68, weight: .semibold))
                            .foregroundColor(.accentColor)
                            .transition(.scale(scale: 1.6).combined(with: .opacity))
                    }
                }
                .scaleEffect(justOpened ? 1.1 : 1)
                // the giver's picture on the gift, their own or the default one
                .overlay(alignment: .bottomTrailing) {
                    if !isOwn {
                        KNSAvatarView(avatarURLString: nil, fallbackText: "", size: 56, contactAddress: link.gift.senderAddress)
                            .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 4))
                            .offset(x: 6, y: 6)
                    }
                }
                if let amount = amount(state) {
                    Text(verbatim: amount)
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                }
                Text(verbatim: line(state))
                    .font(amount(state) == nil ? .title3.weight(.semibold) : .body)
                    .foregroundColor(amount(state) == nil ? .primary : .secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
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
            if case .waiting = state {
                // your own gift asks first, as the Kaspa Gifts detail does (audit 2026-12-10-4 M4)
                SendContinueButton(title: isBusy ? "Opening…" : isOwn ? "Take It Back" : "Open", isEnabled: !isBusy, onCancel: { close(leftUnopened: true) },
                                   action: { if isOwn { asksTakeBack = true } else { open() } })
            } else {
                SendContinueButton(title: state.isOver ? "Done" : "Close", isEnabled: true) { close(leftUnopened: !state.isOver) }
            }
        }
        .panelQuestion("Take This Gift Back?", note: AppLocalization.string("Its link and QR code stop working, and the Kaspa goes to your Chatting Address."),
                       isPresented: $asksTakeBack, choices: [
                           .init(title: "Take It Back", icon: "arrow.uturn.backward", action: open),
                           .init(title: "Cancel", icon: "xmark"),
                       ])
        .animation(.spring(response: 0.45, dampingFraction: 0.6), value: state)
        .interactiveDismissDisabled(isBusy)
        .task(id: link.gift.senderAddress) {
            guard !isOwn else { return }
            let giver = link.gift.senderAddress
            // opening someone's gift counts as looking at them: their picture may be looked up
            KachatSocialImageResolver.shared.noteProfileOpened(giver)
            giverName = await Self.giverName(giver)
        }
        .task {
            // backs off while the gift isn't there, as InviteOpenView, and asks nothing while K isn't active
            // (audit 2026-12-10 M11). A gift waiting is looked at on the shared foreground beat, never a timer of its
            // own, and not while K isn't active (audit 2026-12-10-6 B6).
            var looks: UInt64 = 0
            while !Task.isCancelled {
                await AppActiveGate.untilActive()
                guard !Task.isCancelled else { return }
                let state = await manager.refresh(link.gift)
                if state.isOver { return }
                looks += 1
                if state == .unknown || state == .empty {
                    try? await Task.sleep(nanoseconds: min(60, looks < 10 ? 3 : looks * 2) * 1_000_000_000)
                } else {
                    await ForegroundBeat.sleepUntilNextBeat(offset: 2.5)
                }
            }
        }
    }

    private func close(leftUnopened: Bool) {
        if let onDone { onDone(leftUnopened) } else { dismiss() }
    }

    private func amount(_ state: KaspaGiftManager.State) -> String? {
        let sompi: UInt64?
        switch state {
        case .opened(let real): sompi = manager.openedHere.contains(link.gift.address ?? "") || isOwn ? real : nil
        case .returned(let real): sompi = isOwn ? real : nil
        case .waiting(let real): sompi = isOwn ? real : nil
        case .unknown, .empty: sompi = nil
        }
        return sompi.map { "\(KaspaUnit.plain($0)) \(KaspaUnit.symbol)" }
    }

    private func line(_ state: KaspaGiftManager.State) -> String {
        switch state {
        case .unknown: return NodeAnswerWatch.checking
        case .empty: return AppLocalization.string("This gift is still on its way. Give it a moment.")
        case .waiting:
            if isOwn { return AppLocalization.string("This is your own gift link. Nobody has opened it yet.") }
            if let giverName {
                return String(format: AppLocalization.string("%@ sent you a Kaspa gift."), locale: AppLocalization.locale, giverName)
            }
            return AppLocalization.string("Someone sent you a Kaspa gift.")
        case .opened:
            if isOwn { return AppLocalization.string("Opened") }
            return AppLocalization.string(manager.openedHere.contains(link.gift.address ?? "") ? "It's yours. It's on your Chatting Address." : "This gift has already been opened.")
        case .returned: return AppLocalization.string(isOwn ? "It's yours again." : "This gift wasn't opened in time, so it went back.")
        }
    }

    /// Your own name for the giver, else their username as "@name", only once confirmed on chain.
    static func giverName(_ address: String) async -> String? {
        let saved = ContactsManager.shared.getContact(byAddress: address)?.assignedName
            ?? AddressBookManager.shared.entry(for: address)?.customName
        if let saved = saved?.trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty { return saved }
        guard KachatNamesService.isEnabled,
              let username = await KachatNamesRegistry.shared.verifiedUsername(address: address) else { return nil }
        return "@" + KachatNameLabel.display(username)
    }

    private func open() {
        problem = nil
        Haptics.impact(.medium)
        Task {
            do {
                try await manager.open(link)
                Haptics.success()
                withAnimation(.spring(response: 0.3, dampingFraction: 0.45)) { justOpened = true }
                try? await Task.sleep(nanoseconds: 350_000_000)
                withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) { justOpened = false }
            } catch {
                Haptics.error()
                problem = UserFacingError.message(for: error)
                await manager.refresh(link.gift)
            }
        }
    }
}

/// The look every covenant link in a post shares (owner, 2026-12-09: gift, invite and referral links are native cards,
/// as an arcade challenge is): the kind's icon with the person's picture on it, what it is, a line or two, and one
/// button. A tap anywhere does what the button says.
struct KaPostCovenantCard: View {
    let icon: String
    /// Whose picture sits on the icon: the giver, the inviter, the one asking. Nil for your own.
    let person: String?
    let eyebrow: LocalizedStringKey
    let title: String
    let detail: String?
    let button: LocalizedStringKey
    /// The accent pill; off, a grey one (Opened, Expired).
    let buttonIsLive: Bool
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: icon)
                    .font(.scaled(size: 18, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.accentColor.opacity(0.15)))
                    .overlay(alignment: .bottomTrailing) {
                        if let person {
                            KNSAvatarView(avatarURLString: nil, fallbackText: "", size: 20, contactAddress: person)
                                .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
                                .offset(x: 4, y: 4)
                        }
                    }
                VStack(alignment: .leading, spacing: 2) {
                    Text(eyebrow)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.accentColor)
                        .textCase(.uppercase)
                    Text(verbatim: title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let detail {
                        Text(verbatim: detail)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 0)
                Text(button)
                    .font(.subheadline.weight(buttonIsLive ? .bold : .semibold))
                    // black on the accent, the rule in both themes (audit 2026-12-10-6 UI)
                    .foregroundColor(buttonIsLive ? .black : .secondary)
                    .padding(.horizontal, buttonIsLive ? 16 : 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(buttonIsLive ? Color.accentColor : Color.secondary.opacity(0.18)))
                    .fixedSize()
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.accentColor.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(Color.accentColor.opacity(0.35), lineWidth: 1)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    /// Who a card names: the post's own name for its author when it's them, else your name for them or their
    /// username as the registry already has it (nothing looked up here).
    @MainActor
    static func name(of address: String, author: String?, authorName: String?) -> String? {
        if address.lowercased() == author?.lowercased(), let authorName, !authorName.isEmpty { return authorName }
        let saved = ContactsManager.shared.getContact(byAddress: address)?.assignedName
            ?? AddressBookManager.shared.entry(for: address)?.customName
        if let saved = saved?.trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty { return saved }
        return KachatLive.identityName(address).map { "@" + KachatNameLabel.display($0) }
    }
}

/// A gift link in a post (owner, 2026-12-09): who gave it, whether it's still there (read from the node as the gift's
/// screen reads it, each time the card shows) and Open. The amount stays a surprise for anyone but the giver, as on
/// the gift's screen.
struct KaPostGiftCard: View {
    let link: KaspaGiftLink
    /// The post's author and the name the feed shows for them: a giver who posted their own gift is named the same.
    var author: String? = nil
    var authorName: String? = nil

    @State private var state: KaspaGiftManager.State = .unknown
    @State private var giverName: String?

    private var address: String { link.gift.address ?? "" }
    private var giver: String { link.gift.senderAddress }
    private var isOwn: Bool { giver == WalletManager.shared.currentWallet?.publicAddress }
    private var openedHere: Bool { KaspaGiftManager.shared.openedHere.contains(address) }

    var body: some View {
        KaPostCovenantCard(icon: "gift.fill", person: isOwn ? nil : giver, eyebrow: "Kaspa Gift", title: title, detail: detail,
                           button: state.isOver ? (isReturned ? "Expired" : "Opened") : (isOwn ? "View" : "Open"),
                           buttonIsLive: !state.isOver) {
            KaChatLinkRouter.open(.gift(link))
        }
        .task(id: address) {
            guard !address.isEmpty else { return }
            giverName = KaPostCovenantCard.name(of: giver, author: author, authorName: authorName)
            state = KaspaGiftManager.shared.state(of: address)
            if !isOwn, giverName == nil { giverName = await KaspaGiftLinkView.giverName(giver) }
            guard !state.isOver, !Task.isCancelled else { return }
            let gift = link.gift
            if let read = await PostCardRefreshThrottle.refresh(address, { await KaspaGiftManager.shared.refresh(gift) }) {
                state = read
            } else {
                state = KaspaGiftManager.shared.state(of: address)
            }
        }
    }

    private var fromLine: String? {
        giverName.map { String(format: AppLocalization.string("From %@"), locale: AppLocalization.locale, $0) }
    }

    /// Who gave it on top (the amount for your own), what's become of it under that.
    private var title: String {
        if case .waiting(let sompi) = state, isOwn { return "\(KaspaUnit.plain(sompi)) \(KaspaUnit.symbol)" }
        if let fromLine { return fromLine }
        return state.isOver ? stateLine ?? "" : AppLocalization.string("The first to open it gets it.")
    }

    private var detail: String? {
        if case .waiting = state, isOwn { return stateLine }
        if fromLine != nil { return stateLine ?? AppLocalization.string("The first to open it gets it.") }
        return state.isOver ? nil : stateLine
    }

    private var stateLine: String? {
        switch state {
        case .opened:
            return AppLocalization.string(openedHere ? "It's yours. It's on your Chatting Address." : "This gift has already been opened.")
        case .returned: return AppLocalization.string("This gift wasn't opened in time, so it went back.")
        case .unknown: return NodeAnswerWatch.checking
        case .empty: return AppLocalization.string("This gift is still on its way. Give it a moment.")
        case .waiting: return isOwn ? AppLocalization.string("This is your own gift link. Nobody has opened it yet.") : nil
        }
    }

    private var isReturned: Bool {
        if case .returned = state { return true }
        return false
    }
}

/// A gift or invite card in a post asks the network at most once a minute per address, not each time it scrolls into
/// view; between asks it shows the manager's last known state (audit 2026-12-10 L3).
@MainActor
private enum PostCardRefreshThrottle {
    private static var lastAsked: [String: Date] = [:]
    private static let spacing: TimeInterval = 60
    /// The read under way per address: a second card for the same link waits for it rather than staying "unknown"
    /// (audit 2026-12-10-2 L4).
    private static var inFlight: [String: Task<KaspaGiftManager.State, Never>] = [:]

    /// The network's answer: the read under way for this address, or a new one when a minute has passed since the last;
    /// nil when throttled with nothing under way (the manager's last known state stands).
    static func refresh(_ address: String,
                        _ read: @escaping @MainActor () async -> KaspaGiftManager.State) async -> KaspaGiftManager.State? {
        if let running = inFlight[address] { return await running.value }
        guard mayRefresh(address) else { return nil }
        let task = Task { @MainActor () -> KaspaGiftManager.State in
            let value = await read()
            inFlight[address] = nil
            return value
        }
        inFlight[address] = task
        return await task.value
    }

    private static func mayRefresh(_ address: String) -> Bool {
        let now = Date()
        if let last = lastAsked[address], now.timeIntervalSince(last) < spacing { return false }
        if lastAsked.count > 500 { lastAsked = lastAsked.filter { now.timeIntervalSince($0.value) < spacing } }
        lastAsked[address] = now
        return true
    }
}

/// An invite link in a post (owner, 2026-12-09): who it's from, whether it's still there (read as the invite's screen
/// reads it) and Open. Its 0.2 KAS is the same for everyone, so nothing is hidden.
struct KaPostInviteCard: View {
    let link: InviteLink
    var author: String? = nil
    var authorName: String? = nil

    @State private var state: InviteManager.State = .unknown
    @State private var inviterName: String?

    private var address: String { link.address ?? "" }
    private var isOwn: Bool { InviteManager.shared.isOwn(link) }
    private var openedHere: Bool { InviteManager.shared.openedHere.contains(address) }

    var body: some View {
        KaPostCovenantCard(icon: "envelope.fill", person: isOwn ? nil : link.inviterAddress, eyebrow: "Invite to K",
                           title: title, detail: detail,
                           button: state.isOver ? (isReturned ? "Expired" : "Opened") : (isOwn ? "View" : "Open"),
                           buttonIsLive: !state.isOver) {
            KaChatLinkRouter.open(.invite(link))
        }
        .task(id: address) {
            guard !address.isEmpty else { return }
            inviterName = KaPostCovenantCard.name(of: link.inviterAddress, author: author, authorName: authorName)
            state = InviteManager.shared.state(of: address)
            guard !state.isOver, !Task.isCancelled else { return }
            let invite = link
            if let read = await PostCardRefreshThrottle.refresh(address, { await InviteManager.shared.refresh(invite) }) {
                state = read
            } else {
                state = InviteManager.shared.state(of: address)
            }
        }
    }

    private var fromLine: String? {
        inviterName.map { String(format: AppLocalization.string("From %@"), locale: AppLocalization.locale, $0) }
    }

    private var title: String {
        if isOwn, !state.isOver { return AppLocalization.string("This is your own invite. Send it to someone new.") }
        if let fromLine { return fromLine }
        return state.isOver ? stateLine ?? "" : AppLocalization.string("For someone new. The first to open it gets it.")
    }

    private var detail: String? {
        if isOwn, !state.isOver { return nil }
        if fromLine != nil { return stateLine ?? AppLocalization.string("For someone new. The first to open it gets it.") }
        return state.isOver ? nil : stateLine
    }

    private var stateLine: String? {
        switch state {
        case .opened:
            return AppLocalization.string(openedHere ? "It's yours. It's on your Chatting Address." : "This invite has already been opened.")
        case .returned: return AppLocalization.string("This invite wasn't opened in time, so it went back.")
        case .unknown: return NodeAnswerWatch.checking
        case .empty: return AppLocalization.string("This invite is still on its way. Give it a moment.")
        case .waiting: return nil
        }
    }

    private var isReturned: Bool {
        if case .returned = state { return true }
        return false
    }
}

/// A referral (gift request) link in a post (owner, 2026-12-09): whose it is and Ask for a Gift. Nothing is read: the
/// link never runs out, and what its pot holds is the owner's business.
struct KaPostGiftAskCard: View {
    let link: GiftAskLink
    var author: String? = nil
    var authorName: String? = nil

    private var isOwn: Bool { link.address == WalletManager.shared.currentWallet?.publicAddress.lowercased() }

    var body: some View {
        KaPostCovenantCard(icon: "link", person: isOwn ? nil : link.address, eyebrow: "Gift Request Link",
                           title: KaPostCovenantCard.name(of: link.address, author: author, authorName: authorName)
                               ?? ContactsManager.shared.displayName(for: link.address),
                           detail: AppLocalization.string("New to K? Ask them for a gift."),
                           button: isOwn ? "View" : "Ask for a Gift", buttonIsLive: true) {
            KaChatLinkRouter.open(.giftAsk(link))
        }
    }
}

/// What a scanned or tapped link opens.
struct GiftOrInviteView: View {
    let link: KaspaGiftLinkRouter.Link
    /// In the Welcome Guide: see `KaspaGiftLinkView.onDone`.
    var onDone: ((_ leftUnopened: Bool) -> Void)? = nil

    var body: some View {
        switch link {
        case .gift(let link): KaspaGiftLinkView(link: link, onDone: onDone)
        case .invite(let link): InviteOpenView(link: link, onDone: onDone)
        case .ask(let link): GiftAskView(link: link, onDone: onDone)
        }
    }
}

/// Over whatever is on screen, once nothing else is in the way (the Welcome Guide of a new account).
struct KaspaGiftLinkPresenter: ViewModifier {
    let isHeld: Bool
    @ObservedObject private var router = KaspaGiftLinkRouter.shared
    @State private var shown: KaspaGiftLinkRouter.Link?

    func body(content: Content) -> some View {
        content
            .sheet(item: $shown) { GiftOrInviteView(link: $0) }
            // another route: it doesn't stay over what that opens (audit 2026-12-08-4 M7)
            .onReceive(NotificationCenter.default.publisher(for: .routeClosesTabSheets)) { _ in
                if TabSheets.canClose { shown = nil }
            }
            .onAppear { take(held: isHeld) }
            .onChange(of: router.pending) { _ in take(held: isHeld) }
            // the new value, passed in: `self` here is the view as it was, so the guide still read as up when it closed and
            // a gift left unopened there never came back (2026-12-25)
            .onChange(of: isHeld) { held in take(held: held) }
    }

    private func take(held: Bool) {
        // read live, not only from `isHeld`: this can run before MainTabView puts the guide up, and the guide of a new
        // account made from the link is where it opens (it took it from the guide, which then skipped its step)
        guard !held, !WalletManager.shared.justCreatedNewWallet, !WelcomeGuideView.isOnboardingRunPending,
              let link = router.pending else { return }
        // asking for a gift is a chat with whoever it's asked of
        if WalletOnly.isOn, case .ask = link {
            router.pending = nil
            AppToast.show(AppLocalization.string("This account is wallet only, so it can't open that."))
            return
        }
        // a post, profile or search over the tabs would sit on top of it (audit 2026-12-04 M11)
        KaPostsDeepLink.routeOut()
        // whatever is closing has gone by then. The link stays pending until it's shown (audit 2026-12-06 M14).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            let router = KaspaGiftLinkRouter.shared
            guard router.pending == link else { return }
            router.pending = nil
            // a sheet already up (a link tapped in Message Requests): SwiftUI shows nothing over it, and the link was
            // lost. Over the top one instead.
            if let top = TopSheet.current() {
                // a real sheet over it, so its own Done and dismissing work (audit 2026-12-08 L30)
                TopSheet.present(GiftOrInviteView(link: link).environmentObject(WalletManager.shared), over: top)
            } else {
                shown = link
            }
        }
    }
}
