import SwiftUI

struct OnboardingView: View {
    @ObservedObject private var giftLinks = KaspaGiftLinkRouter.shared
    @EnvironmentObject var walletManager: WalletManager
    @State private var showCreateWallet = false
    @State private var isCreatingAccount = false
    @State private var createAccountError: String?
    @State private var showImportWallet = false
    /// Create New Account's question: All Features, Chat Only or Wallet Only (owner, 2026-12-31).
    @State private var asksKind = false
    /// Import's, the same pop-up (owner, 2026-12-31; a page of its own before).
    @State private var asksImportKind = false
    @State private var importKind = AccountKind.social
    /// The same three, each made with a passphrase (where Advanced was).
    @State private var asksPassphraseKind = false
    @State private var passphraseKind = AccountKind.social
    /// The saved accounts, on their own screen (owner, 2026-12-16; a list on this one before).
    @State private var showSavedAccounts = false
    @State private var showAppSettings = false
    /// The measured heights of the page's parts: one that doesn't fit (the largest text sizes) scrolls.
    @State private var partHeights: [SignInPart: CGFloat] = [:]
    /// Dark: the near-black of the K app icon's dark version, with its green cast, rather than the
    /// app's usual true black. Light (owner, 2026-12-10): a white with the same faint green cast.
    static let pageBackground = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.027, green: 0.051, blue: 0.055, alpha: 1)
        : UIColor(red: 0.965, green: 0.984, blue: 0.980, alpha: 1) })
    /// The globe's teal (its nodes), for the glow behind the logo.
    private static let logoGlow = Color(red: 0.42, green: 0.93, blue: 0.80)
    /// The page's buttons, the same in Light and Dark: white reads on it (6 to 1).
    private static let buttonColor = Color(red: 0.059, green: 0.431, blue: 0.396)
    /// One step up from the page, same cast, for the account rows (white in Light).
    static let rowBackground = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.102, green: 0.149, blue: 0.141, alpha: 1)
        : .white })

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                Group {
                    if pageFits(proxy.size.height) {
                        page
                    } else {
                        // the largest text sizes: nothing is out of reach (audit 2026-12-10-3 M19)
                        ScrollView(.vertical) {
                            page
                                .frame(minHeight: proxy.size.height)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onPreferenceChange(SignInPartHeights.self) { measured in
                    if measured != partHeights { partHeights = measured }
                }
                // Which build this phone runs, right where sign-in problems get reported from.
                // An overlay inside the buttons' own 40pt bottom padding.
                .overlay(alignment: .bottom) {
                    Text(verbatim: "K \(AppVersion.display)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .padding(.bottom, 10)
                        .allowsHitTesting(false)
                }
                .background(
                    ZStack {
                        Self.pageBackground
                        // the icon's soft glow, centered on the logo's part of the page
                        RadialGradient(
                            colors: [Self.logoGlow.opacity(0.16), .clear],
                            center: UnitPoint(x: 0.5, y: 0.3),
                            startRadius: 0,
                            endRadius: proxy.size.width * 0.75
                        )
                    }
                    .ignoresSafeArea()
                )
            }
            // someone new who came from a gift link: it's still there, and what to do for it
            .safeAreaInset(edge: .top) {
                if let waiting = giftLinks.pending {
                    LinkWaitingCard(link: waiting)
                        .padding(.horizontal, 20)
                }
            }
            // App-wide settings (Security, Appearance/Language/Currency, Connection,
            // Diagnostics) - reachable with NO account active. Account-tier settings stay in
            // the in-account Settings tab.
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showAppSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("App Settings")
                }
            }
            .sheet(isPresented: $showAppSettings) {
                AppSettingsView()
            }
            .navigationDestination(isPresented: $showCreateWallet) {
                CreateWalletView(kind: passphraseKind)
            }
            .navigationDestination(isPresented: $showImportWallet) {
                ImportNameStep(kind: importKind)
            }
            .navigationDestination(isPresented: $showSavedAccounts) {
                SavedAccountsView()
            }
            .task {
                // Start node pool discovery early so it's ready when wallet is created/imported
                await NodePoolService.shared.startEarlyDiscovery(network: AppSettings.load().networkType)
            }
        }
        // the app's panels, never system alerts (audit 2026-12-10-6 UI4); over the saved accounts' screen too
        .panelNotice("Sign In Failed", Binding(
            get: { walletManager.signInFailureMessage },
            set: { if $0 == nil { walletManager.clearSignInFailure() } }
        ))
        .panelNotice("Couldn't Create Account", $createAccountError)
        .panelQuestion("What kind of account?", note: "You can change it later by importing your words again.", isPresented: $asksKind,
                       choices: kindChoices { createAccount(kind: $0) })
        .panelQuestion("What kind of account?", note: "You can change it later by importing your words again.", isPresented: $asksImportKind,
                       choices: kindChoices { kind in
                           importKind = kind
                           showImportWallet = true
                       })
        .panelQuestion("Create with a Passphrase",
                       note: "Each of these is made with a passphrase you choose: an extra secret on top of your words. Without it, your words open a different account.",
                       isPresented: $asksPassphraseKind, choices: kindChoices { kind in
                           passphraseKind = kind
                           showCreateWallet = true
                       })
    }

    /// The three kinds, All Features first (owner, 2026-12-31).
    private func kindChoices(_ pick: @escaping (AccountKind) -> Void) -> [FloatingActionMenu.Item] {
        AccountKind.allCases.map { kind in
            .init(title: kind.title, hint: kind.summary, icon: kind.icon, showsHint: true) { pick(kind) }
        } + [.init(title: "Cancel", icon: "xmark", startsGroup: true)]
    }

    private var hasSavedAccounts: Bool { !walletManager.savedAccounts.isEmpty }

    /// The page: the globe and tagline, then the buttons.
    private var page: some View {
        VStack(spacing: pageSpacing) {
            Spacer(minLength: 0)
            titleSection
                .measuredHeight(.title)
            Spacer(minLength: 0)
            buttonsBlock
                .measuredHeight(.buttons)
                .padding(.horizontal, 32)
                .padding(.bottom, 40)
        }
    }

    /// A little tighter with a fourth button, so a short phone shows it all.
    private var pageSpacing: CGFloat { hasSavedAccounts ? 24 : 40 }

    private func pageFits(_ availableHeight: CGFloat) -> Bool {
        guard let title = partHeights[.title], let buttons = partHeights[.buttons] else { return true }
        return availableHeight >= title + buttons + 3 * pageSpacing + 40
    }

    /// The K globe (the app icon's mark, `KLogo`), glowing like the icon, over the tagline: it is what the screen is.
    private var titleSection: some View {
        VStack(spacing: 20) {
            Image("KLogo")
                .resizable()
                .scaledToFit()
                .frame(width: hasSavedAccounts ? 112 : 132, height: hasSavedAccounts ? 112 : 132)
                .shadow(color: Self.logoGlow.opacity(0.45), radius: 28)
                .accessibilityLabel(Text(verbatim: "K"))

            Text("Digital Freedom on the Kaspa Network")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private var buttonsBlock: some View {
        VStack(spacing: 16) {
            // first for someone who has been here: signing back in is what they came for
            if hasSavedAccounts {
                signInButton("Saved Accounts", icon: "person.2.fill", count: walletManager.savedAccounts.count) {
                    showSavedAccounts = true
                }
            }
            signInButton("Create New Account", icon: "plus.circle.fill", isBusy: isCreatingAccount) {
                Haptics.impact(.light)
                asksKind = true
            }
            signInButton("Import Existing Account", icon: "square.and.arrow.down") {
                Haptics.impact(.light)
                asksImportKind = true
            }
            // the same question, for an account with a passphrase (owner, 2026-12-31; Advanced before)
            signInButton("Create with a Passphrase", icon: "key.fill") {
                Haptics.impact(.light)
                asksPassphraseKind = true
            }
        }
        .disabled(isCreatingAccount)
    }

    /// One of the page's full-width buttons, all in one dark teal with white text (owner, 2026-12-16).
    private func signInButton(_ title: LocalizedStringKey, icon: String, isBusy: Bool = false, count: Int? = nil,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                if isBusy {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: icon)
                }
                Text(title)
                if let count {
                    Text(verbatim: count.formatted(.number.locale(AppLocalization.locale)))
                        .font(.footnote.weight(.bold))
                        .monospacedDigit()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.2)))
                }
            }
            .frame(maxWidth: .infinity)
            .padding()
            .background(Self.buttonColor)
            .foregroundColor(.white)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    /// A new account of the kind picked: 24 words, no passphrase, the next free default name, straight into K. The words come
    /// later, with the backup pop-up.
    private func createAccount(kind: AccountKind) {
        guard !isCreatingAccount else { return }
        isCreatingAccount = true
        Task {
            do {
                let seedPhrase = try await walletManager.generateNewWalletSeedPhrase(wordCount: 24)
                try await walletManager.commitCreatedWalletForOnboarding(seedPhrase: seedPhrase, passphrase: "", kind: kind)
            } catch {
                createAccountError = UserFacingError.message(for: error)
            }
            isCreatingAccount = false
        }
    }

}

