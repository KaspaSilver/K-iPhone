import SwiftUI

/// Import Account's first question (owner, 2026-12-16): what these words become on this phone, everything or the wallet alone.
struct ImportKindStep: View {
    @State private var kind: AccountKind?
    @State private var showNameStep = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("What kind of account?")
                        .font(.title2.weight(.bold))
                    Text("Either way, your words open the same Kaspa. To change it later, import them again.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    choice(.social, icon: "bubble.left.and.bubble.right.fill", title: "Social Account", detail: "Everything in K: chats, posts, public chats, games and your wallet.")
                    choice(.walletOnly, icon: "wallet.pass.fill", title: "Wallet-Only Account", detail: "Just your Kaspa and usernames. No chats, posts or anything else social.")
                }

                CreateWalletNextButton(title: "Next", enabled: kind != nil) { showNameStep = true }
            }
            .padding()
        }
        .navigationTitle("Import Account")
        .navigationBarTitleDisplayMode(.large)
        .navigationDestination(isPresented: $showNameStep) { ImportNameStep(kind: kind ?? .social) }
    }

    private func choice(_ value: AccountKind, icon: String, title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        let chosen = kind == value
        return Button {
            Haptics.selection()
            kind = value
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundColor(.accentColor)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.body.weight(.semibold)).foregroundColor(.primary)
                    Text(detail)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle").foregroundColor(.accentColor)
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(chosen ? 0.14 : 0)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.accentColor.opacity(chosen ? 1 : 0.4), lineWidth: 1.5))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// On a saved account that's the wallet alone.
struct WalletOnlyTag: View {
    var body: some View {
        Text("Wallet Only")
            .font(.caption2.weight(.semibold))
            .foregroundColor(.accentColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
            .fixedSize()
    }
}

/// Import Account's second screen: the account's name, local to this device - the same screen as
/// Create Account's first step. Then the seed length (`ImportLengthStep`), the words
/// (`ImportWalletView`), and the passphrase step, which finds the wallet those words belong to.
struct ImportNameStep: View {
    var kind: AccountKind = .social
    /// Starts empty on purpose: the name is the user's choice.
    @State private var alias = ""
    @State private var showLengthStep = false
    @State private var showNFCCardRestore = false

    var body: some View {
        AccountNameForm(alias: $alias) { showLengthStep = true }
            .safeAreaInset(edge: .bottom, spacing: 0) { nfcRestoreButton }
            .navigationTitle("Import Account")
            .navigationBarTitleDisplayMode(.large)
            .navigationDestination(isPresented: $showLengthStep) {
                ImportLengthStep(alias: alias.trimmingCharacters(in: .whitespacesAndNewlines), kind: kind)
            }
            .navigationDestination(isPresented: $showNFCCardRestore) {
                #if KACHAT_NFC && canImport(CoreNFC) && !targetEnvironment(macCatalyst) // NFC is out of 5.5.1 (owner, 2026-12-15, App Review 2.1)
                NFCCardRestoreView()
                #endif
            }
    }

    @ViewBuilder
    private var nfcRestoreButton: some View {
        #if KACHAT_NFC && canImport(CoreNFC) && !targetEnvironment(macCatalyst) // NFC is out of 5.5.1 (owner, 2026-12-15, App Review 2.1)
        if NFCCard.isAvailable {
            Button {
                showNFCCardRestore = true
            } label: {
                Label("Restore from NFC Card", systemImage: "wave.3.right")
                    .font(.subheadline.weight(.semibold))
            }
            .padding(.vertical, 12)
        }
        #endif
    }
}

/// Import Account: how many words the seed phrase being imported has.
struct ImportLengthStep: View {
    let alias: String
    var kind: AccountKind = .social
    /// No length is selected until the user picks one.
    @State private var wordCount: Int?
    @State private var showWords = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Choose 12 or 24 words")
                        .font(.title2.weight(.bold))
                    Text("How many words are you importing?")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    SeedLengthButton(count: 12, title: "12 words", selection: $wordCount)
                    SeedLengthButton(count: 24, title: "24 words", selection: $wordCount)
                }

