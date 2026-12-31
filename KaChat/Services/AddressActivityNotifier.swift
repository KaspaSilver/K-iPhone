import Foundation
import UIKit
@preconcurrency import UserNotifications

/// Own-address receive notifications: alerts the user when any of the wallet's NON-chatting
/// addresses - spending-chain addresses (Manage Addresses), and Cold Storage accounts' addresses
/// where that account's Receive Notifications are on - receives Kaspa from an external source. These are wallet events, never chat:
/// no conversation is created, no bubble appears - just a local notification, plus a
/// persisted per-address balance baseline update so the catch-up path and the open
/// Manage Addresses screen stay in sync.
///
/// Self-send filtering is the critical part - change from own payments, consolidations,
/// KNS inscription change and pool payments between own addresses
/// must NOT notify. Two layers:
///   1. Fast path: the same `utxosChanged` batch carries `removed` entries for every watched
///      address the tx spends FROM - any own address there means we funded the tx ourselves.
///      Because ALL own addresses (chatting + spending + cold + reserved pool) are in the
///      watched set, virtually every self-send is caught here without a network call.
///   2. REST resolve (the classifier's own endpoint, `resolve_previous_outpoints=light`):
///      fetch the tx and check whether ANY input address is one of ours.
/// Notifications are deduped per txId (persisted, capped) and multiple outputs of one tx to
/// our addresses notify once with the summed amount.
///
/// Catch-up (app foregrounded after being away) diffs live balances against the persisted
/// baseline; increases are attributed via each address's recent transactions with the same
/// inputs-not-ours filter, falling back to a neutral "Balance increased" notification when
/// resolution fails. First run just seeds the baseline silently so enabling the feature (or
/// importing a wallet) never blasts notifications for historical funds.
///
/// Gated by Settings > Notifications > "Address Activity" (default ON) plus the master
/// notification mode. The gates decide only what is announced: baselines, handled marks and the
/// chatting floor follow every own address whatever they say, so turning a switch back on never
/// announces what came while it was off (audit 2026-11-24 notifications).
///
/// Addresses currently reserved-and-offered as fresh payment-pool receive addresses are
/// excluded from notification (payments to those DO create chat bubbles via the
/// payment_notice envelope - notifying here too would double up), but still count as "ours"
/// for the self-send input check.
@MainActor
final class AddressActivityNotifier: ObservableObject {
    static let shared = AddressActivityNotifier()
    private init() {
        // A subscription restored after a failover: what arrived meanwhile is found by the
        // balance diff (debounced), never by replaying the UTXO set as new (IOS-070).
        NotificationCenter.default.addObserver(forName: .rpcSubscriptionsRestored, object: nil, queue: .main) { _ in
            Task { @MainActor in await AddressActivityNotifier.shared.runCatchUpIfNeeded() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in AddressActivityNotifier.shared.activeSince = Date() }
        }
        // the debounced handled list is written before iOS may end the app
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AddressActivityNotifier.shared.flushHandledSave() }
        }
    }

    /// When the app last became active (or this notifier started, on a cold launch). A receive in
    /// a block before it came while K was away: for an address the push service watches, its
    /// `address_activity` push was the notice, and the catch-up only lists it in the bell
    /// ("In the background and when closed, pushes alone"). The push has no mutable-content, so
    /// the extension never records it, and once it's swiped away nothing on the phone remembers
    /// it (audit 2026-11-24 notifications).
    private var activeSince = Date()

    static let notificationThreadIdentifier = "address-activity"

    // MARK: - Cached own-address sets

    private var cachedWalletAddress: String?
    private var cachedNetworkKey: String = ""
    private var cachedSpendingMaxIndex: Int = -1
    private var spendingAddressSet: Set<String> = []

    /// Cold Storage (watch-only kpub accounts, `ColdStorageManager`). Every derived address of
    /// every account counts as ours for the self-send check; those of accounts with Receive
    /// Notifications on (`ColdStorageAccount.notifyOnReceive`) are watched and notify, whatever
    /// the spending switch says (audit 2026-11-21 #5). Derived off the main thread
    /// (`ColdStorageAddressCache`), so the sets fill in a moment after the accounts change.
    private var coldFingerprint = ""
    private var coldOwnSet: Set<String> = []
    /// Which multisig wallet each of its addresses belongs to.
    private var multisigWalletOf: [String: UUID] = [:]
    private var coldNotifySet: Set<String> = []
    private var coldDeriveTask: Task<Void, Never>?
    /// Each account's Receive Notifications as last seen, to tell a switch turned on from an
    /// account loading. Turned on, its addresses' baselines are taken as they stand: they aren't
    /// in the UTXO subscription while off, so a receive since the last catch-up would otherwise be
    /// announced late (audit 2026-11-24 notifications).
    private var coldNotifyFlags: [UUID: Bool] = [:]
    /// Accounts switched on whose addresses aren't absorbed yet (kept across a cancelled derive).
    private var coldAbsorbPending: Set<UUID> = []

    /// Receive notifications for the wallet's spending addresses (Manage Addresses), per
    /// wallet - Default on.
    @Published var spendingReceiveNotificationsEnabled: Bool = true {
        didSet {
            guard let wallet = WalletManager.shared.currentWallet?.publicAddress else { return }
            UserDefaults.standard.set(spendingReceiveNotificationsEnabled, forKey: Self.spendingNotifyKey(wallet: wallet))
            if oldValue != spendingReceiveNotificationsEnabled { Self.pushAddressesMayHaveChanged() }
        }
    }
    private var spendingNotifyLoadedForWallet: String?
    private static func spendingNotifyKey(wallet: String) -> String {
        "kachat_spending_receive_notify_\(wallet.replacingOccurrences(of: ":", with: "_"))"
    }

    /// Loads the spending switch for the current wallet - call when a screen that shows it appears.
    func reloadSpendingSwitchForCurrentWallet() {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress else { return }
        guard spendingNotifyLoadedForWallet != wallet else { return }
        spendingNotifyLoadedForWallet = wallet
        let stored = UserDefaults.standard.object(forKey: Self.spendingNotifyKey(wallet: wallet)) as? Bool
        spendingReceiveNotificationsEnabled = stored ?? true
    }

    // MARK: - Per-address switch

    /// Addresses whose Received notification is off (owner, 2026-11-28: Manage Addresses' ⋮ turns
    /// one address off or on), per wallet, lowercased. Off keeps the address out of the bell too
    /// (owner, 2026-12-01: `listsInBell`), not only the ping. Kept out of the push registration too.
    /// Not `@Published`: loading it for a new account happens while a card draws, and publishing
    /// there is a change during a view update (audit 2026-11-28 L9). A switch publishes itself.
    private(set) var mutedAddresses: Set<String> = []
    private var mutedLoadedForWallet: String?
    private static func mutedKey(wallet: String) -> String {
        "kachat_receive_notify_muted_\(wallet.replacingOccurrences(of: ":", with: "_"))"
    }

    private func loadMutedIfNeeded() {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress,
              mutedLoadedForWallet != wallet else { return }
        mutedLoadedForWallet = wallet
        let stored = UserDefaults.standard.stringArray(forKey: Self.mutedKey(wallet: wallet)) ?? []
        mutedAddresses = Set(stored)
    }

    /// Whether this address's own switch is on (whatever the app-wide switches say).
    func isAddressSwitchOn(_ address: String) -> Bool {
        loadMutedIfNeeded()
        return !mutedAddresses.contains(address.lowercased())
    }

    func setAddressSwitch(_ on: Bool, for address: String) {
        loadMutedIfNeeded()
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress else { return }
        var set = mutedAddresses
        if on { set.remove(address.lowercased()) } else { set.insert(address.lowercased()) }
        guard set != mutedAddresses else { return }
        objectWillChange.send()
        mutedAddresses = set
        UserDefaults.standard.set(Array(set).sorted(), forKey: Self.mutedKey(wallet: wallet))
        Self.pushAddressesMayHaveChanged()
    }

    /// Whether a receive on this address goes in the bell at all (owner, 2026-12-01: "If you have
    /// notifications off for an address it should stay out entirely of the bell"): its own switch,
    /// and for a Cold Storage address its account's Alerts. The app-wide switches (notifications,
    /// Address Activity, the spending switch) still only decide the ping. What's left out is still
    /// marked handled and folded into the baseline, so switching back on never files it late.
    func listsInBell(_ address: String) -> Bool {
        guard isAddressSwitchOn(address) else { return false }
        if coldOwnSet.contains(address), !coldNotifySet.contains(address), !spendingAddressSet.contains(address),
           address != WalletManager.shared.currentWallet?.publicAddress {
            return false
        }
        return true
    }

    /// Whether a receive on this address rings right now: notifications and Address Activity on,
    /// the spending switch for a spending address, and the address's own switch. Drawn as the bell
    /// tag on Manage Addresses' cards.
    func ringsOnReceive(_ address: String, isChatting: Bool) -> Bool {
        guard featureEnabled, isAddressSwitchOn(address) else { return false }
        // a wallet-only account's Main Address follows the spending switch (see `notifiableAddressSet`)
        return (isChatting && !WalletOnly.isOn) || spendingReceiveNotificationsEnabled
    }

    private func withoutMuted(_ set: Set<String>) -> Set<String> {
        loadMutedIfNeeded()
        guard !mutedAddresses.isEmpty else { return set }
        return set.filter { !mutedAddresses.contains($0.lowercased()) }
    }

    // MARK: - Per-tx dedupe / in-flight tracking

    /// TxIds already handled (notified OR deliberately suppressed as self-sends) - persisted
    /// per wallet so reopening the app can't re-notify what the live path already covered.
    private var handledTxIds: Set<String> = []
    private var handledTxIdOrder: [String] = []
    private var handledLoadedForWallet: String?
    private static let handledTxIdCap = 500
    /// The wallet whose handled list has marks not written yet, and the debounced write (B7).
    private var handledDirtyWallet: String?
    private var handledSaveTask: Task<Void, Never>?

    private var inFlightTxIds: Set<String> = []
    private var lastCatchUpAt: Date?
    private var lastCatchUpWallet: String?

    // MARK: - Public surface

    /// A chat-only account's words can own other addresses and Cold Storage from another kind of account: not shown there, so
    /// nothing is said about them. They still count as its own (`ownInputAddressSet`).
    private var othersAreQuiet: Bool { ChatOnly.isOn }

    /// Every address this feature wants in the UTXO subscription watched set: all revealed
    /// spending-chain addresses (0...max index). Derivation results are cached and only recomputed when the wallet,
    /// the spending max index or the network changes - the first
    /// spending derivation per wallet does one seed decrypt + PBKDF2, same cost Manage
    /// Addresses already pays on open.
    func watchedOwnAddresses() -> Set<String> {
        refreshCaches()
        // a chat-only account shows none of its words' other addresses, so it watches none (`othersAreQuiet`)
        return othersAreQuiet ? [] : spendingAddressSet.union(coldNotifySet)
    }

    /// Cold Storage's accounts changed (added, removed, renamed, a switch flipped, more addresses,
    /// another wallet): the cold sets are worked out again, and the watched set follows.
    /// Only the cold part, and only once `refreshCaches` has run for this wallet: called while an
    /// account loads, a full refresh could cache its spending set before its keys are ready.
    func coldStorageAccountsChanged() {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress,
              cachedWalletAddress == wallet else { return }
        refreshColdCaches(wallet: wallet, network: AppSettings.load().networkType, walletChanged: false)
    }

    /// UserInfo key carrying the involved own addresses on a `.ownAddressUtxoActivity` post.
    static let utxoActivityAddressesKey = "addresses"

    /// Always-post internal event, deliberately separate from the user-notification decision:
    /// posts `.ownAddressUtxoActivity` (with the involved own addresses) whenever a UTXO batch
    /// touches any watched spending/cold address - including SELF-SEND change, which the
    /// notification paths suppress. `handleLiveUtxoAdditions`' fast path handles self-sends
    /// with no `.ownAddressActivity` post at all, and the whole notifier is gated by the
    /// Address Activity notification setting - so UI that must track its own change landing
    /// (the payment composer's Available pill, the address list screens) listens to THIS
    /// event instead. Not gated by `featureEnabled`.
    func postUtxoActivityEvent(
        parsed: ParsedUtxosChangedNotification,
        removedByTxId: [String: Set<String>]
    ) {
        let watched = watchedOwnAddresses()
        guard !watched.isEmpty else { return }
        var involved: Set<String> = []
        for entry in parsed.added {
            if let address = entry.address, watched.contains(address) {
                involved.insert(address)
            }
        }
        for removed in removedByTxId.values {
            involved.formUnion(removed.intersection(watched))
        }
        guard !involved.isEmpty else { return }
        NotificationCenter.default.post(
            name: .ownAddressUtxoActivity,
            object: nil,
            userInfo: [Self.utxoActivityAddressesKey: Array(involved)]
        )
    }

    /// Live path, called from the UTXO classifier with the whole parsed batch. Collects
    /// outputs landing on own non-chatting addresses, dedupes per txId, applies the
    /// removed-set fast path, and schedules REST input resolution for the rest.
    func handleLiveUtxoAdditions(
        parsed: ParsedUtxosChangedNotification,
        removedByTxId: [String: Set<String>]
    ) {
        guard let wallet = WalletManager.shared.currentWallet else { return }
        refreshCaches()
        ensureHandledTxIdsLoaded(wallet: wallet.publicAddress)

        // Every own address is followed whatever the switches say (master, Address Activity, the
        // spending switch, a Cold Storage account's): a receive while one is off is marked handled
        // and folded into the baseline, just not announced. Following only the notifying ones
        // left their baselines behind, and switching back on announced everything that came
        // meanwhile in one burst (audit 2026-11-24 notifications).
        let ownAll = ownInputAddressSet(walletAddress: wallet.publicAddress)
        let notifiable = featureEnabled ? notifiableAddressSet(walletAddress: wallet.publicAddress) : []

        // Group outputs to our own addresses per tx so one tx paying several of our
        // addresses notifies once with the summed amount. Coinbase entries are skipped to
        // mirror the classifier (a miner pointed at a spending address would otherwise get
        // a notification per block; catch-up still reflects the balance growth).
        var hitsByTx: [String: [(address: String, amount: UInt64)]] = [:]
        for entry in parsed.added {
            guard let address = entry.address, ownAll.contains(address) else { continue }
            // Kaspa landed: the address is used from now on, so Receive never shows it again as fresh (audit
            // 2026-12-07-2 M4: the session's "unused" answer outlived the payment)
            ChatService.shared.markSpendingAddressUsed(address)
            guard !entry.isCoinbase else { continue }
            hitsByTx[entry.transactionId, default: []].append((address, entry.amount))
        }
        guard !hitsByTx.isEmpty else { return }

        for (txId, hits) in hitsByTx {
            guard !handledTxIds.contains(txId), !inFlightTxIds.contains(txId) else { continue }
            let hitAddresses = Set(hits.map { $0.address })

            // Fast path: the tx spends FROM one of our watched addresses in this same
            // batch - self-send (change, consolidation, withdrawal...), suppress silently.
            if let removed = removedByTxId[txId], hitAddresses.allSatisfy({ isOwnTransfer(from: removed, to: $0, ownAll: ownAll) }) {
                markHandled(txId: txId, wallet: wallet.publicAddress)
                Task { await self.refreshBaselines(for: hitAddresses, wallet: wallet.publicAddress) }
                continue
            }

            // Every receive goes in the bell; only one to an address whose switches are on rings
            // (owner, 2026-11-27: the switches are the pings, not the record).
            let rings = hits.contains { notifiable.contains($0.address) }

            inFlightTxIds.insert(txId)
            Task { [weak self] in
                await self?.resolveAndNotifyLive(
                    txId: txId,
                    hits: hits,
                    rings: rings,
                    tracked: hitAddresses,
                    ownAddresses: ownAll,
                    walletAddress: wallet.publicAddress
                )
            }
        }
    }

    /// Catch-up path, run on app foreground: diff live balances of every watched address
    /// against the persisted baseline and notify for increases not attributable to our own
    /// activity. Debounced; the first run for a wallet only seeds the baseline.
    func runCatchUpIfNeeded() async {
        guard let wallet = WalletManager.shared.currentWallet else { return }
        if let last = lastCatchUpAt,
           lastCatchUpWallet == wallet.publicAddress,
           Date().timeIntervalSince(last) < 60 {
            return
        }
        lastCatchUpAt = Date()
        lastCatchUpWallet = wallet.publicAddress

        refreshCaches()
        ensureHandledTxIdsLoaded(wallet: wallet.publicAddress)
        // Every own address's baseline moves, the quiet ones' too, so switching a notice back on
        // never announces what came while it was off (audit 2026-11-24 notifications).
        let watched = ownInputAddressSet(walletAddress: wallet.publicAddress)
        let notifiable = featureEnabled ? notifiableAddressSet(walletAddress: wallet.publicAddress) : []

        // One batched balance fetch for the whole set. A network failure leaves baselines untouched so
        // nothing is silently marked as seen.
        // nor an answer from the REST API alone: an empty one would set every baseline to 0, and the next node read would
        // read each whole balance as news (audit 2026-12-08-5 M6)
        guard let read = try? await NodePoolService.shared.getUtxosByAddressesSourced(Array(watched)), !read.fromRest else {
            return
        }
        let utxos = read.utxos
        // Signed out or switched while fetching: these balances aren't the current account's.
        guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { return }
        var currentBalances: [String: UInt64] = [:]
        // The transactions behind each address's coins now (not block rewards): what an increase
        // the history can't explain is checked against (`announceUnattributedCoins`).
        var coinTxIds: [String: Set<String>] = [:]
        for address in watched { currentBalances[address] = 0 }
        for utxo in utxos where currentBalances[utxo.address] != nil {
            currentBalances[utxo.address] = Self.saturatingAdd(currentBalances[utxo.address] ?? 0, utxo.amount)
            if !utxo.isCoinbase {
                coinTxIds[utxo.address, default: []].insert(utxo.outpoint.transactionId.lowercased())
            }
        }

        var baselines = loadBaselines(wallet: wallet.publicAddress)
        let isFirstRun = baselines.isEmpty
        var changed = false

        for (address, balance) in currentBalances {
            guard let previous = baselines[address] else {
                // Never-tracked address (feature install, newly revealed slot, fresh cold
                // import): seed silently - its history predates our tracking.
                baselines[address] = balance
                // its receives count from now on (every address, as the chatting one's did, R2)
                setCatchUpFloor(UInt64(Date().timeIntervalSince1970 * 1000), address: address, wallet: wallet.publicAddress)
                changed = true
                continue
            }
            if balance != previous { changed = true }
            // A drop is looked at too, but for the chatting address (every message moves it): a
            // receive followed by sends that took more than it brought left the balance lower,
            // and was never filed (K Android's audit). The floor keeps old receives out.
            if balance != previous, !isFirstRun, balance > previous || address != wallet.publicAddress {
                let settled = await attributeAndNotifyIncrease(
                    address: address,
                    delta: balance > previous ? balance - previous : 0,
                    coinTxIds: coinTxIds[address] ?? [],
                    rings: notifiable.contains(address),
                    walletAddress: wallet.publicAddress
                )
                // Switched account meanwhile: stop, and save nothing more for this one now;
                // the next catch-up for it starts from the saved baseline.
                guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else { return }
                // A transaction whose senders REST hasn't named yet: the baseline stays, so the
                // next catch-up looks again.
                if !settled { continue }
            }
            baselines[address] = balance
        }

        if changed {
            saveBaselines(baselines, wallet: wallet.publicAddress)
            NotificationCenter.default.post(name: .ownAddressActivity, object: nil)
        }
    }

    // MARK: - Live resolution

    /// `hits` are the outputs to own addresses (all go in the bell; `rings` when one of them
    /// notifies); `tracked` every own address the tx paid, whose baselines move with it.
    private func resolveAndNotifyLive(
        txId: String,
        hits: [(address: String, amount: UInt64)],
        rings: Bool,
        tracked: Set<String>,
        ownAddresses: Set<String>,
        walletAddress: String
    ) async {
        defer { inFlightTxIds.remove(txId) }

        var isSelfSend = false
        var hits = hits
        let fullTx = await ChatService.shared.fetchKaspaFullTransaction(
            txId: txId,
            retries: 4,
            delayNs: 1_500_000_000
        )
        // Those retries can run ~12s: if the account changed meanwhile, this receive isn't the
        // current account's news. Left unmarked, so the catch-up finds it on the way back.
        guard WalletManager.shared.currentWallet?.publicAddress == walletAddress else { return }
        // A transaction REST can't read stays quiet: the amounts in the node's batch are the
        // node's word alone. Left unmarked and its baseline untouched, so the catch-up still
        // finds the funds (attributed, or "Balance increased") from the chain.
        guard var fullTx else {
            AppLog.log("[AddressActivity] Couldn't read %@, leaving it to the catch-up", String(txId.prefix(12)))
            return
        }
        // A transaction seconds old often has inputs REST hasn't named yet, and an input it can't
        // name may be one of yours: your own change read as "Received" (K Android's audit). Read
        // again for a few seconds (only complete reads are cached).
        for _ in 0..<3 where Self.hasUnresolvedInputs(fullTx) {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard WalletManager.shared.currentWallet?.publicAddress == walletAddress else { return }
            if let again = await ChatService.shared.fetchKaspaFullTransaction(txId: txId, retries: 1, delayNs: 1_000_000_000) {
                fullTx = again
            }
        }
        let inputAddresses = (fullTx.inputs ?? [])
            .compactMap { $0.previousOutpointAddress }
            .filter { !$0.isEmpty }
        if !inputAddresses.isEmpty {
            // a multisig wallet's other signers paying you: their payment counts, its change doesn't
            let outside = hits.filter { !isOwnTransfer(from: inputAddresses, to: $0.address, ownAll: ownAddresses) }
            isSelfSend = outside.isEmpty
            if !isSelfSend { hits = outside }
        }
        // The amounts come from the transaction itself: its outputs to each of our addresses
        // the batch named.
        let hitAddresses = Set(hits.map(\.address))
        hits = hitAddresses.compactMap { address -> (address: String, amount: UInt64)? in
            let amount = fullTx.outputs
                .filter { $0.scriptPublicKeyAddress == address }
                .reduce(UInt64(0)) { Self.saturatingAdd($0, $1.amount) }
            return amount > 0 ? (address: address, amount: amount) : nil
        }
        // The chatting address notifies only for a plain transfer: a chat payment or a
        // handshake (a payload) is the chat's news.
        if !Self.isPlainTransfer(fullTx) {
            hits.removeAll { $0.address == walletAddress }
        }
        guard !hits.isEmpty else {
            markHandled(txId: txId, wallet: walletAddress)
            await refreshBaselines(for: tracked.union([walletAddress]), wallet: walletAddress)
            return
        }
        // Still unnamed, and no named input of yours: unknown, not someone else's. Left unmarked
        // with its baseline untouched, so the catch-up decides once REST has the senders.
        if !isSelfSend, Self.hasUnresolvedInputs(fullTx) {
            AppLog.log("[AddressActivity] Inputs of %@ not resolved yet, leaving it to the catch-up", String(txId.prefix(12)))
            return
        }
        guard !handledTxIds.contains(txId) else { return }
        markHandled(txId: txId, wallet: walletAddress)

        if !isSelfSend {
            postReceiveNotification(hits: hits, dedupeKey: txId, banner: rings)
            AppLog.log("[AddressActivity] Notified external receive %@ (%d output(s) to own addresses)",
                  String(txId.prefix(12)), hits.count)
        } else {
            AppLog.log("[AddressActivity] Suppressed self-send %@ after input resolve", String(txId.prefix(12)))
        }

        await refreshBaselines(for: tracked.union(hits.map { $0.address }), wallet: walletAddress)
        NotificationCenter.default.post(name: .ownAddressActivity, object: nil)
    }

    /// Whether what `address` got comes from the same person: anything spent from an address of theirs. A
    /// multisig wallet is shared, so what it sends is only its own when it stays inside it (what this phone
    /// sends from one is marked handled by `markOwnTransaction`).
    private func isOwnTransfer<Inputs: Sequence>(from inputs: Inputs, to address: String, ownAll: Set<String>) -> Bool where Inputs.Element == String {
        inputs.contains { input in
            guard ownAll.contains(input) else { return false }
            guard let wallet = multisigWalletOf[input] else { return true }
            return multisigWalletOf[address] == wallet
        }
    }

    // MARK: - Catch-up attribution

    /// Whether REST left any of a transaction's inputs without an address (not resolved yet).
    private static func hasUnresolvedInputs(_ tx: KaspaFullTransactionResponse) -> Bool {
        (tx.inputs ?? []).contains { ($0.previousOutpointAddress ?? "").isEmpty }
    }

    /// `delta` is the rise in balance, 0 when it fell (a spending or Cold Storage address only).
    /// False when a recent transaction paying the address still has inputs REST hasn't named:
    /// the caller keeps the old baseline so the next catch-up looks again.
    @discardableResult
    private func attributeAndNotifyIncrease(
        address: String,
        delta: UInt64,
        coinTxIds: Set<String>,
        rings: Bool,
        walletAddress: String
    ) async -> Bool {
        let ownAll = ownInputAddressSet(walletAddress: walletAddress)
        let isChatting = address == walletAddress
        // Three: a catch-up runs every foreground, and the chatting address's newest are mostly
        // your own photos and voice notes, each a large read (audit 2026-11-27 B6).
        var recentTxs = await ChatService.shared.fetchFullTransactionsPaginated(
            for: address,
            pageSize: 3,
            maxTransactions: 3
        )
        guard WalletManager.shared.currentWallet?.publicAddress == walletAddress else { return true }
        // Three all newer than the floor may not be all that's new: a receive followed by three
        // sends whose change came back here was never seen, and the change "explained" the rise
        // (K Android's audit). Another address looks deeper, up to ten.
        let knownFloor = catchUpFloor(address: address, wallet: walletAddress) ?? 0
        if !isChatting, knownFloor > 0, recentTxs.count >= 3,
           recentTxs.allSatisfy({ ($0.blockTime ?? UInt64.max) > knownFloor }) {
            let deeper = await ChatService.shared.fetchFullTransactionsPaginated(
                for: address,
                pageSize: 10,
                maxTransactions: 10
            )
            guard WalletManager.shared.currentWallet?.publicAddress == walletAddress else { return true }
            if deeper.count > recentTxs.count { recentTxs = deeper }
        }
        // Every address has a floor: only transactions newer than what was already looked at
        // count. The chatting address has had one all along. Any other address gets its own the
        // first time it's attributed (audit 2026-11-27 R2): since every own address is attributed,
        // quiet ones too, a Cold Storage account with Alerts Off or switched-off spending
        // addresses would otherwise file months-old receives once. A quiet address's first look
        // only sets it; one that rings looks as it did before floors (it was attributed then
        // too, and what it announced is marked handled).
        let storedFloor = catchUpFloor(address: address, wallet: walletAddress)
        let floor = storedFloor ?? 0
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        // a server's time over a day ahead is no time: nothing newer would ever count (audit 2026-12-31)
        recentTxs = recentTxs.filter { ($0.blockTime ?? 0) <= nowMs + 86_400_000 }
        // The floor never moves past a transaction this look skipped (audit 2026-11-25 C1):
        // a block reward not accepted yet, from the last 10 minutes, may still be, so the
        // next look sees it again. An empty answer (the read failed) moves it only on the
        // first look.
        // A recent payment here whose inputs REST hasn't named, with none of them yours: whether
        // it's your own change can't be told yet, so it waits (not filed, not marked handled) and
        // the floor stays below it. Older than ten minutes it's judged on what is named, as before.
        let isRecent: (KaspaFullTransactionResponse) -> Bool = { tx in
            guard let time = tx.blockTime else { return true }
            return nowMs - min(nowMs, time) < 10 * 60 * 1000
        }
        let undecided = Set(recentTxs.filter { tx in
            guard tx.belongsInHistory, !isChatting || Self.isPlainTransfer(tx), Self.hasUnresolvedInputs(tx), isRecent(tx),
                  !handledTxIds.contains(tx.transactionId),
                  (tx.blockTime ?? nowMs) > floor,
                  tx.outputs.contains(where: { $0.scriptPublicKeyAddress == address }) else { return false }
            let named = (tx.inputs ?? []).compactMap { $0.previousOutpointAddress }.filter { !$0.isEmpty }
            return !isOwnTransfer(from: named, to: address, ownAll: ownAll)
        }.map(\.transactionId))
        let tenMinutes: UInt64 = 10 * 60 * 1000
        var skippedTimes: [UInt64] = []
        for tx in recentTxs where !tx.belongsInHistory || undecided.contains(tx.transactionId) {
            let fallback: UInt64? = undecided.contains(tx.transactionId) ? nowMs : nil
            guard let time = tx.blockTime ?? fallback else { continue }
            if time > floor, nowMs - min(nowMs, time) < tenMinutes { skippedTimes.append(time) }
        }
        var newest = recentTxs.compactMap(\.blockTime).max() ?? (floor == 0 ? nowMs : floor)
        if let held = skippedTimes.min() { newest = min(newest, held - 1) }
        setCatchUpFloor(max(newest, floor), address: address, wallet: walletAddress)
        // the first look only sets where it starts (the chatting address's always; another's
        // while it's quiet, or when its balance fell: never old receives)
        if storedFloor == nil, isChatting || !rings || delta == 0 { return true }

        guard !recentTxs.isEmpty else {
            // The history read failed: the coins themselves say what came (not for the chatting
            // address, whose balance moves with every chat payment too).
            if !isChatting, delta > 0 {
                await announceUnattributedCoins(address: address, delta: delta, coinTxIds: coinTxIds, floor: floor,
                                                ownAll: ownAll, rings: rings, walletAddress: walletAddress)
            }
            return true
        }

        // Receives the push service announced while K was away (see `activeSince`).
        let pushWatched = PushNotificationManager.shared.isRegistered
            && pushWatchOnlyAddresses().contains(address)
        let awayBeforeMs = UInt64(max(0, activeSince.timeIntervalSince1970 * 1000))

        var attributedAny = false
        for tx in recentTxs {
            // No block reward the network didn't accept. A block a miner finds is merged by many
            // later blocks, and each carries a coinbase paying them; only the chain block's is
            // accepted, so announcing them all pinged once per merging block for one block found
            // (owner, 2026-11-25). Any other transaction counts: a payment just sent is briefly
            // unaccepted too, and skipping it lost it for good (audit 2026-11-25 C1).
            guard tx.belongsInHistory else { continue }
            if isChatting {
                // An unknown block time is now (it's that new).
                guard Self.isPlainTransfer(tx), (tx.blockTime ?? nowMs) > floor else { continue }
            }
            let toAddress = tx.outputs
                .filter { $0.scriptPublicKeyAddress == address }
                .reduce(UInt64(0)) { Self.saturatingAdd($0, $1.amount) }
            guard toAddress > 0 else { continue }
            // At or below the floor: already looked at (or from before it was watched), so it
            // explains the balance without being filed again (R2).
            if handledTxIds.contains(tx.transactionId) || (tx.blockTime ?? nowMs) <= floor {
                attributedAny = true
                continue
            }
            attributedAny = true
            // its senders aren't named yet: the next catch-up decides
            if undecided.contains(tx.transactionId) { continue }
            let inputAddresses = (tx.inputs ?? [])
                .compactMap { $0.previousOutpointAddress }
                .filter { !$0.isEmpty }
            let isSelfSend = isOwnTransfer(from: inputAddresses, to: address, ownAll: ownAll)
            markHandled(txId: tx.transactionId, wallet: walletAddress)
            if !isSelfSend {
                let blockTime = tx.blockTime ?? 0
                let pushWasTheNotice = pushWatched && blockTime > 0 && blockTime < awayBeforeMs
                // Only a receive from the last few minutes rings. The catch-up finds what came
                // while K was closed or this account was signed out (switching accounts announced
                // a week of receives as if they had just come): those go to the bell, quietly,
                // dated when they happened (owner, 2026-11-25).
                // An unknown block time counts as now, as `InAppBanner.isRecent` has it: it's
                // that new (audit 2026-11-25 C10).
                let isCurrent = InAppBanner.isRecent(blockTimeMs: Int64(clamping: blockTime))
                postReceiveNotification(
                    hits: [(address, toAddress)],
                    dedupeKey: tx.transactionId,
                    banner: rings && isCurrent && !pushWasTheNotice,
                    happenedAtMs: blockTime > 0 ? Int64(clamping: blockTime) : nil
                )
            }
        }

        if !attributedAny, !isChatting, delta > 0 {
            // Balance grew but none of the fetched recent txs pays this address (deep
            // history page or indexer lag): the coins themselves say what came.
            await announceUnattributedCoins(address: address, delta: delta, coinTxIds: coinTxIds, floor: floor,
                                            ownAll: ownAll, rings: rings, walletAddress: walletAddress)
        }
        return undecided.isEmpty
    }

    /// An increase the address's newest history doesn't explain, checked against the coins it
    /// holds now (owner, 2026-12-01: the same "Balance increased by 1.94454365 KAS" was filed twice,
    /// hours apart, for a quantum address whose notifications were off):
    /// - Coins whose transactions were all handled before: nothing came. The balance only read low
    ///   once (a lagging node, a send in flight) and is back, so nothing is filed again.
    /// - Each new coin's transaction is read: one from your own addresses (change, a move) is
    ///   never news; anything else is a Received row, dated when it happened, ringing as a
    ///   receive does.
    /// - Only a transaction that can't be read leaves the neutral "Balance increased", once: its
    ///   coins are marked handled with it.
    private func announceUnattributedCoins(
        address: String,
        delta: UInt64,
        coinTxIds: Set<String>,
        floor: UInt64,
        ownAll: Set<String>,
        rings: Bool,
        walletAddress: String
    ) async {
        let fresh = coinTxIds.filter { !handledTxIds.contains($0) }.sorted()
        guard !fresh.isEmpty else {
            AppLog.log("[AddressActivity] Balance of %@ is back to coins already seen; nothing filed",
                       Self.shortAddress(address))
            return
        }
        // As the history path: a receive the push service announced while K was away is listed
        // quietly (audit 2026-12-01-3 N5).
        let pushWatched = PushNotificationManager.shared.isRegistered
            && pushWatchOnlyAddresses().contains(address)
        let awayBeforeMs = UInt64(max(0, activeSince.timeIntervalSince1970 * 1000))
        var unread: [String] = []
        var filed: UInt64 = 0
        // at most a handful of reads per address per catch-up; the rest are named by the fallback
        for (position, txId) in fresh.enumerated() {
            guard position < 5 else { unread.append(txId); continue }
            guard let tx = await ChatService.shared.fetchKaspaFullTransaction(txId: txId, retries: 1, delayNs: 1_000_000_000) else {
                unread.append(txId)
                continue
            }
            guard WalletManager.shared.currentWallet?.publicAddress == walletAddress else { return }
            guard !handledTxIds.contains(txId) else { continue }
            markHandled(txId: txId, wallet: walletAddress)
            // At or below the floor: already looked at, or from before the address was watched.
            // The handled list keeps only the newest 500, so it can't be what says "seen": an
            // old coin dropped from it would come back as a new receive (audit 2026-12-01-3 N1).
            if floor > 0, let blockTime = tx.blockTime, blockTime <= floor { continue }
            let inputAddresses = (tx.inputs ?? []).compactMap { $0.previousOutpointAddress }.filter { !$0.isEmpty }
            if isOwnTransfer(from: inputAddresses, to: address, ownAll: ownAll) { continue }
            let toAddress = tx.outputs
                .filter { $0.scriptPublicKeyAddress == address }
                .reduce(UInt64(0)) { Self.saturatingAdd($0, $1.amount) }
            guard toAddress > 0 else { continue }
            let blockTime = tx.blockTime ?? 0
            let pushWasTheNotice = pushWatched && blockTime > 0 && blockTime < awayBeforeMs
            filed = Self.saturatingAdd(filed, toAddress)
            postReceiveNotification(
                hits: [(address, toAddress)],
                dedupeKey: txId,
                banner: rings && InAppBanner.isRecent(blockTimeMs: Int64(clamping: blockTime)) && !pushWasTheNotice,
                happenedAtMs: blockTime > 0 ? Int64(clamping: blockTime) : nil
            )
        }
        guard !unread.isEmpty else { return }
        for txId in unread { markHandled(txId: txId, wallet: walletAddress) }
        // only what the rows above didn't already cover (audit 2026-12-01-3 N2)
        guard delta > filed else { return }
        postBalanceIncreasedNotification(address: address, delta: delta - filed)
    }

    // MARK: - Notification posting

    /// `banner` false: the bell only (the push already told them, `activeSince`, it isn't from
    /// the last few minutes, or its address's switches are off). The bell always gets it, with
    /// notifications off too (owner, 2026-11-27). `happenedAtMs` dates the bell's row.
    private func postReceiveNotification(
        hits: [(address: String, amount: UInt64)],
        dedupeKey: String,
        banner: Bool = true,
        happenedAtMs: Int64? = nil
    ) {
        // an address whose notifications are off is left out entirely, bell included (owner, 2026-12-01)
        let hits = hits.filter { listsInBell($0.address) }
        guard !hits.isEmpty else { return }
        let banner = banner && featureEnabled
        let total = hits.reduce(UInt64(0)) { Self.saturatingAdd($0, $1.amount) }
        guard total > 0 else { return }

        let content = UNMutableNotificationContent()
        // "Received 50 KAS on kaspa:qq…" (owner, 2026-12-10): the address it landed on, no "Chatting address" label, which
        // read like where it came from. In the body, not the title: iOS draws a title on one line, so the address was cut off
        // (owner, 2026-12-18); the body wraps.
        let sentence = String(format: AppLocalization.string("Received %@ on %@"), locale: AppLocalization.locale,
                              "\(Self.formatKas(total)) \(KaspaUnit.symbol)", place(of: hits.map { $0.address }))
        content.body = sentence
        content.threadIdentifier = Self.notificationThreadIdentifier
        // The tap opens the history of the address that got the Kaspa - with several, the one
        // that got the most (the body names them all).
        var byAddress: [String: UInt64] = [:]
        for hit in hits { byAddress[hit.address] = Self.saturatingAdd(byAddress[hit.address] ?? 0, hit.amount) }
        let opened = byAddress.max { $0.value < $1.value }?.key ?? hits.first?.address ?? ""
        var info: [String: Any] = ["kind": kindKey(for: opened)]
        // A Cold Storage address has no history sheet of its own here: the tap opens Wallet.
        let opensAddress = !opened.isEmpty && !isColdOnly(opened)
        if opensAddress { info["address"] = opened }
        info["tx_id"] = dedupeKey
        // K's own: with its `tx_id`, `willPresent` took it for a repeat of the notice claimed right below, and only listed
        // it, so a real receive showed no banner (2026-12-25)
        info[InAppBanner.userInfoKey] = true
        info[ReceivedBanner.textKey] = sentence
        content.userInfo = info

        // One notice per transaction: none when its Received push (`address_activity`, same
        // `tx_id`) already showed, and a push that comes later is only listed (`InAppBanner`).
        // `pushArrived` knows the pushes the app saw (`willPresent`, a tap: `notePushArrived`);
        // the extension doesn't run for them (no mutable-content).
        if banner, !InAppBanner.pushArrived(dedupeKey), InAppBanner.claim(dedupeKey) {
            // The sound and the haptic go with the banner only: a bell-only row (notifications
            // or this address's switch off, old, or the push told them) never buzzes (R1).
            applySoundPreference(to: content)
            let center = UNUserNotificationCenter.current()
            let request = UNNotificationRequest(identifier: "addr-activity-\(dedupeKey)", content: NotificationPrivacy.inApp(content), trigger: nil)
            let txId = dedupeKey.lowercased()
            center.getDeliveredNotifications { delivered in
                let pushShown = delivered.contains { ($0.request.content.userInfo["tx_id"] as? String)?.lowercased() == txId }
                if !pushShown { center.add(request) }
            }
        }
        // Also list it in the Profile notifications bell.
        // Written now, not in a later Task: an account switch in between filed it under the new
        // account (audit 2026-12-01-3 N9). The bell's entry opens the same address's history.
        GlobalNotificationCenter.shared.record(id: "wallet-\(dedupeKey)", source: .wallet, title: sentence, body: "", timestamp: happenedAtMs ?? Int64(Date().timeIntervalSince1970 * 1000), targetId: opensAddress ? opened : nil)
    }

    private func postBalanceIncreasedNotification(address: String, delta: UInt64) {
        // notifications off for this address: not even the bell (owner, 2026-12-01)
        guard listsInBell(address) else { return }
        let content = UNMutableNotificationContent()
        content.title = String(format: AppLocalization.string("Balance increased by %@ on %@"), locale: AppLocalization.locale,
                               "\(Self.formatKas(delta)) \(KaspaUnit.symbol)", Self.shortAddress(address))
        content.threadIdentifier = Self.notificationThreadIdentifier
        let opensAddress = !isColdOnly(address)
        var info: [String: Any] = ["kind": kindKey(for: address)]
        if opensAddress { info["address"] = address }
        content.userInfo = info

        // Bell only, so no sound or haptic either (R1): this is the catch-up's fallback when it
        // can't find the transaction, so when the Kaspa came is unknown and it may be long ago
        // (owner, 2026-11-25: no ping for the past).
        let balId = "addr-activity-bal-\(address.suffix(12))-\(UUID().uuidString)"
        GlobalNotificationCenter.shared.record(id: "wallet-\(balId)", source: .wallet, title: content.title, body: content.body, timestamp: Int64(Date().timeIntervalSince1970 * 1000), targetId: opensAddress ? address : nil)
    }

    private func applySoundPreference(to content: UNMutableNotificationContent) {
        let settings = AppSettings.load()
        content.sound = settings.incomingNotificationSoundEnabled ? .default : nil
        if !settings.incomingNotificationSoundEnabled,
           settings.incomingNotificationVibrationEnabled,
           UIApplication.shared.applicationState == .active {
            Haptics.impact(.light)
        }
    }

    /// Where Kaspa landed, for a notice's title: the address, or how many of yours with several.
    private func place(of addresses: [String]) -> String {
        let unique = Array(Set(addresses))
        if unique.count == 1, let only = unique.first { return Self.shortAddress(only) }
        return String(format: AppLocalization.string("%lld of your addresses"), locale: AppLocalization.locale, Int64(unique.count))
    }

    private func kindKey(for address: String) -> String {
        if address == WalletManager.shared.currentWallet?.publicAddress { return "chatting" }
        if isColdOnly(address) { return "cold" }
        return "spending"
    }

    /// A Cold Storage address that isn't also one of the wallet's own.
    /// Whether a tapped Received notice for this address opens its history (a Cold Storage
    /// address has none here: the tap opens Wallet).
    func opensHistory(for address: String) -> Bool {
        refreshCaches()
        return !address.isEmpty && !isColdOnly(address)
    }

    private func isColdOnly(_ address: String) -> Bool {
        coldOwnSet.contains(address) && !spendingAddressSet.contains(address)
            && address != WalletManager.shared.currentWallet?.publicAddress
    }

    static func shortAddress(_ address: String) -> String {
        guard address.count > 20 else { return address }
        return address.prefix(14) + "..." + address.suffix(6)
    }

    /// Amounts here can come from the REST API (a user-set server, and the UTXO read's
    /// fallback): a sum past UInt64.max stops there instead of trapping (audit 2026-11-27 R6).
    static func saturatingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : sum
    }

    static func formatKas(_ sompi: UInt64) -> String {
        let kas = Double(sompi) / 100_000_000
        var formatted = String(format: "%.8f", kas)
        while formatted.hasSuffix("0") { formatted.removeLast() }
        if formatted.hasSuffix(".") { formatted.removeLast() }
        return formatted
    }

    // MARK: - Gating

    /// Settings > Notifications > "Address Activity" plus the master notification mode.
    private var featureEnabled: Bool {
        let settings = AppSettings.load()
        return settings.addressActivityNotificationsEnabled && settings.notificationMode != .disabled
    }

    // MARK: - Address set caching

    private func refreshCaches() {
        guard let wallet = WalletManager.shared.currentWallet else {
            cachedWalletAddress = nil
            cachedSpendingMaxIndex = -1
            spendingAddressSet = []
            coldDeriveTask?.cancel()
            coldDeriveTask = nil
            coldFingerprint = ""
            coldOwnSet = []
            coldNotifySet = []
            return
        }
        let network = AppSettings.load().networkType
        let networkKey = String(describing: network)
        let walletChanged = cachedWalletAddress != wallet.publicAddress || cachedNetworkKey != networkKey

        // both chains: allSpendingAddresses covers quantum slots, and the fingerprint must move
        // when either chain grows or a new quantum address would go unwatched
        let maxIndex = WalletManager.shared.maxSpendingAddressIndex
            + (WalletManager.shared.maxQuantumAddressIndex + 1) * 100_000
        if walletChanged || cachedSpendingMaxIndex != maxIndex {
            let before = spendingAddressSet
            spendingAddressSet = Set(WalletManager.shared.allSpendingAddresses())
            cachedSpendingMaxIndex = maxIndex
            if spendingAddressSet != before { Self.pushAddressesMayHaveChanged() }
        }

        if walletChanged { spendingNotifyLoadedForWallet = nil; shareSilencedReceives() }
        reloadSpendingSwitchForCurrentWallet()

        cachedWalletAddress = wallet.publicAddress
        cachedNetworkKey = networkKey

        refreshColdCaches(wallet: wallet.publicAddress, network: network, walletChanged: walletChanged)
    }

    /// Works the cold sets out again when the wallet, the network or the accounts (their kpubs,
    /// address counts and switches) changed; then the UTXO subscription picks the watched ones up.
    private func refreshColdCaches(wallet: String, network: NetworkType, walletChanged: Bool) {
        let cold = ColdStorageManager.shared
        let accounts = cold.accounts
        // KasSigner multisig wallets, mainnet only
        let multisig = network == .mainnet ? MultisigManager.shared.wallets : []
        let fingerprint = ([wallet, network.rawValue, String(cold.hiddenRevision)] + accounts.map {
            "\($0.kpubString)|\($0.maxAddressIndex)|\($0.notifyOnReceive)|\($0.label)|\($0.quantumAddresses.map(\.address).joined(separator: "+"))"
        } + multisig.map {
            "\($0.group.descriptor)|\($0.notifyOnReceive)|\($0.label)|\($0.branch)|\($0.lastReceive)|\($0.nextChange)|\($0.highest.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: "+"))"
        }).joined(separator: ",")
        guard fingerprint != coldFingerprint else { return }
        coldFingerprint = fingerprint
        if walletChanged {
            // never the last wallet's addresses meanwhile
            coldOwnSet = []
            coldNotifySet = []
            coldNotifyFlags = [:]
            coldAbsorbPending = []
        }
        coldAbsorbPending.formUnion(accounts.filter { $0.notifyOnReceive && coldNotifyFlags[$0.id] == false }.map(\.id))
        coldAbsorbPending.formUnion(multisig.filter { $0.notifyOnReceive && coldNotifyFlags[$0.id] == false }.map(\.id))
        let switchedOn = coldAbsorbPending
        coldNotifyFlags = Dictionary(accounts.map { ($0.id, $0.notifyOnReceive) } + multisig.map { ($0.id, $0.notifyOnReceive) },
                                     uniquingKeysWith: { _, b in b })
        coldDeriveTask?.cancel()
        guard !accounts.isEmpty || !multisig.isEmpty else {
            let watchedBefore = coldNotifySet
            coldOwnSet = []
            coldNotifySet = []
            coldDeriveTask = nil
            multisigWalletOf = [:]
            if !watchedBefore.isEmpty {
                ChatService.shared.checkAndResubscribeIfNeeded()
                // the push service stops watching the last one too
                Self.pushAddressesMayHaveChanged()
            }
            return
        }
        // Watched (and notifying) are the addresses each account shows; hidden ones are empty
        // slots the person put away, still ours for the self-send check.
        let hiddenByAccount = accounts.reduce(into: [UUID: Set<Int>]()) { result, account in
            result[account.id] = cold.hiddenIndexSet(accountId: account.id)
        }
        coldDeriveTask = Task { [weak self] in
            var own = Set<String>()
            var notify = Set<String>()
            var absorb = Set<String>()
            var walletOf: [String: UUID] = [:]
            for account in accounts {
                let derived = await ColdStorageAddressCache.shared.addressesInBackground(
                    kpub: account.kpubString, network: network,
                    indices: 0..<(UInt32(max(account.maxAddressIndex, 0)) + 1), stopOnFailure: false
                )
                guard !Task.isCancelled else { return }
                let hidden = hiddenByAccount[account.id] ?? []
                // the KasSigner quantum addresses added by scan, after the derived ones
                let quantum = account.quantumAddresses.enumerated().map {
                    (UInt32(ColdStorageManager.quantumIndexBase + $0.offset), $0.element.address)
                }
                for (index, address) in derived + quantum {
                    own.insert(address)
                    if account.notifyOnReceive, !hidden.contains(Int(index)) {
                        notify.insert(address)
                        if switchedOn.contains(account.id) { absorb.insert(address) }
                    }
                }
            }
            for wallet in multisig {
                let places = wallet.places
                let derived = await Task.detached(priority: .utility) {
                    places.compactMap { place in (try? wallet.group.address(at: place)).map { (place, $0) } }
                }.value
                guard !Task.isCancelled else { return }
                for (place, address) in derived {
                    own.insert(address)
                    walletOf[address] = wallet.id
                    // any cosigner's receive addresses, a few past the last one seen; change never rings
                    if wallet.notifyOnReceive, place.chain == MultisigPlace.receive, wallet.notifies(place) {
                        notify.insert(address)
                        if switchedOn.contains(wallet.id) { absorb.insert(address) }
                    }
                }
            }
            guard let self, !Task.isCancelled, self.coldFingerprint == fingerprint else { return }
            let watchedChanged = self.coldNotifySet != notify
            self.coldOwnSet = own
            self.multisigWalletOf = walletOf
            self.coldNotifySet = notify
            self.coldDeriveTask = nil
            self.shareSilencedReceives()
            self.coldAbsorbPending.subtract(switchedOn)
            if !absorb.isEmpty { Task { await self.refreshBaselines(for: absorb, wallet: wallet) } }
            // the UTXO subscription takes the new watched set (a no-op before it's set up)
            if watchedChanged {
                ChatService.shared.checkAndResubscribeIfNeeded()
                Self.pushAddressesMayHaveChanged()
            }
        }
    }

    /// The addresses the push service watches for Received KAS while the app is closed
    /// (`watch_only_addresses`): the spending ones while their switch is on and the Cold Storage
    /// ones whose account notifies; none with Address Activity off. Not the chatting address:
    /// its receives come as chat pushes, and a plain transfer to it only notifies while open.
    func pushWatchOnlyAddresses() -> Set<String> {
        guard featureEnabled, !othersAreQuiet else { return [] }
        refreshCaches()
        var set = Set<String>()
        if spendingReceiveNotificationsEnabled { set.formUnion(spendingAddressSet) }
        set.formUnion(coldNotifySet)
        // no chat push tells of its Main Address; on a wallet-only account the spending switch reads "When one of
        // your addresses receives Kaspa", so it covers the Main Address too (audit 2026-12-17-2)
        if WalletOnly.isOn, spendingReceiveNotificationsEnabled, let main = cachedWalletAddress { set.insert(main) }
        let all = withoutMuted(set)
        guard all.count > Self.maxPushWatched, let wallet = cachedWalletAddress else { return all }
        // The push service keeps the first 200 it's given, so K picks them: what holds Kaspa, then each kind's
        // newest in turn. Sorted by address, the everyday ones were the ones dropped (audit 2026-12-03 M15).
        let baselines = loadBaselines(wallet: wallet)
        let newest = WalletManager.shared.allSpendingAddresses().reversed().filter(all.contains)
        let lanes: [[String]] = [
            newest.filter { !$0.hasPrefix("kaspa:p") }, newest.filter { $0.hasPrefix("kaspa:p") },
            all.subtracting(spendingAddressSet).filter { multisigWalletOf[$0] == nil }.sorted(),
            all.filter { multisigWalletOf[$0] != nil }.sorted(),
        ]
        var picked = Set(all.filter { (baselines[$0] ?? 0) > 0 }.sorted().prefix(Self.maxPushWatched))
        var at = 0
        while picked.count < Self.maxPushWatched, lanes.contains(where: { at < $0.count }) {
            for lane in lanes where at < lane.count && picked.count < Self.maxPushWatched { picked.insert(lane[at]) }
            at += 1
        }
        return picked
    }

    private static let maxPushWatched = 200

    /// The push registration follows the Received KAS addresses (it skips an unchanged set).
    static func pushAddressesMayHaveChanged() {
        Task { @MainActor in
            AddressActivityNotifier.shared.shareSilencedReceives()
            await PushNotificationManager.shared.updateWatchedAddresses()
        }
    }

    /// The addresses whose receives stay out of the bell (`listsInBell` false: an address switched off, a Cold Storage
    /// account with Alerts Off), for the push extension, which otherwise rang them until the push service had the new
    /// registration (audit 2026-12-20). Kept per account (a push can be for an account not signed in), written when an account
    /// loads, when its Cold Storage set is known and whenever it may have changed; only when it changed.
    func shareSilencedReceives() {
        loadMutedIfNeeded()
        guard let chatting = WalletManager.shared.currentWallet?.publicAddress else { return }
        var silenced = Set(mutedAddresses.map { $0.lowercased() })
        for address in coldOwnSet where !coldNotifySet.contains(address) && !spendingAddressSet.contains(address) && address != chatting {
            silenced.insert(address.lowercased())
        }
        let list = Array(silenced).sorted()
        Self.setSharedSilenced(list, account: chatting)
    }

    private static let sharedSilencedKey = "shared_receive_silenced_v2"

    private static func setSharedSilenced(_ list: [String]?, account: String) {
        let shared = UserDefaults(suiteName: "group.com.kachat.app")
        var all = shared?.dictionary(forKey: sharedSilencedKey) as? [String: [String]] ?? [:]
        let key = account.lowercased()
        guard all[key] != list else { return }
        all[key] = list
        shared?.set(all, forKey: sharedSilencedKey)
        shared?.removeObject(forKey: "shared_receive_silenced_v1")
    }

    /// Addresses whose receives should NOTIFY: the watched own addresses and the chatting
    /// address. For the chatting address only a plain transfer counts (no payload): a chat
    /// payment or a handshake is the chat's own news (`isPlainTransfer`).
    private func notifiableAddressSet(walletAddress: String) -> Set<String> {
        // The spending chain has its own switch: switched off, it is still ours (self-send check),
        // just quiet.
        var set = Set<String>()
        if othersAreQuiet { return withoutMuted([walletAddress]) }
        if spendingReceiveNotificationsEnabled { set.formUnion(spendingAddressSet) }
        // Cold Storage: each account's own switch, already applied to this set.
        set.formUnion(coldNotifySet)
        // A wallet-only account's Main Address follows the spending switch ("When one of your addresses receives
        // Kaspa"); it is still ours through `ownInputAddressSet`, just quiet (audit 2026-12-17-2).
        if !WalletOnly.isOn || spendingReceiveNotificationsEnabled { set.insert(walletAddress) }
        return withoutMuted(set)
    }

    /// A transaction with no payload: plain KAS, not a KaChat chat payment, message or handshake.
    private static func isPlainTransfer(_ tx: KaspaFullTransactionResponse) -> Bool {
        // a wallet-only account has no chat to tell it: every payment is news
        (tx.payload ?? "").isEmpty || WalletOnly.isOn
    }

    /// The newest block time (ms) the chatting address's catch-up has already looked at, per
    /// wallet: older receives were before it was watched, or already notified - never a burst
    /// of old payments.
    private func chattingCatchUpFloorKey(_ wallet: String) -> String { "addr_activity_chat_floor_\(wallet.lowercased())" }

    /// The same floor for every other own address (R2), one dictionary per wallet: address -> ms.
    private func addressFloorsKey(_ wallet: String) -> String { "addr_activity_floors_\(wallet.lowercased())" }

    /// nil until the address's first look (or its baseline being seeded) sets it.
    private func catchUpFloor(address: String, wallet: String) -> UInt64? {
        if address == wallet {
            let stored = UserDefaults.standard.double(forKey: chattingCatchUpFloorKey(wallet))
            return Self.floorValue(stored)
        }
        let floors = UserDefaults.standard.dictionary(forKey: addressFloorsKey(wallet)) as? [String: Double] ?? [:]
        return floors[address].flatMap(Self.floorValue)
    }

    /// One further ahead than a day was no time at all, from before such times were left out: as if never set, so it starts again.
    private static func floorValue(_ stored: Double) -> UInt64? {
        guard stored > 0, stored <= Date().timeIntervalSince1970 * 1000 + 86_400_000 else { return nil }
        return UInt64(exactly: stored.rounded(.down))
    }

    private func setCatchUpFloor(_ ms: UInt64, address: String, wallet: String) {
        if address == wallet {
            UserDefaults.standard.set(Double(ms), forKey: chattingCatchUpFloorKey(wallet))
            return
        }
        var floors = UserDefaults.standard.dictionary(forKey: addressFloorsKey(wallet)) as? [String: Double] ?? [:]
        floors[address] = Double(ms)
        UserDefaults.standard.set(floors, forKey: addressFloorsKey(wallet))
    }

    /// Addresses that count as "ours" when they appear among a tx's INPUTS - superset of the
    /// notifiable set: chatting address + all spending (reserved pool addresses are
    /// spending-chain indices, so they're covered).
    private func ownInputAddressSet(walletAddress: String) -> Set<String> {
        // Cold Storage addresses too: a KasSigner-signed send's change is never "Received".
        var set = spendingAddressSet.union(coldOwnSet)
        set.insert(walletAddress)
        return set
    }

    // MARK: - Baseline persistence (UserDefaults, per wallet)

    private func baselinesKey(wallet: String) -> String {
        "kachat_addr_activity_baselines_\(wallet)"
    }

    private func handledTxIdsKey(wallet: String) -> String {
        "kachat_addr_activity_handled_txids_\(wallet)"
    }

    /// Delete Account: the wallet's catch-up floor, baselines and handled transactions.
    func removeAllData(forWallet wallet: String) {
        UserDefaults.standard.removeObject(forKey: Self.mutedKey(wallet: wallet))
        if mutedLoadedForWallet == wallet { mutedLoadedForWallet = nil; mutedAddresses = [] }
        Self.setSharedSilenced(nil, account: wallet)
        UserDefaults.standard.removeObject(forKey: chattingCatchUpFloorKey(wallet))
        UserDefaults.standard.removeObject(forKey: addressFloorsKey(wallet))
        UserDefaults.standard.removeObject(forKey: baselinesKey(wallet: wallet))
        UserDefaults.standard.removeObject(forKey: handledTxIdsKey(wallet: wallet))
        if handledDirtyWallet == wallet { handledDirtyWallet = nil }
        if handledLoadedForWallet == wallet {
            handledLoadedForWallet = nil
            handledTxIdOrder = []
            handledTxIds = []
        }
    }

    private func loadBaselines(wallet: String) -> [String: UInt64] {
        guard let data = UserDefaults.standard.data(forKey: baselinesKey(wallet: wallet)),
              let decoded = try? JSONDecoder().decode([String: UInt64].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveBaselines(_ baselines: [String: UInt64], wallet: String) {
        guard let data = try? JSONEncoder().encode(baselines) else { return }
        UserDefaults.standard.set(data, forKey: baselinesKey(wallet: wallet))
    }

    /// Re-fetches live balances for just-changed addresses and folds them into the persisted
    /// baseline, so the next catch-up doesn't re-detect (and re-notify) what the live path
    /// already handled.
    private func refreshBaselines(for addresses: Set<String>, wallet: String) async {
        guard !addresses.isEmpty else { return }
        // never from the REST API alone (M6)
        guard let read = try? await NodePoolService.shared.getUtxosByAddressesSourced(Array(addresses)), !read.fromRest else { return }
        let utxos = read.utxos
        var balances: [String: UInt64] = [:]
        for address in addresses { balances[address] = 0 }
        for utxo in utxos where balances[utxo.address] != nil {
            balances[utxo.address] = Self.saturatingAdd(balances[utxo.address] ?? 0, utxo.amount)
        }
        var baselines = loadBaselines(wallet: wallet)
        for (address, balance) in balances {
            baselines[address] = balance
        }
        saveBaselines(baselines, wallet: wallet)
    }

    /// A fresh, never-used address just handed out (Receive, Request Payment's Fresh Address, a
    /// card buy, a swap payout): its baseline starts at 0 and its floor now, so the first payment
    /// counts even when it lands before the catch-up's first look. Without this, that first look
    /// took the paid balance as the baseline and the receive was never filed (K Android's
    /// audit). Only for addresses with no baseline yet; one already tracked keeps its own.
    /// Call it where the address is handed out (`WalletManager.hideWaitingReceiveAddresses`).
    func noteFreshAddressesHandedOut(_ addresses: [String]) {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress, !addresses.isEmpty else { return }
        var baselines = loadBaselines(wallet: wallet)
        // a wallet's very first catch-up seeds everything silently anyway
        guard !baselines.isEmpty else { return }
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        var changed = false
        for address in addresses where !address.isEmpty && address != wallet && baselines[address] == nil {
            baselines[address] = 0
            if catchUpFloor(address: address, wallet: wallet) == nil {
                setCatchUpFloor(nowMs, address: address, wallet: wallet)
            }
            changed = true
        }
        if changed { saveBaselines(baselines, wallet: wallet) }
    }

    /// A transaction this phone sends whose KAS change lands on one of your addresses with no input
    /// from one of them (a kUSDT send or Combine Coins: its inputs are token coins at their own
    /// contract addresses), so the own-funds check can't tell it's yours: never "Received".
    func markOwnTransaction(_ txId: String) {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress else { return }
        markHandled(txId: txId.lowercased(), wallet: wallet)
    }

    // MARK: - Handled-tx persistence

    private func ensureHandledTxIdsLoaded(wallet: String) {
        guard handledLoadedForWallet != wallet else { return }
        // the last wallet's marks are written before its list leaves memory
        flushHandledSave()
        handledLoadedForWallet = wallet
        let stored = UserDefaults.standard.stringArray(forKey: handledTxIdsKey(wallet: wallet)) ?? []
        handledTxIdOrder = stored
        handledTxIds = Set(stored)
    }

    private func markHandled(txId: String, wallet: String) {
        ensureHandledTxIdsLoaded(wallet: wallet)
        guard handledTxIds.insert(txId).inserted else { return }
        handledTxIdOrder.append(txId)
        if handledTxIdOrder.count > Self.handledTxIdCap {
            let overflow = handledTxIdOrder.count - Self.handledTxIdCap
            for dropped in handledTxIdOrder.prefix(overflow) {
                handledTxIds.remove(dropped)
            }
            handledTxIdOrder.removeFirst(overflow)
        }
        scheduleHandledSave(wallet: wallet)
    }

    /// The handled list (up to 500 ids) is written a couple of seconds after the last mark, not
    /// on every message sent (audit 2026-11-27 B7); going to the background writes it at once.
    private func scheduleHandledSave(wallet: String) {
        handledDirtyWallet = wallet
        guard handledSaveTask == nil else { return }
        handledSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.handledSaveTask = nil
            self?.flushHandledSave()
        }
    }

    private func flushHandledSave() {
        handledSaveTask?.cancel()
        handledSaveTask = nil
        guard let wallet = handledDirtyWallet else { return }
        handledDirtyWallet = nil
        guard handledLoadedForWallet == wallet else { return }
        UserDefaults.standard.set(handledTxIdOrder, forKey: handledTxIdsKey(wallet: wallet))
    }
}

