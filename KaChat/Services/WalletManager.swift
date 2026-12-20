import Foundation
import Intents
import CryptoKit
import P256K
import UIKit
import UserNotifications

struct SavedAccountSummary: Identifiable, Equatable, Codable {
    var alias: String
    let publicAddress: String
    let publicKey: String

    var id: String { publicAddress }

    var displayAlias: String {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Saved Account" : trimmed
    }

    var shortPublicAddress: String {
        guard publicAddress.count > 16 else { return publicAddress }
        return "\(publicAddress.prefix(10))...\(publicAddress.suffix(6))"
    }

    var formattedPublicAddress: String {
        if publicAddress.contains(":") {
            return publicAddress
        }
        return "kaspa:\(publicAddress)"
    }

    /// Found by its keys alone; signing in to it fills in the rest.
    init(alias: String, publicAddress: String) {
        self.alias = alias
        self.publicAddress = publicAddress
        self.publicKey = ""
    }

    init(wallet: Wallet) {
        self.alias = wallet.alias
        self.publicAddress = wallet.publicAddress
        self.publicKey = wallet.publicKey
    }
}

/// Identity derivation-path family of the wallet a seed phrase was imported from - the
/// KasWare-style "which wallet is this seed from?" selection. Different Kaspa wallets put the
/// same seed's funds and KNS domains on different BIP32 branches; picking the right family at
/// import is what lets KaChat find them. Rules replicated exactly from KasWare's
/// ADDRESS_TYPES/RESTORE_WALLETS constants and its `hd-keyring.ts` `_pubkeyFromIndex` derivation
/// switch (see external reference /Users/restosaved/extension):
///
/// - `kaspaStandard`: m/44'/111111'/0'/0/{i} (receive chain, normal final index). KaChat's own
///   family, also KasWare, Kaspium, Core Golang CLI, OKX and Ledger seed imports.
/// - `kaspaLegacy972`: m/44'/972/0'/0'/{i'} - Kaspanet Web Wallet and KDX. NOTE: 972 is
///   deliberately NOT hardened (KasWare's hdPath string "m/44'/972/0'" has no apostrophe on 972
///   and their keyring derives it normally), while the change level and the final index ARE
///   hardened ("m/44'/972/0'/${dType}'/${i}'").
/// - `chainge`: m/44'/111111'/0'/0' - a single hardened leaf; Chainge wallets have exactly ONE
///   address per seed, so no index scanning applies (only index 0 exists).
/// - `oneKey`: the standard m/44'/111111'/0'/0/{i} key, then a BIP340 taproot-style tweak:
///   negate the private key if its compressed pubkey has an odd Y (0x03 prefix), then add
///   taggedHash("TapTweak", xOnlyPubkey) mod n. Address comes from the tweaked key.
///
/// Raw values are persisted (UserDefaults, keyed per derived address) - do not rename cases.
enum WalletSourceFamily: String, Codable, CaseIterable {
    case kaspaStandard
    case kaspaLegacy972
    case chainge
    case oneKey

    /// True when the family has a whole receive chain to scan; false for single-address
    /// families (Chainge), where only index 0 exists.
    var supportsIndexScan: Bool {
        self != .chainge
    }

    /// How import names this wallet type. Standard covers KaChat, KasWare, Kaspium, Kastle,
    /// Core Golang CLI, OKX and Ledger, which all use the same addresses.
    var displayName: String {
        switch self {
        case .kaspaStandard: return AppLocalization.string("Standard Kaspa Wallet")
        case .kaspaLegacy972: return "KDX / Kaspanet Web"
        case .chainge: return "Chainge"
        case .oneKey: return "OneKey"
        }
    }

    /// How many addresses import's auto-detect checks. The standard chain keeps the depth of one
    /// page of the chatting address picker; the others only have to be recognised.
    var importSearchDepth: Range<Int> {
        switch self {
        case .kaspaStandard: return 0..<50
        case .kaspaLegacy972, .oneKey: return 0..<20
        case .chainge: return 0..<1
        }
    }
}

/// Which wallet type and address an import should open.
struct ImportAccountChoice: Equatable {
    var family: WalletSourceFamily = .kaspaStandard
    var index = 0
}

/// An address import's auto-detect looked at (`WalletManager.findImportAccounts`).
struct ImportAccountCandidate: Identifiable, Equatable {
    let family: WalletSourceFamily
    let index: Int
    let address: String
    var balanceSompi: UInt64 = 0
    var hasHistory = false

    var choice: ImportAccountChoice { ImportAccountChoice(family: family, index: index) }
    var id: String { "\(family.rawValue)-\(index)" }
}

/// One scanned identity-chain slot from `WalletManager.scanChattingAddressCandidates` - the
/// import wizard's "Change Chatting Address" picker lists the interesting ones (balance or
/// domains), always including index 0.
struct ChattingAddressCandidate: Identifiable, Equatable {
    let index: Int
    let address: String
    let balanceSompi: UInt64
    /// .kachat names (active or in grace) where the registry is live - listed first.
    var kachatNames: [OwnedServiceName] = []

    var id: Int { index }

    var nameCount: Int { kachatNames.count }

    /// The one name to show on the row when there is exactly one.
    var onlyName: String? {
        guard nameCount == 1 else { return nil }
        return kachatNames.first?.display
    }

    var shortAddress: String {
        guard address.count > 16 else { return address }
        return "\(address.prefix(10))...\(address.suffix(6))"
    }
}

@MainActor
final class WalletManager: ObservableObject {
    static let shared = WalletManager()

    @Published var currentWallet: Wallet? {
        // which kind of account it is, known before anything hears of it
        willSet { WalletOnly.activate(newValue?.publicAddress) }
    }
    @Published var isLoading = true
    /// True while `switchToSavedAccount` runs: it logs out, then signs in, and between the two
    /// the sign-in screen flashed up for a moment (owner, 2026-11-25: "it should be a seamless
    /// transfer to another profile"). `ContentView` shows the loading globe for that gap instead.
    @Published private(set) var isSwitchingAccount = false
    private var isLoggingOut = false
    @Published var error: KasiaError?
    /// When `refreshBalance` last finished for which address, so the half-dozen callers that
    /// fire together on a tab switch share one network round trip.
    private var lastBalanceRefresh: (address: String, at: Date, total: UInt64)?
    /// The stored wallet whose keys this device does not hold - see `WalletRecoveryView`. Set
    /// only when both the private key and the seed were looked up and found absent, never on
    /// a lookup that merely failed.
    @Published private(set) var walletNeedingKeyRecovery: Wallet?
    /// A saved account whose sign-in just failed because this device has no keys for it (its
    /// snapshot is from another phone). The accounts screen answers with the recovery sheet -
    /// "enter its recovery phrase" - instead of a bare error (the state after an iPhone restore,
    /// for every account that was not the active one).
    @Published private(set) var savedAccountNeedingKeys: SavedAccountSummary?

    func clearSavedAccountNeedingKeys() { savedAccountNeedingKeys = nil }
    /// Why the last saved-account sign-in failed. Held here rather than on the accounts screen:
    /// `loadWallet` shows the loading screen, which replaces the accounts screen, so a message
    /// kept there was lost with it. The rebuilt screen shows it.
    @Published private(set) var signInFailureMessage: String?

    func clearSignInFailure() { signInFailureMessage = nil }
    @Published private(set) var isLoggedOut = false
    @Published private(set) var savedAccounts: [SavedAccountSummary] = []
    /// Set by `CreateWalletView` once the user has reviewed their seed phrase and checked "I have
    /// written down my seed phrase...", and by `ImportWalletView` when importing an existing
    /// account - lets the main app show the Welcome Guide automatically after onboarding, whether
    /// the account was freshly created or imported. Deliberately NOT set by
    /// wallet creation itself, which returns well before the seed phrase has actually
    /// been shown/acknowledged - setting it there would let the guide launch before the user has
    /// had a chance to write anything down. The onboarding views set it *before* the commit call
    /// (see `CreateWalletView`/`ImportWalletView`) so it's already true when `MainTabView` first
    /// appears. Transient/in-memory only (not persisted): the first view to notice it
    /// (`MainTabView`) is expected to flip it back to `false` immediately after presenting the
    /// guide, so this is a one-shot signal, not a flag.
    @Published var justCreatedNewWallet = false

    /// True from the moment creation starts generating a brand-new wallet until
    /// `CreateWalletView`'s "Continue to App" button clears it (after the user confirms they've
    /// written down the seed phrase) - `ContentView`/`LaunchRouter` treat this as "stay on
    /// onboarding" even though `currentWallet` is already non-nil by then, closing the race where
    /// `currentWallet` (set inside `importWallet`, well before the seed-phrase screen is shown or
    /// confirmed) would otherwise let top-level routing jump straight to `MainTabView` and tear
    /// down the seed-phrase screen before the user ever saw it. Never set for `importWallet`
    /// (typing in an existing phrase needs no review step). Transient/in-memory only, like
    /// `justCreatedNewWallet`.
    @Published var isAwaitingSeedPhraseConfirmation = false

    /// True only when the current session began with a seed IMPORT (`ImportWalletView`), never a
    /// brand-new create - unlike `justCreatedNewWallet`, which both flows set. The Welcome Guide
    /// uses it to offer "Change Chatting Address" on the funding step: an imported seed may hold
    /// its real identity (KNS domains, funded chatting balance) at a nonzero derivation index,
    /// which is meaningless for a freshly generated seed. Set by `ImportWalletView` right before
    /// the import commits, cleared when the guide finishes (or the import fails). Transient/
    /// in-memory only, like `justCreatedNewWallet` - an app kill mid-wizard loses it, which just
    /// hides the option on the resumed run.
    @Published var justImportedWallet = false

    private let keychainService = KeychainService.shared
    private let bip39 = BIP39.shared
    private let nodePool = NodePoolService.shared
    private let balanceCachePrefix = "kachat_balance_cache_"
    private let logoutFlagKey = "kachat_session_logged_out"
    private let savedAccountsKey = "kachat_saved_accounts"
    /// Saved accounts this build couldn't read, written back unchanged (audit 2026-12-10-3 M1).
    private var unreadableSavedAccounts: [Data] = []

    private init() {
        LaunchTrace.startWatchdog()
        LaunchTrace.mark("WalletManager.init")
        // first: gets UserDefaults back under iOS's 4 MB limit before anything else writes
        DerivedAddressStore.prepare()
        Self.trimUserDefaults()
        ChatListSnapshotStore.removePlaintextSnapshots()
        LaunchTrace.mark("UserDefaults trimmed")
        savedAccounts = loadSavedAccountsFromStorage()
        recoverSavedAccounts()
        // a Secure Enclave decrypt on the launch path, for a log line only (audit 2026-12-10-4 H1)
        #if DEBUG
        logPrivateKeyStorageStatus()
        #endif
        Task {
            await loadWallet()
        }
    }

    /// Keeps the app's UserDefaults well under iOS's 4 MB limit - past it iOS refuses EVERY
    /// write the app makes, settings and chain bounds included (seen on a real device,
    /// 2026-10-20). Drops the chat-list snapshots (files now) and the payment-pool state no
    /// code has read since Payment Privacy was removed (6333dd3), and, if iOS refused those
    /// removals (the domain still over the limit), writes the trimmed domain back in one go.
    /// Until the domain is healthy it logs its size and largest keys on every launch.
    private static let defaultsTrimmedKey = "kachat_defaults_trimmed_v1"
    private static let deadDefaultsPrefixes = ["kachat_payment_pool_state_"]