                CreateWalletNextButton(title: "Next", enabled: wordCount != nil) { showWords = true }
            }
            .padding()
        }
        .navigationTitle("Import Account")
        .navigationBarTitleDisplayMode(.large)
        .navigationDestination(isPresented: $showWords) {
            if let wordCount {
                ImportWalletView(alias: alias, wordCount: wordCount, kind: kind)
            }
        }
    }
}

/// Import Account: the seed phrase's words (in-app keyboard, or Paste), then the passphrase step.
struct ImportWalletView: View {
    @EnvironmentObject var walletManager: WalletManager

    /// The account's name, from `ImportNameStep`.
    var alias: String = "Imported Account"
    /// From `ImportKindStep`.
    var kind: AccountKind = .social

    /// From `ImportLengthStep`; a pasted phrase of the other length switches it.
    @State private var seedWordCount: Int
    // Fixed-capacity backing store; only the first `seedWordCount` entries are used.
    @State private var words: [String] = Array(repeating: "", count: 24)
    @State private var showPassphraseStep = false
    /// The wallet type and address the passphrase step found or the user picked there.
    @State private var importChoice = ImportAccountChoice()
    @State private var error: String?
    /// Scan a SeedQR from KasSigner (owner, 2026-12-15).
    @State private var showSeedQRScanner = false

    init(alias: String = "Imported Account", wordCount: Int = 24, kind: AccountKind = .social) {
        self.alias = alias
        self.kind = kind
        _seedWordCount = State(initialValue: wordCount == 12 ? 12 : 24)
    }

    private var slots: [String] { Array(words.prefix(seedWordCount)) }
    private var seedPhraseText: String { slots.joined(separator: " ") }
    private var filledCount: Int { slots.filter { BIP39.shared.isValidWord($0) }.count }

    private var allWordsValid: Bool {
        slots.count == seedWordCount && slots.allSatisfy { BIP39.shared.isValidWord($0) }
    }

    private var canImport: Bool { allWordsValid && !alias.isEmpty }