extension Notification.Name {
    /// Posted after own-address (spending) balances changed due to detected
    /// receive activity - an open Manage Addresses screen reloads on it.
    static let ownAddressActivity = Notification.Name("ownAddressActivity")
    /// Always-posted internal event for ANY UTXO activity on watched own addresses - including
    /// self-send change that never produces an `.ownAddressActivity` post (fast-path suppression)
    /// and regardless of the Address Activity notification setting. UserInfo carries the
    /// involved addresses under `AddressActivityNotifier.utxoActivityAddressesKey`.
    static let ownAddressUtxoActivity = Notification.Name("ownAddressUtxoActivity")
}

/// A send's leftover going to a fresh quantum-protected address of this account (owner, 2026-12-10). The push service
/// announces it as "Funds received" with the address, which read like money from someone else. Every send K submits
/// (`NodePoolService.submitTransaction`) is checked here first: an output to a change slot a send holds (the hot wallet's
/// `freshChangeAddressesInFlight`, Cold Storage's reserved change) is noted in the App Group, and the push extension words
/// that push "Leftover Kaspa Moved". `shared_own_change_v1`: "<txid>|<address>" -> when, 2 hours, the newest 200.
@MainActor
enum OwnChangeLedger {
    static let key = "shared_own_change_v1"

