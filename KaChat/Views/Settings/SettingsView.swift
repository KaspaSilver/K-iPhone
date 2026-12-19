import Combine
import Foundation
import Network
import OSLog
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct SettingsView: View {
    /// Pushed from Profile's gear: on that tab's stack, not one of its own.
    var embedded = false
    @AppStorage(AppTabBadge.profileBadgeKey) private var showProfileBadge = true
    @EnvironmentObject var walletManager: WalletManager
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    // Not observing ContactsManager either: nothing here read it, and every contact update
    // redrew Settings (audit 2026-11-24 #29).
    // Deliberately NOT observing ChatService here: this screen only *calls* it in actions (via
    // ChatService.shared), it never reads its @Published state in the Form body. Observing it made
    // the whole Settings Form recompute on ChatService's high-frequency sync churn for the first
    // ~15s after login, which was the scroll jank. The connection-status views are separate and
    // keep their own observation.

    // Restore-from-backup state lives on this singleton (NOT view @State) so the restore Task
    // survives any view teardown; this view only presents the blocking modal and observes.
    @ObservedObject private var restoreCoordinator = BackupRestoreCoordinator.shared
    // Same ownership rule for the wipe-and-resync: the task lives on this singleton,
    // this view only presents the blocking modal and observes.
    @ObservedObject private var resyncCoordinator = IncomingResyncCoordinator.shared

    @State private var showSeedPhrase = false
    @State private var showAccountKpub = false
    @State private var showNFCCardBackup = false
    /// The backup steps from Back Up Account. Finishing them clears the backup banner.
    @State private var showAccountBackup = false
    @State private var accountHasPassphrase = false
    /// Whether each account has a passphrase, once read (the read decrypts the seed).
    @MainActor private static var passphraseByAccount: [String: Bool] = [:]
    @State private var showDeleteAccountConfirmation = false
    /// The seed phrase over the Delete Account warning, which it closes back to.
    @State private var showSeedPhraseOverDeleteWarning = false
    /// The backup steps over the Delete Account warning, for an account that hasn't finished them.
    @State private var showBackupOverDeleteWarning = false
    @ObservedObject private var backupStatus = AccountBackupStatus.shared
    @State private var showWipeIncomingConfirmation = false
    @State private var showResyncChatPicker = false
    /// Selection handed back by the chat picker sheet; the resync starts from the sheet's
    /// onDismiss so the fullScreenCover is never presented while the sheet is still animating out.
    @State private var pendingResyncSelection: [String]?
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var toastStyle: ToastStyle = .success
    @State private var messageStoreSize = "Unknown"
    @State private var chatHistoryArchiveURL: URL?
    @State private var showChatHistoryShareSheet = false
    @State private var showChatHistoryImporter = false
    @State private var isPreparingChatHistoryExport = false

    @AppStorage(MessageStore.syncTroubleKey) private var syncTroubleActive = false
    /// Help's Welcome Guide, replayed over Settings.
    @State private var showWelcomeGuideReplay = false
    /// A wallet-only account has no Profile: its bell and Log Out are here.
    @State private var showLogOutConfirm = false

    var body: some View {
        if embedded {
            page
        } else {
            NavigationStack { page }
        }
    }

    private var page: some View {
        Group {
            VStack(spacing: 0) {
                PinnedListHeader(title: "Settings")
                    // a route elsewhere closes these (audit 2026-12-08-5 L13)
                    .closesOnRoute { showWelcomeGuideReplay = false; showSeedPhrase = false; showAccountKpub = false; showAccountBackup = false; showNFCCardBackup = false; showChatHistoryShareSheet = false }
                    .fullScreenCover(isPresented: $showWelcomeGuideReplay) {
                        WelcomeGuideView(onFinished: { showWelcomeGuideReplay = false })
                    }
                if WalletOnly.isOn { AccountBackupBanner() }
                Form {
                    // Seven, most used first (owner, 2026-12-02; fourteen in alphabetical order before).
                    // An option goes in one of these, not in a row of its own here.
                    settingsCategoryRow("Account", icon: "person.crop.circle", tint: .accentColor) {
                        accountPage
                    }
                    settingsCategoryRow("Notifications", icon: "bell.badge", tint: .accentColor) {
                        NotificationsHubPage()
                    }
                    if !WalletOnly.isOn {
                        settingsCategoryRow("Chats & Posts", icon: "bubble.left.and.bubble.right", tint: .accentColor) {
                            chatsPage
                        }
                    }
                    settingsCategoryRow("Appearance", icon: "paintbrush.pointed", tint: .accentColor) {
                        customizationPage
                    }
                    settingsCategoryRow("Storage", icon: "internaldrive", tint: .accentColor) {
                        storagePage
                    }
                    settingsCategoryRow("Advanced Settings", icon: "gearshape.2", tint: .accentColor) {
                        AdvancedSettingsPage()
                    }
                    settingsCategoryRow("Help & About", icon: "questionmark.circle", tint: .accentColor) {
                        HelpAndAboutPage(onWelcomeGuide: { showWelcomeGuideReplay = true })
                    }
                    if WalletOnly.isOn {
                        Section {
                            Button {
                                Haptics.impact(.light)
                                showLogOutConfirm = true
                            } label: {
                                Label("Log Out", systemImage: "rectangle.portrait.and.arrow.right").foregroundColor(.red)
                            }
                        }
                    }
                    // the app's version, under everything (owner, 2026-12-14)
                    Section {
                    } footer: {
                        Text(verbatim: "K \(AppVersion.display)")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 8)
                    }
                }
            }
            // the form's own background, behind the header and the bar too
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toast(message: toastMessage, style: toastStyle)
            .toolbar {
                // beside the back arrow's side when pushed
                ToolbarItem(placement: embedded || WalletOnly.isOn ? .navigationBarTrailing : .navigationBarLeading) {
                    ConnectionStatusIndicator()
                }
                ToolbarItem(placement: .principal) {
                    balanceToolbarView
                }
            }
            .panelQuestion("Log Out", note: WalletOnly.word("Signs out of this account. Wallet and message data stay on this device."),
                           isPresented: $showLogOutConfirm, choices: [
                               .init(title: "Log Out", icon: "rectangle.portrait.and.arrow.right", isDestructive: true) {
                                   Task { await WalletManager.shared.logout() }
                               },
                               .init(title: "Cancel", hint: "Leave everything as it is.", icon: "xmark"),
                           ])
            .sheet(isPresented: $showSeedPhrase) {
                SeedPhraseView()
            }
            .task(id: walletManager.currentWallet?.publicAddress) {
                // Known for this account already: the seed isn't decrypted again on every visit to
                // Settings (smoothness audit L10; an account's passphrase never changes).
                let account = walletManager.currentWallet?.publicAddress ?? ""
                if let known = Self.passphraseByAccount[account] {
                    accountHasPassphrase = known
                    return
                }
                // A failed read says nothing about the passphrase: try again next time, rather
                // than settling on "none" and hiding the card's passphrase option.
                do {
                    let seed = try walletManager.getSeedPhrase()
                    accountHasPassphrase = !(seed?.passphrase ?? "").isEmpty
                    if seed != nil, !account.isEmpty { Self.passphraseByAccount[account] = accountHasPassphrase }
                } catch {
                    AppLog.log("[Settings] Seed read failed; passphrase state left as it was")
                }
            }
            .sheet(isPresented: $showAccountBackup) {
                AccountBackupView()
            }
            .sheet(isPresented: $showNFCCardBackup) {
                #if KACHAT_NFC && canImport(CoreNFC) && !targetEnvironment(macCatalyst) // NFC is out of 5.5.1 (owner, 2026-12-15, App Review 2.1)
                NFCCardBackupView()
                #endif
            }
            .sheet(isPresented: $showChatHistoryShareSheet, onDismiss: {
                // The export is a temp file holding the whole chat history; once the share sheet
                // is gone nothing needs it, so don't leave it sitting in the temp directory.
                if let chatHistoryArchiveURL {
                    try? FileManager.default.removeItem(at: chatHistoryArchiveURL)
                }
                chatHistoryArchiveURL = nil
            }) {
                if let chatHistoryArchiveURL {
                    DiagnosticsShareSheet(fileURL: chatHistoryArchiveURL)
                }
            }
            .fileImporter(
                isPresented: $showChatHistoryImporter,
                allowedContentTypes: [.json]
            ) { result in
                Task {
                    await importChatHistoryArchive(result: result)
                }
            }
            // Blocking restore modal: presented for the whole Settings stack (covers both the
            // Nextcloud restore page and the local-file import) the moment a restore starts.
            // The binding's setter is a no-op, so the ONLY way out is the modal's own buttons
            // calling BackupRestoreCoordinator.dismiss(), which refuses while a restore runs.
            .fullScreenCover(isPresented: Binding(
                get: { restoreCoordinator.isPresentingModal },
                set: { _ in }
            )) {
                ChatRestoreProgressModal()
            }
            .onChange(of: restoreCoordinator.phase) { phase in
                if case .success = phase {
                    refreshMessageStoreSize()
                }
            }
            // Blocking wipe-and-resync modal: same inescapable pattern as the
            // restore modal above - no-op binding setter, exits only via the modal's own buttons.
            .fullScreenCover(isPresented: Binding(
                get: { resyncCoordinator.isPresentingModal },
                set: { _ in }
            )) {
                IncomingResyncProgressModal()
            }
            .onChange(of: resyncCoordinator.phase) { phase in
                if case .success = phase {
                    refreshMessageStoreSize()
                }
            }
        }
        .onAppear {
            refreshMessageStoreSize()
            Task { _ = try? await walletManager.refreshBalance() }
        }
    }

    // Donate to K left 5.5.1 (owner, 2026-12-15): App Review 3.1.1 holds that paying the developer needs In-App
    // Purchase.

    // MARK: - Settings categories (each section is its own page)

    private var customizationPage: some View {
        Form {
            Section {
                    // Appearance/Language/Currency are extracted so the accounts-screen
                    // App Settings can reuse the exact same rows (one source of truth).
                    AppWideCustomizationPickers()

                    // Moved here from Chats: it decides whether a number is drawn on the
                    // composer, which is a display preference, not a chat behaviour.
                    if !WalletOnly.isOn {
                    Toggle("Show Fee Estimate", isOn: $settingsViewModel.settings.showFeeEstimate)
                        .onChange(of: settingsViewModel.settings.showFeeEstimate) { _ in
                            settingsViewModel.saveSettings()
                        }

                    // The number on Profile's dock icon (owner, 2026-11-28): off for those who'd
                    // rather not see it. The bell on Profile still counts.
                    Toggle("Show Profile Badge", isOn: $showProfileBadge)
                        .onChange(of: showProfileBadge) { _ in
                            AppTabBadge.syncDockBadges(dockTabs: DockLayout.shared.dock)
                        }
                    }

                }

                if !WalletOnly.isOn {
                // Which sections Kaspa Hub's page shows, and their order (owner, 2026-11-28; audit 2026-12-10-5 L7)
                Section {
                    NavigationLink {
                        KaspaHubSettingsView()
                    } label: {
                        // the Kaspa logo, as on the dock (owner, 2026-11-28)
                        Label {
                            Text("Kaspa Hub")
                        } icon: {
                            Image("KaspaLogo")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 22, height: 22)
                        }
                    }
                } footer: {
                    Text("Choose what Kaspa Hub shows.")
                }
                }

        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var chatsPage: some View {
        Form {
            Section {
                WhoCanMessageRow()
            } footer: {
                Text("Who can start a chat with you. People you already chat with aren't affected.")
            }
            Section {
                    NavigationLink {
                        QuickReactionEmojisSettingsView(settingsViewModel: settingsViewModel)
                    } label: {
                        HStack {
                            Label("Quick Reactions", systemImage: "face.smiling")
                            Spacer()
                            Text(settingsViewModel.settings.effectiveQuickReactionEmojis.joined())
                                .font(.caption)
                        }
                    }
                }
            // What Tip sends, the same in Posts and in a 1:1 chat's + (owner's call, 2026-11-23)
            Section {
                NavigationLink {
                    KaPostsSettingsView()
                } label: {
                    Label("Tipping", systemImage: "gift")
                }
            } footer: {
                Text("What Tip sends, on a post and in a chat.")
            }
            PostsSettingsSections()
        }
        .navigationTitle("Chats & Posts")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The Chats page's row: its own view so it follows the choice (`@AppStorage`) when you come back.
struct WhoCanMessageRow: View {
    @AppStorage(WhoCanMessage.key) private var raw = WhoCanMessage.anyone.rawValue

    var body: some View {
        NavigationLink {
            WhoCanMessageView()
        } label: {
            HStack {
                Label("Who Can Message You?", systemImage: "person.crop.circle.badge.questionmark")
                Spacer()
                Text(LocalizedStringKey((WhoCanMessage(rawValue: raw) ?? .anyone).title))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

/// Settings > Chats > Who Can Message You?: Anyone, or Only Users with a Username.
struct WhoCanMessageView: View {
    @State private var choice = WhoCanMessage.current

    var body: some View {
        Form {
            Section {
                ForEach(WhoCanMessage.allCases, id: \.self) { option in
                    Button {
                        guard option != choice else { return }
                        Haptics.selection()
                        choice = option
                        WhoCanMessage.current = option
                        // Message Requests and the chat list's row count again
                        ChatService.shared.objectWillChange.send()
                        ChatService.shared.shareChatRequestsWithExtension()
                    } label: {
                        HStack {
                            Text(LocalizedStringKey(option.title))
                                .foregroundColor(.primary)
                            Spacer()
                            if option == choice {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text(choice == .anyone
                     ? "Anyone can send you a first message. It waits in Message Requests until you accept it."
                     : "Only people with a username (a .kachat name) can reach your Message Requests. First messages from anyone else are hidden and don't notify you; choose Anyone to see them again. People you already chat with aren't affected.")
            }
        }
        .navigationTitle("Who Can Message You?")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Storage hub: a category list like the main Settings screen — each provider row leads
    /// into its own screen.
    private var storagePage: some View {
        Form {
            if !WalletOnly.isOn {
            Section {
                Picker("Message retention", selection: $settingsViewModel.settings.messageRetention) {
                    ForEach(MessageRetention.allCases, id: \.self) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: settingsViewModel.settings.messageRetention) { _ in
                    settingsViewModel.saveSettings()
                    refreshMessageStoreSize()
                }

                Text("Local storage used: \(messageStoreSize)")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } header: {
                Text("On This Device")
            }
            }

            Section {
                settingsCategoryRow("Cache & Photos", icon: "photo.stack", tint: .accentColor) {
                    CacheSettingsPage()
                }
            }

            if !WalletOnly.isOn { chatHistorySection }

            // Nextcloud is the only cloud the app talks to: messages live on this device and in
            // the encrypted archive on the user's own server, nowhere else.
            Section {
                settingsCategoryRow("Nextcloud", icon: "externaldrive.connected.to.line.below", tint: .accentColor) {
                    nextcloudStoragePage
                }
            } header: {
                Text("Cloud Storage")
            }

            // for when messages are missing: it asks first
            if !WalletOnly.isOn { Section { wipeAndResyncRow } }
        }
        // the wipe asks in the app's panel, over the whole page (a half sheet before)
        .panelQuestion("Wipe and re-sync incoming messages?",
                       // only while a sync is failing; it clears on its own after the next complete sync
                       // orange, with its warning sign, as on the half sheet before (L20)
                       note: "",
                       warning: syncTroubleActive ? "K is having trouble syncing right now. It keeps retrying, and your messages catch up on their own once the connection is back, so you shouldn't need to wipe." : "",
                       isPresented: $showWipeIncomingConfirmation, choices: resyncChoices)
        // its own: Settings' one is under this page (audit 2026-12-03 L21)
        .toast(message: toastMessage, style: toastStyle)
        .navigationTitle("Storage")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var nextcloudStoragePage: some View {
        NextcloudSettingsView()
            .navigationTitle("Nextcloud")
            .navigationBarTitleDisplayMode(.inline)
    }

    private var chatHistorySection: some View {
        Section("Chat History") {
            Button {
                Task {
                    await exportChatHistoryArchive()
                }
            } label: {
                HStack {
                    Label("Export Chat History", systemImage: "square.and.arrow.up")
                    Spacer()
                    if isPreparingChatHistoryExport {
                        ProgressView()
                    }
                }
            }
            .disabled(isPreparingChatHistoryExport || restoreCoordinator.isRunning)

            Button {
                showChatHistoryImporter = true
            } label: {
                HStack {
                    Label("Import Chat History", systemImage: "square.and.arrow.down")
                    Spacer()
                    if restoreCoordinator.isRunning {
                        ProgressView()
                    }
                }
            }
            .disabled(isPreparingChatHistoryExport || restoreCoordinator.isRunning)
        }
    }

    /// Who this account is and what protects it: its name, its backup (the seed phrase behind the
    /// biometric gate when enabled, and the card), the biometric switches, and Delete Account.
    private var accountPage: some View {
        Form {
            AccountNameSection()
            // Holding Profile on the dock does it from anywhere; where there's no dock to hold (iPad, Mac) this is
            // the way (audit 2026-12-03 M11).
            Section {
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { AccountMenuState.shared.isPresented = true }
                } label: {
                    Label {
                        Text("Switch Account").foregroundColor(.primary)
                    } icon: {
                        Image(systemName: "person.2").foregroundColor(.accentColor)
                    }
                }
            }
            if backupStatus.isPending(walletManager.currentWallet?.publicAddress) {
                Section {
                    Button {
                        AccountBackupView.unlock { showAccountBackup = true }
                    } label: {
                        Label {
                            Text("Complete Your Backup")
                                .foregroundColor(.primary)
                        } icon: {
                            Image(systemName: "exclamationmark.shield.fill")
                                .foregroundColor(.orange)
                        }
                    }
                }
            }
            Section("Back Up Account") {
                Button {
                    unlockSeedPhrase { showSeedPhrase = true }
                } label: {
                    Label {
                        Text("View 12 or 24 Words")
                            .foregroundColor(.primary)
                    } icon: {
                        Image(systemName: "key")
                            .foregroundColor(.accentColor)
                    }
                }
                #if KACHAT_NFC && canImport(CoreNFC) && !targetEnvironment(macCatalyst) // NFC is out of 5.5.1 (owner, 2026-12-15, App Review 2.1)
                // Without a passphrase, nothing would protect the seed if someone got past the PIN.
                if NFCCard.isAvailable && accountHasPassphrase {
                    Button {
                        unlockSeedPhrase { showNFCCardBackup = true }
                    } label: {
                        Label {
                            Text("Back Up to NFC Card")
                                .foregroundColor(.primary)
                        } icon: {
                            Image(systemName: "wave.3.right")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
                #endif
            }
            // to watch this account in another wallet (owner, 2026-12-15)
            Section {
                Button {
                    unlockSeedPhrase(reason: "Unlock to view your extended public key") { showAccountKpub = true }
                } label: {
                    Label {
                        Text("Extended Public Key")
                            .foregroundColor(.primary)
                    } icon: {
                        Image(systemName: "eye")
                            .foregroundColor(.accentColor)
                    }
                }
                .sheet(isPresented: $showAccountKpub) {
                    AccountKpubView()
                }
            }
            // quantum-safe private chats: where this account stands, how it works (QuantumSafeViews.swift)
            if !WalletOnly.isOn {
                Section {
                    NavigationLink {
                        QuantumSafeChatsView()
                    } label: {
                        Label {
                            Text("Quantum-Safe Chats")
                                .foregroundColor(.primary)
                        } icon: {
                            Image(systemName: "lock.shield")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }
            SecuritySection()
            deleteAccountSection
        }
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Last on Account, apart from the rest. Never blocked by a missing backup, only warned about.
    private var deleteAccountSection: some View {
        Section {
            Button(role: .destructive) {
                showDeleteAccountConfirmation = true
            } label: {
                Label {
                    Text("Delete Account")
                        .foregroundColor(.red)
                } icon: {
                    Image(systemName: "trash")
                        .foregroundColor(.red)
                }
            }
            // a route elsewhere closes these (audit 2026-12-08-5 L13)
            .closesOnRoute { showDeleteAccountConfirmation = false; showSeedPhraseOverDeleteWarning = false; showBackupOverDeleteWarning = false; showResyncChatPicker = false }
            .sheet(isPresented: $showDeleteAccountConfirmation) {
                DeleteAccountSheet(
                    confirmSubtitle: "Removes this account and its data from this device.",
                    onViewSeedPhrase: { unlockSeedPhrase { showSeedPhraseOverDeleteWarning = true } },
                    notBackedUp: backupStatus.isPending(walletManager.currentWallet?.publicAddress),
                    onBackUp: { AccountBackupView.unlock { showBackupOverDeleteWarning = true } },
                    accountAddress: walletManager.currentWallet?.publicAddress
                ) {
                    DeviceAuth.authenticate(reason: AppLocalization.string("Confirm deleting this account")) {
                        Task { await walletManager.deleteCurrentAccount() }
                    }
                }
                .sheet(isPresented: $showSeedPhraseOverDeleteWarning) {
                    SeedPhraseView()
                }
                .sheet(isPresented: $showBackupOverDeleteWarning) {
                    AccountBackupView()
                }
            }
        }
    }

    /// Settings' wipe-and-resync row. Tapping only opens the panel that asks (`storagePage`'s
    /// `panelQuestion`); nothing is wiped until a choice there.
    private var wipeAndResyncRow: some View {
        Button {
            showWipeIncomingConfirmation = true
        } label: {
            Label {
                Text("Wipe and re-sync incoming messages")
                    .foregroundColor(.primary)
            } icon: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundColor(.accentColor)
            }
        }
        .disabled(resyncCoordinator.isRunning)
        .sheet(isPresented: $showResyncChatPicker, onDismiss: {
            if let selection = pendingResyncSelection {
                pendingResyncSelection = nil
                IncomingResyncCoordinator.shared.start(scope: .contacts(selection))
            }
        }) {
            ResyncChatPickerView { addresses in
                pendingResyncSelection = addresses
            }
        }
    }


    private var balanceToolbarView: some View {
        FundOrBalance(balanceSompi: walletManager.currentWallet?.balanceSompi) { copyableBalance }
    }

    private var copyableBalance: some View {
        let sompi = walletManager.currentWallet?.balanceSompi
        let exact = sompi.map { KaspaUnit.plain($0) } ?? "--"
        // Kaspa logo + bold, matching the balance style on every other screen's top bar.
        return HStack(spacing: 6) {
            Image("KaspaLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 15, height: 15)
            Text(verbatim: "\(exact) \(KaspaUnit.symbol)")
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .foregroundColor(.secondary)
        }
        // a tap copies the Chatting Address (FundOrBalance), wherever the balance shows (owner, 2026-12-14)
    }

    /// The seed phrase, behind the biometric gate when enabled.
    private func unlockSeedPhrase(reason: String = "Unlock to view your 12 or 24 words", _ show: @escaping () -> Void) {
        if settingsViewModel.settings.biometricSeedPhraseEnabled {
            DeviceAuth.authenticate(reason: reason, onSuccess: show)
        } else {
            show()
        }
    }

    private func refreshMessageStoreSize() {
        let bytes = MessageStore.shared.currentStoreSizeBytes()
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        messageStoreSize = formatter.string(fromByteCount: bytes)
    }

    /// The re-sync question's choices. Three outcomes rather than a yes/no, each saying what it
    /// actually does; a tap outside is Cancel.
    private var resyncChoices: [FloatingActionMenu.Item] {
        [
            .init(title: "Yes, All Chats",
                  hint: "Removes every incoming message locally, then re-syncs them from the blockchain. Sent messages and account info are kept.",
                  icon: "arrow.triangle.2.circlepath", showsHint: true) {
                IncomingResyncCoordinator.shared.start(scope: .all)
            },
            .init(title: "Select Chats...",
                  hint: "Pick which chats to wipe and re-sync. Everything else is left alone.",
                  icon: "checklist", showsHint: true) {
                showResyncChatPicker = true
            },
            .init(title: "Cancel", hint: "Leave your messages as they are.", icon: "xmark", showsHint: true),
        ]
    }

    private func exportChatHistoryArchive() async {
        if isPreparingChatHistoryExport { return }
        isPreparingChatHistoryExport = true
        defer { isPreparingChatHistoryExport = false }

        do {
            let fileURL = try await ChatService.shared.exportChatHistoryArchive()
            chatHistoryArchiveURL = fileURL
            showChatHistoryShareSheet = true
        } catch {
            AppLog.log("[Settings] Failed to export chat history: %@", error.localizedDescription)
            showToast(UserFacingError.message(for: error), style: .error)
        }
    }

    /// Reads the picked archive, then hands it to `BackupRestoreCoordinator`, which runs the
    /// import behind the blocking progress modal (result messaging happens there, not in toasts).
    private func importChatHistoryArchive(result: Result<URL, Error>) async {
        switch result {
        case .failure(let error):
            showToast(String(format: AppLocalization.string("Failed to open archive: %@"), UserFacingError.message(for: error)), style: .error)
        case .success(let fileURL):
            guard !restoreCoordinator.isRunning else { return }

            do {
                // read off the main thread, the file's access held until the read is done (audit 2026-12-10 L6)
                let data = try await Task.detached(priority: .userInitiated) { () throws -> Data in
                    let accessed = fileURL.startAccessingSecurityScopedResource()
                    defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
                    return try Data(contentsOf: fileURL)
                }.value
                guard !restoreCoordinator.isRunning else { return }
                restoreCoordinator.startLocalRestore(data: data)
            } catch {
                AppLog.log("[Settings] Failed to read chat history archive: %@", error.localizedDescription)
                showToast(String(format: AppLocalization.string("Failed to open archive: %@"), UserFacingError.message(for: error)), style: .error)
            }
        }
    }


    private func showToast(_ message: String, style: ToastStyle = .success) {
        let token = UUID()
        toastToken = token
        toastStyle = style
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }

}

// MARK: - Account name

/// Your own label for this account, on this device. Saved with Done and when you leave the screen.
private struct AccountNameSection: View {
    @EnvironmentObject private var walletManager: WalletManager
    @State private var name = ""
    /// The account this page was opened for, and its name then. A save goes to that account only, and only when the
    /// name was changed here: the page closing after a switch wrote this account's name onto the next one (owner,
    /// 2026-12-12).
    @State private var accountAddress: String?
    @State private var openedWith = ""

    var body: some View {
        Section("Account Name") {
            TextField("Account name", text: $name)
                .submitLabel(.done)
                .onSubmit(save)
                .onAppear {
                    let wallet = walletManager.currentWallet
                    accountAddress = wallet?.publicAddress
                    openedWith = wallet?.alias ?? ""
                    name = openedWith
                }
                .onDisappear(perform: save)
        }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let accountAddress, !trimmed.isEmpty, trimmed != openedWith.trimmingCharacters(in: .whitespacesAndNewlines),
              let account = walletManager.savedAccounts.first(where: { $0.publicAddress == accountAddress })
        else { return }
        walletManager.renameSavedAccount(account, to: trimmed)
        openedWith = trimmed
    }
}

// MARK: - About

/// Settings > Help & About: the guides, then About.
private struct HelpAndAboutPage: View {
    let onWelcomeGuide: () -> Void

    var body: some View {
        Form {
            HelpGuidesSection(onWelcomeGuide: onWelcomeGuide)
            AboutSection()
        }
        .navigationTitle("Help & About")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// This account's created date, then the app's version, links and licenses.
private struct AboutSection: View {
    @EnvironmentObject private var walletManager: WalletManager

    @State private var showOpenSourceLicenses = false

    private static let websiteURL = URL(string: "https://home.kachat.app")!
    private static let privacyPolicyURL = URL(string: "https://home.kachat.app/privacy/")!
    private static let supportEmailURL = URL(string: "mailto:kaspasilver@gmail.com")!

    var body: some View {
            Section("About") {
                if let wallet = walletManager.currentWallet {
                    HStack {
                        Text("Created")
                        Spacer()
                        Text(SharedFormatting.mediumDateShortTime.string(from: wallet.createdAt))
                            .foregroundColor(.secondary)
                    }
                }
                HStack {
                    Text("Version")
                    Spacer()
                    Text(AppVersion.display)
                        .foregroundColor(.secondary)
                }
                Link(destination: Self.websiteURL) {
                    HStack {
                        Text("Website")
                            .foregroundColor(.primary)
                        Spacer()
                        Text(verbatim: "home.kachat.app")
                            .foregroundColor(.secondary)
                    }
                }
                Link(destination: Self.supportEmailURL) {
                    HStack {
                        Text("Support Email")
                            .foregroundColor(.primary)
                        Spacer()
                        Text(verbatim: "kaspasilver@gmail.com")
                            .foregroundColor(.secondary)
                    }
                }
                NavigationLink {
                    TermsOfUseView()
                } label: {
                    Text("Terms of Use")
                        .foregroundColor(.primary)
                }
                Link(destination: Self.privacyPolicyURL) {
                    HStack {
                        Text("Privacy Policy")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)
                    }
                }
                Button {
                    showOpenSourceLicenses = true
                } label: {
                    HStack {
                        Text("Open Source Licenses")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)
                    }
                }
                .sheet(isPresented: $showOpenSourceLicenses) {
                    OpenSourceLicensesView()
                }
                .closesOnRoute { showOpenSourceLicenses = false } // (audit 2026-12-10-2 M6)
            }
    }
}

// MARK: - Shared category row (SettingsView + AppSettingsView)

/// The standard Settings category row: icon + title behind a NavigationLink. File-scope so the
/// in-account SettingsView and the accounts-screen AppSettingsView render identical rows.
fileprivate func settingsCategoryRow<Destination: View>(
    _ title: LocalizedStringKey,
    icon: String,
    tint: Color,
    @ViewBuilder destination: @escaping () -> Destination
) -> some View {
    NavigationLink {
        destination()
    } label: {
        Label {
            Text(title)
                .foregroundColor(tint == .red ? .red : .primary)
        } icon: {
            Image(systemName: icon)
                .foregroundColor(tint)
        }
    }
}

// MARK: - App-wide settings pages (shared by SettingsView and AppSettingsView)
//
// These pages carry the app-wide settings tier - everything here applies to the whole install
// regardless of which account is active, which is why the accounts-list screen's App Settings
// (see AppSettingsView) can host the SAME views without a wallet loaded. The in-account
// SettingsView embeds them unchanged, so there's exactly one source of truth per page.

/// The biometric switches, on Settings > Account. All fields live in the global AppSettings blob -
/// nothing here needs an active account, so it is reachable from the accounts list too
/// (`SecuritySettingsPage`).
struct SecuritySection: View {
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    @ObservedObject private var walletManager = WalletManager.shared

    /// A biometric lock that could be switched off without passing the lock is not a lock -
    /// anyone holding an unlocked phone could have turned all three off and then read the seed
    /// phrase. So the switch itself is gated, in BOTH directions: turning one on is a claim
    /// about who is holding the device too.
    ///
    /// The Toggle is driven off a proxy binding rather than the setting: the write only happens
    /// after authentication succeeds, so a failed or cancelled prompt leaves the switch exactly
    /// where it was instead of flipping and flipping back.
    private func biometricToggle(_ title: LocalizedStringKey, reason: String, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: Binding(
            get: { isOn.wrappedValue },
            set: { requested in
                guard requested != isOn.wrappedValue else { return }
                DeviceAuth.authenticate(reason: reason) {
                    isOn.wrappedValue = requested
                    settingsViewModel.saveSettings()
                } onFailure: {
                    // Nothing to undo - the setting was never written.
                    Haptics.impact(.medium)
                }
            }
        ))
    }

    var body: some View {
            Section("Security") {
                biometricToggle(
                    "Biometrics for 12 or 24 Words",
                    reason: "Unlock to change the 12 or 24 words biometric lock",
                    isOn: $settingsViewModel.settings.biometricSeedPhraseEnabled
                )
                biometricToggle(
                    "Biometrics for Account Login",
                    reason: "Unlock to change the account login biometric lock",
                    isOn: $settingsViewModel.settings.biometricAccountLoginEnabled
                )
                biometricToggle(
                    "Biometrics for Address Private Keys",
                    reason: "Unlock to change the private key biometric lock",
                    isOn: $settingsViewModel.settings.biometricSpendingKeyEnabled
                )
            }
    }
}

/// The switches on a page of their own, for the accounts list's App Settings.
struct SecuritySettingsPage: View {
    var body: some View {
        Form { SecuritySection() }
            .navigationTitle("Security")
            .navigationBarTitleDisplayMode(.inline)
    }
}

/// The app-wide customization pickers (Theme / Language / Currency) as loose rows,
/// so each host wraps them in its own Section: SettingsView's Customization page adds its own
/// rows after them; AppSettingsView shows them alone.
struct AppWideCustomizationPickers: View {
    @EnvironmentObject var settingsViewModel: SettingsViewModel

    var body: some View {
        Group {
            // System, Light or Dark (owner, 2026-12-10: back after K was dark only from 2026-12-03)
            Picker("Theme", selection: $settingsViewModel.settings.appearance) {
                ForEach(AppAppearance.allCases, id: \.self) { option in
                    Text(LocalizedStringKey(option.displayName)).tag(option)
                }
            }
            .onChange(of: settingsViewModel.settings.appearance) { _ in
                settingsViewModel.saveSettings()
            }

            Picker("Language", selection: $settingsViewModel.settings.language) {
                ForEach(AppLanguage.allCases, id: \.self) { option in
                    Text(option.displayName).tag(option)
                }
            }
            .onChange(of: settingsViewModel.settings.language) { newValue in
                settingsViewModel.saveSettings()
                settingsViewModel.applyLanguagePreference(newValue)
            }

            Picker("Currency", selection: $settingsViewModel.settings.currency) {
                ForEach(AppCurrency.allCases, id: \.self) { option in
                    Text(option.displayName).tag(option)
                }
            }
            .onChange(of: settingsViewModel.settings.currency) { _ in
                settingsViewModel.saveSettings()
            }
        }
    }
}

/// Settings > Advanced: the endpoints (indexers, node, REST), the explorer, Testnet and Diagnostics -
/// all global AppSettings fields, safe with no active account.
struct AdvancedSettingsPage: View {
    @EnvironmentObject var settingsViewModel: SettingsViewModel

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    ConnectionSettingsView()
                } label: {
                    Label("Connection Settings", systemImage: "network")
                }
                NavigationLink {
                    KaspaExplorerSettingsView()
                } label: {
                    HStack {
                        Label("Kaspa Explorer", systemImage: "safari")
                        Spacer()
                        Text(settingsViewModel.settings.kaspaExplorer.displayName)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                settingsCategoryRow("Diagnostics", icon: "stethoscope", tint: .accentColor) {
                    DiagnosticsSettingsPage()
                }
            }

            Section {
                // Mainnet <-> testnet (no footer). The choice applies at the next launch, all at once
                // (`PendingNetworkSwitch`); each network keeps its own connection settings
                // (`AppSettings.switchNetwork(to:)`), so after the restart Connection Settings above
                // shows that network's values.
                Toggle(isOn: Binding(
                    get: { settingsViewModel.selectedNetworkType == .testnet },
                    set: { on in
                        settingsViewModel.switchNetwork(to: on ? .testnet : .mainnet)
                        Haptics.success()
                    }
                )) {
                    Label("Testnet", systemImage: "testtube.2")
                }
                .tint(.orange)

                if settingsViewModel.selectedNetworkType != settingsViewModel.launchNetworkType {
                    Label {
                        Text(settingsViewModel.selectedNetworkType == .testnet
                             ? LocalizedStringKey("Close K completely and open it again to finish switching to Testnet.")
                             : LocalizedStringKey("Close K completely and open it again to finish switching back to Mainnet."))
                    } icon: {
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .foregroundColor(.orange)
                    }
                    .font(.subheadline)
                }
            }
        }
        .navigationTitle("Advanced Settings")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Diagnostics export, self-contained (own progress/share-sheet/toast state) so it can be
/// hosted from both the in-account Settings and the accounts-screen App Settings. Works with
/// no active account: everything it collects comes from singletons that degrade gracefully
/// (empty conversation list, MessageStore reports zeros when no store is loaded).
struct DiagnosticsSettingsPage: View {
    @State private var isPreparingDiagnostics = false
    @State private var diagnosticsArchiveURL: URL?
    @State private var showDiagnosticsShareSheet = false
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var toastStyle: ToastStyle = .success
    @State private var verboseAPILogging = AppSettings.load().verboseAPILogging

    var body: some View {
        Form {
            Section("Diagnostics") {
                Button {
                    Task {
                        await exportDiagnosticsArchive()
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Image(systemName: "ladybug.fill")
                                .font(.title3)
                                .foregroundColor(.accentColor)
                            Text("Export Diagnostics Archive")
                                .font(.body.weight(.medium))
                                .foregroundColor(.accentColor)
                            Spacer()
                            if isPreparingDiagnostics {
                                ProgressView()
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .disabled(isPreparingDiagnostics)
            }
            Section {
                Toggle("Verbose API Logging", isOn: $verboseAPILogging)
                    .onChange(of: verboseAPILogging) { newValue in
                        var settings = AppSettings.load()
                        guard settings.verboseAPILogging != newValue else { return }
                        settings.verboseAPILogging = newValue
                        AppSettings.save(settings)
                        // AppSettings.save posts .settingsDidChange WITH the settings object,
                        // which the app's long-lived SettingsViewModel deliberately ignores
                        // (it assumes object-bearing posts came from its own saveSettings).
                        // Follow up with a nil-object post - the account-switch signal - so
                        // that instance reloads from disk and its next save can't stomp this
                        // flag with a stale in-memory copy.
                        NotificationCenter.default.post(name: .settingsDidChange, object: nil)
                    }
            }
        }
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .toast(message: toastMessage, style: toastStyle)
        .sheet(isPresented: $showDiagnosticsShareSheet, onDismiss: removeDiagnosticsFiles) {
            if let diagnosticsArchiveURL {
                DiagnosticsShareSheet(fileURL: diagnosticsArchiveURL)
            }
        }
        .closesOnRoute { showDiagnosticsShareSheet = false } // (audit 2026-12-10-2 M6)
    }

    private func exportDiagnosticsArchive() async {
        if isPreparingDiagnostics { return }
        isPreparingDiagnostics = true
        defer { isPreparingDiagnostics = false }

        let archive = await buildDiagnosticsArchive()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let folderName = "K-diagnostics-\(timestamp)"
        let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(folderName).zip")

        do {
            let logs = await collectAppLogs()
            // encoded and zipped off the main thread, straight into the zip: nothing else is written (audit 2026-12-10 L6)
            try await Task.detached(priority: .userInitiated) {
                if FileManager.default.fileExists(atPath: zipURL.path) {
                    try FileManager.default.removeItem(at: zipURL)
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(archive)
                let logData = logs.data(using: .utf8, allowLossyConversion: true) ?? Data()
                // The log across launches and the crash reports: app.log is this run only.
                let kept = CrashCapture.exportFiles()
                let zipFiles = [
                    SimpleZipWriter.FileEntry(name: "diagnostics.json", data: data),
                    SimpleZipWriter.FileEntry(name: "app.log", data: logData)
                ] + kept.map { SimpleZipWriter.FileEntry(name: $0.name, data: $0.data) }
                try SimpleZipWriter.createZip(at: zipURL, files: zipFiles)
            }.value
            diagnosticsArchiveURL = zipURL
            showDiagnosticsShareSheet = true
        } catch {
            AppLog.log("[Settings] Failed to export diagnostics: %@", error.localizedDescription)
            try? FileManager.default.removeItem(at: zipURL)
            showToast("Failed to export diagnostics.", style: .error)
        }
    }

    /// The export holds the app logs and device details, so it lasts only as long as the share
    /// sheet that needs it. `CacheManager.sweepStaleTempFiles` catches one left by a kill.
    private func removeDiagnosticsFiles() {
        guard let zipURL = diagnosticsArchiveURL else { return }
        diagnosticsArchiveURL = nil
        try? FileManager.default.removeItem(at: zipURL)
        try? FileManager.default.removeItem(at: zipURL.deletingPathExtension())
    }

    private func buildDiagnosticsArchive() async -> DiagnosticsArchive {
        let settings = AppSettings.load()
        let nodePoolRecords = await NodePoolService.shared.allNodeRecords()
        let nodeStateCounts = await NodePoolService.shared.nodeStateCounts()
        let totalUnread = ChatService.shared.conversations.reduce(0) { $0 + max(0, $1.unreadCount) }
        let sharedUnread = SharedDataManager.getUnreadCount()
        let messageStoreBytes = MessageStore.shared.currentStoreSizeBytes()
        let storeDiagnostics = await MessageStore.shared.currentStoreDiagnostics()

        let appInfo = DiagnosticsArchive.AppInfo(
            bundleId: Bundle.main.bundleIdentifier ?? "unknown",
            version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        )

        let deviceInfo = DiagnosticsArchive.DeviceInfo(
            // The model, not the person's own name for the phone: this file gets mailed to support.
            name: UIDevice.current.model,
            model: UIDevice.current.model,
            systemName: UIDevice.current.systemName,
            systemVersion: UIDevice.current.systemVersion
        )

        let nodePoolSummary = DiagnosticsArchive.NodePoolSummary(
            counts: nodeStateCounts.mapValues { $0 },
            totalRecords: nodePoolRecords.count
        )

        let lastPayloadLenValue = SharedDataManager.sharedDefaultsValue(forKey: "last_push_payload_len")
        let lastPayloadLen = (lastPayloadLenValue as? Int) ?? (lastPayloadLenValue as? NSNumber)?.intValue

        let lastTsValue = SharedDataManager.sharedDefaultsValue(forKey: "last_push_ts")
        let lastTimestamp = (lastTsValue as? Int64) ?? (lastTsValue as? NSNumber)?.int64Value

        let pushDebug = DiagnosticsArchive.PushDebug(
            lastPayload: SharedDataManager.sharedDefaultsValue(forKey: "last_push_payload") as? String,
            lastPayloadLength: lastPayloadLen,
            lastType: SharedDataManager.sharedDefaultsValue(forKey: "last_push_type") as? String,
            lastSender: SharedDataManager.sharedDefaultsValue(forKey: "last_push_sender") as? String,
            lastTxId: SharedDataManager.sharedDefaultsValue(forKey: "last_push_tx_id") as? String,
            lastTimestamp: lastTimestamp,
            lastDecryptStatus: SharedDataManager.sharedDefaultsValue(forKey: "last_push_decrypt_status") as? String
        )

        return DiagnosticsArchive(
            generatedAt: Date(),
            app: appInfo,
            device: deviceInfo,
            settings: settings,
            unreadCount: totalUnread,
            sharedUnreadCount: sharedUnread,
            messageStoreBytes: messageStoreBytes,
            messageStoreDiagnostics: DiagnosticsArchive.MessageStoreDiagnostics(
                totalMessages: storeDiagnostics.totalMessages,
                distinctTxIds: storeDiagnostics.distinctTxIds,
                placeholderCount: storeDiagnostics.placeholderCount,
                outgoingCount: storeDiagnostics.outgoingCount,
                incomingCount: storeDiagnostics.incomingCount
            ),
            nodePool: nodePoolSummary,
            nodePoolRecords: nodePoolRecords,
            pushDebug: pushDebug
        )
    }

    private func collectAppLogs() async -> String {
        if #available(iOS 15.0, macOS 12.0, *) {
            do {
                let store = try OSLogStore(scope: .currentProcessIdentifier)
                let start = store.position(date: Date().addingTimeInterval(-24 * 60 * 60))
                let entries = try store.getEntries(at: start)
                var lines: [String] = []
                lines.reserveCapacity(5000)
                let formatter = ISO8601DateFormatter()
                let bundleId = Bundle.main.bundleIdentifier ?? "com.kachat.app"
                var count = 0
                for case let entry as OSLogEntryLog in entries {
                    let subsystem = entry.subsystem
                    let category = entry.category
                    let message = entry.composedMessage
                    let lower = message.lowercased()
                    let isAppLog = subsystem.isEmpty || subsystem == bundleId || subsystem.hasPrefix("com.kachat")
                    let isErrorLog = lower.contains("error") || lower.contains("fail")
                    guard isAppLog || isErrorLog else { continue }

                    let date = formatter.string(from: entry.date)
                    let line = "\(date) [\(String(describing: entry.level))] \(subsystem) \(category): \(message)"
                    lines.append(line)
                    count += 1
                    if count >= 5000 { break }
                }
                return lines.joined(separator: "\n")
            } catch {
                return "Failed to export logs: \(error.localizedDescription)"
            }
        }
        return "Log export not supported on this OS version."
    }

    private func showToast(_ message: String, style: ToastStyle = .success) {
        let token = UUID()
        toastToken = token
        toastStyle = style
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }
}

// MARK: - App Settings (accounts-list cog)

/// The app-wide settings tier, reachable from the accounts list's gear button when no account
/// is active. Contains ONLY settings that apply to the entire install: Customization
/// (Appearance/Language/Currency), Security (the biometric toggles), and Advanced. Everything account-specific (dock, chats, contacts, storage, chat history,
/// notifications, danger zone) intentionally lives only in the in-account SettingsView.
struct AppSettingsView: View {
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                settingsCategoryRow("Appearance", icon: "paintbrush.pointed", tint: .accentColor) {
                    appCustomizationPage
                }
                settingsCategoryRow("Security", icon: "lock.shield", tint: .accentColor) {
                    SecuritySettingsPage()
                }
                settingsCategoryRow("Advanced Settings", icon: "gearshape.2", tint: .accentColor) {
                    AdvancedSettingsPage()
                }
            }
            .navigationTitle("App Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    private var appCustomizationPage: some View {
        Form {
            Section {
                AppWideCustomizationPickers()
            }
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Lets the user customize the 6 emojis shown in the double-tap quick-reaction bar
/// (`QuickReactionBarView`/Android's `QuickReactionBar`) - defaults to
/// `AppSettings.defaultQuickReactionEmojis` until changed here.
struct QuickReactionEmojisSettingsView: View {
    @ObservedObject var settingsViewModel: SettingsViewModel
    @State private var editingSlotIndex: Int?

    private var emojis: [String] {
        settingsViewModel.settings.effectiveQuickReactionEmojis
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    ForEach(emojis.indices, id: \.self) { index in
                        Button {
                            editingSlotIndex = index
                        } label: {
                            Text(emojis[index])
                                .font(.scaled(size: 30))
                                .frame(width: 44, height: 44)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color(.systemGray5))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }

            Section {
                Button("Reset to Default", role: .destructive) {
                    settingsViewModel.settings.quickReactionEmojis = AppSettings.defaultQuickReactionEmojis
                    settingsViewModel.saveSettings()
                }
            }
        }
        .navigationTitle("Quick Reactions")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: Binding(
            get: { editingSlotIndex.map { QuickReactionSlotSelection(index: $0) } },
            set: { if $0 == nil { editingSlotIndex = nil } }
        )) { selection in
            NavigationStack {
                DesktopEmojiPickerView { emoji in
                    var updated = emojis
                    updated[selection.index] = emoji
                    settingsViewModel.settings.quickReactionEmojis = updated
                    settingsViewModel.saveSettings()
                    editingSlotIndex = nil
                }
                .padding()
                .navigationTitle("Choose Emoji")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { editingSlotIndex = nil }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .closesOnRoute { editingSlotIndex = nil } // (audit 2026-12-10-2 M6)
    }
}

private struct QuickReactionSlotSelection: Identifiable {
    let index: Int
    var id: Int { index }
}

/// Settings > Notifications, the Posts section: per-event-type gates for KaPosts pings, mapped from
/// the K notifications API's action kinds (see AppSettings.shouldNotifyKaPostsAction).
/// Disabled types are silently skipped - never queued for later (from KaPost, 2026-11-21).
struct PostsNotificationSection: View {
    @EnvironmentObject var settingsViewModel: SettingsViewModel

    var body: some View {
            Section("Posts") {
                Toggle("Likes", isOn: $settingsViewModel.settings.kaPostsNotifyLikes)
                    .onChange(of: settingsViewModel.settings.kaPostsNotifyLikes) { _ in
                        settingsViewModel.saveSettings()
                        // The server reads them from the registration (PUSH_EXTENSIONS.md §3),
                        // and the push extension skips a switched-off kind too (App Group copy).
                        Task { await PushNotificationManager.shared.forceReregister(reason: "kaposts notification kinds changed") }
                    }
                Toggle("Reposts", isOn: $settingsViewModel.settings.kaPostsNotifyReposts)
                    .onChange(of: settingsViewModel.settings.kaPostsNotifyReposts) { _ in
                        settingsViewModel.saveSettings()
                        // The server reads them from the registration (PUSH_EXTENSIONS.md §3),
                        // and the push extension skips a switched-off kind too (App Group copy).
                        Task { await PushNotificationManager.shared.forceReregister(reason: "kaposts notification kinds changed") }
                    }
                Toggle("Follows", isOn: $settingsViewModel.settings.kaPostsNotifyFollows)
                    .onChange(of: settingsViewModel.settings.kaPostsNotifyFollows) { _ in
                        settingsViewModel.saveSettings()
                        // The server reads them from the registration (PUSH_EXTENSIONS.md §3),
                        // and the push extension skips a switched-off kind too (App Group copy).
                        Task { await PushNotificationManager.shared.forceReregister(reason: "kaposts notification kinds changed") }
                    }
                Toggle("Dislikes", isOn: $settingsViewModel.settings.kaPostsNotifyDislikes)
                    .onChange(of: settingsViewModel.settings.kaPostsNotifyDislikes) { _ in
                        settingsViewModel.saveSettings()
                        // The server reads them from the registration (PUSH_EXTENSIONS.md §3),
                        // and the push extension skips a switched-off kind too (App Group copy).
                        Task { await PushNotificationManager.shared.forceReregister(reason: "kaposts notification kinds changed") }
                    }
                Toggle("Comments", isOn: $settingsViewModel.settings.kaPostsNotifyComments)
                    .onChange(of: settingsViewModel.settings.kaPostsNotifyComments) { _ in
                        settingsViewModel.saveSettings()
                        // The server reads them from the registration (PUSH_EXTENSIONS.md §3),
                        // and the push extension skips a switched-off kind too (App Group copy).
                        Task { await PushNotificationManager.shared.forceReregister(reason: "kaposts notification kinds changed") }
                    }
                Toggle("Mentions", isOn: $settingsViewModel.settings.kaPostsNotifyMentions)
                    .onChange(of: settingsViewModel.settings.kaPostsNotifyMentions) { _ in
                        settingsViewModel.saveSettings()
                        // Sent with the other kinds (`kaposts_notify_mentions`, sent since the
                        // 2026-11-24 notifications audit), so the push service skips them too.
                        Task { await PushNotificationManager.shared.forceReregister(reason: "kaposts notification kinds changed") }
                    }
            }
    }
}

/// Settings > Notifications, all on one page (owner, 2026-12-02; a page each for Chats, Wallet and
/// Posts before): the master switch, sound and vibration, the wallet's, and the kinds of Posts activity.
/// Chats, groups and public chats are switched on their own screens.
struct NotificationsHubPage: View {
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    @EnvironmentObject var pushManager: PushNotificationManager

    @State private var isEnablingPush = false
    @State private var notificationPermissionDenied = false
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var toastStyle: ToastStyle = .success

    private var pushEnabled: Bool {
        settingsViewModel.settings.notificationMode == .remotePush
    }

    var body: some View {
        Form {
            // The master switch, at the top of the screen it governs. It used to live inside
            // Chats, which read as a chats-only setting - it is not: push carries wallet
            // activity and group mentions too, so it belongs above the
            // per-feature pages rather than inside one of them.
            //
            // A toggle rather than the old Mode picker of two cases, and the registration
            // Status / Watching rows are gone with it. Those answered "is the plumbing
            // connected", which is a question for a diagnostics screen; here the only question
            // is whether you want push at all, and a picker with exactly two options was a
            // switch wearing a menu.
            Section {
                Toggle(isOn: Binding(
                    get: { pushEnabled },
                    set: { handleNotificationModeChange(to: $0 ? .remotePush : .disabled) }
                )) {
                    HStack(spacing: 8) {
                        Text("Push Notifications")
                        if isEnablingPush {
                            ProgressView().scaleEffect(0.8)
                        }
                    }
                }
                .disabled(isEnablingPush)
            }

            SoundNotificationSection()
            WalletNotificationSection()
            // Posts' kinds; public chats keep their own bells, in each room.
            if KaPostsFeature.isEnabled { PostsNotificationSection() }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .toast(message: toastMessage, style: toastStyle)
        // the app's panel, never a system alert (audit 2026-12-10-6 UI4)
        .panelQuestion("Notifications Disabled", note: "To receive notifications, please enable them in Settings.",
                       isPresented: $notificationPermissionDenied, choices: [
                           .init(title: "Open Settings", icon: "gearshape") {
                               if let url = URL(string: UIApplication.openSettingsURLString) {
                                   UIApplication.shared.open(url)
                               }
                           },
                           .init(title: "Cancel", icon: "xmark"),
                       ])
    }

    private func handleNotificationModeChange(to newMode: NotificationMode) {
        let previousMode = settingsViewModel.settings.notificationMode
        guard newMode != previousMode else { return }

        switch newMode {
        case .disabled:
            if previousMode == .remotePush {
                disablePushNotifications()
            }
            settingsViewModel.settings.notificationMode = .disabled
            settingsViewModel.saveSettings()
        case .remotePush:
            settingsViewModel.settings.notificationMode = .remotePush
            settingsViewModel.saveSettings()
            ChatService.shared.stopPollingTimerOnly()
            BackgroundTaskManager.shared.cancelBackgroundFetch()
            enablePushNotifications(previousMode: previousMode)
        }
        // .kachat reminders are local notifications: off removes them, on schedules them again.
        KachatNameReminders.notificationSettingsChanged()
    }

    private func enablePushNotifications(previousMode: NotificationMode) {
        isEnablingPush = true
        Task {
            do {
                try await pushManager.requestPermissionAndRegisterAndWaitForIndexer()
                settingsViewModel.settings.notificationMode = .remotePush
                settingsViewModel.saveSettings()
            } catch {
                AppLog.log("[Settings] Failed to enable push: %@", error.localizedDescription)
                settingsViewModel.settings.notificationMode = previousMode
                settingsViewModel.saveSettings()
                KachatNameReminders.notificationSettingsChanged()
                if case PushError.permissionDenied = error {
                    notificationPermissionDenied = true
                }
                showToast("Push subscription failed.", style: .error)
            }
            isEnablingPush = false
        }
    }

    private func disablePushNotifications() {
        Task {
            await pushManager.unregister()
            settingsViewModel.saveSettings()
        }
    }

    private func showToast(_ message: String, style: ToastStyle = .success) {
        let token = UUID()
        toastToken = token
        toastStyle = style
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }
}

/// Settings > Notifications, the Wallet section: the own-address receive-activity toggle (see
/// AddressActivityNotifier), and this account's switch for its spending addresses' receives
/// (moved here from Manage Addresses, owner's call 2026-11-20).
struct WalletNotificationSection: View {
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    @ObservedObject private var activityNotifier = AddressActivityNotifier.shared

    var body: some View {
            Section("Wallet") {
                Toggle("Address Activity", isOn: $settingsViewModel.settings.addressActivityNotificationsEnabled)
                    .onChange(of: settingsViewModel.settings.addressActivityNotificationsEnabled) { _ in
                        settingsViewModel.saveSettings()
                        // Received KAS pushes follow the switch (`watch_only_addresses`)
                        AddressActivityNotifier.pushAddressesMayHaveChanged()
                    }
                // This account's own switch: the spending addresses' receives, not every
                // address the wallet watches.
                Toggle(isOn: $activityNotifier.spendingReceiveNotificationsEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Notify on receive")
                        Text(accountWord("When a spending address receives Kaspa from someone else."))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .disabled(!settingsViewModel.settings.addressActivityNotificationsEnabled)
                .onAppear { activityNotifier.reloadSpendingSwitchForCurrentWallet() }
            }
    }
}

/// Settings > Notifications, the sound and vibration of every notification.
struct SoundNotificationSection: View {
    @EnvironmentObject var settingsViewModel: SettingsViewModel

    var body: some View {
            Section {
                Toggle("Play sound", isOn: $settingsViewModel.settings.incomingNotificationSoundEnabled)
                    .onChange(of: settingsViewModel.settings.incomingNotificationSoundEnabled) { _ in
                        settingsViewModel.saveSettings()
                        // The push service sends silent pushes while it's off (`notify_sound`):
                        // Received KAS and .kachat pushes never reach the extension to be quieted.
                        Task { await PushNotificationManager.shared.updateWatchedAddresses() }
                        KachatNameReminders.notificationSettingsChanged()
                    }

                Toggle("Vibration", isOn: $settingsViewModel.settings.incomingNotificationVibrationEnabled)
                    .onChange(of: settingsViewModel.settings.incomingNotificationVibrationEnabled) { _ in
                        settingsViewModel.saveSettings()
                    }
            } header: {
                Text("Sound & Vibration")
            }
    }
}

private struct DiagnosticsArchive: Codable {
    struct AppInfo: Codable {
        let bundleId: String
        let version: String
        let build: String
    }

    struct DeviceInfo: Codable {
        let name: String
        let model: String
        let systemName: String
        let systemVersion: String
    }

    struct NodePoolSummary: Codable {
        let counts: [NodeState: Int]
        let totalRecords: Int
    }

    struct PushDebug: Codable {
        let lastPayload: String?
        let lastPayloadLength: Int?
        let lastType: String?
        let lastSender: String?
        let lastTxId: String?
        let lastTimestamp: Int64?
        let lastDecryptStatus: String?
    }

    struct MessageStoreDiagnostics: Codable {
        let totalMessages: Int
        let distinctTxIds: Int
        let placeholderCount: Int
        let outgoingCount: Int
        let incomingCount: Int
    }

    let generatedAt: Date
    let app: AppInfo
    let device: DeviceInfo
    let settings: AppSettings
    let unreadCount: Int
    let sharedUnreadCount: Int
    let messageStoreBytes: Int64
    let messageStoreDiagnostics: MessageStoreDiagnostics
    let nodePool: NodePoolSummary
    let nodePoolRecords: [NodeRecord]
    let pushDebug: PushDebug
}

private struct DiagnosticsShareSheet: UIViewControllerRepresentable {
    let fileURL: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private enum SimpleZipWriter {
    struct FileEntry {
        let name: String
        let data: Data
    }

    static func createZip(at url: URL, files: [FileEntry]) throws {
        var localFileHeaders: [Data] = []
        var centralDirectory: [Data] = []
        var offset: UInt32 = 0

        for file in files {
            let crc = crc32(file.data)
            let fileNameData = Data(file.name.utf8)
            let localHeader = buildLocalFileHeader(
                fileNameLength: UInt16(fileNameData.count),
                crc32: crc,
                size: UInt32(file.data.count)
            )
            var localEntry = Data()
            localEntry.append(localHeader)
            localEntry.append(fileNameData)
            localEntry.append(file.data)
            localFileHeaders.append(localEntry)

            let centralHeader = buildCentralDirectoryHeader(
                fileNameLength: UInt16(fileNameData.count),
                crc32: crc,
                size: UInt32(file.data.count),
                localHeaderOffset: offset
            )
            var centralEntry = Data()
            centralEntry.append(centralHeader)
            centralEntry.append(fileNameData)
            centralDirectory.append(centralEntry)

            offset += UInt32(localEntry.count)
        }

        let centralStart = offset
        var centralData = Data()
        for entry in centralDirectory {
            centralData.append(entry)
            offset += UInt32(entry.count)
        }

        let endRecord = buildEndOfCentralDirectory(
            totalEntries: UInt16(files.count),
            centralDirectorySize: UInt32(centralData.count),
            centralDirectoryOffset: centralStart
        )

        var archive = Data()
        for entry in localFileHeaders {
            archive.append(entry)
        }
        archive.append(centralData)
        archive.append(endRecord)

        try archive.write(to: url, options: .atomic)
    }

    private static func buildLocalFileHeader(fileNameLength: UInt16, crc32: UInt32, size: UInt32) -> Data {
        var data = Data()
        data.appendUInt32(0x04034b50)
        data.appendUInt16(20)
        data.appendUInt16(0)
        data.appendUInt16(0)
        data.appendUInt16(0)
        data.appendUInt16(0)
        data.appendUInt32(crc32)
        data.appendUInt32(size)
        data.appendUInt32(size)
        data.appendUInt16(fileNameLength)
        data.appendUInt16(0)
        return data
    }

    private static func buildCentralDirectoryHeader(
        fileNameLength: UInt16,
        crc32: UInt32,
        size: UInt32,
        localHeaderOffset: UInt32
    ) -> Data {
        var data = Data()
        data.appendUInt32(0x02014b50)
        data.appendUInt16(20)
        data.appendUInt16(20)
        data.appendUInt16(0)
        data.appendUInt16(0)
        data.appendUInt16(0)
        data.appendUInt16(0)
        data.appendUInt32(crc32)
        data.appendUInt32(size)
        data.appendUInt32(size)
        data.appendUInt16(fileNameLength)
        data.appendUInt16(0)
        data.appendUInt16(0)
        data.appendUInt16(0)
        data.appendUInt16(0)
        data.appendUInt32(0)
        data.appendUInt32(localHeaderOffset)
        return data
    }

    private static func buildEndOfCentralDirectory(
        totalEntries: UInt16,
        centralDirectorySize: UInt32,
        centralDirectoryOffset: UInt32
    ) -> Data {
        var data = Data()
        data.appendUInt32(0x06054b50)
        data.appendUInt16(0)
        data.appendUInt16(0)
        data.appendUInt16(totalEntries)
        data.appendUInt16(totalEntries)
        data.appendUInt32(centralDirectorySize)
        data.appendUInt32(centralDirectoryOffset)
        data.appendUInt16(0)
        return data
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            let index = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = (crc >> 8) ^ crcTable[index]
        }
        return crc ^ 0xFFFFFFFF
    }

    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                if c & 1 == 1 {
                    c = 0xEDB88320 ^ (c >> 1)
                } else {
                    c = c >> 1
                }
            }
            return c
        }
    }()
}

private extension Data {
    mutating func appendUInt16(_ value: UInt16) {
        var little = value.littleEndian
        append(Data(bytes: &little, count: MemoryLayout<UInt16>.size))
    }

    mutating func appendUInt32(_ value: UInt32) {
        var little = value.littleEndian
        append(Data(bytes: &little, count: MemoryLayout<UInt32>.size))
    }
}

struct SeedPhraseView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var walletManager: WalletManager
    @State private var seedPhrase: SeedPhrase?
    @State private var isRevealed = false
    @State private var revealToken = UUID()
    @State private var error: String?
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var toastStyle: ToastStyle = .success
    @State private var showScreenshotWarning = false
    /// The words as a SeedQR for KasSigner (owner, 2026-12-15).
    @State private var showSeedQR = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                // Warning
                VStack(alignment: .leading, spacing: 12) {
                    Label("Security Warning", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundColor(.orange)

                    Text("Anyone with your 12 or 24 words can access your account. Never share them with anyone.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)

                    Text("Best practice is to write your 12 or 24 words down to back them up, and never store it online.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .padding()
                .background(Color.orange.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 12))

                if let seedPhrase = seedPhrase {
                    // A passphrase (the "25th word") changes every key: the words alone restore a
                    // different, empty wallet, so the backup screen must say so.
                    if let passphrase = seedPhrase.passphrase, !passphrase.isEmpty {
                        Label("This wallet also uses a passphrase. You need it together with these words to restore it.",
                              systemImage: "key.fill")
                            .font(.subheadline)
                            .foregroundColor(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if isRevealed {
                        // Seed phrase grid. SecureView only blurs it while the screen is recorded or
                        // mirrored; iOS can't stop a screenshot, so one gets the warning below.
                        SecureView {
                            LazyVGrid(columns: [
                                GridItem(.flexible()),
                                GridItem(.flexible()),
                                GridItem(.flexible())
                            ], spacing: 8) {
                                ForEach(Array(seedPhrase.words.enumerated()), id: \.offset) { index, word in
                                    HStack(spacing: 4) {
                                        Text("\(index + 1).")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                            .frame(width: 18, alignment: .trailing)
                                        Text(word)
                                            .font(.system(.subheadline, design: .monospaced))
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.6)
                                            .allowsTightening(true)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.vertical, 8)
                                    .padding(.horizontal, 6)
                                    // a fill and an edge of its own: gray 6 is the sheet's own color in Dark
                                    .background(Color(.tertiarySystemFill))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(KPalette.hairline, lineWidth: 1))
                                }
                            }
                        }
                        if let passphrase = seedPhrase.passphrase, !passphrase.isEmpty {
                            SecureView {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Passphrase")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Text(verbatim: passphrase)
                                        .font(.system(.subheadline, design: .monospaced))
                                        .textSelection(.disabled)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                // a fill and an edge of its own: gray 6 is the sheet's own color in Dark
                                .background(Color(.tertiarySystemFill))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(KPalette.hairline, lineWidth: 1))
                            }
                        }

                        // Both copies go through the sensitive path: local-only clipboard (never
                        // Handoff / Universal Clipboard), wiped again 30 s later.
                        VStack(spacing: 12) {
                            Button {
                                copySensitiveToClipboard(SeedPhrase.numbered(seedPhrase.words))
                                Haptics.success()
                                showToast("Words copied. Clipboard will clear in 30s.")
                            } label: {
                                Label("Copy 12 or 24 Words", systemImage: "doc.on.doc")
                            }
                            Button {
                                guard let privateKey = walletManager.getPrivateKey() else {
                                    showToast("Private key unavailable.", style: .error)
                                    return
                                }
                                copySensitiveToClipboard(privateKey.hexString)
                                Haptics.success()
                                showToast("Private key hex copied. Clipboard will clear in 30s.")
                            } label: {
                                Label("Copy Private Key Hex", systemImage: "number")
                            }
                            Button {
                                showSeedQR = true
                            } label: {
                                Label("Show SeedQR for KasSigner", systemImage: "qrcode")
                            }
                        }
                        .padding(.top)
                        // the words hide once it closes, not under it: it closed itself while being scanned (audit 2026-12-16 N6)
                        .sheet(isPresented: $showSeedQR, onDismiss: { isRevealed = false }) {
                            SeedQRView(words: seedPhrase.words,
                                       hasPassphrase: !(seedPhrase.passphrase ?? "").isEmpty)
                        }
                    } else {
                        Button {
                            isRevealed = true
                            let token = UUID()
                            revealToken = token
                            DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                                if revealToken == token, !showSeedQR {
                                    isRevealed = false
                                }
                            }
                        } label: {
                            VStack(spacing: 12) {
                                Image(systemName: "eye.slash.fill")
                                    .font(.largeTitle)
                                Text("Tap to reveal your 12 or 24 words")
                                    .font(.subheadline)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(60)
                            // a fill and an edge of its own: gray 6 is the sheet's own color in Dark
                            .background(Color(.tertiarySystemFill))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(KPalette.hairline, lineWidth: 1))
                        }
                        .foregroundColor(.secondary)
                    }
                } else if let error = error {
                    Text(error)
                        .foregroundColor(.red)
                } else {
                    ProgressView()
                }

                Spacer()
            }
            .padding()
            .navigationTitle("12 or 24 Words")
            .navigationBarTitleDisplayMode(.inline)
            .toast(message: toastMessage, style: toastStyle)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                loadSeedPhrase()
            }
            // iOS can't stop a screenshot, only say so afterwards, as the backup steps do.
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
                if isRevealed { showScreenshotWarning = true }
            }
            // the app's panel, never a system alert (audit 2026-12-10-6 UI4)
            .panelNotice("Delete That Screenshot", Binding(
                get: { showScreenshotWarning ? "A screenshot of your 12 or 24 words can end up online. Delete it from your photos and write the words on paper instead." : nil },
                set: { if $0 == nil { showScreenshotWarning = false } }
            ))
        }
    }

    private func loadSeedPhrase() {
        do {
            seedPhrase = try KeychainService.shared.loadSeedPhrase()
        } catch {
            self.error = UserFacingError.message(for: error)
        }
    }

    /// Copies sensitive material (the private key hex) to the clipboard with a hard 30s system
    /// expiration and `localOnly` (never syncs to other devices via Universal Clipboard/Handoff).
    /// The system honors `expirationDate` even if the app is suspended before it elapses; the
    /// asyncAfter wipe below is a belt-and-suspenders in-app clear that also fires at 30s when
    /// nothing else has overwritten the clipboard in the meantime.
    private func copySensitiveToClipboard(_ value: String) {
        UIPasteboard.general.setItems(
            [["public.utf8-plain-text": value]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(30)]
        )
        // cleared only if nothing was copied since, judged by the change count: reading the clipboard
        // would read what another app put there (audit 2026-12-10-4 L4)
        let copiedChange = UIPasteboard.general.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
            if UIPasteboard.general.changeCount == copiedChange {
                UIPasteboard.general.items = []
            }
        }
    }

    private func showToast(_ message: String, style: ToastStyle = .success) {
        let token = UUID()
        toastToken = token
        toastStyle = style
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }
}

struct KaspaExplorerSettingsView: View {
    @EnvironmentObject var settingsViewModel: SettingsViewModel

    var body: some View {
        Form {
            Section {
                ForEach(KaspaExplorer.allCases, id: \.self) { explorer in
                    Button {
                        settingsViewModel.kaspaExplorer = explorer
                    } label: {
                        HStack {
                            Text(explorer.displayName)
                                .foregroundColor(.primary)
                            Spacer()
                            if settingsViewModel.settings.kaspaExplorer == explorer {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.accentColor)
                            }
                        }
                    }
                }
            } header: {
                Text("Explorer")
            }
        }
        .navigationTitle("Kaspa Explorer")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct ConnectionSettingsView: View {
    /// Nil: the cards. Set: that connection's own screen.
    var page: Page? = nil
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var indexerURL: String = ""
    @State private var pushIndexerURL: String = ""
    @State private var kachatNamesIndexerURL: String = ""
    @State private var kaspaRestAPIURL: String = ""
    @State private var trestlyAPIURL: String = ""
    @State private var trestlySiteURL: String = ""
    @State private var trustedNodeValidationError: String?

    @State private var newSavedNodeLabel: String = ""
    @State private var newSavedNodeAddress: String = ""
    @State private var savedNodeAddressError: String?

    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var toastStyle: ToastStyle = .success

    /// Decision 3A: every endpoint field on this page is https-only. Shown inline under any
    /// field whose value starts with http://, and Save refuses to persist while one remains.
    private static let httpsRequiredError = "Use https. Unencrypted connections are not supported."

    /// True when the field value explicitly asks for cleartext http. Bare hostnames (no scheme)
    /// are fine - they are normalized to https:// on save, matching
    /// `NextcloudService.normalizedServerURL`.
    private func isCleartextHTTP(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("http://")
    }

    /// Inline red caption shown under a URL field while it holds an http:// value.
    @ViewBuilder
    private func httpsInlineError(for value: String) -> some View {
        if isCleartextHTTP(value) {
            // Translated: a String in Text is shown as is (audit 2026-12-10-3 M12).
            Text(verbatim: AppLocalization.string(Self.httpsRequiredError))
                .font(.caption)
                .foregroundColor(.red)
        }
    }

    /// Normalizes a saved endpoint: trims whitespace and defaults a scheme-less value
    /// ("indexer.kachat.app") to https://, so bare hostnames keep working exactly like the
    /// Nextcloud server field already did. http:// never reaches here - Save rejects it first.
    private func normalizedHTTPSURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        if trimmed.lowercased().hasPrefix("https://") { return trimmed }
        return "https://" + trimmed
    }

    @ViewBuilder
    private var indexerSections: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Indexer URL")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField(indexerPlaceholder(AppSettings.defaultIndexerURL), text: $indexerURL)
                    .font(.system(.body, design: .monospaced))
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                httpsInlineError(for: indexerURL)
            }
        } header: {
            Text("Message Indexer")
        } footer: {
            // KaPlay had its own Chess card for the arena's indexer; here the arena is a public
            // room, and every room follows this indexer (`AppSettings.publicChatIndexerURL`).
            if !WalletOnly.isOn { Text("Posts, Public Chats and Chess are read from this indexer too.") }
        }

        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Push Indexer URL")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField(indexerPlaceholder(AppSettings.defaultPushIndexerURL), text: $pushIndexerURL)
                    .font(.system(.body, design: .monospaced))
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                httpsInlineError(for: pushIndexerURL)
            }
        } header: {
            Text("Push Registration")
        }

    }

    @ViewBuilder
    private var nodeSections: some View {
        Section {
            Picker(
                "Kaspa Node",
                selection: Binding(get: { nodeChoiceSelection }, set: { applyNodeChoice($0) })
            ) {
                // The shipped default node is a mainnet node.
                // both networks have a default node (testnet since 2026-12-14)
                Text("Default (Recommended)").tag(NodeChoice.defaultNode)
                Text("Automatic Scan").tag(NodeChoice.automatic)
                ForEach(settingsViewModel.settings.savedNodeAddresses) { entry in
                    Text(entry.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? entry.address : entry.label)
                        .tag(NodeChoice.saved(entry.address))
                }
                if case .custom(let address) = nodeChoiceSelection {
                    Text(address).tag(NodeChoice.custom(address))
                }
            }

            if let trustedNodeValidationError {
                // Translated: a String in Text is shown as is (audit 2026-12-10-3 M12).
                Text(verbatim: AppLocalization.string(trustedNodeValidationError))
                    .font(.caption)
                    .foregroundColor(.red)
            }

            if !settingsViewModel.settings.trustedNodeAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("Connected only to this node")
                    .font(.caption)
                    .foregroundColor(.accentColor)
            }
        } header: {
            Text("Kaspa Node")
        }

        Section {
            TextField("Label (optional)", text: $newSavedNodeLabel)
                .autocapitalization(.words)

            HStack {
                // translated (audit 2026-12-10-6 L14)
                TextField(LocalizedStringKey("host:port, grpcs:// or wss://"), text: $newSavedNodeAddress)
                    .font(.system(.body, design: .monospaced))
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .onChange(of: newSavedNodeAddress) { _ in
                        savedNodeAddressError = nil
                    }

                Button {
                    addSavedNodeAddress()
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .foregroundColor(.accentColor)
                }
                // icon only: a name for VoiceOver (audit 2026-12-10-6 L14)
                .accessibilityLabel(Text("Add"))
                .disabled(newSavedNodeAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let savedNodeAddressError {
                Text(savedNodeAddressError)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            if settingsViewModel.settings.savedNodeAddresses.isEmpty {
                Text("No saved addresses")
                    .foregroundColor(.secondary)
                    .italic()
            } else {
                ForEach(settingsViewModel.settings.savedNodeAddresses) { entry in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            if !entry.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(entry.label)
                                Text(entry.address)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundColor(.secondary)
                            } else {
                                Text(entry.address)
                                    .font(.system(.body, design: .monospaced))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            UIPasteboard.general.string = entry.address
                            Haptics.success()
                            showToast("Node address copied.")
                        }

                        Button {
                            deleteSavedNodeAddress(entry)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Delete saved address")
                    }
                }
                .onDelete { indexSet in
                    settingsViewModel.settings.savedNodeAddresses.remove(atOffsets: indexSet)
                    settingsViewModel.saveSettings()
                }
            }
        } header: {
            Text("IP Address Book")
        }
    }

    @ViewBuilder
    private var domainsSections: some View {
        // .kachat first: it is what every address field resolves before anything else.
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("KaChat Names Indexer URL")
                    .font(.caption)
                    .foregroundColor(.secondary)
                // Its own field, apart from the message indexer, so anyone can run the names
                // indexer themselves. Names come from here when it serves this network's registry
                // and is caught up, else straight from the chain (KachatNamesRegistry.indexerBase).
                TextField(indexerPlaceholder(AppSettings.defaultIndexerURL), text: $kachatNamesIndexerURL)
                    .font(.system(.body, design: .monospaced))
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                httpsInlineError(for: kachatNamesIndexerURL)
            }
        } header: {
            Text(".kachat Names")
        }
    }

    @ViewBuilder
    private var explorerSections: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Kaspa REST API URL")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField(AppSettings.defaultKaspaRestURL(for: settingsViewModel.settings.networkType), text: $kaspaRestAPIURL)
                    .font(.system(.body, design: .monospaced))
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                httpsInlineError(for: kaspaRestAPIURL)
            }
        } header: {
            Text("Kaspa Explorer API")
        }

    }

    /// Trestly's API: where kUSDT balances are looked up, each answer checked on the node.
    /// Buying and swapping kUSDT happen on Trestly's site, opened from Swap Stablecoins.
    @ViewBuilder
    private var trestlySections: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Trestly API URL")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField(AppSettings.defaultTrestlyAPIURL(for: settingsViewModel.settings.networkType), text: $trestlyAPIURL)
                    .font(.system(.body, design: .monospaced))
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                httpsInlineError(for: trestlyAPIURL)
            }
        } header: {
            Text("kUSDT Balances")
        } footer: {
            Text("Where K looks up your kUSDT. Every coin it lists is checked on the Kaspa node before it counts. Leave it blank for this network's default.")
        }
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Trestly Site URL")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField(AppSettings.defaultTrestlySiteURL(for: settingsViewModel.settings.networkType), text: $trestlySiteURL)
                    .font(.system(.body, design: .monospaced))
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                httpsInlineError(for: trestlySiteURL)
            }
        } header: {
            Text("Trestly Site")
        } footer: {
            Text("The site Swap Stablecoins shows inside K, connected to the address you choose. Leave it blank for this network's default.")
        }
    }

    /// The field hint: the network's default (testnet has none, so just the scheme).
    private func indexerPlaceholder(_ mainnetDefault: String) -> String {
        settingsViewModel.settings.networkType == .mainnet ? mainnetDefault : "https://"
    }

    /// A card per connection, each opening its own screen with Save (Node saves as you pick), as
    /// KaPay has it (2026-11-20): Indexer, Node, Domains, Explorer and Trestly.
    enum Page: String, CaseIterable, Identifiable {
        case indexer, node, domains, explorer, trestly

        var id: String { rawValue }

        var title: LocalizedStringKey {
            switch self {
            case .indexer: return "Indexer"
            case .node: return "Node"
            case .domains: return "Domains"
            case .explorer: return "Explorer"
            case .trestly: return "Trestly"
            }
        }

        var icon: String {
            switch self {
            case .indexer: return "bell.badge"
            case .node: return "server.rack"
            case .domains: return "at"
            case .explorer: return "safari"
            case .trestly: return "dollarsign.circle"
            }
        }

        /// Only the node screen saves as you pick (the picker and the address book).
        var hasSave: Bool { self != .node }
    }

    var body: some View {
        Group {
            if let page {
                pageScreen(page)
            } else {
                cards
            }
        }
        .onAppear {
            loadCurrentSettings()
        }
        .toast(message: toastMessage, style: toastStyle)
    }

    /// The cards, each opening its connection's screen.
    private var cards: some View {
        ScrollView {
            VStack(spacing: 12) {
                ForEach(Page.allCases) { page in
                    NavigationLink {
                        ConnectionSettingsView(page: page)
                    } label: {
                        connectionCard(page)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
        }
        .navigationTitle("Connection Settings")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func connectionCard(_ page: Page) -> some View {
        HStack(spacing: 14) {
            Image(systemName: page.icon)
                .font(.body.weight(.semibold))
                .foregroundColor(.accentColor)
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color.accentColor.opacity(0.15)))
            VStack(alignment: .leading, spacing: 3) {
                Text(page.title)
                    .font(.headline)
                    .foregroundColor(.primary)
                Text(verbatim: cardSummary(page))
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.forward")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(KPalette.hairline, lineWidth: 0.8)
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 18))
    }

    /// What each card is set to right now: the server's host, or the node in use.
    private func cardSummary(_ page: Page) -> String {
        let settings = settingsViewModel.settings
        func host(_ url: String) -> String {
            let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return AppLocalization.string("Not set") }
            return URLComponents(string: trimmed)?.host ?? trimmed
        }
        switch page {
        case .indexer: return host(settings.indexerURL)
        case .node:
            let trusted = settings.trustedNodeAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            if trusted.isEmpty { return AppLocalization.string("Automatic Scan") }
            if let saved = settings.savedNodeAddresses.first(where: { $0.address == trusted }),
               !saved.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return saved.label
            }
            return trusted
        case .domains: return host(settings.kachatNamesIndexerURL)
        case .explorer: return host(settings.kaspaRestAPIURL)
        case .trestly: return host(settings.trestlyAPIURL)
        }
    }

    /// One connection's own screen; Save keeps it and goes back to the cards.
    private func pageScreen(_ page: Page) -> some View {
        Form {
            switch page {
            case .indexer: indexerSections
            case .node: nodeSections
            case .domains: domainsSections
            case .explorer: explorerSections
            case .trestly: trestlySections
            }
        }
        .navigationTitle(page.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if page.hasSave {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if saveSettings() {
                            dismiss()
                        }
                    }
                }
            }
        }
    }

    private func showToast(_ message: String, style: ToastStyle = .success) {
        let token = UUID()
        toastToken = token
        toastStyle = style
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }

    /// Removes one IP Address Book entry (trash icon on its row). Deliberately does NOT touch
    /// the node selection: deleting the entry for the currently-pinned node keeps the pin (the
    /// picker then shows it as a custom address), matching the existing rule that the picker
    /// always reflects the real connection state - the toast tells the user which case they hit.
    private func deleteSavedNodeAddress(_ entry: SavedNodeAddress) {
        let entryAddress = entry.address.trimmingCharacters(in: .whitespacesAndNewlines)
        let pinnedAddress = settingsViewModel.settings.trustedNodeAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        settingsViewModel.settings.savedNodeAddresses.removeAll { $0.id == entry.id }
        settingsViewModel.saveSettings()
        Haptics.success()
        if !pinnedAddress.isEmpty && pinnedAddress == entryAddress {
            showToast("Removed from address book. Still connected to this node.")
        } else {
            showToast("Address removed.")
        }
    }

    private func addSavedNodeAddress() {
        let trimmedAddress = newSavedNodeAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAddress.isEmpty else { return }
        // iOS blocks an unencrypted ws:// connection to a public host, so it would never connect, with nothing said
        // (audit 2026-12-10-4 L8). Checked first, with the same rule as `Endpoint(url:)` (audit 2026-12-10-5 M13).
        if Endpoint.isRefusedPlainWebSocket(trimmedAddress) {
            savedNodeAddressError = AppLocalization.string(Endpoint.plainWebSocketRefusal)
            return
        }
        guard Endpoint(url: trimmedAddress) != nil else {
            savedNodeAddressError = AppLocalization.string("Enter as host:port, grpcs://host or wss://host")
            return
        }
        savedNodeAddressError = nil
        let trimmedLabel = newSavedNodeLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        settingsViewModel.settings.savedNodeAddresses.append(
            SavedNodeAddress(label: trimmedLabel, address: trimmedAddress)
        )
        settingsViewModel.saveSettings()
        newSavedNodeLabel = ""
        newSavedNodeAddress = ""
    }

    private func loadCurrentSettings() {
        indexerURL = settingsViewModel.settings.indexerURL
        pushIndexerURL = settingsViewModel.settings.pushIndexerURL
        kachatNamesIndexerURL = settingsViewModel.settings.kachatNamesIndexerURL
        kaspaRestAPIURL = settingsViewModel.settings.kaspaRestAPIURL
        trestlyAPIURL = settingsViewModel.settings.trestlyAPIURL
        trestlySiteURL = settingsViewModel.settings.trestlySiteURL
    }

    /// Persists the endpoint fields, or returns false without saving anything when any field
    /// still holds an http:// value (its inline error is already visible; a toast repeats the
    /// reason so the refusal can't be missed). Non-empty scheme-less values are normalized to
    /// A blank field means "use the default", never an empty URL.
    private func normalizedOrDefault(_ value: String, _ fallback: String) -> String {
        let normalized = normalizedHTTPSURL(value)
        return normalized.isEmpty ? fallback : normalized
    }

    /// https:// (Decision 3A).
    @discardableResult
    private func saveSettings() -> Bool {
        let allFields = [indexerURL, pushIndexerURL, kachatNamesIndexerURL, kaspaRestAPIURL, trestlyAPIURL, trestlySiteURL]
        guard !allFields.contains(where: isCleartextHTTP) else {
            showToast(AppLocalization.string(Self.httpsRequiredError), style: .error)
            return false
        }
        // Every field falls back to its default when left blank. Two of these already did; the
        // rest wrote "" straight through, and an empty base URL builds a scheme-less URL that
        // URLSession rejects with -1002 - which is exactly how the KNS endpoint got wiped, with
        // no error anywhere pointing at the setting that caused it.
        // Blank falls back to the network's default rather than being written through - an
        // empty base URL builds a request that fails as "unsupported URL" and reads as the
        // server being down, which is exactly how the KNS field broke.
        let defaults = ConnectionProfile.defaults(for: settingsViewModel.settings.networkType)
        settingsViewModel.settings.indexerURL = normalizedOrDefault(indexerURL, defaults.indexerURL)
        settingsViewModel.settings.pushIndexerURL = normalizedOrDefault(pushIndexerURL, defaults.pushIndexerURL)
        let previousNamesIndexer = settingsViewModel.settings.kachatNamesIndexerURL
        settingsViewModel.settings.kachatNamesIndexerURL = normalizedOrDefault(kachatNamesIndexerURL, defaults.kachatNamesIndexerURL)
        settingsViewModel.settings.kaspaRestAPIURL = normalizedOrDefault(kaspaRestAPIURL, defaults.kaspaRestAPIURL)
        settingsViewModel.settings.trestlyAPIURL = normalizedOrDefault(trestlyAPIURL, AppSettings.defaultTrestlyAPIURL(for: settingsViewModel.settings.networkType))
        settingsViewModel.settings.trestlySiteURL = normalizedOrDefault(trestlySiteURL, AppSettings.defaultTrestlySiteURL(for: settingsViewModel.settings.networkType))
        settingsViewModel.saveSettings()
        // A new names indexer is checked right away (the refresh re-picks indexer or chain)
        // instead of at the next stale refresh, so names show from it as soon as Save is tapped.
        if settingsViewModel.settings.kachatNamesIndexerURL != previousNamesIndexer {
            Task { @MainActor in await KachatNamesRegistry.shared.refresh() }
        }
        return true
    }

    private enum NodeChoice: Hashable {
        case automatic
        case defaultNode
        case saved(String)
        /// A trusted node address that's currently active but matches neither the default nor any
        /// saved address book entry (e.g. a one-off address typed into the field below) - shown so
        /// the picker always reflects the real current state instead of misrepresenting it.
        case custom(String)
    }

    private var normalizedDefaultAddress: String {
        AppSettings.defaultNodeAddress(for: settingsViewModel.settings.networkType).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var nodeChoiceSelection: NodeChoice {
        let normalizedTrustedAddress = settingsViewModel.settings.trustedNodeAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedTrustedAddress.isEmpty {
            return .automatic
        }
        if normalizedTrustedAddress == normalizedDefaultAddress {
            return .defaultNode
        }
        if let match = settingsViewModel.settings.savedNodeAddresses.first(where: {
            $0.address.trimmingCharacters(in: .whitespacesAndNewlines) == normalizedTrustedAddress
        }) {
            return .saved(match.address)
        }
        return .custom(normalizedTrustedAddress)
    }

    private func applyNodeChoice(_ choice: NodeChoice) {
        let address: String
        switch choice {
        case .automatic: address = ""
        case .defaultNode: address = AppSettings.defaultNodeAddress(for: settingsViewModel.settings.networkType)
        case .saved(let addr): address = addr
        case .custom(let addr): address = addr
        }
        // a ws:// node on a public host: say to use wss://, not that the address is malformed (audit 2026-12-10-5 M13)
        if Endpoint.isRefusedPlainWebSocket(address) {
            trustedNodeValidationError = Endpoint.plainWebSocketRefusal
            return
        }
        trustedNodeValidationError = settingsViewModel.applyTrustedNode(address)
    }
}