    private static func trimUserDefaults() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: defaultsTrimmedKey), let id = Bundle.main.bundleIdentifier else { return }
        let snapshots = ChatListSnapshotStore.dropFromUserDefaults()
        var dropped = 0
        for key in (defaults.persistentDomain(forName: id) ?? [:]).keys
        where deadDefaultsPrefixes.contains(where: { key.hasPrefix($0) }) {
            defaults.removeObject(forKey: key)
            dropped += 1
        }
        guard var domain = defaults.persistentDomain(forName: id) else { return }
        // A refused removal leaves the key in place: replace the whole domain with the trimmed
        // copy - one write that is itself under the limit.
        let movedPrefixes = deadDefaultsPrefixes + ["kachat_chat_list_snapshot_", "kachat_spending_derived_addresses_"]
        let refused = domain.keys.filter { key in movedPrefixes.contains { key.hasPrefix($0) } }
        if !refused.isEmpty {
            refused.forEach { domain.removeValue(forKey: $0) }
            defaults.setPersistentDomain(domain, forName: id)
            AppLog.log("[WalletManager] UserDefaults refused %d removals; rewrote the trimmed domain", refused.count)
        }
        let after = defaults.persistentDomain(forName: id) ?? [:]
        func size(_ value: Any) -> Int {
            (try? PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0).count) ?? 0
        }
        let total = size(after)
        let largest = after.map { ($0.key, size($0.value)) }.sorted { $0.1 > $1.1 }.prefix(8)
            .map { "\($0.0)=\($0.1 / 1024)KB" }.joined(separator: ", ")
        AppLog.log("[WalletManager] UserDefaults %d KB after trimming (dropped %d snapshots and %d dead keys). Largest: %@",
                   total / 1024, snapshots, dropped, largest)
        if total < 2_500_000 {
            defaults.set(true, forKey: defaultsTrimmedKey)
        }
    }

    // MARK: - Public Methods

    /// Portfolio and Cold Storage follow the signed-in account, as in KaPay (they came over with
    /// phase 2 but this call didn't, so Portfolio had no active portfolio and Import CSV failed,
    /// 2026-11-21). PortfolioManager first: it seeds "Portfolio 1", which the view model's ledger
    /// load back-fills into. The view model itself is made only when Portfolio (or something
    /// using its price) first opens: `walletDidChange` keeps the address for it and never makes
    /// it, so launch sends no CoinGecko requests.
    private func setPortfolioAndColdStorageWallet(_ address: String?) {
        ColdStorageManager.shared.setCurrentWallet(address)
        MultisigManager.shared.setCurrentWallet(address)
        PortfolioManager.shared.setCurrentWallet(address)
        PortfolioViewModel.walletDidChange(address)
    }

    func loadWallet(force: Bool = false) async {
        isLoading = true
        defer { isLoading = false }

        do {
            LaunchTrace.mark("loadWallet: reading wallet record")
            // Try to load from keychain first
            if let storedWallet = try keychainService.loadWallet() {
                let wallet = withSavedAlias(storedWallet)
                if UserDefaults.standard.bool(forKey: logoutFlagKey), !force {
                    updateSavedAccounts(from: wallet)
                    currentWallet = nil
                    isLoggedOut = true
                    ContactsManager.shared.setActiveWalletAddress(nil)
                    await MessageStore.shared.setCurrentWallet(nil)
                    GroupChatService.shared.setCurrentWallet(nil)
                    PublicChatService.shared.setCurrentWallet(nil)
                    setPortfolioAndColdStorageWallet(nil)
                    KaPostsFollowStore.shared.setCurrentWallet(nil)
                    KaPostsModerationStore.shared.setCurrentWallet(nil)
                    NextcloudService.shared.setCurrentWallet(nil)
                    SharedDataManager.syncWalletAddressForExtension()
        NotificationCenter.default.post(name: .settingsDidChange, object: nil)
                    SharedDataManager.setPrivateKeyAvailable(false)
                    return
                }

                UserDefaults.standard.removeObject(forKey: logoutFlagKey)
                isLoggedOut = false
                LaunchTrace.mark("loadWallet: key material check")
                // The active slot's key and words, read once and passed along: each read is a Secure
                // Enclave decrypt on the main actor before the first screen (audit 2026-12-10-4 H1).
                var material = readActiveKeyMaterial()
                // A readable snapshot of this account (filed on this phone) puts its keys back
                // first: the recovery screen is only for keys that are really gone, and its
                // Remove would erase a snapshot that could still have restored them.
                if case .missing = material.status {
                    switch restoreKeysFromSnapshot(for: wallet) {
                    case .restored:
                        // the slot was just written: read what's there now
                        material = readActiveKeyMaterial()
                    case .absent:
                        // The record survived but the keys did not (an iPhone restore, typically).
                        // Opening the app with an address that cannot sign or decrypt looked like a
                        // working wallet in which everything silently failed.
                        AppLog.log("%@", "[WalletManager] Wallet record present but no key material on this device; asking for the recovery phrase")
                        updateSavedAccounts(from: wallet)
                        walletNeedingKeyRecovery = wallet
                        currentWallet = nil
                        SharedDataManager.setPrivateKeyAvailable(false)
                        return
                    case .unreadable:
                        // Not known to be gone, so no recovery screen and its Remove: the sign-in
                        // screen, where tapping the account tries this again.
                        AppLog.log("%@", "[WalletManager] This account's snapshot can't be read right now; not treating its keys as gone")
                        updateSavedAccounts(from: wallet)
                        walletNeedingKeyRecovery = nil
                        currentWallet = nil
                        SharedDataManager.setPrivateKeyAvailable(false)
                        self.error = keysUnreadableError
                        signInFailureMessage = keysUnreadableError.localizedDescription
                        return
                    }
                }
                walletNeedingKeyRecovery = nil
                LaunchTrace.mark("loadWallet: reconcile")
                let canonicalWallet = walletOnCurrentNetwork(reconcileWalletWithLocalKeyMaterialIfNeeded(wallet, material: &material))
                updateSavedAccounts(from: canonicalWallet)
                LaunchTrace.mark("loadWallet: snapshot keys")
                snapshotStoredWalletIfPossible(material: material)
                LaunchTrace.mark("loadWallet: snapshot done")
                var updated = canonicalWallet
                if let cached = loadCachedBalance(for: canonicalWallet.publicAddress) {
                    updated.balanceSompi = cached
                }
                self.currentWallet = updated
                if hasNoSpendingState { owesDiscover = true }
                migrateSpendingBoundsIfNeeded()
                hideFirstAddressOnce()
                // K was deleted and put back (the keys stay in the Keychain), or this network is opened for the first time: the account's
                // other addresses are looked for, as an import does (2026-12-17)
                // owed until one gets through: K closed or offline in the middle of it starts it again next time
                if owesDiscover {
                    let owner = canonicalWallet.publicAddress
                    Task {
                        var isWhole = true
                        await self.discoverSpendingAddresses(onBalancesUnavailable: { isWhole = false })
                        if isWhole, self.currentWallet?.publicAddress == owner { self.owesDiscover = false }
                    }
                }
                ContactsManager.shared.setActiveWalletAddress(canonicalWallet.publicAddress)
                // reading the key is what lets the chat list snapshot below open (`cachedPrivateKey`):
                // the one read above, when it is this account's key (audit 2026-12-10-4 H1)
                if let key = material.privateKey, let keyPublicKey = material.privateKeyPublicKey,
                   keyPublicKey == canonicalWallet.publicKey {
                    cachedPrivateKey = (canonicalWallet.publicAddress, key)
                }
                _ = getPrivateKey()
                // a "Not confirmed" send's coins still lead this account's picks after a relaunch (audit 2026-12-10-6 MO5)
                ChatService.shared.loadUnknownOutcomeMarks(for: canonicalWallet.publicAddress)
                ChatService.shared.loadSpentOutpoints(for: canonicalWallet.publicAddress)
                ChatService.shared.loadChatListSnapshot(for: canonicalWallet.publicAddress)
                SharedDataManager.syncWalletAddressForExtension()
        NotificationCenter.default.post(name: .settingsDidChange, object: nil)
                SharedDataManager.setPrivateKeyAvailable(true)
                isLoading = false
                LaunchTrace.mark("loadWallet: wallet set, switching message store")
                // Switch MessageStore to this wallet's store
                await MessageStore.shared.setCurrentWallet(canonicalWallet.publicAddress)
                LaunchTrace.mark("loadWallet: services switched")
                GroupChatService.shared.setCurrentWallet(WalletOnly.isOn ? nil : canonicalWallet.publicAddress)
                PublicChatService.shared.setCurrentWallet(WalletOnly.isOn ? nil : canonicalWallet.publicAddress)
                setPortfolioAndColdStorageWallet(canonicalWallet.publicAddress)
                KaPostsFollowStore.shared.setCurrentWallet(WalletOnly.isOn ? nil : canonicalWallet.publicAddress)
                KaPostsModerationStore.shared.setCurrentWallet(WalletOnly.isOn ? nil : canonicalWallet.publicAddress)
                // Discover group invites for THIS account right away - switching accounts in-app
                // does not fire a scenePhase .active, so without this a group you were added to
                // under this account would not appear until the app was backgrounded/foregrounded.
                Task { await GroupChatService.shared.performCatchUpSync() }
                NextcloudService.shared.setCurrentWallet(canonicalWallet.publicAddress)
                LaunchTrace.mark("loadWallet: loading messages from store")
                await ChatService.shared.loadMessagesFromStoreIfNeeded(onlyIfEmpty: false)
                LaunchTrace.mark("loadWallet: done")
                Task { _ = try? await refreshBalance(force: true) }
                // this account's .kachat claims, loaded and driven: an in-app sign-in fires no scenePhase .active
                // (audit 2026-12-10-5 M3)
                if currentWallet != nil { KachatNamesActions.shared.resume() }
                return
            }

            // No stored wallet - clear logout state and return to onboarding.
            isLoggedOut = false
            currentWallet = nil
            UserDefaults.standard.removeObject(forKey: logoutFlagKey)
            ContactsManager.shared.setActiveWalletAddress(nil)
            await MessageStore.shared.setCurrentWallet(nil)
            GroupChatService.shared.setCurrentWallet(nil)
            PublicChatService.shared.setCurrentWallet(nil)
            setPortfolioAndColdStorageWallet(nil)
            KaPostsFollowStore.shared.setCurrentWallet(nil)
            KaPostsModerationStore.shared.setCurrentWallet(nil)
            NextcloudService.shared.setCurrentWallet(nil)
            SharedDataManager.syncWalletAddressForExtension()
        NotificationCenter.default.post(name: .settingsDidChange, object: nil)
            SharedDataManager.setPrivateKeyAvailable(false)
        } catch {
            self.error = .keychainError(error.localizedDescription)
        }
    }

    /// Does NOT set `justCreatedNewWallet` - that fires later, once the caller (`CreateWalletView`)
    /// confirms the user has actually reviewed and acknowledged their seed phrase, not the instant
    /// the wallet is generated (which happens before the seed-phrase screen is even shown). Sets
    /// `isAwaitingSeedPhraseConfirmation` *before* `importWallet` runs (rather than after it
    /// returns) so there's no window where `currentWallet` is already non-nil but the routing
    /// guard isn't up yet - see that property's doc comment.
    /// Generates a fresh mnemonic for the create-account flow WITHOUT deriving keys or persisting
    /// anything. The wallet is only committed later via `commitCreatedWallet(...)`, once the user
    /// has backed up the phrase and chosen whether to add a BIP39 passphrase. Deferring derivation
    /// is what lets the passphrase - which changes the derived address - be known before we ever
    /// derive or save, so there's no throwaway account to migrate afterwards.
    func generateNewWalletSeedPhrase(wordCount: Int = 24) async throws -> SeedPhrase {
        // Use async version to ensure word list is loaded
        guard let seedPhrase = await bip39.generateMnemonicAsync(wordCount: wordCount) else {
            throw KasiaError.invalidSeedPhrase
        }
        return seedPhrase
    }

    /// Commits a brand-new wallet generated by `generateNewWalletSeedPhrase`: attaches the optional
    /// BIP39 passphrase, derives keys and persists. Import and create both funnel through
    /// `importWallet`, so account setup is identical afterwards. Pass "" for no passphrase.
    @discardableResult
    func commitCreatedWallet(seedPhrase: SeedPhrase, passphrase: String, alias: String, kind: AccountKind = .social) async throws -> Wallet {
        let sp = SeedPhrase(words: seedPhrase.words, passphrase: passphrase.isEmpty ? nil : passphrase)
        // Nobody has seen these words yet: the backup banner stays until they're backed up.
        // Marked inside the import, before the keys are saved, so an app killed mid-create
        // can't leave an account that is never owed its backup.
        let wallet = try await importWallet(from: sp, alias: alias, owesBackup: true, kind: kind)
        // new words: no gift or invite of theirs to look for, on either network (audit 2026-12-10-5 L3)
        for variant in Self.accountAddressVariants(wallet.publicAddress) {
            UserDefaults.standard.set(true, forKey: KaspaGiftManager.lookedKey(variant))
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: InviteManager.lookedKey(variant))
        }
        return wallet
    }

    /// A new account from the sign-in screen, under the next free name. The Welcome Guide is armed
    /// before committing: `importWallet` sets `currentWallet` and suspends at an await, which can
    /// mount MainTabView - whose onAppear consumes this one-shot flag - before control returns
    /// here. The sync isn't held for the guide (owner, 2026-11-26): a new address has nothing on
    /// chain, so its first sync is quick, and it sets up live updates and push from the start.
    func commitCreatedWalletForOnboarding(seedPhrase: SeedPhrase, passphrase: String, kind: AccountKind = .social) async throws {
        justCreatedNewWallet = true
        do {
            _ = try await commitCreatedWallet(seedPhrase: seedPhrase, passphrase: passphrase, alias: nextDefaultAccountName(), kind: kind)
        } catch {
            justCreatedNewWallet = false
            throw error
        }
    }

    /// The name a new account gets, renameable later: "My Account", then "My Account 2" and on,
    /// skipping any name a saved account already has.
    func nextDefaultAccountName() -> String {
        let base = AppLocalization.string("My Account")
        let taken = Set(savedAccounts.map { $0.alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var number = 2
        while taken.contains("\(base) \(number)".lowercased()) { number += 1 }
        return "\(base) \(number)"
    }

    /// - Parameter chattingAddressIndex: derivation index on the identity chain
    ///   (m/44'/111111'/0'/0/<index>) the chatting address should live at. 0 (the default) is the
    ///   standard identity every fresh import/create starts from; a nonzero value is only ever
    ///   passed by `setChattingAddress(index:)` when the user picks a different identity index
    ///   during the import wizard. Persisted per derived address so key-repair and
    ///   seed-fallback paths re-derive the same identity.
    /// - Parameter family: identity derivation-path family of the wallet this seed comes from
    ///   (found by import's auto-detect, `findImportAccounts`). `.kaspaStandard` for every
    ///   create and for imports of KaChat/KasWare/Kaspium/Core CLI/OKX/Ledger seeds.
    ///   Persisted per derived address, exactly like the chatting index.
    /// - Parameter kind: what the account is from now on (nil: as it was; a chatting-address switch).
    /// - Parameter owesBackup: a brand-new account made here (`commitCreatedWallet`): it is
    ///   marked as owing its backup before anything is saved.
    func importWallet(from seedPhrase: SeedPhrase, alias: String = "My Account", chattingAddressIndex: Int = 0, family: WalletSourceFamily = .kaspaStandard, owesBackup: Bool = false, kind: AccountKind? = nil) async throws -> Wallet {
        // Validate BIP39 checksum to catch typos in seed phrases
        guard bip39.validateMnemonic(seedPhrase.phrase) else {
            throw KasiaError.invalidSeedPhrase
        }
        guard chattingAddressIndex >= 0 else {
            throw KasiaError.apiError("Invalid chatting address index")
        }

        // Stop any in-flight sync/polling for the *previous* wallet before we make this new wallet
        // active and switch the message store below. Without this the old wallet's historical sync
        // task keeps running across the switch and writes its messages into the new wallet's store,
        // leaking one account's chats into another. `ChatService.isActiveWallet` is the write-time
        // guard that backs this up if a stale task still slips through.
        if let leaving = currentWallet { ChatService.shared.rememberReadStateBeforeLeaving(leaving.publicAddress) }
        ChatService.shared.stopPolling()

        // Derive keys from seed phrase (once - the private key is reused for storage below and
        // cached in memory so the initial sync doesn't re-read the keychain per message).
        let (publicKey, publicAddress, privateKeyData) = try deriveKeysFromSeed(seedPhrase, chattingIndex: UInt32(chattingAddressIndex), family: family)
        // Persist the index and family before any consumer can hit a seed-fallback derivation
        // path for the new address (getPrivateKey / wallet reconciliation look both up per
        // address).
        persistChattingAddressIndex(chattingAddressIndex, for: publicAddress)
        persistWalletSourceFamily(family, for: publicAddress)
        cachedPrivateKey = (publicAddress, privateKeyData)

        // Determine whether this import is switching to a different account.
        // When user logs out, `currentWallet` is nil but keychain still has the
        // last signed-in account. Use stored account identity to avoid wiping
        // per-account contacts/archived state on same-account re-login.
        let existingStoredAddress = try? keychainService.loadWallet()?.publicAddress
        let previousAddress = currentWallet?.publicAddress ?? existingStoredAddress
        // Compared as an account: the same words entered on the other network are the same
        // account, and must not reset it or delete its contacts.
        let isSwitchingAccount = previousAddress.map { !Self.isSameAccount($0, publicAddress) } ?? true
        // Switching isn't the same as new: the words of a saved account that isn't the active one
        // bring back an account whose contacts and messages are on this phone. Asked here, while
        // `savedAccounts` doesn't hold this import yet.
        let isNewAccount = isSwitchingAccount
            && !savedAccounts.contains { Self.isSameAccount($0.publicAddress, publicAddress) }
            && !Self.accountAddressVariants(publicAddress).contains { ContactsManager.shared.hasPersistedContacts(forWalletAddress: $0) }

        let wallet = Wallet(
            publicAddress: publicAddress,
            publicKey: publicKey,
            alias: alias,
            createdAt: accountAddedDate(for: publicAddress)
        )

        if owesBackup { AccountBackupStatus.shared.markPending(publicAddress) }
        do {
            // the account in the active slot must be safely filed before its keys are overwritten
            try snapshotStoredWallet(beforeReplacingWith: publicAddress)

            // Save wallet
            try await saveWallet(wallet, seedPhrase: seedPhrase, privateKey: privateKeyData)
        } catch {
            // nothing was created, so nothing is owed
            if owesBackup { AccountBackupStatus.shared.markDone(publicAddress) }
            // nor kept in memory, and the account still signed in (a chatting-address switch)
            // gets its polling back
            if let cached = cachedPrivateKey, cached.address == publicAddress { cachedPrivateKey = nil }
            if currentWallet != nil { ChatService.shared.startPolling() }
            throw error
        }
        // The keys are on this phone now: a recovery screen left from before must not come back.
        walletNeedingKeyRecovery = nil
        if let kind { WalletOnly.set(kind, for: publicAddress) }

        var updated = wallet
        if let cached = loadCachedBalance(for: wallet.publicAddress) {
            updated.balanceSompi = cached
        }
        self.currentWallet = updated
        if owesBackup { noteMadeHere() }
        hideFirstAddressOnce()
        updateSavedAccounts(from: wallet)
        isLoggedOut = false
        UserDefaults.standard.removeObject(forKey: logoutFlagKey)
        ContactsManager.shared.setActiveWalletAddress(wallet.publicAddress)
        // this account's "Not confirmed" coin marks, in place of the last account's (audit 2026-12-10-6 MO5)
        ChatService.shared.loadUnknownOutcomeMarks(for: wallet.publicAddress)
        ChatService.shared.loadSpentOutpoints(for: wallet.publicAddress)
        // Switch MessageStore to this wallet's store FIRST
        // This must happen before resetForNewWallet() to avoid clearing the wrong store
        await MessageStore.shared.setCurrentWallet(wallet.publicAddress)
        GroupChatService.shared.setCurrentWallet(WalletOnly.isOn ? nil : wallet.publicAddress)
        PublicChatService.shared.setCurrentWallet(WalletOnly.isOn ? nil : wallet.publicAddress)
        setPortfolioAndColdStorageWallet(wallet.publicAddress)
        KaPostsFollowStore.shared.setCurrentWallet(WalletOnly.isOn ? nil : wallet.publicAddress)
        KaPostsModerationStore.shared.setCurrentWallet(WalletOnly.isOn ? nil : wallet.publicAddress)
        // Discover group invites for this newly-activated account immediately (see the same
        // call in loadWallet) - an in-app account activation does not fire scenePhase .active.
        Task { await GroupChatService.shared.performCatchUpSync() }
        NextcloudService.shared.setCurrentWallet(wallet.publicAddress)
        SharedDataManager.syncWalletAddressForExtension()
        NotificationCenter.default.post(name: .settingsDidChange, object: nil)
        SharedDataManager.setPrivateKeyAvailable(true)

        // the last account's share-sheet suggestions don't stay for this one (audit 2026-12-10-4 L3)
        if isSwitchingAccount { Self.forgetShareSuggestions() }
        // Reset chat and contacts data when importing a new/different wallet
        // This ensures lastPollTime=0 so all historical messages are fetched
        if isNewAccount {
            AppLog.log("%@", "[WalletManager] Importing new wallet, resetting chat and contacts data")
            // Stamp the import moment BEFORE any sync starts: everything mined earlier is
            // history the initial sync backfills, and it must land read and silent (no unread
            // badges, no notifications). See ChatService.walletImportBaselineMs.
            ChatService.shared.recordWalletImportBaseline(address: wallet.publicAddress)
            // Pass skipStoreClear=true since the new wallet's store is already empty
            ChatService.shared.resetForNewWallet(skipStoreClear: true)
            ContactsManager.shared.deleteAllContacts()
        } else if isSwitchingAccount {
            // An account already on this phone: the last one's chats leave memory as on any
            // switch, and this one's come back from its own store, contacts untouched.
            ChatService.shared.resetForNewWallet(skipStoreClear: true)
            ChatService.shared.loadChatListSnapshot(for: wallet.publicAddress)
            await ChatService.shared.loadMessagesFromStoreIfNeeded(onlyIfEmpty: false)
        }

        // Your chat with yourself is the first chat of every account, before any sync has
        // anything to show (see `ChatService.ensureSelfConversation`).
        ChatService.shared.ensureSelfConversation()

        // Ensure realtime sync/subscription starts even if UI lifecycle hooks
        // (e.g. MainTabView.onAppear) do not fire immediately after import.
        ChatService.shared.startPolling()

        Task { _ = try? await refreshBalance(force: true) }
        // this account's .kachat claims, loaded and driven (audit 2026-12-10-5 M3)
        if currentWallet != nil { KachatNamesActions.shared.resume() }
        return wallet
    }

    /// - Parameter passphrase: optional BIP39 passphrase the account was created with. Must match
    ///   exactly to restore the same account; a different (or empty) passphrase silently derives a
    ///   different, empty account. Pass "" for none.
    func importWallet(from phrase: String, alias: String = "My Account", passphrase: String = "", chattingAddressIndex: Int = 0, family: WalletSourceFamily = .kaspaStandard, kind: AccountKind? = nil) async throws -> Wallet {
        // Debug: count words
        let words = phrase.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }

        guard let seedPhrase = SeedPhrase(phrase: phrase, passphrase: passphrase.isEmpty ? nil : passphrase) else {
            throw KasiaError.seedPhraseParsingFailed(wordCount: words.count)
        }
        let wallet = try await importWallet(from: seedPhrase, alias: alias, chattingAddressIndex: chattingAddressIndex, family: family, kind: kind)
        // whoever typed the words has them
        AccountBackupStatus.shared.markConfirmed(wallet.publicAddress)
        // A restored seed finds its spending addresses by itself - legacy and quantum, the same
        // sweep as Manage Addresses' Discover Addresses - so balances and change rotation are
        // right without anyone knowing to tap it (owner's call, 2026-10-21). Only this path: a
        // typed-in recovery phrase; creating or switching accounts doesn't scan.
        Task { await self.discoverSpendingAddresses() }
        return wallet
    }

    /// The people iOS's share sheet suggests, from the messages K donated (`INInteraction`): every account's, since
    /// they aren't filed per account (audit 2026-12-10-4 L3).
    static func forgetShareSuggestions() {
        INInteraction.deleteAll { _ in }
    }

    /// Logs out the active session while preserving locally stored wallet and message data.
    func logout() async {
        guard let wallet = currentWallet, !isLoggingOut else { return }
        isLoggingOut = true
        defer { isLoggingOut = false }

        ChatService.shared.rememberReadStateBeforeLeaving(wallet.publicAddress)
        // chat changes of the last seconds, still waiting for their save (audit 2026-12-03 L15)
        await ChatService.shared.saveDirtyConversationsBeforeLeaving(wallet.publicAddress)
        await PushNotificationManager.shared.unregister(
            waitNs: isSwitchingAccount ? PushNotificationManager.switchWaitNs : PushNotificationManager.unregisterWaitNs
        )
        ChatService.shared.stopPolling()
        // Posts notifications stop with the account (audit 2026-12-01 M7); the next sign-in
        // starts them again (MainTabView's onAppear, or the service's own account watcher).
        KaPostsNotificationService.shared.stop()
        // Its half-typed messages and its banners go with it: the next account to sign in
        // must not find them, and a banner's Reply would send from that account.
        ChatService.shared.discardDrafts(forWallet: wallet.publicAddress)
        Self.clearNotificationsForSignedOutAccount()
        // the share sheet's suggestions name who this account wrote to: they don't stay for the next one, on Log Out
        // and every switch (which logs out first) (audit 2026-12-10-4 L3)
        Self.forgetShareSuggestions()
        PendingRoutes.clearForSignOut()
        resetInMemoryChatStateForAccountSwitch()

        updateSavedAccounts(from: wallet)
        currentWallet = nil
        cachedPrivateKey = nil
        Self.resetCovenants()
        // the .kachat claims on screen and their driver are this account's; the next one loads its own
        // (audit 2026-12-10-5 M3), and the profiles it opened don't open lookups for the next (L3)
        KachatNamesActions.shared.resetForSignOut()
        KachatSocialImageResolver.shared.forgetOpenedProfiles()
        // signed in means the keys were here: Log Out goes to the sign-in screen, never to a
        // recovery screen left from before
        walletNeedingKeyRecovery = nil
        isLoggedOut = true
        UserDefaults.standard.set(true, forKey: logoutFlagKey)
        ContactsManager.shared.setActiveWalletAddress(nil)

        await MessageStore.shared.setCurrentWallet(nil)
        GroupChatService.shared.setCurrentWallet(nil)
        PublicChatService.shared.setCurrentWallet(nil)
        setPortfolioAndColdStorageWallet(nil)
        KaPostsFollowStore.shared.setCurrentWallet(nil)
        KaPostsModerationStore.shared.setCurrentWallet(nil)
        NextcloudService.shared.setCurrentWallet(nil)
        SharedDataManager.syncWalletAddressForExtension()
        // The pushes queued for fetching belonged to the account that left (Log Out, and an
        // account switch's first half; audit 2026-12-01 L10, 2026-12-01-2 L20).
        SharedDataManager.clearPendingMessages()
        NotificationCenter.default.post(name: .settingsDidChange, object: nil)
        SharedDataManager.setPrivateKeyAvailable(false)
    }

    @discardableResult
    func signInToSavedAccount(_ account: SavedAccountSummary) async -> Bool {
        guard savedAccounts.contains(account) else {
            signInFailureMessage = AppLocalization.string("Unable to sign in to this account.")
            return false
        }
        savedAccountNeedingKeys = nil
        signInFailureMessage = nil
        // what the active slot held, put back if writing this account's keys fails part-way
        var previousSlot: (wallet: Wallet, seedPhrase: SeedPhrase, privateKey: Data)?

        do {
            if let storedWallet = try keychainService.loadWallet(),
               Self.isSameAccount(storedWallet.publicAddress, account.publicAddress) {
                resetInMemoryChatStateForAccountSwitch()
                await loadWallet(force: true)
                if currentWallet != nil {
                    ChatService.shared.startPolling()
                }
                return finishSignIn(account)
            }

            // the account in the active slot must be safely filed before its keys are overwritten
            try snapshotStoredWallet(beforeReplacingWith: account.publicAddress)

            // A snapshot is filed under the address it was taken with, which may be the other
            // network's encoding of this account (one taken on mainnet, signing in on testnet).
            var foundSnapshot: (seedPhrase: SeedPhrase, privateKey: Data)?
            for address in Self.accountAddressVariants(account.publicAddress) {
                if let found = try keychainService.loadAccountSnapshot(publicAddress: address) {
                    foundSnapshot = found
                    break
                }
            }
            guard let snapshot = foundSnapshot else {
                // Not an error to read and dismiss: the accounts screen opens the recovery
                // sheet, which explains and leads into Enter Recovery Phrase.
                savedAccountNeedingKeys = account
                return false
            }

            let wallet = Wallet(
                publicAddress: account.publicAddress,
                publicKey: account.publicKey,
                alias: account.alias,
                createdAt: accountAddedDate(for: account.publicAddress)
            )
            // Keys first, record last: a record with no keys behind it is the broken state the
            // recovery screen exists for, so it is never written ahead of them.
            previousSlot = activeSlotContents()
            try keychainService.saveSeedPhrase(snapshot.seedPhrase)
            try keychainService.savePrivateKey(snapshot.privateKey)
            try keychainService.saveWallet(wallet)
            previousSlot = nil

            resetInMemoryChatStateForAccountSwitch()
            await loadWallet(force: true)
            if currentWallet != nil {
                ChatService.shared.startPolling()
            }
            return finishSignIn(account)
        } catch {
            if let previousSlot { restoreActiveSlot(previousSlot) }
            self.error = .keychainError(error.localizedDescription)
            signInFailureMessage = error.localizedDescription
            return false
        }
    }

    /// Whether this phone holds `account`'s keys: it is the active slot's, or a snapshot of it was
    /// filed when another account signed in. Without them signing in needs its recovery phrase.
    func hasKeysOnThisPhone(_ account: SavedAccountSummary) -> Bool {
        if let stored = try? keychainService.loadWallet(),
           Self.isSameAccount(stored.publicAddress, account.publicAddress) {
            return true
        }
        for address in Self.accountAddressVariants(account.publicAddress) {
            if (try? keychainService.loadAccountSnapshot(publicAddress: address)) != nil { return true }
        }
        return false
    }

    /// The account switcher (a hold on the dock's Profile icon, owner 2026-11-24): Log Out, then
    /// sign in to `account`, the same two steps as going through the sign-in screen, so everything
    /// Log Out puts away (push registration, drafts, banners, the open stores) is put away.
    @discardableResult
    func switchToSavedAccount(_ account: SavedAccountSummary) async -> Bool {
        if isCurrentAccount(account) { return true }
        // One at a time: two at once ran through each other's sign-in and could leave one account's chats with
        // another's Cold Storage and groups (audit 2026-12-03 M12).
        guard !isSwitchingAccount, !isLoggingOut else { return false }
        isSwitchingAccount = true
        defer { isSwitchingAccount = false }
        await logout()
        let signedIn = await signInToSavedAccount(account)
        // the push extension's Message Requests lists, stamped for this account at once (audit 2026-12-05 M6)
        ChatService.shared.shareChatRequestsWithExtension()
        return signedIn
    }

    /// Whether the sign-in landed on `account`; when it didn't, and no recovery screen explains
    /// why, the reason waits in `signInFailureMessage` for the rebuilt accounts screen.
    private func finishSignIn(_ account: SavedAccountSummary) -> Bool {
        if isCurrentAccount(account) { return true }
        if walletNeedingKeyRecovery == nil {
            signInFailureMessage = error?.localizedDescription
                ?? AppLocalization.string("Unable to sign in to this account.")
        }
        return false
    }

    /// Removes a saved account entry.
    /// If the removed entry matches the locally stored wallet, local key material
    /// and message store data are cleared as well.
    func removeSavedAccount(_ account: SavedAccountSummary) async {
        guard savedAccounts.contains(account) else { return }

        let isStoredAccount: Bool
        do {
            let storedWallet = try keychainService.loadWallet()
            isStoredAccount = storedWallet.map { Self.isSameAccount($0.publicAddress, account.publicAddress) } ?? false
            if !isStoredAccount {
                for address in Self.accountAddressVariants(account.publicAddress) {
                    try? keychainService.deleteAccountSnapshot(publicAddress: address)
                }
                for address in addressesHoldingLocalData(ofAccount: account.publicAddress) {
                    // Its messages and groups too, but only from the sign-in screen, where no
                    // account has these stores open: never pull them out from under a signed-in one.
                    if currentWallet == nil {
                        await MessageStore.shared.setCurrentWallet(address)
                        MessageStore.shared.clearAll()
                        await MessageStore.shared.destroyLocalStoreFiles()
                        await GroupChatService.shared.wipeLocalData(forWallet: address)
                    }
                }
                await removeLocalData(forAccount: account.publicAddress)
                if currentWallet == nil {
                    await MessageStore.shared.setCurrentWallet(nil)
                    GroupChatService.shared.setCurrentWallet(nil)
                    PublicChatService.shared.setCurrentWallet(nil)
                    setPortfolioAndColdStorageWallet(nil)
                    KaPostsFollowStore.shared.setCurrentWallet(nil)
                    KaPostsModerationStore.shared.setCurrentWallet(nil)
                } else {
                    // removing the other account's room file closed the rooms' store: this
                    // account's opens again
                    PublicChatService.shared.setCurrentWallet(WalletOnly.isOn ? nil : currentWallet?.publicAddress)
                }
                AccountBackupStatus.shared.forget(account.publicAddress)
                if let cached = cachedPrivateKey, Self.isSameAccount(cached.address, account.publicAddress) {
                    cachedPrivateKey = nil
                }
                for address in addressesHoldingLocalData(ofAccount: account.publicAddress) { WalletOnly.set(.social, for: address) }
                removeDerivationRecords(forAccount: account.publicAddress)
                removeSavedAccountFromStorage(account)
                return
            }
        } catch {
            self.error = .keychainError(error.localizedDescription)
            await loadWallet(force: false)
            return
        }

        // Posts' and kUSDT's polls, and the .kachat claims' driver, stop first: the account is still the current one through
        // the awaits below, and they'd write back what's being removed (audit 2026-12-10-5 L3)
        KaPostsNotificationService.shared.stop()
        TokenWallet.shared.stopPolling()
        KachatNamesActions.shared.resetForSignOut()
        await PushNotificationManager.shared.unregister()
        ChatService.shared.stopPolling()
        // Decrypted banners would outlive the account, and Reply on one sends from whichever
        // account signs in next.
        Self.clearNotificationsForSignedOutAccount()
        PendingRoutes.clearForSignOut()

        // Remove local message DB for the stored wallet, then clear local key material - on both
        // networks, since mainnet and testnet keep this account's data under different addresses,
        // and for each chatting address the account used before this one.
        for address in addressesHoldingLocalData(ofAccount: account.publicAddress) {
            await MessageStore.shared.setCurrentWallet(address)
            MessageStore.shared.clearAll()
            await MessageStore.shared.destroyLocalStoreFiles()
            await GroupChatService.shared.wipeLocalData(forWallet: address)
        }
        await removeLocalData(forAccount: account.publicAddress)

        do {
            for address in Self.accountAddressVariants(account.publicAddress) {
                try keychainService.deleteAccountSnapshot(publicAddress: address)
            }
            try keychainService.clearCurrentAccountData()
        } catch {
            self.error = .keychainError(error.localizedDescription)
            await loadWallet(force: false)
            // The account is still signed in: what was stopped above for the removal starts again, as signing in
            // would (loadWallet only resumes the .kachat claims) (audit 2026-12-10-6 R9).
            if currentWallet != nil {
                ChatService.shared.startPolling()
                TokenWallet.shared.startPolling()
                KaPostsNotificationService.shared.start()
                PushNotificationManager.shared.refreshRegistrationIfNeeded()
            }
            return
        }

        let itsAddresses = addressesHoldingLocalData(ofAccount: account.publicAddress)
        AccountBackupStatus.shared.forget(account.publicAddress)
        removeDerivationRecords(forAccount: account.publicAddress)
        removeSavedAccountFromStorage(account)
        currentWallet = nil
        // only now: forgotten earlier, its tabs turned social under the delete (audit 2026-12-16 WO-7)
        for address in itsAddresses { WalletOnly.set(.social, for: address) }
        cachedPrivateKey = nil
        lastBalanceRefresh = nil
        isLoggedOut = false
        UserDefaults.standard.removeObject(forKey: logoutFlagKey)

        await MessageStore.shared.setCurrentWallet(nil)
        GroupChatService.shared.setCurrentWallet(nil)
        PublicChatService.shared.setCurrentWallet(nil)
        setPortfolioAndColdStorageWallet(nil)
        KaPostsFollowStore.shared.setCurrentWallet(nil)
        KaPostsModerationStore.shared.setCurrentWallet(nil)
        NextcloudService.shared.setCurrentWallet(nil)
        ChatService.shared.resetForNewWallet(skipStoreClear: true)
        ContactsManager.shared.deleteAllContacts()
        ContactsManager.shared.setActiveWalletAddress(nil)
        SharedDataManager.clearAllSharedData()
        SharedDataManager.syncWalletAddressForExtension()
        NotificationCenter.default.post(name: .settingsDidChange, object: nil)
        SharedDataManager.setPrivateKeyAvailable(false)
    }

    /// What every account removal erases besides its keys, messages and groups, on both network
    /// encodings - one list, so no removal path leaves a different part behind. Nextcloud's app
    /// password is revoked with the stored login before that login is deleted. Covers each
    /// chatting address the account used before this one (`setChattingAddress`).
    private func removeLocalData(forAccount address: String) async {
        // its picture on the sign-in screen and in the account switcher
        if let publicKey = savedAccounts.first(where: { Self.isSameAccount($0.publicAddress, address) })?.publicKey
            ?? currentWallet.flatMap({ Self.isSameAccount($0.publicAddress, address) ? $0.publicKey : nil }) {
            SavedAccountAvatars.shared.remove(publicKey: publicKey)
        }
        // who it wrote to, as iOS's share sheet suggests them; the other accounts' come back as they write
        Self.forgetShareSuggestions()
        // the diagnostics log (txids, room names, node addresses) goes with it (audit 2026-12-10-4 L3)
        CrashCapture.removeAll()
        // the push extension's list of gift and invite links, and a gift request still waiting its turn (audit 2026-12-05-2 L11)
        GiftLinkWatch.forget(owners: Set(addressesHoldingLocalData(ofAccount: address)
            .flatMap { Self.accountAddressVariants($0) }.map { $0.lowercased() }))
        // per account since audit 2026-12-06 L8: this account's, signed in or not
        // on both networks' address forms (audit 2026-12-07 L14)
        for variant in Self.accountAddressVariants(address) { GiftRequestAsker.setPending(nil, for: variant.lowercased()) }
        let previous = previousChattingAddresses(ofAccount: address)
        for owned in [address] + previous {
            // Read before `removeSpendingData` deletes the derived-address cache they come from.
            let spendingAddresses = cachedSpendingAddresses(ofAccount: owned)
            // Trestly's wallet store (`KusdtStoreRelay`): what its code kept for each owner key of
            // this account - the chatting address's and every spending address's.
            var ownerKeys = Set<String>()
            for ownAddress in Self.accountAddressVariants(owned) + spendingAddresses {
                if let key = Kusdt.schnorrOwner(of: ownAddress) { ownerKeys.insert(Kusdt.hex(key)) }
            }
            for key in ownerKeys { KusdtStoreRelay.forget(ownerHex: key) }
            removeSpendingData(forAccount: owned)
            // which chat payments were KaPost tips: shared by every account on the phone, so only with the last of them
            // (audit 2026-12-05 L22)
            if savedAccounts.allSatisfy({ Self.isSameAccount($0.publicAddress, address) }) { KaPostTipLedger.shared.clear() }
            // its bot games' records and stamped wins, on both networks' addresses
            ChessBotProgress.shared.removeAll(forAddress: owned)
            // the rooms' own indexers, per account since audit 2026-12-07 L3
            // on both networks' addresses (audit 2026-12-07-2 L20)
            for variant in Self.accountAddressVariants(owned) {
                PublicChatService.removeIndexerOverrides(forWallet: variant)
                ArcadeProgress.shared.removeAll(forAddress: variant)
            }
            for variant in Self.accountAddressVariants(owned) {
                // its quantum-safe chat keys, which chats were quantum-safe, and whether its key record went out
                QuantumSafeChatKeyStore.shared.removeAll(forAccount: variant)
                QuantumSafeLedger.shared.removeAll(forAccount: variant)
                QuantumSafeGroupEpochs.removeAll(forAccount: variant)
                UserDefaults.standard.removeObject(forKey: ChatService.quantumSafeKeyPublishedKey(variant))
                ChatListSnapshotStore.clear(walletAddress: variant)
                SenderPictureSync.shared.forget(wallet: variant)
                ChatService.shared.discardDrafts(forWallet: variant)
                DeletedMessageLog.forget(wallet: variant)
                TokenWallet.shared.forgetLocalData(account: variant)
                keychainService.deleteAllKachatCommitSalts(walletAddress: variant)
                ContactsManager.shared.deletePersistedContacts(forWalletAddress: variant)
                await NextcloudService.shared.revokeAndPurgeStoredState(forWalletAddress: variant)
                await KachatNameReminders.removeAll(forWallet: variant)
                AddressBookManager.shared.removeAllData(forWalletAddress: variant)
                GlobalNotificationCenter.removeAllData(forWalletAddress: variant)
                // KaPosts and Public Chats (from KaPost): drafts, the bell, follows, mutes and
                // blocks (with tips from, held posts and bookmarks), and the rooms' own file
                KaPostsDraftStore.shared.deleteDrafts(forWalletAddress: variant)
                KaPostsNotificationCenter.removeAllData(forWalletAddress: variant)
                // the bell poll's cursor and seen-ids list (audit 2026-12-10-5 L2, L3)
                KaPostsNotificationService.removeSeenState(forWallet: variant)
                KaPostsFollowStore.removeAllData(forWalletAddress: variant)
                KaPostsModerationStore.removeAllData(forWalletAddress: variant)
                await PublicChatStore.shared.destroyLocalStore(forWallet: variant)
                PublicChatService.removeRoomBells(forWallet: variant)
                // Chess (from KaPlay): the arena rows it sent and is still waiting to see on chain
                // (`PublicChatService.localStampsWalletKey`, filed under the lowercased address)
                UserDefaults.standard.removeObject(forKey: "publicChatLocalStampSentAt.\(variant)")
                UserDefaults.standard.removeObject(forKey: "publicChatLocalStampSentAt.\(variant.lowercased())")
                ChatService.shared.removeAllData(forWallet: variant)
                AddressActivityNotifier.shared.removeAllData(forWallet: variant)
                ChatListView.removeAllData(forWallet: variant)
                // From KaPay: Cold Storage (kpubs, labels, hidden addresses, balances) and
                // Portfolio (ledgers, portfolios, fees, deletions), both filed under the
                // lowercased address.
                ColdStorageManager.shared.removeAllData(forWalletAddress: variant)
                MultisigManager.shared.removeAllData(forWalletAddress: variant)
                // not kept in memory to be written back (audit 2026-12-04 M23)
                Self.resetCovenants()
                WaitingPeriodManager.removeAllData(forWalletAddress: variant)
                VaultRecovery.removeAllData(forWalletAddress: variant)
                InheritanceManager.removeAllData(forWalletAddress: variant)
                UserDefaults.standard.removeObject(forKey: SlowSends.key(variant))
                PortfolioLedgerStore.clearAllLocalData(walletAddress: variant.lowercased())
                // Scheduled KaPosts: their signed transactions and text, and their reminders.
                KaPostsScheduledStore.shared.removeAll(forWallet: variant)
                // the saved answers of the Posts indexer (audit 2026-12-16 DC-1)
                KaPostsPageCache.removeAll()
                // .kachat: the claims in progress (`pending-<wallet>.json`), owned-name and
                // market keys, the names notifier's record, its own profile copy.
                KachatNamesActions.removeAllLocalData(forWallet: variant, addresses: spendingAddresses)
                // Swap: its history (ChangeNOW ids, payout addresses) and the accepted
                // agreements, both filed under the lowercased address (audit 2026-11-24 #5)
                SwapService.removeAllData(forWalletAddress: variant)
                UserDefaults.standard.removeObject(forKey: balanceCacheKey(for: variant))
                UserDefaults.standard.removeObject(forKey: accountAddedDateKey(for: variant))
                // Filed by types that have no remover of their own, in their exact formats.
                let lowered = variant.lowercased()
                for key in [
                    "kachat_notice_bubbles_\(lowered)",
                    "kachat_unsent_payment_notices.\(lowered)",
                    "kachat_unsent_payment_notices.\(lowered)_unreadable",
                    "kachat_group_photos_\(variant)",
                    "kachat_group_photo_bt_\(variant)",
                    "kachat_group_tombstones_\(variant)",
                    "kachat_address_book_migrated_v1_wallet_\(lowered)",
                    "kachat_tn10_faucet_claimed_\(lowered)",
                    // token payment bubbles (`ChatService.tokenBubblesKey`)
                    ChatService.tokenBubblesKey(wallet: variant),
                    // a "Not confirmed" send's coin marks (audit 2026-12-10-6 MO5)
                    ChatService.unknownOutcomeKey(wallet: variant),
                    ChatService.spentOutpointsKey(wallet: variant),
                    // the sender check older builds made (gone since 2026-12-17)
                    "kachat_unverified_senders_\(lowered)",
                    "kachat_forged_sender_rows_\(lowered)",
                    "kachat_unproven_rows_\(lowered)",
                    KaspaGiftManager.givenKey(variant),
                    KaspaGiftManager.overKey(variant),
                    KaspaGiftManager.openedKey(variant),
                    KaspaGiftManager.lookedKey(variant),
                    KaspaGiftManager.unnotedKey(variant),
                    InviteManager.madeKey(variant),
                    // lists set aside unreadable (`SavedList`, audit 2026-12-10-3 M1)
                    KaspaGiftManager.givenKey(variant) + "_unreadable",
                    InviteManager.madeKey(variant) + "_unreadable",
                    InviteManager.overKey(variant),
                    InviteManager.openedKey(variant),
                    InviteManager.lookedKey(variant),
                    // the links this account tried to open (audit 2026-12-07-2 L19)
                    InviteManager.triedKey(variant),
                    // whose invite each was, and a gift request waiting to go: neither outlives the account (audit
                    // 2026-12-08-3 L21)
                    InviteManager.triedInvitersKey(variant),
                    // the saved invites' coins last read (audit 2026-12-08-6 L24)
                    InviteManager.bookSeenKey(variant),
                    GiftRequestAsker.pendingKey(variant),
                    // the notes' one-time redating (audit 2026-12-07-2 L4)
                    "kachat_gift_notes_redated_v1_\(lowered)",
                    GiftRequestManager.key(variant),
                    GiftRequestManager.potKey(variant),
                    // which chat rows are gift requests, and why an asked one didn't go: a restore finds its
                    // requests again (audit 2026-12-07 M4)
                    GiftRequestChat.key(variant),
                    GiftRequestChat.failedKey(variant),
                    GiftRequestChat.notesKey(variant), GiftRequestChat.quietKey(variant),
                    "kachat_gift_request_pot_split_at_\(variant.lowercased())",
                    KachatExpiredNamesModel.ownsKey(variant),
                    // KaPost: the people whose posts ring (`KaPostsWatchStore`) and the last
                    // notification already surfaced (`KaPostsNotificationService.lastSeenKey`)
                    "kachat_kaposts_watch_\(lowered)",
                    "kaposts_notifications_last_seen_\(variant)",
                    // Public rooms (`PublicChatService`, lowercased address): hidden curated
                    // rooms, read marks, rooms marked unread, default bells
                    "kachat_broadcast_hidden_curated_\(lowered)",
                    "kachat_broadcast_hidden_missing_\(lowered)",
                    "kachat_rooms_silenced_once_v1_\(lowered)",
                    "kachat_rooms_auto_joined_v1_\(lowered)",
                    "kachat_rooms_indexer_listed_v1_\(lowered)",
                    // Public Chats' one-time clear of the rooms K had added (2026-11-26)
                    "kachat_rooms_opt_in_v1_\(lowered)",
                    // the address each website in K's browser last connected (`KaChatSiteWallet`)
                    "kachat_site_connections_\(lowered)",
                    // Buy Kaspa with Debit Card's order being followed (`CardBuyTracker`)
                    "\(CardBuyTracker.storagePrefix)\(lowered)",
                    // rooms' deletes for everyone (`PublicChatStore.recordDelete`)
                    "kachat_room_deletes_v2_\(lowered)",
                    "kachat_broadcast_last_read_\(lowered)",
                    // rooms' rows indexed late, still unread (`noteLateUnread`, audit 2026-11-29)
                    "kachat_broadcast_late_unread_\(lowered)",
                    "kachat_broadcast_manual_unread_\(lowered)",
                    "kaposts_broadcast_default_bells_\(lowered)",
                    // the starter tips' Don't Show Again and last showing (`StarterTips`, audit 2026-12-10-4 L3)
                    "kachat_tip_never_username_\(lowered)",
                    "kachat_tip_shown_username_\(lowered)",
                    "kachat_tip_never_public_chats_\(lowered)",
                    "kachat_tip_shown_public_chats_\(lowered)",
                    // KNS reveals set aside unreadable: `removeSpendingData` matches only keys ending in the address
                    // (audit 2026-12-10-4 L3)
                    KNSRevealRecovery.setAsideKey(variant),
                    // a launch's note that this account's snapshot matched its keys (a hash only)
                    Self.launchKeysCheckedKey(variant)
                ] {
                    UserDefaults.standard.removeObject(forKey: key)
                }
                // the rooms the indexer listed, kept per indexer when it isn't the default one (`@host`, audit
                // 2026-12-07-2 L20)
                let listedPrefix = "kachat_rooms_indexer_listed_v1_\(lowered)@"
                for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(listedPrefix) {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
        }
        // The same words as the account going, so nothing is lost with them. Its own snapshots
        // are the callers': they stop a removal that can't delete them.
        for old in previous {
            for variant in Self.accountAddressVariants(old) {
                try? keychainService.deleteAccountSnapshot(publicAddress: variant)
            }
        }
        // Profile images, profile records and URLCache hold who this account looked at. Only
        // caches (other accounts fetch theirs again), so all of it goes.
        await CacheManager.shared.clearAll()
    }

    /// Last in a removal, once the keys are gone: until then these are what re-derive the
    /// account's key from its seed, on a removal that fails part-way.
    private func removeDerivationRecords(forAccount address: String) {
        for owned in addressesHoldingLocalData(ofAccount: address) {
            UserDefaults.standard.removeObject(forKey: chattingIndexKey(for: owned))
            UserDefaults.standard.removeObject(forKey: walletSourceFamilyKey(for: owned))
        }
        for variant in Self.accountAddressVariants(address) {
            UserDefaults.standard.removeObject(forKey: previousChattingAddressesKey(for: variant))
        }
    }

    /// The keys-missing screen's Remove (`WalletRecoveryView`): the account whose record is here
    /// but whose keys aren't, removed the way the sign-in screen's Delete removes it - its
    /// messages, groups, contacts and notifications on both networks, not just the record.
    func removeAccountWithoutKeys(_ wallet: Wallet) async {
        // Only while its account is still the one in the active slot with no keys behind it: a
        // recovery left over from before an import (or keys back since) would otherwise erase a
        // working account's keys.
        let stored = try? keychainService.loadWallet()
        guard case .missing = keychainService.keyMaterialStatus(),
              let stored, Self.isSameAccount(stored.publicAddress, wallet.publicAddress) else {
            walletNeedingKeyRecovery = nil
            error = .keychainError(AppLocalization.string("This account's keys are on this phone again, so nothing was removed."))
            return
        }
        // This screen can be left from a launch that couldn't read the snapshot. Removing would
        // erase one that can still restore the account.
        switch restoreKeysFromSnapshot(for: wallet) {
        case .restored:
            walletNeedingKeyRecovery = nil
            error = .keychainError(AppLocalization.string("This account's keys are on this phone again, so nothing was removed."))
            return
        case .unreadable:
            error = keysUnreadableError
            return
        case .absent:
            break
        }
        cachedPrivateKey = nil
        // files the account first, whatever the list holds, so the removal finds it
        updateSavedAccounts(from: wallet)
        guard let account = savedAccounts.first else { return }
        await removeSavedAccount(account)
    }

    /// Settings > Delete Account: the signed-in account, removed the way the sign-in screen's
    /// Delete removes it.
    func deleteCurrentAccount() async {
        guard let wallet = currentWallet else { return }
        // The app password KaChat made on the user's Nextcloud, while the credentials still exist
        // to authenticate with.
        if NextcloudService.shared.isConnected {
            await NextcloudService.shared.revokeAppPassword()
        }
        cachedPrivateKey = nil
        // files the account first, whatever the list holds, so the removal finds it
        updateSavedAccounts(from: wallet)
        guard let account = savedAccounts.first else { return }
        await removeSavedAccount(account)
    }

    func getSeedPhrase() throws -> SeedPhrase? {
        return try keychainService.loadSeedPhrase()
    }

    /// In-memory cache of the active wallet's private key, keyed by address. Avoids a keychain read
    /// (and, if the stored key were ever missing, a full PBKDF2 re-derivation) on every
    /// `getPrivateKey()` call - which the initial sync makes once per handshake/message. The address
    /// key makes serving a stale key after a wallet switch impossible; it's also cleared on logout,
    /// which also takes away the key that opens the chat list snapshot: the same at-rest key as
    /// `ChatService.messageEncryptionKey()`.
    private var cachedPrivateKey: (address: String, key: Data)? {
        didSet {
            ChatListSnapshotStore.setSealing(cachedPrivateKey.map {
                (walletAddress: $0.address, key: SymmetricKey(data: CryptoUtils.sha256($0.key)))
            })
        }
    }

    /// Get the private key data for the current wallet (used for decryption)
    func getPrivateKey() -> Data? {
        // Signed out: no key at all, not one read back from the Keychain or the seed.
        guard currentWallet != nil, !isLoggedOut else { return nil }
        if let cached = cachedPrivateKey, cached.address == currentWallet?.publicAddress {
            return cached.key
        }
        do {
            let key: Data?
            if let privateKey = try keychainService.loadPrivateKey() {
                key = privateKey
            } else if let seedPhrase = try getSeedPhrase() {
                key = derivePrivateKeyFromSeed(seedPhrase)
            } else {
                key = nil
            }
            if let key, let address = currentWallet?.publicAddress {
                cachedPrivateKey = (address, key)
            }
            return key
        } catch {
            AppLog.log("%@", "[WalletManager] Failed to get private key: \(error.localizedDescription)")
            return nil
        }
    }

    /// Sign an arbitrary message using the current wallet's Schnorr private key.
    /// Returns hex-encoded 64-byte Schnorr signature.
    enum ArbitraryMessageSigningMode {
        /// Kaspa wallet-compatible personal message signing:
        /// schnorr_sign(blake2b-256(key="PersonalMessageSigningHash", msg=utf8(message))).
        /// The only mode: the raw-byte and SHA-256 modes (raw was the default) could sign anything with the chatting
        /// key, a transaction's sighash included, and no caller used them (audit 2026-12-10-3 L17).
        case kaspaPersonalMessage
    }

    func signArbitraryMessage(
        _ message: String,
        mode: ArbitraryMessageSigningMode
    ) throws -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KasiaError.encryptionError("Cannot sign empty message")
        }
        guard let privateKey = getPrivateKey() else {
            throw KasiaError.walletNotFound
        }

        var messageBytes: [UInt8]
        switch mode {
        case .kaspaPersonalMessage:
            let digest = Blake2b.hash(
                Data(message.utf8),
                digestLength: 32,
                key: "PersonalMessageSigningHash"
            )
            messageBytes = Array(digest)
        }

        let key = try P256K.Schnorr.PrivateKey(dataRepresentation: privateKey)
        let signature = try key.signature(message: &messageBytes, auxiliaryRand: nil)
        for index in messageBytes.indices {
            messageBytes[index] = 0
        }

        return Data(signature.bytes).hexString
    }

    /// Ensures the non-sensitive wallet record matches locally stored signing key material.
    /// If keychain sync returns a stale wallet record from another device/account, prefer
    /// local key material so message decryption and signing keep working on this device.
    /// One key is one account on both networks: `kaspa:` and `kaspatest:` encodings of the same
    /// payload are the same account. The stored wallet record keeps the address it was saved
    /// with, while the saved-accounts list holds the running network's encoding
    /// (`walletOnCurrentNetwork`), so the two must never be compared as strings.
    static func isSameAccount(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard let pa = KaspaAddress(address: a), let pb = KaspaAddress(address: b) else { return false }
        return pa.type == pb.type && pa.payload == pb.payload
    }

    /// `address` on both networks, itself first - for state filed under an address string
    /// (account snapshots) that may have been written on the other network.
    static func accountAddressVariants(_ address: String) -> [String] {
        guard let parsed = KaspaAddress(address: address) else { return [address] }
        var variants = [address]
        for hrp in ["kaspa", "kaspatest"] where hrp != parsed.hrp {
            let other = KaspaAddress(hrp: hrp, type: parsed.type, payload: parsed.payload).address
            if !other.isEmpty { variants.append(other) }
        }
        return variants
    }

    private func isCurrentAccount(_ account: SavedAccountSummary) -> Bool {
        guard let current = currentWallet else { return false }
        return Self.isSameAccount(current.publicAddress, account.publicAddress)
    }

    /// The same key's address on the network the app is running on. A wallet record keeps the
    /// address it was saved with; after Settings > Advanced > Testnet switches the
    /// network, the account must appear as its `kaspatest:` (or back to its `kaspa:`) address -
    /// one key, one address per network. Not written back: the record stays as saved, and each
    /// launch re-encodes for whichever network is active.
    private func walletOnCurrentNetwork(_ wallet: Wallet) -> Wallet {
        let expectedHRP = SettingsViewModel.loadSettings().networkType == .mainnet ? "kaspa" : "kaspatest"
        guard let parsed = KaspaAddress(address: wallet.publicAddress), parsed.hrp != expectedHRP else {
            return wallet
        }
        let converted = KaspaAddress(hrp: expectedHRP, type: parsed.type, payload: parsed.payload).address
        guard !converted.isEmpty else { return wallet }
        var networked = Wallet(
            publicAddress: converted,
            publicKey: wallet.publicKey,
            alias: wallet.alias,
            createdAt: wallet.createdAt
        )
        // No balance carried over: the record's balance is the other network's (it is saved
        // with the record), and showing it here would be another chain's coins. The address's
        // own cached balance and the node refresh fill it in.
        networked.balanceSompi = nil
        networked.spendingAddressIndex = wallet.spendingAddressIndex
        networked.maxSpendingAddressIndex = wallet.maxSpendingAddressIndex
        return networked
    }

    /// The active slot's private key and seed phrase as one launch read them, so nothing after it decrypts them
    /// again (audit 2026-12-10-4 H1). A read that threw is noted apart from one that found nothing.
    private struct ActiveKeyMaterial {
        var privateKey: Data?
        var seedPhrase: SeedPhrase?
        var privateKeyError: String?
        var seedError: String?
        /// The public key (hex) of `privateKey`, once worked out.
        var privateKeyPublicKey: String?
        /// Whether `seedPhrase` derives `privateKey` for the account at `seedCheckedFor`; nil until checked.
        var seedDerivesKey: Bool?
        var seedCheckedFor: String?

        /// What `KeychainService.keyMaterialStatus()` says, from these reads.
        var status: KeychainService.KeyMaterialStatus {
            if privateKey != nil { return .present }
            if let privateKeyError { return .unavailable(privateKeyError) }
            if seedPhrase != nil { return .present }
            if let seedError { return .unavailable(seedError) }
            return .missing
        }
    }

    private func readActiveKeyMaterial() -> ActiveKeyMaterial {
        var material = ActiveKeyMaterial()
        do { material.privateKey = try keychainService.loadPrivateKey() } catch { material.privateKeyError = error.localizedDescription }
        do { material.seedPhrase = try keychainService.loadSeedPhrase() } catch { material.seedError = error.localizedDescription }
        return material
    }

    private func reconcileWalletWithLocalKeyMaterialIfNeeded(_ wallet: Wallet, material: inout ActiveKeyMaterial) -> Wallet {
        guard let localWallet = walletFromLocalKeyMaterial(alias: wallet.alias, createdAt: wallet.createdAt,
                                                           storedAddress: wallet.publicAddress, material: &material) else {
            return wallet
        }
        guard localWallet.publicKey != wallet.publicKey else {
            repairActiveSeedIfItDoesNotDeriveStoredKey(for: wallet, material: &material)
            return wallet
        }

        AppLog.log(
            "[WalletManager] Wallet record mismatch detected (stored=%@ local=%@). Repairing wallet record from local keys.",
            String(wallet.publicAddress.suffix(12)),
            String(localWallet.publicAddress.suffix(12))
        )
        do {
            try keychainService.saveWallet(localWallet)
        } catch {
            AppLog.log("[WalletManager] Failed to persist repaired wallet record: %@", error.localizedDescription)
        }
        repairActiveSeedIfItDoesNotDeriveStoredKey(for: localWallet, material: &material)
        return localWallet
    }

    /// Whether `seedPhrase` is the seed behind `privateKey` for this account. False is no proof of
    /// damage: the chatting index and family live in UserDefaults, which a reinstall clears while
    /// the Keychain stays. So it only ever stops a write, and nothing is deleted on it.
    private func seed(_ seedPhrase: SeedPhrase, derives privateKey: Data, forAccount address: String) -> Bool {
        guard let index = UInt32(exactly: chattingAddressIndex(for: address)) else { return false }
        let derived = try? deriveKeysFromSeed(seedPhrase, chattingIndex: index, family: walletSourceFamily(for: address))
        return derived?.privateKey == privateKey
    }

    /// A kill between writing the seed and the private key leaves one account's key beside another
    /// account's seed in the active slot. The account's words come back from its own snapshot, and
    /// only when that seed provably derives the key in the slot; otherwise the slot is left alone.
    ///
    /// Kept on the launch path, not put off past the first frame (audit 2026-12-10-4 H1): when it repairs, the words it puts
    /// back are what every spending address and key comes from, so nothing may run on the wrong words before it. It
    /// costs a seed derivation only when the slot's words, key or derivation path changed since a launch last found them
    /// matching (`launchKeysFingerprint`).
    private func repairActiveSeedIfItDoesNotDeriveStoredKey(for wallet: Wallet, material: inout ActiveKeyMaterial) {
        guard let seedPhrase = material.seedPhrase, let privateKey = material.privateKey else { return }
        material.seedCheckedFor = wallet.publicAddress
        // checked on an earlier launch with exactly these words, key, index and family
        if UserDefaults.standard.string(forKey: Self.launchKeysCheckedKey(wallet.publicAddress))
            == launchKeysFingerprint(address: wallet.publicAddress, seedPhrase: seedPhrase, privateKey: privateKey) {
            material.seedDerivesKey = true
            return
        }
        guard !seed(seedPhrase, derives: privateKey, forAccount: wallet.publicAddress) else {
            material.seedDerivesKey = true
            return
        }
        material.seedDerivesKey = false
        for address in Self.accountAddressVariants(wallet.publicAddress) {
            guard let snapshot = try? keychainService.loadAccountSnapshot(publicAddress: address),
                  snapshot.privateKey == privateKey,
                  seed(snapshot.seedPhrase, derives: privateKey, forAccount: wallet.publicAddress) else { continue }
            do {
                try keychainService.saveSeedPhrase(snapshot.seedPhrase)
                material.seedPhrase = snapshot.seedPhrase
                material.seedDerivesKey = true
                AppLog.log("%@", "[WalletManager] Active seed didn't derive the stored key; put back from this account's snapshot")
            } catch {
                AppLog.log("[WalletManager] Failed to put the active seed back: %@", error.localizedDescription)
            }
            return
        }
        AppLog.log("%@", "[WalletManager] Active seed doesn't derive the stored key and no snapshot proves a better one; left as is")
    }

    /// - Parameter storedAddress: the keychain wallet record's address, used to look up its
    ///   persisted chatting-address index for the seed-fallback derivation. The private-key
    ///   branch needs no index - the stored key IS the chosen identity's key.
    ///   `material`: the slot's key and words as read once at launch (audit 2026-12-10-4 H1).
    private func walletFromLocalKeyMaterial(alias: String, createdAt: Date, storedAddress: String?,
                                            material: inout ActiveKeyMaterial) -> Wallet? {
        if let privateKey = material.privateKey,
           let wallet = try? walletFromPrivateKey(privateKey, alias: alias, createdAt: createdAt) {
            material.privateKeyPublicKey = wallet.publicKey
            return wallet
        }
        let chattingIndex = storedAddress.map { chattingAddressIndex(for: $0) } ?? 0
        let family = storedAddress.map { walletSourceFamily(for: $0) } ?? .kaspaStandard
        if let seedPhrase = material.seedPhrase,
           let keyPair = try? deriveKeysFromSeed(seedPhrase, chattingIndex: UInt32(chattingIndex), family: family) {
            return Wallet(
                publicAddress: keyPair.publicAddress,
                publicKey: keyPair.publicKey,
                alias: alias,
                createdAt: createdAt
            )
        }
        return nil
    }

    private func walletFromPrivateKey(_ privateKey: Data, alias: String, createdAt: Date) throws -> Wallet {
        let publicKeyData = try deriveSchnorrPublicKey(from: privateKey)
        let publicKeyHex = publicKeyData.map { String(format: "%02x", $0) }.joined()
        let settings = SettingsViewModel.loadSettings()
        let kaspaAddress = KaspaAddress.fromPublicKey(publicKeyData, network: settings.networkType)

        return Wallet(
            publicAddress: kaspaAddress.address,
            publicKey: publicKeyHex,
            alias: alias,
            createdAt: createdAt
        )
    }

    private func updateSavedAccounts(from wallet: Wallet?) {
        if let wallet {
            let summary = SavedAccountSummary(wallet: wallet)
            // Same key = same account, on whichever network: switching to testnet re-encodes
            // the address (`walletOnCurrentNetwork`) and must not list the account twice.
            savedAccounts.removeAll {
                Self.isSameAccount($0.publicAddress, summary.publicAddress)
                    || (!summary.publicKey.isEmpty && $0.publicKey == summary.publicKey)
            }
            savedAccounts.insert(summary, at: 0)
            persistSavedAccountsToStorage()
        }
    }

    /// Renames a saved account entry (Onboarding's saved-accounts list). If this account
    /// happens to be the currently active wallet, keeps its alias in sync too.
    func renameSavedAccount(_ account: SavedAccountSummary, to newAlias: String) {
        guard let index = savedAccounts.firstIndex(where: { Self.isSameAccount($0.publicAddress, account.publicAddress) }) else { return }
        let trimmed = newAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        savedAccounts[index].alias = trimmed
        persistSavedAccountsToStorage()

        if isCurrentAccount(account) {
            currentWallet?.alias = trimmed
        }
        // The account in the active slot (signed in, or the last one signed out of): its wallet
        // record is what `loadWallet` reads, so the name goes there too, or the next launch or
        // sign-in would bring the old one back.
        if var stored = try? keychainService.loadWallet(),
           Self.isSameAccount(stored.publicAddress, account.publicAddress), stored.alias != trimmed {
            stored.alias = trimmed
            do {
                try keychainService.saveWallet(stored)
            } catch {
                AppLog.log("[WalletManager] Failed to save renamed wallet record: %@", error.localizedDescription)
            }
        }
    }

    /// The wallet record with the saved-accounts list's name for it. Every rename writes that
    /// list first, so its name is never older than the record's; a record left with an older name
    /// (by a build that renamed only the list) is brought up to date here instead of undoing the
    /// rename.
    private func withSavedAlias(_ wallet: Wallet) -> Wallet {
        guard let saved = savedAccounts.first(where: {
                  Self.isSameAccount($0.publicAddress, wallet.publicAddress)
                      || (!wallet.publicKey.isEmpty && $0.publicKey == wallet.publicKey)
              }) else { return wallet }
        let name = saved.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != wallet.alias else { return wallet }
        var renamed = wallet
        renamed.alias = name
        try? keychainService.saveWallet(renamed)
        return renamed
    }

    private func removeSavedAccountFromStorage(_ account: SavedAccountSummary) {
        savedAccounts.removeAll { Self.isSameAccount($0.publicAddress, account.publicAddress) }
        // entries this build can't read stay saved (audit 2026-12-10-3 M1)
        if savedAccounts.isEmpty && unreadableSavedAccounts.isEmpty {
            UserDefaults.standard.removeObject(forKey: savedAccountsKey)
            keepAccountNames()
        } else {
            persistSavedAccountsToStorage()
        }
    }

    /// Entry by entry. A list this build couldn't read was removed outright, losing every saved account's name; now an
    /// unreadable entry is kept and written back unchanged, and a blob that isn't a list is copied aside first (audit
    /// 2026-12-10-3 M1).
    private func loadSavedAccountsFromStorage() -> [SavedAccountSummary] {
        guard let saved = SavedList.load(SavedAccountSummary.self, key: savedAccountsKey) else {
            unreadableSavedAccounts = []
            return []
        }
        unreadableSavedAccounts = saved.unreadable
        return saved.items
    }

    private func persistSavedAccountsToStorage() {
        SavedList.save(savedAccounts, keeping: unreadableSavedAccounts, key: savedAccountsKey)
        keepAccountNames()
    }

    private func keepAccountNames() {
        keychainService.saveAccountNames(Dictionary(savedAccounts.map { ($0.publicAddress, $0.alias) }, uniquingKeysWith: { first, _ in first }))
    }

    private static let accountsRecoveredKey = "kachat_accounts_recovered_v1"
    /// K deleted and put back: only the account in use came back, the others' words still on the phone with nothing naming them
    /// (audit 2026-12-17). Once per install, from the keys that are there.
    private func recoverSavedAccounts() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.accountsRecoveredKey) else { return }
        guard let addresses = keychainService.accountsWithKeys() else { return }
        let names = keychainService.loadAccountNames()
        // the one in use has its own name in its record, and it's the list's that wins (`withSavedAlias`)
        let current = (try? keychainService.loadWallet()).flatMap { $0 }
        // a chatting address an account has moved on from isn't another account
        let former = savedAccounts.flatMap { previousChattingAddresses(ofAccount: $0.publicAddress) }
        for address in addresses where !(savedAccounts.map(\.publicAddress) + former).contains(where: { Self.isSameAccount($0, address) }) {
            // one from before names were kept: told apart by its address
            let name = current.flatMap { Self.isSameAccount($0.publicAddress, address) ? $0.alias : nil }
                ?? Self.accountAddressVariants(address).compactMap { names[$0] }.first { !$0.isEmpty } ?? ""
            savedAccounts.append(SavedAccountSummary(alias: name.isEmpty ? String(format: AppLocalization.string("Saved Account %@"), String(address.suffix(6))) : name, publicAddress: address))
        }
        if !savedAccounts.isEmpty { persistSavedAccountsToStorage() }
        defaults.set(true, forKey: Self.accountsRecoveredKey)
    }

    private static func resetCovenants() {
        CovenantKeys.reset()
        QuantumSafeAccount.reset()
        // the spending and quantum chain nodes held a minute (audit 2026-12-10-2 L11)
        DerivedNodeCache.reset()
        // the card buy's Ethereum address is the account's too (audit 2026-12-10)
        EthereumAccount.reset()
        WaitingPeriodManager.shared.reset()
        InheritanceManager.shared.reset()
        SlowSends.shared.reset()
        KaspaGiftManager.shared.reset()
        InviteManager.shared.reset()
        GiftRequestManager.shared.reset()
    }

    /// Delivered banners (decrypted message text), pending requests and the badge, when the
    /// signed-in account leaves: Log Out and Delete Account.
    ///
    /// Every pending request but the .kachat renewal and expiry reminders
    /// (`KachatNameReminders`, ids `kachat-reminder-<network>-<wallet tag>-…`): each wallet keeps
    /// its own on purpose, and for a name on a spending address they are the only warning before
    /// it lapses, so Log Out leaves them. Delete Account removes the leaving account's own
    /// (`removeLocalData` → `KachatNameReminders.removeAll(forWallet:)`).
    static func clearNotificationsForSignedOutAccount() {
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        // and a send on hold, which still leaves only once K is open (audit 2026-12-04 M2)
        let keptPrefixes = ["kachat-reminder-", WaitingPeriodManager.reminderPrefix, InheritanceManager.reminderPrefix]
        center.getPendingNotificationRequests { requests in
            let ids = requests.map(\.identifier).filter { id in !keptPrefixes.contains { id.hasPrefix($0) } }
            guard !ids.isEmpty else { return }
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        }
        SharedDataManager.setUnreadCount(0)
        if #available(iOS 16.0, *) {
            center.setBadgeCount(0)
        } else {
            UIApplication.shared.applicationIconBadgeNumber = 0
        }
    }

    /// Clears in-memory chat/contact state so data from a previous account cannot leak into UI.
    /// Keeps on-disk wallet stores intact.
    private func resetInMemoryChatStateForAccountSwitch() {
        ChatService.shared.resetForNewWallet(skipStoreClear: true)
        ContactsManager.shared.clearInMemoryContacts(syncShared: true, updatePush: false)
    }

    /// When this account was first added to the app on this device, stamped once and never
    /// moved.
    ///
    /// `Wallet.createdAt` was `Date()` at every site that builds a Wallet - including switching
    /// back to a saved account and re-importing a seed already on the device - so About's
    /// "Created" showed the last time you signed in, not when the account arrived. Keyed by
    /// address in UserDefaults rather than added to the Wallet model: the value has to survive
    /// the account being logged out and the Keychain record being rebuilt from a snapshot, which
    /// is exactly when the old value was being lost.
    ///
    /// An account already on this device from before this fix has no stamp, so it takes the
    /// creation date currently stored for it - the best evidence available - and keeps that from
    /// then on rather than resetting again on the next switch.
    private func accountAddedDate(for address: String) -> Date {
        let key = accountAddedDateKey(for: address)
        if let stored = UserDefaults.standard.object(forKey: key) as? Date {
            return stored
        }
        let inherited = (try? keychainService.loadWallet())
            .flatMap { Self.isSameAccount($0.publicAddress, address) ? $0.createdAt : nil }
        let date = inherited ?? Date()
        UserDefaults.standard.set(date, forKey: key)
        return date
    }

    private func accountAddedDateKey(for address: String) -> String {
        "kachat_account_added_at.\(address)"
    }

    private func snapshotStoredWalletIfPossible(material: ActiveKeyMaterial) {
        do {
            try snapshotStoredWallet(beforeReplacingWith: nil, material: material)
        } catch {
            AppLog.log("[WalletManager] Failed to snapshot current account: %@", error.localizedDescription)
        }
    }

    /// Where a launch notes that the active slot's keys were found matching and filed as this account's snapshot:
    /// a hash, never the keys (audit 2026-12-10-4 H1).
    static func launchKeysCheckedKey(_ address: String) -> String {
        "kachat_launch_keys_checked_\(address.lowercased())"
    }

    /// A SHA-256 over the slot's words, passphrase and key, and the account's address, chatting index and family:
    /// equal on a later launch only when none of them changed. Only this hash is saved (audit 2026-12-10-4 H1).
    private func launchKeysFingerprint(address: String, seedPhrase: SeedPhrase, privateKey: Data) -> String {
        var data = Data("kachat-launch-keys-v1".utf8)
        for part in [address.lowercased(), String(chattingAddressIndex(for: address)), walletSourceFamily(for: address).rawValue,
                     seedPhrase.words.joined(separator: " "), seedPhrase.passphrase ?? ""] {
            data.append(Data(part.utf8))
            data.append(0)
        }
        data.append(privateKey)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Files the account in the active keychain slot as a snapshot and reads it back, before that
    /// slot is overwritten with `newAddress`'s keys. Throws when the snapshot can't be written or
    /// doesn't read back intact: the caller must then leave the active slot alone, or that
    /// account's keys exist nowhere else. Nothing to protect (no stored keys, or the same
    /// account coming back) is not an error.
    /// `material`: the launch's one read of the slot (audit 2026-12-10-4 H1). Without it (before a switch or an import)
    /// the slot is read here and the snapshot always written and read back, as before.
    private func snapshotStoredWallet(beforeReplacingWith newAddress: String?, material: ActiveKeyMaterial? = nil) throws {
        guard let wallet = try keychainService.loadWallet() else { return }
        let seedPhrase: SeedPhrase
        let privateKey: Data
        if let material {
            guard let readSeed = material.seedPhrase, let readKey = material.privateKey else { return }
            seedPhrase = readSeed
            privateKey = readKey
        } else {
            guard let readSeed = try keychainService.loadSeedPhrase(),
                  let readKey = try keychainService.loadPrivateKey() else { return }
            seedPhrase = readSeed
            privateKey = readKey
        }
        if let newAddress, Self.isSameAccount(wallet.publicAddress, newAddress) { return }
        let checkedKey = Self.launchKeysCheckedKey(wallet.publicAddress)
        let fingerprint = launchKeysFingerprint(address: wallet.publicAddress, seedPhrase: seedPhrase, privateKey: privateKey)
        // A launch with the same keys as the one that last filed and read back this snapshot, which is still there:
        // nothing to rewrite (audit 2026-12-10-4 H1: two wraps, two writes and a read-back on every launch). Asked
        // without decrypting it. Only at launch: before the slot is overwritten it is always written and read back.
        if newAddress == nil, material != nil, UserDefaults.standard.string(forKey: checkedKey) == fingerprint,
           (try? keychainService.hasAccountSnapshot(publicAddress: wallet.publicAddress)) == true {
            return
        }
        // the repair's answer, when it was for this record's account; else worked out here
        let checked = material.flatMap { $0.seedCheckedFor == wallet.publicAddress ? $0.seedDerivesKey : nil }
        let seedDerivesKey = checked ?? seed(seedPhrase, derives: privateKey, forAccount: wallet.publicAddress)
        // A seed that doesn't derive this slot's key (a kill between writing the two) must not
        // replace a snapshot that can still be read: it may be the only copy of the right words.
        // Unreadable right now throws, and that replaces nothing either.
        if !seedDerivesKey,
           let filed = try keychainService.loadAccountSnapshot(publicAddress: wallet.publicAddress) {
            guard newAddress == nil || filed.privateKey == privateKey else {
                throw KasiaError.keychainError(AppLocalization.string("The current account's keys couldn't be backed up on this device, so nothing was changed. Try again."))
            }
            return
        }
        UserDefaults.standard.removeObject(forKey: checkedKey)
        try keychainService.saveAccountSnapshot(wallet: wallet, seedPhrase: seedPhrase, privateKey: privateKey)
        guard let back = try keychainService.loadAccountSnapshot(publicAddress: wallet.publicAddress),
              back.privateKey == privateKey, back.seedPhrase.words == seedPhrase.words,
              back.seedPhrase.passphrase == seedPhrase.passphrase else {
            throw KasiaError.keychainError(AppLocalization.string("The current account's keys couldn't be backed up on this device, so nothing was changed. Try again."))
        }
        // filed and read back intact, from words that derive the key: later launches can skip both
        if seedDerivesKey { UserDefaults.standard.set(fingerprint, forKey: checkedKey) }
    }

    /// True only when the chatting-address balance is a CONFIRMED zero. `balanceSompi` is `nil`
    /// until the first UTXO fetch (or cached-balance load) completes, so an unknown/still-loading
    /// balance never counts as zero - only an actual fetched/cached 0. Reactive: `balanceSompi`
    /// lives on the published `currentWallet`, so observers re-evaluate the moment any
    /// refresh/UTXO push reports funds. Drives the zero-balance compose gates in 1:1 and group
    /// chats.
    var hasConfirmedZeroChattingBalance: Bool {
        guard let balance = currentWallet?.balanceSompi else { return false }
        return balance == 0
    }

    /// Refresh balance by summing UTXOs for the current wallet. `force` skips the few-seconds
    /// reuse below; event-driven callers (a UTXO change, a spend, a wallet load, pull to refresh)
    /// pass it, since they know the balance may have just moved.
    func refreshBalance(force: Bool = false) async throws -> UInt64 {
        guard let wallet = currentWallet else {
            throw KasiaError.walletNotFound
        }
        // Every toolbar balance label refreshes on appear, and so does the chat list, so one tab
        // switch used to fire several refreshes back to back. Answers from the last one if it is
        // only seconds old.
        if !force, let last = lastBalanceRefresh, last.address == wallet.publicAddress,
           Date().timeIntervalSince(last.at) < 5 {
            return last.total
        }
        let read = try await nodePool.getUtxosByAddressesSourced([wallet.publicAddress])
        // an empty answer from the REST API alone says nothing: the balance and its saved figure stay (audit 2026-12-08-4
        // M3: it read 0, saved, and "Tap To Fund" showed); told by the read itself (2026-12-08-5 L29)
        if read.fromRest, read.utxos.isEmpty {
            throw KasiaError.networkError(ChatService.noNodeAnsweredMessage)
        }
        let utxos = read.utxos
        let total = utxos.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        await MainActor.run {
            // Only when it moved: assigning `currentWallet` publishes WalletManager, which
            // re-renders every tab root and every chat list row, for an unchanged balance.
            if var w = self.currentWallet, w.publicAddress == wallet.publicAddress, w.balanceSompi != total {
                w.balanceSompi = total
                self.currentWallet = w
            }
        }
        lastBalanceRefresh = (wallet.publicAddress, Date(), total)
        storeCachedBalance(total, for: wallet.publicAddress)
        return total
    }

    /// Update balance from a UTXO fetch if it targets the current wallet.
    func updateBalanceIfCurrentWallet(address: String, utxos: [UTXO]) {
        guard let wallet = currentWallet, wallet.publicAddress == address else { return }
        // never 0 from an empty REST-only answer (M3)
        if utxos.isEmpty, NodePoolService.shared.answeredByRestOnly([address]) { return }
        let total = utxos.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        if wallet.balanceSompi == total { return }
        var updated = wallet
        updated.balanceSompi = total
        currentWallet = updated
        storeCachedBalance(total, for: address)
    }

    private func balanceCacheKey(for address: String) -> String {
        "\(balanceCachePrefix)\(address)"
    }

    private func loadCachedBalance(for address: String) -> UInt64? {
        let key = balanceCacheKey(for: address)
        if let number = UserDefaults.standard.object(forKey: key) as? NSNumber {
            return number.uint64Value
        }
        if let value = UserDefaults.standard.object(forKey: key) as? UInt64 {
            return value
        }
        return nil
    }

    private func storeCachedBalance(_ sompi: UInt64, for address: String) {
        let key = balanceCacheKey(for: address)
        UserDefaults.standard.set(NSNumber(value: sompi), forKey: key)
    }

    /// Derive the raw private key from seed phrase
    private func derivePrivateKeyFromSeed(_ seedPhrase: SeedPhrase) -> Data? {
        // Must use the same passphrase as `deriveKeysFromSeed`, or the persisted private key
        // won't match the derived address and the wallet-reconciliation path will keep "repairing"
        // the record on every launch.
        guard let seed = bip39.mnemonicToSeed(seedPhrase.phrase, passphrase: seedPhrase.passphrase ?? "") else {
            return nil
        }

        // Family + index are the CURRENT wallet's persisted identity parameters (standard
        // family / index 0 unless the user imported from another wallet type or picked a
        // different identity index), so this fallback re-derives the key that actually matches
        // the stored wallet record.
        let baseNode = identityBaseNode(seed: seed, family: currentWalletSourceFamily)
        return identityPrivateKey(at: UInt32(currentChattingAddressIndex), baseNode: baseNode, family: currentWalletSourceFamily)
    }

    /// The chatting address a seed would produce with `passphrase`, without committing anything.
    ///
    /// Exists for the passphrase step, where seeing address #0 change as you type is the only
    /// direct evidence that a passphrase opens a DIFFERENT account rather than unlocking the same
    /// one - which is the single thing people get wrong about passphrases. Returns nil when the
    /// words are not a valid mnemonic.
    func previewChattingAddress(
        words: [String],
        passphrase: String,
        chattingIndex: UInt32 = 0,
        family: WalletSourceFamily = .kaspaStandard
    ) -> String? {
        let seed = SeedPhrase(words: words, passphrase: passphrase.isEmpty ? nil : passphrase)
        return try? deriveKeysFromSeed(seed, chattingIndex: chattingIndex, family: family).publicAddress
    }

    private func deriveKeysFromSeed(_ seedPhrase: SeedPhrase, chattingIndex: UInt32 = 0, family: WalletSourceFamily = .kaspaStandard) throws -> (publicKey: String, publicAddress: String, privateKey: Data) {
        // Derive seed using BIP39 standard (PBKDF2 with 2048 iterations). The optional BIP39
        // passphrase carried on the SeedPhrase changes the derived account entirely; reading it
        // here (rather than hardcoding "") is what makes relaunch, reconciliation and
        // `getPrivateKey` all passphrase-correct for free. Must match `derivePrivateKeyFromSeed`.
        guard var seed = bip39.mnemonicToSeed(seedPhrase.phrase, passphrase: seedPhrase.passphrase ?? "") else {
            throw KasiaError.invalidSeedPhrase
        }
        defer { seed.zeroOut() }

        // Identity path is family-dependent (see WalletSourceFamily): the standard family is
        // m/44'/111111'/0'/0/<chattingIndex> (111111 / 0x1B207 is Kaspa's coin type); imported
        // seeds from other wallets may use the legacy 972 branch, the single Chainge leaf, or
        // OneKey's tweaked standard key. chattingIndex is 0 for every fresh import/create;
        // nonzero only when the user chose a different identity index (setChattingAddress).
        let baseNode = identityBaseNode(seed: seed, family: family)
        guard let privateKeyData = identityPrivateKey(at: chattingIndex, baseNode: baseNode, family: family) else {
            throw KasiaError.apiError("This wallet type has no address at index \(chattingIndex).")
        }

        // Derive public key using secp256k1
        let publicKeyData = try deriveSchnorrPublicKey(from: privateKeyData)

        // Create Kaspa address using bech32 encoding
        let settings = SettingsViewModel.loadSettings()
        let network = settings.networkType

        let kaspaAddress = KaspaAddress.fromPublicKey(publicKeyData, network: network)
        let publicAddress = kaspaAddress.address

        // Public key as hex
        let publicKeyHex = publicKeyData.map { String(format: "%02x", $0) }.joined()

        // Return the private key too so callers (import/create) don't re-run the whole
        // PBKDF2 + BIP32 derivation a second time just to persist it - that double derivation on
        // the main actor was a measurable stutter at sign-in.
        return (publicKeyHex, publicAddress, privateKeyData)
    }

    // MARK: - Family-aware identity derivation core

    /// The family's shared base node, from which each address index derives with one final step
    /// (see `identityPrivateKey(at:baseNode:family:)` for how the index applies per family).
    /// Deriving this once per scan/import is the expensive part (HMAC-SHA512 chain); mirrors the
    /// `spendingChangeKey()` reuse pattern.
    private func identityBaseNode(seed: Data, family: WalletSourceFamily) -> (key: Data, chainCode: Data) {
        let masterKey = deriveMasterKey(from: seed)
        let purpose = deriveChildKey(from: masterKey, index: 44 | 0x80000000)               // 44'
        switch family {
        case .kaspaStandard, .oneKey:
            // m/44'/111111'/0'/0 - OneKey shares the standard chain; only the final key gets
            // its tweak.
            let coinType = deriveChildKey(from: purpose, index: 111111 | 0x80000000)        // 111111'
            let account = deriveChildKey(from: coinType, index: 0 | 0x80000000)             // 0'
            return deriveChildKey(from: account, index: 0)                                  // 0 (receive)
        case .kaspaLegacy972:
            // m/44'/972/0'/0' - 972 deliberately NOT hardened (replicates KasWare's
            // "m/44'/972/0'" string exactly); change level hardened, final index hardened too
            // (applied in identityPrivateKey).
            let coinType = deriveChildKey(from: purpose, index: 972)                        // 972 (normal!)
            let account = deriveChildKey(from: coinType, index: 0 | 0x80000000)             // 0'
            return deriveChildKey(from: account, index: 0 | 0x80000000)                     // 0' (receive)
        case .chainge:
            // m/44'/111111'/0' - the single 0' leaf is applied as the "index 0" step below.
            let coinType = deriveChildKey(from: purpose, index: 111111 | 0x80000000)        // 111111'
            return deriveChildKey(from: coinType, index: 0 | 0x80000000)                    // 0'
        }
    }

    /// Applies the family's index rule to the base node. Returns nil for indexes the family
    /// does not have (Chainge has exactly one address) or if the OneKey tweak fails.
    private func identityPrivateKey(at index: UInt32, baseNode: (key: Data, chainCode: Data), family: WalletSourceFamily) -> Data? {
        switch family {
        case .kaspaStandard:
            return deriveChildKey(from: baseNode, index: index).key                          // .../0/{i}
        case .kaspaLegacy972:
            guard index < 0x80000000 else { return nil }
            return deriveChildKey(from: baseNode, index: index | 0x80000000).key             // .../0'/{i'}
        case .chainge:
            guard index == 0 else { return nil }
            return deriveChildKey(from: baseNode, index: 0 | 0x80000000).key                 // .../0' (single)
        case .oneKey:
            let raw = deriveChildKey(from: baseNode, index: index).key                       // .../0/{i}, then tweak
            return oneKeyTweakedPrivateKey(raw)
        }
    }

    /// OneKey's BIP340 taproot-style key tweak, replicated from KasWare's
    /// `_onekeyPrivateKeyFromOriginPrivateKey` (bip340.ts): if the compressed pubkey has an odd
    /// Y (0x03 prefix), negate the private key mod n; then add
    /// taggedHash("TapTweak", xOnlyPubkey) mod n. The address derives from the tweaked key.
    private func oneKeyTweakedPrivateKey(_ privateKey: Data) -> Data? {
        guard let compressed = try? deriveCompressedPublicKey(from: privateKey), compressed.count == 33 else {
            return nil
        }
        var priv = privateKey
        if compressed.first == 0x03 {
            priv = negateModN(priv)
        }
        let xOnly = Data(compressed.dropFirst())
        let tweak = taggedSHA256(tag: "TapTweak", data: xOnly)
        do {
            let key = try P256K.Signing.PrivateKey(dataRepresentation: priv)
            let tweaked = try key.add(Array(tweak))
            return tweaked.dataRepresentation
        } catch {
            return nil
        }
    }

    /// BIP340 tagged hash: SHA256(SHA256(tag) || SHA256(tag) || data).
    private func taggedSHA256(tag: String, data: Data) -> Data {
        let tagHash = Data(SHA256.hash(data: Data(tag.utf8)))
        return Data(SHA256.hash(data: tagHash + tagHash + data))
    }

    /// n - key (big-endian, 32 bytes). Valid private keys are nonzero and < n, so no reduction
    /// is needed beyond the plain subtraction.
    private func negateModN(_ key: Data) -> Data {
        let n = Self.secp256k1_n
        let keyBytes = [UInt8](key)
        var result = [UInt8](repeating: 0, count: 32)
        var borrow: Int16 = 0
        for i in (0..<32).reversed() {
            let diff = Int16(n[i]) - Int16(keyBytes[i]) - borrow
            if diff < 0 {
                result[i] = UInt8((diff + 256) & 0xFF)
                borrow = 1
            } else {
                result[i] = UInt8(diff & 0xFF)
                borrow = 0
            }
        }
        return Data(result)
    }

    #if DEBUG
    private func logPrivateKeyStorageStatus() {
        let preStatus = keychainService.privateKeyStorageStatus()
        AppLog.log("[WalletManager] Private key storage (pre-migration): %@", preStatus)

        do {
            let migratedKey = try keychainService.loadPrivateKey()
            if migratedKey == nil {
                AppLog.log("[WalletManager] Private key migration check: no key found")
            }
        } catch {
            AppLog.log("[WalletManager] Private key migration check failed: %@", error.localizedDescription)
        }

        let postStatus = keychainService.privateKeyStorageStatus()
        AppLog.log("[WalletManager] Private key storage (post-migration): %@", postStatus)
    }
    #endif

    /// Derive master key from seed using BIP32
    func deriveMasterKey(from seed: Data) -> (key: Data, chainCode: Data) {
        let key = SymmetricKey(data: "Bitcoin seed".data(using: .utf8)!)
        let hmac = HMAC<SHA512>.authenticationCode(for: seed, using: key)
        let hmacData = Data(hmac)

        let privateKey = hmacData.prefix(32)
        let chainCode = hmacData.suffix(32)

        return (Data(privateKey), Data(chainCode))
    }

    // secp256k1 curve order n
    private static let secp256k1_n: [UInt8] = [
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE,
        0xBA, 0xAE, 0xDC, 0xE6, 0xAF, 0x48, 0xA0, 0x3B,
        0xBF, 0xD2, 0x5E, 0x8C, 0xD0, 0x36, 0x41, 0x41
    ]

    /// Derive child key using BIP32
    func deriveChildKey(from parent: (key: Data, chainCode: Data), index: UInt32) -> (key: Data, chainCode: Data) {
        var data = Data()

        if index >= 0x80000000 {
            // Hardened derivation
            data.append(0x00)
            data.append(parent.key)
        } else {
            // Normal derivation - need public key
            if let pubKey = try? deriveCompressedPublicKey(from: parent.key) {
                data.append(pubKey)
            } else {
                data.append(0x00)
                data.append(parent.key)
            }
        }

        // Append index as big-endian
        data.append(UInt8((index >> 24) & 0xFF))
        data.append(UInt8((index >> 16) & 0xFF))
        data.append(UInt8((index >> 8) & 0xFF))
        data.append(UInt8(index & 0xFF))

        let key = SymmetricKey(data: parent.chainCode)
        let hmac = HMAC<SHA512>.authenticationCode(for: data, using: key)
        let hmacData = Data(hmac)

        let il = Data(hmacData.prefix(32))
        let ir = Data(hmacData.suffix(32))

        // Use secp256k1 library's tweak_add for proper scalar addition (mod n)
        // This is what Kaspa's Rust implementation uses
        do {
            let parentPrivKey = try P256K.Signing.PrivateKey(dataRepresentation: parent.key)
            let childPrivKey = try parentPrivKey.add(Array(il))
            return (childPrivKey.dataRepresentation, ir)
        } catch {
            // Fallback to manual addition if tweak fails (shouldn't happen with valid keys)
            let childKey = addModN(il, parent.key)
            return (childKey, ir)
        }
    }

    /// Add two 32-byte big integers modulo secp256k1 curve order n (fallback only)
    private func addModN(_ a: Data, _ b: Data) -> Data {
        // First, add a + b as big integers
        var result = [UInt8](repeating: 0, count: 33) // Extra byte for overflow
        var carry: UInt16 = 0

        for i in (0..<32).reversed() {
            let sum = UInt16(a[i]) + UInt16(b[i]) + carry
            result[i + 1] = UInt8(sum & 0xFF)
            carry = sum >> 8
        }
        result[0] = UInt8(carry)

        // Now reduce modulo n if result >= n
        let n = Self.secp256k1_n

        // Compare result with n (result has 33 bytes, n has 32)
        var resultIsGreaterOrEqual = result[0] > 0 // If there's overflow, definitely greater

        if !resultIsGreaterOrEqual {
            // Compare the 32-byte portions
            for i in 0..<32 {
                if result[i + 1] > n[i] {
                    resultIsGreaterOrEqual = true
                    break
                } else if result[i + 1] < n[i] {
                    break
                }
            }
            // If all bytes equal, result == n, so still need to reduce
            if !resultIsGreaterOrEqual {
                var allEqual = true
                for i in 0..<32 {
                    if result[i + 1] != n[i] {
                        allEqual = false
                        break
                    }
                }
                if allEqual {
                    resultIsGreaterOrEqual = true
                }
            }
        }

        if resultIsGreaterOrEqual {
            // Subtract n from result
            var borrow: Int16 = 0
            for i in (0..<32).reversed() {
                let diff = Int16(result[i + 1]) - Int16(n[i]) - borrow
                if diff < 0 {
                    result[i + 1] = UInt8((diff + 256) & 0xFF)
                    borrow = 1
                } else {
                    result[i + 1] = UInt8(diff & 0xFF)
                    borrow = 0
                }
            }
            // Handle borrow from the overflow byte
            result[0] = UInt8(Int16(result[0]) - borrow)
        }

        // Return last 32 bytes
        return Data(result.suffix(32))
    }

    /// Derive compressed public key (33 bytes) from private key using secp256k1
    private func deriveCompressedPublicKey(from privateKey: Data) throws -> Data {
        let privKey = try P256K.Signing.PrivateKey(dataRepresentation: privateKey)
        return privKey.publicKey.dataRepresentation
    }

    /// Derive Schnorr public key (32 bytes, x-only) from private key using secp256k1
    func deriveSchnorrPublicKey(from privateKey: Data) throws -> Data {
        let privKey = try P256K.Schnorr.PrivateKey(dataRepresentation: privateKey)
        // Get the x-only public key for Schnorr (32 bytes)
        return Data(privKey.xonly.bytes)
    }

    // MARK: - Chatting-address index (choose identity at import)
    //
    // An imported seed may hold its real identity at a nonzero index on the identity chain
    // (m/44'/111111'/0'/0/<index>) - e.g. the user's KNS domain sits on index 45 in another
    // wallet. The Welcome Guide's funding step (import runs only) lets the user scan that chain
    // and pick a different index as their chatting address. The chosen index is persisted in
    // UserDefaults keyed by the DERIVED address, so every path that re-derives from the seed
    // (getPrivateKey's fallback, reconcileWalletWithLocalKeyMaterialIfNeeded's repair) can find
    // the right index from the wallet record it already has. The keychain-stored private key is
    // simply the chosen index's key, so normal loads never re-derive at all.
    //
    // Collision note: the spending chain lives on a DIFFERENT hardened account branch
    // (m/44'/111111'/1'/0/<index>, see WalletManager+SpendingAddresses.swift), so a chosen
    // identity index can never collide with any spending address - no reservation needed.
    //
    // DECISION: the spending chain stays on KaChat's own m/44'/111111'/1' branch REGARDLESS of
    // the imported wallet's source family. Spending addresses are funds KaChat itself controls
    // and reveals (payment pools, fresh change, reservations) - they are not something the
    // source wallet ever derived, so there is nothing to "find" on the source family's branch,
    // and keeping them on the fixed account-1' branch means no source family (standard account
    // 0', legacy 972, Chainge's single 0' leaf, OneKey's tweaked account-0' keys) can ever
    // collide with them.

    private func chattingIndexKey(for address: String) -> String {
        "kachat_chatting_address_index_\(address)"
    }

    /// Persisted identity-chain index for a derived chatting address (0 when never customized).
    /// Read on either network's encoding of the address: the wallet record keeps the one it was
    /// saved with, and after a mainnet/testnet switch the running address is the other one.
    func chattingAddressIndex(for address: String) -> Int {
        for variant in Self.accountAddressVariants(address) {
            if let index = UserDefaults.standard.object(forKey: chattingIndexKey(for: variant)) as? Int {
                return index
            }
        }
        return 0
    }

    /// Identity-chain index of the active wallet's chatting address (0 = the standard identity).
    var currentChattingAddressIndex: Int {
        guard let address = currentWallet?.publicAddress else { return 0 }
        return chattingAddressIndex(for: address)
    }

    /// Written under both networks' encodings, so a mainnet/testnet switch reads the same index.
    private func persistChattingAddressIndex(_ index: Int, for address: String) {
        for variant in Self.accountAddressVariants(address) {
            if index == 0 {
                UserDefaults.standard.removeObject(forKey: chattingIndexKey(for: variant))
            } else {
                UserDefaults.standard.set(index, forKey: chattingIndexKey(for: variant))
            }
        }
    }

    // MARK: - Previous chatting addresses

    private func previousChattingAddressesKey(for address: String) -> String {
        "kachat_previous_chatting_addresses_\(address)"
    }

    /// The chatting addresses this account used before its current one. Their messages, contacts
    /// and the rest stay on the phone, under those addresses, until the account is removed. One
    /// since added as an account of its own is left out: from then on that data is that account's.
    private func previousChattingAddresses(ofAccount address: String) -> [String] {
        let stored = Self.accountAddressVariants(address)
            .compactMap { UserDefaults.standard.stringArray(forKey: previousChattingAddressesKey(for: $0)) }
            .first ?? []
        return stored.filter { old in
            !Self.isSameAccount(old, address)
                && !savedAccounts.contains { Self.isSameAccount($0.publicAddress, old) }
        }
    }

    /// `address` on both networks, then each previous chatting address on both networks.
    private func addressesHoldingLocalData(ofAccount address: String) -> [String] {
        ([address] + previousChattingAddresses(ofAccount: address)).flatMap { Self.accountAddressVariants($0) }
    }

    /// `previous` is now behind `newAddress`: its list moves over with it, written under both
    /// networks' encodings like the chatting index. Coming back to an old address takes it off.
    private func movePreviousChattingAddresses(from previous: String, to newAddress: String) {
        let addresses = (previousChattingAddresses(ofAccount: previous) + [previous])
            .filter { !Self.isSameAccount($0, newAddress) }
        for variant in Self.accountAddressVariants(previous) {
            UserDefaults.standard.removeObject(forKey: previousChattingAddressesKey(for: variant))
        }
        for variant in Self.accountAddressVariants(newAddress) {
            if addresses.isEmpty {
                UserDefaults.standard.removeObject(forKey: previousChattingAddressesKey(for: variant))
            } else {
                UserDefaults.standard.set(addresses, forKey: previousChattingAddressesKey(for: variant))
            }
        }
    }

    // MARK: - Source-wallet family persistence (same pattern as the chatting index)

    private func walletSourceFamilyKey(for address: String) -> String {
        "kachat_wallet_source_family_\(address)"
    }

    /// Persisted identity path family for a derived address (`.kaspaStandard` when never
    /// customized - every pre-existing wallet).
    /// Read on either network's encoding of the address, like the chatting index.
    func walletSourceFamily(for address: String) -> WalletSourceFamily {
        for variant in Self.accountAddressVariants(address) {
            if let raw = UserDefaults.standard.string(forKey: walletSourceFamilyKey(for: variant)),
               let family = WalletSourceFamily(rawValue: raw) {
                return family
            }
        }
        return .kaspaStandard
    }

    /// Identity path family of the active wallet.
    var currentWalletSourceFamily: WalletSourceFamily {
        guard let address = currentWallet?.publicAddress else { return .kaspaStandard }
        return walletSourceFamily(for: address)
    }

    private func persistWalletSourceFamily(_ family: WalletSourceFamily, for address: String) {
        for variant in Self.accountAddressVariants(address) {
            if family == .kaspaStandard {
                UserDefaults.standard.removeObject(forKey: walletSourceFamilyKey(for: variant))
            } else {
                UserDefaults.standard.set(family.rawValue, forKey: walletSourceFamilyKey(for: variant))
            }
        }
    }

    /// Shared identity base node for the ACTIVE wallet's family, derived once for a whole scan -
    /// mirrors `spendingChangeKey()` in WalletManager+SpendingAddresses.swift (same reasoning:
    /// the seed decrypt + PBKDF2 + hardened derivations dominate, and only the final per-index
    /// step differs).
    private func chattingScanBase() -> (node: (key: Data, chainCode: Data), family: WalletSourceFamily)? {
        guard let seedPhrase = try? getSeedPhrase() else { return nil }
        guard var seed = bip39.mnemonicToSeed(seedPhrase.phrase, passphrase: seedPhrase.passphrase ?? "") else { return nil }
        defer { seed.zeroOut() }
        let family = currentWalletSourceFamily
        return (identityBaseNode(seed: seed, family: family), family)
    }

    private func chattingAddress(at index: Int, baseNode: (key: Data, chainCode: Data), family: WalletSourceFamily) -> String? {
        guard index >= 0, let privateKey = identityPrivateKey(at: UInt32(index), baseNode: baseNode, family: family) else { return nil }
        guard let publicKeyData = try? deriveSchnorrPublicKey(from: privateKey) else { return nil }
        let network = SettingsViewModel.loadSettings().networkType
        return KaspaAddress.fromPublicKey(publicKeyData, network: network).address
    }

    /// Family-aware: single-address families (Chainge) only ever yield index 0; hardened-index
    /// families (legacy 972) and the OneKey tweak are handled inside chattingAddress.
    private func chattingAddresses(indices: Range<Int>, baseNode: (key: Data, chainCode: Data), family: WalletSourceFamily) -> [(index: Int, address: String)] {
        var derived: [(index: Int, address: String)] = []
        for index in indices {
            guard family.supportsIndexScan || index == 0 else { break }
            guard let address = chattingAddress(at: index, baseNode: baseNode, family: family) else { continue }
            derived.append((index, address))
        }
        return derived
    }

    /// Address #0 of every wallet type these words could be, for an import before there's an
    /// account: the rows "See Every Wallet Type" offers. Needs no network.
    func importAddressesAtZero(words: [String], passphrase: String) -> [ImportAccountCandidate] {
        let seedPhrase = SeedPhrase(words: words, passphrase: passphrase.isEmpty ? nil : passphrase)
        guard var seed = bip39.mnemonicToSeed(seedPhrase.phrase, passphrase: seedPhrase.passphrase ?? "") else { return [] }
        defer { seed.zeroOut() }
        return WalletSourceFamily.allCases.flatMap { importCandidates(seed: seed, family: $0, indices: 0..<1) }
    }

    /// Import's auto-detect: every wallet type's addresses, keeping the ones with funds, plus any
    /// address #0 with transaction history (a chat identity or an emptied wallet holds no coins).
    /// The wallet type holding the most comes first and each type's addresses are in index order,
    /// so the first entry is the likeliest account. Empty when nothing has any activity; nil when
    /// the words are invalid or the balances couldn't be checked.
    func findImportAccounts(words: [String], passphrase: String) async -> [ImportAccountCandidate]? {
        let seedPhrase = SeedPhrase(words: words, passphrase: passphrase.isEmpty ? nil : passphrase)
        guard var seed = bip39.mnemonicToSeed(seedPhrase.phrase, passphrase: seedPhrase.passphrase ?? "") else { return nil }
        let candidates = WalletSourceFamily.allCases.flatMap {
            importCandidates(seed: seed, family: $0, indices: $0.importSearchDepth)
        }
        seed.zeroOut()
        guard !candidates.isEmpty else { return nil }

        async let balances = try? NodePoolService.shared.getUtxosByAddresses(candidates.map(\.address))
        async let used = addressesWithHistory(candidates.filter { $0.index == 0 }.map(\.address))
        guard let utxos = await balances else { return nil }
        let withHistory = await used

        var balanceByAddress: [String: UInt64] = [:]
        for utxo in utxos {
            balanceByAddress[utxo.address] = (balanceByAddress[utxo.address] ?? 0).addingSaturated(utxo.amount)
        }
        var totals: [WalletSourceFamily: UInt64] = [:]
        var active: [ImportAccountCandidate] = []
        for var candidate in candidates {
            candidate.balanceSompi = balanceByAddress[candidate.address] ?? 0
            candidate.hasHistory = withHistory.contains(candidate.address)
            guard candidate.balanceSompi > 0 || candidate.hasHistory else { continue }
            totals[candidate.family, default: 0] += candidate.balanceSompi
            active.append(candidate)
        }
        let familyOrder = WalletSourceFamily.allCases
        return active.sorted { lhs, rhs in
            guard lhs.family != rhs.family else { return lhs.index < rhs.index }
            let (left, right) = (totals[lhs.family] ?? 0, totals[rhs.family] ?? 0)
            if left != right { return left > right }
            // Ties go to the earlier type, so the standard wallet wins when nothing tells them apart.
            return (familyOrder.firstIndex(of: lhs.family) ?? 0) < (familyOrder.firstIndex(of: rhs.family) ?? 0)
        }
    }

    private func importCandidates(seed: Data, family: WalletSourceFamily, indices: Range<Int>) -> [ImportAccountCandidate] {
        let baseNode = identityBaseNode(seed: seed, family: family)
        return chattingAddresses(indices: indices, baseNode: baseNode, family: family).map {
            ImportAccountCandidate(family: family, index: $0.index, address: $0.address)
        }
    }

    /// The addresses with at least one transaction. A failed probe counts as no history: this only
    /// ranks what import shows first, and every wallet type stays one tap away.
    private func addressesWithHistory(_ addresses: [String]) async -> Set<String> {
        let restBase = AppSettings.load().kaspaRestAPIURL
        return await withTaskGroup(of: String?.self) { group in
            for address in addresses {
                group.addTask { await Self.addressHasHistory(address, restBase: restBase) ? address : nil }
            }
            var found = Set<String>()
            for await address in group {
                if let address { found.insert(address) }
            }
            return found
        }
    }

    private nonisolated static func addressHasHistory(_ address: String, restBase: String) async -> Bool {
        struct TransactionsCount: Decodable { let total: Int }
        guard var components = URLComponents(string: restBase) else { return false }
        components.path += "/addresses/\(address)/transactions-count"
        guard let url = components.url else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let count = try? JSONDecoder().decode(TransactionsCount.self, from: data) else { return false }
        return count.total > 0
    }

    /// Derives the given identity-chain index range and checks every address in BATCH for KAS
    /// balance (one pooled node read) and .kachat names. Returns ALL scanned candidates in index
    /// order; the caller filters for interesting ones. Nil when derivation fails (no seed). Throws
    /// when no node answered the balance read: a failed read showed every address as 0, hid the
    /// funded ones and moved past them (audit 2026-12-10-3 M18).
    func scanChattingAddressCandidates(indices: Range<Int>) async throws -> [ChattingAddressCandidate]? {
        guard !indices.isEmpty, let (baseNode, family) = chattingScanBase() else { return nil }

        let derived = chattingAddresses(indices: indices, baseNode: baseNode, family: family)
        guard !derived.isEmpty else { return nil }
        let addresses = derived.map(\.address)

        // a node's answer only: an empty answer from the REST API alone says nothing (M18)
        let utxos = try await ChatService.shared.nodeAnsweredUtxos(addresses)
        var balanceByAddress: [String: UInt64] = [:]
        // by the asked address, also when the pool left a coin's address empty (audit 2026-12-10-3 R4)
        for (address, coins) in UTXOsByAddress.group(utxos, asked: addresses) {
            balanceByAddress[address] = coins.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        }

        let kachatNamesByAddress = await NameServicesClient.shared.kachatNames(of: addresses)

        return derived.map { entry in
            ChattingAddressCandidate(
                index: entry.index,
                address: entry.address,
                balanceSompi: balanceByAddress[entry.address.lowercased()] ?? 0,
                kachatNames: kachatNamesByAddress[entry.address] ?? []
            )
        }
    }

    /// Switches the wallet's identity to the chatting address at `index` on the identity chain.
    ///
    /// This is a CLEAN identity selection, not a migration: nothing is moved or deleted. If the
    /// imported seed's current (index-0) identity already synced conversation history, that
    /// history lives on-chain and in its own address-keyed storage scope (MessageStore SQLite
    /// is keyed by wallet address) - switching simply parks it there, and the UI
    /// confirms with the user first when any conversations exist (see
    /// ChattingAddressDetailView). In-flight sync races are handled the same way any account
    /// switch is: `importWallet` stops polling first, and ChatService's write-time
    /// `isActiveWallet` guard drops anything that still slips through. It funnels through
    /// `importWallet(from:alias:chattingAddressIndex:)` with the already-stored seed, so every
    /// identity consumer switches exactly like an account import does: keychain wallet record +
    /// private key (re-derived for the chosen index), `currentWallet`/`publicAddress`,
    /// `getPrivateKey()` (handshakes/ECIES encryption), ContactsManager scope, MessageStore's
    /// per-wallet SQLite (a fresh file keyed by the new address - the old address's store was
    /// empty since no conversations existed), the group scope, share-extension shared data, and ChatService polling + UTXO
    /// subscriptions (restarted for the new address; push registration always reads
    /// `currentWallet.publicAddress` live at register time).
    func setChattingAddress(index: Int) async throws {
        guard index >= 0 else {
            throw KasiaError.apiError("Invalid chatting address index")
        }
        guard index != currentChattingAddressIndex else { return }
        guard let seedPhrase = try keychainService.loadSeedPhrase() else {
            throw KasiaError.walletNotFound
        }

        let alias = currentWallet?.alias ?? "My Account"
        let previousAddress = currentWallet?.publicAddress
        let previousWallet = currentWallet
        // Captured BEFORE the import switches currentWallet: the index moves WITHIN the wallet's
        // source family (a Kaspanet Web seed keeps scanning/deriving on the 972 branch).
        let family = currentWalletSourceFamily

        _ = try await importWallet(from: seedPhrase, alias: alias, chattingAddressIndex: index, family: family,
                                   kind: previousAddress.map { WalletOnly.contains($0) ? .walletOnly : .social })

        // The old identity's saved-account entry and snapshot are stale the moment the switch
        // lands - the account IS the same seed, now living at the new address. Without this the
        // saved-accounts list keeps a dead index-0 row forever.
        if let previousAddress, let newAddress = currentWallet?.publicAddress, previousAddress != newAddress {
            AccountBackupStatus.shared.moveStatus(from: previousAddress, to: newAddress)
            savedAccounts.removeAll { $0.publicAddress == previousAddress }
            persistSavedAccountsToStorage()
            movePreviousChattingAddresses(from: previousAddress, to: newAddress)
            GiftLinkWatch.moveOwners(from: previousAddress, to: newAddress)
            // filed under either network's form of it
            for variant in Self.accountAddressVariants(previousAddress) { try? keychainService.deleteAccountSnapshot(publicAddress: variant) }
            // the spending chain's state is kept under the chatting address: carried over, then a
            // Discover in the background, so a restore's addresses don't vanish from Wallet and
            // handed-out slots aren't handed out again (audit 2026-12-10-2 M3)
            await carrySpendingState(from: previousAddress, to: newAddress, previousWallet: previousWallet)
            Task { await self.discoverSpendingAddresses() }
        }
    }

    // MARK: - Storage

    /// Keys first, the wallet record last. If key storage throws (a Secure Enclave that would
    /// not make a key), nothing is left behind: a record with no keys is the state the
    /// recovery screen exists for, and it used to be written before the keys were even tried.
    private func saveWallet(_ wallet: Wallet, seedPhrase: SeedPhrase, privateKey: Data) async throws {
        // The slot's previous account is put back on a failure, not deleted: it may be another
        // account (filed as a snapshot a moment ago, but signed in from this slot) or this same
        // account re-entered, and either way deleting left it with no keys.
        let previousSlot = activeSlotContents()
        // its snapshot is written again here: a launch checks it afresh rather than trust an older note (audit
        // 2026-12-10-4 H1)
        UserDefaults.standard.removeObject(forKey: Self.launchKeysCheckedKey(wallet.publicAddress))
        do {
            try keychainService.saveSeedPhrase(seedPhrase)
            // Private key is derived once by the caller (deriveKeysFromSeed) and passed in, rather
            // than re-deriving it here (a second full PBKDF2 + BIP32 pass on the main actor).
            try keychainService.savePrivateKey(privateKey)
            try keychainService.saveAccountSnapshot(wallet: wallet, seedPhrase: seedPhrase, privateKey: privateKey)
            try keychainService.saveWallet(wallet)
        } catch {
            if let previousSlot {
                restoreActiveSlot(previousSlot)
                if !Self.isSameAccount(previousSlot.wallet.publicAddress, wallet.publicAddress) {
                    try? keychainService.deleteAccountSnapshot(publicAddress: wallet.publicAddress)
                }
            } else {
                try? keychainService.deleteSeedPhrase()
                try? keychainService.deletePrivateKey()
                try? keychainService.deleteAccountSnapshot(publicAddress: wallet.publicAddress)
            }
            throw error
        }
    }

    /// The active keychain slot's record and keys, all three or nothing.
    private func activeSlotContents() -> (wallet: Wallet, seedPhrase: SeedPhrase, privateKey: Data)? {
        guard let wallet = try? keychainService.loadWallet(),
              let seedPhrase = try? keychainService.loadSeedPhrase(),
              let privateKey = try? keychainService.loadPrivateKey() else { return nil }
        return (wallet, seedPhrase, privateKey)
    }

    /// Puts back what `activeSlotContents` read, after a write that failed part-way.
    private func restoreActiveSlot(_ slot: (wallet: Wallet, seedPhrase: SeedPhrase, privateKey: Data)) {
        do {
            try keychainService.saveSeedPhrase(slot.seedPhrase)
            try keychainService.savePrivateKey(slot.privateKey)
            try keychainService.saveWallet(slot.wallet)
        } catch {
            AppLog.log("[WalletManager] Failed to restore the active account's keys: %@", error.localizedDescription)
        }
    }

    private enum SnapshotRestoreResult {
        case restored
        /// Looked up, and this phone holds no snapshot of the account.
        case absent
        /// There may be one, but it couldn't be read or put back right now. Says nothing about
        /// whether the keys are gone.
        case unreadable
    }

    private var keysUnreadableError: KasiaError {
        .keychainError(AppLocalization.string("This account's keys may still be on this phone, but they can't be read right now, so nothing was changed. Try again in a moment."))
    }

    /// The stored record has no keys behind it: puts them back from this account's snapshot, when
    /// one filed on this phone can still be read.
    private func restoreKeysFromSnapshot(for wallet: Wallet) -> SnapshotRestoreResult {
        var couldNotRead = false
        for address in Self.accountAddressVariants(wallet.publicAddress) {
            let found: (seedPhrase: SeedPhrase, privateKey: Data)?
            do {
                found = try keychainService.loadAccountSnapshot(publicAddress: address)
            } catch {
                couldNotRead = true
                continue
            }
            guard let snapshot = found else { continue }
            do {
                try keychainService.saveSeedPhrase(snapshot.seedPhrase)
                try keychainService.savePrivateKey(snapshot.privateKey)
                AppLog.log("%@", "[WalletManager] Restored missing keys from this account's snapshot")
                return .restored
            } catch {
                try? keychainService.deleteSeedPhrase()
                try? keychainService.deletePrivateKey()
                return .unreadable
            }
        }
        return couldNotRead ? .unreadable : .absent
    }

    func saveWalletOnly(_ wallet: Wallet) async throws {
        try keychainService.saveWallet(wallet)
    }
}