/// The accounts saved on this phone, behind the sign-in screen's Saved Accounts (owner, 2026-12-16; they filled that
/// screen before): tap one to sign in, the pencil renames or deletes it.
struct SavedAccountsView: View {
    @EnvironmentObject var walletManager: WalletManager
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var signingInAccountId: String?
    @State private var pendingRemovalAccount: SavedAccountSummary?
    /// The pencil's panel: Rename or Delete for one saved account (a half sheet before).
    @State private var accountMenu = PanelMenu()
    @State private var isRemovingAccount = false
    @State private var signInErrorMessage: String?
    /// A saved account this device has no keys for (tapped after an iPhone restore): the panel
    /// that says so and leads into Enter Recovery Phrase.
    @State private var accountNeedingKeys: SavedAccountSummary?
    @State private var showImportWallet = false
    /// The kind that account was, kept.
    @State private var importKind = AccountKind.social
    /// The saved account being renamed in its row (audit 2026-12-10-6 UI4: in place, never a pop-up).
    @State private var pendingRenameAccount: SavedAccountSummary?
    @State private var renameText = ""
    @FocusState private var renameFocused: Bool
    /// A saved account's row: 64 pt at the default text size, growing with Dynamic Type.
    @ScaledMetric(relativeTo: .subheadline) private var savedAccountRowHeight: CGFloat = 64