// MARK: - Kaspa Node (quick access from Connection Status)

/// A single dropdown for picking which node to connect to, right from the connection status
/// sheet (tap the status dot) without navigating to Settings > Advanced > Connection Settings: the default
/// node (recommended), automatic discovery, or any address already saved in the IP Address Book
/// there. Managing the address book itself (adding/removing/labeling entries) still lives in
/// `ConnectionSettingsView` - this is a quick-select surface over that same underlying list, not
/// a duplicate of it.
struct KaspaNodeQuickAccessSections: View {
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    var onToast: (String, ToastStyle) -> Void

    private enum NodeChoice: Hashable {
        case automatic
        case defaultNode
        case saved(String)
        /// A trusted node address that's currently active but matches neither the default nor any
        /// saved address book entry (e.g. entered as free text in Settings > Advanced > Connection Settings) -
        /// shown so the picker always reflects the real current state instead of silently
        /// misrepresenting it as "Automatic Scan".
        case custom(String)
    }

    private var normalizedTrustedAddress: String {
        settingsViewModel.settings.trustedNodeAddress.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedDefaultAddress: String {
        AppSettings.defaultNodeAddress(for: settingsViewModel.settings.networkType).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var selection: NodeChoice {
        if normalizedTrustedAddress.isEmpty {
            return .automatic
        }
        if normalizedTrustedAddress == normalizedDefaultAddress {
            return .defaultNode
        }
        if let match = settingsViewModel.settings.savedNodeAddresses.first(where: {
            $0.address.trimmingCharacters(in: .whitespacesAndNewlines) == normalizedTrustedAddress
        }) {
            return .saved(match.address)
        }
        return .custom(normalizedTrustedAddress)
    }

    var body: some View {
        Section {
            Picker(
                "Kaspa Node",
                selection: Binding(get: { selection }, set: { apply($0) })
            ) {
                // The shipped default node is a mainnet node.
                // both networks have a default node (testnet since 2026-12-14)
                Text("Default (Recommended)").tag(NodeChoice.defaultNode)
                Text("Automatic Scan").tag(NodeChoice.automatic)
                ForEach(settingsViewModel.settings.savedNodeAddresses) { entry in
                    Text(entry.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? entry.address : entry.label)
                        .tag(NodeChoice.saved(entry.address))
                }
                if case .custom(let address) = selection {
                    Text(address)
                        .tag(NodeChoice.custom(address))
                }
            }

            if case .automatic = selection {
                // No extra row - automatic discovery is the default connection mode.
            } else {
                HStack {
                    Text("Connected only to this node")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                    Spacer()
                }
            }
        } header: {
            Text("Kaspa Node")
        }
    }

    private func apply(_ choice: NodeChoice) {
        let address: String
        switch choice {
        case .automatic: address = ""
        case .defaultNode: address = AppSettings.defaultNodeAddress(for: settingsViewModel.settings.networkType)
        case .saved(let addr): address = addr
        case .custom(let addr): address = addr
        }
        // (audit 2026-12-10-5 M13)
        if Endpoint.isRefusedPlainWebSocket(address) {
            onToast(AppLocalization.string(Endpoint.plainWebSocketRefusal), .error)
            return
        }
        if let error = settingsViewModel.applyTrustedNode(address) {
            onToast(error, .error)
        } else {
            onToast(choice == .automatic ? "Automatic scan enabled." : "Node updated.", .success)
        }
    }
}

// MARK: - Connection Status Indicator

/// How connected K is, as one color: the dot at the top of Settings and the dot on the dock's
/// Settings icon (owner's call, 2026-11-23: the dot left every other screen; the dock shows it
/// everywhere). Red is reserved for SUSTAINED disconnection: `.disconnected` is also what the
/// status reads at cold start before the first subscribe and between reconnect attempts, so those
/// windows show orange until the state has lasted `disconnectGrace`.
@MainActor
final class ConnectionHealth: ObservableObject {
    static let shared = ConnectionHealth()

    enum Level: Equatable {
        case connected
        /// Connected, but the indexer looks throttled by the network (deep packet inspection).
        case connectedThrottled
        case connecting
        case disconnected
    }

    @Published private(set) var level: Level = .connecting
    private var disconnectedSince: Date?
    private var graceTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private static let disconnectGrace: TimeInterval = 8

    private init() {
        NodePoolService.shared.$subscriptionState.map { _ in () }
            .merge(with: ChatService.shared.$isRpcSubscribed.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.update() }
            .store(in: &cancellables)
        // The throttled (DPI) look follows `KasiaAPIClient.isDpiSuspected` (audit 2026-11-24 #29).
        NotificationCenter.default.publisher(for: .kasiaDpiSuspectedChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.update() }
            .store(in: &cancellables)
        update()
    }

    private func update() {
        let next: Level
        switch ChatService.shared.connectionStatus {
        case .connected:
            disconnectedSince = nil
            graceTask?.cancel()
            next = KasiaAPIClient.shared.isDpiSuspected ? .connectedThrottled : .connected
        case .connecting:
            disconnectedSince = nil
            graceTask?.cancel()
            next = .connecting
        case .disconnected:
            if disconnectedSince == nil {
                disconnectedSince = Date()
                graceTask?.cancel()
                graceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(Self.disconnectGrace * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    self?.update()
                }
            }
            let lasted = Date().timeIntervalSince(disconnectedSince ?? Date()) >= Self.disconnectGrace - 0.05
            next = lasted ? .disconnected : .connecting
        }
        if next != level { level = next }
    }

    var color: Color { Color(uiColor) }

    var uiColor: UIColor {
        switch level {
        case .connected: return .systemGreen
        case .connectedThrottled: return UIColor(red: 0.0, green: 0.50, blue: 0.0, alpha: 1)
        case .connecting: return .systemOrange
        case .disconnected: return .systemRed
        }
    }
}

/// The connection dot at the top of Settings; tapping it opens the connection details.
struct ConnectionStatusIndicator: View {
    @ObservedObject private var health = ConnectionHealth.shared
    @State private var showDetail = false

    /// The Localizable.strings key for what the dot shows.
    private var stateKey: String {
        switch health.level {
        case .connected, .connectedThrottled: return "Connected"
        case .connecting: return "Connecting"
        case .disconnected: return "Disconnected"
        }
    }

    var body: some View {
        Button {
            showDetail = true
        } label: {
            Circle()
                .fill(health.color)
                .frame(width: 12, height: 12)
                .overlay(
                    Circle()
                        .stroke(Color.primary.opacity(0.2), lineWidth: 1)
                )
                // A 44 pt target around the 12 pt dot (audit 2026-12-10-3 L11).
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        // Said in words, not only by its color (audit 2026-12-10-3 L11).
        .accessibilityLabel(Text(verbatim: AppLocalization.string("Connection Status")))
        .accessibilityValue(Text(verbatim: AppLocalization.string(stateKey)))
        .sheet(isPresented: $showDetail) {
            // A full-height sheet, not a detented one: this is a page.
            ConnectionStatusDetailView()
        }
    }
}

/// Profile's way into Settings (top right): the gear with the connection dot, as it had on the dock
/// (owner, 2026-12-03). Its own view, so a change of connection redraws only it.
struct ProfileSettingsButton: View {
    let action: () -> Void
    @ObservedObject private var health = ConnectionHealth.shared

    var body: some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            Image(systemName: AppTab.settings.icon)
                .overlay(alignment: .topTrailing) {
                    Circle()
                        .fill(health.color)
                        .frame(width: 9, height: 9)
                        .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 1.5))
                        .offset(x: 4, y: -3)
                }
        }
        .accessibilityLabel(Text("Settings"))
    }
}

