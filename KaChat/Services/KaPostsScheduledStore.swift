import Foundation
import UIKit
import UserNotifications

/// A post scheduled for later (KAPOSTS_INDEXER.md §5.10): built and signed when the author
/// chose the time, submitted by the indexer at that time - or by this phone, if the indexer
/// could not be reached, the next time the app runs after it.
struct KaPostScheduledEntry: Codable, Identifiable, Equatable {
    enum Status: String, Codable { case scheduled, submitted, failed, cancelled }

    /// The transaction id the post will have - fixed the moment it was signed.
    let id: String
    var text: String
    var notBefore: Date
    var createdAt: Date
    /// "txid:index" of every coin the transaction spends - kept out of every other spend
    /// until the post is on chain, or the transaction would be invalid when its time comes.
    var spentOutpoints: [String]
    /// The signed transaction, for the local fallback submission. Dropped once the post leaves
    /// `scheduled` (audit 2026-12-17-2): nothing sends a settled one again. Optional, so entries
    /// saved before decode.
    var transaction: TransactionSnapshot?
    /// Whether the indexer accepted it for submission; false = this phone must submit it.
    var onServer: Bool
    var status: Status
    var error: String?
    var submittedAt: Date?
    /// The ids of every earlier version of this post, oldest first (an edit cancels one and signs
    /// the next on the same coins, owner 2026-12-01). Signatures are deterministic, so the same
    /// text on the same coins builds the same id again, and the indexer answers "scheduled" for
    /// an id it already has as cancelled: no new version may reuse any of these (audit
    /// 2026-12-01 H1). Optional, so entries saved before it decode.
    var previousIds: [String]?

    /// This version's id and every earlier one's.
    var allIds: Set<String> { Set([id] + (previousIds ?? [])) }

    /// `KaspaRpcTransaction` is not Codable; this is the same bytes, hex for the data fields.
    struct TransactionSnapshot: Codable, Equatable {
        struct Input: Codable, Equatable { let txId: String; let index: UInt32; let signatureScript: String; let sequence: UInt64; let sigOpCount: UInt8 }
        struct Output: Codable, Equatable { let value: UInt64; let scriptVersion: UInt16; let script: String }
        let version: UInt16
        let inputs: [Input]
        let outputs: [Output]
        let lockTime: UInt64
        let subnetworkId: String
        let gas: UInt64
        let payload: String

        init(_ tx: KaspaRpcTransaction) {
            version = tx.version
            inputs = tx.inputs.map { Input(txId: $0.previousOutpoint.transactionId, index: $0.previousOutpoint.index, signatureScript: $0.signatureScript.hexString, sequence: $0.sequence, sigOpCount: $0.sigOpCount) }
            outputs = tx.outputs.map { Output(value: $0.value, scriptVersion: $0.scriptPublicKey.version, script: $0.scriptPublicKey.script.hexString) }
            lockTime = tx.lockTime
            subnetworkId = tx.subnetworkId.hexString
            gas = tx.gas
            payload = tx.payload.hexString
        }

        var transaction: KaspaRpcTransaction {
            KaspaRpcTransaction(
                version: version,
                inputs: inputs.map { KaspaRpcTransactionInput(previousOutpoint: UTXO.Outpoint(transactionId: $0.txId, index: $0.index), signatureScript: Data(hexString: $0.signatureScript) ?? Data(), sequence: $0.sequence, sigOpCount: $0.sigOpCount) },
                outputs: outputs.map { KaspaRpcTransactionOutput(value: $0.value, scriptPublicKey: KaspaScriptPublicKey(version: $0.scriptVersion, script: Data(hexString: $0.script) ?? Data())) },
                lockTime: lockTime,
                subnetworkId: Data(hexString: subnetworkId) ?? Data(),
                gas: gas,
                payload: Data(hexString: payload) ?? Data()
            )
        }
    }
}

/// Local, per-wallet record of scheduled posts, and the keeper of the coins they will spend.
///
/// Every transaction builder in the app asks `filterReserved` before choosing inputs (the chat
/// builders, KaPosts, and `.kachat` through `KachatNamesService.fundingUtxos`), so a coin a
/// scheduled post depends on is never spent underneath it. The reservation lives as long as the
/// entry is `scheduled`; it's loaded for each wallet as the wallet loads
/// (`ContactsManager.setActiveWalletAddress`).
@MainActor
final class KaPostsScheduledStore: ObservableObject {
    static let shared = KaPostsScheduledStore()

    @Published private(set) var entries: [KaPostScheduledEntry] = []

    private let baseKey = "kachat_kaposts_scheduled"
    private var loadedWallet: String?
    /// Posts being handed to the indexer, submitted or cancelled right now. Whichever started
    /// first decides, so a cancel can't race a submit and a second pass can't submit again.
    private var inFlight: Set<String> = []
    /// Posts whose edit is being saved right now (audit 2026-12-01 M5): held from Save until the
    /// new version is scheduled or the edit gives up. Nothing submits, cancels or removes them
    /// meanwhile, and their row can't be tapped. Published so the row shows it.
    @Published private(set) var editing: Set<String> = []
    /// How long past its time a post is left to the indexer (it ticks once a minute, §5.10)
    /// before this phone sends it.
    private static let indexerGrace: TimeInterval = 150
    /// The reserved outpoints, readable from any thread (the transaction builders are not
    /// on the main actor).
    nonisolated private static let reservedLock = NSLock()
    nonisolated(unsafe) private static var reservedSnapshot: Set<String> = []

