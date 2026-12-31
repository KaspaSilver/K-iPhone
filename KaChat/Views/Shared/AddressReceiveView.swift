import SwiftUI
import UIKit
import CoreImage.CIFilterBuiltins

/// One line under a receive screen's address, or in its notes card: an icon in a colour, and the
/// text (already localized).
struct ReceiveNote: Identifiable {
    enum Kind { case allowed, warning, info, privateAddress, publicAddress, quantum }
    let kind: Kind
    let text: String
    var id: String { text }

    var icon: String {
        switch kind {
        case .allowed: return "checkmark.circle.fill"
        case .warning: return "xmark.octagon.fill"
        case .info: return "info.circle.fill"
        case .privateAddress: return "eye.slash.fill"
        case .publicAddress: return "person.crop.circle.fill"
        case .quantum: return "shield.fill"
        }
    }

    var color: Color {
        switch kind {
        case .allowed, .privateAddress: return .green
        case .warning: return .red
        case .info: return .secondary
        case .publicAddress: return .orange
        case .quantum: return .accentColor
        }
    }
}

/// Every full-screen QR's background (owner, 2026-12-02): a very dark green in dark mode; light mode keeps the system's.
enum QRScreenStyle {
    static let background = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 21 / 255, green: 25 / 255, blue: 19 / 255, alpha: 1)
            : .systemBackground
    })
}

extension View {
    /// `QRScreenStyle.background` behind the whole screen, its bar and edges too.
    func qrScreenBackground() -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(QRScreenStyle.background.ignoresSafeArea())
    }
}

/// The QR codes drawn lately, so a receive screen that slides in has its own from the first frame.
@MainActor
enum ReceiveQRCache {
    private static var images: [(address: String, image: UIImage)] = []

    static func image(for address: String) -> UIImage? { images.first { $0.address == address }?.image }

    static func store(_ image: UIImage, for address: String) {
        images.removeAll { $0.address == address }
        images.insert((address, image), at: 0)
        if images.count > 6 { images.removeLast() }
    }

    /// Draws `address`'s code ahead, off the main thread.
    static func prepare(_ address: String?) async {
        guard let address, !address.isEmpty, image(for: address) == nil else { return }
        if let drawn = await Task.detached(priority: .userInitiated, operation: {
            AddressReceiveView<EmptyView, EmptyView>.qrImage(for: address)
        }).value { store(drawn, for: address) }
    }
}

extension View {
    /// A screen that slides in moves as one piece: what lands on it meanwhile (an address, its QR code) rides along,
    /// where each icon and text would otherwise travel to its place by itself.
    @ViewBuilder
    func movesAsOne() -> some View {
        if #available(iOS 17.0, *) { geometryGroup() } else { transformEffect(.identity) }
    }
}

/// Every receive screen in KaChat, as in KaPay (owner's design, 2026-11-19, from kUSDT's): the coin's icon and
/// "Receive …", optional choices (Fresh / Chatting), the address's name, its QR on a white card,
/// the whole address, what it means for privacy, then what may be sent to it. A tap anywhere copies
/// the address (no Copy or Share buttons). No navigation container of its own: the screen that
/// shows it adds Done or Close.
struct AddressReceiveView<Icon: View, Choices: View>: View {
    let title: String
    let address: String
    /// "Address #4", "Chatting Address", a Cold Storage label.
    var addressLabel: String? = nil
    /// Under the name: the address's balance, where the screen shows one.
    var balanceLine: String? = nil
    var privacyNote: ReceiveNote? = nil
    var notes: [ReceiveNote] = []
    /// The address was copied: handed out (a fresh one goes on the list).
    var onHandedOut: () -> Void = {}
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let choices: () -> Choices

    @State private var qrImage: UIImage?
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    /// Wallet's Receive sheet (owner, 2026-12-01): everything on one screen, no scrolling. The
    /// title row goes (the sheet's header and buttons say it) and the QR shrinks to the space left.
    @Environment(\.receiveFitsScreen) private var fitsScreen

    /// The smallest the QR gets when fitting the screen: below this phones struggle to scan it.
    private static var minimumQRSide: CGFloat { 160 }

