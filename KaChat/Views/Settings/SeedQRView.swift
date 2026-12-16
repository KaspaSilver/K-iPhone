import SwiftUI
import CoreImage.CIFilterBuiltins

/// The 12 or 24 words as a Standard SeedQR for KasSigner (owner, 2026-12-15), from Settings > Account > View 12 or
/// 24 Words once revealed. KasSigner loads it from its home screen's scan. Blurred while the screen is recorded or
/// mirrored (`SecureView`), hidden again after a minute, and a screenshot gets the same warning as the words.
/// The passphrase is never in it.
struct SeedQRView: View {
    let words: [String]
    let hasPassphrase: Bool
    /// What anyone with the code could do. A Timed Vault's Recovery Phrase has its own (owner, 2026-12-15).
    var warning: LocalizedStringKey = "This code is your 12 or 24 words. Anyone who scans it can take everything. Show it only to your KasSigner."

    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var isShown = true
    @State private var showToken = UUID()
    @State private var showScreenshotWarning = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                Text("Scan this with KasSigner's camera from its home screen, then confirm Load Seed.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                Group {
                    if isShown, let image {
                        SecureView {
                            Image(uiImage: image)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                        }
                    } else if !isShown {
                        Button(action: show) {
                            VStack(spacing: 10) {
                                Image(systemName: "eye.slash.fill")
                                    .font(.largeTitle)
                                Text("Tap to show the SeedQR again")
                                    .font(.subheadline)
                            }
                            .foregroundColor(.gray)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text("Couldn't make the SeedQR.")
                            .font(.subheadline)
                            .foregroundColor(.gray)
                    }
                }
                .aspectRatio(1, contentMode: .fit)
                .frame(minWidth: 140, maxWidth: 280, minHeight: 140, maxHeight: 280)
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(KPalette.hairline, lineWidth: 1))
                .layoutPriority(-1)

                VStack(alignment: .leading, spacing: 8) {
                    note("xmark.octagon.fill", .red, warning)
                    if hasPassphrase {
                        note("key.fill", .orange,
                             "Your passphrase isn't in the code. Type it on KasSigner after it loads the seed.")
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(sendKaspaGlass(cornerRadius: 18))
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .qrScreenBackground()
            .navigationTitle("SeedQR for KasSigner")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                image = Self.qrImage(words)
                show()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
                if isShown { showScreenshotWarning = true }
            }
            .panelNotice("Delete That Screenshot", Binding(
                get: { showScreenshotWarning ? "A screenshot of your 12 or 24 words can end up online. Delete it from your photos and write the words on paper instead." : nil },
                set: { if $0 == nil { showScreenshotWarning = false } }
            ))
        }
    }

    /// Shown for a minute at a time, as the words are for 20 seconds.
    private func show() {
        isShown = true
        let token = UUID()
        showToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
            if showToken == token { isShown = false }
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

    /// A Standard SeedQR: the digits in numeric mode (Core Image picks it for an all-digit message), error
    /// correction L, so 12 words make a 25 by 25 code and 24 words 29 by 29, as KasSigner and SeedSigner draw them.
    private static func qrImage(_ words: [String]) -> UIImage? {
        guard let digits = SeedQR.standard(words, wordList: BIP39.shared.englishWordList) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.setValue(Data(digits.utf8), forKey: "inputMessage")
        filter.setValue("L", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        guard let cgImage = ByteModeQRCode.ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
