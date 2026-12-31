import Foundation
import CryptoKit
import P256K
import UIKit

/// Spending-chain address system: a second BIP44 *account* branch off the same wallet seed,
/// distinct from the identity/chatting address's account (see `WalletManager.deriveKeysFromSeed`,
/// account 0). Addresses are always re-derived live from the seed + index rather than persisted -
/// only the index bounds are stored, in UserDefaults scoped per wallet address (see
/// `currentSpendingAddressIndex`'s doc comment for why that, and not `Wallet`'s own
/// `spendingAddressIndex`/`maxSpendingAddressIndex` fields, is authoritative). Hidden-set and
/// per-address labels live in that same per-address UserDefaults scope.
///
/// Path: m/44'/111111'/1'/0/<index> (the identity address uses m/44'/111111'/0'/0/0 - same
/// purpose/coin type, a separate account index so it can't collide with the identity address,
/// same external/receive chain shape so gap-limit discovery behaves like normal BIP44 wallet
/// recovery).
///
/// Reconstructed after this file's original implementation was lost to a `git checkout` that
/// discarded uncommitted work early in development: rebuilt from every call site's exact usage, cross-checked against `Wallet`'s own
/// `spendingAddressIndex`/`maxSpendingAddressIndex`/`effective*` fields (which survived, since
/// they live in Models.swift, a file the bad checkout never touched) rather than guessed from
/// scratch. An initial guess (a change=1 branch under account 0) didn't match - this account-1
/// variant is the second attempt. If any spending-chain address was funded before this
/// reconstruction, verify its address still matches after rebuilding (the derivation path
/// chosen here is a standard-shaped BIP44 branch, but is a reconstruction, not guaranteed
/// byte-for-byte identical to what generated the original addresses).
extension WalletManager {

    // MARK: - Persisted bounds (UserDefaults, scoped per wallet - authoritative)

    /// Authoritative source is per-address-keyed UserDefaults, NOT `currentWallet`'s own
    /// `spendingAddressIndex`/`maxSpendingAddressIndex` fields - every path that reconstructs a
    /// `Wallet` from partial data (re-signing into a saved account via `SavedAccountSummary`,
    /// re-importing the same account's seed phrase, the key-repair branch in
    /// `reconcileWalletWithLocalKeyMaterialIfNeeded`) builds a bare `Wallet` whose spending
    /// fields default to nil/0 and then persists that to the single-slot Keychain wallet record,
    /// permanently losing this state if it were the only place it lived - which it used to be,
    /// and was the cause of "log out, log back in, spending addresses reset to just #0". Kept in
    /// sync on the Wallet struct too (`updateSpendingBounds` below) purely as a migration
    /// fallback for anyone who generated spending addresses before this fix - see
    /// `migrateSpendingBoundsIfNeeded()`.
    var currentSpendingAddressIndex: Int {
        persistedSpendingAddressIndex ?? currentWallet?.effectiveSpendingAddressIndex ?? 0
    }

    var maxSpendingAddressIndex: Int {
        // Legacy chain only. Neither a quantum primary nor a stored value in quantum space (never
        // legitimately written) may widen it: a million-long "legacy chain" froze every range
        // loop over it (the launch hang of 2026-10-20).
        let fallback = currentWallet?.effectiveMaxSpendingAddressIndex ?? 0
        let persisted = persistedMaxSpendingAddressIndex.flatMap { Self.isQuantumIndex($0) ? nil : $0 }
        let current = currentSpendingAddressIndex
        return max(persisted ?? fallback, current < Self.quantumIndexBase ? current : 0)
    }

    // MARK: - Quantum-safe chain bounds (KIP-22; see the Quantum-safe section below)

    /// Quantum addresses live in the same Int index space as the legacy chain, offset by this
    /// base, so every API that passes a spending index (send sources, coin control, labels,
    /// hidden set, the primary pointer) works for both chains unchanged. Index `base + n` is
    /// quantum chain index `n`.
    nonisolated static let quantumIndexBase = 1_000_000

    nonisolated static func isQuantumIndex(_ index: Int) -> Bool { index >= quantumIndexBase }

    /// The highest quantum chain index ever revealed; -1 before the first one.
    var maxQuantumAddressIndex: Int { quantumMaxIndex(owner: nil) }

    private func quantumMaxIndex(owner: String?) -> Int {
        guard let key = spendingDefaultsKey("qmaxIndex", owner: owner) else { return -1 }
        return (UserDefaults.standard.object(forKey: key) as? Int) ?? -1
    }

    private func setMaxQuantumAddressIndex(_ value: Int, owner: String? = nil) {
        guard let key = spendingDefaultsKey("qmaxIndex", owner: owner),
              value > quantumMaxIndex(owner: owner) else { return }
        RecentSpendingList.value = nil
        // The end passing over the Receive QR's slot, picked but not shown yet, doesn't list it.
        if let receiveKey = spendingDefaultsKey("receiveIndex", owner: owner),
           let receiveIndex = UserDefaults.standard.object(forKey: receiveKey) as? Int,
           receiveIndex > Self.quantumIndexBase + quantumMaxIndex(owner: owner),
           receiveIndex < Self.quantumIndexBase + value {
            setHiddenIndices(hiddenIndices(owner: owner).union([receiveIndex]), owner: owner)
        }
        UserDefaults.standard.set(value, forKey: key)
    }