    private init() {
        reloadForCurrentWallet()
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.sendDueLocally() }
        }
    }

    private var scopedKey: String? {
        guard let address = WalletManager.shared.currentWallet?.publicAddress, !address.isEmpty else { return nil }
        return key(forWallet: address)
    }

    private func key(forWallet address: String) -> String {
        "\(baseKey)_\(address.replacingOccurrences(of: ":", with: "_"))"
    }

    /// The key `entries` belong to: the wallet they were loaded for, not whichever is current
    /// now, so a save after an account switch never files one account's posts under another's.
    private var loadedKey: String? {
        guard let loadedWallet, !loadedWallet.isEmpty else { return nil }
        return key(forWallet: loadedWallet)
    }

    /// True while the account `entries` were loaded for is still the current one. Checked after
    /// every network wait: an answer about the previous account must not land in the next.
    private func stillLoaded(_ wallet: String?) -> Bool {
        wallet != nil && wallet == loadedWallet
            && WalletManager.shared.currentWallet?.publicAddress == wallet
    }

    /// Delete Account: every scheduled post of this wallet on this device (their signed
    /// transactions and text), the cancels still owed to the indexer, and their reminders. Posts
    /// the indexer already holds are not cancelled there: that needs the account's key and the
    /// network, and the account is going.
    func removeAll(forWallet walletAddress: String) {
        guard !walletAddress.isEmpty else { return }
        let storeKey = self.key(forWallet: walletAddress)
        let defaults = UserDefaults.standard
        var reminderIds: [String] = []
        if let data = defaults.data(forKey: storeKey),
           let stored = SavedList.decodeEach(KaPostScheduledEntry.self, from: data)?.items {
            reminderIds = stored.map { Self.reminderId($0.id) }
        }
        if loadedWallet == walletAddress {
            reminderIds += entries.map { Self.reminderId($0.id) }
            entries = []
            unreadableEntries = []
            unreadableReserved = []
            publishReserved()
        }
        defaults.removeObject(forKey: storeKey)
        // and the copy set aside unreadable (audit 2026-12-10-5 L3)
        defaults.removeObject(forKey: storeKey + "_unreadable")
        defaults.removeObject(forKey: "\(storeKey)_pending_cancels")
        defaults.removeObject(forKey: "\(storeKey)_lost_cancels")
        if !reminderIds.isEmpty {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: reminderIds)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: reminderIds)
        }
    }

    func reloadForCurrentWallet() {
        let address = WalletManager.shared.currentWallet?.publicAddress
        guard let key = scopedKey else {
            entries = []
            unreadableEntries = []
            unreadableReserved = []
            loadedWallet = nil
            publishReserved()
            return
        }
        if loadedWallet == address, !entries.isEmpty { return }
        loadedWallet = address
        // One entry at a time: an entry this build can't read is kept and written back, and its
        // coins stay reserved; a blob that isn't a list is set aside, never written over (audit 2026-12-10-4 M1).
        if let data = UserDefaults.standard.data(forKey: key) {
            let saved = SavedList.read(KaPostScheduledEntry.self, from: data, key: key)
            entries = saved.items.sorted { $0.notBefore < $1.notBefore }
            unreadableEntries = saved.unreadable
        } else {
            entries = []
            unreadableEntries = []
        }
        unreadableReserved = Self.reservedOutpoints(inUnreadable: unreadableEntries)
        publishReserved()
        // Posts off (owner, 2026-12-01): an account signed in with Posts off has its scheduled
        // posts cancelled and deleted too.
        if !sendsScheduled, !entries.isEmpty {
            Task { await self.purgeForPostsOff() }
        } else if !AccountKind.isWhole, entries.contains(where: { $0.status == .scheduled }) {
            // nothing on a wallet-only or chat-only account's screens sends them, so the store does (audit 2026-12-21 M5)
            Task { await self.sendDueLocally() }
        }
    }

    /// Whether scheduled posts go out: with Posts on, and on a wallet-only or chat-only account, which has no Posts but whose
    /// words' scheduled posts still go out (audit 2026-12-21 M5: they stayed held, their coins reserved, for good).
    private var sendsScheduled: Bool { KaPostsFeature.isEnabled || !AccountKind.isWhole }

    private func persist() {
        guard let key = loadedKey else { return }
        // A settled post (sent, failed or cancelled) keeps no signed transaction (audit 2026-12-17-2).
        for index in entries.indices where entries[index].status != .scheduled && entries[index].transaction != nil {
            entries[index].transaction = nil
        }
        SavedList.save(entries, keeping: unreadableEntries, key: key)
        publishReserved()
    }

    /// Saved entries of the loaded wallet this build couldn't read, written back unchanged (audit 2026-12-10-4 M1).
    private var unreadableEntries: [Data] = []
    /// The coins those entries hold, kept out of other spends while they read as scheduled.
    private var unreadableReserved: Set<String> = []

    /// "txid:index" of every coin an unreadable entry still holds: its `spentOutpoints` while its
    /// status is scheduled (or missing), read from the raw JSON (audit 2026-12-10-4 M1).
    private static func reservedOutpoints(inUnreadable raw: [Data]) -> Set<String> {
        var out = Set<String>()
        for data in raw {
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            let status = object["status"] as? String
            guard status == nil || status == KaPostScheduledEntry.Status.scheduled.rawValue,
                  let outpoints = object["spentOutpoints"] as? [String] else { continue }
            out.formUnion(outpoints)
        }
        return out
    }

    private func publishReserved() {
        let reserved = Set(entries.filter { $0.status == .scheduled }.flatMap(\.spentOutpoints)).union(unreadableReserved)
        Self.reservedLock.lock()
        Self.reservedSnapshot = reserved
        Self.reservedLock.unlock()
    }

    // MARK: - Reservations

    /// The coins no other transaction may spend right now.
    nonisolated static func filterReserved(_ utxos: [UTXO]) -> [UTXO] {
        reservedLock.lock()
        let reserved = reservedSnapshot
        reservedLock.unlock()
        guard !reserved.isEmpty else { return utxos }
        return utxos.filter { !reserved.contains("\($0.outpoint.transactionId):\($0.outpoint.index)") }
    }

    func excludingReserved(_ utxos: [UTXO]) -> [UTXO] { Self.filterReserved(utxos) }

    // MARK: - Scheduling

    /// Records a signed post for `notBefore`, hands it to the indexer, and - when the indexer
    /// cannot be reached - keeps it for this phone to submit later, with a reminder.
    /// `previousIds`: an edit's earlier versions (`KaPostScheduledEntry.previousIds`). Nil, and
    /// nothing recorded, while Posts is off: nothing scheduled then (audit 2026-12-01 L13).
    func add(_ scheduled: KaPostsAPIClient.ScheduledTransaction, text: String, notBefore: Date, previousIds: [String]? = nil) async -> KaPostScheduledEntry? {
        guard KaPostsFeature.isEnabled else { return nil }
        // Saved under the account that signed it: load that account's list first if it isn't.
        if loadedWallet != WalletManager.shared.currentWallet?.publicAddress { reloadForCurrentWallet() }
        var entry = KaPostScheduledEntry(
            id: scheduled.txId, text: text, notBefore: notBefore, createdAt: Date(),
            spentOutpoints: scheduled.spentOutpoints, transaction: KaPostScheduledEntry.TransactionSnapshot(scheduled.transaction),
            onServer: false, status: .scheduled, error: nil, submittedAt: nil,
            previousIds: (previousIds?.isEmpty ?? true) ? nil : previousIds
        )
        entries.removeAll { $0.id == entry.id }
        entries.append(entry)
        entries.sort { $0.notBefore < $1.notBefore }
        persist()
        inFlight.insert(entry.id)
        defer { inFlight.remove(entry.id) }
        let wallet = loadedWallet
        let cancelsKey = pendingCancelsKey
        do {
            try await KaPostsAPIClient.shared.scheduleOnServer(scheduled, notBefore: notBefore)
            entry.onServer = true
            // Posts turned off while the indexer was asked: the purge may have missed this
            // one on the indexer, so its cancel is owed too (audit 2026-12-01 L13).
            if !KaPostsFeature.isEnabled {
                rememberCancel(entry.id, key: cancelsKey)
                Task { await self.flushPendingCancels() }
                return entry
            }
            guard stillLoaded(wallet) else { return entry }
            update(entry)
        } catch {
            AppLog.log("[KaPosts] Scheduling on the indexer failed, keeping it local: %@", error.localizedDescription)
            if KaPostsFeature.isEnabled { scheduleReminder(for: entry) }
        }
        return entry
    }

    /// Only for an entry still here: one that left while this was away stays gone.
    private func update(_ entry: KaPostScheduledEntry) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index] = entry
        entries.sort { $0.notBefore < $1.notBefore }
        persist()
    }

    /// Cancels a post that has not gone out: told to the indexer if it holds it, then dropped
    /// here and its coins released. Returns what to tell the person when it couldn't be, with
    /// the post still scheduled: an indexer that didn't answer will still send it.
    func cancel(_ entry: KaPostScheduledEntry) async -> String? {
        guard !inFlight.contains(entry.id) else {
            return AppLocalization.string("This post is on its way right now, so it can't be cancelled.")
        }
        guard !editing.contains(entry.id) else {
            return AppLocalization.string("This post's changes are being saved. Try again in a moment.")
        }
        // The account the post belongs to, captured before any wait: the cancel is signed by
        // the current account, so it must still be the one `entries` were loaded for.
        let wallet = loadedWallet
        guard stillLoaded(wallet) else {
            return KaPostsAPIClient.KaPostsAPIError.accountChanged.errorDescription
        }
        inFlight.insert(entry.id)
        defer { inFlight.remove(entry.id) }
        let current = entries.first { $0.id == entry.id } ?? entry
        // Filed under the account the post belongs to, whatever is current once the indexer answers.
        let cancelsKey = pendingCancelsKey
        let lostKey = lostCancelsKey
        if current.status == .scheduled {
            do {
                try await KaPostsAPIClient.shared.cancelScheduledOnServer(txId: entry.id)
            } catch let apiError as KaPostsAPIClient.KaPostsAPIError where apiError.isNotFound {
                // The indexer said it holds no such scheduled post. For one it held, that may
                // mean it just sent it: the node is asked, as an edit's cancel does (audit
                // 2026-12-17-2 M6). Any other answer (rate limit, bad signature, a 5xx with a
                // body) leaves it able to send the post, so it falls to the branch below.
                if current.onServer, let wallet {
                    switch await hasGoneOut(current, address: wallet) {
                    case .some(true):
                        if stillLoaded(wallet), let index = entries.firstIndex(where: { $0.id == entry.id }),
                           entries[index].status == .scheduled {
                            ChatService.shared.reserveOutpointKeys(entries[index].spentOutpoints)
                            entries[index].status = .submitted
                            entries[index].submittedAt = Date()
                            persist()
                            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.reminderId(entry.id)])
                        }
                        return AppLocalization.string("This post has already gone out, so it can't be cancelled.")
                    case .some(false):
                        break
                    case .none:
                        return AppLocalization.string("Couldn't check whether this post has gone out, so it wasn't changed. Try again in a moment.")
                    }
                }
            } catch {
                AppLog.log("[KaPosts] Cancelling a scheduled post failed: %@", error.localizedDescription)
                if current.onServer {
                    // The cancel may have landed with only its answer lost: asked once, and
                    // carried on when the indexer lists it cancelled (audit 2026-12-01-2 M5). If
                    // it did cancel it, the next look at the indexer marks it cancelled (the
                    // person asked for that; only an edit's lost cancel is rescheduled).
                    if await isCancelledOnServer(entry.id, wallet: wallet) != true {
                        return AppLocalization.string("Couldn't reach the server, so this post is still scheduled. Try again in a moment.")
                    }
                } else {
                    // Kept only here, but the indexer may have it anyway: a schedule whose answer
                    // was lost reached it all the same. Cancelled here now, and told to the indexer
                    // whenever it can be reached again, before the post's time if possible.
                    rememberCancel(entry.id, key: cancelsKey)
                }
            }
        }
        forgetLostCancel(entry.id, key: lostKey)
        // Dropped from the owning account's list, even when another account loaded during the
        // indexer call: removing from whatever `entries` held then left the post scheduled on
        // its account, and a phone-only one still went out (audit 2026-11-29).
        removeEntry(entry.id, forWallet: wallet)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.reminderId(entry.id)])
        return nil
    }

    /// Removes one entry from `wallet`'s list: the loaded one in memory, another one on disk.
    private func removeEntry(_ id: String, forWallet wallet: String?) {
        guard let wallet, !wallet.isEmpty else { return }
        if wallet == loadedWallet {
            entries.removeAll { $0.id == id }
            persist()
            return
        }
        let storeKey = key(forWallet: wallet)
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: storeKey),
              let saved = SavedList.decodeEach(KaPostScheduledEntry.self, from: data) else { return }
        var stored = saved.items
        let before = stored.count
        stored.removeAll { $0.id == id }
        // unreadable entries are written back as they were (audit 2026-12-10-4 M1)
        guard stored.count != before, let encoded = SavedList.encodeEach(stored, keeping: saved.unreadable) else { return }
        defaults.set(encoded, forKey: storeKey)
    }

    // MARK: - Cancels still owed to the indexer

    private var pendingCancelsKey: String? { loadedKey.map { "\($0)_pending_cancels" } }

    private func rememberCancel(_ txId: String, key: String?) {
        guard let key else { return }
        var ids = UserDefaults.standard.stringArray(forKey: key) ?? []
        if !ids.contains(txId) { ids.append(txId) }
        UserDefaults.standard.set(ids, forKey: key)
    }

    /// Tells the indexer about cancels it missed. An id leaves the list once the indexer has
    /// cancelled it or said it doesn't hold it; any other answer keeps it for next time.
    private func flushPendingCancels() async {
        guard let key = pendingCancelsKey,
              let ids = UserDefaults.standard.stringArray(forKey: key), !ids.isEmpty else { return }
        let wallet = loadedWallet
        var answered: Set<String> = []
        for id in ids {
            // The cancel is signed by the current account: after a switch, the rest wait for
            // their own account to come back.
            guard stillLoaded(wallet) else { break }
            do {
                try await KaPostsAPIClient.shared.cancelScheduledOnServer(txId: id)
                answered.insert(id)
            } catch let apiError as KaPostsAPIClient.KaPostsAPIError where apiError.isNotFound {
                // Answered: it doesn't hold it.
                answered.insert(id)
            } catch {
                // Kept for next time.
            }
        }
        // Read again before writing: a cancel recorded during the waits stays owed (audit
        // 2026-12-01-2 L11). Not written back when Delete Account removed the list meanwhile.
        guard !answered.isEmpty, let current = UserDefaults.standard.stringArray(forKey: key) else { return }
        UserDefaults.standard.set(current.filter { !answered.contains($0) }, forKey: key)
    }

    // MARK: - Cancels whose answer was lost (audit 2026-12-01-2 M5)

    /// Posts the indexer held whose cancel got no answer, while the person was told they're
    /// still scheduled. If the indexer turns out to have cancelled one after all,
    /// `pullServerOutcomes` signs it again and reschedules it: it's meant to go out.
    private var lostCancelsKey: String? { loadedKey.map { "\($0)_lost_cancels" } }

    private func rememberLostCancel(_ txId: String, key: String?) {
        guard let key else { return }
        var ids = UserDefaults.standard.stringArray(forKey: key) ?? []
        if !ids.contains(txId) { ids.append(txId) }
        UserDefaults.standard.set(ids, forKey: key)
    }

    private func forgetLostCancel(_ txId: String, key: String?) {
        guard let key, var ids = UserDefaults.standard.stringArray(forKey: key), ids.contains(txId) else { return }
        ids.removeAll { $0 == txId }
        UserDefaults.standard.set(ids, forKey: key)
    }

    /// Whether the indexer lists `txId` as cancelled: true or false from its answer, nil when it
    /// couldn't be asked as `wallet`.
    private func isCancelledOnServer(_ txId: String, wallet: String?) async -> Bool? {
        guard stillLoaded(wallet),
              let remote = try? await KaPostsAPIClient.shared.fetchScheduledPosts(),
              stillLoaded(wallet) else { return nil }
        return remote.first { $0.txId == txId }?.status == KaPostScheduledEntry.Status.cancelled.rawValue
    }

    /// Signs a post the indexer cancelled after a lost answer again, on the same coins with an
    /// id no version had, and schedules it as it was: the person was told it's still going out.
    private func rescheduleAfterLostCancel(_ id: String, wallet: String) async {
        guard KaPostsFeature.isEnabled, stillLoaded(wallet),
              let entry = entries.first(where: { $0.id == id }), entry.status == .scheduled,
              !inFlight.contains(id), !editing.contains(id) else { return }
        let lostKey = lostCancelsKey
        inFlight.insert(id)
        defer { inFlight.remove(id) }
        do {
            let mentions = await KaPostsView.mentionedPubkeys(in: entry.text)
            let built = try await KaPostsAPIClient.shared.buildScheduledPost(
                text: entry.text, mentionedPubkeys: mentions, expectedOwner: wallet,
                reusing: entry.spentOutpoints, avoidingIds: entry.allIds
            )
            guard KaPostsFeature.isEnabled, stillLoaded(wallet),
                  entries.contains(where: { $0.id == id && $0.status == .scheduled }) else { return }
            entries.removeAll { $0.id == id }
            persist()
            forgetLostCancel(id, key: lostKey)
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.reminderId(id)])
            AppLog.log("[KaPosts] Rescheduling a post the indexer cancelled after a lost answer: %@", String(id.prefix(12)))
            if await add(built, text: entry.text, notBefore: entry.notBefore, previousIds: (entry.previousIds ?? []) + [entry.id]) == nil {
                // Posts went off meanwhile: the words go to Drafts, as the purge's do.
                KaPostsDraftStore.shared.saveRescued(text: entry.text, forWallet: wallet)
            }
        } catch KaPostsAPIClient.KaPostsAPIError.scheduledAlreadySent {
            // A version is in a mempool or on chain: nothing to reschedule.
            guard stillLoaded(wallet), let index = entries.firstIndex(where: { $0.id == id }) else { return }
            entries[index].status = .cancelled
            entries[index].error = AppLocalization.string("This post was cancelled on the server, so it won't go out.")
            persist()
            forgetLostCancel(id, key: lostKey)
        } catch {
            // Tried again on the next look at the indexer.
            AppLog.log("[KaPosts] Rescheduling after a lost cancel failed: %@", error.localizedDescription)
        }
    }

    func remove(_ entry: KaPostScheduledEntry) {
        // Not one being submitted or edited right now (audit 2026-12-01 M5).
        guard !inFlight.contains(entry.id), !editing.contains(entry.id) else { return }
        entries.removeAll { $0.id == entry.id }
        persist()
    }

    // MARK: - Editing (audit 2026-12-01 M5)

    /// Holds `id` busy for a whole edit. False when it's being submitted, cancelled or edited.
    func beginEditing(_ id: String) -> Bool {
        guard !inFlight.contains(id), !editing.contains(id) else { return false }
        editing.insert(id)
        return true
    }

    func endEditing(_ id: String) {
        editing.remove(id)
    }

    enum EditCancelOutcome {
        /// The original is cancelled and gone from the list: this is it, as it was.
        case cancelled(KaPostScheduledEntry)
        /// Not cancelled, the original as it was (or already sent): what to tell the person.
        case refused(String)
    }

    /// The cancel step of an edit, for an id held with `beginEditing`. The original is read
    /// afresh and the margin checked again right before the indexer is asked, since the new
    /// version took a while to build. For an original the indexer held, NOT_FOUND may mean it
    /// just sent it: the node is asked, and if any of its coins are gone (or it's in the
    /// mempool) the edit stops there.
    func cancelForEdit(_ id: String, margin: TimeInterval) async -> EditCancelOutcome {
        let wallet = loadedWallet
        guard stillLoaded(wallet), let wallet else {
            return .refused(KaPostsAPIClient.KaPostsAPIError.accountChanged.errorDescription ?? "")
        }
        guard let current = entries.first(where: { $0.id == id }) else {
            return .refused(AppLocalization.string("This post changed while you were editing it, so your changes weren't saved."))
        }
        guard current.status == .scheduled else {
            return .refused(current.status == .submitted
                ? AppLocalization.string("This post has already gone out, so it can't be edited.")
                : AppLocalization.string("This post changed while you were editing it, so your changes weren't saved."))
        }
        // On the indexer's clock when it runs ahead of the phone's (audit 2026-12-01-2 L15).
        guard current.notBefore.timeIntervalSince(KaPostsAPIClient.shared.indexerAwareNow()) > margin else {
            return .refused(AppLocalization.string("This post is about to go out, so it can't be edited."))
        }
        let cancelsKey = pendingCancelsKey
        let lostKey = lostCancelsKey
        if let cancelsKey, UserDefaults.standard.stringArray(forKey: cancelsKey)?.contains(id) == true {
            return .refused(AppLocalization.string("This post changed while you were editing it, so your changes weren't saved."))
        }
        inFlight.insert(id)
        defer { inFlight.remove(id) }
        do {
            try await KaPostsAPIClient.shared.cancelScheduledOnServer(txId: id)
        } catch let apiError as KaPostsAPIClient.KaPostsAPIError where apiError.isNotFound {
            if current.onServer {
                // The indexer held it and now doesn't: maybe it just sent it.
                switch await hasGoneOut(current, address: wallet) {
                case .some(true):
                    if stillLoaded(wallet), let index = entries.firstIndex(where: { $0.id == id }),
                       entries[index].status == .scheduled {
                        ChatService.shared.reserveOutpointKeys(entries[index].spentOutpoints)
                        entries[index].status = .submitted
                        entries[index].submittedAt = Date()
                        persist()
                    }
                    return .refused(AppLocalization.string("This post has already gone out, so it can't be edited."))
                case .some(false):
                    break
                case .none:
                    return .refused(AppLocalization.string("Couldn't check whether this post has gone out, so it wasn't changed. Try again in a moment."))
                }
            }
        } catch {
            AppLog.log("[KaPosts] Cancelling a scheduled post for an edit failed: %@", error.localizedDescription)
            if current.onServer {
                // The cancel may have landed with only its answer lost: the indexer is asked once,
                // and the edit carries on when it lists the original cancelled. Otherwise the
                // original stays, and if the indexer did cancel it, `pullServerOutcomes`
                // reschedules it (audit 2026-12-01-2 M5).
                if await isCancelledOnServer(id, wallet: wallet) != true {
                    rememberLostCancel(id, key: lostKey)
                    return .refused(AppLocalization.string("Couldn't reach the server, so this post is still scheduled. Try again in a moment."))
                }
            } else {
                // Only here, but the indexer may have it anyway (a lost answer): told again later,
                // as `cancel` does. The new version spends the same coins, so only one can go out.
                rememberCancel(id, key: cancelsKey)
            }
        }
        forgetLostCancel(id, key: lostKey)
        removeEntry(id, forWallet: wallet)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.reminderId(id)])
        return .cancelled(current)
    }

    /// Whether `entry`'s transaction (this version or an earlier one: they spend the same coins)
    /// has left: in a node's mempool, or on chain. False only when every coin it spends is still
    /// on the address. Nil when that can't be settled: the node couldn't be asked, or a coin is
    /// missing but no version is found in the mempool or on chain. A coin missing from one read
    /// alone (a lagging node) used to count as gone out, so the edit was refused, the post marked
    /// submitted, and it never posted (audit 2026-12-01-3 P4).
    private func hasGoneOut(_ entry: KaPostScheduledEntry, address: String) async -> Bool? {
        let ids = entry.allIds
        for id in ids {
            if await NodePoolService.shared.getMempoolEntry(txId: id) != nil { return true }
        }
        guard let utxos = try? await NodePoolService.shared.getUtxosByAddresses([address]) else { return nil }
        let unspent = Set(utxos.map { "\($0.outpoint.transactionId):\($0.outpoint.index)" })
        if entry.spentOutpoints.allSatisfy({ unspent.contains($0) }) { return false }
        // A coin is missing: only a version seen in the mempool or on chain says it went out.
        for id in ids {
            if await NodePoolService.shared.getMempoolEntry(txId: id) != nil { return true }
            if await KaPostChainReader.fetch(txId: id) != nil { return true }
        }
        return nil
    }

    // MARK: - Posts off (owner, 2026-12-01; audit 2026-12-01 L13)

    /// Posts turned off: every scheduled post of the loaded account is cancelled and deleted.
    /// Each still scheduled becomes an owed cancel and the list is emptied at once, so this phone
    /// never sends one; its coins and reminder go with it. The owed cancels then go to the
    /// indexer (the one last call); any that fail stay owed, and owed cancels are the only Posts
    /// indexer calls made while Posts is off (`sendDueLocally`, `refreshFromServer`).
    func purgeForPostsOff() async {
        // a wallet-only or chat-only account has no Posts, but what its words scheduled with All Features still goes out
        guard AccountKind.isWhole else { return }
        guard let wallet = loadedWallet, stillLoaded(wallet) else { return }
        if !entries.isEmpty {
            let cancelsKey = pendingCancelsKey
            let ids = entries.map(\.id)
            for entry in entries where entry.status == .scheduled {
                rememberCancel(entry.id, key: cancelsKey)
                // The words are kept in the account's Drafts (audit 2026-12-01-2 M6, D4: an
                // edit's new version still being scheduled is in `entries` too).
                KaPostsDraftStore.shared.saveRescued(text: entry.text, forWallet: wallet)
            }
            if let lostKey = lostCancelsKey { UserDefaults.standard.removeObject(forKey: lostKey) }
            entries = []
            persist()
            let reminderIds = ids.map { Self.reminderId($0) }
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: reminderIds)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: reminderIds)
        }
        await flushPendingCancels()
    }

    /// Submits, from this phone, every post whose time has come and that the indexer isn't going
    /// to send, and retries handing still-local future ones to the indexer.
    func sendDueLocally() async {
        // Posts off: nothing is sent or scheduled, only owed cancels told (audit 2026-12-01 L13).
        guard sendsScheduled else {
            await purgeForPostsOff()
            return
        }
        // What the indexer did with posts past their time comes first; with no answer from it,
        // the phone sends them.
        let wallet = loadedWallet
        await flushPendingCancels()
        guard stillLoaded(wallet) else { return }
        let now = Date()
        // Also while an edit's cancel got no answer: if the indexer did cancel it, it's
        // rescheduled before its time (audit 2026-12-01-2 M5).
        let lostCancels = lostCancelsKey.flatMap { UserDefaults.standard.stringArray(forKey: $0) } ?? []
        if entries.contains(where: { $0.onServer && $0.status == .scheduled && ($0.notBefore <= now || lostCancels.contains($0.id)) }) {
            await pullServerOutcomes()
        }
        guard stillLoaded(wallet) else { return }
        await submitDue()
    }

    private func submitDue() async {
        let now = Date()
        let wallet = loadedWallet
        for id in entries.map(\.id) {
            // An earlier turn may have waited on the network while the account changed.
            guard stillLoaded(wallet) else { return }
            // Read afresh: an earlier turn of this loop may have waited on the network.
            guard let entry = entries.first(where: { $0.id == id }), entry.status == .scheduled,
                  !inFlight.contains(id), !editing.contains(id) else { continue }
            // Turned off during an earlier turn's wait: nothing more goes out (audit L13).
            guard sendsScheduled else { return }
            // Cancelled by the person, with the indexer not told yet: never sent from here
            // (audit 2026-11-29). Read each turn, since a cancel can land during a wait.
            if let cancelsKey = pendingCancelsKey,
               UserDefaults.standard.stringArray(forKey: cancelsKey)?.contains(id) == true { continue }
            // The indexer's to send until it has had its tick. After that an indexer that's
            // down would strand the post, so the phone sends the same signed transaction.
            if entry.onServer, entry.notBefore.addingTimeInterval(Self.indexerGrace) > now { continue }
            // A scheduled post always has its signed transaction (it's dropped only once settled).
            guard let signed = entry.transaction?.transaction else { continue }
            inFlight.insert(id)
            defer { inFlight.remove(id) }
            if entry.notBefore <= now {
                var updated = entry
                do {
                    let txId = try await KaPostsAPIClient.shared.submitScheduledLocally(signed)
                    updated.status = .submitted
                    updated.submittedAt = Date()
                    AppLog.log("[KaPosts] Scheduled post submitted from the phone: %@", String(txId.prefix(12)))
                } catch let rejection as NodePoolService.NodeRejectedTransactionError {
                    // Rejected because it is already on chain (the indexer sent it after all,
                    // and its answer never reached the phone): that's a post that went out.
                    // Just sent, it's in a mempool or a coin of its is gone before the chain can show it (audit 2026-12-28:
                    // marked Failed): not known yet, so it's looked at again, for an hour.
                    var goneOut = await hasGoneOut(entry, address: wallet ?? "")
                    if goneOut != true, await KaPostChainReader.fetch(txId: entry.id) != nil { goneOut = true }
                    if goneOut == nil, now.timeIntervalSince(entry.notBefore) < 3_600 { continue }
                    if goneOut == true {
                        updated.status = .submitted
                        updated.submittedAt = Date()
                    } else {
                        updated.status = .failed
                        updated.error = rejection.localizedDescription
                        AppLog.log("[KaPosts] Scheduled post rejected: %@", rejection.localizedDescription)
                    }
                } catch {
                    // Offline, still connecting, or no answer: it stays scheduled, its coins
                    // held, and goes again next time. The same signed transaction can't pay twice.
                    AppLog.log("[KaPosts] Scheduled post not sent yet: %@", error.localizedDescription)
                    continue
                }
                guard stillLoaded(wallet) else { return }
                update(updated)
                UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.reminderId(entry.id)])
            } else {
                // Still in the future and still only here: try the indexer again.
                let scheduled = KaPostsAPIClient.ScheduledTransaction(
                    txId: entry.id, payload: "", spentOutpoints: entry.spentOutpoints,
                    restJSON: KaPostsAPIClient.restJSON(for: signed),
                    transaction: signed
                )
                if (try? await KaPostsAPIClient.shared.scheduleOnServer(scheduled, notBefore: entry.notBefore)) != nil {
                    guard stillLoaded(wallet) else { return }
                    var updated = entry
                    updated.onServer = true
                    update(updated)
                    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.reminderId(entry.id)])
                }
            }
        }
    }

    /// The indexer's view of this wallet's scheduled posts, then whatever is left for the phone.
    func refreshFromServer() async {
        guard sendsScheduled else {
            await purgeForPostsOff()
            return
        }
        let wallet = loadedWallet
        await flushPendingCancels()
        guard stillLoaded(wallet) else { return }
        await pullServerOutcomes()
        guard stillLoaded(wallet) else { return }
        await submitDue()
    }

    /// Submitted and failed outcomes land here. A post past its time that the indexer no longer
    /// knows turns local, so `submitDue` settles it: on chain, or rejected and its coins freed.
    private func pullServerOutcomes() async {
        // Only posts the server holds have anything to learn from it.
        guard sendsScheduled, entries.contains(where: { $0.onServer }) else { return }
        let wallet = loadedWallet
        guard let remote = try? await KaPostsAPIClient.shared.fetchScheduledPosts() else { return }
        // The answer is the account that asked's: after a switch, `entries` are another's, and
        // a post missing from this answer would wrongly turn local there.
        guard stillLoaded(wallet) else { return }
        let byId = Dictionary(remote.map { ($0.txId, $0) }, uniquingKeysWith: { a, _ in a })
        let now = Date()
        var changed = false
        let lost = Set(lostCancelsKey.flatMap { UserDefaults.standard.stringArray(forKey: $0) } ?? [])
        let owed = Set(pendingCancelsKey.flatMap { UserDefaults.standard.stringArray(forKey: $0) } ?? [])
        var toReschedule: [String] = []
        for index in entries.indices where entries[index].onServer && !inFlight.contains(entries[index].id)
            && !editing.contains(entries[index].id) {
            guard let server = byId[entries[index].id] else {
                if entries[index].status == .scheduled, entries[index].notBefore <= now {
                    entries[index].onServer = false
                    changed = true
                }
                continue
            }
            let status = KaPostScheduledEntry.Status(rawValue: server.status) ?? entries[index].status
            // Cancelled on the indexer while this phone still holds it as scheduled (audit
            // 2026-12-01-2 M5). After a cancel whose answer was lost, the person was told it's
            // still scheduled: it's signed again and rescheduled. Any other (another device
            // holding the same words, say) is marked, and the row says so.
            if status == .cancelled, entries[index].status == .scheduled, !owed.contains(entries[index].id) {
                if lost.contains(entries[index].id) {
                    toReschedule.append(entries[index].id)
                    continue
                }
                entries[index].status = .cancelled
                entries[index].error = AppLocalization.string("This post was cancelled on the server, so it won't go out.")
                changed = true
                continue
            }
            if status != entries[index].status || server.error != entries[index].error {
                // Sent by the indexer: the scheduled store stops holding its coins now, but the
                // node lists them until the spend is in a block, so the send queue holds them on.
                if status == .submitted, entries[index].status == .scheduled {
                    ChatService.shared.reserveOutpointKeys(entries[index].spentOutpoints)
                }
                entries[index].status = status
                entries[index].error = server.error
                entries[index].submittedAt = server.submittedAt.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
                changed = true
            }
        }
        if changed { persist() }
        if let wallet {
            for id in toReschedule {
                guard stillLoaded(wallet) else { return }
                await rescheduleAfterLostCancel(id, wallet: wallet)
            }
        }
    }

    // MARK: - Reminder (local fallback only)

    private static func reminderId(_ txId: String) -> String { "kaposts-scheduled-\(txId)" }

    /// A local notification at the scheduled time for a post only this phone holds: opening
    /// the app is what sends it.
    private func scheduleReminder(for entry: KaPostScheduledEntry) {
        let content = UNMutableNotificationContent()
        content.title = AppLocalization.string("Scheduled post")
        content.body = AppLocalization.string("Your post is ready to go out. Open K to send it.")
        content.sound = .default
        content.threadIdentifier = "kaposts-scheduled"
        let seconds = max(1, entry.notBefore.timeIntervalSinceNow)
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
        let request = UNNotificationRequest(identifier: Self.reminderId(entry.id), content: NotificationPrivacy.inApp(content), trigger: trigger)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { AppLog.log("[KaPosts] Scheduled-post reminder failed: %@", error.localizedDescription) }
        }
    }
}
