import SwiftUI

struct OnboardingView: View {
    @ObservedObject private var giftLinks = KaspaGiftLinkRouter.shared
    @EnvironmentObject var walletManager: WalletManager
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    @State private var showCreateWallet = false
    @State private var isCreatingAccount = false
    @State private var createAccountError: String?
    @State private var showImportWallet = false
    @State private var signingInAccountId: String?
    @State private var pendingRemovalAccount: SavedAccountSummary?
    /// The pencil's panel: Rename or Delete for one saved account (a half sheet before).
    @State private var accountMenu = PanelMenu()
    @State private var isRemovingAccount = false
    @State private var signInErrorMessage: String?
    /// A saved account this device has no keys for (tapped after an iPhone restore): the panel
    /// that says so and leads into Enter Recovery Phrase.
    @State private var accountNeedingKeys: SavedAccountSummary?
    @State private var pendingRenameAccount: SavedAccountSummary?
    @State private var renameText = ""
    @State private var showAppSettings = false

    /// Dark: the near-black of the K app icon's dark version, with its green cast, rather than the
    /// app's usual true black. Light (owner, 2026-12-10): a white with the same faint green cast.
    private static let pageBackground = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.027, green: 0.051, blue: 0.055, alpha: 1)
        : UIColor(red: 0.965, green: 0.984, blue: 0.980, alpha: 1) })
    /// The globe's teal (its nodes), for the glow behind the logo.
    private static let logoGlow = Color(red: 0.42, green: 0.93, blue: 0.80)
    /// One step up from the page, same cast, for the account rows (white in Light).
    private static let rowBackground = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.102, green: 0.149, blue: 0.141, alpha: 1)
        : .white })

    var body: some View {
        NavigationStack {
            // GeometryReader so the accounts list can be told a height that DEMONSTRABLY leaves
            // room for Create and Import. Sizing it off five rows alone pushed them off the
            // bottom of the screen on a short phone, and nothing here scrolls the page, so they
            // were simply unreachable.
            GeometryReader { proxy in
                VStack(spacing: hasSavedAccounts ? 20 : 40) {
                    Spacer(minLength: 0)
                    titleSection
                    Spacer(minLength: 0)
                    actionButtonsSection(availableHeight: proxy.size.height)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Which build this phone runs, right where sign-in problems get reported from.
                // An overlay inside the buttons' own 40pt bottom padding, so the height budget
                // that keeps Create and Import on screen is untouched.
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
                            center: UnitPoint(x: 0.5, y: hasSavedAccounts ? 0.16 : 0.3),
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
                CreateWalletView()
            }
            .navigationDestination(isPresented: $showImportWallet) {
                ImportNameStep()
            }
            .sheet(isPresented: Binding(
                get: { pendingRemovalAccount != nil },
                set: { if !$0 { pendingRemovalAccount = nil } }
            )) {
                if let account = pendingRemovalAccount {
                    DeleteAccountSheet(
                        confirmSubtitle: String(format: AppLocalization.string("Deletes %@ (%@) and its local data from this device."), locale: AppLocalization.locale, account.displayAlias, account.shortPublicAddress),
                        notBackedUp: AccountBackupStatus.shared.isPending(account.publicAddress)
                    ) {
                        DeviceAuth.authenticate(reason: AppLocalization.string("Confirm deleting this account")) {
                            removeSavedAccount(account)
                        }
                    }
                }
            }
            .task {
                // Start node pool discovery early so it's ready when wallet is created/imported
                await NodePoolService.shared.startEarlyDiscovery(network: AppSettings.load().networkType)
            }
            .alert(
                "Rename Account",
                isPresented: Binding(
                    get: { pendingRenameAccount != nil },
                    set: { if !$0 { pendingRenameAccount = nil } }
                )
            ) {
                TextField("Account name", text: $renameText)
                Button("Save") {
                    guard let account = pendingRenameAccount else { return }
                    walletManager.renameSavedAccount(account, to: renameText)
                    pendingRenameAccount = nil
                }
                Button("Cancel", role: .cancel) {
                    pendingRenameAccount = nil
                }
            } message: {
                Text("Enter a new name for this saved account.")
            }
            .alert(
                "Sign In Failed",
                // The manager's message too: a sign-in that reached `loadWallet` replaced this screen
                // with the loading screen, so its own state didn't survive to say why it failed.
                isPresented: Binding(
                    get: { signInErrorMessage != nil || walletManager.signInFailureMessage != nil },
                    set: {
                        if !$0 {
                            signInErrorMessage = nil
                            walletManager.clearSignInFailure()
                        }
                    }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(signInErrorMessage ?? walletManager.signInFailureMessage ?? "Unable to sign in to this account.")
            }
            .alert(
                "Couldn't Create Account",
                isPresented: Binding(
                    get: { createAccountError != nil },
                    set: { if !$0 { createAccountError = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(createAccountError ?? "")
            }
        }
        // Over the whole screen, the bar too: the pencil's panel, and the question for an
        // account whose keys aren't on this phone (half sheets before).
        .overlay { PanelMenuOverlay(menu: accountMenu) }
        .panelQuestion("12 or 24 Words Needed", note: accountNeedingKeys.map(keysNeededNote) ?? "",
                       isPresented: Binding(get: { accountNeedingKeys != nil }, set: { if !$0 { accountNeedingKeys = nil } }),
                       choices: [
                           .init(title: "Enter 12 or 24 Words", icon: "key") { showImportWallet = true },
                           .init(title: "Not Now", icon: "xmark"),
                       ])
    }

    /// Why a saved account can't sign in here: its keys stayed on the phone they were made on.
    private func keysNeededNote(_ account: SavedAccountSummary) -> String {
        String(format: AppLocalization.string("%@ is on this iPhone, but its keys are not. That happens after restoring from a backup, because keys are locked to the phone they were made on. Enter the account's 12 or 24 words to sign in. Its history on this phone is kept."), account.displayAlias)
    }

    private var hasSavedAccounts: Bool { !walletManager.savedAccounts.isEmpty }

    /// Creating, signing in or removing: one at a time, since each one replaces the account in
    /// the active slot.
    private var isAccountActionRunning: Bool {
        isCreatingAccount || signingInAccountId != nil || isRemovingAccount
    }

    /// The K globe (the app icon's mark, `KLogo`), glowing like the icon, over the tagline. Smaller
    /// when saved accounts share the page, so Create and Import keep their room. The tagline
    /// stays whether or not there are accounts saved: it is what the screen is.
    private var titleSection: some View {
        VStack(spacing: hasSavedAccounts ? 12 : 20) {
            Image("KLogo")
                .resizable()
                .scaledToFit()
                .frame(width: hasSavedAccounts ? 76 : 132, height: hasSavedAccounts ? 76 : 132)
                .shadow(color: Self.logoGlow.opacity(0.45), radius: hasSavedAccounts ? 16 : 28)
                .accessibilityLabel(Text(verbatim: "K"))

            Text("Digital Freedom on the Kaspa Network")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private func actionButtonsSection(availableHeight: CGFloat) -> some View {
        VStack(spacing: 16) {
            if hasSavedAccounts {
                savedAccountsSection(availableHeight: availableHeight)
            }

            Button {
                createAccount()
            } label: {
                HStack {
                    if isCreatingAccount {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "plus.circle.fill")
                    }
                    Text("Create New Account")
                }
                .frame(maxWidth: .infinity)
                .padding()
                .background(Color.accentColor)
                .foregroundColor(.white)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .disabled(signingInAccountId != nil || isRemovingAccount)

            Button {
                showImportWallet = true
            } label: {
                HStack {
                    Image(systemName: "square.and.arrow.down")
                    Text("Import Existing Account")
                }
                .frame(maxWidth: .infinity)
                .padding()
                .background(Color(.systemGray5))
                .foregroundColor(.primary)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .disabled(isAccountActionRunning)

            Button {
                showCreateWallet = true
            } label: {
                Text("Advanced: Create with a Passphrase")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(.accentColor)
            }
            .disabled(isAccountActionRunning)
        }
        .padding(.horizontal, 32)
        .padding(.bottom, 40)
    }

    /// At most four rows, and never more than the page can spare - Create and Import have to
    /// stay on screen, and nothing here scrolls the page to reach them. The fifth account is
    /// where scrolling starts.
    private static let visibleSavedAccountRows = 4
    private static let savedAccountRowHeight: CGFloat = 64
    private static let savedAccountRowSpacing: CGFloat = 10

    private func savedAccountsSection(availableHeight: CGFloat) -> some View {
        let count = walletManager.savedAccounts.count
        let cappedRows = CGFloat(Self.visibleSavedAccountRows) * Self.savedAccountRowHeight
            + CGFloat(Self.visibleSavedAccountRows - 1) * Self.savedAccountRowSpacing
        // Everything else on this page - compact title, section header, both buttons and the
        // spacing around them. Whatever is left after that is what the list may take, floored at
        // two rows so it is always obviously a list.
        let reservedForRest: CGFloat = 370
        let twoRows = 2 * Self.savedAccountRowHeight + Self.savedAccountRowSpacing
        let spare = max(availableHeight - reservedForRest, twoRows)
        let listHeight = min(cappedRows, spare)
        let contentHeight = CGFloat(count) * Self.savedAccountRowHeight
            + CGFloat(max(count - 1, 0)) * Self.savedAccountRowSpacing
        let overflows = contentHeight > listHeight

        return VStack(alignment: .leading, spacing: 10) {
            Text("Saved Accounts")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)

            if overflows {
                // A List, not a ScrollView. This is a column of Buttons, and in a ScrollView the
                // buttons won the drag: scrolling did nothing and the attempt registered as a tap
                // that signed you in. A List is a UICollectionView underneath and gets
                // scroll-versus-tap right, which is the whole reason to reach for one here.
                List {
                    ForEach(walletManager.savedAccounts) { account in
                        savedAccountRow(account)
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: Self.savedAccountRowSpacing, trailing: 0))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .frame(height: listHeight)
            } else {
                // Fits: no scroll container at all. One that cannot scroll still eats the drag.
                VStack(spacing: Self.savedAccountRowSpacing) {
                    ForEach(walletManager.savedAccounts) { account in
                        savedAccountRow(account)
                    }
                }
            }
        }
    }

    /// Rename or Delete for one saved account, behind the pencil.
    private func accountActions(_ account: SavedAccountSummary) -> [FloatingActionMenu.Item] {
        [
            .init(title: "Rename", hint: "Gives this account a name of your own.", icon: "pencil", showsHint: true) {
                renameText = account.alias
                pendingRenameAccount = account
            },
            .init(title: "Delete", hint: "Removes this account and its local data from this device.", icon: "trash",
                  isDestructive: true, showsHint: true) {
                pendingRemovalAccount = account
            },
        ]
    }

    private func savedAccountRow(_ account: SavedAccountSummary) -> some View {
        HStack(spacing: 12) {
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
        .padding(.horizontal, 12)
        .frame(height: Self.savedAccountRowHeight)
        .background(Self.rowBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        // an edge, so a white row shows on the pale page in Light
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(KPalette.hairline, lineWidth: 0.8))
    }

    private func signIn(_ account: SavedAccountSummary) {
        guard !isAccountActionRunning else { return }
        signInErrorMessage = nil

        if settingsViewModel.settings.biometricAccountLoginEnabled {
            DeviceAuth.authenticate(reason: String(format: AppLocalization.string("Unlock to sign in to %@"), account.displayAlias)) {
                performSignIn(account)
            } onFailure: {
                signInErrorMessage = "Authentication failed."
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

    /// A new account in one tap: 24 words, no passphrase, the next free default name. The Welcome
    /// Guide follows, and the seed phrase comes later, through Profile's backup card.
    private func createAccount() {
        guard !isAccountActionRunning else { return }
        isCreatingAccount = true
        Task {
            do {
                let seedPhrase = try await walletManager.generateNewWalletSeedPhrase(wordCount: 24)
                try await walletManager.commitCreatedWalletForOnboarding(seedPhrase: seedPhrase, passphrase: "")
            } catch {
                createAccountError = UserFacingError.message(for: error)
            }
            isCreatingAccount = false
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

#Preview {
    OnboardingView()
        .environmentObject(WalletManager.shared)
}

/// The sign-in screen's notice for someone who came from a gift, invite or gift request link (owner, 2026-12-05: the
/// tinted line could be missed): a solid card in the Create New Account button's color, with a title and what to do.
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