/// A dock icon with a dot at its top right, drawn as one full-colour image (a tab bar item can only be an
/// image): the Profile picture with a yellow dot while the account's backup is owed
/// (`AccountBackupStatus`).
/// A symbol is drawn in the tab bar's own colours: the accent when selected, the label colour
/// otherwise.
@MainActor
enum DockDotIcon {
    private static var cache: [String: UIImage] = [:]

    private static var symbols: [String: UIImage] = [:]
    /// The no-dot copies, kept with the image they were made from (compared by identity, so a
    /// new picture never gets an old copy).
    private static var plain: [String: (base: UIImage, image: UIImage)] = [:]

    /// Cached: a new image per call replaced the tab item's image on every tab switch and every
    /// Hub menu toggle (smoothness audit T2).
    static func symbol(_ name: String, selected: Bool, dark: Bool) -> UIImage {
        let key = "\(name)-\(selected)-\(dark)"
        if let cached = symbols[key] { return cached }
        let config = UIImage.SymbolConfiguration(pointSize: 20, weight: .medium)
        let color: UIColor = selected ? (UIColor(named: "AccentColor") ?? .systemTeal) : (dark ? .white : .black)
        let image = UIImage(systemName: name, withConfiguration: config)?
            .withTintColor(color, renderingMode: .alwaysOriginal) ?? UIImage()
        symbols[key] = image
        return image
    }