    /// Signing in or removing: one at a time, since each one replaces the account in the active slot.
    private var isAccountActionRunning: Bool { signingInAccountId != nil || isRemovingAccount }

    var body: some View {
        // A List, not a ScrollView: in one the rows' buttons won the drag, so a scroll signed you in.
        List {
            ForEach(walletManager.savedAccounts) { account in
                savedAccountRow(account)
                    .listRowInsets(EdgeInsets(top: 5, leading: 20, bottom: 5, trailing: 20))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(OnboardingView.pageBackground.ignoresSafeArea())
        .navigationTitle("Saved Accounts")
        .navigationBarTitleDisplayMode(.large)
        .navigationDestination(isPresented: $showImportWallet) {
            ImportNameStep(kind: importKind)
        }
        .sheet(isPresented: Binding(
            get: { pendingRemovalAccount != nil },
            set: { if !$0 { pendingRemovalAccount = nil } }
        )) {
            if let account = pendingRemovalAccount {
                DeleteAccountSheet(
                    confirmSubtitle: String(format: AppLocalization.string("Deletes %@ (%@) and its local data from this device."), locale: AppLocalization.locale, account.displayAlias, account.shortPublicAddress),
                    notBackedUp: AccountBackupStatus.shared.isPending(account.publicAddress),
                    accountAddress: account.publicAddress
                ) {
                    DeviceAuth.authenticate(reason: AppLocalization.string("Confirm deleting this account")) {
                        removeSavedAccount(account)
                    }
                }
            }
        }
        // the last one deleted: there's nothing to pick here any more
        .onChange(of: walletManager.savedAccounts.isEmpty) { isEmpty in
            if isEmpty { dismiss() }
        }
        // the keyboard going away (Done, return, a tap elsewhere) ends a rename in place
        .onChange(of: renameFocused) { focused in
            if !focused { finishAccountRename() }
        }
        .panelNotice("Sign In Failed", $signInErrorMessage)
        .overlay { PanelMenuOverlay(menu: accountMenu) }
        .panelQuestion("12 or 24 Words Needed", note: accountNeedingKeys.map(keysNeededNote) ?? "",
                       isPresented: Binding(get: { accountNeedingKeys != nil }, set: { if !$0 { accountNeedingKeys = nil } }),
                       choices: [
                           .init(title: "Enter 12 or 24 Words", icon: "key") { [account = accountNeedingKeys] in
                               importKind = account.map { AccountKind.of($0.publicAddress) } ?? .social
                               showImportWallet = true
                           },
                           .init(title: "Not Now", icon: "xmark"),
                       ])
    }

    /// Why a saved account can't sign in here: its keys stayed on the phone they were made on.
    private func keysNeededNote(_ account: SavedAccountSummary) -> String {
        String(format: AppLocalization.string("%@ is on this iPhone, but its keys are not. That happens after restoring from a backup, because keys are locked to the phone they were made on. Enter the account's 12 or 24 words to sign in. Its history on this phone is kept."), account.displayAlias)
    }

    /// Rename or Delete for one saved account, behind the pencil.
    private func accountActions(_ account: SavedAccountSummary) -> [FloatingActionMenu.Item] {
        [
            .init(title: "Rename", hint: "Gives this account a name of your own.", icon: "pencil", showsHint: true) {
                renameText = account.alias
                pendingRenameAccount = account
                // a turn later: the field doesn't exist yet on this tap
                DispatchQueue.main.async { renameFocused = true }
            },
            .init(title: "Delete", hint: "Removes this account and its local data from this device.", icon: "trash",
                  isDestructive: true, showsHint: true) {
                pendingRemovalAccount = account
            },
        ]
    }

    /// Saved once, when the rename ends; an empty name keeps the old one.
    private func finishAccountRename() {
        guard let account = pendingRenameAccount else { return }
        pendingRenameAccount = nil
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != account.alias else { return }
        walletManager.renameSavedAccount(account, to: name)
    }

    private func savedAccountRow(_ account: SavedAccountSummary) -> some View {
        HStack(spacing: 12) {
            if pendingRenameAccount?.id == account.id {
                // renamed in place (audit 2026-12-10-6 UI4): no sign-in button around the field
                HStack(spacing: 10) {
                    SavedAccountAvatar(publicKey: account.publicKey, name: account.displayAlias, size: 40)
                    InlineRenameField(placeholder: account.displayAlias, draft: $renameText, focused: $renameFocused,
                                      font: .subheadline.weight(.semibold)) {
                        renameFocused = false
                    }
                }
                Button {
                    renameFocused = false
                } label: {
                    Image(systemName: "checkmark")
                        .font(.scaled(size: 15, weight: .semibold))
                        .foregroundColor(.accentColor)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Done"))
            } else {
                Button {
                    signIn(account)
                } label: {
                    HStack(spacing: 10) {
                        // the account's own picture, saved while it was signed in (owner, 2026-11-24)
                        SavedAccountAvatar(publicKey: account.publicKey, name: account.displayAlias, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(account.displayAlias)
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.primary)
                            Text(account.formattedPublicAddress)
                                .font(.scaled(size: 11, weight: .regular, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        if signingInAccountId != account.id { AccountKindTag(address: account.publicAddress) }
                        if signingInAccountId == account.id {
                            ProgressView()
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(isAccountActionRunning)

                // The app's panel, growing out of the pencil (tap, or hold and slide); Delete keeps a
                // line saying what it takes with it.
                Image(systemName: "pencil")
                    .font(.scaled(size: 15, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
                    .accessibilityElement()
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(Text("More"))
                    .panelMenuPress(accountMenu, placement: .card) { accountActions(account) }
                    .opacity(isAccountActionRunning ? 0.4 : 1)
                    .allowsHitTesting(!isAccountActionRunning)
            }
        }
        .padding(.horizontal, 12)
        // at least 64 pt, taller with larger text (audit 2026-12-10-3 M19)
        .frame(minHeight: savedAccountRowHeight)
        .background(OnboardingView.rowBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        // an edge, so a white row shows on the pale page in Light
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(KPalette.hairline, lineWidth: 0.8))
    }

    private func signIn(_ account: SavedAccountSummary) {
        guard !isAccountActionRunning else { return }
        signInErrorMessage = nil

        if settingsViewModel.settings.biometricAccountLoginEnabled {
            DeviceAuth.authenticate(reason: String(format: AppLocalization.string("Unlock to sign in to %@"), account.displayAlias),
                                    passcodeMessage: OnboardingView.signInPasscodeMessage) {
                performSignIn(account)
            } onRefusal: { refusal in
                // Cancelling is not a failure, and no passcode has its own alert, worded for
                // signing in (audit 2026-12-10-3 L14); the rest is said in the reader's language (M12).
                if refusal == .failed {
                    signInErrorMessage = AppLocalization.string("Authentication failed.")
                }
            }
        } else {
            performSignIn(account)
        }
    }

    private func performSignIn(_ account: SavedAccountSummary) {
        // the Face ID prompt may have let another action start meanwhile
        guard !isAccountActionRunning else { return }
        signingInAccountId = account.id
        Task {
            let didSignIn = await walletManager.signInToSavedAccount(account)
            await MainActor.run {
                if !didSignIn {
                    if let needing = walletManager.savedAccountNeedingKeys {
                        // no keys for it on this phone: say so and offer the phrase, not an error
                        accountNeedingKeys = needing
                        walletManager.clearSavedAccountNeedingKeys()
                    }
                    // otherwise the reason is in `walletManager.signInFailureMessage`, which the
                    // alert reads (this screen may already be a new one by now)
                }
                signingInAccountId = nil
            }
        }
    }

    private func removeSavedAccount(_ account: SavedAccountSummary) {
        guard !isAccountActionRunning else { return }
        isRemovingAccount = true
        Task {
            await walletManager.removeSavedAccount(account)
            await MainActor.run {
                signingInAccountId = nil
                isRemovingAccount = false
                pendingRemovalAccount = nil
            }
        }
    }
}

extension OnboardingView {
    /// What a phone with no passcode is told when Biometrics for Account Login is on (audit 2026-12-10-3 L14).
    static let signInPasscodeMessage = "Set a passcode on this iPhone (Settings > Face ID & Passcode) to sign in with Biometrics for Account Login, or turn it off in App Settings > Security."
}

/// The sign-in page's parts, measured to tell whether it fits (audit 2026-12-10-3 M19).
private enum SignInPart: Hashable {
    case title, buttons
}

private struct SignInPartHeights: PreferenceKey {
    static let defaultValue: [SignInPart: CGFloat] = [:]
    static func reduce(value: inout [SignInPart: CGFloat], nextValue: () -> [SignInPart: CGFloat]) {
        value.merge(nextValue()) { max($0, $1) }
    }
}

private extension View {
    func measuredHeight(_ part: SignInPart) -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(key: SignInPartHeights.self, value: [part: proxy.size.height])
        })
    }
}

#Preview {
    OnboardingView()
        .environmentObject(WalletManager.shared)
}

/// The sign-in screen's notice for someone who came from a gift, invite or gift request link (owner, 2026-12-05: the
/// tinted line could be missed): a solid card in the accent color, with a title and what to do.
private struct LinkWaitingCard: View {
    let link: KaspaGiftLinkRouter.Link
    @State private var askName: String?
    @State private var pulse = false

    private var icon: String {
        switch link {
        case .gift: return "gift.fill"
        case .invite: return "envelope.fill"
        case .ask: return "hand.raised.fill"
        }
    }

    private var title: String {
        switch link {
        case .gift: return AppLocalization.string("A Kaspa Gift Is Waiting")
        case .invite: return AppLocalization.string("You're Invited to K")
        case .ask:
            return askName.map { String(format: AppLocalization.string("Ask %@ for a Gift"), locale: AppLocalization.locale, "@\($0)") }
                ?? AppLocalization.string("Ask for a Gift")
        }
    }

    private var detail: String {
        switch link {
        case .gift: return AppLocalization.string("A Kaspa gift is waiting for you. Create an account or sign in to open it.")
        case .invite: return AppLocalization.string("You're invited to K, with some Kaspa to start with. Create an account to open it.")
        case .ask: return AppLocalization.string("Create a new account to ask for a gift. Only brand-new accounts can ask.")
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(.accentColor)
                .frame(width: 48, height: 48)
                .background(Circle().fill(Color.black.opacity(0.85)))
                .scaleEffect(pulse ? 1.08 : 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title)
                    .font(.headline.weight(.bold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                Text(verbatim: detail)
                    .font(.subheadline)
                    .opacity(0.8)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundColor(.black)
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.accentColor)
                .shadow(color: Color.accentColor.opacity(0.45), radius: 18, x: 0, y: 6)
        )
        .accessibilityElement(children: .combine)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { pulse = true }
        }
        .task(id: link.id) {
            guard case .ask(let ask) = link else { return }
            // asked again a few times: nil is both "no username" and "couldn't check" (K opening from the link, the
            // network not up yet), so one miss doesn't leave the card nameless (K Desktop's finding, 2026-12-05)
            for attempt in 0..<6 {
                if let name = await KachatNamesRegistry.shared.verifiedUsername(address: ask.address) {
                    askName = name
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(5 + attempt * 5) * 1_000_000_000)
                if Task.isCancelled { return }
            }
        }
    }
}
