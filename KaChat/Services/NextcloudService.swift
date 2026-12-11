import CryptoKit
import Foundation
import SwiftUI
import UIKit

/// A connected Nextcloud account (server + login + app password), persisted as one Keychain blob.
struct NextcloudAccount: Codable, Equatable {
    var serverURLString: String
    var username: String
    var appPassword: String
    /// Where "Send from Nextcloud" starts browsing — nil means the files root. Optional so
    /// blobs stored before this field existed still decode.
    var defaultFolder: String? = nil
    /// Where message backups upload — nil means the default "K" folder at the files root.
    var backupFolder: String? = nil

    var serverURL: URL? { URL(string: serverURLString) }
}

/// One entry from a WebDAV folder listing.
struct NextcloudFile: Identifiable, Equatable {
    /// Path relative to the user's files root, e.g. "Photos/cat.jpg".
    let path: String
    let name: String
    let isDirectory: Bool
    let contentType: String?
    let size: Int64?
    let modified: Date?

    var id: String { path }

    /// Content-Type first, file extension as fallback — servers without a mimetype mapping for
    /// HEIC/MOV and friends report `application/octet-stream`, which would otherwise hide real
    /// media from the picker entirely.
    var isImage: Bool {
        if contentType?.hasPrefix("image/") == true { return true }
        return Self.imageExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    var isVideo: Bool {
        if contentType?.hasPrefix("video/") == true { return true }
        return Self.videoExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "avif", "heic", "heif", "bmp", "tiff"]
    private static let videoExtensions: Set<String> = ["mov", "mp4", "m4v", "webm", "mkv", "avi"]
}

extension Array where Element == NextcloudFile {
    /// The one ordering every Nextcloud listing surface uses: phone-gallery order.
    ///
    /// Folders stay grouped ahead of files (so a folder never lands in the middle of the
    /// thumbnail grid), and within each group entries run newest-first by `getlastmodified`.
    /// Entries whose date the server omitted or that failed to parse sort last rather than
    /// interleaving randomly, and name is the tiebreak so equal timestamps stay deterministic.
    ///
    /// Applied once in `NextcloudService.listFolder`; views only filter, never re-sort.
    func sortedNewestFirst() -> [NextcloudFile] {
        sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            switch (lhs.modified, rhs.modified) {
            case let (left?, right?):
                if left != right { return left > right }
            case (nil, _?):
                return false
            case (_?, nil):
                return true
            case (nil, nil):
                break
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }
}

enum NextcloudError: LocalizedError {
    case invalidServerURL
    case httpNotSupported
    case badCredentials
    case httpError(Int)
    case malformedResponse
    case truncatedDownload(received: Int64, expected: Int64)
    case backupNotFound
    case noActiveWallet
    /// The app is running on testnet, where Nextcloud is off (see `isOffForTestnet`).
    case offOnTestnet
    /// HTTP 423 on the file after the retries: Nextcloud's lock on the file did not clear.
    case backupLocked
    /// The upload finished but the server stored fewer bytes than were sent (a relay cut it).
    case uploadCutOff(sent: Int, stored: Int64)
    /// The server refused a public link (403, or 404 when sharing is off): its admin turned link sharing off
    /// (audit 2026-12-10-5 L6).
    case sharingDisabled
    /// HTTP 507: the account's storage is full (audit 2026-12-10-5 L6).
    case quotaExceeded

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return AppLocalization.string("That doesn't look like a valid server URL.")
        case .httpNotSupported:
            return AppLocalization.string("Use https. Unencrypted connections are not supported.")
        case .badCredentials:
            return AppLocalization.string("Nextcloud rejected the username or app password.")
        case .noActiveWallet:
            return AppLocalization.string("Sign in to a K account before connecting Nextcloud.")
        case .offOnTestnet:
            return AppLocalization.string("Nextcloud is off while Testnet is on.")
        case .httpError(let code):
            return String(format: AppLocalization.string("Nextcloud returned HTTP %lld."),
                          locale: AppLocalization.locale, Int64(code))
        case .malformedResponse:
            return AppLocalization.string("Unexpected response from the Nextcloud server.")
        case .truncatedDownload(let received, let expected):
            // Worth its own case rather than folding into malformedResponse: an incomplete
            // transfer and a file that is not a KaChat backup need opposite advice - one is
            // "try again", the other is "your backup is gone".
            return String(format: AppLocalization.string("The backup download stopped early (%lld of %lld bytes). Nothing on the server was changed, so trying again is safe."),
                          locale: AppLocalization.locale, received, expected)
        case .backupNotFound:
            return AppLocalization.string("No K backup was found on this Nextcloud server.")
        case .backupLocked:
            return AppLocalization.string("Nextcloud has the backup file locked (HTTP 423): another device or sync is reading or writing it right now. Try again in a minute. If it keeps happening, the lock is stale on the server - clear it with occ (maintenance mode on, empty the file locks, off).")
        case .uploadCutOff(let sent, let stored):
            return String(format: AppLocalization.string("The backup upload was cut off: the server stored %lld of %lld bytes. Something between this device and Nextcloud is ending large uploads early."),
                          locale: AppLocalization.locale, stored, Int64(sent))
        case .sharingDisabled:
            return AppLocalization.string("Your Nextcloud server doesn't allow public links, so the file can't be shared in a chat. Ask its admin to turn link sharing on.")
        case .quotaExceeded:
            return AppLocalization.string("Your Nextcloud storage is full. Free up space there and try again.")
        }
    }
}

/// Talks to the user's own Nextcloud server (docs: KaChat-Desktop/docs/NEXTCLOUD_MEDIA_PREVIEW.md,
/// "send from Nextcloud" flow): connect with an app password, browse files over WebDAV, and mint
/// public `/s/TOKEN` share links via the OCS API — so chats carry a small link the recipient's
/// link-preview feature renders, instead of pushing file bytes through the on-chain payload.
///
/// Everything here is scoped to the ACTIVE WALLET ACCOUNT, matching desktop: credentials live in
/// a per-wallet Keychain entry (`KeychainService.saveNextcloudCredentials(_:walletAddress:)`),
/// the toggles and throttle stamp in per-wallet UserDefaults keys, and `setCurrentWallet` (called
/// by WalletManager alongside MessageStore and friends) swaps the whole state on account
/// switch/logout so one account's login never leaks into another. The server URL and username
/// aren't secrets but ride along in the same credentials blob for simplicity.
@MainActor
final class NextcloudService: ObservableObject {
    static let shared = NextcloudService()

    @Published private(set) var account: NextcloudAccount?
    /// Set when a disconnect or account removal couldn't revoke the app password on the server
    /// (offline, server error): the message Settings shows. Cleared with `clearRevokeFailure()`.
    @Published private(set) var appPasswordRevokeFailure: String?

    func clearRevokeFailure() { appPasswordRevokeFailure = nil }

    /// Nextcloud refused the saved app password (401) during Automatic Sync or its change watcher: likely revoked on the
    /// server. Settings shows a notice under Nextcloud until the account reconnects (audit 2026-12-10-5 L6).
    @Published private(set) var authFailed = false

    /// Notes a 401 from a background pass; anything else leaves the notice as it is.
    private func noteBackgroundFailure(_ error: Error) {
        if let nextcloud = error as? NextcloudError, case .badCredentials = nextcloud, !authFailed { authFailed = true }
    }

    /// "Automatic Sync" toggle (Settings > Storage > Nextcloud), per wallet account. Nextcloud backs
    /// up contacts and nothing else: messages and groups come back from the seed, off the chain.
    /// When on, the contacts file syncs both ways: a debounced merge upload after a contact changes,
    /// a foreground ETag watcher that pulls in other devices' changes, and an hourly on-background
    /// catch-up. The old `kachat-backup.json` is never read or written. NEXTCLOUD_SYNC.md.
    /// Persistence is NOT in didSet: loads and programmatic defaults must never masquerade as
    /// a user choice (the pre-sync build's didSet did exactly that, stamping OFF on every
    /// wallet load - see `resolveAndMigrateAutoSyncEnabled`). The UI writes through
    /// `setAutoSyncEnabled`, which persists the value plus an explicit-choice marker.
    @Published private(set) var autoBackupEnabled: Bool = false {
        didSet {
            guard !isLoadingWalletState, oldValue != autoBackupEnabled else { return }
            if autoBackupEnabled {
                // Turning sync on marks the contacts dirty so the first upload happens promptly,
                // and starts the foreground change watcher.
                noteContactActivity()
                startChangeWatcherIfNeeded()
            } else {
                syncDebounceTask?.cancel()
                syncDebounceTask = nil
                stopChangeWatcher()
            }
        }
    }

    /// The user flipped the Automatic Sync toggle: persist the value AND the explicit-choice
    /// marker, so this wallet's decision survives every future default resolution.
    func setAutoSyncEnabled(_ enabled: Bool) {
        if let key = scopedKey(Self.autoBackupKey) {
            UserDefaults.standard.set(enabled, forKey: key)
        }
        if let markerKey = scopedKey(Self.autoSyncChosenKey) {
            UserDefaults.standard.set(true, forKey: markerKey)
        }
        autoBackupEnabled = enabled
    }

    /// When the active wallet's contacts last synced automatically (nil = never). Mirrors the
    /// persisted throttle stamp so Settings can show a live "Last synced" line.
    @Published private(set) var lastAutoSyncAt: Date?

    /// The active wallet's address - every credential/settings read and write is scoped to it.
    /// nil (signed out / no wallet yet) presents as disconnected and persists nothing.
    private(set) var currentWalletAddress: String?
    /// Cached per-wallet suffix (same 8-byte SHA256 hex as the Keychain entry and MessageStore's
    /// zones) for the UserDefaults keys.
    private var currentWalletHashSuffix: String?

    /// The in-flight automatic backup, held so a wallet switch can cancel it - account A's
    /// contacts must never upload while account B is active.
    private var autoBackupTask: Task<Void, Never>?

    /// The quiet-time timer armed by `noteContactActivity` - a rapid exchange coalesces into
    /// one merge upload after things settle. Cancelled by wallet switch, disconnect, toggle-off
    /// and backgrounding (the on-background flush takes over there).
    private var syncDebounceTask: Task<Void, Never>?
    /// The foreground ETag poll loop (see `startChangeWatcherIfNeeded`).
    private var changeWatcherTask: Task<Void, Never>?
    /// Bumped on every watcher start/stop so a superseded loop can never clear (or keep alive)
    /// its successor's `changeWatcherTask` slot.
    private var changeWatcherEpoch = 0
    /// The server ETag of the last contacts file this device MERGED or WROTE, normalized
    /// (no weak prefix, no quotes). Persisted per wallet so a change that lands while the app
    /// is backgrounded is still caught by the first poll after foregrounding. nil = never seen.
    /// This is the feedback-loop guard: `runBackup` records the ETag of its own PUT, so a
    /// device never re-downloads its own write.
    private var lastKnownBackupETag: String?
    /// In-memory mirror of the ACTIVE wallet's persisted dirty flag.
    private var pendingSyncDirty = false
    /// Serializes automatic uploads and the silent restore so they never interleave; a skipped
    /// run leaves the dirty flag set and a later trigger retries.
    private var syncInFlight = false
    /// True while `setCurrentWallet` loads stored state - suppresses the toggle's user-action
    /// side effects (didSet fires for plain property loads too).
    private var isLoadingWalletState = false

    // `nonisolated` so these constants are usable from nonisolated contexts (e.g. the default
    // argument of autoBackupIfDue) without a main-actor hop — they're immutable Sendable values.
    // Base names only: the active wallet's hash suffix is appended via `scopedKey`.
    private nonisolated static let autoBackupKey = "kachat_nextcloud_auto_backup"
    private nonisolated static let mediaSendKey = "kachat_nextcloud_media_send"
    private nonisolated static let lastAutoBackupKey = "kachat_nextcloud_last_auto_backup"
    /// Persisted dirty flag: a contact changed after the last successful automatic
    /// upload. Survives a kill, so the app-active / on-background catch-up flushes what the
    /// debounce path missed.
    private nonisolated static let pendingSyncKey = "kachat_nextcloud_pending_sync"
    /// From when a new device restored the chat backup once. Nothing sets it now; it's only still
    /// here to be cleared with the rest of a wallet's settings.
    private nonisolated static let autoRestoreDoneKey = "kachat_nextcloud_auto_restore_done"
    /// Marks that the stored `autoBackupKey` value is an EXPLICIT user choice (or a settled
    /// migration), not a leftover default - see `resolveAndMigrateAutoSyncEnabled`.
    private nonisolated static let autoSyncChosenKey = "kachat_nextcloud_auto_sync_chosen"
    /// Persisted last-known backup ETag (see `lastKnownBackupETag`).
    private nonisolated static let lastETagKey = "kachat_nextcloud_last_etag"
    nonisolated static let autoBackupMinInterval: TimeInterval = 3600
    /// Quiet time after the last contact change before the automatic merge upload runs.
    nonisolated static let syncDebounceInterval: TimeInterval = 15
    /// Floor between AUTOMATIC merge uploads (the manual backup button calls `runBackup`
    /// directly and is unaffected). The debounce above decides WHEN a burst has settled; this
    /// decides how often settled bursts may actually upload. A debounce that fires earlier
    /// re-arms itself to the earliest allowed time instead of dropping the sync (the dirty
    /// flag stays set until an upload succeeds), so nothing is ever lost - a busy chat just
    /// coalesces into one upload per floor interval.
    nonisolated static let autoSyncMinInterval: TimeInterval = 90
    nonisolated static let autoSyncMinIntervalExpensive: TimeInterval = 300
    /// Foreground change-watcher cadence: how often the contacts file's ETag is polled while the
    /// app is active (a tiny Depth-0 PROPFIND, no body), relaxed on expensive paths. Resolved per
    /// tick, so a WiFi/cellular flip takes effect on the next loop iteration. The waits fall on
    /// `ForegroundBeat` (the same 30 / 60 s); these only size the backoff in beats.
    nonisolated static let changeWatchInterval: TimeInterval = 30
    nonisolated static let changeWatchIntervalExpensive: TimeInterval = 60
    /// Failed polls back off from the CURRENT tier's base (x3 per consecutive failure,
    /// interval capped here) and snap back to the tier cadence on the next success.
    private nonisolated static let changeWatchBackoffMax: TimeInterval = 60
    /// Cap for the failure multiplier itself (backoffMax / fastest base), so recovery after a
    /// long outage never has to unwind an unbounded factor.
    private nonisolated static let changeWatchBackoffFactorMax: Double = 12
    /// Launch/foreground catch-up threshold: if the last automatic backup is older than this
    /// (e.g. the app was force-quit for days and never got a backgrounding moment), back up on
    /// becoming active instead of waiting for the next background.
    private nonisolated static let autoBackupCatchUpInterval: TimeInterval = 86_400