    /// `base` with `dot` at its top right; `base` as is when there's no dot.
    static func image(_ base: UIImage, dot: UIColor?, dark: Bool, key: String) -> UIImage {
        guard let dot else {
            let plainKey = "\(key)-\(dark)"
            if let kept = plain[plainKey], kept.base === base { return kept.image }
            let image = base.withRenderingMode(.alwaysOriginal)
            if plain.count > 32 { plain.removeAll() }
            plain[plainKey] = (base, image)
            return image
        }
        let cacheKey = "\(key)-\(dot.description)-\(dark)"
        if let cached = cache[cacheKey] { return cached }
        let dotSide: CGFloat = 9
        let ring: CGFloat = 1.5
        let size = CGSize(width: base.size.width + dotSide / 2, height: base.size.height + dotSide / 2)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            base.draw(at: CGPoint(x: 0, y: dotSide / 2))
            let dotRect = CGRect(x: size.width - dotSide - ring, y: ring, width: dotSide, height: dotSide)
            (dark ? UIColor.black : UIColor.white).setFill()
            UIBezierPath(ovalIn: dotRect.insetBy(dx: -ring, dy: -ring)).fill()
            dot.setFill()
            UIBezierPath(ovalIn: dotRect).fill()
        }.withRenderingMode(.alwaysOriginal)
        if cache.count > 64 { cache.removeAll() }
        cache[cacheKey] = image
        return image
    }
}

