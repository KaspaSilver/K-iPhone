import SwiftUI
import CoreImage.CIFilterBuiltins

/// Settings > Account > Extended Public Key (owner, 2026-12-15): this account's kpub, to watch it in another
/// wallet. Laid out as Cold Storage's Watch This Account: the QR on a white card, Copy kpub, what it shows.
/// No kpub as text, as Cold Storage. Two pages when the account has both: the chatting chain and Manage
/// Addresses' regular addresses (`WalletManager.accountKpub`).
struct AccountKpubView: View {
    @EnvironmentObject private var walletManager: WalletManager
    @Environment(\.dismiss) private var dismiss
    @State private var kpubs: [WalletManager.AccountKpubBranch: String] = [:]
    @State private var loaded = false
    @State private var branch: WalletManager.AccountKpubBranch = .chatting
    @State private var qrImages: [WalletManager.AccountKpubBranch: UIImage] = [:]
    @State private var toastMessage: String?
    @State private var toastToken = UUID()

    private var branches: [WalletManager.AccountKpubBranch] {
        WalletManager.AccountKpubBranch.allCases.filter { kpubs[$0] != nil }
    }

    var body: some View {
        NavigationStack {
            // one screen, no scrolling (owner, 2026-12-15): the title in the bar, the QR taking what's left
            VStack(spacing: 12) {
                    if !loaded {
                        ProgressView().frame(height: 272)
                    } else if branches.isEmpty {
                        Text("Couldn't make this account's extended public key.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(minHeight: 200)
                    } else {
                        content
                    }
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .qrScreenBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 8) {
                        Image(systemName: "eye.fill")
                            .font(.scaled(size: 11, weight: .bold))
                            .foregroundColor(.black)
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(Color.accentColor))
                            .accessibilityHidden(true)
                        Text("Extended Public Key")
                            .font(.headline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
            }
            .task { await load() }
            .toast(message: toastMessage)
        }
    }

    @ViewBuilder
    private var content: some View {
        if branches.count > 1 {
            PageCycleBar(tabs: branches.map { ($0, title($0)) }, selection: $branch)
        } else {
            Text(title(branch))
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.secondary)
        }

        VStack(spacing: 4) {
            Text(blurb(branch))
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: branch.path)
                .font(.footnote.monospaced())
                .foregroundColor(.secondary)
        }

        Group {
            if let image = qrImages[branch] {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                ProgressView()
            }
        }
        // as big as the screen leaves, up to 240 (never under 120): the one part that gives way
        .aspectRatio(1, contentMode: .fit)
        .frame(minWidth: 120, maxWidth: 240, minHeight: 120, maxHeight: 240)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(KPalette.hairline, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture { copy() }
        .layoutPriority(-1)

        Button(action: copy) {
            Label("Copy kpub", systemImage: "doc.on.doc")
                .font(.body.weight(.semibold))
                .foregroundColor(.black)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(Capsule().fill(Color.accentColor))
        }
        .buttonStyle(.plain)

        VStack(alignment: .leading, spacing: 8) {
            note("checkmark.circle.fill", .green,
                 "Paste or scan it into another wallet to watch these addresses there. It can't spend.")
            note("xmark.octagon.fill", .red,
                 "Whoever has it sees every address, balance and payment on it. Never share it with a private key of this account: the two together can spend everything.")
            note("shield.fill", .accentColor,
                 "Quantum-protected addresses aren't in it: a kpub would show the keys they hide.")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 18))
    }

    private func title(_ branch: WalletManager.AccountKpubBranch) -> String {
        switch branch {
        case .chatting: return AppLocalization.string("Chatting Address")
        case .addresses: return AppLocalization.string("Other Addresses")
        }
    }

    private func blurb(_ branch: WalletManager.AccountKpubBranch) -> LocalizedStringKey {
        switch branch {
        case .chatting: return accountWord("The account other wallets open with your words. It holds your Chatting Address.")
        case .addresses: return "Your regular addresses in Manage Addresses."
        }
    }

    private func note(_ icon: String, _ color: Color, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundColor(color)
            Text(text)
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func load() async {
        guard !loaded else { return }
        // the sheet shows first; each key is a seed read and a few derivations
        await Task.yield()
        var found: [WalletManager.AccountKpubBranch: String] = [:]
        var images: [WalletManager.AccountKpubBranch: UIImage] = [:]
        // a chat-only account has no other addresses
        for branch in ChatOnly.isOn ? [.chatting] : WalletManager.AccountKpubBranch.allCases {
            guard let kpub = walletManager.accountKpub(branch) else { continue }
            found[branch] = kpub
            images[branch] = Self.qrImage(kpub)
        }
        kpubs = found
        qrImages = images
        if let first = branches.first, found[branch] == nil { branch = first }
        loaded = true
    }

    private func copy() {
        guard let kpub = kpubs[branch] else { return }
        ColdStorageClipboard.copyKpub(kpub)
        Haptics.success()
        let token = UUID()
        toastToken = token
        withAnimation(.easeOut(duration: 0.2)) { toastMessage = AppLocalization.string("kpub copied to clipboard.") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) { toastMessage = nil }
            }
        }
    }

    /// "L" correction, as Cold Storage's kpub QR: a kpub is long, and a lower level scans better on screen.
    private static func qrImage(_ kpub: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.setValue(Data(kpub.utf8), forKey: "inputMessage")
        filter.setValue("L", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = ByteModeQRCode.ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