    static func holds(txId: String, address: String) -> Bool {
        let ledger = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier)?.dictionary(forKey: key) as? [String: Double]
        return ledger?["\(txId.lowercased())|\(address.lowercased())"] != nil
    }

    static func note(_ transaction: KaspaRpcTransaction) {
        let candidates = WalletManager.freshChangeAddressesInFlight
            .union(ColdStorageSendEngine.shared.reservedChangeAddresses)
        let change = candidates.filter { transaction.pays(to: $0) }
        guard !change.isEmpty,
              let defaults = UserDefaults(suiteName: SharedDataManager.appGroupIdentifier) else { return }
        let txId = KasiaTransactionBuilder.computeTransactionId(transaction).lowercased()
        let now = Date().timeIntervalSince1970
        var ledger = (defaults.dictionary(forKey: key) as? [String: Double]) ?? [:]
        ledger = ledger.filter { now - $0.value < 2 * 60 * 60 }
        for address in change { ledger["\(txId)|\(address)"] = now }
        if ledger.count > 200 {
            ledger = Dictionary(ledger.sorted { $0.value > $1.value }.prefix(200).map { ($0.key, $0.value) },
                                uniquingKeysWith: { first, _ in first })
        }
        defaults.set(ledger, forKey: key)
    }
}