/// The dock's Profile icon: your picture (or the person symbol), with a yellow dot while the
/// account isn't backed up (owner's call, 2026-11-23: the backup card shows on Profile only).
@MainActor
enum ProfileDockIcon {
    /// `avatarKey` names the picture (`DockAvatar.shownKey`): the composite is cached by it, not
    /// by the image's object address, which a later picture can reuse (audit 2026-11-24 #29).
    static func image(avatar: UIImage?, avatarKey: String?, backupOwed: Bool, selected: Bool, dark: Bool) -> UIImage {
        let base = avatar ?? DockDotIcon.symbol("person.crop.circle.fill", selected: selected, dark: dark)
        let key = avatar.map { _ in "profile-photo-\(avatarKey ?? "unknown")" } ?? "profile-symbol-\(selected)"
        return DockDotIcon.image(base, dot: backupOwed ? .systemYellow : nil, dark: dark, key: key)
    }
}

/// Kaspa-logo chatting-address balance for navigation bars - shared by the main pages
/// (Address Book, Settings) so the centered header reads identically across tabs. Chats keeps its own tap-to-copy variant.
struct BalanceToolbarLabel: View {
    @EnvironmentObject var walletManager: WalletManager

    var body: some View {
        FundOrBalance(balanceSompi: walletManager.currentWallet?.balanceSompi) { balance }
    }