/// Launch trace: timestamped steps along the launch path, plus a watchdog thread that logs
/// when the main thread stops answering and which step it was last in - so one run's console
/// shows where a launch hangs, without pausing in the debugger (pausing mid-XPC crashes
/// libdispatch on resume, which is how the first hang reports misled). The watchdog runs for
/// the first 90 seconds after launch.
enum LaunchTrace {
    private static let started = DispatchTime.now()
    private static let lock = NSLock()
    private static var currentStep = "launch"
    private static var watchdogStarted = false

    static func mark(_ step: String) {
        lock.lock()
        currentStep = step
        lock.unlock()
        AppLog.log("[Launch] +%dms %@", elapsedMs(), step)
    }

    private static func lastStep() -> String {
        lock.lock()
        defer { lock.unlock() }
        return currentStep
    }

    private static func elapsedMs() -> Int {
        // `started` is a lazy static: read it BEFORE taking "now", or on the very first call it
        // is set after "now" and the unsigned subtraction traps.
        let start = started.uptimeNanoseconds
        let now = DispatchTime.now().uptimeNanoseconds
        return now > start ? Int((now - start) / 1_000_000) : 0
    }

    /// Debug builds only: in Release it ran a thread pinging the main queue for 90 s on every launch, background
    /// launches included (audit 2026-12-10-4 L7). MetricKit's hang reports (`CrashCapture`) cover Release.
    static func startWatchdog() {
        #if DEBUG
        lock.lock()
        let already = watchdogStarted
        watchdogStarted = true
        lock.unlock()
        guard !already else { return }
        let thread = Thread {
            let stopAt = Date().addingTimeInterval(90)
            while Date() < stopAt {
                let answered = DispatchSemaphore(value: 0)
                let sent = Date()
                DispatchQueue.main.async { answered.signal() }
                if answered.wait(timeout: .now() + 2) == .timedOut {
                    AppLog.log("[Launch] MAIN THREAD BLOCKED >2s at +%dms, in or after: %@", elapsedMs(), lastStep())
                    answered.wait()
                    AppLog.log("[Launch] main thread answered again after %.1fs (it was in or after: %@)",
                               Date().timeIntervalSince(sent), lastStep())
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        thread.name = "kachat.launch-watchdog"
        thread.qualityOfService = .utility
        thread.start()
        #endif
    }
}