    private var persistedSpendingAddressIndex: Int? {
        get {
            guard let key = spendingDefaultsKey("index") else { return nil }
            return UserDefaults.standard.object(forKey: key) as? Int
        }
        set {
            guard let key = spendingDefaultsKey("index") else { return }
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    private var persistedMaxSpendingAddressIndex: Int? {
        get {
            guard let key = spendingDefaultsKey("maxIndex") else { return nil }
            return UserDefaults.standard.object(forKey: key) as? Int
        }
        set {
            guard let key = spendingDefaultsKey("maxIndex") else { return }
            RecentSpendingList.value = nil
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    /// One-time-per-address migration for wallets that generated spending addresses before this
    /// fix: seeds UserDefaults from the just-loaded Wallet's own (Keychain-persisted) fields the
    /// first time this address is seen with no UserDefaults value yet, so the value survives even
    /// if a later reconstruction path resets the Wallet's own fields before this address's next
    /// genuine `setActiveSpendingAddress` call. No-op once
    /// UserDefaults already has a value for this address (including a legitimately-0 one). Called
    /// from `loadWallet()` right after `currentWallet` is set to the freshly-loaded record.
    func migrateSpendingBoundsIfNeeded() {
        guard let wallet = currentWallet else { return }
        if persistedSpendingAddressIndex == nil, let index = wallet.spendingAddressIndex {
            persistedSpendingAddressIndex = index
        }
        if persistedMaxSpendingAddressIndex == nil, let maxIndex = wallet.maxSpendingAddressIndex {
            persistedMaxSpendingAddressIndex = maxIndex
        }
    }

    /// Nothing about this account's other addresses was ever saved on this phone.
    var hasNoSpendingState: Bool {
        guard let first = spendingDefaultsKey("firstHiddenV1"), let list = spendingDefaultsKey("entries_cache") else { return false }
        return UserDefaults.standard.object(forKey: first) == nil && UserDefaults.standard.object(forKey: list) == nil
    }

    var owesDiscover: Bool {
        get { spendingDefaultsKey("discoverOwed").map { UserDefaults.standard.bool(forKey: $0) } ?? false }
        set {
            guard let key = spendingDefaultsKey("discoverOwed") else { return }
            if newValue { UserDefaults.standard.set(true, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
    }

    /// Address #1 stays off Manage Addresses until it holds something (owner, 2026-12-17: the list starts with just the
    /// Chatting Address): the regular chain always covers its first slot, so every account listed one nobody had added.
    /// Once per account, as it's signed in. Hidden by K, not the person, so Kaspa landing on it brings it back by itself
    /// (`getSpendingAddressList`), and it's the first one Add Address or Receive gives out. Left alone once it's been
    /// used, named, or picked for Tips From.
    func hideFirstAddressOnce() {
        guard !ChatOnly.isOn, let owner = currentWallet?.publicAddress,
              let key = spendingDefaultsKey("firstHiddenV1", owner: owner),
              !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        var hidden = hiddenIndices(owner: owner)
        guard !hidden.contains(0), spendingLabels[0] == nil, KaPostsTipSourceStore.shared.index != 0,
              !cachedSpendingAddressList().contains(where: { $0.index == 0 && ($0.everUsed || $0.balanceSompi > 0) }) else { return }
        hidden.insert(0)
        setHiddenIndices(hidden, owner: owner)
        addAutoHidden([0], owner: owner)
    }

    /// Whether K hid this slot by itself, and nothing has landed on it since.
    func isAutoHidden(_ index: Int) -> Bool { autoHiddenIndices(owner: nil).contains(index) }

    /// An account made on this phone, from the build that starts with no Address #1 on: nobody has ever seen that one, so it's the first
    /// given out, whatever else is or isn't known of it. On an older or imported account it may have been shared, so it never is
    /// (audit 2026-12-17 T-C, M9).
    func noteMadeHere() {
        if let key = spendingDefaultsKey("madeHere") { UserDefaults.standard.set(true, forKey: key) }
    }
    func isUnseenFirst(_ index: Int) -> Bool {
        guard index == 0, isAutoHidden(0), let key = spendingDefaultsKey("madeHere") else { return false }
        return UserDefaults.standard.bool(forKey: key)
    }

    private func updateSpendingBounds(index: Int? = nil, maxIndex: Int? = nil) async {
        guard var wallet = currentWallet else { return }
        if let index {
            wallet.spendingAddressIndex = index
            persistedSpendingAddressIndex = index
        }
        if let maxIndex {
            wallet.maxSpendingAddressIndex = maxIndex
            persistedMaxSpendingAddressIndex = maxIndex
        }
        try? await saveWalletOnly(wallet)
        currentWallet = wallet
    }

    // MARK: - Hidden-set / labels (UserDefaults, scoped per wallet - not part of Wallet itself)

    /// `owner` names the account explicitly (the Discover sweep, which must keep writing to the
    /// account it started for); nil = the current account.
    private func spendingDefaultsKey(_ suffix: String, owner: String? = nil) -> String? {
        guard let address = owner ?? currentWallet?.publicAddress else { return nil }
        return "kachat_spending_\(suffix)_\(address)"
    }

    private var hiddenSpendingIndices: Set<Int> {
        get { hiddenIndices(owner: nil) }
        set { setHiddenIndices(newValue, owner: nil) }
    }

    private func hiddenIndices(owner: String?) -> Set<Int> {
        guard let key = spendingDefaultsKey("hidden", owner: owner) else { return [] }
        return Set(UserDefaults.standard.array(forKey: key) as? [Int] ?? [])
    }

    private func setHiddenIndices(_ indices: Set<Int>, owner: String?) {
        guard let key = spendingDefaultsKey("hidden", owner: owner) else { return }
        UserDefaults.standard.set(Array(indices), forKey: key)
        RecentSpendingList.value = nil
    }

    // Receive addresses hidden only while they wait for their first payment (owner, 2026-11-28:
    // an empty receive address doesn't sit on Manage Addresses). Each comes back by itself once
    // it holds Kaspa (`getSpendingAddressList`); hiding or showing one by hand forgets it here.
    /// Slots K covered and hid by itself, never by the person (a chain raised past them): back on the list once they hold
    /// Kaspa, as waiting ones are (audit 2026-12-08-4 L26).
    private func autoHiddenIndices(owner: String?) -> Set<Int> {
        guard let key = spendingDefaultsKey("autoHidden", owner: owner) else { return [] }
        return Set(UserDefaults.standard.array(forKey: key) as? [Int] ?? [])
    }

    private func addAutoHidden(_ indices: [Int], owner: String?) {
        guard !indices.isEmpty, let key = spendingDefaultsKey("autoHidden", owner: owner) else { return }
        var set = autoHiddenIndices(owner: owner)
        set.formUnion(indices)
        UserDefaults.standard.set(Array(set).sorted(), forKey: key)
    }

    private func removeAutoHidden(_ indices: Set<Int>, owner: String?) {
        guard !indices.isEmpty, let key = spendingDefaultsKey("autoHidden", owner: owner) else { return }
        var set = autoHiddenIndices(owner: owner)
        set.subtract(indices)
        UserDefaults.standard.set(Array(set).sorted(), forKey: key)
    }

    private func waitingReceiveIndices(owner: String?) -> Set<Int> {
        guard let key = spendingDefaultsKey("receiveWaiting", owner: owner) else { return [] }
        return Set(UserDefaults.standard.array(forKey: key) as? [Int] ?? [])
    }

    private func setWaitingReceiveIndices(_ indices: Set<Int>, owner: String?) {
        guard let key = spendingDefaultsKey("receiveWaiting", owner: owner) else { return }
        if indices.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(Array(indices).sorted(), forKey: key)
        }
    }

    /// A fresh receive address handed out (Receive, a payment request, a swap's payout): revealed,
    /// so it's watched for payments, but hidden until something lands on it.
    func hideWaitingReceiveAddress(index: Int, owner: String? = nil) {
        hideWaitingReceiveAddresses([index], owner: owner)
    }

    /// `hideWaitingReceiveAddress` for several slots in one write of each set.
    func hideWaitingReceiveAddresses(_ indices: [Int], owner: String? = nil) {
        guard !indices.isEmpty, let owner = owner ?? currentWallet?.publicAddress else { return }
        var hidden = hiddenIndices(owner: owner)
        hidden.formUnion(indices)
        setHiddenIndices(hidden, owner: owner)
        var waiting = waitingReceiveIndices(owner: owner)
        waiting.formUnion(indices)
        setWaitingReceiveIndices(waiting, owner: owner)
        // its first payment rings and goes in the bell, even if it lands before the catch-up's
        // first look at it (that look would otherwise take the paid balance as its start)
        if owner == currentWallet?.publicAddress, indices.count <= 50 {
            AddressActivityNotifier.shared.noteFreshAddressesHandedOut(indices.compactMap { spendingAddress(at: $0) })
        }
        // the handed-out set keeps these slots from being recycled (Generate's hidden unused
        // rows), on both chains: Receive hands out quantum slots too
        var handedOut = handedOutReceiveIndices(owner: owner)
        let before = handedOut.count
        handedOut.formUnion(indices)
        if handedOut.count != before { setHandedOutReceiveIndices(handedOut, owner: owner) }
    }

    /// Raises the quantum chain's end to `value` (chain index, not public), every slot it newly
    /// covers revealed hidden as waiting (owner, 2026-12-01: "It should only add an address to my
    /// list if I explicitly added one"). Watched for payments, and back on the list by itself
    /// once one holds Kaspa (`getSpendingAddressList`). No-op when the end is already there.
    private func raiseQuantumChainEndHidden(to value: Int, owner: String) {
        let previous = quantumMaxIndex(owner: owner)
        guard value > previous else { return }
        setMaxQuantumAddressIndex(value, owner: owner)
        hideWaitingReceiveAddresses(((previous + 1)...value).map { Self.quantumIndexBase + $0 }, owner: owner)
    }

    // Every receive address ever handed out this way, kept after it stops waiting (Hide All,
    // a hide or show by hand): unpaid, it still reads unused on chain, and recycling it would
    // give the same address to a second payer (audit 2026-11-29). Removed with the account
    // (`kachat_spending_*`).
    /// A regular address given out by hand (copied, its QR shown, made with Generate, picked for a request): never handed
    /// out again as fresh, even once hidden (audit 2026-12-08-3 M14).
    func noteAddressHandedOut(_ address: String) {
        guard let owner = currentWallet?.publicAddress else { return }
        let wanted = address.lowercased()
        guard wanted != owner.lowercased() else { return }
        // from the derived-address cache and the held slots only: never a key read on the main thread for someone else's
        // QR (audit 2026-12-08-4 L24)
        var index: Int?
        for held in Self.freshRegularHolds.values where spendingAddress(atCachedIndex: held)?.lowercased() == wanted { index = held }
        if index == nil, let cacheKey = spendingAddressCacheKey() {
            index = DerivedAddressStore.addresses(cacheKey).first(where: { $0.value.lowercased() == wanted }).flatMap { Int($0.key) }
        }
        // a quantum address too, from the saved list (its index is `quantumIndexBase + n`, as Generate's checks read it):
        // one copied or shown, then hidden, never comes back as new (audit 2026-12-08-6 L21)
        if index == nil {
            index = cachedSpendingAddressList().first(where: { $0.address.lowercased() == wanted })?.index
        }
        guard let index else { return }
        noteIndexHandedOut(index, owner: owner)
    }

    /// A regular slot's address if it's in the derived-address cache, else nil (no keychain).
    private func spendingAddress(atCachedIndex index: Int) -> String? {
        guard let cacheKey = spendingAddressCacheKey() else { return nil }
        return DerivedAddressStore.addresses(cacheKey)[String(index)]
    }

    /// `noteAddressHandedOut` by slot.
    func noteIndexHandedOut(_ index: Int, owner: String? = nil) {
        guard let owner = owner ?? currentWallet?.publicAddress else { return }
        var handedOut = handedOutReceiveIndices(owner: owner)
        if handedOut.insert(index).inserted { setHandedOutReceiveIndices(handedOut, owner: owner) }
    }

    private func handedOutReceiveIndices(owner: String) -> Set<Int> {
        guard let key = spendingDefaultsKey("receiveHandedOut", owner: owner) else { return [] }
        return Set(UserDefaults.standard.array(forKey: key) as? [Int] ?? [])
    }

    private func setHandedOutReceiveIndices(_ indices: Set<Int>, owner: String) {
        guard let key = spendingDefaultsKey("receiveHandedOut", owner: owner) else { return }
        UserDefaults.standard.set(Array(indices).sorted(), forKey: key)
    }

    /// The live list, reused for 20 s for the same account (audit 2026-11-28 L12): address
    /// pickers (Buy's Choose an Address toggled, the swap steps) asked the node again on every
    /// appear. Screens that must be current (Manage Addresses, pull to refresh) still call
    /// `getSpendingAddressList()`.
    func recentSpendingAddressList(maxAge: TimeInterval = 20) async -> [SpendingAddressEntry] {
        let owner = currentWallet?.publicAddress
        if let snap = RecentSpendingList.value, snap.owner == owner, Date().timeIntervalSince(snap.at) < maxAge {
            return snap.entries
        }
        let entries = await getSpendingAddressList()
        // the account may have changed while it loaded
        if currentWallet?.publicAddress == owner {
            RecentSpendingList.value = (owner, Date(), entries)
        }
        return entries
    }

    // Snapshot of the last fully-loaded Manage Addresses list, persisted per wallet so the
    // screen can render INSTANTLY from cache while the live network refresh runs behind it.
    // Balances in the snapshot may be stale for a moment — the refresh replaces them.
    func cachedSpendingAddressList() -> [SpendingAddressEntry] {
        guard let key = spendingDefaultsKey("entries_cache"),
              let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([SpendingAddressEntry].self, from: data) else { return [] }
        return decoded
    }

    func storeSpendingAddressListCache(_ entries: [SpendingAddressEntry]) {
        // A row whose balance the last read couldn't learn carries a 0 that isn't a balance: it
        // stays out of the snapshot, so a later failed read reads it as unknown, not empty
        // (audit 2026-11-29).
        // by each row's own mark, never the last read's, which another may have replaced (audit 2026-12-08-5 L30)
        let known = entries.filter { $0.balanceUnknown != true }
        guard let key = spendingDefaultsKey("entries_cache"),
              let data = try? JSONEncoder().encode(known) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    /// The addresses whose balance the last `getSpendingAddressList()` of this account couldn't
    /// learn: the node read failed and no saved figure existed (audit 2026-11-29). Their rows
    /// carry 0, which must be shown as "--", and no total may count them.
    func unknownSpendingBalances() -> Set<String> {
        guard let owner = currentWallet?.publicAddress,
              let last = Self.lastUnknownSpendingBalances, last.owner == owner else { return [] }
        return last.addresses
    }

    private static var lastUnknownSpendingBalances: (owner: String, addresses: Set<String>)?

    private var spendingLabels: [Int: String] {
        get {
            guard let key = spendingDefaultsKey("labels"),
                  let data = UserDefaults.standard.data(forKey: key) else {
                return [:]
            }
            // Decoded once per change: address history rows ask for labels while drawing
            // (smoothness audit L5). Keyed by the stored bytes, so any write shows at once.
            if let cached = Self.spendingLabelsCache, cached.key == key, cached.data == data {
                return cached.labels
            }
            guard let decoded = try? JSONDecoder().decode([Int: String].self, from: data) else {
                return [:]
            }
            Self.spendingLabelsCache = (key, data, decoded)
            return decoded
        }
        set {
            guard let key = spendingDefaultsKey("labels"), let data = try? JSONEncoder().encode(newValue) else { return }
            UserDefaults.standard.set(data, forKey: key)
            RecentSpendingList.value = nil
        }
    }

    // MARK: - Per-UTXO labels

    /// Keyed by address + `"txId:index"` outpoint key.
    func setSpendingUtxoLabel(address: String, outpointKey: String, label: String?) {
        var labels = loadSpendingUtxoLabels(address: address)
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            labels.removeValue(forKey: outpointKey)
        } else {
            labels[outpointKey] = trimmed
        }
        guard let data = try? JSONEncoder().encode(labels) else { return }
        UserDefaults.standard.set(data, forKey: Self.spendingUtxoLabelsKey(for: address))
    }

    func loadSpendingUtxoLabels(address: String) -> [String: String] {
        guard let data = UserDefaults.standard.data(forKey: Self.spendingUtxoLabelsKey(for: address)),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return decoded
    }

    /// The one coin-label store: renaming a coin and Coin Control both use it (Cold Storage's
    /// labels were merged in by `RetiredFeatureCleanup.runOnceV5`).
    nonisolated static func spendingUtxoLabelsKey(for address: String) -> String {
        "kachat_spending_utxo_labels_" + address
    }

    // MARK: - Derivation

    /// Cache of derived spending ADDRESSES (never keys), persisted per wallet + network in
    /// `DerivedAddressStore` (a file each; the key is the store's name for the set).
    /// Two reasons:
    /// 1. Correctness — `spendingPrivateKey(at:)` needs the seed from the keychain, which can
    ///    transiently fail (cold launch / before protected data unlocks). Every caller that did
    ///    `currentSpendingAddress() ?? wallet.publicAddress` then briefly showed the CHATTING
    ///    address under the spending role until a later render resolved it — the "chatting
    ///    balance shows under spending then reverts" flicker. Addresses are deterministic, so a
    ///    cached value is always correct and never needs invalidation.
    /// 2. Speed — skips Secure Enclave decrypt + PBKDF2 + 5 HMAC derivations per lookup.
    // `@inline(never)`: Xcode 27.2's Swift 6.4.2 optimizer crashed ("consuming post-dominance
    // failure" in CopyPropagation) on this key's string interpolation inlined into
    // `sweepAddresses(inRange:account:)`, failing the Xcode Cloud archive (2026-11-24). A compiler
    // bug, not ours; keeping these out of line avoids it and costs nothing (they derive keys).
    @inline(never)
    private func spendingAddressCacheKey(owner: String? = nil) -> String? {
        guard let base = spendingDefaultsKey("derived_addresses", owner: owner) else { return nil }
        return "\(base)_\(SettingsViewModel.loadSettings().networkType.rawValue)"
    }

    /// Whether an address is this account's chatting address or one of its spending addresses
    /// derived on this phone (hidden ones too), from memory only: for screens deciding whether a
    /// coin event is theirs (audit 2026-12-10-2 M7).
    func isOwnHotAddress(_ address: String) -> Bool {
        let lowered = address.lowercased()
        if currentWallet?.publicAddress.lowercased() == lowered { return true }
        guard let key = spendingAddressCacheKey() else { return false }
        return DerivedAddressStore.addresses(key).values.contains { $0.lowercased() == lowered }
    }

    func spendingAddress(at index: Int) -> String? {
        guard index >= 0 else { return nil }
        let cacheKey = spendingAddressCacheKey()
        if let cacheKey, let address = DerivedAddressStore.address(cacheKey, index) {
            return address
        }
        if Self.isQuantumIndex(index) {
            guard let chainKey = quantumChainKey() else { return nil }
            return quantumAddress(at: index, chainKey: chainKey)
        }
        guard let privateKey = spendingPrivateKey(at: index) else { return nil }
        guard let publicKeyData = try? deriveSchnorrPublicKey(from: privateKey) else { return nil }
        let network = SettingsViewModel.loadSettings().networkType
        let address = KaspaAddress.fromPublicKey(publicKeyData, network: network).address
        if let cacheKey {
            DerivedAddressStore.store(cacheKey, index, address)
        }
        return address
    }

    func spendingPrivateKey(at index: Int) -> Data? {
        guard index >= 0 else { return nil }
        if Self.isQuantumIndex(index) {
            guard let chain = quantumChainKey() else { return nil }
            return deriveChildKey(from: chain, index: UInt32(index - Self.quantumIndexBase)).key
        }
        // m/44'/111111'/1'/0 (a separate account branch, not the identity's account 0), held a minute
        // (`DerivedNodeCache`): each call redid the Keychain unwrap and PBKDF2 (audit 2026-12-10-2 L11)
        guard let change = spendingChangeKey() else { return nil }
        return deriveChildKey(from: change, index: UInt32(index)).key
    }

    /// Derives the shared "change" node (m/44'/111111'/1'/0) once, for reuse across every index
    /// in a range - `spendingAddress(at:)`/`spendingPrivateKey(at:)` above each redo the expensive
    /// parts (Secure Enclave seed-phrase decrypt, PBKDF2-2048 mnemonic-to-seed, 4 HMAC-SHA512
    /// hardened derivations) from scratch per call, which is fine for a single lookup but was the
    /// dominant cost in `getSpendingAddressList()`/`discoverSpendingAddresses()` below calling one
    /// of those once per address - Manage Addresses' load time scaled with the number of revealed
    /// addresses for no reason, since only the final per-index derivation actually differs.
    private func spendingChangeKey() -> (key: Data, chainCode: Data)? {
        guard let owner = currentWallet?.publicAddress else { return nil }
        if let held = DerivedNodeCache.node(.spending, owner: owner) { return held }
        guard let node = deriveSpendingChangeKey() else { return nil }
        DerivedNodeCache.keep(node, .spending, owner: owner)
        return node
    }

    private func deriveSpendingChangeKey() -> (key: Data, chainCode: Data)? {
        guard let seedPhrase = try? getSeedPhrase() else { return nil }
        guard var seed = BIP39.shared.mnemonicToSeed(seedPhrase.phrase, passphrase: seedPhrase.passphrase ?? "") else { return nil }
        defer { seed.zeroOut() }
        let masterKey = deriveMasterKey(from: seed)
        let purpose = deriveChildKey(from: masterKey, index: 44 | 0x80000000)
        let coinType = deriveChildKey(from: purpose, index: 111111 | 0x80000000)
        let account = deriveChildKey(from: coinType, index: 1 | 0x80000000)
        return deriveChildKey(from: account, index: 0)
    }

    // MARK: - Quantum-safe chain derivation (KIP-22)
    //
    // Path m/22'/111111'/0'/0/<index> (KIP-0022). The address is the P2SH of the redeem script
    // `<x-only key> OP_CHECKSIG`, so the chain shows only a hash of the key until the address
    // spends - a quantum attacker reading addresses learns nothing. The P2SH script and address
    // come from the same helpers the .kachat registry uses on chain every day.

    /// The quantum chain node (m/22'/111111'/0'/0), one seed decrypt per call like
    /// `spendingChangeKey()`.
    private func quantumChainKey() -> (key: Data, chainCode: Data)? {
        guard let owner = currentWallet?.publicAddress else { return nil }
        if let held = DerivedNodeCache.node(.quantum, owner: owner) { return held }
        guard let node = deriveQuantumChainKey() else { return nil }
        DerivedNodeCache.keep(node, .quantum, owner: owner)
        return node
    }

    private func deriveQuantumChainKey() -> (key: Data, chainCode: Data)? {
        guard let seedPhrase = try? getSeedPhrase() else { return nil }
        guard var seed = BIP39.shared.mnemonicToSeed(seedPhrase.phrase, passphrase: seedPhrase.passphrase ?? "") else { return nil }
        defer { seed.zeroOut() }
        let masterKey = deriveMasterKey(from: seed)
        let purpose = deriveChildKey(from: masterKey, index: 22 | 0x80000000)
        let coinType = deriveChildKey(from: purpose, index: 111111 | 0x80000000)
        let account = deriveChildKey(from: coinType, index: 0 | 0x80000000)
        return deriveChildKey(from: account, index: 0)
    }

    /// The KIP-22 redeem script of a quantum index's key: `0x20 <x-only key> OP_CHECKSIG`.
    /// Spends push it after the signature; nil when the seed is unavailable this instant.
    func quantumRedeemScript(at index: Int) -> Data? {
        guard Self.isQuantumIndex(index), let privateKey = spendingPrivateKey(at: index),
              let publicKey = try? deriveSchnorrPublicKey(from: privateKey) else { return nil }
        return KachatNames.Codec.p2pkScript(publicKey)
    }

    /// Derives the quantum address at public index `base + n`, through the shared per-index
    /// address cache (same dictionary as the legacy chain: the index spaces cannot collide).
    @inline(never)
    private func quantumAddress(at index: Int, chainKey: (key: Data, chainCode: Data), owner: String? = nil) -> String? {
        guard Self.isQuantumIndex(index) else { return nil }
        let cacheKey = spendingAddressCacheKey(owner: owner)
        if let cacheKey, let address = DerivedAddressStore.address(cacheKey, index) {
            return address
        }
        let privateKey = deriveChildKey(from: chainKey, index: UInt32(index - Self.quantumIndexBase)).key
        guard let publicKeyData = try? deriveSchnorrPublicKey(from: privateKey) else { return nil }
        let redeem = KachatNames.Codec.p2pkScript(publicKeyData)
        guard let address = KachatNamesService.p2shAddress(script: KachatNames.Codec.p2shScript(redeem)) else { return nil }
        if let cacheKey {
            DerivedAddressStore.store(cacheKey, index, address)
        }
        return address
    }

    @inline(never)
    private func spendingAddress(at index: Int, changeKey: (key: Data, chainCode: Data), owner: String? = nil) -> String? {
        // legacy chain only: `changeKey` is m/44'/111111'/1'/0 - a quantum index goes through
        // `quantumAddress(at:chainKey:)` with the m/22' node
        guard index >= 0, !Self.isQuantumIndex(index) else { return nil }
        let cacheKey = spendingAddressCacheKey(owner: owner)
        if let cacheKey, let address = DerivedAddressStore.address(cacheKey, index) {
            return address
        }
        let privateKey = deriveChildKey(from: changeKey, index: UInt32(index)).key
        guard let publicKeyData = try? deriveSchnorrPublicKey(from: privateKey) else { return nil }
        let network = SettingsViewModel.loadSettings().networkType
        let address = KaspaAddress.fromPublicKey(publicKeyData, network: network).address
        if let cacheKey {
            DerivedAddressStore.store(cacheKey, index, address)
        }
        return address
    }

    // MARK: - Mutation

    /// Switches which spending address is "primary" - a pure pointer change, moves no funds.
    /// Also extends `maxSpendingAddressIndex` if this index hasn't been revealed yet.
    ///
    /// `owner`: the account a send started on (IOS-109 follow-up). A send that ends after the
    /// person switched accounts moves THAT account's primary, never the newly active one's;
    /// nothing is written once the account has been removed.
    func setActiveSpendingAddress(_ index: Int, owner: String? = nil) async {
        guard index >= 0 else { return }
        if let owner, owner != currentWallet?.publicAddress {
            guard accountStillSaved(owner) else { return }
            if Self.isQuantumIndex(index) {
                setMaxQuantumAddressIndex(index - Self.quantumIndexBase, owner: owner)
            } else if index > legacyMaxIndex(owner: owner) {
                await raiseLegacyMaxIndex(index, owner: owner)
            }
            if let key = spendingDefaultsKey("index", owner: owner) {
                UserDefaults.standard.set(index, forKey: key)
            }
            return
        }
        let changed = index != currentSpendingAddressIndex
        // a quantum index extends its own chain; the legacy max must never see base-space values
        let newMax = (!Self.isQuantumIndex(index) && index > maxSpendingAddressIndex) ? index : nil
        if Self.isQuantumIndex(index) { setMaxQuantumAddressIndex(index - Self.quantumIndexBase) }
        await updateSpendingBounds(index: index, maxIndex: newMax)
        // Let open screens (Manage Addresses) refresh which row is primary immediately -
        // a payment send rotates the primary through here, and without this the old primary's
        // row kept its stale star (and hid its Hide action) until the next full reload.
        if changed {
            NotificationCenter.default.post(name: .spendingPrimaryChanged, object: nil)
        }
    }

    /// Reveals a brand-new quantum-safe slot (KIP-22) and returns its public index - what
    /// "Generate New Address" makes from now on. Always extends the chain: a never-spent-from
    /// address is the whole point, so nothing is ever recycled here.
    /// nil when no slot could be checked: never one past the handed-out, in-flight and hidden checks (audit
    /// 2026-12-07-4 L17).
    @discardableResult
    func generateNextQuantumAddress() async -> Int? {
        // checked on chain first, like every other fresh quantum slot (IOS-101): a slot already
        // used elsewhere is skipped, never handed out as new. The probe awaits, so the account is
        // taken now and the slot is written to it, not to whichever is active later (IOS-109).
        guard let owner = currentWallet?.publicAddress else { return nil }
        // past every slot handed out and every send's change in flight, checked again after the probe (audit
        // 2026-12-07-2 L21: a send's change slot could be listed as new)
        guard let slot = await verifiedFreshQuantumSlot(skippingHandedOut: true, holdAsChange: false) else { return nil }
        let index = slot.index
        guard accountStillSaved(owner) else { return index }
        // slots skipped on the way (a send's change still out) stay hidden until paid: only the one asked for shows
        // (audit 2026-12-07-3 L13)
        raiseQuantumChainEndHidden(to: index - Self.quantumIndexBase - 1, owner: owner)
        setMaxQuantumAddressIndex(index - Self.quantumIndexBase, owner: owner)
        var hidden = hiddenIndices(owner: owner)
        if hidden.remove(index) != nil { setHiddenIndices(hidden, owner: owner) }
        return index
    }

    /// A fresh quantum slot AND its address, both from the account active when this was called -
    /// for change outputs, whose address must come from the same account the probe checked
    /// (IOS-109). A spend that started on that account keeps its change there even if another
    /// account is active by the time the probe returns. nil when the seed is unavailable.
    /// nil too when a slot's used-check couldn't be read: a payment request never hands out a slot it couldn't check
    /// (audit 2026-12-10-4 L5).
    func verifiedFreshQuantumSlot() async -> (index: Int, address: String)? {
        await verifiedFreshQuantumSlot(skippingHandedOut: false, holdAsChange: false, unknownIsTaken: true)
    }

    /// The probe awaits, and meanwhile a payment request (`reserveFreshSpendingAddresses`) or
    /// another send's change may take the same slot (audit 2026-12-01 L2). So after every await
    /// the slot is checked again - still past the chain's end, not a send's change in flight,
    /// and for a change claim not handed out this run (a request's preview) - and the next one
    /// is probed when it was taken. A change claim is held in flight in the same step as that
    /// check, with no await between them.
    private func verifiedFreshQuantumSlot(skippingHandedOut: Bool, holdAsChange: Bool,
                                          unknownIsTaken: Bool = false) async -> (index: Int, address: String)? {
        guard let owner = currentWallet?.publicAddress, let chainKey = quantumChainKey() else { return nil }
        var atLeast = 0
        for _ in 0..<20 {
            guard let index = await verifiedFreshQuantumIndex(owner: owner, chainKey: chainKey, atLeast: atLeast,
                                                              unknownIsTaken: unknownIsTaken) else { return nil }
            guard let address = quantumAddress(at: index, chainKey: chainKey, owner: owner) else { return nil }
            let key = Self.handedOutKey(owner: owner, index: index)
            if index < nextFreshQuantumIndex(owner: owner)
                || isFreshChangeInFlight(address)
                // once handed out (the 2026-12-07 build's Receive pointer, retired), never again (audit 2026-12-08-2 L18)
                // (the index is already the public one, quantumIndexBase + n: audit 2026-12-08-3)
                || handedOutReceiveIndices(owner: owner).contains(index)
                || (skippingHandedOut && Self.quantumSlotsHandedOut.contains(key)) {
                atLeast = max(index + 1, nextFreshQuantumIndex(owner: owner))
                continue
            }
            Self.quantumSlotsHandedOut.insert(key)
            if holdAsChange { Self.changeSlotsInFlight[address.lowercased()] = key }
            return (index, address)
        }
        return nil
    }

    /// `verifiedFreshQuantumSlot()` for a send's change, held as in flight until the send ends
    /// (`releaseFreshChange`). The chain's end only moves once the send is accepted, so until
    /// then a payment request reserving a fresh address would land on this same slot and the
    /// request address would also hold your change. Every change-slot caller pairs this with a
    /// `defer` release.
    func claimFreshChangeSlot() async -> (index: Int, address: String)? {
        await verifiedFreshQuantumSlot(skippingHandedOut: true, holdAsChange: true)
    }

    /// `claimFreshChangeSlot()` for a send that started on account `owner` (audit 2026-12-01-3
    /// S1). The slot and its address come from the account active when the claim starts, and a
    /// regular source's claim comes only after the send's coin reads: after a switch it would
    /// take the other account's slot, and the change would land there while
    /// `replaceSpendingAddress` replaced the source with an empty slot. So the claim refuses
    /// unless `owner` is still the active account; nothing has been broadcast by then. Once it
    /// starts, the probe keeps to the account and chain key it took (IOS-109), whatever is active
    /// when it returns.
    func claimFreshChangeSlot(owner: String?) async throws -> (index: Int, address: String)? {
        guard let owner, !owner.isEmpty, currentWallet?.publicAddress == owner else {
            AppLog.log("[WalletManager] Refused a change slot: the account changed during the send")
            throw KasiaError.networkError(AppLocalization.string("Not sent: you switched accounts before this went out."))
        }
        return await claimFreshChangeSlot()
    }

    /// The send that held this change slot ended. A slot it revealed is behind the chain's end
    /// by now; one it didn't (no change, a failed send) is free for the next change again, so it
    /// leaves the handed-out set too rather than leaving a gap in the chain.
    func releaseFreshChange(_ address: String?) {
        guard let address else { return }
        if let key = Self.changeSlotsInFlight.removeValue(forKey: address.lowercased()) {
            Self.quantumSlotsHandedOut.remove(key)
        }
    }

    func isFreshChangeInFlight(_ address: String) -> Bool {
        Self.changeSlotsInFlight[address.lowercased()] != nil
    }

    /// A send's change slot while the send is out: its address -> its handed-out key.
    private static var changeSlotsInFlight: [String: String] = [:]

    /// The change slots sends hold right now (lowercased), for `OwnChangeLedger`.
    static var freshChangeAddressesInFlight: Set<String> { Set(changeSlotsInFlight.keys) }

    /// Slots given to a send's change or a payment request in this run. A slot only joins the
    /// chain once its send is accepted, and until the chain shows it, a probe still calls it
    /// unused: this is what keeps the Receive QR off it meanwhile.
    private static var quantumSlotsHandedOut: Set<String> = []

    private static func handedOutKey(owner: String, index: Int) -> String { "\(owner):\(index)" }

    /// The probe for one account, taken when it starts (IOS-109, the sweep's rule from IOS-107):
    /// its slots are derived from that account's chain node and a used slot raises THAT
    /// account's chain end, even if another account is active when a probe returns. Once the
    /// account has been removed it writes nothing more.
    /// `atLeast`: start no lower than this slot (one just found taken by another claim).
    /// `unknownIsTaken`: a slot whose used-check couldn't be read gives nil (nothing handed out) instead of counting as
    /// fresh. Payment requests pass it: a request to an address already used elsewhere is what this check is for (audit
    /// 2026-12-10-4 L5). Change and Generate keep the old answer, so a send doesn't fail on a slow REST API.
    private func verifiedFreshQuantumIndex(owner: String, chainKey: (key: Data, chainCode: Data)?, atLeast: Int = 0,
                                           unknownIsTaken: Bool = false, nodeIsEnough: Bool = false) async -> Int? {
        var index = max(nextFreshQuantumIndex(owner: owner), atLeast)
        guard let chainKey else { return unknownIsTaken ? nil : index }
        for _ in 0..<20 {
            guard let address = quantumAddress(at: index, chainKey: chainKey, owner: owner) else { return unknownIsTaken ? nil : index }
            let used = await ChatService.shared.freshAddressUsedState(address, nodeIsEnough: nodeIsEnough)
            if used == nil, unknownIsTaken {
                AppLog.log("%@", "[WalletManager] Couldn't check a fresh slot for a payment request; not handing it out")
                return nil
            }
            guard used == true else { return index }
            AppLog.log("[WalletManager] Quantum slot %d already has history - skipping it", index - Self.quantumIndexBase)
            guard accountStillSaved(owner) else { return index + 1 }
            // used elsewhere (another device, before a restore): covered so it's never handed
            // out, but not listed while it's empty (owner, 2026-12-01)
            raiseQuantumChainEndHidden(to: index - Self.quantumIndexBase, owner: owner)
            index = max(nextFreshQuantumIndex(owner: owner), index + 1)
        }
        return index
    }

    func nextFreshQuantumIndex() -> Int {
        guard let owner = currentWallet?.publicAddress else { return Self.quantumIndexBase + maxQuantumAddressIndex + 1 }
        return nextFreshQuantumIndex(owner: owner)
    }

    /// One past the chain's end, and past the Receive QR's slot when that is further on: warming
    /// the QR picks a slot without listing it, so the chain's end doesn't cover it, and change or
    /// a request must never be handed the address the QR gives out.
    private func nextFreshQuantumIndex(owner: String) -> Int {
        let pastChainEnd = Self.quantumIndexBase + quantumMaxIndex(owner: owner) + 1
        guard let key = spendingDefaultsKey("receiveIndex", owner: owner),
              let receiveIndex = UserDefaults.standard.object(forKey: key) as? Int,
              receiveIndex >= pastChainEnd else { return pastChainEnd }
        return receiveIndex + 1
    }

    /// False once `owner` is neither the active account nor a saved one (it was removed).
    private func accountStillSaved(_ owner: String) -> Bool {
        currentWallet?.publicAddress == owner || savedAccounts.contains { $0.publicAddress == owner }
    }

    /// Which index the Receive QR is currently handing out. Persisted per wallet, and entirely
    /// separate from the primary: receiving and spending are different jobs, and the QR must not
    /// change which address a payment comes out of.
    private var receiveAddressIndex: Int? {
        get {
            guard let key = spendingDefaultsKey("receiveIndex") else { return nil }
            return UserDefaults.standard.object(forKey: key) as? Int
        }
        set {
            guard let key = spendingDefaultsKey("receiveIndex") else { return }
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    /// The address to show on the Receive QR: one that has never been used.
    ///
    /// Reusing an address across payments links them to each other and to you, so the QR must
    /// never hand out one that has already appeared on chain. Two rules, in order, both on the
    /// regular chain (owner, 2026-12-08: kUSDT is back, and a regular address takes it too):
    ///
    /// 1. The address it handed out last time, while that is still unused and no send's change
    ///    has been given it. It does NOT mint a new
    ///    address per tap - an unused address is still unused the second time you open the sheet,
    ///    and minting one per tap would balloon the address list and lengthen every future
    ///    gap-limit scan for no privacy gained.
    /// 2. Otherwise the lowest hidden regular slot confirmed unused, else a fresh one past
    ///    everything handed out and checked on chain, remembered as the receive pointer for next
    ///    time (`lowestUnusedRegularAddress`).
    ///
    /// The primary is never changed. Receiving and spending are separate jobs: which address a
    /// payment comes out of is not the QR's business, and moving it would make the balance under
    /// Spending mean something different from one tap to the next. Funds that arrive here are
    /// covered by the Total line on the same screen and by Manage Addresses.
    ///
    /// Returns nil when the keychain cannot derive an address at all. A probe that FAILS
    /// (used-ness unknown) keeps the current answer rather than rotating on a guess: rotating
    /// every time the network hiccups is how an address list fills with empty slots.
    ///
    /// `revealing`: the address is being shown (Receive Kaspa's QR is open), so it goes on the
    /// Manage Addresses list - extending the chain to it if needed, so its payment is watched.
    /// Without it (Profile warming the QR ahead of the tap) nothing about the list changes: an
    /// address appearing after Hide All with nobody having done anything was exactly that.
    func freshReceiveAddress(revealing: Bool = false) async -> String? {
        // The QR is for the account active now: an answer that comes back after a switch
        // belongs to the other account and is dropped, nothing written (IOS-109).
        guard let owner = currentWallet?.publicAddress else { return nil }
        // one resolve at a time, shared: Wallet's warm-up and the sheet's each took a fresh slot when the pointer was
        // paid, and the QR flipped between them (audit 2026-12-07-3 L14)
        // a warm-up still going finishes first, so the fresh look after it starts from its pointer
        // every warm-up, one started while this waited too: no fresh look starts beside one (audit 2026-12-07-4 L16).
        // Nothing awaits between the loop's end and the task being set below, so two can't both start.
        while revealing, let running = Self.receiveResolve, running.owner == owner, !running.fresh {
            _ = await running.task.value
            if Self.receiveResolve?.task == running.task { Self.receiveResolve = nil }
        }
        guard currentWallet?.publicAddress == owner else { return nil }
        let task: Task<(index: Int, address: String)?, Never>
        if let running = Self.receiveResolve, running.owner == owner, running.fresh || !revealing {
            task = running.task
        } else {
            task = Task { await self.chooseReceiveSlot(owner: owner, askFresh: revealing) }
            Self.receiveResolve = (owner, revealing, task)
        }
        let chosen = await task.value
        if Self.receiveResolve?.task == task { Self.receiveResolve = nil }
        guard let chosen, currentWallet?.publicAddress == owner else { return nil }
        if revealing {
            // watched for payments, but kept off Manage Addresses while it's empty: it shows the
            // moment something lands (owner, 2026-11-28)
            await revealSpendingAddress(at: chosen.index, owner: owner, shown: false)
        }
        return chosen.address
    }

    private static var receiveResolve: (owner: String, fresh: Bool, task: Task<(index: Int, address: String)?, Never>)?

    /// Receive > Kaspa (owner, 2026-12-12): a fresh quantum-resistant address, for Kaspa only (kUSDT can't be traded
    /// from one; Receive > kUSDT gives a regular address, `freshReceiveAddress`). As the regular one: the address handed
    /// out last time while it's still unused and no send's change, else a fresh slot past the quantum chain's end,
    /// checked on chain. Opening Receive doesn't use up a new address each time. Writes nothing: the screen shows it, then
    /// hands out exactly that one with `handOutQuantumReceive`. nil when none could be worked out or checked.
    func freshQuantumReceiveSlot() async -> (index: Int, address: String)? {
        guard let owner = currentWallet?.publicAddress, let chainKey = quantumChainKey(),
              let pointerKey = spendingDefaultsKey("quantumReceiveIndex", owner: owner) else { return nil }
        // Rule 1: last time's, at once, with nothing asked of the network (owner, 2026-12-12: it waited on a check every
        // open, and on cellular a failed check showed no address at all). Only a use this phone already knows of moves it
        // on; the network is asked when it's handed out (`handOutQuantumReceive`), as the regular Receive does.
        if let index = UserDefaults.standard.object(forKey: pointerKey) as? Int, Self.isQuantumIndex(index),
           let address = quantumAddress(at: index, chainKey: chainKey, owner: owner),
           !isFreshChangeInFlight(address),
           ChatService.shared.cachedSpendingAddressUsedState(address) != true {
            return (index, address)
        }
        // the one worked out ahead (the Wallet tab warms it), while nothing has taken it
        if let warm = Self.quantumReceiveWarm[owner],
           warm.index >= nextFreshQuantumIndex(owner: owner),
           !handedOutReceiveIndices(owner: owner).contains(warm.index),
           !isFreshChangeInFlight(warm.address) {
            return warm
        }
        // Rule 2: a fresh slot past the chain's end, checked on chain; an unanswered check doesn't stop it (a slot past
        // every one this account handed out), and the hand-out asks again
        guard let slot = await verifiedFreshQuantumSlot(skippingHandedOut: false, holdAsChange: false, unknownIsTaken: false),
              currentWallet?.publicAddress == owner else { return nil }
        Self.quantumReceiveWarm[owner] = slot
        return slot
    }

    /// `freshQuantumReceiveSlot`'s fresh slot, worked out ahead so Receive > Kaspa opens at once; by account.
    private static var quantumReceiveWarm: [String: (index: Int, address: String)] = [:]

    /// The address Receive > Kaspa showed, handed out now (a moment on screen, or copied): exactly that one, remembered
    /// for next time, watched for payments and hidden until one lands. Only if something else took it meanwhile (a
    /// payment request, a send's change) or it turned out used is another one handed out instead, and returned so the QR
    /// changes. An unanswered used-check keeps the one shown: re-probing lost it (review, 2026-12-12).
    /// What became of the address shown.
    enum QuantumHandOut {
        /// Handed out: the one shown, or another in its place (the QR changes to it).
        case handedOut(String)
        /// The one shown was taken or used, and no other could be checked: it must leave the screen.
        case shownLost
        /// Nothing done (an account switch, no keys): the one shown stays, tried again later.
        case notNow
    }

    func handOutQuantumReceive(_ slot: (index: Int, address: String)) async -> QuantumHandOut {
        guard let owner = currentWallet?.publicAddress, let chainKey = quantumChainKey(),
              let pointerKey = spendingDefaultsKey("quantumReceiveIndex", owner: owner),
              Self.isQuantumIndex(slot.index),
              quantumAddress(at: slot.index, chainKey: chainKey, owner: owner)?.lowercased() == slot.address.lowercased()
        else { return .notNow }
        func stillOurs() -> Bool {
            let pointer = UserDefaults.standard.object(forKey: pointerKey) as? Int
            let free = slot.index == pointer
                || (slot.index >= nextFreshQuantumIndex(owner: owner) && !handedOutReceiveIndices(owner: owner).contains(slot.index))
            return free && !isFreshChangeInFlight(slot.address)
        }
        var chosen = slot
        var keep = stillOurs() && ChatService.shared.cachedSpendingAddressUsedState(slot.address) != true
        if keep {
            let used = await ChatService.shared.freshAddressUsedState(slot.address, skipSessionCache: true)
            // checked again after the await: a payment request or a send's change may have taken it meanwhile
            keep = used != true && stillOurs()
        }
        if !keep {
            guard currentWallet?.publicAddress == owner else { return .notNow }
            guard let next = await verifiedFreshQuantumSlot(skippingHandedOut: false, holdAsChange: false, unknownIsTaken: false) else {
                return currentWallet?.publicAddress == owner ? .shownLost : .notNow
            }
            chosen = next
        }
        guard currentWallet?.publicAddress == owner else { return .notNow }
        UserDefaults.standard.set(chosen.index, forKey: pointerKey)
        await revealSpendingAddress(at: chosen.index, owner: owner, shown: false)
        return .handedOut(chosen.address)
    }

    /// `askFresh`: the pointer's use is asked of the network, not this session's answer, as it's about to be shown
    /// (audit 2026-12-07-2 M4). Warming the QR answers from what's known (audit 2026-12-07-3 L15: every Wallet
    /// appearance waited on the REST API); Kaspa landing marks an address used as it arrives.
    private func chooseReceiveSlot(owner: String, askFresh: Bool) async -> (index: Int, address: String)? {
        // Receive hands out REGULAR addresses again (owner, 2026-12-08, with kUSDT back; quantum-protected ones from
        // 2026-12-07): a regular address takes kUSDT as well as Kaspa, and a quantum-resistant one can't trade it, so
        // nobody ends up with tokens on one by mistake. Quantum-resistant addresses are made on purpose, in Manage
        // Addresses.
        // Rule 1: the pointer from last time, while it is still untouched, regular and not a send's change.
        if let index = receiveAddressIndex, !Self.isQuantumIndex(index), let address = spendingAddress(at: index),
           !isFreshChangeInFlight(address),
           // kUSDT lands at the covenant's address, never this one's history: an address holding it is used (audit
           // 2026-12-08 M3)
           !TokenWallet.shared.possibleHoldingIndices(of: .kusdt).contains(index),
           // kept unless it's known used: an answer the busy API couldn't give moved it on, under a camera pointed at it,
           // and the one copied was later handed out again (audit 2026-12-05 M2)
           await ChatService.shared.freshAddressUsedState(address, skipSessionCache: askFresh) != true,
           ChatService.shared.cachedSpendingAddressUsedState(address) != true {
            return (index, address)
        }
        // Rule 2: the lowest regular slot never used (recycling a hidden unused one), else a brand-new slot past the
        // chain's end and past every slot handed out.
        retireQuantumReceivePointer(owner: owner)
        let index = await lowestUnusedRegularAddress()
        guard currentWallet?.publicAddress == owner, let address = spendingAddress(at: index) else { return nil }
        receiveAddressIndex = index
        return (index, address)
    }

    /// On the regular (legacy, P2PK) chain: the lowest hidden regular slot confirmed unused (recycling un-hides it only
    /// once paid), else one past the chain's end and past every slot handed out.
    func lowestUnusedRegularAddress() async -> Int {
        let entries = await getSpendingAddressList().filter { !$0.isQuantum }.sorted { $0.index < $1.index }
        let unknown = unknownSpendingBalances()
        let holdsKusdt = TokenWallet.shared.possibleHoldingIndices(of: .kusdt)
        // kUSDT not looked up yet for this account: a hidden address may hold only kUSDT, so none is reused until it is,
        // and a fresh one past the end goes out instead (audit 2026-12-08-4 L27)
        let mayRecycle = TokenWallet.shared.holdingsKnown
        for entry in entries where mayRecycle || isUnseenFirst(entry.index) {
            guard entry.hidden, !holdsKusdt.contains(entry.index) else { continue }
            // the first slot, hidden by K itself (`hideFirstAddressOnce`): only one nobody has seen
            if entry.index == 0 || entry.isCurrent, !isUnseenFirst(entry.index) { continue }
            if entry.balanceSompi > 0 { continue }
            // a balance the read couldn't learn may not be 0 (audit 2026-11-29)
            if unknown.contains(entry.address) { continue }
            // handed out elsewhere and not yet paid: a waiting receive address, the Receive QR's slot, a fresh slot a
            // screen shows, a send's change still out (audit 2026-11-29)
            if isFreshIndexTaken(entry.index) || isFreshChangeInFlight(entry.address) { continue }
            if await ChatService.shared.freshAddressUsedState(entry.address) == false {
                // the probe awaited: something may have taken it meanwhile, Generate showing it included (audit 2026-12-08-3
                // L15)
                if isFreshIndexTaken(entry.index) || isFreshChangeInFlight(entry.address)
                    || !hiddenIndices(owner: currentWallet?.publicAddress).contains(entry.index) { continue }
                return entry.index
            }
        }
        // past the chain's end, checked on chain as every fresh hand-out is: a slot another device used is passed over
        // and covered by the chain (hidden), so nothing hands it out later (as the swap's payout, audit 2026-12-07-4 L15)
        // Held while it's checked, so no swap payout, kUSDT Receive, card buy or Generate takes it meanwhile, and taken
        // again after the check (audit 2026-12-08 M2).
        return await checkedFreshRegularIndex(for: .receive, excluding: holdsKusdt)
    }

    /// A fresh slot the chain says another device used: covered by the chain, so nothing hands it out again, and hidden as
    /// waiting (it shows once it holds Kaspa); slots it passes that were handed out elsewhere stay waiting too (audit
    /// 2026-12-08 L15: a plain-hidden one never showed when paid).
    func passOverUsedFreshSlot(_ index: Int, owner: String?) async {
        guard let owner, currentWallet?.publicAddress == owner else { return }
        let newlyCovered = index > maxSpendingAddressIndex
        await extendRegularChain(to: index)
        guard newlyCovered, currentWallet?.publicAddress == owner else { return }
        hideWaitingReceiveAddress(index: index, owner: owner)
    }

    /// The Receive pointer of the build that handed out quantum-protected addresses (2026-12-07): kept as handed out when
    /// it moves back to the regular chain, so an address once shown is never given out again.
    private func retireQuantumReceivePointer(owner: String) {
        guard let key = spendingDefaultsKey("receiveIndex", owner: owner),
              let pointer = UserDefaults.standard.object(forKey: key) as? Int,
              Self.isQuantumIndex(pointer) else { return }
        var handedOut = handedOutReceiveIndices(owner: owner)
        guard handedOut.insert(pointer).inserted else { return }
        setHandedOutReceiveIndices(handedOut, owner: owner)
    }

    // MARK: - Fresh slots handed out (audit 2026-11-29)

    // A "fresh" address could be handed out twice: Receive's QR, a swap's payout and Manage
    // Addresses' Generate each took the lowest hidden unused slot or one past the chain's end on
    // their own, so two of them could give out the same address before either was paid. Every
    // hand-out now skips the slots the others hold: receive addresses waiting for their first
    // payment (either chain), the Receive QR's pointer, and the regular slots held below (shown
    // on a screen, not yet revealed). Holds are in memory, one per purpose and account:
    // reopening the same screen gets the same address while it is still past the chain's end.

    /// Who holds a fresh regular slot: one at a time per purpose.
    enum FreshSlotPurpose: String {
        case cardBuy, kusdtReceive, trestlyOpen, swapPayout, receive, generate, kusdtGenerate
    }

    private static var freshRegularHolds: [String: Int] = [:]

    private static func freshHoldKey(owner: String, purpose: FreshSlotPurpose) -> String {
        "\(owner)|\(purpose.rawValue)"
    }

    /// Whether a slot (either chain) is already handed out: waiting for its first payment, the
    /// Receive QR's pointer, or held for a purpose (other than `except`).
    func isFreshIndexTaken(_ index: Int, owner: String? = nil, except purpose: FreshSlotPurpose? = nil) -> Bool {
        guard let owner = owner ?? currentWallet?.publicAddress else { return false }
        if waitingReceiveIndices(owner: owner).contains(index) { return true }
        if handedOutReceiveIndices(owner: owner).contains(index) { return true }
        // a send's change, still out (audit 2026-12-07-2 L21)
        if Self.changeSlotsInFlight.values.contains(Self.handedOutKey(owner: owner, index: index)) { return true }
        if let key = spendingDefaultsKey("receiveIndex", owner: owner),
           let pointer = UserDefaults.standard.object(forKey: key) as? Int, pointer == index { return true }
        let prefix = "\(owner)|"
        for (key, held) in Self.freshRegularHolds where held == index && key.hasPrefix(prefix) {
            if let purpose, key == Self.freshHoldKey(owner: owner, purpose: purpose) { continue }
            return true
        }
        return false
    }

    /// The same for Add Address, where Address #1 of a new account is free while only Receive's warm-up has it set aside: nobody has seen
    /// it, and Receive takes another (2026-12-17: the first address added was #2).
    func isTakenForAdding(_ index: Int) -> Bool {
        guard isFreshIndexTaken(index) else { return false }
        guard isUnseenFirst(index), let owner = currentWallet?.publicAddress, let key = spendingDefaultsKey("receiveIndex", owner: owner),
              UserDefaults.standard.object(forKey: key) as? Int == index,
              !waitingReceiveIndices(owner: owner).contains(index), !handedOutReceiveIndices(owner: owner).contains(index),
              !Self.freshRegularHolds.contains(where: { $0.key.hasPrefix("\(owner)|") && $0.value == index }),
              !Self.changeSlotsInFlight.values.contains(Self.handedOutKey(owner: owner, index: index)) else { return true }
        return false
    }
    /// Right before it's shown as added: Receive's warm-up starts over without it.
    func takeForAdding(_ index: Int) {
        guard isUnseenFirst(index), let key = spendingDefaultsKey("receiveIndex"), UserDefaults.standard.object(forKey: key) as? Int == index else { return }
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// One past the regular chain's end, past every slot already handed out (and `excluding`).
    func nextFreshRegularIndex(excluding: Set<Int> = [], except purpose: FreshSlotPurpose? = nil) -> Int {
        var index = maxSpendingAddressIndex + 1
        guard let owner = currentWallet?.publicAddress else { return index }
        // bounded, so a corrupt pointer or hold can never spin here
        for _ in 0..<1000 {
            guard excluding.contains(index) || isFreshIndexTaken(index, owner: owner, except: purpose) else { break }
            index += 1
        }
        return index
    }

    /// A fresh regular slot held for `purpose`: the one it already holds while that is still
    /// past the chain's end and not in `excluding`, else a new one past everything handed out.
    /// nil when no account is signed in.
    func holdFreshRegularIndex(for purpose: FreshSlotPurpose, excluding: Set<Int> = []) -> Int? {
        guard let owner = currentWallet?.publicAddress else { return nil }
        let key = Self.freshHoldKey(owner: owner, purpose: purpose)
        if let held = Self.freshRegularHolds[key], held > maxSpendingAddressIndex, !excluding.contains(held),
           !isFreshIndexTaken(held, owner: owner, except: purpose) {
            return held
        }
        let index = nextFreshRegularIndex(excluding: excluding, except: purpose)
        Self.freshRegularHolds[key] = index
        return index
    }

    /// The purpose no longer shows its fresh slot (its screen closed unused, or the slot was
    /// revealed and so is covered by the chain's end).
    func releaseFreshRegularIndex(for purpose: FreshSlotPurpose, owner: String? = nil) {
        guard let owner = owner ?? currentWallet?.publicAddress else { return }
        Self.freshRegularHolds.removeValue(forKey: Self.freshHoldKey(owner: owner, purpose: purpose))
    }

    /// Raises the regular chain's end to `index` (no-op when it's already covered). Slots it
    /// passes over that are handed out elsewhere (the Receive QR's pointer, a held slot) are
    /// revealed hidden, as receive addresses waiting for their first payment: watched, not listed
    /// empty, and never handed out again (audit 2026-11-29).
    func extendRegularChain(to index: Int) async {
        guard let owner = currentWallet?.publicAddress, !Self.isQuantumIndex(index),
              index > maxSpendingAddressIndex else { return }
        let covered = Array((maxSpendingAddressIndex + 1)..<index)
        let passed = covered.filter { isFreshIndexTaken($0, owner: owner) }
        await updateSpendingBounds(maxIndex: index)
        guard currentWallet?.publicAddress == owner else { return }
        // every other slot it covers is hidden too: one whose hold was let go meanwhile showed as an empty row (audit
        // 2026-12-08-3 L12); one that later holds Kaspa comes back on the list by itself (autoHidden, 2026-12-08-4 L26)
        let plain = covered.filter { !passed.contains($0) }
        if !plain.isEmpty {
            var hidden = hiddenIndices(owner: owner)
            hidden.formUnion(plain)
            setHiddenIndices(hidden, owner: owner)
            // hidden by K, not the person: shown again once paid (L26)
            addAutoHidden(plain, owner: owner)
        }
        for skipped in passed { hideWaitingReceiveAddress(index: skipped, owner: owner) }
    }

    /// Whether `address` belongs to the signed-in account where a payment target says it does:
    /// the Chatting Address (`spendingIndex` nil) or the regular spending address derived at
    /// `spendingIndex` (audit 2026-11-29: a card buy's target and a sale's refund address were
    /// used as given, so one carried over from another account would have been trusted).
    func isOwnRegularAddress(_ address: String, spendingIndex: Int?) -> Bool {
        guard let wallet = currentWallet else { return false }
        let wanted = address.lowercased()
        guard let spendingIndex else { return wallet.publicAddress.lowercased() == wanted }
        guard !Self.isQuantumIndex(spendingIndex), let derived = spendingAddress(at: spendingIndex) else { return false }
        return derived.lowercased() == wanted
    }

    /// Manage Addresses' Generate (regular): a new slot past the chain's end and past every slot
    /// handed out elsewhere, revealed and listed. Returns its index.
    func generateFreshRegularAddress() async -> Int? {
        // held while checked on chain, as every fresh hand-out: one another device used is passed over, and nothing else
        // hands out the slot meanwhile (audit 2026-12-08-2 L16)
        let owner = currentWallet?.publicAddress
        let index = await checkedFreshRegularIndex(for: .generate)
        // an account switch during the check: the other account's chain is never raised to this one's slot (audit
        // 2026-12-08-3 L11)
        guard owner != nil, currentWallet?.publicAddress == owner else { return nil }
        await extendRegularChain(to: index)
        return index
    }

    /// A fresh regular slot past the chain's end, held for `purpose` while each candidate is checked on chain; used ones
    /// are passed over. The hold is let go for the account it was taken for (audit 2026-12-08-2 L15).
    func checkedFreshRegularIndex(for purpose: FreshSlotPurpose, excluding: Set<Int> = []) async -> Int {
        var passed = excluding
        let owner = currentWallet?.publicAddress
        defer { releaseFreshRegularIndex(for: purpose, owner: owner) }
        for _ in 0..<20 {
            guard let index = holdFreshRegularIndex(for: purpose, excluding: passed),
                  let address = spendingAddress(at: index) else { break }
            let used = await ChatService.shared.freshAddressUsedState(address) == true
            guard currentWallet?.publicAddress == owner else { return index }
            if used {
                passed.insert(index)
                await passOverUsedFreshSlot(index, owner: owner)
                continue
            }
            // something took it while it was checked, or the chain grew past it
            if isFreshIndexTaken(index, owner: owner, except: purpose) || index <= maxSpendingAddressIndex {
                passed.insert(index)
                continue
            }
            return index
        }
        return nextFreshRegularIndex(excluding: passed)
    }

    // MARK: - Quantum spent-state (the shield)

    /// Quantum addresses this wallet has spent FROM: the spend put their key on chain for good,
    /// so the shield comes off (KIP-22). Marked the moment the app sends, and by the on-chain
    /// probe (`ChatService.quantumAddressSpentState`) for spends made elsewhere. Per wallet;
    /// never unmarked - a revealed key cannot be unrevealed.
    func markQuantumAddressSpent(_ address: String, owner: String? = nil) {
        // `owner`: the account whose address spent, when the caller started before an await
        // the person may have switched accounts across (IOS-109 follow-up)
        if let owner, !accountStillSaved(owner) { return }
        guard let key = spendingDefaultsKey("qspent", owner: owner) else { return }
        var spent = UserDefaults.standard.stringArray(forKey: key) ?? []
        let lowered = address.lowercased()
        guard !spent.contains(lowered) else { return }
        spent.append(lowered)
        UserDefaults.standard.set(spent, forKey: key)
    }

    func isQuantumAddressSpentLocally(_ address: String) -> Bool {
        guard let key = spendingDefaultsKey("qspent") else { return false }
        return (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(address.lowercased())
    }

    /// Reveals a specific index from the Address Visibility pager, extending the chain when the
    /// index is beyond the current max - intermediate newly-covered indices are marked hidden so
    /// checking ONE far-out row doesn't flood the main list with everything below it.
    ///
    /// `owner`: the account a send started on (IOS-109 follow-up) - its list gets the address
    /// even if another account is active when the send ends; nil = the current account.
    /// `shown: false`: revealed (so it's watched) but hidden, for a receive address waiting for
    /// its first payment; Manage Addresses lists any address holding Kaspa, hidden or not.
    func revealSpendingAddress(at index: Int, owner: String? = nil, shown: Bool = true) async {
        guard let owner = owner ?? currentWallet?.publicAddress, accountStillSaved(owner) else { return }
        var newlyCovered: [Int] = []
        // `shown: false` hides only a slot handed out now, or one already hidden: never an address
        // you can see (audit 2026-11-28 L1, M4)
        let wasHidden = hiddenIndices(owner: owner).contains(index)
        // slots past the end handed out elsewhere: hidden as waiting, as `extendRegularChain` does (audit 2026-12-08-4 L25)
        let regularEnd = legacyMaxIndex(owner: owner)
        var newlyRevealed = false
        if Self.isQuantumIndex(index) {
            let quantumIndex = index - Self.quantumIndexBase
            let currentMax = quantumMaxIndex(owner: owner)
            newlyRevealed = quantumIndex > currentMax
            if quantumIndex > currentMax {
                setMaxQuantumAddressIndex(quantumIndex, owner: owner)
                newlyCovered = ((currentMax + 1)..<quantumIndex).map { Self.quantumIndexBase + $0 }
            }
        } else {
            let currentMax = legacyMaxIndex(owner: owner)
            newlyRevealed = index > currentMax
            if index > currentMax {
                await raiseLegacyMaxIndex(index, owner: owner)
                if index - 1 > currentMax { newlyCovered = Array((currentMax + 1)..<index) }
            }
        }
        // read after the await above: the hidden set is written in one go for the same account
        var hidden = hiddenIndices(owner: owner)
        hidden.formUnion(newlyCovered)
        if shown { hidden.remove(index) }
        setHiddenIndices(hidden, owner: owner)
        if !shown, newlyRevealed || wasHidden { hideWaitingReceiveAddress(index: index, owner: owner) }
        let taken = newlyCovered.filter { !Self.isQuantumIndex($0) && $0 > regularEnd && isFreshIndexTaken($0, owner: owner) }
        for slot in taken { hideWaitingReceiveAddress(index: slot, owner: owner) }
        // the rest hidden by K, not the person: shown again once paid (L26)
        addAutoHidden(newlyCovered.filter { !taken.contains($0) }, owner: owner)
    }

    /// Reveals and returns `count` brand-new spending-chain slots in one step - used by Request
    /// Payment's Fresh Address. Indices start strictly past `maxSpendingAddressIndex`, and the max is
    /// bumped to cover them before returning, so: (a) they have never been revealed, funded, or
    /// offered before, and (b) no later payment-change address or reservation can ever land on
    /// the same index (`sendPaymentInternal`'s fresh change index and this both always start at
    /// max+1). The addresses are watched but stay off Manage Addresses until paid (hidden as
    /// waiting receive addresses, owner 2026-12-01).
    ///
    /// Returns an empty array (reserving nothing, bumping nothing) if derivation fails.
    /// `nodeIsEnough`: for a send to oneself, a node saying the slot is empty will do when no server can give its history.
    func reserveFreshSpendingAddresses(count: Int, nodeIsEnough: Bool = false) async -> [(index: Int, address: String)] {
        guard count > 0, let owner = currentWallet?.publicAddress, let chainKey = quantumChainKey() else { return [] }
        // Fresh addresses handed to someone else are exactly what the quantum chain is for
        // (KIP-22): never revealed, never funded, key hidden until they spend. Probe, addresses
        // and the raised chain end all belong to the account active at the start (IOS-109).
        // Past a slot a send's change holds right now (claimFreshChangeSlot): the chain's end
        // doesn't cover it until that send is accepted. Checked again after every probe's
        // await, with the chain's end, which another request may have moved meanwhile (L2).
        var found: Int?
        var atLeast = 0
        for _ in 0..<20 {
            // a slot that couldn't be checked is never reserved (audit 2026-12-10-4 L5)
            guard let index = await verifiedFreshQuantumIndex(owner: owner, chainKey: chainKey, atLeast: atLeast,
                                                              unknownIsTaken: true, nodeIsEnough: nodeIsEnough) else { return [] }
            guard let address = quantumAddress(at: index, chainKey: chainKey, owner: owner) else { return [] }
            // once handed out (the retired Receive pointer), never reserved: the request would go out on another
            // address than the one previewed (audit 2026-12-08-3 L14)
            if index < nextFreshQuantumIndex(owner: owner) || isFreshChangeInFlight(address)
                || handedOutReceiveIndices(owner: owner).contains(index) {
                atLeast = max(index + 1, nextFreshQuantumIndex(owner: owner))
                continue
            }
            found = index
            break
        }
        guard let found else { return [] }
        let base = found - Self.quantumIndexBase
        var result: [(index: Int, address: String)] = []
        for offset in 0..<count {
            let index = Self.quantumIndexBase + base + offset
            guard let address = quantumAddress(at: index, chainKey: chainKey, owner: owner) else { return [] }
            result.append((index: index, address: address))
            Self.quantumSlotsHandedOut.insert(Self.handedOutKey(owner: owner, index: index))
        }
        guard accountStillSaved(owner) else { return [] }
        // Watched from now on, but off Manage Addresses until something is paid to it, like
        // Receive's fresh address (owner, 2026-12-01: only an address you added yourself shows
        // empty). A slot it passes over (a send's change still in flight) is hidden the same
        // way; that send shows it if its change lands there.
        raiseQuantumChainEndHidden(to: base + count - 1, owner: owner)
        return result
    }

    /// Send Kaspa's Your Other Addresses > Fresh Address (owner, 2026-12-17): a quantum-protected address reserved for a
    /// send to yourself, off Manage Addresses until the Kaspa lands. The one reserved last is given again until a send
    /// uses it, so picking it and leaving uses nothing up. nil when none could be checked on chain.
    func freshSelfSendAddress() async -> String? {
        guard let owner = currentWallet?.publicAddress, let key = spendingDefaultsKey("selfSendFresh", owner: owner) else { return nil }
        if let saved = UserDefaults.standard.string(forKey: key) {
            // another phone with the same words may have used it since (audit 2026-12-26)
            let used = await ChatService.shared.freshAddressUsedState(saved, skipSessionCache: true, nodeIsEnough: true)
            guard currentWallet?.publicAddress == owner, let used else { return nil }
            if !used { return saved }
        }
        guard let fresh = await reserveFreshSpendingAddresses(count: 1, nodeIsEnough: true).first?.address,
              currentWallet?.publicAddress == owner else { return nil }
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }

    /// A send is going to it: the next one is another.
    func usedSelfSendAddress(_ address: String) {
        guard let key = spendingDefaultsKey("selfSendFresh"),
              UserDefaults.standard.string(forKey: key)?.lowercased() == address.lowercased() else { return }
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// The Discover sweep's own copy of the account it started for: that account's address and
    /// both chain nodes, taken once at the start (IOS-107). Every derivation and write of the
    /// sweep goes through it, so switching accounts mid-sweep can't send results to the other
    /// account; they still land in this one's keys.
    struct SpendingSweepAccount {
        let owner: String
        let changeKey: (key: Data, chainCode: Data)
        let chainKey: (key: Data, chainCode: Data)?
    }

    private func spendingSweepAccount() -> SpendingSweepAccount? {
        guard let owner = currentWallet?.publicAddress, let changeKey = spendingChangeKey() else { return nil }
        return SpendingSweepAccount(owner: owner, changeKey: changeKey, chainKey: quantumChainKey())
    }

    /// The sweep's results are dropped only if its account was removed meanwhile.
    private func sweepAccountStillSaved(_ account: SpendingSweepAccount) -> Bool {
        accountStillSaved(account.owner)
    }

    /// `spendingAddresses(inRange:)` for the sweep's account, from its own chain nodes.
    private func sweepAddresses(inRange range: Range<Int>, account: SpendingSweepAccount) -> [Int: String] {
        var result: [Int: String] = [:]
        for index in range {
            if Self.isQuantumIndex(index) {
                if let chainKey = account.chainKey,
                   let address = quantumAddress(at: index, chainKey: chainKey, owner: account.owner) {
                    result[index] = address
                }
            } else if let address = spendingAddress(at: index, changeKey: account.changeKey, owner: account.owner) {
                result[index] = address
            }
        }
        return result
    }

    /// An account's legacy chain end: the stored bound (never a quantum-space value), at least
    /// the primary pointer when it is on the legacy chain.
    private func legacyMaxIndex(owner: String) -> Int {
        if currentWallet?.publicAddress == owner { return maxSpendingAddressIndex }
        func stored(_ suffix: String) -> Int? {
            guard let key = spendingDefaultsKey(suffix, owner: owner),
                  let value = UserDefaults.standard.object(forKey: key) as? Int,
                  !Self.isQuantumIndex(value) else { return nil }
            return value
        }
        return max(stored("maxIndex") ?? 0, stored("index") ?? 0)
    }

    /// Raises an account's legacy chain end. The current account also keeps its Wallet record in
    /// step (`updateSpendingBounds`); another account gets the stored bound, which is what it
    /// reads first when it is loaded again.
    private func raiseLegacyMaxIndex(_ value: Int, owner: String) async {
        if currentWallet?.publicAddress == owner {
            await updateSpendingBounds(maxIndex: value)
        } else if let key = spendingDefaultsKey("maxIndex", owner: owner) {
            UserDefaults.standard.set(value, forKey: key)
        }
    }

    /// Derives the spending addresses for an arbitrary index range with a SINGLE seed decrypt
    /// (shared change-node key), reading/filling the persistent per-index address cache.
    /// Built for the Address Visibility pager's beyond-revealed pages: calling the public
    /// `spendingAddress(at:)` once per row re-did the Secure Enclave decrypt + PBKDF2 per
    /// index, which froze (or, on a transient keychain failure, blanked) a whole 50-row page.
    /// Returns an empty map when the seed is unavailable this instant - callers should treat
    /// that as "try again", never as "these indices don't exist".
    func spendingAddresses(inRange range: Range<Int>) -> [Int: String] {
        guard !range.isEmpty else { return [:] }
        // Serve fully-cached ranges without touching the keychain at all.
        var result: [Int: String] = [:]
        var missing: [Int] = []
        if let cacheKey = spendingAddressCacheKey() {
            let cached = DerivedAddressStore.addresses(cacheKey)
            for index in range {
                if let address = cached[String(index)] {
                    result[index] = address
                } else {
                    missing.append(index)
                }
            }
        } else {
            missing = Array(range)
        }
        guard !missing.isEmpty else { return result }
        let legacyMissing = missing.filter { !Self.isQuantumIndex($0) }
        let quantumMissing = missing.filter { Self.isQuantumIndex($0) }
        if !legacyMissing.isEmpty, let changeKey = spendingChangeKey() {
            for index in legacyMissing {
                if let address = spendingAddress(at: index, changeKey: changeKey) {
                    result[index] = address
                }
            }
        }
        if !quantumMissing.isEmpty, let chainKey = quantumChainKey() {
            for index in quantumMissing {
                if let address = quantumAddress(at: index, chainKey: chainKey) {
                    result[index] = address
                }
            }
        }
        return result
    }

    /// Which of this wallet's own addresses `address` is: "Chatting Address", or a spending
    /// address's name ("Address #3", or the name the person gave it). nil for anyone else's.
    /// Cheap enough for a view body: the address-to-index map is built once per account and
    /// address count (`spendingAddresses(inRange:)` serves it from its cache).
    func ownAddressLabel(for address: String) -> String? {
        let target = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty, let wallet = currentWallet?.publicAddress.lowercased() else { return nil }
        if target == wallet { return AppLocalization.string("Chatting Address") }
        let key = "\(wallet)|\(maxSpendingAddressIndex)|q\(maxQuantumAddressIndex)"
        if Self.ownAddressIndexCache?.key != key {
            var map: [String: Int] = [:]
            for (index, spending) in spendingAddresses(inRange: 0..<(max(0, maxSpendingAddressIndex) + 1)) {
                map[spending.lowercased()] = index
            }
            if maxQuantumAddressIndex >= 0 {
                let quantumRange = Self.quantumIndexBase..<(Self.quantumIndexBase + maxQuantumAddressIndex + 1)
                for (index, spending) in spendingAddresses(inRange: quantumRange) {
                    map[spending.lowercased()] = index
                }
            }
            Self.ownAddressIndexCache = (key, map)
        }
        guard let index = Self.ownAddressIndexCache?.map[target] else { return nil }
        let named = spendingLabels[index]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !named.isEmpty { return named }
        return String(format: AppLocalization.string("Address #%lld"), locale: AppLocalization.locale,
                      Int64(Self.addressNumber(forIndex: index)))
    }

    /// The name the person gave a spending address, if any (no default "Address #n").
    func spendingAddressLabel(index: Int) -> String? {
        let named = spendingLabels[index]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return named.isEmpty ? nil : named
    }

    /// The number people see for a spending address. The Chatting Address is #0, so the legacy
    /// chain's first slot shows as #1; the quantum chain has no chatting address and starts at #0.
    nonisolated static func addressNumber(forIndex index: Int) -> Int {
        isQuantumIndex(index) ? index - quantumIndexBase : index + 1
    }

    private static var ownAddressIndexCache: (key: String, map: [String: Int])?
    /// `spendingLabels`, decoded (smoothness audit L5).
    private static var spendingLabelsCache: (key: String, data: Data, labels: [Int: String])?

    /// Every spending address this phone has derived for the account `address` (either network
    /// encoding, either network), read from that account's derived-address cache - for a saved
    /// account that isn't the active one, whose seed isn't decrypted (IOS-083). An account
    /// never active since the cache existed has none here.
    func cachedSpendingAddresses(ofAccount address: String) -> [String] {
        var out: [String] = []
        for variant in Self.accountAddressVariants(address) {
            for network in NetworkType.allCases {
                let key = "kachat_spending_derived_addresses_\(variant)_\(network.rawValue)"
                out += DerivedAddressStore.addresses(key).values
            }
        }
        return out
    }

    /// Everything this phone keeps about an account's spending addresses, for an account being
    /// removed: the derived-address files, the `kachat_spending_*` settings (hidden, labels,
    /// indices, caches) and every one of its addresses' coin labels, on both encodings.
    func removeSpendingData(forAccount address: String) {
        let variants = Self.accountAddressVariants(address)
        let derived = cachedSpendingAddresses(ofAccount: address)
        let defaults = UserDefaults.standard
        for owned in derived + variants {
            defaults.removeObject(forKey: Self.spendingUtxoLabelsKey(for: owned))
            defaults.removeObject(forKey: "kachat_cold_storage_utxo_labels_" + owned)
        }
        let suffixes = variants.flatMap { ["_" + $0, "_" + $0.replacingOccurrences(of: ":", with: "_")] }
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix("kachat_spending_") && suffixes.contains(where: { key.hasSuffix($0) }) {
            defaults.removeObject(forKey: key)
        }
        for variant in variants {
            for network in NetworkType.allCases {
                DerivedAddressStore.remove("kachat_spending_derived_addresses_\(variant)_\(network.rawValue)")
            }
        }
    }

    /// One chain's addresses over `range` (all legacy or all quantum), for the current account:
    /// served from `DerivedAddressStore`, so the seed (Keychain read, Secure Enclave unwrap,
    /// PBKDF2) is decrypted only when some index isn't cached yet, and then once. nil when a miss
    /// needs the seed and it can't be read this instant - what a failed chain key always gave.
    private func cachedOrDerivedChainAddresses(in range: Range<Int>, quantum: Bool) -> [Int: String]? {
        var result: [Int: String] = [:]
        var missing: [Int] = []
        let cached = spendingAddressCacheKey().map { DerivedAddressStore.addresses($0) } ?? [:]
        for index in range {
            if let address = cached[String(index)] {
                result[index] = address
            } else {
                missing.append(index)
            }
        }
        guard !missing.isEmpty else { return result }
        if quantum {
            guard let chainKey = quantumChainKey() else { return nil }
            for index in missing {
                if let address = quantumAddress(at: index, chainKey: chainKey) { result[index] = address }
            }
        } else {
            guard let changeKey = spendingChangeKey() else { return nil }
            for index in missing {
                if let address = spendingAddress(at: index, changeKey: changeKey) { result[index] = address }
            }
        }
        return result
    }

    func allSpendingAddresses() -> [String] {
        // cache first: this runs on every Wallet tab appear and own-address UTXO event
        guard let legacy = cachedOrDerivedChainAddresses(in: 0..<(maxSpendingAddressIndex + 1), quantum: false) else { return [] }
        var out = legacy.keys.sorted().compactMap { legacy[$0] }
        let quantumMax = maxQuantumAddressIndex
        if quantumMax >= 0,
           let quantum = cachedOrDerivedChainAddresses(in: Self.quantumIndexBase..<(Self.quantumIndexBase + quantumMax + 1), quantum: true) {
            out += quantum.keys.sorted().compactMap { quantum[$0] }
        }
        return out
    }

    /// `allSpendingAddresses()` plus the chatting address, lowercased - MEMOIZED per account
    /// and chain lengths. The contract filter (`isKachatContractTransaction`) asks this per
    /// TRANSACTION while a sync runs, and the derivation behind `allSpendingAddresses()` is a
    /// seed decrypt plus one derivation per address, on the main actor: uncached, the launch
    /// catch-up sync pinned the main thread at the splash screen until the watchdog killed
    /// the app.
    func ownAddressSetLowercased() -> Set<String> {
        guard let wallet = currentWallet?.publicAddress.lowercased() else { return [] }
        let key = "\(wallet)|\(maxSpendingAddressIndex)|q\(maxQuantumAddressIndex)"
        if let cached = Self.ownAddressSetCache, cached.key == key { return cached.set }
        var set = Set(allSpendingAddresses().map { $0.lowercased() })
        set.insert(wallet)
        Self.ownAddressSetCache = (key, set)
        return set
    }

    private static var ownAddressSetCache: (key: String, set: Set<String>)?

    /// Hides (or shows) a spending address in Manage Addresses. Any address can be hidden -
    /// funded ones too: the person can start the list over from nothing (Address Visibility >
    /// Hide All). Nothing is lost: Profile's Manage Addresses total still counts hidden
    /// addresses, and Address Visibility brings any back.
    func setSpendingAddressHidden(index: Int, hidden: Bool) async -> Bool {
        // by hand either way: no longer one K hid while it waited for a payment
        var waiting = waitingReceiveIndices(owner: nil)
        if waiting.remove(index) != nil { setWaitingReceiveIndices(waiting, owner: nil) }
        // nor one K hid by itself (L26)
        removeAutoHidden([index], owner: nil)
        var current = hiddenSpendingIndices
        if hidden {
            current.insert(index)
        } else {
            current.remove(index)
        }
        hiddenSpendingIndices = current
        return true
    }

    /// Hides every revealed spending address at once (Address Visibility > Hide All): Manage
    /// Addresses then starts empty under the chatting address.
    func hideAllSpendingAddresses() {
        var hidden = Set(0...max(0, maxSpendingAddressIndex))
        if maxQuantumAddressIndex >= 0 {
            for i in 0...maxQuantumAddressIndex { hidden.insert(Self.quantumIndexBase + i) }
        }
        hiddenSpendingIndices = hidden
        // hidden by hand now: none comes back by itself when funded (audit 2026-11-28 L14)
        setWaitingReceiveIndices([], owner: nil)
        if let key = spendingDefaultsKey("autoHidden", owner: nil) { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// Manage Addresses' + > Hide Empty Used Addresses (owner, 2026-12-15): the ones given, for `owner`. Kaspa landing on
    /// one later brings it back by itself.
    func hideEmptySpendingAddresses(_ indices: Set<Int>, owner: String) {
        guard !indices.isEmpty, currentWallet?.publicAddress == owner else { return }
        var waiting = waitingReceiveIndices(owner: owner)
        if !waiting.isDisjoint(with: indices) {
            waiting.subtract(indices)
            setWaitingReceiveIndices(waiting, owner: owner)
        }
        setHiddenIndices(hiddenIndices(owner: owner).union(indices), owner: owner)
        addAutoHidden(Array(indices), owner: owner)
    }

    /// Read-only snapshot of the hidden set, so Manage Addresses can apply bulk
    /// visibility edits to its already-loaded rows instantly on sheet dismiss
    /// (before the full balance/used reload finishes).
    func hiddenSpendingIndexSet() -> Set<Int> {
        hiddenSpendingIndices
    }

    func setSpendingAddressLabel(index: Int, label: String) {
        var labels = spendingLabels
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            labels.removeValue(forKey: index)
        } else {
            labels[index] = trimmed
        }
        spendingLabels = labels
    }

    /// One account's address names, by index (`spendingLabels` is the active account's).
    private func storedSpendingLabels(owner: String) -> [Int: String] {
        guard let key = spendingDefaultsKey("labels", owner: owner),
              let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([Int: String].self, from: data) else { return [:] }
        return decoded
    }

    private func setStoredSpendingLabels(_ labels: [Int: String], owner: String) {
        guard let key = spendingDefaultsKey("labels", owner: owner),
              let data = try? JSONEncoder().encode(labels) else { return }
        UserDefaults.standard.set(data, forKey: key)
        RecentSpendingList.value = nil
    }

    // MARK: - Change replaces the address it left (owner, 2026-12-01)

    /// A send emptied a spending address and its change went to a brand-new one (owner,
    /// 2026-12-01: "It should only add an address to my list if I explicitly added one"): the
    /// new address takes the old one's place on Manage Addresses. The new one is shown and becomes
    /// the primary when the old one was; the old one is hidden as a receive address waiting for a
    /// payment, so Kaspa landing on it later brings it back (`getSpendingAddressList`), and the
    /// new one takes its name when it has none. Call once the send is accepted, for the account it
    /// was sent from (`owner`), never on an unknown outcome. The Chatting Address is never a
    /// spending index, so it's never hidden here.
    ///
    /// The old one stays shown (audit 2026-12-01-3 S3) when it holds a .kachat name (covenant
    /// coins, never in its own UTXO list, so the send's "emptied" can't see them), or when a fresh read
    /// of `oldAddress` still finds Kaspa on it beyond `spentOutpoints` and the coins sends from
    /// this app hold (a coin that arrived meanwhile). A read that fails leaves the hide to the
    /// waiting set: a reserved coin whose send never lands is unreserved after its time and
    /// brings the address back on the next live read.
    func replaceSpendingAddress(_ oldIndex: Int, with newIndex: Int, owner: String,
                                oldAddress: String? = nil, spentOutpoints: Set<String> = []) async {
        guard oldIndex != newIndex, oldIndex >= 0, newIndex >= 0, accountStillSaved(owner) else { return }
        // the old address as the send knew it; derived here only for the active account
        let sourceAddress = oldAddress ?? (currentWallet?.publicAddress == owner ? spendingAddress(at: oldIndex) : nil)
        await revealSpendingAddress(at: newIndex, owner: owner)
        guard accountStillSaved(owner) else { return }
        var hidesOld = !mustKeepReplacedAddressShown(oldIndex, address: sourceAddress, owner: owner)
        if hidesOld, let sourceAddress,
           let fresh = try? await NodePoolService.shared.getUtxosByAddresses([sourceAddress]) {
            // the send's own inputs and every coin a send from this app holds count as gone (the
            // node lists them until the spend is in a block); anything else is Kaspa still there
            let chat = ChatService.shared
            if !fresh.isEmpty, !chat.sendEmptiesSource(listed: fresh, spentOutpoints: spentOutpoints) {
                AppLog.log("[WalletManager] Replaced address still holds Kaspa: kept shown")
                hidesOld = false
            }
        }
        guard accountStillSaved(owner) else { return }
        if hidesOld {
            var labels = storedSpendingLabels(owner: owner)
            let oldName = labels[oldIndex]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let newName = labels[newIndex]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !oldName.isEmpty, newName.isEmpty {
                labels[newIndex] = oldName
                setStoredSpendingLabels(labels, owner: owner)
            }
        }
        // Hidden as waiting, not as by hand (audit 2026-12-01-3 S3): a deposit, or a coin whose
        // send never landed, brings it back by itself. The new one is shown, so not waiting.
        var waiting = waitingReceiveIndices(owner: owner)
        let waitingBefore = waiting
        waiting.remove(newIndex)
        var hidden = hiddenIndices(owner: owner)
        if hidesOld {
            hidden.insert(oldIndex)
            waiting.insert(oldIndex)
        }
        hidden.remove(newIndex)
        setHiddenIndices(hidden, owner: owner)
        if waiting != waitingBefore { setWaitingReceiveIndices(waiting, owner: owner) }
        // the primary goes with the coins rather than staying on a hidden, empty address
        let primaryKey = spendingDefaultsKey("index", owner: owner)
        let primary = currentWallet?.publicAddress == owner
            ? currentSpendingAddressIndex
            : primaryKey.flatMap { UserDefaults.standard.object(forKey: $0) as? Int }
        if primary == oldIndex {
            await setActiveSpendingAddress(newIndex, owner: owner)
        }
        if currentWallet?.publicAddress == owner {
            NotificationCenter.default.post(name: .spendingPrimaryChanged, object: nil)
        }
    }

    /// Whether a source a send emptied must stay on Manage Addresses (audit 2026-12-01-3 S3), as
    /// Manage Addresses' one-time tidy keeps them: it holds a .kachat name. Only what's on the
    /// phone is read, no lookup: the name from the saved identity and Your Usernames' saved names
    /// (an in-grace or just-lapsed one keeps it too).
    private func mustKeepReplacedAddressShown(_ index: Int, address: String?, owner: String) -> Bool {
        // only a regular (P2PK) address holds a name
        guard !Self.isQuantumIndex(index) else { return false }
        if let address, let key = KachatNamesRegistry.keyOf(address) {
            if KachatNamesRegistry.shared.cachedIdentityLabelWithoutLookup(for: address) != nil { return true }
            for saved in [KachatOwnedNamesCache.load(owner), KachatOwnedNamesCache.load(address)] {
                if saved?.names.contains(where: { $0.owner == key }) == true { return true }
            }
        }
        // kUSDT (covenant coins, never in its own UTXO list): known only for the active account, so another's stays
        guard currentWallet?.publicAddress == owner else { return true }
        return TokenWallet.shared.possibleHoldingIndices(of: .kusdt).contains(index)
    }

    // MARK: - One-time tidy of empty used addresses (owner, 2026-12-01)

    /// Whether this account's one-time tidy (`hideEmptyUsedAddressesOnce`) is still to run.
    func needsEmptyUsedAddressCleanup() -> Bool {
        guard let key = spendingDefaultsKey("autoCleanupV1") else { return false }
        return !UserDefaults.standard.bool(forKey: key)
    }

    /// Once per account (owner, 2026-12-01): Manage Addresses had filled with addresses K added by
    /// itself (old send change, old requests). Every shown spending address that is used and
    /// holds nothing is hidden, except `keep` (the primary, Tips From: the caller's). `entries` must carry known balances and used states: the caller
    /// leaves out every row whose balance or use it couldn't learn. Reversible in Address
    /// Visibility. Returns the indices hidden; marks the tidy done for `owner` either way.
    @discardableResult
    func hideEmptyUsedAddressesOnce(_ entries: [SpendingAddressEntry], keep: Set<Int>, owner: String) -> Set<Int> {
        guard currentWallet?.publicAddress == owner,
              let key = spendingDefaultsKey("autoCleanupV1", owner: owner),
              !UserDefaults.standard.bool(forKey: key) else { return [] }
        var keep = keep
        keep.insert(currentSpendingAddressIndex)
        let targets = Set(entries.filter { entry in
            !entry.hidden && entry.everUsed && entry.balanceSompi == 0 && !keep.contains(entry.index)
        }.map(\.index))
        if !targets.isEmpty {
            var hidden = hiddenIndices(owner: owner)
            hidden.formUnion(targets)
            setHiddenIndices(hidden, owner: owner)
            AppLog.log("[WalletManager] Tidy: hid %d empty used addresses", targets.count)
        }
        UserDefaults.standard.set(true, forKey: key)
        return targets
    }

    /// Live-derived list of every revealed spending address (0...maxSpendingAddressIndex),
    /// with current balances. `everUsed` is left at its default (false) - callers that need it
    /// check history separately (`ChatService.spendingAddressUsedState`).
    func getSpendingAddressList() async -> [SpendingAddressEntry] {
        let maxIndex = maxSpendingAddressIndex
        let activeIndex = currentSpendingAddressIndex
        var hidden = hiddenSpendingIndices
        let owner = currentWallet?.publicAddress
        let labels = spendingLabels

        // from the derived-address cache, the seed only for misses; all before the first await,
        // so every address is the account this load started for
        var addressesByIndex = cachedOrDerivedChainAddresses(in: 0..<(maxIndex + 1), quantum: false) ?? [:]
        let quantumMax = maxQuantumAddressIndex
        if quantumMax >= 0,
           let quantum = cachedOrDerivedChainAddresses(in: Self.quantumIndexBase..<(Self.quantumIndexBase + quantumMax + 1), quantum: true) {
            addressesByIndex.merge(quantum) { current, _ in current }
        }

        var balanceByAddress: [String: UInt64] = [:]
        var unknownBalances: Set<String> = []
        // Addresses a live read found Kaspa on beyond the coins sends from this app hold: what
        // brings a waiting address back. A source `replaceSpendingAddress` just hid still lists
        // the coins its send spent until that is in a block, and a saved figure is no news of a
        // deposit (audit 2026-12-01-3 S3).
        var liveFunded: Set<String> = []
        if let allRead = try? await NodePoolService.shared.getUtxosByAddressesSourced(Array(addressesByIndex.values)),
           case let allUtxos = allRead.utxos {
            let chat = ChatService.shared
            let now = Date()
            for utxo in allUtxos {
                balanceByAddress[utxo.address] = (balanceByAddress[utxo.address] ?? 0).addingSaturated(utxo.amount)
                if utxo.amount > 0, (chat.reservedMessageOutpoints[chat.outpointKey(utxo.outpoint)] ?? .distantPast) <= now {
                    liveFunded.insert(utxo.address)
                }
            }
            // a read a node answered: every address it didn't list holds nothing. The REST API alone can lag a new coin,
            // so there an address it didn't list keeps its saved figure, else is unknown (audit 2026-12-08-3 L16)
            // told by the read itself, never a shared flag another read may have cleared (audit 2026-12-08-5 L29)
            if allRead.fromRest {
                let saved = Dictionary(cachedSpendingAddressList().map { ($0.address, $0.balanceSompi) }, uniquingKeysWith: { first, _ in first })
                for address in addressesByIndex.values where balanceByAddress[address] == nil {
                    // only a saved 0 stands: a figure above it is coins REST stopped listing, so spent (audit 2026-12-08-4 M4)
                    if saved[address] == 0 { balanceByAddress[address] = 0 } else { unknownBalances.insert(address) }
                }
            } else {
                for address in addressesByIndex.values where balanceByAddress[address] == nil {
                    balanceByAddress[address] = 0
                }
            }
        } else {
            // A failed read says nothing about the balances: what was last saved stands, rather
            // than every row showing 0 and Manage Addresses saving those zeros over it.
            for entry in cachedSpendingAddressList() {
                balanceByAddress[entry.address] = entry.balanceSompi
            }
            // and an address with no saved figure is unknown, never 0 (audit 2026-11-29)
            unknownBalances = Set(addressesByIndex.values.filter { balanceByAddress[$0] == nil })
        }
        if let owner, currentWallet?.publicAddress == owner {
            Self.lastUnknownSpendingBalances = (owner, unknownBalances)
        }

        // a receive address K hid while it waited: back on the list once it holds Kaspa
        if let owner, currentWallet?.publicAddress == owner {
            var waiting = waitingReceiveIndices(owner: owner)
            let funded = waiting.filter { liveFunded.contains(addressesByIndex[$0] ?? "") }
            if !funded.isEmpty {
                waiting.subtract(funded)
                setWaitingReceiveIndices(waiting, owner: owner)
                var stored = hiddenIndices(owner: owner)
                stored.subtract(funded)
                setHiddenIndices(stored, owner: owner)
                hidden.subtract(funded)
            }
            // and one K hid by itself, covering it (audit 2026-12-08-4 L26)
            let autoFunded = autoHiddenIndices(owner: owner).filter { liveFunded.contains(addressesByIndex[$0] ?? "") }
            if !autoFunded.isEmpty {
                removeAutoHidden(autoFunded, owner: owner)
                var stored = hiddenIndices(owner: owner)
                stored.subtract(autoFunded)
                setHiddenIndices(stored, owner: owner)
                hidden.subtract(autoFunded)
            }
        }

        return addressesByIndex.keys.sorted().map { index in
            let address = addressesByIndex[index] ?? ""
            return SpendingAddressEntry(
                index: index,
                address: address,
                balanceSompi: balanceByAddress[address] ?? 0,
                isCurrent: index == activeIndex,
                everUsed: false,
                label: labels[index],
                balanceUnknown: unknownBalances.contains(address) ? true : nil,
                hidden: hidden.contains(index)
            )
        }
    }

    /// Where a discovery scan currently is, so a UI can count up instead of showing an unmoving
    /// spinner for the half-minute a gap-limit walk takes.
    struct SpendingDiscoveryProgress: Equatable {
        let checkingIndex: Int
        let foundCount: Int
    }

    /// Swept whatever the gaps, so a run of empty addresses can never end the scan early.
    static let spendingDeepScanFloor = 1000
    /// Hard stop, so the scan always terminates.
    static let maxSpendingScanIndex = 5000
    /// Addresses per bulk UTXO request.
    static let spendingScanBatchSize = 100
    /// KNS has no bulk endpoint, so domain ownership is only probed this far in.
    static let spendingKnsProbeDepth = 200

    /// Scan for spending addresses worth surfacing. Extends `maxSpendingAddressIndex` to cover
    /// the highest match. Returns how many addresses were FOUND, not the new bound.
    ///
    /// An address is worth surfacing when it HOLDS SOMETHING - a balance, or a KNS domain - not
    /// when it has transaction history. History still decides the "Unused" badge on a row (address
    /// reuse is a privacy problem), but every address ever touched and emptied is not what this
    /// list is for.
    ///
    /// The walk starts at index 0, never at the stored high-water mark, because the answer
    /// CHANGES: an address that was empty last month can hold a balance today, and a scan starting
    /// past it would never look again.
    ///
    /// ## Why this is not a gap-limit walk any more
    ///
    /// It was: one UTXO request per address, stop after 20 consecutive empties. That design
    /// cannot find what it is asked to find. A wallet with a balance at index 291 and any run of
    /// 20 empty addresses before it - which is ordinary, since a spending chain reveals addresses
    /// it never funds - ended the scan in the twenties and reported nothing, every time, with no
    /// way for the reader to make it look further.
    ///
    /// So it sweeps a floor of `spendingDeepScanFloor` indices whatever the gaps, in batches of
    /// `spendingScanBatchSize`. `getUtxosByAddresses` has always taken an array; asking it for
    /// one address at a time is what made this hundreds of round trips. Batched, it is both
    /// thorough and far faster than the walk it replaces. Past the floor it keeps going while
    /// something is still turning up, and stops for good at `maxSpendingScanIndex`.
    ///
    /// A balance read that fails is never taken for "nothing funded": the part it covered is left
    /// as it was (nothing hidden, nothing matched), the sweep stops there, and
    /// `onBalancesUnavailable` is called so the screen can say the scan didn't finish rather than
    /// "nothing found".
    @discardableResult
    func discoverSpendingAddresses(
        gapLimit: Int = 60,
        onProgress: (@MainActor (SpendingDiscoveryProgress) -> Void)? = nil,
        onBalancesUnavailable: (@MainActor () -> Void)? = nil
    ) async -> Int {
        // The sweep belongs to the account it started for (IOS-107, owner's choice): its address
        // and chain nodes are taken now, and every derivation and write below goes to that
        // account even if another one is active by the time an await returns. Results are
        // dropped only if the account was removed meanwhile.
        guard let account = spendingSweepAccount() else { return 0 }

        var lastMatchIndex = -1
        var matchCount = 0
        var matchedIndices: Set<Int> = []
        // A balance read failed: what it covered is unknown, not empty.
        var balancesUnavailable = false

        // The balances were already batched; KNS was not. It was asked about the first two hundred
        // addresses ONE AT A TIME, and a KNS lookup measures a third to two thirds of a second -
        // a minute or two of sequential HTTP that no amount of batching the balances touches.
        //
        // `AddressActivityService` answers "was this address ever used" for the whole window in a
        // handful of requests, so balances and KNS are both asked only about the addresses the
        // chain says were actually touched. Neither a balance nor a domain can sit on an address
        // that has never been touched, so the filter loses nothing.
        let window = 0..<Self.spendingDeepScanFloor
        let derivedWindow = sweepAddresses(inRange: window, account: account)
        var orderedWindow = window.compactMap { index in derivedWindow[index].map { (index, $0) } }
        // It stopped before the used addresses did: said, never "nothing found" (audit 2026-12-31).
        var stoppedEarly = false
        if let onProgress {
            let snapshot = SpendingDiscoveryProgress(checkingIndex: 0, foundCount: 0)
            await MainActor.run { onProgress(snapshot) }
        }

        if !orderedWindow.isEmpty,
           var activity = await AddressActivityService.everUsed(orderedWindow.map { $0.1 }, owner: account.owner) {
            // Past the floor while its last addresses are used ones: it stopped at 1,000 whatever was there, and said it had
            // looked at everything (audit 2026-12-31).
            var end = Self.spendingDeepScanFloor
            while end < Self.maxSpendingScanIndex, orderedWindow.suffix(gapLimit).contains(where: { activity.used.contains($0.1) }) {
                let next = end..<min(end + 2 * Self.spendingScanBatchSize, Self.maxSpendingScanIndex)
                let derived = sweepAddresses(inRange: next, account: account)
                let part = next.compactMap { index in derived[index].map { (index, $0) } }
                guard !part.isEmpty, let more = await AddressActivityService.everUsed(part.map { $0.1 }, owner: account.owner) else {
                    stoppedEarly = true
                    break
                }
                orderedWindow += part
                activity = (activity.used.union(more.used), activity.isFromMemory || more.isFromMemory)
                end = next.upperBound
            }
            if end >= Self.maxSpendingScanIndex, orderedWindow.suffix(gapLimit).contains(where: { activity.used.contains($0.1) }) { stoppedEarly = true }
            var touched = orderedWindow.filter { activity.used.contains($0.1) }

            var funded: Set<String> = []
            let everyone = orderedWindow.map { $0.1 }
            // "never used" remembered from an earlier look: a node says what has landed since
            if activity.isFromMemory {
                if let coins = try? await NodePoolService.shared.getUtxosByAddresses(everyone, allowRestFallback: false) {
                    funded = Set(UTXOsByAddress.group(coins, asked: everyone).filter { !$0.value.isEmpty }.keys)
                    touched = orderedWindow.filter { activity.used.contains($0.1) || funded.contains($0.1) }
                } else {
                    AppLog.log("%@", "[WalletManager] Spending discovery: balances unavailable, stopping")
                    balancesUnavailable = true
                }
            } else if !touched.isEmpty {
                // an empty answer only the REST API gave isn't "nothing funded" (audit 2026-12-08-6 L17)
                if let read = try? await NodePoolService.shared.getUtxosByAddressesSourced(touched.map { $0.1 }),
                   !(read.fromRest && read.utxos.isEmpty) {
                    funded = Set(read.utxos.map { $0.address })
                } else {
                    // Not "nothing funded": with no matches the write-back below hides nothing
                    // and raises nothing, so what is revealed stays as it was.
                    AppLog.log("%@", "[WalletManager] Spending discovery: balances unavailable, stopping")
                    balancesUnavailable = true
                }
            }
            if let onProgress {
                let snapshot = SpendingDiscoveryProgress(checkingIndex: touched.last?.0 ?? 0, foundCount: funded.count)
                await MainActor.run { onProgress(snapshot) }
            }

            let knsCandidates = balancesUnavailable ? [] : touched.filter { $0.0 < Self.spendingKnsProbeDepth && !funded.contains($0.1) }
            var domainOwners: Set<String> = []
            if !knsCandidates.isEmpty {
                domainOwners = await withTaskGroup(of: String?.self) { group -> Set<String> in
                    for (_, address) in knsCandidates {
                        group.addTask { await NameServicesClient.shared.ownsAnyName(address) ? address : nil }
                    }
                    var owners: Set<String> = []
                    for await owner in group { if let owner { owners.insert(owner) } }
                    return owners
                }
            }

            for (i, address) in touched where funded.contains(address) || domainOwners.contains(address) {
                lastMatchIndex = max(lastMatchIndex, i)
                matchCount += 1
                matchedIndices.insert(i)
            }
        } else {
            // The configured REST server does not serve /addresses/active, or could not be
            // reached. Fall back to the batched sweep this replaced.
            AppLog.log("%@", "[WalletManager] Spending discovery: bulk activity unavailable, using the batched sweep")
            var consecutiveMisses = 0
            var index = 0
            while index < Self.maxSpendingScanIndex {
                // Past the floor, stop once nothing has turned up for a long stretch.
                if index >= Self.spendingDeepScanFloor && consecutiveMisses >= gapLimit { break }

                let upper = min(index + Self.spendingScanBatchSize, Self.maxSpendingScanIndex)
                let batch = index..<upper
                if let onProgress {
                    let snapshot = SpendingDiscoveryProgress(checkingIndex: index, foundCount: matchCount)
                    await MainActor.run { onProgress(snapshot) }
                }

                guard sweepAccountStillSaved(account) else { return 0 }
                let derived = sweepAddresses(inRange: batch, account: account)
                if derived.isEmpty { break }

                let addresses = batch.compactMap { derived[$0] }
                // the REST API alone is no read of what's empty: as a failed one (audit 2026-12-08-5 L28)
                guard let read = try? await NodePoolService.shared.getUtxosByAddressesSourced(addresses), !read.fromRest,
                      case let utxos = read.utxos else {
                    // Only batches read so far decide anything below; this one and later are unknown.
                    AppLog.log("[WalletManager] Spending discovery: balances unavailable at %d, stopping", index)
                    balancesUnavailable = true
                    break
                }
                let funded = Set(utxos.map { $0.address })

                for i in batch {
                    guard let address = derived[i] else { continue }
                    let matches: Bool
                    if funded.contains(address) {
                        matches = true
                    } else if i < Self.spendingKnsProbeDepth {
                        matches = await NameServicesClient.shared.ownsAnyName(address)
                    } else {
                        matches = false
                    }
                    if matches {
                        lastMatchIndex = i
                        matchCount += 1
                        matchedIndices.insert(i)
                        consecutiveMisses = 0
                    } else {
                        consecutiveMisses += 1
                    }
                }
                index = upper
            }
        }

        // One read-modify-write of the hidden set, not one per index: it is a computed property
        // over UserDefaults, so an insert in a loop would read and rewrite the whole thing every
        // time - and this loop can now be hundreds of indices long.
        guard sweepAccountStillSaved(account) else {
            AppLog.log("%@", "[WalletManager] Discovery dropped: its account was removed during the sweep")
            return 0
        }
        let previousMax = legacyMaxIndex(owner: account.owner)
        let storedHidden = hiddenIndices(owner: account.owner)
        var hidden = storedHidden
        // Anything the scan matched gets un-hidden. A previously-hidden address that now holds a
        // balance or a domain would otherwise be found and then dropped straight back out of the
        // list, which reads as the scan not finding it at all - and hiding is a tidying choice
        // about empty addresses, not a decision that should outrank a balance.
        hidden.subtract(matchedIndices)
        var coveredByScan: [Int] = []
        if lastMatchIndex > previousMax {
            // Hide the empty indices the new bound sweeps in, exactly as `revealSpendingAddress`
            // does. The scan reaches a thousand addresses deep now, so a match at index 291 would
            // otherwise raise the bound and flood Manage Addresses with 290 empty rows.
            for i in (previousMax + 1)..<lastMatchIndex where !matchedIndices.contains(i) {
                hidden.insert(i)
                coveredByScan.append(i)
            }
        }
        if hidden != storedHidden {
            setHiddenIndices(hidden, owner: account.owner)
        }
        // hidden by the scan, not the person: one handed out elsewhere waits for its payment, the rest come back once paid
        // (audit 2026-12-08-5 L31)
        let takenCovered = coveredByScan.filter { isFreshIndexTaken($0, owner: account.owner) }
        for slot in takenCovered { hideWaitingReceiveAddress(index: slot, owner: account.owner) }
        addAutoHidden(coveredByScan.filter { !takenCovered.contains($0) }, owner: account.owner)

        // The stored bound has to cover the highest match so those rows can be derived and
        // shown, and it only ever grows: an address that held funds last month and is empty now
        // should not vanish from the list.
        if lastMatchIndex > previousMax {
            await raiseLegacyMaxIndex(lastMatchIndex, owner: account.owner)
        }

        let quantum = await discoverQuantumAddresses(account: account)
        matchCount += quantum.found
        if quantum.balancesUnavailable || stoppedEarly { balancesUnavailable = true }

        // Addresses found: the Wallet screen's Spending total was read without them.
        if matchCount > 0 {
            NotificationCenter.default.post(name: .ownAddressUtxoActivity, object: nil)
        }
        if balancesUnavailable, let onBalancesUnavailable {
            await MainActor.run { onBalancesUnavailable() }
        }
        return matchCount
    }

    /// How many quantum slots one step of the restore sweep looks at. The sweep keeps stepping
    /// while a window turns up any activity (IOS-101: a fixed 200 missed funds past slot 199),
    /// up to `quantumScanLimit`.
    static let quantumScanFloor = 200
    static let quantumScanLimit = 10_000

    /// The quantum chain's restore sweep: funded slots are shown again, and the chain's end is
    /// set past every slot that EVER saw activity - not only funded ones - so a restored wallet
    /// never hands out an already-used (possibly key-revealed) slot as fresh change or a fresh
    /// receive address (IOS-101). Returns how many funded slots it found, and whether a balance
    /// read failed: that window is then left out entirely (its slots neither hidden as empty nor
    /// the chain raised over them on a guess) and the sweep stops; fresh slots are still probed
    /// before they're handed out, and the next Discover reads it again.
    private func discoverQuantumAddresses(account: SpendingSweepAccount) async -> (found: Int, balancesUnavailable: Bool) {
        // same account rule as the legacy sweep (IOS-107)
        guard account.chainKey != nil, sweepAccountStillSaved(account) else { return (0, false) }
        let base = Self.quantumIndexBase
        var start = 0
        var matched: [Int] = []
        var highestUsed = -1
        var balancesUnavailable = false
        while start < Self.quantumScanLimit {
            let window = (base + start)..<(base + start + Self.quantumScanFloor)
            let derived = sweepAddresses(inRange: window, account: account)
            let ordered = window.compactMap { index in derived[index].map { (index, $0) } }
            guard !ordered.isEmpty else { break }

            // Activity decides how far the chain reaches; funds decide what is shown. Without the
            // bulk activity answer (a REST server that doesn't serve it), only this window's
            // balances can be read, and the sweep stops there as before.
            let everyone = ordered.map { $0.1 }
            let activity = await AddressActivityService.everUsed(everyone, owner: account.owner)
            var touched = activity.map { a in ordered.filter { a.used.contains($0.1) } } ?? ordered
            if let activity, activity.isFromMemory {
                // "never used" remembered from an earlier look: a node says what has landed since
                guard let coins = try? await NodePoolService.shared.getUtxosByAddresses(everyone, allowRestFallback: false) else {
                    AppLog.log("%@", "[WalletManager] Quantum discovery: balances unavailable, stopping")
                    balancesUnavailable = true
                    break
                }
                let funded = Set(UTXOsByAddress.group(coins, asked: everyone).filter { !$0.value.isEmpty }.keys)
                touched = ordered.filter { activity.used.contains($0.1) || funded.contains($0.1) }
                matched += ordered.filter { funded.contains($0.1) }.map { $0.0 }
            } else if !touched.isEmpty {
                guard let read = try? await NodePoolService.shared.getUtxosByAddressesSourced(touched.map { $0.1 }),
                      !(read.fromRest && read.utxos.isEmpty) else {
                    // unknown, not empty: nothing from this window counts (an empty REST-only answer too; audit
                    // 2026-12-08-6 L17)
                    AppLog.log("%@", "[WalletManager] Quantum discovery: balances unavailable, stopping")
                    balancesUnavailable = true
                    break
                }
                let funded = Set(read.utxos.map { $0.address })
                matched += touched.filter { funded.contains($0.1) }.map { $0.0 }
            }
            if let deepest = touched.map({ $0.0 }).max(), activity != nil {
                highestUsed = max(highestUsed, deepest - base)
            }
            guard activity != nil, !touched.isEmpty else { break }
            start += Self.quantumScanFloor
            guard sweepAccountStillSaved(account) else { return (0, false) }
        }
        if let highestFunded = matched.max() {
            highestUsed = max(highestUsed, highestFunded - base)
        }
        guard highestUsed >= 0, sweepAccountStillSaved(account) else { return (0, balancesUnavailable) }

        let storedHidden = hiddenIndices(owner: account.owner)
        var hidden = storedHidden
        hidden.subtract(matched)
        let previousMax = quantumMaxIndex(owner: account.owner)
        var coveredByScan: [Int] = []
        if highestUsed > previousMax {
            let fundedSet = Set(matched)
            for index in (base + previousMax + 1)...(base + highestUsed) where !fundedSet.contains(index) {
                hidden.insert(index)
                coveredByScan.append(index)
            }
            setMaxQuantumAddressIndex(highestUsed, owner: account.owner)
        }
        if hidden != storedHidden {
            setHiddenIndices(hidden, owner: account.owner)
        }
        // as the regular scan (L31)
        let takenCovered = coveredByScan.filter { isFreshIndexTaken($0, owner: account.owner) }
        for slot in takenCovered { hideWaitingReceiveAddress(index: slot, owner: account.owner) }
        addAutoHidden(coveredByScan.filter { !takenCovered.contains($0) }, owner: account.owner)
        return (matched.count, balancesUnavailable)
    }

}

/// The spending and quantum chain nodes of the signed-in account, held in memory only and for a
/// minute at most: every spending key, address and sweep redid the Keychain unwrap and PBKDF2 on the
/// main actor (audit 2026-12-10-2 L11). Never written anywhere; cleared at Log Out, a switch and
/// Delete Account (`WalletManager.resetCovenants`), as `CovenantKeys`' root is.
@MainActor
enum DerivedNodeCache {
    enum Chain { case spending, quantum }
    private static let lifetime: TimeInterval = 60
    private static var held: [Chain: (owner: String, node: (key: Data, chainCode: Data), at: Date)] = [:]

    static func node(_ chain: Chain, owner: String) -> (key: Data, chainCode: Data)? {
        guard let entry = held[chain], entry.owner == owner, Date().timeIntervalSince(entry.at) < lifetime else {
            held[chain] = nil
            return nil
        }
        return entry.node
    }

    static func keep(_ node: (key: Data, chainCode: Data), _ chain: Chain, owner: String) {
        let at = Date()
        held[chain] = (owner, node, at)
        // gone a minute after it was kept, not only when it's next asked for, and at once when K goes to the background
        // (audit 2026-12-10-3 R6)
        expiries[chain]?.cancel()
        expiries[chain] = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(lifetime * 1_000_000_000))
            guard !Task.isCancelled, held[chain]?.at == at else { return }
            held[chain] = nil
            expiries[chain] = nil
        }
        if backgroundObserver == nil {
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { DerivedNodeCache.reset() }
            }
        }
    }

    private static var expiries: [Chain: Task<Void, Never>] = [:]
    private static var backgroundObserver: NSObjectProtocol?

    static func reset() {
        held = [:]
        expiries.values.forEach { $0.cancel() }
        expiries = [:]
    }
}

/// Derived spending addresses (public and deterministic - never keys), one set per account and
/// network, each in its own file under Application Support/DerivedAddresses and held in memory
/// once read.
///
/// They lived in UserDefaults until 2026-10-20. One account's set had grown to ~19,000
/// addresses (1.4 MB): every lookup copied the whole dictionary out of UserDefaults, every newly
/// derived address rewrote all of it (a Discover pass: a thousand 1.4 MB writes), and the sets
/// together pushed the app's UserDefaults past iOS's 4 MB limit - past which iOS refuses EVERY
/// write the app makes (settings, spent marks, chain bounds, saved accounts), not just the big one.
@MainActor
enum DerivedAddressStore {
    private static var sets: [String: [String: String]] = [:]
    private static var dirty: Set<String> = []
    private static var flushScheduled = false
    private static var prepared = false
    private static let legacyPrefix = "kachat_spending_derived_addresses_"
    private static let movedFlag = "kachat_derived_addresses_moved_to_files_v1"
    private static let ioQueue = DispatchQueue(label: "kachat.derived-addresses", qos: .utility)

    static func address(_ key: String, _ index: Int) -> String? {
        addresses(key)[String(index)]
    }

    static func addresses(_ key: String) -> [String: String] {
        prepare()
        if let set = sets[key] { return set }
        let set = readFile(key)
        sets[key] = set
        return set
    }

    static func store(_ key: String, _ index: Int, _ address: String) {
        _ = addresses(key)
        guard sets[key]?[String(index)] != address else { return }
        sets[key]?[String(index)] = address
        dirty.insert(key)
        scheduleFlush()
    }

    private static func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        // Coalesced: a Discover pass derives hundreds in a row and writes once. Losing the
        // last few to a kill costs nothing - they are derived again.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            flush()
        }
    }

    private static func flush() {
        flushScheduled = false
        let pending = dirty
        dirty = []
        guard !pending.isEmpty else { return }
        // finished if K goes to the background mid-write, ended exactly once after the last queued write
        // (audit 2026-12-10-2 L15)
        let task = MediaPartsBackgroundTask(name: "DerivedAddressStore.flush")
        defer { ioQueue.async { Task { @MainActor in task.end() } } }
        for key in pending {
            guard let set = sets[key], let url = fileURL(key) else { continue }
            // a copy, encoded on the queue: a big set is about 1.4 MB, every 2 s during Discover (audit 2026-12-10 L6)
            ioQueue.async {
                guard let data = try? JSONEncoder().encode(set) else { return }
                write(data, to: url)
            }
        }
    }

    /// Moves every set still in UserDefaults (any account, either network) into its file and out
    /// of UserDefaults - once, before the app's first other write (`WalletManager.init`), so a
    /// domain over the 4 MB limit is back under it before anything else tries to save.
    static func prepare() {
        guard !prepared else { return }
        prepared = true
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: movedFlag) else { return }
        let domain = Bundle.main.bundleIdentifier.flatMap { defaults.persistentDomain(forName: $0) }
            ?? defaults.dictionaryRepresentation()
        var movedSets = 0
        var movedAddresses = 0
        for (key, value) in domain where key.hasPrefix(legacyPrefix) {
            if let old = value as? [String: String] {
                var merged = readFile(key)
                merged.merge(old) { current, _ in current }
                sets[key] = merged
                // written before the UserDefaults copy goes
                if let url = fileURL(key), let data = try? JSONEncoder().encode(merged) {
                    write(data, to: url)
                }
                movedAddresses += old.count
            }
            defaults.removeObject(forKey: key)
            movedSets += 1
        }
        defaults.set(true, forKey: movedFlag)
        var sizeNote = "?"
        if let id = Bundle.main.bundleIdentifier, let after = defaults.persistentDomain(forName: id),
           let data = try? PropertyListSerialization.data(fromPropertyList: after, format: .binary, options: 0) {
            sizeNote = "\(data.count / 1024) KB"
        }
        AppLog.log("[DerivedAddressStore] Moved %d sets (%d addresses) out of UserDefaults; UserDefaults now %@",
                   movedSets, movedAddresses, sizeNote)
    }

    /// Drops one set, in memory and on disk (an account being removed).
    static func remove(_ key: String) {
        // held as empty, not dropped: a later read never has to wait for the queued removal on
        // the main thread (audit 2026-12-10-2 L15)
        sets[key] = [:]
        dirty.remove(key)
        guard let url = fileURL(key) else { return }
        ioQueue.async { try? FileManager.default.removeItem(at: url) }
    }

    private static func readFile(_ key: String) -> [String: String] {
        // Read only for a set not in memory, and a set is never dropped from memory once read
        // (`remove` holds it empty), so no write or removal is queued for it: no `ioQueue.sync`
        // on the main thread (audit 2026-12-10-2 L15).
        guard let url = fileURL(key), let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return decoded
    }

    private nonisolated static func fileURL(_ key: String) -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("DerivedAddresses", isDirectory: true)
            .appendingPathComponent(key.replacingOccurrences(of: ":", with: "_") + ".json")
    }

    private nonisolated static func write(_ data: Data, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        // derivable from the seed at any time: no reason to carry the account's addresses into
        // device backups
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try? target.setResourceValues(values)
    }
}

extension Notification.Name {
    /// Posted after the primary spending address pointer changes - a manual "Set as Primary"
    /// or the automatic post-send rotation (`ChatService.sendPaymentInternal` calling
    /// `setActiveSpendingAddress` with the fresh change index). Open screens that render an
    /// `isCurrent` star or gate actions on "not the primary" reload on it so the old primary
    /// row becomes hideable right away.
    static let spendingPrimaryChanged = Notification.Name("spendingPrimaryChanged")
}

/// The last live address list and when it loaded (`recentSpendingAddressList`).
@MainActor
enum RecentSpendingList {
    static var value: (owner: String?, at: Date, entries: [SpendingAddressEntry])?
}