    private var balance: some View {
        HStack(spacing: 6) {
            Image("KaspaLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 15, height: 15)
            // "--" until the balance is known, as Wallet shows - never a "0" that looks real.
            Text(verbatim: "\(walletManager.currentWallet?.balanceSompi.map { KaspaUnit.plain($0) } ?? "--") \(KaspaUnit.symbol)")
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .foregroundColor(.secondary)
        }
        .task {
            _ = try? await walletManager.refreshBalance()
        }
    }
}

/// In place of the top bar's balance while the Chatting Address holds nothing (owner,
/// 2026-11-28): a tap opens Buy Kaspa (with Crypto or Debit Card), landing on the Chatting
/// Address. Only for a balance known to be 0, never while it's still loading.
/// The top bar's chatting balance, or the fund button at 0 KAS. The button stays while a Buy flow
/// is open (audit 2026-11-28 H1): it hosts that flow, and the Kaspa arriving mid-purchase would
/// otherwise swap it out and close the deposit screen or Purchase Complete with it.
struct FundOrBalance<Balance: View>: View {
    let balanceSompi: UInt64?
    /// Wallet's eye, for a wallet-only account's total.
    var isMasked = false
    @ViewBuilder let balance: () -> Balance
    @ObservedObject private var buyFlow = BuyKaspaFlowPresence.shared
    var body: some View {
        if WalletOnly.isOn {
            // everything the account holds, and nothing to fund (owner, 2026-12-16)
            TotalKaspaLabel(isMasked: isMasked)
        } else if balanceSompi == 0 || buyFlow.isOpen {
            FundChattingAddressButton()
        } else {
            // a tap copies the Chatting Address, on every screen that shows the balance, and a toast says what was copied
            // (owner, 2026-12-14)
            balance()
                .contentShape(Rectangle())
            .onTapGesture { copyChattingAddress() }
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(Text("Copy Address"))
        }
    }

    private func copyChattingAddress() {
        guard let address = WalletManager.shared.currentWallet?.publicAddress else { return }
        UIPasteboard.general.string = address
        WalletManager.shared.noteAddressHandedOut(address)
        Haptics.success()
        // "kaspa:xxxx...xxxx": the prefix, then the payload's first and last four (owner, 2026-12-14)
        let parts = address.split(separator: ":", maxSplits: 1).map(String.init)
        let short = parts.count == 2 && parts[1].count > 8 ? "\(parts[0]):\(parts[1].prefix(4))...\(parts[1].suffix(4))" : address
        AppToast.show(String(format: AppLocalization.string("Chatting Address copied %@"), short))
    }
}

struct FundChattingAddressButton: View {
    @State private var showBuy = false