    private init() {
        // No credential load here: state stays empty until WalletManager reports the active
        // wallet via setCurrentWallet (every login/switch path calls it).
        // Backgrounding is the natural "done chatting" moment — back up then, inside a
        // background task so iOS gives the upload time to finish.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                // The on-background flush takes over from any pending quiet-time timer: the
                // dirty flag is persisted, and autoBackupIfDue bypasses the hourly throttle
                // while it is set, so the pending change uploads inside the background task
                // window instead of waiting out a suspended debounce.
                NextcloudService.shared.syncDebounceTask?.cancel()
                NextcloudService.shared.syncDebounceTask = nil
                NextcloudService.shared.stopChangeWatcher()
                NextcloudService.shared.scheduleAutoBackup()
            }
        }
        // Catch-up on launch/foreground: covers users who never background the app cleanly
        // (force-quit, crash, days of disuse). The day-long threshold keeps this from ever
        // competing with the normal hourly on-background cadence.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                NextcloudService.shared.scheduleAutoBackup(minInterval: Self.autoBackupCatchUpInterval)
                NextcloudService.shared.startChangeWatcherIfNeeded()
            }
        }
    }

    // MARK: - Wallet scoping

    /// Points the service at `walletAddress`'s stored Nextcloud state, or clears everything for
    /// nil. Called by WalletManager on every wallet load, account switch, logout and delete -
    /// the same hook MessageStore and others use. Cancels any in-flight automatic
    /// backup first, and drops the thumbnail cache so the picker never shows a previous
    /// account's server content.
    /// True when the app is running on testnet. Nextcloud is a mainnet-only feature: the backup
    /// archive and the media folder are one per account across both networks, so on
    /// testnet automatic sync would write testnet history over the mainnet backup (and import
    /// mainnet history into testnet). While this is set the service holds no account at all -
    /// nothing syncs, restores or uploads - and the mainnet connection comes back as it
    /// was on the next mainnet launch. Fixed per launch, like the network itself.
    @Published private(set) var isOffForTestnet = false

    func setCurrentWallet(_ requestedAddress: String?) {
        isOffForTestnet = AppSettings.load().networkType == .testnet
        let walletAddress = isOffForTestnet ? nil : requestedAddress
        guard walletAddress != currentWalletAddress else { return }

        autoBackupTask?.cancel()
        autoBackupTask = nil
        syncDebounceTask?.cancel()
        syncDebounceTask = nil
        stopChangeWatcher()
        thumbnailCache.removeAllObjects()
        failedPreviews.removeAll()

        currentWalletAddress = walletAddress
        currentWalletHashSuffix = walletAddress.map { KeychainService.walletHashSuffix($0) }
        authFailed = false  // the other account's notice isn't this one's (L6)

        isLoadingWalletState = true
        defer { isLoadingWalletState = false }

        guard let walletAddress else {
            account = nil
            autoBackupEnabled = false
            pendingSyncDirty = false
            lastAutoSyncAt = nil
            lastKnownBackupETag = nil
            return
        }

        migrateLegacyGlobalStateIfNeeded(for: walletAddress)

        if let data = try? KeychainService.shared.loadNextcloudCredentials(walletAddress: walletAddress) {
            account = try? JSONDecoder().decode(NextcloudAccount.self, from: data)
        } else {
            account = nil
        }
        autoBackupEnabled = resolveAndMigrateAutoSyncEnabled()
        pendingSyncDirty = scopedKey(Self.pendingSyncKey).map { UserDefaults.standard.bool(forKey: $0) } ?? false
        let lastStamp = scopedKey(Self.lastAutoBackupKey).map { UserDefaults.standard.double(forKey: $0) } ?? 0
        lastAutoSyncAt = lastStamp > 0 ? Date(timeIntervalSince1970: lastStamp) : nil
        lastKnownBackupETag = scopedKey(Self.lastETagKey).flatMap { UserDefaults.standard.string(forKey: $0) }

        // Watch the contacts file for other devices' writes. A new device's first poll sees an ETag
        // it doesn't know, so this is also how it gets the contacts.
        startChangeWatcherIfNeeded()
    }

    /// Revokes the app password KaChat created on the user's Nextcloud (Login Flow v2 mints
    /// one per connect), so disconnecting or deleting the wallet leaves nothing that can still
    /// log in. Best effort: the local copy is deleted whatever the server says, and a revoke the
    /// server didn't confirm is kept in `appPasswordRevokeFailure` for Settings to say so.
    @discardableResult
    func revokeAppPassword() async -> Bool {
        guard let account else { return true }
        return await revokeAppPassword(of: account)
    }

    /// An account being removed from this phone: revokes the app password KaChat made with its
    /// stored login (signed in or not), then deletes that login and its settings.
    func revokeAndPurgeStoredState(forWalletAddress walletAddress: String) async {
        if let data = try? KeychainService.shared.loadNextcloudCredentials(walletAddress: walletAddress),
           let stored = try? JSONDecoder().decode(NextcloudAccount.self, from: data) {
            await revokeAppPassword(of: stored)
        }
        purgeStoredState(forWalletAddress: walletAddress)
    }

    /// True when the server confirmed it (200), or answered 401: that password no longer works.
    @discardableResult
    private func revokeAppPassword(of account: NextcloudAccount) async -> Bool {
        guard let server = account.serverURL else { return false }
        var request = URLRequest(url: server.appendingPathComponent("ocs/v2.php/core/apppassword"))
        request.httpMethod = "DELETE"
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        applyAuth(&request, account: account)
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            AppLog.log("%@", "[Nextcloud] App password revoke answered HTTP \(status)")
            if status == 200 || status == 401 {
                appPasswordRevokeFailure = nil
                return true
            }
        } catch {
            AppLog.log("%@", "[Nextcloud] App password revoke failed: \(error.localizedDescription)")
        }
        // Removed here, still valid there: the person revokes it in Nextcloud themselves.
        appPasswordRevokeFailure = String(
            format: AppLocalization.string("K couldn't remove its app password from %@. It is gone from this phone, but it can still sign in there: delete it in Nextcloud under Settings > Security > Devices & sessions."),
            server.host ?? server.absoluteString
        )
        return false
    }

    /// Deletes a wallet's stored Nextcloud login and settings outright - used when that account
    /// is removed from this device entirely (WalletManager account deletion flows). Storage
    /// only; the in-memory state is cleared by the setCurrentWallet(nil) that always follows.
    func purgeStoredState(forWalletAddress walletAddress: String) {
        try? KeychainService.shared.deleteNextcloudCredentials(walletAddress: walletAddress)
        let suffix = KeychainService.walletHashSuffix(walletAddress)
        for base in [Self.autoBackupKey, Self.mediaSendKey, Self.lastAutoBackupKey,
                     Self.pendingSyncKey, Self.autoRestoreDoneKey, Self.autoSyncChosenKey,
                     Self.lastETagKey] {
            UserDefaults.standard.removeObject(forKey: "\(base)_\(suffix)")
        }
        // the folder-move dates and merged ETag outlived the account (audit 2026-11-25 M9)
        Self.removeLegacyFolderState(walletSuffix: suffix)
        legacyFolderChecked = legacyFolderChecked.filter { !$0.hasPrefix("\(suffix)|") }
    }

    /// The active wallet's UserDefaults key for `base`, or nil when signed out (in which case
    /// nothing is read or written).
    private func scopedKey(_ base: String) -> String? {
        guard let suffix = currentWalletHashSuffix else { return nil }
        return "\(base)_\(suffix)"
    }

    /// The active wallet's effective Automatic Sync value, upgrading the old "Automatic
    /// Backup" storage in place the first time this wallet is seen CONNECTED:
    ///
    ///   * explicit-choice marker set: the stored value is authoritative;
    ///   * stored true (the old toggle was on): stays on;
    ///   * stored false with a real backup stamp: the old toggle ran backups and was then
    ///     turned off - that is a genuine choice, kept off;
    ///   * stored false with NO stamp: the pre-sync didSet persisted the OFF default on
    ///     every wallet load, so this is no choice at all - upgraded to the new connected
    ///     default (ON), like a missing value.
    ///
    /// The resolution is persisted with the marker (one-time), so the first successful sync
    /// changing the stamp can never flip the toggle back later. Disconnected wallets are NOT
    /// migrated - the default only means something once a server is connected - and simply
    /// report their stored value.
    /// Automatic Sync for a connection the user is making right now.
    ///
    /// Connecting an account is not the same as asking the app to start uploading to it, so a
    /// first-time connection settles on OFF and records that as the choice. Reconnecting an
    /// account this wallet has an explicit choice on record for keeps that choice.
    ///
    /// Deliberately separate from [resolveAndMigrateAutoSyncEnabled], which runs at wallet-load
    /// time for accounts connected before this rule existed: those users may be relying on a
    /// sync they never had to opt into, and silently switching it off underneath them would be
    /// its own bug.
    private func resolveAutoSyncForConnect() -> Bool {
        guard let key = scopedKey(Self.autoBackupKey),
              let markerKey = scopedKey(Self.autoSyncChosenKey) else { return false }
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: markerKey), let stored = defaults.object(forKey: key) as? Bool {
            return stored
        }
        defaults.set(false, forKey: key)
        defaults.set(true, forKey: markerKey)
        return false
    }

    private func resolveAndMigrateAutoSyncEnabled() -> Bool {
        guard let key = scopedKey(Self.autoBackupKey),
              let markerKey = scopedKey(Self.autoSyncChosenKey) else { return false }
        let defaults = UserDefaults.standard
        let stored = defaults.object(forKey: key) as? Bool
        if defaults.bool(forKey: markerKey) {
            return stored ?? (account != nil)
        }
        guard account != nil else { return stored ?? false }

        let resolved: Bool
        if let stored, stored {
            resolved = true
        } else if stored == false,
                  let stampKey = scopedKey(Self.lastAutoBackupKey),
                  defaults.double(forKey: stampKey) > 0 {
            resolved = false
        } else {
            // No real choice on record: the connected default is ON. Nextcloud is the only
            // cross-device sync the app has, so a connected server syncs unless told not to.
            resolved = true
        }
        defaults.set(resolved, forKey: key)
        defaults.set(true, forKey: markerKey)
        return resolved
    }

    /// One-time migration off the pre-per-wallet storage: the single global Keychain blob and
    /// the three global UserDefaults keys move to the active wallet's scoped entries - the
    /// account that was actually using the login keeps it - then the global entries are deleted
    /// so no other account ever sees them again.
    private func migrateLegacyGlobalStateIfNeeded(for walletAddress: String) {
        var migratedAnything = false
        let defaults = UserDefaults.standard

        if let legacyBlob = try? KeychainService.shared.loadLegacyNextcloudCredentials() {
            let hasScoped = (try? KeychainService.shared.loadNextcloudCredentials(walletAddress: walletAddress)) != nil
            if !hasScoped {
                try? KeychainService.shared.saveNextcloudCredentials(legacyBlob, walletAddress: walletAddress)
            }
            try? KeychainService.shared.deleteLegacyNextcloudCredentials()
            migratedAnything = true
        }

        for base in [Self.autoBackupKey, Self.mediaSendKey, Self.lastAutoBackupKey] {
            guard let legacyValue = defaults.object(forKey: base), let scoped = scopedKey(base) else { continue }
            if defaults.object(forKey: scoped) == nil {
                defaults.set(legacyValue, forKey: scoped)
            }
            defaults.removeObject(forKey: base)
            migratedAnything = true
        }

        if migratedAnything {
            AppLog.log("%@", "[Nextcloud] Migrated the global Nextcloud login/settings to the active wallet's per-account storage")
        }
    }

    // MARK: - Automatic backup

    /// Runs `autoBackupIfDue` inside a service-owned task so `setCurrentWallet` can cancel it
    /// mid-flight on an account switch.
    private func scheduleAutoBackup(minInterval: TimeInterval = NextcloudService.autoBackupMinInterval) {
        autoBackupTask?.cancel()
        autoBackupTask = Task { [weak self] in
            await self?.autoBackupIfDue(minInterval: minInterval)
        }
    }

    /// Runs the automatic backup when enabled, connected, and either at least `minInterval`
    /// past the last one (hourly for on-background, daily for the launch catch-up) or when the
    /// persisted dirty flag says a contact change is still owed an upload (a kill beat the
    /// debounce timer). Failures are silent by design (the flag is re-marked and the next
    /// trigger retries); success stamps the throttle clock and clears the flag. Every upload
    /// goes through `runBackup`, so it merges with the server's copy exactly like a manual one.
    func autoBackupIfDue(minInterval: TimeInterval = NextcloudService.autoBackupMinInterval) async {
        guard autoBackupEnabled, isConnected,
              let walletAtStart = currentWalletAddress,
              let lastBackupKey = scopedKey(Self.lastAutoBackupKey) else { return }
        let last = UserDefaults.standard.double(forKey: lastBackupKey)
        let due = Date().timeIntervalSince1970 - last >= minInterval
        guard due || pendingSyncDirty else { return }

        await performAutomaticSync(walletAtStart: walletAtStart)
    }

    // MARK: - Continuous sync (debounced contact uploads)

    /// A contact changed. Marks the active wallet's contacts dirty (persisted, so a kill can't lose
    /// the fact that an upload is owed) and restarts the quiet-time timer, so a run of edits becomes
    /// one merge upload. Cheap and safe to call at any rate.
    func noteContactActivity() {
        guard autoBackupEnabled, isConnected, let wallet = currentWalletAddress else { return }
        // counted even when already marked: a backup finishing after its expiry never clears this edit's mark (L36)
        dirtyMarks &+= 1
        if !pendingSyncDirty {
            pendingSyncDirty = true
            if let key = scopedKey(Self.pendingSyncKey) {
                UserDefaults.standard.set(true, forKey: key)
            }
        }
        armSyncDebounce(for: wallet, after: Self.syncDebounceInterval)
    }

    private var currentChangeWatchInterval: TimeInterval {
        NetworkEpochMonitor.shared.isExpensivePath ? Self.changeWatchIntervalExpensive : Self.changeWatchInterval
    }

    private func armSyncDebounce(for wallet: String, after delay: TimeInterval) {
        syncDebounceTask?.cancel()
        syncDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            guard self.pendingSyncDirty else { return }
            await self.performAutomaticSync(walletAtStart: wallet)
        }
    }

    /// The one automatic upload path. `walletAtStart` is the wallet snapshotted at schedule
    /// time; the active wallet is re-checked before building and again before uploading (inside
    /// `runBackup`), so a wallet switch mid-flight drops the work instead of writing one
    /// account's contacts into another's file. The dirty flag is cleared BEFORE building - a
    /// contact changed during the upload re-marks it, so nothing is lost; clearing after would
    /// swallow that signal - and re-marked on any failure so a later trigger retries.
    private func performAutomaticSync(walletAtStart: String) async {
        guard currentWalletAddress == walletAtStart, autoBackupEnabled, isConnected else { return }
        // Automatic-sync floor (see `autoSyncMinInterval`): if the last successful automatic
        // upload is too recent, re-arm the debounce to the earliest allowed moment instead of
        // uploading now. The dirty flag has NOT been cleared yet, so the re-armed timer still
        // fires; the manual backup button bypasses this entirely (it calls runBackup directly).
        if let last = lastAutoSyncAt {
            let floorInterval = NetworkEpochMonitor.shared.isExpensivePath
                ? Self.autoSyncMinIntervalExpensive
                : Self.autoSyncMinInterval
            let elapsed = Date().timeIntervalSince(last)
            if elapsed < floorInterval {
                armSyncDebounce(for: walletAtStart, after: floorInterval - elapsed)
                return
            }
        }
        guard !syncInFlight else {
            // Another automatic pass is running; the dirty flag stays set and a short re-arm
            // retries once it is done.
            armSyncDebounce(for: walletAtStart, after: 30)
            return
        }
        syncInFlight = true
        defer { syncInFlight = false }

        setPendingSyncDirty(false, walletAddress: walletAtStart)

        // ended exactly once, by the backup or by iOS's expiry, which a slow server can outlast: an app that overstays
        // its time is killed (audit 2026-12-07-2 M6). Expired, the backup is still owed.
        var expired = false
        // the dirty mark the expiry made: cleared after only if nothing (a contact edited meanwhile) marked it since (audit
        // 2026-12-08-6 L36)
        var markAtExpiry: Int?
        let background = MediaPartsBackgroundTask(name: "nextcloud-auto-backup") { [weak self] in
            expired = true
            self?.setPendingSyncDirty(true, walletAddress: walletAtStart)
            markAtExpiry = self?.dirtyMarks
        }
        defer { background.end() }

        do {
            try await runBackup()
            guard !Task.isCancelled, currentWalletAddress == walletAtStart else { return }
            let now = Date()
            if let lastBackupKey = scopedKey(Self.lastAutoBackupKey) {
                UserDefaults.standard.set(now.timeIntervalSince1970, forKey: lastBackupKey)
            }
            lastAutoSyncAt = now
            // it finished after all: what its expiry marked owed is done (audit 2026-12-07-3 L20)
            if expired, markAtExpiry == dirtyMarks { setPendingSyncDirty(false, walletAddress: walletAtStart) }
            if authFailed { authFailed = false }  // the password works after all (L6)
            AppLog.log("%@", "[Nextcloud] Automatic sync merged the contacts")
        } catch {
            setPendingSyncDirty(true, walletAddress: walletAtStart)
            if currentWalletAddress == walletAtStart { noteBackgroundFailure(error) }
            AppLog.log("%@", "[Nextcloud] Automatic sync upload failed (a later trigger retries): \(error.localizedDescription)")
        }
    }

    /// Writes the dirty flag against a SNAPSHOTTED wallet's scoped key (never the current
    /// one - the wallet may have switched mid-flight) and keeps the in-memory mirror in step
    /// when that wallet is still active.
    /// How many times anything marked a sync owed (L36).
    private var dirtyMarks = 0

    private func setPendingSyncDirty(_ dirty: Bool, walletAddress: String) {
        if dirty { dirtyMarks &+= 1 }
        let key = "\(Self.pendingSyncKey)_\(KeychainService.walletHashSuffix(walletAddress))"
        UserDefaults.standard.set(dirty, forKey: key)
        if currentWalletAddress == walletAddress {
            pendingSyncDirty = dirty
        }
    }

    // MARK: - Change watcher (foreground pull of other devices' contact changes)

    /// Starts the foreground ETag watcher when every condition holds: Automatic Sync on, a
    /// server connected, a wallet active, and the app not in the background. Called from the
    /// same lifecycle moments as the debounce machinery (foreground, wallet load, connect,
    /// toggle-on); a no-op while a watcher is already running.
    ///
    /// The loop polls the contacts file's ETag with a Depth-0 PROPFIND (a tiny request, no body
    /// download). When the ETag differs from the last one this device merged or wrote, the file is
    /// downloaded, decrypted and merged into the contacts, silently, with one AppLog line.
    func startChangeWatcherIfNeeded() {
        guard changeWatcherTask == nil else { return }
        guard autoBackupEnabled, isConnected, let wallet = currentWalletAddress,
              UIApplication.shared.applicationState != .background else { return }
        changeWatcherEpoch += 1
        let epoch = changeWatcherEpoch
        changeWatcherTask = Task { [weak self] in
            await self?.runChangeWatcher(walletAtStart: wallet, epoch: epoch)
        }
    }

    /// Stops the watcher: on background, disconnect, wallet switch and toggle-off. The epoch
    /// bump keeps a mid-await loop iteration from outliving the stop.
    func stopChangeWatcher() {
        changeWatcherEpoch += 1
        changeWatcherTask?.cancel()
        changeWatcherTask = nil
    }

    /// The poll loop. A failed poll backs off (x3 per consecutive failure, capped) and snaps back on
    /// the next success; a guard failure ends the loop (every state change that could cause one also
    /// calls `stopChangeWatcher`, so this is belt and braces).
    private func runChangeWatcher(walletAtStart: String, epoch: Int) async {
        // The watcher reads the contacts file in the backup folder: settle "KaChat" -> "K" first,
        // or it polls a folder the move is about to change (audit 2026-11-25 M3).
        await migrateLegacyFolderIfNeeded()
        var backoffFactor: Double = 1
        while !Task.isCancelled {
            // On the shared foreground beat (audit 2026-12-01 L24), so this poll never wakes the
            // radio by itself. A failed poll waits as many beats as its backoff asks for (at
            // most `changeWatchBackoffMax`: two beats on Wi-Fi, one on cellular). A stop cancels
            // the task, and a cancelled sleep returns at once.
            let wanted = min(currentChangeWatchInterval * backoffFactor, Self.changeWatchBackoffMax)
            let beats = max(1, Int((wanted / ForegroundBeat.interval).rounded(.up)))
            for _ in 0..<beats {
                guard !Task.isCancelled, changeWatcherEpoch == epoch else { break }
                await ForegroundBeat.sleepUntilNextBeat(offset: 1.9)
            }
            guard !Task.isCancelled, changeWatcherEpoch == epoch else { break }
            guard currentWalletAddress == walletAtStart, autoBackupEnabled, isConnected else { break }
            do {
                try await checkForRemoteChangeAndImport(walletAtStart: walletAtStart)
                backoffFactor = 1
            } catch {
                backoffFactor = min(backoffFactor * 3, Self.changeWatchBackoffFactorMax)
                if currentWalletAddress == walletAtStart { noteBackgroundFailure(error) }
            }
        }
        if changeWatcherEpoch == epoch {
            changeWatcherTask = nil
        }
    }

    /// One poll: fetch the ETag, and merge the file if it changed. Skips silently (leaving the
    /// last-known ETag alone, so the next poll retries) while a sync pass is running. Throws on
    /// network trouble so the watcher backs off.
    private func checkForRemoteChangeAndImport(walletAtStart: String) async throws {
        // ETag BEFORE the download: if the file is replaced between the two requests, the
        // stored ETag is the older one and the next poll simply merges again - the safe
        // direction (a merge is idempotent).
        guard let etag = try await fetchBackupETag() else { return } // no backup yet
        guard etag != lastKnownBackupETag else { return }
        guard currentWalletAddress == walletAtStart, autoBackupEnabled, isConnected, !syncInFlight else { return }
        syncInFlight = true
        defer { syncInFlight = false }

        let raw = try await downloadBackup()
        guard !Task.isCancelled, currentWalletAddress == walletAtStart else { return }
        let book = AddressBookManager.shared
        let serverIsBehind: Bool
        do {
            guard BackupEnvelope.parse(raw) != nil else { throw NextcloudError.malformedResponse }
            let plaintext = try await BackupEnvelope.decryptIfEnvelopedDetached(raw, key: backupEncryptionKey(), walletAddress: walletAtStart)
            guard !Task.isCancelled, currentWalletAddress == walletAtStart, book.holdsWallet(walletAtStart) else { return }
            serverIsBehind = try book.mergeBackup(plaintext).serverIsBehind
        } catch {
            // A file this wallet can't read: record the ETag so it isn't downloaded every poll; a
            // future replacement changes the ETag and gets a fresh look.
            setLastKnownBackupETag(etag, walletAddress: walletAtStart)
            AppLog.log("%@", "[Nextcloud] Change watcher skipped an unreadable contacts file: \(error.localizedDescription)")
            return
        }
        setLastKnownBackupETag(etag, walletAddress: walletAtStart)
        if serverIsBehind { noteContactActivity() }
        AppLog.log("%@", "[Nextcloud] Change watcher merged another device's contacts")
    }

    /// The backup file's current ETag via a Depth-0 PROPFIND requesting only `getetag`.
    /// nil = no backup file yet (404); throws on any other failure.
    private func fetchBackupETag() async throws -> String? {
        try await fetchETag(ofFile: "\(backupFolderPath)/\(Self.backupFileName)")
    }

    /// A file's current ETag (path under the user's files), the same way. nil = no such file.
    private func fetchETag(ofFile path: String) async throws -> String? {
        guard let account, let server = account.serverURL else { throw NextcloudError.badCredentials }
        var url = server
        for part in "remote.php/dav/files/\(account.username)/\(path)".split(separator: "/") {
            url.appendPathComponent(String(part))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        applyAuth(&request, account: account)
        request.httpBody = Data("""
        <?xml version="1.0"?>
        <d:propfind xmlns:d="DAV:"><d:prop><d:getetag/></d:prop></d:propfind>
        """.utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw NextcloudError.malformedResponse }
        if http.statusCode == 401 { throw NextcloudError.badCredentials }
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 207 else { throw NextcloudError.httpError(http.statusCode) }
        guard let etag = Self.parseETagFromMultistatus(data) else { throw NextcloudError.malformedResponse }
        return etag
    }

    /// Pulls the getetag value out of a Depth-0 multistatus without a full XML pass - servers
    /// vary the namespace prefix (`d:`, `D:`, none), so any tag whose name contains "getetag"
    /// matches.
    nonisolated static func parseETagFromMultistatus(_ data: Data) -> String? {
        guard let xml = String(data: data, encoding: .utf8),
              let regex = try? NSRegularExpression(
                pattern: "<[^<>]*getetag[^<>]*>([^<]+)</[^<>]*getetag[^<>]*>",
                options: [.caseInsensitive]
              ) else { return nil }
        let range = NSRange(xml.startIndex..., in: xml)
        guard let match = regex.firstMatch(in: xml, range: range),
              let valueRange = Range(match.range(at: 1), in: xml) else { return nil }
        let raw = String(xml[valueRange])
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
        let normalized = normalizedETag(raw)
        return normalized.isEmpty ? nil : normalized
    }

    /// Strips the weak-validator prefix and surrounding quotes so a PUT response header ETag
    /// and a PROPFIND getetag for the same content compare equal.
    nonisolated static func normalizedETag(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("W/") { value.removeFirst(2) }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    /// Persists the last-known ETag against a SNAPSHOTTED wallet's scoped key (mirrors
    /// `setPendingSyncDirty`) and keeps the in-memory copy in step when that wallet is still
    /// active.
    private func setLastKnownBackupETag(_ etag: String?, walletAddress: String) {
        let key = "\(Self.lastETagKey)_\(KeychainService.walletHashSuffix(walletAddress))"
        if let etag {
            UserDefaults.standard.set(etag, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
        if currentWalletAddress == walletAddress {
            lastKnownBackupETag = etag
        }
    }

    var isConnected: Bool { account != nil }

    /// Normalizes user input ("restohome.duckdns.org", trailing slashes, an accidental
    /// "/index.php" suffix) into a clean base URL, defaulting to https.
    nonisolated static func normalizedServerURL(from input: String) -> URL? {
        var raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if !raw.lowercased().hasPrefix("http://") && !raw.lowercased().hasPrefix("https://") {
            raw = "https://" + raw
        }
        while raw.hasSuffix("/") { raw.removeLast() }
        if raw.lowercased().hasSuffix("/index.php") { raw.removeLast("/index.php".count) }
        guard let url = URL(string: raw), url.host != nil else { return nil }
        return url
    }

    /// Verifies the credentials against the OCS user endpoint (the cheapest authenticated call),
    /// then persists them. Throws `badCredentials` on a 401 so the connect screen can say exactly
    /// what's wrong.
    func connect(serverInput: String, username: String, appPassword: String) async throws {
        guard !isOffForTestnet else { throw NextcloudError.offOnTestnet }
        guard let walletAddress = currentWalletAddress else {
            throw NextcloudError.noActiveWallet
        }
        guard let server = Self.normalizedServerURL(from: serverInput) else {
            throw NextcloudError.invalidServerURL
        }
        // Decision 3A: https-only transport. The connect screen rejects http:// inline before
        // calling here; this guard is the backstop for any other path into connect().
        guard server.scheme?.lowercased() == "https" else {
            throw NextcloudError.httpNotSupported
        }
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = appPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !password.isEmpty else { throw NextcloudError.badCredentials }

        let candidate = NextcloudAccount(serverURLString: server.absoluteString, username: user, appPassword: password)
        guard let endpoint = URL(string: server.absoluteString + "/ocs/v2.php/cloud/user?format=json") else {
            throw NextcloudError.invalidServerURL
        }
        var request = URLRequest(url: endpoint)
        applyAuth(&request, account: candidate)
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw NextcloudError.malformedResponse }
        if http.statusCode == 401 { throw NextcloudError.badCredentials }
        guard (200..<300).contains(http.statusCode) else { throw NextcloudError.httpError(http.statusCode) }
        guard let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ocs = decoded["ocs"] as? [String: Any],
              ocs["data"] is [String: Any] else {
            throw NextcloudError.malformedResponse
        }

        let encoded = try JSONEncoder().encode(candidate)
        try KeychainService.shared.saveNextcloudCredentials(encoded, walletAddress: walletAddress)
        account = candidate
        authFailed = false  // reconnected with a password the server took (L6)

        // Point at the backup this account already has, before anything reads or writes one.
        // Only when the user has not chosen a folder themselves - an explicit choice outranks
        // whatever a search turns up.
        if candidate.backupFolder == nil, let found = await discoverExistingBackupFolder() {
            AppLog.log("%@", "[Nextcloud] Linked existing backup folder: \(found)")
            setBackupFolder(found)
        }
        await migrateLegacyFolderIfNeeded(force: true)

        // Automatic Sync starts OFF for a fresh connection (an earlier explicit choice for this
        // wallet carries over instead). `noteContactActivity` below is gated on it, so nothing
        // uploads until the user turns it on in Settings.
        autoBackupEnabled = resolveAutoSyncForConnect()
        noteContactActivity()
        startChangeWatcherIfNeeded()
    }

    func disconnect() {
        // Revoke first, while the credentials still exist to authenticate the request.
        let revoking = account != nil
        if revoking {
            Task { await self.revokeAppPassword() }
        }
        syncDebounceTask?.cancel()
        syncDebounceTask = nil
        stopChangeWatcher()
        autoBackupTask?.cancel()
        autoBackupTask = nil
        // the server's thumbnails go with the connection (audit 2026-12-10-6 B2)
        thumbnailCache.removeAllObjects()
        failedPreviews.removeAll()
        if let folder = thumbnailFolder {
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: folder) }
        }
        if let walletAddress = currentWalletAddress {
            try? KeychainService.shared.deleteNextcloudCredentials(walletAddress: walletAddress)
        }
        // Belt and braces: if a legacy global blob somehow still exists, remove it too so
        // disconnect can never appear to "come back" via migration.
        try? KeychainService.shared.deleteLegacyNextcloudCredentials()
        // Clear this wallet's Nextcloud settings alongside its credentials, matching Android's
        // disconnect. Without this the Automatic Sync choice outlived the account it was made
        // for, so connecting a DIFFERENT server later inherited it - and "connecting for the
        // first time" would silently start syncing.
        if let walletAddress = currentWalletAddress {
            let suffix = KeychainService.walletHashSuffix(walletAddress)
            for base in [Self.autoBackupKey, Self.mediaSendKey, Self.lastAutoBackupKey,
                         Self.pendingSyncKey, Self.autoRestoreDoneKey, Self.autoSyncChosenKey,
                         Self.lastETagKey] {
                UserDefaults.standard.removeObject(forKey: "\(base)_\(suffix)")
            }
        }
        autoBackupEnabled = false
        authFailed = false
        account = nil
    }

    /// Persists the picker's start folder (nil/"" = files root) into the credentials blob.
    func setDefaultFolder(_ path: String?) {
        guard var updated = account else { return }
        let clean = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.defaultFolder = (clean?.isEmpty ?? true) ? nil : clean
        persistAccountBlob(updated)
        account = updated
    }

    /// Finds the KaChat folder this account already has, instead of assuming there isn't one.
    ///
    /// The backup destination defaults to "KaChat" at the files root, so an account whose folder
    /// lives anywhere else - moved, nested under a Documents/Apps folder, made on another device
    /// that was pointed elsewhere - looked to a fresh connection like an account with no backup
    /// at all, and the app would happily start a second one beside it.
    ///
    /// Prefers a folder that actually holds `kachat-contacts.json`; a folder merely NAMED KaChat is
    /// the fallback. Breadth-first and bounded, since a WebDAV walk of someone's whole drive is
    /// not a thing to do on connect.
    func discoverExistingBackupFolder() async -> String? {
        guard account != nil else { return nil }

        var queue: [String] = [""]
        var visited = 0
        var namedCandidate: String?

        while !queue.isEmpty, visited < Self.folderDiscoveryMaxFolders {
            let path = queue.removeFirst()
            visited += 1
            guard let entries = try? await listFolder(path) else { continue }

            // A folder holding the backup file IS the answer - stop looking.
            if entries.contains(where: { !$0.isDirectory && $0.name == Self.backupFileName }) {
                return path.isEmpty ? nil : path
            }
            for entry in entries where entry.isDirectory {
                // A folder merely NAMED for the app counts only at the files root and with the exact
                // name (audit 2026-11-25 C7): a "k" three levels down is someone's own folder, not
                // ours. Anywhere else only a folder holding the backup file (above) is the answer.
                if namedCandidate == nil, path.isEmpty,
                   [Self.backupFolderName, Self.legacyBackupFolderName].contains(entry.name) {
                    namedCandidate = entry.path
                }
                // Depth cap: a backup folder buried deeper than this is not something the app
                // put there, and each extra level multiplies the requests.
                if entry.path.split(separator: "/").count < Self.folderDiscoveryMaxDepth {
                    queue.append(entry.path)
                }
            }
        }
        return namedCandidate
    }

    /// Bounds for `discoverExistingBackupFolder` - a connect must not turn into a full crawl.
    private static let folderDiscoveryMaxFolders = 40
    private static let folderDiscoveryMaxDepth = 3

    /// Persists the backup destination folder (nil/"" = the default "K" folder).
    func setBackupFolder(_ path: String?) {
        guard var updated = account else { return }
        let clean = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.backupFolder = (clean?.isEmpty ?? true) ? nil : clean
        persistAccountBlob(updated)
        account = updated
    }

    private func persistAccountBlob(_ updated: NextcloudAccount) {
        guard let walletAddress = currentWalletAddress,
              let encoded = try? JSONEncoder().encode(updated) else { return }
        try? KeychainService.shared.saveNextcloudCredentials(encoded, walletAddress: walletAddress)
    }

    /// The folder backups actually go to — the user's chosen folder, or "K" by default.
    var backupFolderPath: String {
        account?.backupFolder ?? Self.backupFolderName
    }

    // MARK: - Thumbnails (the picker's photo grid)

    /// In memory; also kept on disk in Caches by account, file and change time (audit 2026-12-10-6 B2).
    ///
    /// Bounded: NSCache evicts under memory pressure on its own, but "on its own" means after the
    /// system is already struggling. Browsing a large photo grid is thousands of 256px blobs, and
    /// a cost limit keeps that from being the reason pressure arrives.
    private let thumbnailCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 400
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    /// Paths (with their change time) whose server preview failed: never asked again this launch, nor
    /// in a later one while the marker file is kept (audit 2026-12-10-6 B2: a HEIC with no preview was
    /// asked for, and downloaded whole, every time its cell showed).
    private var failedPreviews = Set<String>()
    /// Thumbnails written since the folder was last trimmed.
    private var thumbnailWrites = 0

    /// A thumbnail's name: the server, the user, the file and when it last changed, so an edited
    /// file gets a new one (B2).
    func thumbnailKey(for path: String, modified: Date?) -> String? {
        guard let account, let server = account.serverURL else { return nil }
        let stamp = modified.map { String(Int64($0.timeIntervalSince1970)) } ?? ""
        let raw = "\(server.absoluteString)|\(account.username)|\(path)|\(stamp)"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// This account's thumbnails in Caches (the system may clear it; removed on Disconnect) (B2).
    private var thumbnailFolder: URL? {
        guard let suffix = currentWalletHashSuffix,
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return caches.appendingPathComponent("NextcloudThumbnails", isDirectory: true)
            .appendingPathComponent(suffix, isDirectory: true)
    }

    /// Server-generated square thumbnail via Nextcloud's authenticated `core/preview` endpoint
    /// (`a=1` keeps aspect by cropping). Works for images everywhere and for videos when the
    /// server has a video preview provider; nil on any failure (the grid shows an icon). Kept in
    /// memory and on disk; a preview the server refused isn't asked for again (B2).
    func thumbnailData(for path: String, modified: Date? = nil, size: Int = 256) async -> Data? {
        guard let account, let server = account.serverURL,
              let key = thumbnailKey(for: path, modified: modified) else { return nil }
        if let cached = thumbnailCache.object(forKey: key as NSString) { return cached as Data }
        let folder = thumbnailFolder
        if let folder {
            let file = folder.appendingPathComponent(key + ".thumb")
            let marker = folder.appendingPathComponent(key + ".nopreview")
            let (disk, refused) = await Task.detached(priority: .utility) { () -> (Data?, Bool) in
                (try? Data(contentsOf: file), FileManager.default.fileExists(atPath: marker.path))
            }.value
            if let disk, !disk.isEmpty {
                thumbnailCache.setObject(disk as NSData, forKey: key as NSString, cost: disk.count)
                return disk
            }
            if refused { failedPreviews.insert(key) }
        }
        if failedPreviews.contains(key) { return nil }
        guard var components = URLComponents(url: server.appendingPathComponent("index.php/core/preview.png"),
                                             resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = [
            URLQueryItem(name: "file", value: "/" + path),
            URLQueryItem(name: "x", value: String(size)),
            URLQueryItem(name: "y", value: String(size)),
            URLQueryItem(name: "a", value: "1"),
        ]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        applyAuth(&request, account: account)
        // no answer (offline, a timeout): asked again next time
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        guard (200..<300).contains(http.statusCode), !data.isEmpty else {
            // the server can't preview this file (no provider: 404, or it failed making one): remembered,
            // so the picker makes its own once and no cell asks again; sign-in and busy answers aren't
            if [404, 415, 500, 501].contains(http.statusCode) {
                failedPreviews.insert(key)
                writeThumbnailFile(Data(), named: key + ".nopreview")
            }
            return nil
        }
        thumbnailCache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
        writeThumbnailFile(data, named: key + ".thumb")
        return data
    }

    /// Lets the picker keep a client-side generated thumbnail (HEIC decode / video frame grab)
    /// beside the server-generated ones, in memory and on disk (B2).
    func storeThumbnail(_ data: Data, for path: String, modified: Date? = nil) {
        guard let key = thumbnailKey(for: path, modified: modified) else { return }
        thumbnailCache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
        writeThumbnailFile(data, named: key + ".thumb")
    }

    /// Written off the main actor; every 100 writes the folder is trimmed to its newest 2,000 files (B2).
    private func writeThumbnailFile(_ data: Data, named name: String) {
        guard let folder = thumbnailFolder else { return }
        thumbnailWrites += 1
        let trim = thumbnailWrites % 100 == 0
        Task.detached(priority: .utility) {
            let manager = FileManager.default
            try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: folder.appendingPathComponent(name), options: .atomic)
            guard trim,
                  let files = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]),
                  files.count > 2_000 else { return }
            let dated = files.map { url in
                (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            }
            for (url, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(2_000) {
                try? manager.removeItem(at: url)
            }
        }
    }

    /// Authenticated GET request for a file's raw bytes over WebDAV — used by the thumbnail
    /// fallbacks when the server can't generate a preview (HEIC without ImageMagick, MOV
    /// without ffmpeg).
    func authenticatedFileRequest(for path: String) -> URLRequest? {
        guard let account, let server = account.serverURL else { return nil }
        var url = server
        for part in "remote.php/dav/files/\(account.username)/\(path)".split(separator: "/") {
            url.appendPathComponent(String(part))
        }
        var request = URLRequest(url: url)
        applyAuth(&request, account: account)
        return request
    }

    /// Full file bytes over WebDAV, size-capped — the HEIC thumbnail fallback decodes these
    /// locally (iOS reads HEIC natively even when the server can't).
    /// A file over the cap is never downloaded whole (audit 2026-12-10-3 L8): refused from its listed size
    /// (`knownSize`, `NextcloudFile.size`) or its Content-Length, else the download stops once past the cap.
    func fileData(for path: String, knownSize: Int64? = nil, maxBytes: Int = 25_000_000) async -> Data? {
        if let knownSize, knownSize > Int64(maxBytes) { return nil }
        guard let request = authenticatedFileRequest(for: path) else { return nil }
        return await Self.download(request, maxBytes: maxBytes)
    }

    /// One session for every download, each task with its own capped reader as its delegate (a session
    /// per file paid a TLS handshake each time), and at most 3 at once (audit 2026-12-10-6 B2).
    private nonisolated static let downloadSession = URLSession(configuration: .default)
    private nonisolated static let downloadGate = NextcloudDownloadGate(limit: 3)

    /// Off the main actor, in chunks as they arrive (it read one byte per loop, up to 25 million times),
    /// cancelled at once on a non-2xx answer or past the cap (audit 2026-12-10-4 L1).
    private nonisolated static func download(_ request: URLRequest, maxBytes: Int) async -> Data? {
        // a cell scrolled away while waiting its turn gives the turn up
        guard await downloadGate.enter() else { return nil }
        let receiver = CappedDownload(maxBytes: maxBytes)
        let task = downloadSession.dataTask(with: request)
        task.delegate = receiver
        let data = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                receiver.start(task, continuation: continuation)
            }
        } onCancel: {
            task.cancel()
        }
        await downloadGate.leave()
        return data
    }

    // MARK: - Contacts backup (WebDAV PUT/GET of one encrypted file)

    /// "K" since 2026-11-25 (owner); accounts that have the old "KaChat" folder get it moved
    /// (`migrateLegacyFolderIfNeeded`).
    static let backupFolderName = "K"
    static let legacyBackupFolderName = "KaChat"
    static let backupFileName = "kachat-contacts.json"

    /// Accounts (wallet + server + user) whose old folder was already looked at this session.
    private var legacyFolderChecked: Set<String> = []
    /// The migration running for each account (same key), so concurrent callers (launch, a backup,
    /// the watcher, a media send) await the one in flight instead of each issuing a MOVE
    /// (audit 2026-11-25 C7).
    private var legacyFolderMigrations: [String: Task<Void, Never>] = [:]
    /// When each account's folders were last found settled ([wallet suffix|server|user: seconds
    /// since 1970]), so the root PROPFIND isn't every session forever.
    private nonisolated static let legacyFolderCheckedAtKey = "kachat_nextcloud_k_folder_checked_v1"
    /// A settled account is looked at again after a week: a phone still on an older build makes
    /// "KaChat" again and writes its contacts there, and those get merged in.
    private nonisolated static let legacyFolderRecheckInterval: TimeInterval = 7 * 24 * 3600
    /// When a MOVE that failed with only "KaChat" there may be tried again ([account key: seconds
    /// since 1970]). Without it every backup, info read and upload retried it (audit 2026-11-25 M3).
    private nonisolated static let legacyFolderRetryAtKey = "kachat_nextcloud_k_folder_retry_v1"
    private nonisolated static let legacyFolderRetryInterval: TimeInterval = 24 * 3600
    /// The ETag of the old folder's contacts file last merged ([account key: ETag]), so the
    /// weekly recheck doesn't download and merge the same file again.
    private nonisolated static let legacyFolderMergedETagKey = "kachat_nextcloud_k_folder_merged_etag_v1"

    /// Moves the old "KaChat" folder to "K" the first time this account touches Nextcloud since the
    /// rename (owner, 2026-11-25), one WebDAV MOVE, so the contacts backup, exports and media all
    /// come along (public share links follow the file, not the path). Only for the default
    /// folder (or one the search linked at the root "KaChat"): a folder the user picked stays.
    /// When "K" already exists the old folder stays put: a contacts backup "K" lacks is moved in,
    /// and one both hold is read and merged into the contacts, which the next sync writes to "K".
    /// Failures leave everything as it was; the next call tries again, except a MOVE refused with
    /// only "KaChat" there, which keeps using "KaChat" and is tried again after a day.
    ///
    /// One run per account at a time, registered before its first await; every later caller
    /// awaits that run. Once settled it's remembered on the phone and looked at again weekly
    /// (`force`, from connect, looks now).
    func migrateLegacyFolderIfNeeded(force: Bool = false) async {
        guard let account, let server = account.serverURL, let wallet = currentWalletAddress else { return }
        let accountKey = "\(KeychainService.walletHashSuffix(wallet))|\(server.absoluteString)|\(account.username)"
        if let running = legacyFolderMigrations[accountKey] {
            await running.value
            return
        }
        if !force {
            guard !legacyFolderChecked.contains(accountKey) else { return }
            if let at = Self.legacyFolderCheckDates()[accountKey],
               Date().timeIntervalSince1970 - at < Self.legacyFolderRecheckInterval {
                legacyFolderChecked.insert(accountKey)
                return
            }
            // a MOVE that failed lately: "KaChat" is in use meanwhile, tried again after a day
            if let retryAt = Self.legacyFolderAccountDictionary(Self.legacyFolderRetryAtKey)[accountKey] as? Double,
               Date().timeIntervalSince1970 < retryAt {
                return
            }
        }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runLegacyFolderMigration(wallet: wallet, account: account, server: server, accountKey: accountKey)
        }
        legacyFolderMigrations[accountKey] = task
        await task.value
        legacyFolderMigrations[accountKey] = nil
    }

    private static func legacyFolderCheckDates() -> [String: Double] {
        UserDefaults.standard.dictionary(forKey: legacyFolderCheckedAtKey) as? [String: Double] ?? [:]
    }

    private static func legacyFolderAccountDictionary(_ key: String) -> [String: Any] {
        UserDefaults.standard.dictionary(forKey: key) ?? [:]
    }

    /// Sets (or with nil removes) one account's entry in one of the folder-move dictionaries;
    /// an emptied dictionary is removed whole.
    private static func setLegacyFolderValue(_ value: Any?, for accountKey: String, in key: String) {
        var dictionary = legacyFolderAccountDictionary(key)
        dictionary[accountKey] = value
        if dictionary.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(dictionary, forKey: key)
        }
    }

    /// Settled for this account: not looked at again this session, nor for a week.
    private func markLegacyFolderSettled(_ accountKey: String) {
        legacyFolderChecked.insert(accountKey)
        var dates = Self.legacyFolderCheckDates()
        dates[accountKey] = Date().timeIntervalSince1970
        UserDefaults.standard.set(dates, forKey: Self.legacyFolderCheckedAtKey)
        Self.setLegacyFolderValue(nil, for: accountKey, in: Self.legacyFolderRetryAtKey)
    }

    /// The folder-move records of every account of this wallet (its keys start with the wallet's
    /// hash suffix), for an account removed from the phone (audit 2026-11-25 M9).
    private static func removeLegacyFolderState(walletSuffix: String) {
        for key in [legacyFolderCheckedAtKey, legacyFolderRetryAtKey, legacyFolderMergedETagKey] {
            for accountKey in legacyFolderAccountDictionary(key).keys where accountKey.hasPrefix("\(walletSuffix)|") {
                setLegacyFolderValue(nil, for: accountKey, in: key)
            }
        }
    }

    /// The migration itself. `listFolder` and `setBackupFolder` act on the CURRENT account, so the
    /// account is re-checked after every await: a wallet switch mid-move drops the rest (the new
    /// account runs its own).
    private func runLegacyFolderMigration(wallet: String, account: NextcloudAccount, server: URL, accountKey: String) async {
        func stillCurrent() -> Bool {
            currentWalletAddress == wallet && self.account?.serverURL == server
                && self.account?.username == account.username
        }
        func rootFolders() async -> (legacy: Bool, new: Bool)? {
            guard let root = try? await listFolder(""), stillCurrent() else { return nil }
            // exact case: "k" or "kachat" at the root is someone's own folder
            return (root.contains { $0.isDirectory && $0.name == Self.legacyBackupFolderName },
                    root.contains { $0.isDirectory && $0.name == Self.backupFolderName })
        }
        let legacy = Self.legacyBackupFolderName
        let chosen = account.backupFolder
        guard chosen == nil || chosen == legacy || chosen == Self.backupFolderName else {
            markLegacyFolderSettled(accountKey)
            return
        }
        guard var root = await rootFolders() else { return }
        guard root.legacy else {
            if chosen != nil { setBackupFolder(nil) }
            markLegacyFolderSettled(accountKey)
            return
        }
        if !root.new {
            if await move(legacy, to: Self.backupFolderName, account: account, server: server) {
                guard stillCurrent() else { return }
                AppLog.log("[Nextcloud] Moved the KaChat folder to K")
                if chosen != nil { setBackupFolder(nil) }
                markLegacyFolderSettled(accountKey)
                return
            }
            // A failed MOVE may still mean the folder moved (another device, or an answer lost on
            // the way back): look again before deciding which folder to use.
            guard let again = await rootFolders() else { return }
            root = again
            if !root.legacy {
                if root.new {
                    if chosen != nil { setBackupFolder(nil) }
                    markLegacyFolderSettled(accountKey)
                }
                return
            }
            if !root.new {
                // really still only "KaChat": keep using it, and try again in a day
                if chosen == nil { setBackupFolder(legacy) }
                Self.setLegacyFolderValue(Date().timeIntervalSince1970 + Self.legacyFolderRetryInterval,
                                          for: accountKey, in: Self.legacyFolderRetryAtKey)
                return
            }
            // both there now: fall through to the merge
        }
        if chosen != nil { setBackupFolder(nil) }
        // Both there: bring the contacts backup over if "K" has none, else merge the old one in.
        guard let newListing = try? await listFolder(Self.backupFolderName), stillCurrent(),
              let oldListing = try? await listFolder(legacy), stillCurrent() else { return }
        let newHasBackup = newListing.contains { !$0.isDirectory && $0.name == Self.backupFileName }
        let oldHasBackup = oldListing.contains { !$0.isDirectory && $0.name == Self.backupFileName }
        guard oldHasBackup else {
            markLegacyFolderSettled(accountKey)
            return
        }
        let oldPath = "\(legacy)/\(Self.backupFileName)"
        if !newHasBackup {
            if await move(oldPath, to: "\(Self.backupFolderName)/\(Self.backupFileName)", account: account, server: server) {
                guard stillCurrent() else { return }
                markLegacyFolderSettled(accountKey)
                return
            }
            guard stillCurrent(),
                  let listing = try? await listFolder(Self.backupFolderName), stillCurrent(),
                  listing.contains(where: { !$0.isDirectory && $0.name == Self.backupFileName }) else { return }
            // "K" has one after all: merge the old one in below
        }
        // The same old file as last time is merged already: no download (audit 2026-11-25 M3).
        // A file whose ETag can't be read is merged anyway; merging again changes nothing.
        let oldETag = (try? await fetchETag(ofFile: oldPath)) ?? nil
        guard stillCurrent() else { return }
        if let oldETag,
           (Self.legacyFolderAccountDictionary(Self.legacyFolderMergedETagKey)[accountKey] as? String) == oldETag {
            markLegacyFolderSettled(accountKey)
            return
        }
        if await mergeLegacyContactsFile(oldPath, wallet: wallet, stillCurrent: stillCurrent) {
            if let oldETag { Self.setLegacyFolderValue(oldETag, for: accountKey, in: Self.legacyFolderMergedETagKey) }
            markLegacyFolderSettled(accountKey)
        }
    }

    /// Reads the old folder's contacts file and merges it into this account's contacts by the
    /// usual rules (NEXTCLOUD_SYNC.md: newest edit or deletion wins per address; the same
    /// `mergeBackup` the change watcher uses). What it adds reaches "K" on the next sync. The old
    /// file stays (a phone on an older build may still be writing it; merging again changes
    /// nothing). True once it's been dealt with, including a file that isn't this account's.
    private func mergeLegacyContactsFile(_ path: String, wallet: String, stillCurrent: () -> Bool) async -> Bool {
        // no key yet (wallet still loading): not settled, try again later
        guard let key = backupEncryptionKey() else { return false }
        guard let raw = try? await downloadFile(path), stillCurrent() else { return false }
        let book = AddressBookManager.shared
        do {
            guard BackupEnvelope.parse(raw) != nil else { throw NextcloudError.malformedResponse }
            let plaintext = try await BackupEnvelope.decryptIfEnvelopedDetached(raw, key: key, walletAddress: wallet)
            guard stillCurrent(), book.holdsWallet(wallet) else { return false }
            let result = try book.mergeBackup(plaintext)
            AppLog.log("%@", "[Nextcloud] Merged the KaChat folder's contacts into K")
            if result.changedHere { noteContactActivity() }
            return true
        } catch {
            AppLog.log("%@", "[Nextcloud] Skipped the KaChat folder's contacts file: \(error.localizedDescription)")
            return true
        }
    }

    /// WebDAV MOVE of `from` to `to` (paths under the user's files), never overwriting.
    private func move(_ from: String, to: String, account: NextcloudAccount, server: URL) async -> Bool {
        func url(_ path: String) -> URL {
            var url = server.appendingPathComponent("remote.php/dav/files/\(account.username)")
            for part in path.split(separator: "/") { url.appendPathComponent(String(part)) }
            return url
        }
        var request = URLRequest(url: url(from))
        request.httpMethod = "MOVE"
        request.setValue(url(to).absoluteString, forHTTPHeaderField: "Destination")
        request.setValue("F", forHTTPHeaderField: "Overwrite")
        applyAuth(&request, account: account)
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    /// Backups run one at a time on this device. The manual button and the automatic sync
    /// both come here, and two uploads of the same file at once had Nextcloud answering the
    /// second with HTTP 423 - its write lock on the file. A caller arriving while one runs
    /// waits for it, then does its own read-merge-upload on top of what that one wrote.
    private var backupChain: Task<Void, Error>?

    func runBackup() async throws {
        let previous = backupChain
        let task = Task { [weak self] in
            _ = try? await previous?.value
            guard let self else { throw CancellationError() }
            try await self.performBackup()
        }
        backupChain = task
        defer { if backupChain == task { backupChain = nil } }
        try await task.value
    }

    /// One read, merge, write of the contacts file. Newest edit or deletion wins per address, so
    /// no device can undo another's newer change. Written only when the file is missing something
    /// this device has. Any file that can't be read as this account's contacts throws before the
    /// PUT, except this account's own file that fails to decrypt (cut off at rest, say): that's
    /// replaced in place, since Nextcloud's version history keeps the old content. The active wallet
    /// is re-checked around every await so a mid-flight account switch aborts.
    private func performBackup() async throws {
        await migrateLegacyFolderIfNeeded()
        // The PUT is conditional on the file being the one this pass read (audit 2026-12-01-3
        // R7): another device writing between the download and the upload used to be
        // overwritten. When it was, the pass reads, merges and writes again, a few times.
        var attempt = 0
        while true {
            do {
                try await performBackupPass()
                return
            } catch is BackupChangedOnServer {
                attempt += 1
                guard attempt < Self.changedRetries else { throw NextcloudError.httpError(412) }
                AppLog.log("%@", "[Nextcloud] The contacts file changed during the backup; merging again")
            }
        }
    }

    /// Another device wrote the contacts file after this pass read it (HTTP 412 on the PUT).
    private struct BackupChangedOnServer: Error {}
    private static let changedRetries = 3

    /// What the backup PUT requires of the file on the server.
    private enum UploadCondition {
        /// still the version with this ETag (normalized)
        case ifMatch(String)
        /// no file yet
        case ifNoneMatch
        /// unknown (the ETag read failed): written as before
        case none
    }

    private func performBackupPass() async throws {
        let walletAtStart = currentWalletAddress
        // Encryption key up front: writers ALWAYS encrypt (see BackupEnvelope), so if the
        // identity key is unavailable the backup is skipped rather than uploaded readable.
        guard let walletAddress = walletAtStart, let key = backupEncryptionKey() else {
            throw BackupEnvelope.EnvelopeError.keyUnavailable
        }
        // The ETag before the download, from WebDAV's getetag rather than the GET's header (a
        // compressing proxy can rewrite that one, and the PUT would then never match). Read
        // first, so a file replaced between the two makes the PUT fail and the pass run again:
        // the safe direction. nil when it couldn't be read: the PUT goes unconditionally.
        let condition: UploadCondition
        do {
            condition = try await fetchBackupETag().map { .ifMatch($0) } ?? .ifNoneMatch
        } catch {
            condition = .none
        }
        var serverCopy: Data?
        var replaceUnreadable = false
        do {
            let raw = try await downloadBackup()
            guard BackupEnvelope.parse(raw) != nil else { throw NextcloudError.malformedResponse }
            do {
                serverCopy = try await BackupEnvelope.decryptIfEnvelopedDetached(raw, key: key, walletAddress: walletAddress)
            } catch {
                guard BackupEnvelope.isOwnUnreadableEnvelope(raw, walletAddress: walletAddress) else { throw error }
                AppLog.log("%@", "[Nextcloud] This account's contacts file can't be decrypted; replacing it in place")
                replaceUnreadable = true
            }
        } catch NextcloudError.backupNotFound {
            // Nothing there yet: the one other case that writes without merging.
        }
        guard !Task.isCancelled, currentWalletAddress == walletAtStart else { throw CancellationError() }

        let book = AddressBookManager.shared
        guard book.holdsWallet(walletAddress) else { throw CancellationError() }
        var serverIsBehind = replaceUnreadable || book.hasBackupData
        if let serverCopy {
            serverIsBehind = try book.mergeBackup(serverCopy).serverIsBehind
        }
        guard serverIsBehind else {
            setLastKnownBackupETag((try? await fetchBackupETag()) ?? nil, walletAddress: walletAddress)
            return
        }

        let body = try await BackupEnvelope.encryptDetached(
            try book.exportData(includingDeleted: true), key: key, walletAddress: walletAddress
        )
        guard !Task.isCancelled, currentWalletAddress == walletAtStart else { throw CancellationError() }
        var newETag = try await uploadBackup(body, condition: condition)
        // Verify (NEXTCLOUD_SYNC.md §4.6): a relay that cuts a large PUT can leave a short file,
        // which the next sync would read as damaged. Say so plainly instead of looping.
        // Only our own write counts: another device may have replaced the file in between.
        if let storedSize = await backupInfo()?.size, storedSize != Int64(body.count) {
            let currentETag = (try? await fetchBackupETag()) ?? nil
            if newETag == nil || currentETag == newETag {
                throw NextcloudError.uploadCutOff(sent: body.count, stored: storedSize)
            }
        }
        if newETag == nil {
            // Some proxies strip the PUT response's ETag header; one follow-up Depth-0
            // PROPFIND recovers it so the change watcher still knows this device's own write.
            newETag = (try? await fetchBackupETag()) ?? nil
        }
        // Feedback-loop guard: remember our own write's ETag so the watcher never downloads
        // it back. If both captures failed, the stored ETag is cleared - the watcher then
        // merges our own upload once, which changes nothing.
        guard currentWalletAddress == walletAtStart else { return }
        setLastKnownBackupETag(newETag, walletAddress: walletAddress)
    }

    /// The active wallet's backup envelope key, derived from the chatting/identity address's
    /// raw private key (`WalletManager.getPrivateKey()` - the same key the wallet already
    /// holds; never re-derived from the seed here). Nil when no wallet key is loadable.
    fileprivate func backupEncryptionKey() -> SymmetricKey? {
        guard let identityKey = WalletManager.shared.getPrivateKey() else { return nil }
        return BackupEnvelope.key(identityPrivateKey: identityKey)
    }

    /// Uploads the contacts to `<backup folder>/kachat-contacts.json`, creating the folder first
    /// (MKCOL answers 405 when it already exists — fine; a user-picked folder always already
    /// exists since it was chosen through the folder browser). Overwrites in place, only the
    /// version `condition` names (a 412 throws `BackupChangedOnServer`): private so
    /// every caller goes through `runBackup` and the body is a merge, never a
    /// replacement. Returns the uploaded file's ETag when the server sent one on the PUT
    /// response (`OC-ETag` first - Nextcloud's canonical header - then `ETag`), normalized;
    /// nil when the header is missing.
    @discardableResult
    private func uploadBackup(_ data: Data, condition: UploadCondition) async throws -> String? {
        guard let account, let server = account.serverURL else { throw NextcloudError.badCredentials }
        var folderURL = server.appendingPathComponent("remote.php/dav/files/\(account.username)")
        for part in backupFolderPath.split(separator: "/") {
            folderURL.appendPathComponent(String(part))
        }

        var mkcol = URLRequest(url: folderURL)
        mkcol.httpMethod = "MKCOL"
        applyAuth(&mkcol, account: account)
        let (_, mkcolResponse) = try await URLSession.shared.data(for: mkcol)
        if let http = mkcolResponse as? HTTPURLResponse {
            if http.statusCode == 401 { throw NextcloudError.badCredentials }
            guard (200..<300).contains(http.statusCode) || http.statusCode == 405 else {
                throw NextcloudError.httpError(http.statusCode)
            }
        }

        var put = URLRequest(url: folderURL.appendingPathComponent(Self.backupFileName))
        put.httpMethod = "PUT"
        put.setValue("application/json", forHTTPHeaderField: "Content-Type")
        switch condition {
        case .ifMatch(let etag): put.setValue("\"\(etag)\"", forHTTPHeaderField: "If-Match")
        case .ifNoneMatch: put.setValue("*", forHTTPHeaderField: "If-None-Match")
        case .none: break
        }
        applyAuth(&put, account: account)
        put.httpBody = data
        var attempt = 0
        while true {
            let (_, putResponse) = try await URLSession.shared.data(for: put)
            guard let http = putResponse as? HTTPURLResponse else { throw NextcloudError.malformedResponse }
            if http.statusCode == 401 { throw NextcloudError.badCredentials }
            // the file isn't the one this pass read: `performBackup` merges again
            if http.statusCode == 412 { throw BackupChangedOnServer() }
            if http.statusCode == 423 {
                // Nextcloud's file lock: another device (or this one's own change watcher) is
                // reading the file, or another device is writing it, and a lock held by a
                // live request clears the moment that request ends. Wait it out a few times
                // before calling it stale.
                guard attempt < Self.lockRetryDelays.count else { throw NextcloudError.backupLocked }
                AppLog.log("%@", "[Nextcloud] Backup file locked (HTTP 423), retrying in \(Self.lockRetryDelays[attempt])s")
                try await Task.sleep(nanoseconds: UInt64(Self.lockRetryDelays[attempt] * 1_000_000_000))
                attempt += 1
                continue
            }
            guard (200..<300).contains(http.statusCode) else { throw NextcloudError.httpError(http.statusCode) }
            let rawETag = http.value(forHTTPHeaderField: "OC-ETag") ?? http.value(forHTTPHeaderField: "ETag")
            return rawETag.map { Self.normalizedETag($0) }.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    /// Pauses between PUT attempts while the file is locked - half a minute in all.
    private static let lockRetryDelays: [Double] = [1, 2, 4, 8, 15]

    /// What Settings knows of the backup: found, none on the server, or the look failed (audit 2026-12-10-5 L6: any
    /// failure read as "No backup on this server yet").
    enum BackupLookup {
        case found(NextcloudFile)
        case missing
        case failed(String)
    }

    /// The backup file's server-side metadata. A missing folder lists as a 404, which also just
    /// means "no backup yet"; any other failure says why (L6).
    func checkBackup() async -> BackupLookup {
        await migrateLegacyFolderIfNeeded()
        do {
            return try await checkedBackupInfo().map { .found($0) } ?? .missing
        } catch {
            return .failed(UserFacingError.message(for: error))
        }
    }

    /// `checkBackup` without the folder check, for `performBackup`, which made it already
    /// (audit 2026-11-25 M3: a backup used to run the migration twice). A failed look is nil here.
    private func backupInfo() async -> NextcloudFile? {
        try? await checkedBackupInfo()
    }

    /// Nil only when the server says there's no backup (no file, or no folder: 404).
    private func checkedBackupInfo() async throws -> NextcloudFile? {
        do {
            let listing = try await listFolder(backupFolderPath)
            return listing.first { $0.name == Self.backupFileName && !$0.isDirectory }
        } catch NextcloudError.httpError(let code) where code == 404 {
            return nil
        }
    }

    /// Downloads the contacts file's bytes. 404 -> `backupNotFound`.
    func downloadBackup() async throws -> Data {
        guard let request = authenticatedFileRequest(for: "\(backupFolderPath)/\(Self.backupFileName)") else {
            throw NextcloudError.badCredentials
        }
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw NextcloudError.malformedResponse }
        if http.statusCode == 401 { throw NextcloudError.badCredentials }
        if http.statusCode == 404 { throw NextcloudError.backupNotFound }
        guard (200..<300).contains(http.statusCode) else {
            throw NextcloudError.httpError(http.statusCode)
        }
        // A WebDAV GET of this file is never legitimately HTML; a 2xx HTML body is a reverse-proxy,
        // login, or maintenance page standing in for the server.
        if http.mimeType?.lowercased().contains("html") == true {
            throw NextcloudError.malformedResponse
        }
        let expected: Int64? = http.expectedContentLength > 0 ? http.expectedContentLength : nil
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
        }
        guard !data.isEmpty else { throw NextcloudError.httpError(http.statusCode) }
        // A stream that ends early does not always throw - a connection closed gracefully
        // mid-body just ends the sequence - so short of the advertised length has to be caught
        // here. A short file must never read as a damaged one and be overwritten.
        if let expected, Int64(data.count) < expected {
            throw NextcloudError.truncatedDownload(received: Int64(data.count), expected: expected)
        }
        return data
    }

    // MARK: - Media send (chat photos/voice notes uploaded as public share links)

    /// Fixed upload destination for chat media — intentionally independent of the user-chosen
    /// backup folder so media never lands inside a folder the user picked for backups.
    nonisolated static let mediaFolderPath = "K/Media"

    /// Uploads one media file to `K/Media/` and returns a public `/s/TOKEN` share link for
    /// it — the exact URL form the recipient's link-preview feature renders as a media bubble.
    /// The folder chain is created level by level (MKCOL is not recursive; 405 means "already
    /// exists", same convention as `uploadBackup`). An 8-char random prefix on the stored name
    /// keeps same-second filenames (photo_20260811-101502.jpg twice) from overwriting each other.
    ///
    /// Runs inside a background task (ended once, by the upload or iOS's expiry), and a file whose share link
    /// can't be made is deleted again, so a failed send leaves nothing behind (audit 2026-12-10-5 L6).
    func uploadMediaAndShare(data: Data, filename: String, contentType: String) async throws -> URL {
        let background = MediaPartsBackgroundTask(name: "nextcloud-media-upload")
        defer { background.end() }
        await migrateLegacyFolderIfNeeded()
        guard let account, let server = account.serverURL else { throw NextcloudError.badCredentials }

        var folderURL = server.appendingPathComponent("remote.php/dav/files/\(account.username)")
        for part in Self.mediaFolderPath.split(separator: "/") {
            folderURL.appendPathComponent(String(part))
            var mkcol = URLRequest(url: folderURL)
            mkcol.httpMethod = "MKCOL"
            applyAuth(&mkcol, account: account)
            let (_, mkcolResponse) = try await URLSession.shared.data(for: mkcol)
            if let http = mkcolResponse as? HTTPURLResponse {
                if http.statusCode == 401 { throw NextcloudError.badCredentials }
                if http.statusCode == 507 { throw NextcloudError.quotaExceeded }  // (L6)
                guard (200..<300).contains(http.statusCode) || http.statusCode == 405 else {
                    throw NextcloudError.httpError(http.statusCode)
                }
            }
        }

        let storedName = "\(UUID().uuidString.prefix(8))_\(Self.sanitizedMediaFilename(filename))"
        var put = URLRequest(url: folderURL.appendingPathComponent(storedName))
        put.httpMethod = "PUT"
        put.setValue(contentType, forHTTPHeaderField: "Content-Type")
        applyAuth(&put, account: account)
        put.httpBody = data
        let fileURL = put.url
        let (_, putResponse) = try await URLSession.shared.data(for: put)
        guard let http = putResponse as? HTTPURLResponse else { throw NextcloudError.malformedResponse }
        if http.statusCode == 401 { throw NextcloudError.badCredentials }
        if http.statusCode == 507 { throw NextcloudError.quotaExceeded }  // (L6)
        guard (200..<300).contains(http.statusCode) else { throw NextcloudError.httpError(http.statusCode) }

        do {
            return try await createPublicShareLink(for: "\(Self.mediaFolderPath)/\(storedName)")
        } catch {
            // no link, no message: the uploaded file would sit in K/Media for nothing (L6)
            if let fileURL { await deleteUploadedFile(at: fileURL, account: account) }
            throw error
        }
    }

    /// Best effort: a file this send uploaded and can't use (audit 2026-12-10-5 L6).
    private func deleteUploadedFile(at url: URL, account: NextcloudAccount) async {
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        applyAuth(&request, account: account)
        let status = ((try? await URLSession.shared.data(for: request))?.1 as? HTTPURLResponse)?.statusCode
        AppLog.log("%@", "[Nextcloud] Removed an upload with no share link (status \(status.map { String($0) } ?? "none"))")
    }

    // MARK: - Plain files in the KaChat folder (Address Book export / import)

    /// Uploads `data` as `filename` into the KaChat folder (`backupFolderPath` - the same folder
    /// the contacts backup lives in), creating the folder chain if it isn't there yet, and returns
    /// the stored path. A file of the same name is replaced - exports carry a timestamp in their
    /// name, so in practice each one is a new file.
    /// `keepSpaces` keeps a name like "KaChat Address Book" readable in
    /// Nextcloud instead of turning its spaces into underscores.
    func uploadToKaChatFolder(data: Data, filename: String, contentType: String, keepSpaces: Bool = false) async throws -> String {
        await migrateLegacyFolderIfNeeded()
        guard let account, let server = account.serverURL else { throw NextcloudError.badCredentials }
        let folder = backupFolderPath
        var folderURL = server.appendingPathComponent("remote.php/dav/files/\(account.username)")
        // Level by level: MKCOL is not recursive, and 405 means the level already exists.
        for part in folder.split(separator: "/") {
            folderURL.appendPathComponent(String(part))
            var mkcol = URLRequest(url: folderURL)
            mkcol.httpMethod = "MKCOL"
            applyAuth(&mkcol, account: account)
            let (_, mkcolResponse) = try await URLSession.shared.data(for: mkcol)
            if let http = mkcolResponse as? HTTPURLResponse {
                if http.statusCode == 401 { throw NextcloudError.badCredentials }
                guard (200..<300).contains(http.statusCode) || http.statusCode == 405 else {
                    throw NextcloudError.httpError(http.statusCode)
                }
            }
        }

        let storedName = Self.sanitizedMediaFilename(filename, keepSpaces: keepSpaces)
        var put = URLRequest(url: folderURL.appendingPathComponent(storedName))
        put.httpMethod = "PUT"
        put.setValue(contentType, forHTTPHeaderField: "Content-Type")
        applyAuth(&put, account: account)
        put.httpBody = data
        let (_, putResponse) = try await URLSession.shared.data(for: put)
        guard let http = putResponse as? HTTPURLResponse else { throw NextcloudError.malformedResponse }
        if http.statusCode == 401 { throw NextcloudError.badCredentials }
        guard (200..<300).contains(http.statusCode) else { throw NextcloudError.httpError(http.statusCode) }
        return folder.isEmpty ? storedName : "\(folder)/\(storedName)"
    }

    /// A file's bytes, for importing it. Unlike `fileData` (the thumbnail fallbacks, where a miss
    /// is just "no preview"), every failure here throws so the caller can say what went wrong.
    func downloadFile(_ path: String, maxBytes: Int = 10_000_000) async throws -> Data {
        guard let request = authenticatedFileRequest(for: path) else { throw NextcloudError.badCredentials }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw NextcloudError.malformedResponse }
        if http.statusCode == 401 { throw NextcloudError.badCredentials }
        guard (200..<300).contains(http.statusCode) else { throw NextcloudError.httpError(http.statusCode) }
        guard data.count <= maxBytes else { throw NextcloudError.malformedResponse }
        return data
    }

    /// Keeps stored filenames WebDAV/URL-safe: alphanumerics, dot, dash and underscore survive;
    /// everything else becomes "_". The extension must survive intact — Nextcloud derives the
    /// Content-Type it serves (and thus the recipient's media-kind detection) from it.
    private nonisolated static func sanitizedMediaFilename(_ name: String, keepSpaces: Bool = false) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: keepSpaces ? "._- " : "._-"))
        let cleaned = String(name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return cleaned.isEmpty ? "file" : cleaned
    }

    private nonisolated func applyAuth(_ request: inout URLRequest, account: NextcloudAccount) {
        let token = Data("\(account.username):\(account.appPassword)".utf8).base64EncodedString()
        request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
    }

    // MARK: - WebDAV browsing (the chat attach picker's data source)

    /// Lists one folder (non-recursive) of the connected account's files via a Depth-1 PROPFIND.
    func listFolder(_ relativePath: String = "") async throws -> [NextcloudFile] {
        guard let account, let server = account.serverURL else { throw NextcloudError.badCredentials }
        let davBasePath = "/remote.php/dav/files/\(account.username)"
        // Normalized form of the listed folder, for the parser's self-entry exclusion below.
        let listedPath = relativePath.split(separator: "/").joined(separator: "/")
        var url = server
        for part in "remote.php/dav/files/\(account.username)/\(relativePath)".split(separator: "/") {
            url.appendPathComponent(String(part))
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        applyAuth(&request, account: account)
        request.httpBody = Data("""
        <?xml version="1.0"?>
        <d:propfind xmlns:d="DAV:">
          <d:prop><d:displayname/><d:resourcetype/><d:getcontenttype/><d:getcontentlength/><d:getlastmodified/></d:prop>
        </d:propfind>
        """.utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw NextcloudError.malformedResponse }
        if http.statusCode == 401 { throw NextcloudError.badCredentials }
        guard http.statusCode == 207 else { throw NextcloudError.httpError(http.statusCode) }

        return DavMultistatusParser(davBasePath: davBasePath, listedPath: listedPath)
            .parse(data)
            .sortedNewestFirst()
    }

    // MARK: - Public share links (OCS files_sharing API)

    /// Creates a public link share (shareType 3) for `relativePath` and returns its `/s/TOKEN`
    /// URL — the exact form the link-preview feature renders. If the file already has a public
    /// link (creating again can fail on some configs), the existing link is reused.
    func createPublicShareLink(for relativePath: String) async throws -> URL {
        guard let account, let server = account.serverURL else { throw NextcloudError.badCredentials }
        guard let endpoint = URL(string: server.absoluteString + "/ocs/v2.php/apps/files_sharing/api/v1/shares?format=json") else {
            throw NextcloudError.invalidServerURL
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        applyAuth(&request, account: account)
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("path=\(Self.formEncoded("/" + relativePath))&shareType=3".utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw NextcloudError.malformedResponse }
        if http.statusCode == 401 { throw NextcloudError.badCredentials }
        if (200..<300).contains(http.statusCode),
           let url = Self.shareURL(fromOCSObject: data) {
            return url
        }
        if let existing = try await existingPublicShareLink(for: relativePath) { return existing }
        // OCS answers 403 when public links are off, and 404 when the sharing app is (audit 2026-12-10-5 L6)
        if http.statusCode == 403 || http.statusCode == 404 { throw NextcloudError.sharingDisabled }
        if !(200..<300).contains(http.statusCode) { throw NextcloudError.httpError(http.statusCode) }
        throw NextcloudError.malformedResponse
    }

    private func existingPublicShareLink(for relativePath: String) async throws -> URL? {
        guard let account, let server = account.serverURL else { throw NextcloudError.badCredentials }
        let path = Self.formEncoded("/" + relativePath)
        guard let endpoint = URL(string: server.absoluteString + "/ocs/v2.php/apps/files_sharing/api/v1/shares?format=json&path=\(path)") else {
            return nil
        }
        var request = URLRequest(url: endpoint)
        applyAuth(&request, account: account)
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ocs = decoded["ocs"] as? [String: Any],
              let list = ocs["data"] as? [[String: Any]] else { return nil }
        for share in list where (share["share_type"] as? Int) == 3 {
            if let urlString = share["url"] as? String, let url = URL(string: urlString) { return url }
        }
        return nil
    }

    private nonisolated static func shareURL(fromOCSObject data: Data) -> URL? {
        guard let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ocs = decoded["ocs"] as? [String: Any],
              let payload = ocs["data"] as? [String: Any],
              let urlString = payload["url"] as? String else { return nil }
        return URL(string: urlString)
    }

    private nonisolated static func formEncoded(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

/// Minimal WebDAV `multistatus` parser for folder listings — pulls each response's href,
/// display name, collection flag, content type and length. Namespace-agnostic via
/// `shouldProcessNamespaces` (servers vary between `d:` and `D:` prefixes).
private final class DavMultistatusParser: NSObject, XMLParserDelegate {
    private let davBasePath: String
    /// The folder being listed. A Depth-1 PROPFIND's multistatus includes the listed folder
    /// ITSELF as its first response — without excluding it, every folder appears to contain
    /// itself (an infinite "Photos inside Photos" loop when browsing).
    private let listedPath: String
    private var results: [NextcloudFile] = []
    private var inResponse = false
    private var currentHref = ""
    private var currentName: String?
    private var currentType: String?
    private var currentLength: Int64?
    private var currentModified: Date?
    private var isCollection = false
    private var text = ""

    /// WebDAV's getlastmodified is RFC 1123 ("Mon, 11 Aug 2026 20:14:07 GMT").
    private static let lastModifiedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        // The string carries its own zone ("GMT"), but pin the fallback so a server that omits it
        // is read as UTC instead of drifting with the device's local zone.
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    init(davBasePath: String, listedPath: String) {
        self.davBasePath = davBasePath
        self.listedPath = listedPath
    }

    func parse(_ data: Data) -> [NextcloudFile] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldProcessNamespaces = true
        parser.parse()
        return results
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        switch elementName {
        case "response":
            inResponse = true
            currentHref = ""
            currentName = nil
            currentType = nil
            currentLength = nil
            currentModified = nil
            isCollection = false
        case "collection":
            isCollection = true
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "href":
            if inResponse, currentHref.isEmpty { currentHref = trimmed }
        case "displayname":
            if inResponse, currentName == nil, !trimmed.isEmpty { currentName = trimmed }
        case "getcontenttype":
            if inResponse, !trimmed.isEmpty { currentType = trimmed }
        case "getcontentlength":
            if inResponse { currentLength = Int64(trimmed) }
        case "getlastmodified":
            if inResponse, !trimmed.isEmpty { currentModified = Self.lastModifiedFormatter.date(from: trimmed) }
        case "response":
            inResponse = false
            appendCurrent()
        default:
            break
        }
    }

    private func appendCurrent() {
        guard let decoded = currentHref.removingPercentEncoding,
              let range = decoded.range(of: davBasePath) else { return }
        var relative = String(decoded[range.upperBound...])
        while relative.hasPrefix("/") { relative.removeFirst() }
        while relative.hasSuffix("/") { relative.removeLast() }
        guard !relative.isEmpty, relative != listedPath else { return } // the listed folder itself
        let fallbackName = relative.split(separator: "/").last.map(String.init) ?? relative
        results.append(NextcloudFile(
            path: relative,
            name: currentName ?? fallbackName,
            isDirectory: isCollection,
            contentType: currentType,
            size: currentLength,
            modified: currentModified
        ))
    }
}

// MARK: - Encrypted backup envelope (v1)

/// At-rest encryption for the Nextcloud `kachat-contacts.json` and exported chat archives - the exact cross-platform
/// format specified in MESSAGING.md ("Encrypted Backup Envelope (v1)"). AES-256-GCM via
/// CryptoKit; the key is SHA-256(identity private key raw 32 bytes || "kachat-backup-v1"), so
/// any device holding the seed derives the same key and nothing else can read the archive.
/// Writers ALWAYS encrypt; readers detect the envelope and fall back to legacy plaintext
/// parsing, so old backups stay restorable indefinitely.
enum BackupEnvelope {
    struct Envelope: Codable {
        let kachatEncryptedBackup: Int
        let cipher: String
        let nonce: String
        let ciphertext: String
        let walletHint: String?
    }

    enum EnvelopeError: LocalizedError {
        case decryptFailed
        case keyUnavailable
        /// A chat archive that isn't an encrypted KaChat export. Nothing in a plaintext file is
        /// checked against the chain or a key, so anyone could write one.
        case notEncrypted

        var errorDescription: String? {
            switch self {
            case .decryptFailed:
                return AppLocalization.string("Could not decrypt the backup. It may belong to a different account.")
            case .keyUnavailable:
                return AppLocalization.string("The wallet key needed to encrypt the backup is not available.")
            case .notEncrypted:
                return AppLocalization.string("This file isn't an encrypted KaChat archive, so it can't be imported.")
            }
        }
    }

    /// key = SHA-256(identity_private_key_bytes || UTF8("kachat-backup-v1")) - the identity key
    /// is the chatting address's raw 32-byte private key (`WalletManager.getPrivateKey()`).
    static func key(identityPrivateKey: Data) -> SymmetricKey {
        var material = identityPrivateKey
        material.append(Data("kachat-backup-v1".utf8))
        return SymmetricKey(data: Data(SHA256.hash(data: material)))
    }

    /// First 8 bytes of SHA-256(walletAddress) as hex - identical to
    /// `KeychainService.walletHashSuffix`, restated here so this codec stays self-contained.
    static func walletHint(for walletAddress: String) -> String {
        SHA256.hash(data: Data(walletAddress.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Wraps the plaintext archive in the v1 envelope: fresh random 12-byte nonce per write,
    /// ciphertext carries the 16-byte GCM tag appended, both base64.
    static func encrypt(_ plaintext: Data, key: SymmetricKey, walletAddress: String) throws -> Data {
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: AES.GCM.Nonce())
        let envelope = Envelope(
            kachatEncryptedBackup: 1,
            cipher: "aes-256-gcm",
            nonce: Data(sealed.nonce).base64EncodedString(),
            ciphertext: (sealed.ciphertext + sealed.tag).base64EncodedString(),
            walletHint: walletHint(for: walletAddress)
        )
        return try JSONEncoder().encode(envelope)
    }

    /// Detects the v1 envelope. The literal-marker scan keeps legacy multi-MB archives cheap
    /// (no full JSON decode attempt); a legacy archive that happens to CONTAIN the marker text
    /// inside a message simply fails the decode and is treated as plaintext.
    /// True when `data` is a v1 envelope carrying THIS wallet's walletHint - so a failed decrypt
    /// means our own file is damaged, not that it belongs to someone else. An envelope without a
    /// hint can't be attributed and is never treated as ours.
    static func isOwnUnreadableEnvelope(_ data: Data, walletAddress: String) -> Bool {
        guard let envelope = parse(data), let hint = envelope.walletHint else { return false }
        return hint == walletHint(for: walletAddress)
    }

    static func parse(_ data: Data) -> Envelope? {
        guard data.range(of: Data("\"kachatEncryptedBackup\"".utf8)) != nil,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.kachatEncryptedBackup == 1 else { return nil }
        return envelope
    }

    /// Off-main variant of `encrypt` - AES-GCM plus base64 over a multi-MB archive is real CPU
    /// work and every caller in this file is `@MainActor`, so hop to a detached task for it.
    static func encryptDetached(_ plaintext: Data, key: SymmetricKey, walletAddress: String) async throws -> Data {
        try await Task.detached(priority: .utility) {
            try encrypt(plaintext, key: key, walletAddress: walletAddress)
        }.value
    }

    /// Off-main variant of `decryptIfEnveloped` - same rationale as `encryptDetached`.
    static func decryptIfEnvelopedDetached(_ data: Data, key: SymmetricKey?, walletAddress: String?) async throws -> Data {
        try await Task.detached(priority: .utility) {
            try decryptIfEnveloped(data, key: key, walletAddress: walletAddress)
        }.value
    }

    /// Envelope-aware read: legacy plaintext passes through untouched; a v1 envelope is
    /// decrypted (after a cheap walletHint check that skips a foreign wallet's file without
    /// attempting the decrypt). Any failure throws `decryptFailed` - callers abort BEFORE any
    /// upload, so a wrong-seed or corrupt file can never overwrite the server copy.
    static func decryptIfEnveloped(_ data: Data, key: SymmetricKey?, walletAddress: String?) throws -> Data {
        guard let envelope = parse(data) else { return data }
        if let hint = envelope.walletHint, let walletAddress, hint != walletHint(for: walletAddress) {
            throw EnvelopeError.decryptFailed
        }
        guard let key,
              envelope.cipher == "aes-256-gcm",
              let nonceData = Data(base64Encoded: envelope.nonce),
              let combined = Data(base64Encoded: envelope.ciphertext),
              combined.count > 16,
              let nonce = try? AES.GCM.Nonce(data: nonceData),
              let sealed = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: combined.dropLast(16), tag: combined.suffix(16)),
              let plaintext = try? AES.GCM.open(sealed, using: key) else {
            throw EnvelopeError.decryptFailed
        }
        return plaintext
    }
}

// MARK: - Backup restore coordinator (blocking progress modal)

/// Owns a chat-history restore from tap to terminal state, independent of any view's lifetime.
/// Interrupting a restore midway can leave local state partially written, so the Settings screens
/// only OBSERVE this singleton: the restore `Task` is held here, never by a view, and view
/// teardown can never cancel it. While `phase == .running` the Settings hierarchy presents a
/// full-screen modal (`ChatRestoreProgressModal` in SettingsView.swift) that cannot be dismissed;
/// the only exits are the modal's own Done / Try Again / Close buttons, which call back into
/// `dismiss()` / `retry()` here, and `dismiss()` refuses to fire while a restore is running.
@MainActor
final class BackupRestoreCoordinator: ObservableObject {
    static let shared = BackupRestoreCoordinator()
    private init() {}

    enum Phase: Equatable {
        case idle
        case running
        case success(conversations: Int, messages: Int, filledSent: Int)
        case failure(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// 0...1, monotonic. Stage weights: validate/prepare up to 40%, Core Data import 40-90% (advances per
    /// conversation inside MessageStore.syncFromConversations), finalize 90-100%.
    @Published private(set) var fraction: Double = 0
    @Published private(set) var stageText: String = ""

    var isRunning: Bool { phase == .running }
    var isPresentingModal: Bool { phase != .idle }

    /// The archive the user picked with the file importer (Settings > Storage > Import Chat
    /// History), kept so Try Again after a failure reruns the exact same restore.
    private var lastArchive: Data?
    /// Held by the singleton (not a view) so navigation or sheet dismissal cannot cancel it.
    private var restoreTask: Task<Void, Never>?

    func startLocalRestore(data: Data) { start(data) }

    /// Reruns the failed restore. Only valid from the failure state.
    func retry() {
        guard case .failure = phase, let lastArchive else { return }
        phase = .idle
        start(lastArchive)
    }

    /// Leaves the modal. Only honored from a terminal state; a running restore cannot be dismissed.
    func dismiss() {
        guard !isRunning else { return }
        phase = .idle
        fraction = 0
        stageText = ""
    }

    private func start(_ data: Data) {
        guard !isRunning else { return }
        lastArchive = data
        fraction = 0
        stageText = "Reading archive..."
        phase = .running
        restoreTask = Task { [weak self] in
            await self?.run(data)
        }
    }

    private func run(_ data: Data) async {
        do {
            advance(to: 0.05, stage: "Validating backup...")

            // Only an encrypted export, which is all KaChat writes: a plaintext file's messages,
            // contacts and groups would be taken as they are, from anyone who sent it. A failed
            // decrypt lands in the catch below with the clear "different account" message.
            guard BackupEnvelope.parse(data) != nil else { throw BackupEnvelope.EnvelopeError.notEncrypted }
            let archive = try await BackupEnvelope.decryptIfEnvelopedDetached(
                data,
                key: NextcloudService.shared.backupEncryptionKey(),
                walletAddress: WalletManager.shared.currentWallet?.publicAddress
            )

            let summary = try await ChatService.shared.importChatHistoryArchive(archive) { [weak self] event in
                guard let self else { return }
                switch event {
                case .validating:
                    self.advance(to: 0.32, stage: "Validating backup...")
                case .preparing:
                    self.advance(to: 0.36, stage: "Preparing messages...")
                case .importing(let done, let total):
                    let f = total > 0 ? Double(done) / Double(total) : 1.0
                    self.advance(
                        to: 0.40 + 0.50 * f,
                        stage: String(format: AppLocalization.string("Restoring messages... %d of %d conversations"), locale: AppLocalization.locale, done, total)
                    )
                case .finalizing:
                    self.advance(to: 0.92, stage: "Finishing up...")
                }
            }
            fraction = 1.0
            stageText = "Done"
            // Retry is only offered after a failure; drop the retained archive bytes on success.
            lastArchive = nil
            phase = .success(
                conversations: summary.conversationCount,
                messages: summary.messageCount,
                filledSent: summary.filledSentContentCount
            )
        } catch {
            phase = .failure(error.localizedDescription)
        }
    }

    /// Monotonic progress: overlapping async reports can never move the bar backwards.
    private func advance(to value: Double, stage: String) {
        fraction = max(fraction, min(value, 1.0))
        stageText = stage
    }
}

/// Collects a download's chunks up to a cap, for `NextcloudService.download`: refuses a non-2xx
/// answer or a Content-Length past the cap before any body arrives, and stops once the body passes
/// the cap (audit 2026-12-10-4 L1). Answers exactly once.
/// At most `limit` downloads at once; a waiter whose task is cancelled leaves the queue (audit 2026-12-10-6 B2).
private actor NextcloudDownloadGate {
    private let limit: Int
    private var running = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) { self.limit = limit }

    /// True with a turn taken (give it back with `leave`); false when cancelled first.
    func enter() async -> Bool {
        if Task.isCancelled { return false }
        if running < limit {
            running += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func leave() {
        // the turn passes straight to the next waiter
        if waiters.isEmpty {
            running = max(0, running - 1)
        } else {
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}

private final class CappedDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let lock = NSLock()
    private var buffer = Data()
    private var refused = false
    private var continuation: CheckedContinuation<Data?, Never>?

    init(maxBytes: Int) { self.maxBytes = maxBytes }

    func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<Data?, Never>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    private func finish(_ data: Data?) {
        lock.lock()
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: data)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.expectedContentLength <= Int64(maxBytes) else {
            lock.lock(); refused = true; lock.unlock()
            completionHandler(.cancel)
            return
        }
        if http.expectedContentLength > 0 {
            lock.lock(); buffer.reserveCapacity(Int(http.expectedContentLength)); lock.unlock()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        buffer.append(data)
        let over = buffer.count > maxBytes
        if over { refused = true; buffer = Data() }
        lock.unlock()
        if over { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let result: Data? = (error == nil && !refused && !buffer.isEmpty) ? buffer : nil
        buffer = Data()
        lock.unlock()
        finish(result)
    }
}