    var body: some View {
        Group {
            if fitsScreen {
                // On one screen while it fits with a QR of at least `minimumQRSide`; else (an
                // SE-size phone, large text) the same screen scrolls, so the notes never run under
                // Done and the QR never gets too small to scan (audit 2026-12-01-2 M10)
                ViewThatFits(in: .vertical) {
                    content(qr: .shrinks)
                    ScrollView { content(qr: .fixed(200)) }
                }
            } else {
                ScrollView { content(qr: .fixed(240)) }
            }
        }
        .qrScreenBackground()
        .toast(message: toastMessage)
        .task(id: address) {
            guard !address.isEmpty else { qrImage = nil; return }
            // a token sent here is noticed by kUSDT's regular look (it watches shown addresses)
            TokenWallet.shared.noteReceiveAddressShown(address)
            // drawn off the main thread, so the sheet slides up without a hitch
            let text = address
            await ReceiveQRCache.prepare(text)
            guard !Task.isCancelled, text == address else { return }
            qrImage = ReceiveQRCache.image(for: text)
            // a second on screen: handed out, so Receive never gives it to someone else later, hidden or not (audit
            // 2026-12-08-3 M14). In this task, which closing the QR or switching address cancels: a glance doesn't use it
            // up (2026-12-08-5 M7)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            WalletManager.shared.noteAddressHandedOut(text)
        }
    }

    /// How the QR is sized: shrinking into the space left (no smaller than `minimumQRSide`, no
    /// bigger than 240), or a fixed side in a scrolling screen.
    private enum QRSize {
        case shrinks
        case fixed(CGFloat)
    }

    private func content(qr: QRSize) -> some View {
            VStack(spacing: fitsScreen ? 12 : 18) {
                if !fitsScreen {
                    HStack(spacing: 10) {
                        icon()
                        Text(verbatim: title)
                            .font(.title3.weight(.bold))
                    }
                    .padding(.top, 8)
                }

                choices()

                if addressLabel != nil || balanceLine != nil {
                    VStack(spacing: 2) {
                        if let addressLabel {
                            Text(verbatim: addressLabel)
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.secondary)
                        }
                        if let balanceLine {
                            Text(verbatim: balanceLine)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                        }
                    }
                }

                Group {
                    if let qrImage = ReceiveQRCache.image(for: address) ?? qrImage, !address.isEmpty {
                        Image(uiImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                    } else {
                        ProgressView()
                    }
                }
                .modifier(QRFrame(size: qr, minimum: Self.minimumQRSide))
                .padding(fitsScreen ? 12 : 16)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white))
                // an edge, so the white card doesn't melt into a white page (audit 2026-12-10-6 L)
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(KPalette.hairline, lineWidth: 1))
                .layoutPriority(shrinks(qr) ? -1 : 0)

                VStack(spacing: 6) {
                    // Wraps with no hyphen (`wrappingAnywhere`); the whole screen copies it, so no
                    // text selection, which would copy the invisible break marks too.
                    Text(verbatim: address.wrappingAnywhere)
                        .font(.footnote.monospaced())
                        .multilineTextAlignment(.center)
                        .accessibilityLabel(Text(verbatim: address))
                        // the whole address, always: it wraps rather than truncates
                        .fixedSize(horizontal: false, vertical: true)
                    if let privacyNote {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: privacyNote.icon)
                                .foregroundColor(privacyNote.color)
                            Text(verbatim: privacyNote.text)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 8)

                Text("Tap anywhere to copy")
                    .font(.footnote)
                    .foregroundColor(.secondary)

                if !notes.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(notes) { note in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: note.icon)
                                    .foregroundColor(note.color)
                                Text(verbatim: note.text)
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(sendKaspaGlass(cornerRadius: 18))
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, fitsScreen ? 8 : 24)
            // the whole screen copies; the choice pills are buttons and still switch
            .contentShape(Rectangle())
            .onTapGesture { copy() }
    }
}

extension AddressReceiveView {
    private func shrinks(_ size: QRSize) -> Bool {
        if case .shrinks = size { return true }
        return false
    }