    var body: some View {
        Button {
            Haptics.impact(.light)
            showBuy = true
        } label: {
            HStack(spacing: 6) {
                Image("KaspaLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 15, height: 15)
                Text("Tap To Fund Your Chatting Address")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(.accentColor)
                    // wraps to a second line rather than cutting "Address" off (owner, 2026-12-06)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // a real button to aim at (owner, 2026-11-28): a tinted capsule, the whole of it tappable
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .frame(minHeight: 40)
            .background(Capsule().fill(Color.accentColor.opacity(0.16)))
            .overlay(Capsule().stroke(Color.accentColor.opacity(0.45), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .buyKaspaFlow(isPresented: $showBuy, toChatting: true, offersReceive: true)
    }
}

// MARK: - Connection Status Detail View

struct ConnectionStatusDetailView: View {
    /// Its connection status and last sync are on this screen.
    @EnvironmentObject var chatService: ChatService
    @EnvironmentObject var settingsViewModel: SettingsViewModel
    /// A singleton: observed, never owned by this screen (audit 2026-12-10 L3).
    @ObservedObject private var nodePool = NodePoolService.shared
    // Node + latency moved off ChatService to stop 2s ticks re-rendering the whole app;
    // this screen watches them directly so it still updates live.
    @ObservedObject private var nodeInfo = NodeConnectionInfo.shared
    /// Push registration's state, which no screen showed (audit 2026-12-10-5 L6).
    @ObservedObject private var push = PushNotificationManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var isReconnecting: Bool = false
    @State private var isRetryingPush = false
    /// The message indexer's state, read every 2 s with the node list (nil until the first read).
    @State private var indexerState: KasiaAPIClient.ConnectionState?
    @State private var nodeRecords: [NodeRecord] = []
    /// What `nodeRecords` held when last set: `NodeRecord` isn't Equatable, so the 2 s read compares this and leaves the
    /// list alone when nothing changed, instead of redrawing the screen every time (audit 2026-12-10 L3).
    @State private var nodeRecordsSignature: Data?
    @State private var showClearPoolConfirm: Bool = false
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var toastStyle: ToastStyle = .success

    var body: some View {
        NavigationStack {
            // Each section is its own expression. As one Form the body was 330 lines the
            // type checker solved in a single go, and it stopped finishing ("unable to
            // type-check this expression in reasonable time").
            Form {
                statusSection
                poolStatisticsSection
                actionsSection
                KaspaNodeQuickAccessSections(onToast: showToast)
                nodeListSections
            }
            // the app's panel, never a system alert (audit 2026-12-10-6 UI4)
            .panelQuestion("Clear connection pool?", note: "This removes discovered nodes, disconnects current sessions, and restarts discovery.",
                           isPresented: $showClearPoolConfirm, choices: [
                               .init(title: "Clear", icon: "trash", isDestructive: true) {
                                   Task {
                                       await nodePool.clearConnectionPool()
                                       await reconnect()
                                       await reloadNodeRecords()
                                   }
                               },
                               .init(title: "Cancel", icon: "xmark"),
                           ])
            .toast(message: toastMessage, style: toastStyle)
            .navigationTitle("Connection Status")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            dismiss()
                        }
                    }
                }
                .task {
                    await refreshNodeRecordsContinuously()
                }
        }
    }

    /// Status, protocol, and the warnings that qualify them.
    @ViewBuilder
    private var statusSection: some View {
        // Status Section
        Section {
            HStack {
                Text("Node Status")
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 10, height: 10)
                    nodeStatusText
                        .foregroundColor(.secondary)
                }
            }

            // the message indexer (owner, 2026-11-24): Connected, Degraded or Disconnected
            HStack {
                Text("Indexer Status")
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(indexerStatusColor)
                        .frame(width: 10, height: 10)
                    Text(indexerStatusText)
                        .foregroundColor(.secondary)
                }
            }

            if let latency = nodeInfo.currentNodeLatencyMs {
                HStack {
                    Text("Latency")
                    Spacer()
                    Text("\(latency) ms")
                        .foregroundColor(latencyColor(latency))
                }
            }

            HStack {
                Text("Protocol")
                Spacer()
                Text("\(nodePool.activeProtocol) (\(nodePool.activeProtocolSecurity))")
                    .foregroundColor(.secondary)
            }

            // a pinned node this build can't use is said, not ignored (audit 2026-12-10-5 M13)
            if let pin = nodePool.unusablePinnedNode {
                HStack {
                    Text("Pinned Node")
                    Spacer()
                    Text("Not Used")
                        .foregroundColor(.orange)
                }
                Text(verbatim: String(format: AppLocalization.string("K couldn't use the pinned node %@, so it's finding nodes by itself. Choose a node again in Connection Settings."), pin))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            // push registration: Registered, or Failing with the reason and Retry (audit 2026-12-10-5 L6)
            if settingsViewModel.settings.notificationMode == .remotePush {
                pushStatusRows
            }

            // gRPC unreachable: public wss nodes stand in (NodePoolService.evaluatePublicFallback)
            if nodePool.usingPublicFallback {
                Text("gRPC nodes can't be reached right now, so K is using a public node over wss.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if KasiaAPIClient.shared.isDpiSuspected {
                HStack {
                    Text("DPI")
                    Spacer()
                    Text("Suspected")
                        .foregroundColor(.orange)
                }
                Text("Connectivity might be limited. Using HTTP/1.1 and decreased pagination for indexer requests.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if nodePool.nodeNetworkBlockedSuspected {
                HStack {
                    Text("Node Network")
                    Spacer()
                    Text("Blocked")
                        .foregroundColor(.orange)
                }
                Text("Node connections appear blocked on this network. You can still receive and read messages through the indexer, but sending messages and payments needs a node connection.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if let node = nodeInfo.currentConnectedNode {
                HStack {
                    Text("Connected Node")
                    Spacer()
                    Text(extractHost(from: node))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            // Connected node geo info
            if let record = connectedNodeRecord {
                if let distKm = record.profile.geoDistanceKm {
                    HStack {
                        Text("Distance")
                        Spacer()
                        Text(formatDistance(distKm))
                            .foregroundColor(.secondary)
                    }
                }
                if let cc = record.profile.countryCode {
                    HStack {
                        Text("Country")
                        Spacer()
                        Text(cc)
                            .foregroundColor(.secondary)
                    }
                }
            }

            // Indexer endpoint
            HStack {
                Text("Indexer")
                Spacer()
                Text(extractHost(from: settingsViewModel.settings.indexerURL))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            // Push register endpoint (only if different from indexer)
            if settingsViewModel.settings.pushIndexerURL != settingsViewModel.settings.indexerURL {
                HStack {
                    Text("Push Register")
                    Spacer()
                    Text(extractHost(from: settingsViewModel.settings.pushIndexerURL))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            HStack {
                Text("Last Sync")
                Spacer()
                Text(lastSyncText)
                    .foregroundColor(lastSyncColor)
            }
        } header: {
            Text("Connection Status")
        }
    }

    /// Push Notifications: Registered, Failing (the reason under it, with Retry) or Not Registered (audit 2026-12-10-5 L6).
    @ViewBuilder
    private var pushStatusRows: some View {
        let failing = !push.isRegistered && push.lastError != nil
        HStack {
            Text("Push Notifications")
            Spacer()
            HStack(spacing: 6) {
                Circle()
                    .fill(push.isRegistered ? Color.green : (failing ? Color.red : Color.orange))
                    .frame(width: 10, height: 10)
                Group {
                    if push.isRegistered {
                        Text("Registered")
                    } else if failing {
                        Text("Failing")
                    } else {
                        Text("Not Registered")
                    }
                }
                .foregroundColor(.secondary)
            }
        }
        if failing, let reason = push.lastError {
            Text(verbatim: reason)
                .font(.caption)
                .foregroundColor(.secondary)
            Button {
                guard !isRetryingPush else { return }
                isRetryingPush = true
                Task {
                    await push.forceReregister(reason: "Connection Status retry")
                    isRetryingPush = false
                }
            } label: {
                HStack {
                    Text("Retry")
                    Spacer()
                    if isRetryingPush { ProgressView() }
                }
            }
            .disabled(isRetryingPush)
        }
    }

    /// Only meaningful under automatic node selection - see the note inside.
    @ViewBuilder
    private var poolStatisticsSection: some View {

        // Pool Statistics Section - only meaningful under automatic node
        // selection, where the gRPC pool is actually picking nodes. When the
        // user is pinned to the default or a custom node, the registry holds
        // just that one node and pool health/counters are noise, so hide them.
        if isAutomaticNodeSelection {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Circle().fill(.green).frame(width: 8, height: 8)
                        Text("Active")
                            .font(.caption)
                    }
                    Text("\(nodePool.activeCount)")
                        .font(.title3)
                        .fontWeight(.semibold)
                        .foregroundColor(.green)
                }
                Spacer()
                VStack(alignment: .center, spacing: 2) {
                    HStack(spacing: 4) {
                        Circle().fill(.blue).frame(width: 8, height: 8)
                        Text("Verified")
                            .font(.caption)
                    }
                    Text("\(nodePool.verifiedCount)")
                        .font(.title3)
                        .fontWeight(.semibold)
                        .foregroundColor(.blue)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 4) {
                        Circle().fill(.gray).frame(width: 8, height: 8)
                        Text("Total")
                            .font(.caption)
                    }
                    Text("\(nodePool.totalNodeCount)")
                        .font(.title3)
                        .fontWeight(.semibold)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.vertical, 4)

            HStack {
                Text("Pool Health")
                Spacer()
                Text(poolHealthDescription)
                    .foregroundColor(poolHealthColor)
            }
        } header: {
            Text("Pool Status")
        }
        }
    }

    /// Refresh Pool, Clear Pool, Reconnect, and the way into Connection Settings.
    @ViewBuilder
    private var actionsSection: some View {
        // Actions Section (pool refresh/clear only apply in automatic mode;
        // Reconnect is useful in every mode)
        Section {
            if isAutomaticNodeSelection {
                Button {
                    Task {
                        await nodePool.refreshPool()
                    }
                } label: {
                    HStack {
                        Text("Refresh Pool")
                        Spacer()
                        if nodePool.isRefreshing {
                            ProgressView()
                        }
                    }
                }
                .disabled(nodePool.isRefreshing || isReconnecting)

                Button(role: .destructive) {
                    showClearPoolConfirm = true
                } label: {
                    Text("Clear Connection Pool")
                }
                .disabled(nodePool.isRefreshing || isReconnecting)
            }

            Button {
                Task {
                    await reconnect()
                }
            } label: {
                HStack {
                    Text("Reconnect")
                    Spacer()
                    if isReconnecting {
                        ProgressView()
                    }
                }
            }
            .disabled(nodePool.isRefreshing || isReconnecting)

            NavigationLink {
                ConnectionSettingsView()
            } label: {
                Text("Connection Settings")
            }
        } header: {
            Text("Actions")
        } footer: {
            if let endpoint = nodePool.primaryEndpoint {
                Text("Primary: \(endpoint.host)")
            }
        }
    }

    /// Active Nodes and All Nodes, automatic mode only.
    @ViewBuilder
    private var nodeListSections: some View {
        // Node lists only make sense when the pool is discovering nodes;
        // in pinned mode there is nothing here but the pinned node itself.
        if isAutomaticNodeSelection {
        // Active Nodes Section
        Section {
            let activeNodes = nodeRecords.filter { $0.state == .active }
            if activeNodes.isEmpty {
                Text("No active nodes")
                    .foregroundColor(.secondary)
                    .italic()
            } else {
                ForEach(activeNodes) { record in
                    ConnectionNodeRow(
                        record: record,
                        isConnected: record.endpoint.url == nodeInfo.currentConnectedNode
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        UIPasteboard.general.string = record.endpoint.key
                        Haptics.success()
                        showToast("Node endpoint copied.")
                    }
                }
            }
        } header: {
            HStack {
                Circle().fill(.green).frame(width: 8, height: 8)
                Text("Active Nodes")
                Spacer()
                Text("\(nodePool.activeCount)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }

        // All Nodes Section
        Section {
            let sortedNodes = nodeRecords.sorted { a, b in
                // Sort by state priority: active > verified > profiled > candidate > suspect > quarantined
                if a.state.rawValue != b.state.rawValue {
                    return a.state.rawValue > b.state.rawValue
                }
                // Then by latency (lower is better)
                let aLatency = a.health.latencyMs.value ?? a.health.globalLatencyMs.value ?? 9999
                let bLatency = b.health.latencyMs.value ?? b.health.globalLatencyMs.value ?? 9999
                return aLatency < bLatency
            }

            if sortedNodes.isEmpty {
                Text("No nodes discovered")
                    .foregroundColor(.secondary)
                    .italic()
            } else {
                ForEach(sortedNodes) { record in
                    AllNodesRow(record: record)
                }
            }
        } header: {
            HStack {
                Image(systemName: "server.rack")
                    .font(.caption)
                Text("All Nodes")
                Spacer()
                Text("\(nodeRecords.count)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        }
    }

    /// True when node selection is Automatic Scan (empty trusted node address), i.e. the
    /// gRPC node pool is actually discovering and picking nodes. A non-empty address
    /// (default recommended node, a saved entry, or free-text custom) pins the app to
    /// that single node via NodeRegistry.setTrustedNode, so pool status is meaningless.
    private var isAutomaticNodeSelection: Bool {
        settingsViewModel.settings.trustedNodeAddress
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
    }

    private var poolHealthDescription: String {
        switch nodePool.poolHealth {
        case .healthy: return "Healthy"
        case .degraded: return "Degraded"
        case .critical: return "Critical"
        case .failed: return "Failed"
        }
    }

    private var poolHealthColor: Color {
        switch nodePool.poolHealth {
        case .healthy: return .green
        case .degraded: return .orange
        case .critical: return .red
        case .failed: return .red
        }
    }

    private var statusColor: Color {
        switch chatService.connectionStatus {
        case .connected:
            return KasiaAPIClient.shared.isDpiSuspected
                ? Color(red: 0.0, green: 0.50, blue: 0.0)
                : .green
        case .connecting:
            return .orange
        case .disconnected:
            return .red
        }
    }

    private var connectedNodeRecord: NodeRecord? {
        guard let primary = nodePool.primaryEndpoint else { return nil }
        return nodeRecords.first { $0.endpoint.key == primary.key }
    }

    /// Node Status in the app's language (`ConnectionStatus.description` is English, for logs).
    private var nodeStatusText: Text {
        switch chatService.connectionStatus {
        case .connected: return Text("Connected")
        case .connecting: return Text("Connecting")
        case .disconnected: return Text("Disconnected")
        }
    }

    private var lastSyncText: String {
        if chatService.isSyncInProgress {
            return AppLocalization.string("In progress")
        }
        if let lastSync = chatService.lastSuccessfulSyncDate {
            return formatDate(lastSync)
        }
        return AppLocalization.string("Never")
    }

    private var lastSyncColor: Color {
        chatService.isSyncInProgress ? .orange : .secondary
    }

    private func extractHost(from url: String) -> String {
        guard let urlComponents = URLComponents(string: url),
              let host = urlComponents.host else {
            return url
        }
        return host
    }

    private func latencyColor(_ latency: Int) -> Color {
        if latency < 100 {
            return .green
        } else if latency < 200 {
            return .primary
        } else if latency < 500 {
            return .orange
        } else {
            return .red
        }
    }

    private func formatDistance(_ km: Double) -> String {
        if km < 100 {
            return "\(Int(km)) km"
        } else {
            let thousands = km / 1000
            return String(format: "%.1fk km", thousands)
        }
    }

    /// Made once, not on every redraw (audit 2026-12-10 L3); made again only when K's language changes.
    private static var relativeFormatter: RelativeDateTimeFormatter?

    private func formatDate(_ date: Date) -> String {
        let locale = AppLocalization.locale
        let formatter: RelativeDateTimeFormatter
        if let cached = Self.relativeFormatter, cached.locale == locale {
            formatter = cached
        } else {
            formatter = RelativeDateTimeFormatter()
            formatter.locale = locale
            formatter.unitsStyle = .abbreviated
            Self.relativeFormatter = formatter
        }
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func showToast(_ message: String, style: ToastStyle = .success) {
        let token = UUID()
        toastToken = token
        toastStyle = style
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }

    private func reconnect() async {
        isReconnecting = true
        defer { isReconnecting = false }

        let settings = AppSettings.load()

        AppLog.log("[ConnectionStatus] Starting reconnect via NodePoolService...")

        // Disconnect current subscription
        nodePool.disconnect()

        // Small delay to ensure clean disconnect
        try? await Task.sleep(nanoseconds: 500_000_000)

        // Reconnect via node pool
        do {
            try await nodePool.connect(network: settings.networkType)
            AppLog.log("[ConnectionStatus] Connected via NodePool, activeNodes=%d",
                  nodePool.activeNodeCount)

            // Small delay to let connections stabilize
            try? await Task.sleep(nanoseconds: 200_000_000)

            // Re-setup subscriptions
            AppLog.log("[ConnectionStatus] Setting up subscriptions...")
            await chatService.setupUtxoSubscriptionAfterReconnect()
            AppLog.log("[ConnectionStatus] Subscription setup complete, isSubscribed=%@",
                  chatService.isRpcSubscribed ? "true" : "false")

            // Refresh node list
            await reloadNodeRecords()
        } catch {
            AppLog.log("[ConnectionStatus] Reconnect failed: %@", error.localizedDescription)
        }
    }

    private func reloadNodeRecords() async {
        let records = await nodePool.allNodeRecords()
        // set only when something changed (audit 2026-12-10 L3); a list that can't be encoded is always set
        let signature = try? JSONEncoder().encode(records)
        if signature == nil || signature != nodeRecordsSignature {
            nodeRecords = records
            nodeRecordsSignature = signature
        }
    }

    /// The indexer's state, set only when it changed (audit 2026-12-10 L3).
    private func reloadIndexerState() async {
        let state = await KasiaAPIClient.shared.connectionState()
        if state != indexerState { indexerState = state }
    }

    private func refreshNodeRecordsContinuously() async {
        await reloadNodeRecords()
        await reloadIndexerState()
        // one request now, so the indexer's row says how it is, not how it was
        Task {
            await KasiaAPIClient.shared.checkIndexerNow()
            await reloadIndexerState()
        }

        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { break }
            // nothing read while K isn't active (audit 2026-12-10 L3)
            guard UIApplication.shared.applicationState == .active else { continue }
            await reloadNodeRecords()
            await reloadIndexerState()
        }
    }

    private var indexerStatusText: String {
        switch indexerState {
        case .connected:
            return AppLocalization.string("Connected")  // DPI has its own row; requests are working
        case .degraded: return AppLocalization.string("Degraded")
        case .disconnected: return AppLocalization.string("Disconnected")
        case .notSet: return AppLocalization.string("Not set")
        case nil: return AppLocalization.string("Checking…")
        }
    }

    private var indexerStatusColor: Color {
        switch indexerState {
        case .connected: return .green
        case .degraded: return .orange
        case .disconnected: return .red
        case .notSet, nil: return .gray
        }
    }
}

// MARK: - Connection Node Row (POOLS_v2)

private struct ConnectionNodeRow: View {
    let record: NodeRecord
    let isConnected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                // Connection indicator
                if isConnected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.caption)
                }

                // Origin indicator
                switch record.origin {
                case .userAdded:
                    Image(systemName: "star.fill")
                        // orange: yellow is lost on Light's white (audit 2026-12-10-6 L12)
                        .foregroundColor(.orange)
                        .font(.caption)
                case .seed:
                    Image(systemName: "shield.fill")
                        .foregroundColor(.blue)
                        .font(.caption)
                case .discovered:
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .foregroundColor(.secondary)
                        .font(.caption)
                case .publicFallback:
                    Image(systemName: "globe")
                        .foregroundColor(.teal)
                        .font(.caption)
                }

                Text(verbatim: record.endpoint.key)
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(1)

                Spacer()

                Text(record.state.displayName)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(stateColor.opacity(0.2))
                    .foregroundColor(stateColor)
                    .clipShape(Capsule())
            }

            HStack(spacing: 8) {
                // Origin label
                Text(record.origin.displayName)
                    .font(.caption2)
                    .foregroundColor(originColor)

                // Latency
                if let latency = record.health.latencyMs.value ?? record.health.globalLatencyMs.value {
                    Text("\(Int(latency))ms")
                        .font(.caption)
                        .foregroundColor(latencyColor(Int(latency)))
                }

                // Geo distance
                if let distKm = record.profile.geoDistanceKm {
                    Text(formatDistance(distKm))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                // Country code
                if let cc = record.profile.countryCode {
                    Text(cc)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                // DPI check failed
                if record.profile.peerInfoOk == false {
                    HStack(spacing: 2) {
                        Image(systemName: SystemSymbol.name("network.slash", else: "wifi.slash"))
                            .font(.caption2)
                        Text("DPI")
                            .font(.caption2)
                    }
                    .foregroundColor(.red)
                }

                // Success/failure counts
                if record.health.consecutiveSuccesses > 0 {
                    Text("\(record.health.consecutiveSuccesses)✓")
                        .font(.caption)
                        .foregroundColor(.green)
                }
                if record.health.consecutiveFailures > 0 {
                    Text("\(record.health.consecutiveFailures)✗")
                        .font(.caption)
                        .foregroundColor(.orange)
                }

                Spacer()

                // DAA score (if available)
                if let daa = record.profile.virtualDaaScore {
                    Text("DAA: \(formatDaa(daa))")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var stateColor: Color {
        switch record.state {
        case .active: return .green
        case .verified: return .blue
        case .profiled: return .orange
        case .candidate: return .gray
        case .suspect: return .red
        case .quarantined: return .red
        }
    }

    private var originColor: Color {
        switch record.origin {
        case .userAdded: return .yellow
        case .seed: return .blue
        case .discovered: return .secondary
        case .publicFallback: return .teal
        }
    }

    private func latencyColor(_ latency: Int) -> Color {
        if latency < 100 {
            return .green
        } else if latency < 200 {
            return .primary
        } else if latency < 500 {
            return .orange
        } else {
            return .red
        }
    }

    /// Built once, not on every redraw (audit 2026-12-10-2 L16).
    private static let daaFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        return formatter
    }()

    private func formatDaa(_ daa: UInt64) -> String {
        Self.daaFormatter.string(from: NSNumber(value: daa)) ?? "\(daa)"
    }

    private func formatDistance(_ km: Double) -> String {
        if km < 100 {
            return "\(Int(km))km"
        } else {
            let thousands = km / 1000
            return String(format: "%.1fk km", thousands)
        }
    }
}

// MARK: - All Nodes Row (Compact)

private struct AllNodesRow: View {
    let record: NodeRecord

    var body: some View {
        HStack(spacing: 8) {
            // State indicator
            Circle()
                .fill(stateColor)
                .frame(width: 8, height: 8)

            // Origin indicator
            switch record.origin {
            case .userAdded:
                Image(systemName: "star.fill")
                    // orange: yellow is lost on Light's white (audit 2026-12-10-6 L12)
                    .foregroundColor(.orange)
                    .font(.caption2)
            case .seed:
                Image(systemName: "shield.fill")
                    .foregroundColor(.blue)
                    .font(.caption2)
            case .discovered:
                EmptyView()
            case .publicFallback:
                Image(systemName: "globe")
                    .foregroundColor(.teal)
                    .font(.caption2)
            }

            // Host:port
            Text(verbatim: record.endpoint.isWebSocket ? record.endpoint.url : "\(record.endpoint.host):\(record.endpoint.port)")
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1)

            Spacer()

            // Country code
            if let cc = record.profile.countryCode {
                Text(cc)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            // Geo distance
            if let distKm = record.profile.geoDistanceKm {
                Text(formatDistance(distKm))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            // DPI check failed
            if record.profile.peerInfoOk == false {
                Image(systemName: SystemSymbol.name("network.slash", else: "wifi.slash"))
                    .font(.caption2)
                    .foregroundColor(.red)
            }

            // Latency
            if let latency = record.health.latencyMs.value ?? record.health.globalLatencyMs.value {
                Text("\(Int(latency))ms")
                    .font(.caption2)
                    .foregroundColor(latencyColor(Int(latency)))
            }

            // State badge
            Text(record.state.displayName)
                .font(.caption2)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(stateColor.opacity(0.2))
                .foregroundColor(stateColor)
                .clipShape(Capsule())
        }
        .padding(.vertical, 2)
    }

    private var stateColor: Color {
        switch record.state {
        case .active: return .green
        case .verified: return .blue
        case .profiled: return .orange
        case .candidate: return .gray
        case .suspect: return .red
        case .quarantined: return .red
        }
    }

    private func latencyColor(_ latency: Int) -> Color {
        if latency < 100 {
            return .green
        } else if latency < 200 {
            return .primary
        } else if latency < 500 {
            return .orange
        } else {
            return .red
        }
    }

    private func formatDistance(_ km: Double) -> String {
        if km < 100 {
            return "\(Int(km))km"
        } else {
            let thousands = km / 1000
            return String(format: "%.1fk km", thousands)
        }
    }
}

#Preview {
    SettingsView()
        .environmentObject(WalletManager.shared)
        .environmentObject(SettingsViewModel())
        .environmentObject(PushNotificationManager.shared)
        .environmentObject(ContactsManager.shared)
        .environmentObject(ChatService.shared)
}

/// Settings > Storage > Nextcloud tab: connect/disconnect the user's own Nextcloud server,
/// plus start-folder choice and contact backup. Renders bare Sections (no Form of its own) so
/// the Storage page can embed it directly in its Form.
/// Credentials are verified against the OCS user endpoint before being stored in the Keychain
/// (see NextcloudService). The connected account powers the chat attach picker's
/// "From Nextcloud" flow (photos/videos sent as public share links).
struct NextcloudSettingsView: View {
    @ObservedObject private var service = NextcloudService.shared
    // Restore runs on this singleton behind the blocking modal (presented by SettingsView's
    // fullScreenCover, which covers this pushed page too); this view only starts it.

    @State private var serverInput = ""
    @State private var usernameInput = ""
    @State private var appPasswordInput = ""
    @State private var isConnecting = false
    @State private var errorMessage: String?
    @State private var showDisconnectConfirm = false
    @State private var showStartFolderPicker = false
    /// Nil while the look runs: "No backup on this server yet" only once the server said so (audit 2026-12-10-5 L6).
    @State private var backupLookup: NextcloudService.BackupLookup?
    @State private var isBackingUp = false
    @State private var showBackupFolderPicker = false
    @State private var backupStatusMessage: String?
    @State private var backupErrorMessage: String?

    private var canConnect: Bool {
        !serverInput.trimmingCharacters(in: .whitespaces).isEmpty
            && !usernameInput.trimmingCharacters(in: .whitespaces).isEmpty
            && !appPasswordInput.trimmingCharacters(in: .whitespaces).isEmpty
            && !isConnecting
    }

    var body: some View {
        if service.isOffForTestnet {
            // Mainnet-only (see NextcloudService.isOffForTestnet): nothing to set up here, and
            // the mainnet connection is waiting, untouched, for the next mainnet launch.
            Form {
                Section {
                    Label("Nextcloud is off while Testnet is on.", systemImage: "icloud.slash")
                }
            }
        } else {
            nextcloudForm
        }
    }

    private var nextcloudForm: some View {
        // One concrete container (NOT a Group): presentation modifiers below — .sheet/.alert —
        // must attach to a single view. On a Group they replicate onto every child Section,
        // and the competing presentation attempts pop the whole settings navigation instead
        // of showing the folder picker.
        Form {
            if let account = service.account {
                Section("Connected Account") {
                    HStack {
                        Text("Server")
                        Spacer()
                        Text(account.serverURL?.host ?? account.serverURLString)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    HStack {
                        Text("Username")
                        Spacer()
                        Text(account.username)
                            .foregroundColor(.secondary)
                    }
                    // a 401 during Automatic Sync: the app password was likely revoked, until reconnected (audit 2026-12-10-5 L6)
                    if service.authFailed {
                        Label("Nextcloud no longer accepts K's app password, so Automatic Sync has stopped. Disconnect, then connect again with a new app password.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }
                Section {
                    Button {
                        showStartFolderPicker = true
                    } label: {
                        HStack {
                            Text("Start Folder")
                                .foregroundColor(.primary)
                            Spacer()
                            Text(account.defaultFolder ?? "All Files")
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                }
                Section {
                    // Custom binding: the setter must go through setAutoSyncEnabled so the
                    // choice is recorded as explicit (see NextcloudService's migration notes).
                    Toggle("Automatic Sync", isOn: Binding(
                        get: { service.autoBackupEnabled },
                        set: { service.setAutoSyncEnabled($0) }
                    ))

                    if let lastSynced = service.lastAutoSyncAt {
                        HStack {
                            Text("Last synced")
                            Spacer()
                            Text(lastSynced.formatted(date: .abbreviated, time: .shortened))
                                .foregroundColor(.secondary)
                                .font(.caption)
                        }
                    }

                    Button {
                        showBackupFolderPicker = true
                    } label: {
                        HStack {
                            Text("Backup Folder")
                                .foregroundColor(.primary)
                            Spacer()
                            Text(account.backupFolder ?? String(format: AppLocalization.string("%@ (default)"), NextcloudService.backupFolderName))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }

                    Button {
                        backUpNow()
                    } label: {
                        HStack {
                            Label("Back Up Contacts Now", systemImage: "arrow.up.doc")
                            Spacer()
                            if isBackingUp { ProgressView() }
                        }
                    }
                    .disabled(isBackingUp)

                    // three states: checking, none, or couldn't check with the reason (audit 2026-12-10-5 L6)
                    switch backupLookup {
                    case nil:
                        HStack {
                            Text("Checking…")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Spacer()
                            ProgressView()
                        }
                    case .found(let backupInfo)?:
                        if let modified = backupInfo.modified {
                            HStack {
                                Text("Last backup")
                                Spacer()
                                Text("\(modified.formatted(date: .abbreviated, time: .shortened))\(backupInfo.size.map { " · \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))" } ?? "")")
                                    .foregroundColor(.secondary)
                                    .font(.caption)
                            }
                        }
                    case .missing?:
                        Text("No backup on this server yet.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    case .failed(let reason)?:
                        Text(verbatim: String(format: AppLocalization.string("Couldn't check for a backup: %@"), reason))
                            .font(.caption)
                            .foregroundColor(.orange)
                    }

                    if let backupStatusMessage {
                        Text(backupStatusMessage)
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                    if let backupErrorMessage {
                        Text(backupErrorMessage)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                } header: {
                    Text("Contact Backup")
                } footer: {
                    Text(accountWord("Only your contacts are backed up here, encrypted. Your messages and group chats come back with your seed phrase."))
                }

                Section {
                    Button("Disconnect", role: .destructive) {
                        showDisconnectConfirm = true
                    }
                }
            } else {
                Section {
                    TextField("cloud.example.com", text: $serverInput)
                        .keyboardType(.URL)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                    // Decision 3A: https-only. Bare hostnames are fine (normalizedServerURL
                    // defaults them to https); an explicit http:// is rejected inline here and
                    // again in connect() below.
                    if serverInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("http://") {
                        Text("Use https. Unencrypted connections are not supported.")
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                    TextField("Username", text: $usernameInput)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                    RevealableSecureField("App password", text: $appPasswordInput)
                } header: {
                    Text("Server")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }

                Section {
                    Button {
                        connect()
                    } label: {
                        HStack {
                            Spacer()
                            if isConnecting {
                                ProgressView()
                            } else {
                                Text("Connect")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(!canConnect)
                }
            }
        }
        // the app's panels, never system alerts (audit 2026-12-10-6 UI4)
        .panelQuestion("Disconnect Nextcloud", note: "The app password is removed from this device's Keychain. You can reconnect any time.",
                       isPresented: $showDisconnectConfirm, choices: [
                           .init(title: "Disconnect", icon: "xmark.icloud", isDestructive: true) {
                               service.disconnect()
                           },
                           .init(title: "Cancel", icon: "xmark"),
                       ])
        // The server didn't confirm the revoke: say so, and where to remove it by hand.
        .panelNotice("Couldn't Remove App Password", Binding(
            get: { service.appPasswordRevokeFailure },
            set: { if $0 == nil { service.clearRevokeFailure() } }
        ))
        .sheet(isPresented: $showStartFolderPicker) {
            NextcloudFolderSelectView { path in
                service.setDefaultFolder(path)
            }
        }
        .sheet(isPresented: $showBackupFolderPicker) {
            NextcloudFolderSelectView { path in
                service.setBackupFolder(path)
                // The backup lives per-folder — re-check what exists at the new destination.
                backupLookup = nil
                Task { backupLookup = await NextcloudService.shared.checkBackup() }
            }
        }
        .closesOnRoute { showStartFolderPicker = false; showBackupFolderPicker = false } // (audit 2026-12-10-2 M6)
        .task {
            guard service.isConnected else { return }
            backupLookup = await NextcloudService.shared.checkBackup()
        }
    }

    private func backUpNow() {
        guard !isBackingUp else { return }
        isBackingUp = true
        backupStatusMessage = nil
        backupErrorMessage = nil
        Task {
            do {
                // Merge-on-upload: reads the server's copy first, so a manual backup can never
                // undo another device's newer change, and it brings those changes in here.
                try await NextcloudService.shared.runBackup()
                backupLookup = await NextcloudService.shared.checkBackup()
                backupStatusMessage = AppLocalization.string("Contacts backed up.")
            } catch {
                backupErrorMessage = UserFacingError.message(for: error)
            }
            isBackingUp = false
        }
    }

    private func connect() {
        guard !isConnecting else { return }
        // Decision 3A: refuse cleartext servers outright instead of attempting a connection.
        if serverInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("http://") {
            // Translated here: it's shown with Text(String), as is (audit 2026-12-10-3 M12).
            errorMessage = AppLocalization.string("Use https. Unencrypted connections are not supported.")
            return
        }
        isConnecting = true
        errorMessage = nil
        Task {
            do {
                try await NextcloudService.shared.connect(
                    serverInput: serverInput,
                    username: usernameInput,
                    appPassword: appPasswordInput
                )
                appPasswordInput = ""
                // the `.task` look ran before there was an account: look now (audit 2026-12-10-5 L6)
                backupLookup = nil
                backupLookup = await NextcloudService.shared.checkBackup()
            } catch {
                errorMessage = UserFacingError.message(for: error)
            }
            isConnecting = false
        }
    }
}

// MARK: - Blocking restore progress modal

/// Full-screen modal shown while a chat-history restore runs (Nextcloud backup download or a
/// locally picked archive). Deliberately inescapable while running: SettingsView presents it via
/// a fullScreenCover whose binding setter is a no-op, interactive dismissal is disabled, and no
/// dismissing control is rendered until the restore reaches a terminal state. Interrupting a
/// restore midway can corrupt local chat state, so the only exits are Done (after success) or
/// Try Again / Close (after failure), all routed through BackupRestoreCoordinator.
struct ChatRestoreProgressModal: View {
    @ObservedObject private var coordinator = BackupRestoreCoordinator.shared

    var body: some View {
        ZStack {
            Color(.systemGroupedBackground)
                .ignoresSafeArea()

            VStack(spacing: 20) {
                switch coordinator.phase {
                case .idle, .running:
                    runningContent
                case .success(let conversations, let messages, let filledSent):
                    successContent(conversations: conversations, messages: messages, filledSent: filledSent)
                case .failure(let message):
                    failureContent(message: message)
                }
            }
            .padding(28)
            .frame(maxWidth: 340)
            .background(glassBackground(cornerRadius: 24))
            .padding(.horizontal, 24)
        }
        .interactiveDismissDisabled(true)
    }

    @ViewBuilder
    private var runningContent: some View {
        Image(systemName: "arrow.down.doc")
            .font(.scaled(size: 38, weight: .medium))
            .foregroundColor(.accentColor)

        Text("Restoring Backup")
            .font(.title3.weight(.semibold))

        VStack(spacing: 10) {
            ProgressView(value: coordinator.fraction)
                .progressViewStyle(.linear)
                .tint(.accentColor)
                .animation(.easeInOut(duration: 0.25), value: coordinator.fraction)

            HStack {
                Text(AppLocalization.string(coordinator.stageText))
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 12)
                Text("\(Int(coordinator.fraction * 100))%")
                    .font(.footnote.monospacedDigit())
                    .foregroundColor(.secondary)
            }
        }

        Text("Please keep the app open. Leaving now could corrupt your chat history.")
            .font(.caption)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
    }

    @ViewBuilder
    private func successContent(conversations: Int, messages: Int, filledSent: Int) -> some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.scaled(size: 44))
            .foregroundColor(.green)

        Text("Restore Complete")
            .font(.title3.weight(.semibold))

        Text(successMessage(conversations: conversations, messages: messages, filledSent: filledSent))
            .font(.subheadline)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)

        Button {
            coordinator.dismiss()
        } label: {
            Text("Done")
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity)
        }
        .foregroundColor(.black)
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }

    @ViewBuilder
    private func failureContent(message: String) -> some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .font(.scaled(size: 44))
            .foregroundColor(.orange)

        Text("Restore Failed")
            .font(.title3.weight(.semibold))

        Text(message)
            .font(.subheadline)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)

        VStack(spacing: 10) {
            Button {
                coordinator.retry()
            } label: {
                Text("Try Again")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }
            .foregroundColor(.black)
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            Button {
                coordinator.dismiss()
            } label: {
                Text("Close")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
    }

    private func successMessage(conversations: Int, messages: Int, filledSent: Int) -> String {
        var text = String(format: AppLocalization.string("Restored %lld messages from %lld chats."), messages, conversations)
        if filledSent > 0 {
            text += " " + String(format: AppLocalization.string("Filled %lld sent messages."), filledSent)
        }
        return text
    }
}

// MARK: - Wipe-and-resync coordinator (blocking progress modal)

/// Owns an incoming-message wipe-and-resync from tap to terminal state, independent
/// of any view's lifetime - the exact ownership pattern of `BackupRestoreCoordinator`.
/// Interrupting the flow between the wipe and the re-fetch would leave chats emptied without
/// their history restored, so the Settings hierarchy only OBSERVES this singleton: the resync
/// `Task` is held here, never by a view, and while `phase == .running` an inescapable
/// fullScreenCover (`IncomingResyncProgressModal`) is presented whose only exits are the
/// modal's own Done / Try Again / Close buttons.
@MainActor
final class IncomingResyncCoordinator: ObservableObject {
    static let shared = IncomingResyncCoordinator()
    private init() {}

    enum Scope: Equatable {
        /// Every known 1:1 chat.
        case all
        /// Only the picked contacts' chats (addresses from the chat picker).
        case contacts([String])
    }

    enum Phase: Equatable {
        case idle
        case running
        case success(chats: Int, messages: Int)
        case failure(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// 0...1, monotonic. Stage weights mirror the restore modal's pattern: wipe 0-10%,
    /// handshake re-fetch 10-20%, payment re-fetch 20-30%, per-chat contextual re-fetch 30-95%
    /// (the bar advances one chat at a time), finalize 95-100%.
    @Published private(set) var fraction: Double = 0
    @Published private(set) var stageText: String = ""

    var isRunning: Bool { phase == .running }
    var isPresentingModal: Bool { phase != .idle }

    /// Kept so Try Again after a failure reruns the exact same scope (the flow is idempotent:
    /// re-wiping already-wiped chats is a no-op and every fetch dedupes by txId).
    private var lastScope: Scope?
    /// Held by the singleton (not a view) so navigation or sheet churn cannot cancel it.
    private var resyncTask: Task<Void, Never>?

    func start(scope: Scope) {
        guard !isRunning else { return }
        lastScope = scope
        fraction = 0
        stageText = "Preparing..."
        phase = .running
        resyncTask = Task { [weak self] in
            await self?.run(scope)
        }
    }

    /// Reruns the failed resync with the same scope. Only valid from the failure state.
    func retry() {
        guard case .failure = phase, let lastScope else { return }
        phase = .idle
        start(scope: lastScope)
    }

    /// Leaves the modal. Only honored from a terminal state; a running resync cannot be dismissed.
    func dismiss() {
        guard !isRunning else { return }
        phase = .idle
        fraction = 0
        stageText = ""
    }

    private func run(_ scope: Scope) async {
        do {
            let contacts: [String]?
            switch scope {
            case .all:
                contacts = nil
            case .contacts(let picked):
                contacts = picked
            }
            let summary = try await ChatService.shared.wipeAndResyncIncomingMessages(contacts: contacts) { [weak self] event in
                self?.apply(event)
            }
            fraction = 1.0
            stageText = "Done"
            phase = .success(chats: summary.chats, messages: summary.messages)
        } catch {
            phase = .failure(UserFacingError.message(for: error))
        }
    }

    private func apply(_ event: ChatService.IncomingResyncEvent) {
        switch event {
        case .wiping:
            advance(to: 0.05, stage: "Wiping incoming messages...")
        case .fetchingHandshakes:
            advance(to: 0.12, stage: "Re-fetching handshakes...")
        case .fetchingPayments:
            advance(to: 0.22, stage: "Re-fetching payments...")
        case .syncingChats(let done, let total):
            let f = total > 0 ? Double(done) / Double(total) : 1.0
            advance(to: 0.30 + 0.65 * f, stage: String(format: AppLocalization.string("Re-syncing... %lld of %lld chats"), done, total))
        case .finalizing:
            advance(to: 0.96, stage: "Finishing up...")
        }
    }

    /// Monotonic progress: overlapping async reports can never move the bar backwards.
    private func advance(to value: Double, stage: String) {
        fraction = max(fraction, min(value, 1.0))
        stageText = stage
    }
}

// MARK: - Blocking wipe-and-resync progress modal

/// Full-screen modal shown while a wipe-and-resync runs. Deliberately inescapable
/// while running, exactly like `ChatRestoreProgressModal`: presented via a fullScreenCover whose
/// binding setter is a no-op, interactive dismissal disabled, and no dismissing control rendered
/// until a terminal state. Leaving mid-flow would strand chats wiped but not yet re-synced.
struct IncomingResyncProgressModal: View {
    @ObservedObject private var coordinator = IncomingResyncCoordinator.shared

    var body: some View {
        ZStack {
            Color(.systemGroupedBackground)
                .ignoresSafeArea()

            VStack(spacing: 20) {
                switch coordinator.phase {
                case .idle, .running:
                    runningContent
                case .success(let chats, let messages):
                    successContent(chats: chats, messages: messages)
                case .failure(let message):
                    failureContent(message: message)
                }
            }
            .padding(28)
            .frame(maxWidth: 340)
            .background(glassBackground(cornerRadius: 24))
            .padding(.horizontal, 24)
        }
        .interactiveDismissDisabled(true)
    }

    @ViewBuilder
    private var runningContent: some View {
        Image(systemName: "arrow.triangle.2.circlepath")
            .font(.scaled(size: 38, weight: .medium))
            .foregroundColor(.accentColor)

        Text("Re-syncing Messages")
            .font(.title3.weight(.semibold))

        VStack(spacing: 10) {
            ProgressView(value: coordinator.fraction)
                .progressViewStyle(.linear)
                .tint(.accentColor)
                .animation(.easeInOut(duration: 0.25), value: coordinator.fraction)

            HStack {
                Text(AppLocalization.string(coordinator.stageText))
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 12)
                Text("\(Int(coordinator.fraction * 100))%")
                    .font(.footnote.monospacedDigit())
                    .foregroundColor(.secondary)
            }
        }

        Text("Please keep the app open. Leaving now could leave chats without their history.")
            .font(.caption)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
    }

    @ViewBuilder
    private func successContent(chats: Int, messages: Int) -> some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.scaled(size: 44))
            .foregroundColor(.green)

        Text("Re-sync Complete")
            .font(.title3.weight(.semibold))

        Text("Re-synced \(messages) incoming message\(pluralS(messages)) across \(chats) chat\(pluralS(chats)).")
            .font(.subheadline)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)

        Button {
            coordinator.dismiss()
        } label: {
            Text("Done")
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity)
        }
        .foregroundColor(.black)
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }

    @ViewBuilder
    private func failureContent(message: String) -> some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .font(.scaled(size: 44))
            .foregroundColor(.orange)

        Text("Re-sync Failed")
            .font(.title3.weight(.semibold))

        Text(message)
            .font(.subheadline)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)

        VStack(spacing: 10) {
            Button {
                coordinator.retry()
            } label: {
                Text("Try Again")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }
            .foregroundColor(.black)
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            Button {
                coordinator.dismiss()
            } label: {
                Text("Close")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
    }
}

// MARK: - Resync chat picker

/// Multi-select picker for the scoped wipe-and-resync: lists the wallet's 1:1 conversations in
/// chat-list order (group chats live in GroupChatService and are not covered by the incoming
/// wipe, so they are not offered). Hands the picked addresses back via `onConfirm`; the caller
/// starts the resync from the sheet's onDismiss so the blocking modal never races the sheet.
struct ResyncChatPickerView: View {
    @Environment(\.dismiss) private var dismiss
    let onConfirm: ([String]) -> Void

    @State private var conversations: [Conversation] = []
    @State private var selected: Set<String> = []

    var body: some View {
        NavigationStack {
            Group {
                if conversations.isEmpty {
                    Text("No chats to re-sync.")
                        .foregroundColor(.secondary)
                } else {
                    List {
                        Section {
                            ForEach(conversations) { conversation in
                                row(for: conversation)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Select Chats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(selected.count == conversations.count ? "Deselect All" : "Select All") {
                        if selected.count == conversations.count {
                            selected = []
                        } else {
                            selected = Set(conversations.map { $0.contact.address })
                        }
                    }
                    .disabled(conversations.isEmpty)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        let picked = Array(selected)
                        onConfirm(picked)
                        dismiss()
                    } label: {
                        Text("Re-sync \(selected.count) Chat\(pluralS(selected.count))")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                    .foregroundColor(.black)
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.isEmpty)
                }
            }
            .onAppear {
                // Snapshot once: this is a static picker, not a live chat list. Newest activity
                // first, matching the chat list's ordering.
                conversations = ChatService.shared.conversations.sorted { a, b in
                    switch (a.lastMessage?.timestamp, b.lastMessage?.timestamp) {
                    case let (da?, db?):
                        return da > db
                    case (.some, .none):
                        return true
                    case (.none, .some):
                        return false
                    default:
                        return ContactsManager.shared.displayName(for: a.contact) < ContactsManager.shared.displayName(for: b.contact)
                    }
                }
            }
        }
    }

    private func row(for conversation: Conversation) -> some View {
        let address = conversation.contact.address
        let isSelected = selected.contains(address)
        return Button {
            if isSelected {
                selected.remove(address)
            } else {
                selected.insert(address)
            }
        } label: {
            HStack(spacing: 12) {
                KNSAvatarView(
                    avatarURLString: nil,
                    fallbackText: ContactsManager.shared.displayName(for: conversation.contact),
                    size: 44,
                    contactAddress: address
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(ContactsManager.shared.displayName(for: conversation.contact))
                        .font(.headline)
                        .lineLimit(1)
                        .foregroundColor(.primary)
                    Text(address)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(isSelected ? .accentColor : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Cache

/// What the app is holding that it could fetch again, with a way to drop any of it.
///
/// Kept apart from the rest of Storage on purpose: message retention and cloud sync decide what
/// happens to things you would miss, and this page decides what happens to things you would not.
/// Nothing here is user data - see `CacheManager` for why each category qualifies.
struct CacheSettingsPage: View {
    @StateObject private var cache = CacheManager.shared
    @State private var pendingClear: CacheManager.Category?
    @State private var showClearAllConfirm = false
    /// The contact photos' bytes on this device, nil while measuring.
    @State private var contactPhotoBytes: Int64?
    @State private var confirmRemoveContactPhotos = false

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("Total")
                        .font(.headline)
                    Spacer()
                    if cache.isMeasuring && cache.totalBytes == 0 {
                        ProgressView()
                    } else {
                        Text(CacheManager.formatted(cache.totalBytes))
                            .font(.headline)
                            .monospacedDigit()
                    }
                }
            }

            Section("What's Cached") {
                ForEach(CacheManager.Category.allCases) { category in
                    Button {
                        pendingClear = category
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: category.systemImage)
                                .font(.scaled(size: 16, weight: .semibold))
                                .foregroundColor(.accentColor)
                                .frame(width: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(category.title)
                                    .foregroundColor(.primary)
                                Text(category.detail)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            Text(CacheManager.formatted(cache.sizes[category] ?? 0))
                                .font(.subheadline)
                                .monospacedDigit()
                                .foregroundColor(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // Nothing to clear reads better as a disabled row than as a button that
                    // opens a sheet to delete zero bytes.
                    .disabled((cache.sizes[category] ?? 0) <= 0)
                }
            }

            Section {
                Button(role: .destructive) {
                    showClearAllConfirm = true
                } label: {
                    Text("Clear All Cache")
                        .foregroundColor(.red)
                }
                .disabled(cache.totalBytes <= 0)
            }

            // Your own data, not cache: photos you assigned in Contacts. Their own section, with their
            // own button: clearing the cache never touches them.
            Section {
                HStack {
                    Label("Contact Photos", systemImage: "person.text.rectangle")
                    Spacer()
                    if let contactPhotoBytes {
                        Text(CacheManager.formatted(contactPhotoBytes))
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    } else {
                        ProgressView()
                    }
                }
                if (contactPhotoBytes ?? 0) > 0 {
                    Button(role: .destructive) {
                        confirmRemoveContactPhotos = true
                    } label: {
                        Text("Remove Contact Photos")
                            .foregroundColor(.red)
                    }
                }
            }
            .task { await measureContactPhotos() }
        }
        .navigationTitle("Cache & Photos")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await cache.refreshSizes() }
        .task { await cache.refreshSizes() }
        // Each asks in the app's panel (a half sheet before): what goes, then the choice; a tap
        // outside is Cancel.
        .panelQuestion("Remove Contact Photos?",
                       note: String(format: AppLocalization.string("Frees %@. Saved addresses keep their names; they show the avatar their owner set instead."),
                                    CacheManager.formatted(contactPhotoBytes ?? 0)),
                       isPresented: $confirmRemoveContactPhotos, choices: [
                           .init(title: "Remove", icon: "trash", isDestructive: true) {
                               AddressBookManager.shared.removeAllPhotos()
                               Task { await measureContactPhotos() }
                           },
                           Self.cancelChoice,
                       ])
        .panelQuestion(pendingClear.map { String(format: AppLocalization.string("Clear %@?"), $0.title) } ?? "",
                       note: pendingClear.map {
                           String(format: AppLocalization.string("%@ freed. %@"), CacheManager.formatted(cache.sizes[$0] ?? 0), $0.detail)
                       } ?? "",
                       isPresented: Binding(get: { pendingClear != nil }, set: { if !$0 { pendingClear = nil } }),
                       choices: [
                           .init(title: "Clear", icon: "trash", isDestructive: true) { [category = pendingClear] in
                               if let category { Task { await cache.clear(category) } }
                           },
                           Self.cancelChoice,
                       ])
        .panelQuestion("Clear All Cache?",
                       note: String(format: AppLocalization.string("Frees %@. Your messages, contacts and keys are not touched."), CacheManager.formatted(cache.totalBytes)),
                       isPresented: $showClearAllConfirm, choices: [
                           .init(title: "Clear All", icon: "trash", isDestructive: true) { Task { await cache.clearAll() } },
                           Self.cancelChoice,
                       ])
    }

    private static var cancelChoice: FloatingActionMenu.Item { .init(title: "Cancel", hint: "Leave everything as it is.", icon: "xmark") }

    private func measureContactPhotos() async {
        contactPhotoBytes = await Task.detached(priority: .utility) {
            AddressBookManager.photosBytesOnDevice()
        }.value
    }
}