    /// Fills the slots from a phrase on the clipboard: 12 or 24 words, any spacing or line
    /// breaks, numbering like "1." tolerated. Anything else is refused with a message that never
    /// repeats what was pasted, and the clipboard is cleared as soon as it is read.
    private func pasteSeedPhrase() {
        guard let raw = UIPasteboard.general.string else {
            error = AppLocalization.string("Nothing to paste.")
            return
        }
        // Cleared as soon as it is read, whether or not the words are accepted: secret words
        // don't belong on the clipboard either way.
        UIPasteboard.general.string = ""
        let pasted = raw
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".)")) }
            .filter { !$0.isEmpty && !$0.allSatisfy(\.isNumber) }
        guard pasted.count == 12 || pasted.count == 24 else {
            error = String(format: AppLocalization.string("You need 12 or 24 words - the clipboard holds %lld."),
                           locale: AppLocalization.locale, pasted.count)
            return
        }
        let unknown = pasted.filter { !BIP39.shared.isValidWord($0) }
        guard unknown.isEmpty else {
            // only a count: the message must never repeat what was pasted
            error = unknown.count == 1
                ? AppLocalization.string("One of the pasted words isn't a valid word. Check your copy and try again.")
                : String(format: AppLocalization.string("%lld of the pasted words aren't valid words. Check your copy and try again."),
                         locale: AppLocalization.locale, unknown.count)
            return
        }
        seedWordCount = pasted.count
        var filled = Array(repeating: "", count: 24)
        for (index, word) in pasted.enumerated() { filled[index] = word }
        words = filled
        error = nil
        Haptics.success()
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Enter your 12 or 24 words")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer()
                // A phrase on the clipboard fills the slots in one tap; the word count follows
                // whichever length was pasted.
                Button {
                    pasteSeedPhrase()
                } label: {
                    Label("Paste", systemImage: "doc.on.clipboard")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                // KasSigner's SeedQR (Standard, Compact or Plain Text), the same way
                Button {
                    showSeedQRScanner = true
                } label: {
                    Label("Scan", systemImage: "qrcode.viewfinder")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(Text("Scan SeedQR"))
                Text("\(filledCount)/\(seedWordCount)")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(allWordsValid ? .green : .secondary)
            }

            // Custom in-app keyboard + numbered slot grid + autocomplete (no OS keyboard for the seed)
            SeedPhraseKeyboardView(words: $words, wordCount: seedWordCount)

            Button {
                advanceToPassphrase()
            } label: {
                HStack {
                    Image(systemName: "arrow.forward.circle.fill")
                    Text("Continue")
                }
                .frame(maxWidth: .infinity)
                .padding()
                .background(canImport ? Color.accentColor : Color.gray)
                // black on the accent, white on the grey (audit 2026-12-10-3 L15)
                .foregroundColor(canImport ? .black : .white)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .disabled(!canImport)
        }
        .padding()
        .navigationTitle("Import Account")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showPassphraseStep) {
            PassphraseOptionView(
                mode: .importExisting,
                // The search for this seed's wallet needs the words.
                seedWords: slots.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { !$0.isEmpty },
                importChoice: $importChoice,
                isWalletOnly: kind == .walletOnly
            ) { passphrase in
                try await commitImport(passphrase: passphrase)
            }
        }
        // the app's panel, never a system alert (audit 2026-12-10-6 UI4)
        .panelNotice("Error", $error)
        .fullScreenCover(isPresented: $showSeedQRScanner) {
            SeedQRScannerView { scanned in fill(with: scanned) }
        }
    }

    /// The slots from a scanned SeedQR: the word count follows the code's.
    private func fill(with scanned: [String]) {
        seedWordCount = scanned.count
        var filled = Array(repeating: "", count: 24)
        for (index, word) in scanned.enumerated() { filled[index] = word }
        words = filled
        error = nil
    }

    /// Validates the phrase (incl. BIP39 checksum) up front so a mistake surfaces here rather than
    /// after the passphrase step, then advances to the optional passphrase screen.
    private func advanceToPassphrase() {
        guard canImport else { return }
        guard BIP39.shared.validateMnemonic(seedPhraseText) else {
            error = AppLocalization.string("These words are invalid. Double-check the words - the last word encodes a checksum, so one wrong word fails validation.")
            return
        }
        showPassphraseStep = true
    }

    /// Performs the import with the chosen passphrase ("" = none). Called from the passphrase step.
    /// Throwing surfaces the error on that screen and lets the user retry.
    private func commitImport(passphrase: String) async throws {
        // Arm the Welcome Guide before importing (see ImportWalletView history): importWallet sets
        // `currentWallet` and suspends at an await, which can mount MainTabView - whose onAppear
        // consumes this one-shot flag - before control returns here.
        walletManager.justCreatedNewWallet = true
        // The first sync runs during the Welcome Guide (owner, 2026-11-26): no hold. The guide has
        // no text field to slow down any more, and a Change Chatting Address restarts the sync
        // for the new address (`setChattingAddress` goes through `importWallet`).
        // Import-only marker (create never sets it): lets the Welcome Guide's fees step offer
        // "Change Chatting Address" - only an imported seed can have its identity at a nonzero
        // derivation index. Cleared by the guide on Finish, or here on failure.
        walletManager.justImportedWallet = true
        do {
            _ = try await walletManager.importWallet(
                from: seedPhraseText,
                alias: alias,
                passphrase: passphrase,
                chattingAddressIndex: importChoice.index,
                family: importChoice.family,
                kind: kind
            )
        } catch {
            walletManager.justCreatedNewWallet = false
            walletManager.justImportedWallet = false
            throw error
        }
    }
}

#Preview {
    NavigationStack {
        ImportWalletView()
            .environmentObject(WalletManager.shared)
    }
}