    /// The QR's frame. Shrinking: measured at `minimum` (what `ViewThatFits` checks the screen
    /// against), then as big as the space left allows, up to the usual 240.
    private struct QRFrame: ViewModifier {
        let size: QRSize
        let minimum: CGFloat

        func body(content: Content) -> some View {
            switch size {
            case .shrinks:
                content
                    .frame(minWidth: minimum, idealWidth: minimum, maxWidth: 240,
                           minHeight: minimum, idealHeight: minimum, maxHeight: 240)
                    .aspectRatio(1, contentMode: .fit)
            case .fixed(let side):
                content
                    .frame(width: side, height: side)
            }
        }
    }
}

private struct ReceiveFitsScreenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// `AddressReceiveView` lays out on one screen, no scrolling (Wallet's Receive sheet).
    var receiveFitsScreen: Bool {
        get { self[ReceiveFitsScreenKey.self] }
        set { self[ReceiveFitsScreenKey.self] = newValue }
    }
}

extension AddressReceiveView {
    /// The address as a QR code (CoreImage, safe off the main thread).
    nonisolated static func qrImage(for string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        // the shared context, not one per code (audit 2026-12-10-6 B3)
        guard let cgImage = ByteModeQRCode.ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    fileprivate func copy() {
        guard !address.isEmpty else { return }
        UIPasteboard.general.string = address
        Haptics.success()
        onHandedOut()
        let token = UUID()
        toastToken = token
        withAnimation(.easeOut(duration: 0.2)) { toastMessage = address.addressCopiedToastText }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) { toastMessage = nil }
            }
        }
    }
}

extension AddressReceiveView where Choices == EmptyView {
    init(title: String, address: String, addressLabel: String? = nil, balanceLine: String? = nil,
         privacyNote: ReceiveNote? = nil, notes: [ReceiveNote] = [], onHandedOut: @escaping () -> Void = {},
         @ViewBuilder icon: @escaping () -> Icon) {
        self.init(title: title, address: address, addressLabel: addressLabel, balanceLine: balanceLine,
                  privacyNote: privacyNote, notes: notes, onHandedOut: onHandedOut, icon: icon, choices: { EmptyView() })
    }
}

/// The round Kaspa logo, sized for a receive screen's title.
struct KaspaLogoIcon: View {
    var size: CGFloat = 34

    var body: some View {
        Image("KaspaLogo")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .clipShape(Circle())
            .accessibilityHidden(true)
    }
}

/// The notes every Kaspa receive screen shares, worded once.
enum ReceiveNotes {
    static var freshAddress: ReceiveNote {
        ReceiveNote(kind: .privateAddress, text: AppLocalization.string("A brand-new address of yours, never used or handed out: this payment can't be tied to your name."))
    }
    static var spendingAddress: ReceiveNote {
        ReceiveNote(kind: .privateAddress, text: AppLocalization.string("A spending address of yours: a payment here isn't tied to your name."))
    }
    static var chattingAddress: ReceiveNote {
        ReceiveNote(kind: .publicAddress, text: AppLocalization.string("Your Chatting Address shows your .kachat name and identity: whoever pays here can see it's you."))
    }
    static var quantumAddress: ReceiveNote {
        ReceiveNote(kind: .quantum, text: AppLocalization.string("A quantum-resistant address: its key stays hidden until it spends."))
    }
    static var kaspaAndKusdt: ReceiveNote {
        ReceiveNote(kind: .allowed, text: AppLocalization.string("Kaspa, and kUSDT on Kaspa, can be sent here."))
    }
    /// Your Chatting Address: kUSDT sent to a chat-only account couldn't be moved from there, so it asks for Kaspa alone.
    static var ownAddress: ReceiveNote { ChatOnly.isOn ? kaspaOnly : kaspaAndKusdt }
    static var kaspaOnly: ReceiveNote {
        ReceiveNote(kind: .allowed, text: AppLocalization.string("Only Kaspa can be sent here."))
    }
    static var noKusdtOnQuantum: ReceiveNote {
        ReceiveNote(kind: .warning, text: AppLocalization.string("Don't send kUSDT here: it can't be traded from a quantum-resistant address. Use Receive for a regular one."))
    }
}
