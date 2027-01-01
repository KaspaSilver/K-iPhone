import Foundation
import Combine
import UIKit
import UserNotifications

/// The `.kachat` registry for the screens: lookups, an owner's names, listings, lapsed names,
/// offers, history and identities, from one of two sources -
///
/// - **the names indexer** (KACHAT_NAMES_INDEXER.md Part D) at `AppSettings.kachatNamesIndexerURL`
///   (Connection Settings > Domains, separate from the message indexer), used when that field is set and `GET /names/status` answers 200 for this manifest's registry id;
/// - **the chain walker** otherwise: the registry's live UTXO set (gaps and names, plus the offers
///   this device made) kept from the manifest's genesis gap forward. A refresh asks a node which
///   tracked UTXOs are still unspent, finds each spent one's spending transaction through the
///   Kaspa REST API (`GET /addresses/{p2sh}/full-transactions`), decodes the spend like the
///   indexer does (B3), verifies every new state against its output script and moves on. Cached
///   per network in Application Support.
///
/// Records from either source are only read here; every action re-reads its UTXOs from a node
/// (`KachatNamesService.liveRegistryUtxo`) before it builds anything. Testnet-10 only.
@MainActor
final class KachatNamesRegistry: ObservableObject {
    static let shared = KachatNamesRegistry()

    enum Source: Equatable {
        case indexer(String)
        case chain

        var isIndexer: Bool { if case .indexer = self { return true } else { return false } }
    }

    /// The address profile this wallet last wrote (the walker cannot read anyone's profile).
    struct OwnProfile: Codable, Equatable {
        var address: String
        var profile: KachatNames.Profile
        var txId: String
        var at: Int64
    }

    @Published private(set) var source: Source?
    @Published private(set) var chainState: KachatNames.RegistryState?
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastError: String?
    @Published private(set) var refreshedAt: Date?
    /// Bumped whenever registry data may have changed, so screens reload.
    @Published private(set) var revision = 0
    /// When `refresh` last bumped `revision` (see `refresh(announce:)`).
    private var revisionBumpedAt = Date.distantPast

    private var cacheNetwork: String?
    private var ownProfiles: [String: OwnProfile] = [:]
    /// Addresses with no saved own-profile file. `ownProfile(for:)` runs for every name and
    /// avatar drawn - nearly always someone else's address - and each miss was a failing file
    /// read (plus a directory create and a hash) on the main thread, on every redraw.
    private var ownProfileMisses: Set<String> = []

    /// `.kachat` identities by lowercased address, for the app's display rules (names, avatars,
    /// banners, bios everywhere - see `cachedIdentity(for:)`). Kept on disk too
    /// (`KachatProfileCache`), so people's avatars and bios show at once after a launch while a
    /// fresh copy is fetched; Settings > Storage > Cache > Profiles clears it.
    private struct CachedIdentity: Codable {
        var identity: KachatNames.Identity
        var revision: Int
        var at: Date
    }
    /// Not `@Published`: a re-check that finds the same identity only stamps it, and stamping
    /// must not redraw every avatar and name on screen. `objectWillChange` is sent by hand when
    /// an identity really changes.
    /// Starts empty: the saved file is read off the main thread right after `init` (`loadSavedIdentities`), since
    /// `.shared` is first touched in `KaChatApp.init` (audit 2026-12-10-4 L7).
    private var identities: [String: CachedIdentity] = [:] {
        didSet { identityRevision &+= 1 }
    }
    /// The saved file has been read in (or cleared): only then is the map written back, so an early save can't
    /// write a few lookups over the whole file.
    private var identitiesLoaded = false
    /// A save asked for before the file was read in: made once it is.
    private var identitiesPersistWanted = false
    /// The most identities kept in memory; the least recently stamped go first (audit 2026-12-10-4 L7).
    private static let identitiesInMemoryCap = 1_500
    /// Moves whenever an identity is filed, so a cached answer built from names (the chat list's
    /// Message Requests count) knows to work itself out again.
    private(set) var identityRevision = 0
    /// One disk write for a burst of identity changes (a screen full of avatars landing at once).
    private var identitiesPersistScheduled = false
    /// Addresses queued for, or in, a lookup started by `cachedIdentity`: each is asked once.
    private var identityLookups: Set<String> = []
    /// Addresses `cachedIdentity` wants looked up, sent together after a short wait
    /// (`flushIdentityBatch`): a feed full of new authors is one `/identity/batch` request and one
    /// redraw, not one of each per author (audit 2026-11-21, #31).
    private var identityBatchQueue: [String] = []
    private var identityBatchScheduled = false
    private static let identityBatchDelay: UInt64 = 250_000_000
    /// When an address's lookup last failed: it isn't asked again for five minutes, so a view
    /// body that reads `cachedIdentity` can't turn an unreachable indexer into a request loop.
    private var identityMisses: [String: Date] = [:]
    /// Set when the indexer said it doesn't serve profiles (503) - see `profileOnlyIdentity`.
    private var profilesUnavailableUntil: Date?
    /// The walk under way: a refresh and the standby walk share it rather than racing.
    private var walkTask: Task<Bool, Error>?
    /// When the chain copy was last brought up to date while the indexer was in use.
    private var standbyWalkedAt: Date?
    /// When each address's profile was last looked for on the chain (`chainProfile`).
    private var chainProfileCheckedAt: [String: Date] = [:]
    /// Failed indexer requests in a row, and when the last one was (`indexerOutageConfirmed`).
    private var indexerFailuresInARow = 0
    private var lastIndexerFailureAt = Date.distantPast
    /// After a failover the indexer isn't asked again until this time, and each failover in a row
    /// doubles the wait: an indexer whose status page works while its data pages fail would
    /// otherwise be returned to at once and fail over again, with nothing in between.
    private var indexerRetryAfter: Date?
    private var failoversInARow = 0
    /// When a walk last reached the live UTXOs (`answersAreCurrent`).
    private var chainReachedTipAt: Date?
    /// The network the walk under way is for.
    private var walkTaskNetwork: String?
    /// Offers made while a walk runs: the walk's result is written over the copy, so they're
    /// added to it again at the end.
    private var offersTrackedDuringWalk: [KachatNames.OfferInfo] = []
    /// Chain profile lookups under way (`chainProfile`): each is up to two large REST pages.
    private var chainProfileLookups = 0
    /// The last write of the chain copy: the next one waits for it, so they land in order.
    private var chainCopySaveTask: Task<Void, Never>?

    private init() {
        loadSavedIdentities()
    }

    private var service: KachatNamesService { KachatNamesService.shared }

    // MARK: - Setup

    /// The verified manifest, with the source picked and the walker's cache loaded.
    @discardableResult
    func prepare(forceSourceCheck: Bool = false) async throws -> KachatNames.Manifest {
        let m = try await service.loadManifest()
        // a source picked on the other network (its indexer) is never this one's
        if preparedNetwork != m.network {
            source = nil
            chainState = nil
            cacheNetwork = nil
            standbyWalkedAt = nil
            chainReachedTipAt = nil
            preparedNetwork = m.network
        }
        if source == nil || forceSourceCheck {
            sourceCheckedAt = Date()
            let chosen = await chooseSource(m)
            if let was = source, was != chosen {
                AppLog.log("[KachatNames] registry source: %@", chosen == .chain ? "the chain (the indexer is behind or elsewhere)" : "the indexer")
            }
            source = chosen
        }
        if source == .chain { await loadChainCopyIfNeeded(m) }
        return m
    }

    /// Reads the saved chain copy off the main thread: the whole registry is a large JSON file.
    private func loadChainCopyIfNeeded(_ m: KachatNames.Manifest) async {
        guard chainState == nil || cacheNetwork != m.network else { return }
        // a copy let go while the indexer answers may still be on its way to disk: read what it wrote
        await chainCopySaveTask?.value
        guard chainState == nil || cacheNetwork != m.network else { return }
        let saved = await Task.detached(priority: .utility) { Self.loadCache(m) }.value
        // another caller may have loaded it (or a walk filled it in) meanwhile
        guard chainState == nil || cacheNetwork != m.network else { return }
        chainState = saved ?? .atGenesis(m)
        cacheNetwork = m.network
    }

    /// Writes in the order asked, off the main thread. The network is taken now: a switch
    /// before the write lands must not file this copy under the other network.
    private func saveChainCopy(_ state: KachatNames.RegistryState) {
        let previous = chainCopySaveTask
        let network = KachatNamesService.networkName
        chainCopySaveTask = Task.detached(priority: .utility) {
            await previous?.value
            Self.saveCache(state, network: network)
        }
    }

    /// The network `prepare` last ran for.
    private var preparedNetwork: String?

    /// When `prepare` last asked the indexer's `/names/status` (and the node's DAA) which source to use.
    private var sourceCheckedAt: Date?
    /// An automatic refresh asks again only this often while the indexer is the source; one on the chain asks
    /// every time, to go back to the indexer as soon as it can (audit 2026-12-10-4 M13).
    private static let sourceRecheckInterval: TimeInterval = 300

    /// The chain copy is only a fallback while the indexer answers: once saved, it isn't kept in memory, and is read
    /// back from disk (off the main thread, `loadChainCopyIfNeeded`) when something needs it (audit 2026-12-10-4
    /// M13). Not while a walk, a fee rebuild or a rebuild's totals still need it.
    private func releaseChainCopyIfIndexerServes() {
        guard source?.isIndexer == true, chainState != nil, walkTask == nil, feeRebuildTask == nil,
              rebuiltFeeDays == nil, offersTrackedDuringWalk.isEmpty else { return }
        chainState = nil
        cacheNetwork = nil
    }

    /// Forget everything in memory (network switch, logout).
    func reset() {
        preparedNetwork = nil
        sourceCheckedAt = nil
        source = nil
        chainState = nil
        cacheNetwork = nil
        standbyWalkedAt = nil
        chainReachedTipAt = nil
        chainProfileCheckedAt = [:]
        ownProfiles = [:]
        ownProfileMisses = []
        feeRebuildTask?.cancel()
        feeRebuildTask = nil
        rebuiltFeeDays = nil
        feeRebuildFailedAt = nil
        lastError = nil
        refreshedAt = nil
        revision += 1
    }

    var graceMs: Int64 { service.manifest?.params.graceMs ?? 864_000_000 }

    /// An indexer further behind the network than this (DAA scores, about a minute) isn't used:
    /// its names would be stale - a name just claimed or sold missing, a registration waiting on
    /// it - so the app walks the chain itself until the indexer catches up (its node can lag on
    /// slow hardware).
    static let maxIndexerLagDaa: UInt64 = 600

    private func chooseSource(_ m: KachatNames.Manifest) async -> Source {
        guard let base = Self.indexerBase() else { return .chain }
        if let until = indexerRetryAfter, Date() < until { return .chain }
        let status: KachatNames.IndexerAPI.StatusJSON
        do {
            status = try await Self.get(base, "/names/status")
        } catch {
            // One missed status check doesn't take a working indexer out of use, at launch
            // included, and a phone with no connection says nothing about it.
            if source != .chain, !Self.indexerIsDown(error) || !indexerOutageConfirmed() { return .indexer(base) }
            return .chain
        }
        guard status.registryCovenantId?.lowercased() == KachatNames.hex(m.registryCovenantId),
              status.synced != false else {
            return .chain
        }
        // Without a network position to compare with, the indexer's own "synced" is trusted.
        if let indexed = status.indexedDaa, let dag = try? await NodePoolService.shared.currentDagPoint(),
           dag.virtualDaaScore > indexed, dag.virtualDaaScore - indexed > Self.maxIndexerLagDaa {
            return .chain
        }
        return .indexer(base)
    }

    static func indexerBase() -> String? {
        let raw = AppSettings.load().kachatNamesIndexerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        return raw.hasSuffix("/") ? String(raw.dropLast()) : raw
    }

    // MARK: - Refresh

    /// Walks the chain forward (no indexer) or just marks fresh data (indexer). Safe to call often.
    /// Every refresh re-checks the source, so an indexer that fell behind is dropped and one that
    /// caught up is used again.
    ///
    /// `announce: false` (the automatic `refreshIfStale`) bumps `revision` - which reloads every
    /// screen keyed on it and re-checks identities - only when something may have changed: the
    /// walk applied a transaction, the source changed, the last refresh had failed, or the last
    /// bump is five minutes old (an indexer can't say whether anything changed). Pull to refresh
    /// and read-your-writes always announce.
    func refresh(announce: Bool = true) async {
        guard KachatNamesService.isLaunched else { return }
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let previousError = lastError
        let previousSource = source
        do {
            // an automatic refresh with the indexer in use asks `/names/status` at most every 5 minutes; pull to refresh,
            // read-your-writes and a refresh on the chain always ask (audit 2026-12-10-4 M13)
            let sourceCheckDue = sourceCheckedAt.map { Date().timeIntervalSince($0) >= Self.sourceRecheckInterval } ?? true
            let m = try await prepare(forceSourceCheck: announce || source?.isIndexer != true || sourceCheckDue)
            var walkedChanges = false
            if source == .chain {
                walkedChanges = try await walkShared(m)
            } else {
                if await !walkStandbyCopyIfDue(m) { releaseChainCopyIfIndexerServes() }
            }
            lastError = nil
            refreshedAt = Date()
            let quiet = !announce && !walkedChanges && source == previousSource && previousError == nil
                && Date().timeIntervalSince(revisionBumpedAt) < 300
            if !quiet {
                revision += 1
                revisionBumpedAt = Date()
            }
            // what changed for this wallet's names and offers, into the Profile bell: after something may have
            // changed (asked for, walked, the source moved), else at most every 20 minutes (audit 2026-12-10-4 M13)
            let notifierDue = announce || walkedChanges || source != previousSource || previousError != nil
            Task { await KachatNamesNotifier.shared.checkAfterRefresh(force: notifierDue) }
        } catch {
            let message = error.localizedDescription
            lastError = message
            // A failed refresh counts as an attempt too: `refreshIfStale` waits `maxAge` before
            // the next one, and screens that reload on `revision` (and refresh from there) are
            // only nudged when the error changed - a refusal can't turn into a refresh loop.
            refreshedAt = Date()
            if message != previousError {
                if !KachatNamesService.isRegistryUpgrading(error) {
                    AppLog.log("[KachatNames] registry refresh failed: %@", KachatNames.detail(error))
                }
                revision += 1
            }
        }
    }

    /// Read-your-writes after this app's own transaction: refreshes until the registry shows it -
    /// an indexer that has indexed up to `daa` (the block it landed in), or a chain walk that has
    /// applied it - so every screen reloading on `revision` (Your Domains, the marketplace, the
    /// name) shows the change without being opened again. Gives up after 45 s.
    func refreshUntilIncludes(txId: String, daa: UInt64?) async {
        let deadline = Date().addingTimeInterval(45)
        repeat {
            await refresh()
            if await includes(txId: txId, daa: daa) { return }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        } while Date() < deadline
    }

    private func includes(txId: String, daa: UInt64?) async -> Bool {
        switch source {
        case .indexer(let base):
            guard let daa else { return true }
            guard let status: KachatNames.IndexerAPI.StatusJSON = try? await Self.get(base, "/names/status") else { return false }
            return (status.indexedDaa ?? 0) >= daa
        default:
            let id = txId.lowercased()
            return chainState?.applied.contains { $0.lowercased() == id } ?? false
        }
    }

    /// `refresh()` unless the last one is younger than `maxAge` seconds (lookups from typed names).
    func refreshIfStale(maxAge: TimeInterval = 60) async {
        if let at = refreshedAt, Date().timeIntervalSince(at) < maxAge { return }
        await refresh(announce: false)
    }

    /// One walk at a time: whoever comes while one runs waits for it. A walk for the network
    /// just switched away from is no answer for this one, so it is waited out, then this one runs.
    private func walkShared(_ m: KachatNames.Manifest) async throws -> Bool {
        if let walkTask {
            if walkTaskNetwork == m.network { return try await walkTask.value }
            _ = try? await walkTask.value
        }
        let task = Task { @MainActor in try await self.walk(m) }
        walkTask = task
        walkTaskNetwork = m.network
        // only this walk's own mark: a walk started after it (another network's) keeps its own (audit 2026-12-10-4 L2)
        defer { if walkTask == task { walkTask = nil } }
        return try await task.value
    }

    /// While the indexer answers, the chain copy is still kept up to date now and then, so the
    /// moment it stops answering the names are already here instead of a walk from the genesis
    /// away. Nothing is read from this copy until then.
    ///
    /// At most every 6 hours, on an unmetered connection only (audit 2026-12-10-4 M13: every 30 minutes on Wi-Fi, and
    /// the copy kept in memory, while the indexer answered). An indexer that falls behind or stops answering makes the
    /// chain the source, which walks it at once.
    /// True when it started a walk (the copy stays in memory for it).
    @discardableResult
    private func walkStandbyCopyIfDue(_ m: KachatNames.Manifest) async -> Bool {
        guard !NetworkEpochMonitor.shared.isExpensivePath else { return false }
        let walkedKey = Self.standbyWalkedKey(m.network)
        if standbyWalkedAt == nil, let saved = UserDefaults.standard.object(forKey: walkedKey) as? Double {
            standbyWalkedAt = Date(timeIntervalSince1970: saved)
        }
        // no note yet: the saved copy says how old it is, so a launch isn't a reason to walk again
        if standbyWalkedAt == nil {
            await loadChainCopyIfNeeded(m)
            if let ms = chainState?.verifiedAt {
                standbyWalkedAt = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
            }
        }
        if let at = standbyWalkedAt, Date().timeIntervalSince(at) < Self.standbyWalkInterval { return false }
        guard walkTask == nil else { return false }
        await loadChainCopyIfNeeded(m)
        guard walkTask == nil, preparedNetwork == m.network else { return false }
        let now = Date()
        standbyWalkedAt = now
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: walkedKey)
        Task { @MainActor [weak self] in
            do {
                _ = try await self?.walkShared(m)
            } catch {
                AppLog.log("[KachatNames] standby walk of the registry failed: %@", KachatNames.detail(error))
            }
            self?.releaseChainCopyIfIndexerServes()
        }
        return true
    }

    private static let standbyWalkInterval: TimeInterval = 6 * 3600

    /// When the standby copy was last walked, per network: read without loading the copy.
    private static func standbyWalkedKey(_ network: String) -> String {
        "kachat_names_standby_walked_\(network)"
    }

    /// True when the walk applied a transaction (or started over from the genesis).
    @discardableResult
    private func walk(_ m: KachatNames.Manifest) async throws -> Bool {
        // a copy let go while the indexer answered is read back, never walked again from the genesis
        if chainState == nil { await loadChainCopyIfNeeded(m) }
        var state = chainState ?? .atGenesis(m)
        var report = try await walkToTip(&state, m)
        // An inconsistent result (a stale UTXO, or gaps and names that don't tile the key
        // space) is walked again once from the genesis rather than kept.
        if report.stale || (try? state.checkInvariants()) == nil {
            AppLog.log("[KachatNames] the walked registry is inconsistent; walking again from the genesis")
            // not to be answered from if the walk below fails
            if var bad = chainState {
                bad.reachedTip = nil
                chainState = bad
                saveChainCopy(bad)
            }
            chainReachedTipAt = nil
            state = .atGenesis(m)
            report = try await walkToTip(&state, m)
            try state.checkInvariants()
        }
        if report.reachedTip { state.reachedTip = true }
        state.verifiedAt = KachatNames.nowMs()
        if !report.applied.isEmpty {
            AppLog.log("[KachatNames] walked %d registry transaction(s) in %d round(s)", report.applied.count, report.rounds)
        }
        if !report.unresolved.isEmpty {
            AppLog.log("[KachatNames] %d spent registry UTXO(s) wait for the REST API to index their spend", report.unresolved.count)
        }
        // a network switch while this walked: the answer is the other network's
        guard preparedNetwork == m.network else { return false }
        // a copy that has just become readable is a change too: screens are waiting on it
        let changed = !report.applied.isEmpty || chainState == nil
            || (chainState?.reachedTip != true && state.reachedTip == true)
        if report.reachedTip { chainReachedTipAt = Date() }
        for offer in offersTrackedDuringWalk { state.trackOffer(offer, at: KachatNames.nowMs()) }
        offersTrackedDuringWalk = []
        // a fee rebuild that finished while this walked: its totals go on this state, which is
        // written over the copy it would have filled in (`rebuildFeeDaysIfNeeded`), once this
        // walk has taken the copy at least as far as the rebuild (audit 2026-12-01-3 R1)
        if rebuiltFeeDays != nil {
            switch withRebuiltFeeDays(state) {
            case .adopted(let filled):
                state = filled
                feeTotalsRevision += 1
                rebuiltFeeDays = nil
            case .notYet:
                break
            case .moot:
                rebuiltFeeDays = nil
            }
        }
        chainState = state
        saveChainCopy(state)
        return changed
    }

    /// A long history takes more than one walk's rounds: keeps going, saving what it has between
    /// them, so a walk that fails later doesn't lose the part already read.
    private func walkToTip(_ state: inout KachatNames.RegistryState, _ m: KachatNames.Manifest) async throws -> KachatNames.RegistryState.WalkReport {
        var total = try await Self.walkOffMain(&state, m)
        var passes = 1
        while total.ranOutOfRounds, !total.stale, passes < Self.maxWalkPasses, preparedNetwork == m.network {
            chainState = state
            saveChainCopy(state)
            let next = try await Self.walkOffMain(&state, m)
            total.rounds += next.rounds
            total.applied += next.applied
            total.events += next.events
            total.unresolved = next.unresolved
            total.stale = next.stale
            total.reachedTip = next.reachedTip
            total.ranOutOfRounds = next.ranOutOfRounds
            passes += 1
        }
        return total
    }

    private static let maxWalkPasses = 20

    /// A first walk applies the registry's whole history, which is too much for the main thread.
    private nonisolated static func walkOffMain(
        _ state: inout KachatNames.RegistryState,
        _ m: KachatNames.Manifest
    ) async throws -> KachatNames.RegistryState.WalkReport {
        let start = state
        let (walked, report) = try await Task.detached(priority: .utility) { () -> (KachatNames.RegistryState, KachatNames.RegistryState.WalkReport) in
            var working = start
            let report = try await Self.walkOnce(&working, m)
            return (working, report)
        }.value
        state = walked
        return report
    }

    private nonisolated static func walkOnce(_ state: inout KachatNames.RegistryState, _ m: KachatNames.Manifest) async throws -> KachatNames.RegistryState.WalkReport {
        // the registry's gaps and names (registry v4 has no price record)
        let covenantIds: Set<String> = [KachatNames.hex(m.registryCovenantId)]
        return try await state.walk(
            manifest: m,
            address: { KachatNamesService.p2shAddress(script: $0) },
            live: { addresses in
                var out = Set<String>()
                var start = 0
                while start < addresses.count {
                    let chunk = Array(addresses[start..<min(start + 50, addresses.count)])
                    for u in try await NodePoolService.shared.getUtxosByAddresses(chunk) {
                        // A node reports the covenant id; the REST fallback cannot (nil). A UTXO
                        // carrying another id is not the registry's.
                        if let c = u.covenantId, !c.isEmpty, !covenantIds.contains(c.lowercased()) { continue }
                        out.insert("\(u.outpoint.transactionId.lowercased()):\(u.outpoint.index)")
                    }
                    start += 50
                }
                return out
            },
            transactions: { address, wanted in try await Self.restTransactions(address: address, spending: wanted) }
        )
    }

    /// Accepted transactions touching `address`, newest first (kaspa-rest-server), paged until
    /// every outpoint in `spending` has its spender, the history ends, or `restMaxPages` pages.
    /// One page is not enough: 50 dust payments to a registry address would hide the spend that
    /// moved it on, and the names behind it would never resolve (IOS-065).
    nonisolated static func restTransactions(address: String, spending wanted: Set<String>) async throws -> [KachatNames.TxView] {
        let base = AppSettings.load().kaspaRestAPIURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = base.hasSuffix("/") ? String(base.dropLast()) : base
        var out: [KachatNames.TxView] = []
        var missing = wanted
        for page in 0..<restMaxPages {
            guard let url = URL(string: "\(root)/addresses/\(address)/full-transactions?limit=\(restPageSize)&offset=\(page * restPageSize)&resolve_previous_outpoints=no") else {
                throw KachatNames.Failure("bad Kaspa REST API URL")
            }
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw KachatNames.Failure("the Kaspa REST API answered \((response as? HTTPURLResponse)?.statusCode ?? 0) for \(address)")
            }
            guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { break }
            let txs = try list.compactMap { try KachatNames.TxView.fromREST($0) }
            out.append(contentsOf: txs)
            for tx in txs {
                for input in tx.inputs { missing.remove("\(KachatNames.hex(input.outpoint.txid)):\(input.outpoint.index)") }
            }
            if missing.isEmpty || list.count < restPageSize { break }
        }
        return out
    }

    nonisolated static let restPageSize = 50
    /// 1,000 transactions per address: past the newest dust anyone would pay to send
    nonisolated static let restMaxPages = 20

    /// Whether the REST API has seen `txId` accepted.
    static func isAccepted(txId: String) async -> Bool {
        let base = AppSettings.load().kaspaRestAPIURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "\(base.hasSuffix("/") ? String(base.dropLast()) : base)/transactions/\(txId)?inputs=false&outputs=false&resolve_previous_outpoints=no"),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return (j["is_accepted"] as? Bool) == true
    }

    /// After a submit: wait (up to ~2 minutes) for the transaction to be accepted, then refresh.
    func refreshAfter(txId: String) {
        Task { @MainActor in
            for attempt in 0..<40 {
                try? await Task.sleep(nanoseconds: UInt64(attempt < 5 ? 2 : 3) * 1_000_000_000)
                if await Self.isAccepted(txId: txId) { break }
            }
            await refresh()
        }
    }

    // MARK: - Reads

    /// Whether a registry answer right now reflects the chain as it stands. The indexer's does (it
    /// was checked to be keeping up); the chain copy's only just after a walk reached the live
    /// UTXOs. Anything that spends or withdraws on a registry answer asks this first: a copy
    /// minutes old can say a name is free that has since been taken.
    var answersAreCurrent: Bool {
        guard source == .chain else { return true }
        guard let at = chainReachedTipAt else { return false }
        return Date().timeIntervalSince(at) < 120
    }

    /// Any registry answer is only a claim about the past: an indexer's can be false, and the
    /// chain copy can be minutes or hours old. Before a payment trusts one, the chain has to hold
    /// the name record it describes, unspent, right now: the script commits to the name and its
    /// owner, and carries the registry's covenant id, so a name can't point at another address or
    /// at an owner who has since sold it. Throws if it doesn't.
    func confirmOnChain(_ n: KachatNames.NameInfo) async throws {
        guard let fields = n.fields else { throw KachatNames.Failure("the indexer's record can't be checked") }
        let m = try await service.loadManifest()
        _ = try await service.liveRegistryUtxo(script: m.name.script(fields.encoded), outpoint: n.outpoint)
    }

    func lookup(_ raw: String) async throws -> KachatNames.Lookup {
        try await prepare()
        let name = KachatNames.Codec.normalize(raw)
        try KachatNames.Codec.validate(name)
        if case .indexer(let base) = source,
           let j = try await fromIndexer(KachatNames.IndexerAPI.NameJSON.self, base, "/names/\(name)") {
            if let info = j.info(keyOf: Self.keyOf) { return .registered(info) }
            // Registered, but a record this app can't read (a missing outpoint, an owner it can't
            // parse): that is no answer, never "free". Saying so would offer a taken name, and
            // point a send at nobody.
            if j.registered == true || (j.registered == nil && (j.outpoint != nil || j.owner != nil || j.ownerKey != nil)) {
                throw KachatNames.Failure("the indexer's record of \(name) can't be read")
            }
            return .free(name: name, gap: j.gap?.info)
        }
        let st = try readChainState()
        if let n = st.name(name) { return .registered(KachatNames.RegistryState.info(n)) }
        return .free(name: name, gap: st.gap(containing: KachatNames.Codec.key(name)).map(KachatNames.RegistryState.info))
    }

    /// The indexer's answer, or nil once it has stopped answering (`indexerOutageConfirmed`): the
    /// registry then moves to the chain and the caller reads it from there. A single failure is
    /// thrown for the caller's own retry, and a 404 and the like are answers, thrown as they
    /// always were.
    private func fromIndexer<T: Decodable & SendableMetatype>(_ type: T.Type, _ base: String, _ path: String) async throws -> T? {
        do {
            let answer: T = try await Self.get(base, path)
            noteIndexerGaveData()
            return answer
        } catch {
            guard Self.indexerIsDown(error) else {
                indexerFailuresInARow = 0
                throw error
            }
            guard indexerOutageConfirmed() else { throw error }
            failOverToChain(after: error)
            return nil
        }
    }

    /// Real data from the indexer: the failure count and the failover wait start over.
    private func noteIndexerGaveData() {
        indexerFailuresInARow = 0
        failoversInARow = 0
        indexerRetryAfter = nil
    }

    /// Counts a failed request; true from the third in a row within two minutes, so one timeout
    /// never moves the registry off a working indexer. Failures within 5 seconds count once: one
    /// Wi-Fi to cellular handoff fails every request in flight together. The first after a reset
    /// always counts, however soon after the last one it comes.
    private func indexerOutageConfirmed() -> Bool {
        let now = Date()
        let since = now.timeIntervalSince(lastIndexerFailureAt)
        if since > 120 { indexerFailuresInARow = 0 }
        if indexerFailuresInARow == 0 || since >= 5 {
            lastIndexerFailureAt = now
            indexerFailuresInARow += 1
        }
        return indexerFailuresInARow >= 3
    }

    private nonisolated static func indexerIsDown(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let failure = error as? KachatNames.Failure {
            let prefix = "the names indexer answered "
            guard failure.message.hasPrefix(prefix), let code = Int(failure.message.dropFirst(prefix.count)) else { return false }
            return code == 0 || code == 429 || code >= 500
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            // the phone has no connection: that says nothing about the indexer
            case .cancelled, .notConnectedToInternet, .dataNotAllowed: return false
            default: return true
            }
        }
        // a body it couldn't decode is still the indexer answering
        return false
    }

    /// The indexer stopped answering: the names are on the chain, so read them there from now on.
    /// The next refresh (once a minute while on the chain) goes back to it when it recovers.
    private func failOverToChain(after error: Error) {
        guard case .indexer = source, let m = service.manifest else { return }
        AppLog.log("[KachatNames] the indexer didn't answer (%@): reading the registry from the chain", KachatNames.detail(error))
        source = .chain
        indexerFailuresInARow = 0
        indexerRetryAfter = Date().addingTimeInterval(min(120 * pow(2, Double(failoversInARow)), 900))
        failoversInARow += 1
        revision += 1
        revisionBumpedAt = Date()
        Task { @MainActor [weak self] in
            await self?.loadChainCopyIfNeeded(m)
            await self?.refresh(announce: false)
        }
    }

    /// How old the last walk may be for the chain copy to answer. On the chain the walk repeats
    /// every minute; a copy older than this says only what the registry was.
    private static let chainCopyMaxAgeMs: Int64 = 15 * 60 * 1000

    /// The chain copy, only while it holds the whole registry as it stands. Otherwise "not in
    /// here" says nothing, so a read fails (and whatever is saved keeps showing) rather than
    /// answering that a name is free or an address has none.
    /// Reading it also keeps it current, and goes back to the indexer once that recovers, on top
    /// of the once-a-minute pass in `startUnnamedIdentitySweep` (`refreshIfStale` holds both to
    /// once a minute).
    private func readChainState() throws -> KachatNames.RegistryState {
        guard let st = chainState, st.reachedTip == true, let walkedAt = st.verifiedAt,
              KachatNames.nowMs() - walkedAt < Self.chainCopyMaxAgeMs else {
            Task { @MainActor [weak self] in await self?.refreshIfStale(maxAge: 30) }
            throw KachatNames.Failure("the registry is still being read from the chain")
        }
        if source == .chain {
            Task { @MainActor [weak self] in await self?.refreshIfStale(maxAge: 60) }
        }
        return st
    }

    /// Which of `addresses` hold at least one .kachat name (active or in grace - the same set
    /// Your Domains lists, `heldNames`). Drives the "Contains domain" tag on Manage Addresses and KasSigner.
    /// Empty off testnet; an address whose lookup fails just isn't tagged.
    func ownersOfNames(among addresses: [String]) async -> Set<String> {
        await readOwnersOfNames(among: addresses).owners
    }

    /// `ownersOfNames`, saying whether every lookup answered. A failed read isn't "no names":
    /// anything that acts on the absence of a name (Manage Addresses' one-time tidy hides the
    /// addresses holding none) must check `complete` first (audit 2026-12-01-3 S2). An address
    /// that can't hold a name (not a regular one on this network) is a complete answer.
    func readOwnersOfNames(among addresses: [String]) async -> (owners: Set<String>, complete: Bool) {
        guard KachatNamesService.isLaunched, !addresses.isEmpty else { return ([], true) }
        if refreshedAt == nil { await refresh() }
        var owners = Set<String>()
        var complete = true
        for address in addresses {
            guard let key = Self.keyOf(address) else { continue }
            do {
                if try await !heldNames(owner: key).isEmpty { owners.insert(address) }
            } catch {
                complete = false
            }
        }
        return (owners, complete)
    }

    /// The names an owner still holds, oldest first: active ones and expired ones in grace (still
    /// renewable). A lapsed name is no longer theirs - it's in the marketplace's Reclaimable tab.
    /// Your Domains, its count on Profile and the "Contains domain" tag all show this set.
    func heldNames(owner: Data) async throws -> [KachatNames.NameInfo] {
        let grace = graceMs
        return try await names(owner: owner, includeInactive: true).filter { $0.status(graceMs: grace) != .lapsed }
    }

    /// Keeps a `heldNames` answer true as time passes: waits until the next of `names` lapses,
    /// then hands back the ones still held, until none is left to lapse (or the task is
    /// cancelled). A lapse is just the clock running out, so no registry change announces it.
    func dropLapsed(from names: [KachatNames.NameInfo], update: ([KachatNames.NameInfo]) -> Void) async {
        var held = names
        while let next = held.map({ KachatNames.clampedSum($0.expiresAt, graceMs) }).filter({ $0 > KachatNames.nowMs() }).min() {
            // at most a day at a time, so a far-off (or junk) time can't overflow the wait
            let wait = UInt64(min(max(0, next - KachatNames.nowMs()), 86_400_000) + 500) * 1_000_000
            try? await Task.sleep(nanoseconds: wait)
            if Task.isCancelled { return }
            let grace = graceMs
            held = held.filter { $0.status(graceMs: grace) != .lapsed }
            update(held)
        }
    }

    /// The names an owner holds, oldest first; `includeInactive` adds grace and lapsed ones.
    func names(owner: Data, includeInactive: Bool) async throws -> [KachatNames.NameInfo] {
        try await prepare()
        var answered: [KachatNames.NameInfo]?
        if case .indexer(let base) = source {
            guard let address = Self.address(of: owner) else { return [] }
            let j = try await fromIndexer(KachatNames.IndexerAPI.NamesJSON.self, base, "/names/by-owner/\(address)?includeInactive=\(includeInactive)")
            answered = j?.names.compactMap { $0.info(keyOf: Self.keyOf) }
        }
        let all: [KachatNames.NameInfo]
        if let answered {
            all = answered
        } else {
            let ownerHex = KachatNames.hex(owner)
            all = try readChainState().names.filter { $0.owner == ownerHex }.map(KachatNames.RegistryState.info)
        }
        let grace = graceMs
        return all
            .filter { includeInactive || $0.status(graceMs: grace) == .active }
            .sorted { ($0.registeredAt ?? .max, $0.name) < ($1.registeredAt ?? .max, $1.name) }
    }

    /// Active names listed for sale, most recently changed first.
    func listings() async throws -> [KachatNames.NameInfo] {
        try await prepare()
        let grace = graceMs
        if case .indexer(let base) = source,
           let first = try await fromIndexer(KachatNames.IndexerAPI.ListingsJSON.self, base, "/market/listings?sort=price_asc&length=200") {
            // every page, up to 1,000 names: only the newest page was read, so the cheapest could be missing (owner, 2026-12-16)
            var found = first.listings
            var next = first.next
            for _ in 0..<4 {
                guard let cursor = next?.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
                      let page = try? await fromIndexer(KachatNames.IndexerAPI.ListingsJSON.self, base, "/market/listings?sort=price_asc&length=200&cursor=\(cursor)") else { break }
                found += page.listings
                next = page.next
            }
            // an expired name's old listing is not for sale, whatever the indexer kept; one sold or added between two pages isn't twice
            var seen = Set<String>()
            return found.compactMap { $0.info(keyOf: Self.keyOf) }.filter { $0.status(graceMs: grace) == .active && seen.insert($0.display).inserted }
        }
        return try readChainState().names.map(KachatNames.RegistryState.info)
            .filter { $0.isListed && $0.status(graceMs: grace) == .active }
            .sorted { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
    }

    /// Lapsed names anyone may reclaim, oldest expiry first.
    func lapsed() async throws -> [KachatNames.NameInfo] {
        try await prepare()
        if case .indexer(let base) = source,
           let j = try await fromIndexer(KachatNames.IndexerAPI.NamesJSON.self, base, "/names/expiring") {
            return j.names.compactMap { $0.info(keyOf: Self.keyOf) }
        }
        let grace = graceMs
        return try readChainState().names.map(KachatNames.RegistryState.info)
            .filter { $0.status(graceMs: grace) == .lapsed }
            .sorted { $0.expiresAt < $1.expiresAt }
    }

    /// Names that expired and are still in their grace period (only their owner can renew them),
    /// soonest release first: each is free to claim at `expiresAt + graceMs`. The indexer serves
    /// `GET /names/grace` (kachat-indexer docs/KACHAT_NAMES_GRACE.md); an indexer without it yet
    /// is answered from this device's own chain walk when it has one.
    func inGrace() async throws -> [KachatNames.NameInfo] {
        let m = try await prepare()
        let grace = graceMs
        var answered: [KachatNames.NameInfo]?
        if case .indexer(let base) = source {
            do {
                answered = try await fromIndexer(KachatNames.IndexerAPI.NamesJSON.self, base, "/names/grace")?
                    .names.compactMap { $0.info(keyOf: Self.keyOf) }
            } catch {
                // one failed request isn't "none in grace": the screen keeps what it shows
                if Self.indexerIsDown(error) { throw error }
                // an indexer without this endpoint yet: this device's walk, if it has read one (read back if it was
                // let go, audit 2026-12-10-4 M13)
                await loadChainCopyIfNeeded(m)
                answered = chainState?.reachedTip == true ? chainState?.names.map(KachatNames.RegistryState.info) ?? [] : []
            }
        }
        let all = try answered ?? readChainState().names.map(KachatNames.RegistryState.info)
        return all.filter { $0.status(graceMs: grace) == .grace }.sorted { $0.expiresAt < $1.expiresAt }
    }

    /// Open offers on a name. Without an indexer only the offers this device made are known.
    func offers(for name: String) async throws -> [KachatNames.OfferInfo] {
        try await prepare()
        if case .indexer(let base) = source,
           let j = try await fromIndexer(KachatNames.IndexerAPI.OffersJSON.self, base, "/names/\(name)/offers") {
            return j.offers.compactMap { $0.info(name: name, keyOf: Self.keyOf) }.sorted { $0.amount > $1.amount }
        }
        let key = KachatNames.hex(KachatNames.Codec.key(name))
        return try readChainState().offers.filter { $0.key == key }.map(KachatNames.RegistryState.info).sorted { $0.amount > $1.amount }
    }

    /// The offers `buyer` made that are still open.
    func myOffers(buyer: Data) async throws -> [KachatNames.OfferInfo] {
        try await prepare()
        if case .indexer(let base) = source {
            guard let address = Self.address(of: buyer) else { return [] }
            if let j = try await fromIndexer(KachatNames.IndexerAPI.OffersJSON.self, base, "/offers/by-buyer/\(address)") {
                return j.offers.compactMap { $0.info(name: nil, keyOf: Self.keyOf) }
            }
        }
        let me = KachatNames.hex(buyer)
        return try readChainState().offers.filter { $0.buyer == me }.map(KachatNames.RegistryState.info)
    }

    /// A name's history, newest first. The walker knows every registry transition it walked.
    func history(name: String) async throws -> [KachatNames.Event] {
        try await prepare()
        if case .indexer(let base) = source,
           let j = try await fromIndexer(KachatNames.IndexerAPI.EventsJSON.self, base, "/names/\(name)/history") {
            return j.events.map(\.event)
        }
        return try readChainState().events.filter { $0.name == name }.reversed()
    }

    /// Recent registry activity, newest first: every registration, renewal, extension, listing,
    /// sale, offer, transfer, release and reclaim. An indexer serves it at `GET /names/activity`;
    /// one without that endpoint yet answers only market events (`/market/activity`).
    func activity() async throws -> [KachatNames.Event] {
        try await prepare()
        if case .indexer(let base) = source {
            if let all: KachatNames.IndexerAPI.EventsJSON = try? await Self.get(base, "/names/activity") {
                return all.events.map(\.event)
            }
            if let j = try await fromIndexer(KachatNames.IndexerAPI.EventsJSON.self, base, "/market/activity") {
                return j.events.map(\.event)
            }
        }
        return Array(try readChainState().events.reversed().prefix(200))
    }

    /// What usernames have paid the network over the last 24 hours, 7 and 30 days and all time, in sompi
    /// (the Usernames screen's stats button). A name's price is paid to miners as fee. nil: this
    /// source can't tell (the screen shows "–").
    struct FeeStats: Equatable {
        var last24h: UInt64?
        var last7d: UInt64?
        var last30d: UInt64?
        var total: UInt64?
    }

    /// The indexer's `/names/activity/stats` fees (every .kachat transaction's inputs minus
    /// outputs, once each) for 24 hours, 7 days and all time; 30 days from its `last30d` once served
    /// (INDEXER_HANDOFF.md), until then the registry prices of the last 30 days' activity, which
    /// leave out only the network fee (about 0.1%). Without an indexer, or one with no fee totals,
    /// all four from the chain copy: its walked events and its day totals, which unlike the
    /// events are never trimmed (audit 2026-12-01 M10).
    func feeStats() async throws -> FeeStats {
        let m = try await prepare()
        let params = m.params
        let now = KachatNames.nowMs()
        let day: Int64 = 86_400_000
        // The indexer not answering (a transport error, a 5xx) is not the same as an indexer
        // that answered without fee totals (an older one: a 404 or no `fees`): both count from
        // the chain copy, but only the first, when the copy can't answer, is the error shown
        // (audit 2026-12-01 L29).
        var indexerError: Error?
        if case .indexer(let base) = source {
            var stats: KachatNames.IndexerAPI.NamesStatsJSON?
            do {
                let answer: KachatNames.IndexerAPI.NamesStatsJSON = try await Self.get(base, "/names/activity/stats")
                stats = answer
            } catch let error where Self.indexerIsDown(error) {
                indexerError = error
            } catch {
                stats = nil
            }
            if let fees = stats?.fees, let total = UInt64(fees.total), let week = fees.last7d.flatMap(UInt64.init) {
                let today = fees.last24h.flatMap(UInt64.init)
                if let month = fees.last30d.flatMap(UInt64.init) {
                    return FeeStats(last24h: today, last7d: week, last30d: month, total: total)
                }
                // Page the activity back past 30 days (about 200 events a page). A page that
                // fails counts the 30 days from the chain copy instead, or leaves them "–".
                var month: UInt64?
                do {
                    var events: [KachatNames.Event] = []
                    var cursor: String?
                    for _ in 0..<25 {
                        let path = "/names/activity?length=200" + (cursor.map { "&cursor=\($0)" } ?? "")
                        let page: KachatNames.IndexerAPI.EventsJSON = try await Self.get(base, path)
                        events += page.events.map(\.event)
                        cursor = page.next
                        guard let next = cursor, !next.isEmpty,
                              let oldest = events.last?.at, oldest > now - 30 * day else { break }
                    }
                    month = KachatNames.RegistryState.pricesPaid(events, since: now - 30 * day, params: params)
                } catch {
                    AppLog.log("[KachatNames] a page of the names activity failed (%@); counting 30 days from the chain copy", KachatNames.detail(error))
                    month = (try? await feeChainCopy(m))?.pricesPaid(since: now - 30 * day, params: params)
                }
                // never below the week's own total, which includes network fees
                return FeeStats(last24h: today, last7d: week, last30d: month.map { max($0, week) }, total: total)
            }
            if let indexerError {
                AppLog.log("[KachatNames] the names indexer didn't answer for fee totals (%@); counting them from the chain copy", KachatNames.detail(indexerError))
            } else {
                AppLog.log("[KachatNames] the names indexer sent no fee totals; counting them from the chain copy")
            }
        }
        let state: KachatNames.RegistryState
        do {
            state = try await feeChainCopy(m)
        } catch {
            throw indexerError ?? error
        }
        let total = state.pricesPaid(since: Int64.min, params: params)
        if total == nil { rebuildFeeDaysIfNeeded(m) }
        return FeeStats(
            last24h: state.pricesPaid(since: now - day, params: params),
            last7d: state.pricesPaid(since: now - 7 * day, params: params),
            last30d: state.pricesPaid(since: now - 30 * day, params: params),
            total: total
        )
    }

    /// The chain copy fee totals are counted from: the current one on the chain, else the
    /// standby copy (fee totals don't need it to the minute, only read to the tip once).
    private func feeChainCopy(_ m: KachatNames.Manifest) async throws -> KachatNames.RegistryState {
        if source == .chain { return try readChainState() }
        await loadChainCopyIfNeeded(m)
        guard let st = chainState, st.reachedTip == true else {
            throw KachatNames.Failure("the names indexer has no fee totals and the chain copy isn't read yet")
        }
        return st
    }

    // MARK: Fee totals for a copy saved before they existed (audit 2026-12-01 L25)

    /// Bumped when a rebuild filled in a copy's day totals: the stats screen loads again.
    @Published private(set) var feeTotalsRevision = 0
    private var feeRebuildTask: Task<Void, Never>?
    /// A finished rebuild's totals, waiting to be put on the copy: by the walk under way when it
    /// ends (it writes its own state over the copy), else at once (`adoptRebuiltFeeDays`).
    private var rebuiltFeeDays: (network: String, rebuild: KachatNames.RegistryState.FeeRebuild)?
    /// When the last rebuild failed or stopped short of the tip: it reads the whole history, so
    /// it isn't started again on every stats visit (audit 2026-12-01-3 R5). In memory only: a
    /// launch may try again.
    private var feeRebuildFailedAt: Date?
    private static let feeRebuildRetryAfter: TimeInterval = 6 * 3600

    /// A copy saved before the day totals existed, whose events were already trimmed, can't tell
    /// what usernames paid before its oldest event, so All Time stayed "–" for good. Rather than
    /// drop every saved copy (a format bump: every phone walks the whole history again, and a
    /// copy on the chain answers nothing until it's done), this walks the history once from the
    /// genesis on the side, in a throwaway state, only for such a copy, on an unmetered
    /// connection, and keeps only its day totals. The copy in use is never touched until then.
    private func rebuildFeeDaysIfNeeded(_ m: KachatNames.Manifest) {
        guard feeRebuildTask == nil, rebuiltFeeDays == nil,
              let st = chainState, st.feeDays == nil, st.events.count >= KachatNames.RegistryState.eventsKeep,
              !NetworkEpochMonitor.shared.isExpensivePath else { return }
        if let failed = feeRebuildFailedAt, Date().timeIntervalSince(failed) < Self.feeRebuildRetryAfter { return }
        AppLog.log("[KachatNames] the chain copy has no day totals and its events are trimmed; counting fees from the genesis")
        feeRebuildTask = Task { @MainActor [weak self] in
            var fresh = KachatNames.RegistryState.atGenesis(m)
            var counted = Set<String>()
            // every transaction it applies, untrimmed: the copy's catch-up check needs them all
            var applied = Set(fresh.applied)
            var reachedTip = false
            do {
                for _ in 0..<200 {
                    guard let self, self.preparedNetwork == m.network, !Task.isCancelled else { break }
                    let report = try await Self.walkOffMain(&fresh, m)
                    counted.formUnion(report.events.map(\.txId))
                    applied.formUnion(report.applied)
                    if report.stale || report.reachedTip || !report.ranOutOfRounds {
                        reachedTip = report.reachedTip && !report.stale
                        break
                    }
                }
            } catch {
                AppLog.log("[KachatNames] counting fees from the genesis failed: %@", KachatNames.detail(error))
            }
            // a cancelled one was let go by `reset`, which may have started another since
            guard let self, !Task.isCancelled else { return }
            self.feeRebuildTask = nil
            guard self.preparedNetwork == m.network else { return }
            guard reachedTip, fresh.feeDays != nil else {
                self.feeRebuildFailedAt = Date()
                return
            }
            self.feeRebuildFailedAt = nil
            self.rebuiltFeeDays = (m.network, KachatNames.RegistryState.FeeRebuild(fresh, counted: counted, applied: applied))
            if self.walkTask == nil { self.adoptRebuiltFeeDays(m) }
        }
    }

    private enum FeeAdoption {
        case adopted(KachatNames.RegistryState)
        /// the copy is behind the rebuild's tip: kept until a walk takes it past
        case notYet
        /// nothing to do any more (another network or registry, or the copy has totals)
        case moot
    }

    /// Puts a finished rebuild's totals on `state` when it still has none and has walked at least
    /// as far as the rebuild: the rebuild's days, plus the copy's own events the rebuild didn't
    /// count (applied after its tip). A copy still behind would add the transactions between its
    /// tip and the rebuild's a second time on its next walks (audit 2026-12-01-3 R1).
    private func withRebuiltFeeDays(_ state: KachatNames.RegistryState) -> FeeAdoption {
        guard let rebuilt = rebuiltFeeDays, rebuilt.network == state.network, state.feeDays == nil,
              let m = service.manifest, state.matches(m) else { return .moot }
        guard let filled = state.adoptingFeeDays(rebuilt.rebuild, params: m.params) else { return .notYet }
        return .adopted(filled)
    }

    private func adoptRebuiltFeeDays(_ m: KachatNames.Manifest) {
        guard let st = chainState else { return }
        switch withRebuiltFeeDays(st) {
        case .adopted(let filled):
            rebuiltFeeDays = nil
            chainState = filled
            saveChainCopy(filled)
            feeTotalsRevision += 1
        case .notYet:
            // the rebuild passed the copy while it ran: walk the copy on, and the walk puts the
            // totals on once it's caught up (`walk`)
            Task { @MainActor [weak self] in
                do {
                    _ = try await self?.walkShared(m)
                } catch {
                    AppLog.log("[KachatNames] walking the copy past the fee rebuild failed: %@", KachatNames.detail(error))
                }
            }
        case .moot:
            rebuiltFeeDays = nil
        }
    }

    /// The fixed prices (registry v4, baked into the pinned templates): sompi for a name's first
    /// period, and for every further one, by length 1, 2, 3, 4, 5+ bytes. nil until a manifest loads.
    var registerPrices: [UInt64]? { service.manifest?.params.registerPrices }
    var renewPrices: [UInt64]? { service.manifest?.params.renewPrices }

    /// The free gap a lapsed name's reclaim reopens - the two gaps around it, merged: where a
    /// claim of it registers. The claim sheet prices with it; the registration driver reclaims
    /// the old record first and then looks the gap up again.
    func claimGap(for n: KachatNames.NameInfo) async throws -> KachatNames.GapInfo {
        let gaps = try await exitGaps(for: n)
        return KachatNames.GapInfo(lo: gaps.below.lo, hi: gaps.above.hi, outpoint: gaps.below.outpoint)
    }

    /// `lookup` as the app shows a name to someone who wants it: a lapsed name is free to claim
    /// (claiming it frees the old record and registers it in one go - see the driver), in the
    /// gap its reclaim reopens.
    func claimLookup(_ name: String) async throws -> KachatNames.Lookup {
        let found = try await lookup(name)
        if case .registered(let n) = found, n.status(graceMs: graceMs) == .lapsed {
            return .free(name: n.name, gap: try? await claimGap(for: n))
        }
        return found
    }

    /// The two gaps around a registered name (what release and reclaim spend).
    func exitGaps(for n: KachatNames.NameInfo) async throws -> (below: KachatNames.GapInfo, above: KachatNames.GapInfo) {
        try await prepare()
        if case .indexer(let base) = source {
            guard let down = KachatNames.step(n.key, by: -1), let up = KachatNames.step(n.key, by: 1) else {
                throw KachatNames.Failure("no gaps around \(n.name)")
            }
            if let below = try await fromIndexer(KachatNames.IndexerAPI.GapJSON.self, base, "/names/gap/\(KachatNames.hex(down))"),
               let above = try await fromIndexer(KachatNames.IndexerAPI.GapJSON.self, base, "/names/gap/\(KachatNames.hex(up))") {
                guard let b = below.info, let a = above.info, b.hi == n.key, a.lo == n.key else {
                    throw KachatNames.Failure("the indexer has no gaps around \(n.name)")
                }
                return (b, a)
            }
        }
        guard let nb = try readChainState().neighbours(of: n.key) else { throw KachatNames.Failure("no gaps around \(n.name) yet - refresh") }
        return (KachatNames.RegistryState.info(nb.below), KachatNames.RegistryState.info(nb.above))
    }

    // MARK: - Identity and profiles

    /// The label and profile of an address (KACHAT_NAMES.md section 7). Without an indexer the
    /// label comes from the walked names and the profile from the address's own record on the
    /// chain (`chainProfile`); this wallet's own last write comes first.
    func identity(address: String) async throws -> KachatNames.Identity {
        let address = address.lowercased()
        // No registry on this network yet (mainnet): no names or label, only the profile.
        guard KachatNamesService.isLaunched else { return try await profileOnlyIdentity(address: address) }
        try await prepare()
        if case .indexer(let base) = source,
           let j = try await fromIndexer(KachatNames.IndexerAPI.IdentityJSON.self, base, "/identity/\(address)") {
            return j.identity
        }
        guard let key = Self.keyOf(address) else { return KachatNames.Identity(address: address, label: nil, names: [], profile: nil) }
        // held names: a name in grace still labels and resolves to its owner
        let owned = try await heldNames(owner: key)
        var profile = ownProfile(for: address)?.profile
        if profile == nil { profile = await chainProfile(address: address) }
        let label = KachatNames.label(owned: owned, primaryName: profile?.primaryName, graceMs: graceMs)
        return KachatNames.Identity(address: address, label: label, names: owned.map(\.name), profile: profile)
    }

    /// Whether `name` is a username `address` holds right now, checked as a typed name is before
    /// a send (`NameServicesClient.resolveKachat`): the registry's record of exactly that name,
    /// not lapsed, owned by exactly this address, and that record unspent on the chain
    /// (`confirmOnChain`). An `identity` label is only a claim (an indexer's can be false, so a
    /// scammer's address could read "alice"): anything shown as a username where money moves or
    /// a name's owner is named goes through this. False when it can't be checked.
    func nameBelongs(_ name: String, to address: String) async -> Bool {
        let canonical = KachatNames.Codec.normalize(name)
        guard KachatNamesService.isLaunched, KachatNames.Codec.isValid(canonical),
              let found = try? await lookup(canonical),
              case .registered(let n) = found, n.name == canonical,
              n.status(graceMs: graceMs) != .lapsed,
              let owner = Self.address(of: n.owner), owner.lowercased() == address.lowercased() else { return false }
        return (try? await confirmOnChain(n)) != nil
    }

    /// The username `address` goes by (its `identity` label, bare), only once `nameBelongs`
    /// confirms it; nil when it has none or it can't be confirmed.
    func verifiedUsername(address: String) async -> String? {
        guard let label = (try? await identity(address: address))?.label else { return nil }
        let canonical = KachatNames.Codec.normalize(label)
        return await nameBelongs(canonical, to: address) ? canonical : nil
    }

    /// The address's profile with no indexer: its latest record on the chain, looked for at most
    /// every half hour. Not found (too far back in a busy address's history, or the REST API not
    /// answering) keeps the profile already saved, since that is no proof it was ever cleared.
    private func chainProfile(address: String) async -> KachatNames.Profile? {
        let saved = identities[address]?.identity.profile
        if let at = chainProfileCheckedAt[address], Date().timeIntervalSince(at) < Self.chainProfileRecheck { return saved }
        // a long contact list asks for many at once: the rest are asked for on a later pass
        guard chainProfileLookups < Self.maxChainProfileLookups else { return saved }
        chainProfileLookups += 1
        defer { chainProfileLookups -= 1 }
        chainProfileCheckedAt[address] = Date()
        guard let record = await Self.latestProfileRecord(address: address) else { return saved }
        // the REST API's listing says who spent the coins; only the input's signature proves it
        let proof = await ChatService.shared.provenSender(of: record.txId, expected: address, myAddress: "")
        return proof == .proven ? record.profile : saved
    }

    private static let chainProfileRecheck: TimeInterval = 1800
    private static let maxChainProfileLookups = 3
    /// Two pages, newest first: profile records are rare, and this runs per person shown.
    private nonisolated static let profilePages = 2
    private nonisolated static let profilePageSize = 100

    /// The newest `kchat:1:profile:` record `address` wrote (KACHAT_NAMES.md section 7): one of
    /// its inputs is the address's and one of its outputs pays back to it, so only the key holder
    /// can write one. The caller checks the input's signature (`provenSender`): which address an
    /// input spends from is only the REST API's word.
    private nonisolated static func latestProfileRecord(address: String) async -> (txId: String, profile: KachatNames.Profile)? {
        let base = AppSettings.load().kaspaRestAPIURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = base.hasSuffix("/") ? String(base.dropLast()) : base
        let marker = KachatNames.hex(Data("kchat:1:profile:".utf8))
        for page in 0..<profilePages {
            guard let url = URL(string: "\(root)/addresses/\(address)/full-transactions?limit=\(profilePageSize)&offset=\(page * profilePageSize)&resolve_previous_outpoints=light&fields=transaction_id,is_accepted,payload,inputs,outputs,block_time"),
                  let (data, response) = try? await session.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
            for tx in list {
                if let accepted = tx["is_accepted"] as? Bool, !accepted { continue }
                guard let txId = tx["transaction_id"] as? String,
                      let payload = (tx["payload"] as? String)?.lowercased(), payload.hasPrefix(marker),
                      ((tx["inputs"] as? [[String: Any]]) ?? []).contains(where: { ($0["previous_outpoint_address"] as? String)?.lowercased() == address }),
                      ((tx["outputs"] as? [[String: Any]]) ?? []).contains(where: { ($0["script_public_key_address"] as? String)?.lowercased() == address }),
                      let json = Data(hexString: String(payload.dropFirst(marker.count))),
                      json.count <= KachatNames.Codec.maxProfileJSONBytes,
                      let profile = try? JSONDecoder().decode(KachatNames.Profile.self, from: json),
                      profile.v == 1 else { continue }
                return (txId, profile.sanitized())
            }
            if list.count < profilePageSize { break }
        }
        return nil
    }

    /// An address's profile where the network has no registry yet (mainnet): the indexer's
    /// `GET /profiles/{address}`, falling back to the record this device last wrote for its own
    /// address. The indexer answers 503 until it follows profiles on this network
    /// (kachat-indexer docs/KACHAT_PROFILES.md); then only this wallet's own profile shows.
    private func profileOnlyIdentity(address: String) async throws -> KachatNames.Identity {
        if let own = ownProfile(for: address)?.profile {
            return KachatNames.Identity(address: address, label: nil, names: [], profile: own)
        }
        // An indexer without profiles on this network answers 503 for every address: one such
        // answer pauses all profile lookups for ten minutes instead of one request per contact.
        // With no indexer to ask, the address's own record on the chain answers (`chainProfile`).
        // Not during the 503 pause: an indexer that doesn't serve profiles here isn't an outage,
        // and every contact would then fetch two large pages of history.
        let fromChain = { [self] in
            KachatNames.Identity(address: address, label: nil, names: [], profile: await chainProfile(address: address))
        }
        guard let base = Self.indexerBase() else { return await fromChain() }
        guard (profilesUnavailableUntil ?? .distantPast) < Date() else {
            throw KachatNames.Failure("profiles are not indexed on this network yet")
        }
        do {
            let j: KachatNames.IndexerAPI.ProfileJSON = try await Self.get(base, "/profiles/\(address)")
            return KachatNames.Identity(address: address, label: nil, names: [], profile: j.profile?.sanitized())
        } catch {
            if (error as? KachatNames.Failure)?.message.hasSuffix("answered 503") == true {
                profilesUnavailableUntil = Date().addingTimeInterval(600)
                throw error
            }
            guard Self.indexerIsDown(error) else { throw error }
            return await fromChain()
        }
    }

    // MARK: - People shown as an address

    private var unnamedSweepStarted = false
    private var unnamedSweepRunning = false
    /// The once-a-minute loop, only while an account is signed in (audit 2026-11-25 B19: it used
    /// to run on the sign-in screen forever, a `while let self` on a singleton).
    private var unnamedSweepTask: Task<Void, Never>?
    private var unnamedSweepWalletObserver: AnyCancellable?

    /// While the app is open, once a minute: everyone the app is showing as an address - a contact
    /// with no name you gave them (chat or Address Book) and no .kachat name known - may be asked
    /// again whether they have one. Never asked yet, or the last lookup failed (the registry
    /// still loading at launch): this pass. A "no name" answer backs off - asked again after 1,
    /// then 5, 15 and 60 minutes - and sooner (after a minute) only once the registry has seen
    /// new transactions (`revision`), since a name only appears through one (IOS-087). On the
    /// chain it also keeps the walk current and goes back to the indexer once it recovers.
    /// Started once, at launch; from then on it follows the signed-in account: Log Out, Delete
    /// Account and a switch stop the loop, and the next account starts it again.
    func startUnnamedIdentitySweep() {
        guard !unnamedSweepStarted else { return }
        unnamedSweepStarted = true
        unnamedSweepWalletObserver = WalletManager.shared.$currentWallet
            .map { $0?.publicAddress }
            .removeDuplicates()
            // after the assignment lands: `@Published` sends before the property changes
            .receive(on: DispatchQueue.main)
            .sink { [weak self] address in
                guard let self else { return }
                if address == nil {
                    self.unnamedSweepTask?.cancel()
                    self.unnamedSweepTask = nil
                } else if self.unnamedSweepTask == nil {
                    self.runUnnamedIdentitySweep()
                }
            }
    }

    private func runUnnamedIdentitySweep() {
        unnamedSweepTask = Task { @MainActor [weak self] in
            // the first pass once the app has settled after launch or sign-in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            while !Task.isCancelled, let self {
                let passAt = Date()
                if UIApplication.shared.applicationState == .active {
                    if self.source == .chain { await self.refreshIfStale(maxAge: 55) }
                    await self.refreshUnnamedIdentities()
                }
                // About once a minute, on the shared beat so it doesn't wake the radio by itself
                // (audit 2026-11-27 B5): every other beat on Wi-Fi, every beat on cellular.
                repeat {
                    await ForegroundBeat.sleepUntilNextBeat(offset: 1.6)
                } while !Task.isCancelled && Date().timeIntervalSince(passAt) < 55
            }
        }
    }

    private func refreshUnnamedIdentities() async {
        guard KachatNamesService.profilesEnabled, !unnamedSweepRunning,
              let me = WalletManager.shared.currentWallet?.publicAddress.lowercased() else { return }
        unnamedSweepRunning = true
        defer { unnamedSweepRunning = false }
        let book = AddressBookManager.shared
        var targets: [String] = []
        let byRecency = ContactsManager.shared.contacts.sorted {
            ($0.lastMessageAt ?? .distantPast) > ($1.lastMessageAt ?? .distantPast)
        }
        for contact in byRecency {
            let key = contact.address.lowercased()
            guard key != me, contact.assignedName == nil, book.entry(for: key)?.customName == nil,
                  NetworkType(address: key) != nil, NetworkType.isOnActiveNetwork(key) else { continue }
            if let entry = identities[key] {
                if entry.identity.label != nil { continue }
                let age = Date().timeIntervalSince(entry.at)
                let backoff = Self.unnamedBackoff[min(unnamedAnswers[key] ?? 0, Self.unnamedBackoff.count - 1)]
                let registryMoved = entry.revision != revision && age > 60
                if age < backoff, !registryMoved { continue }
            }
            targets.append(key)
        }
        guard !targets.isEmpty else { return }
        // One batch for everyone due (the indexer's /identity/batch), so a pass is a single
        // request however many contacts are unnamed - and nobody waits behind the 40-cap.
        if let found = await identitiesBatch(targets) {
            var anyChanged = false
            for key in targets {
                guard let identity = found[key] else {
                    // not in the answer (the indexer skipped it): a miss, asked again in a minute
                    identityMisses[key] = Date()
                    continue
                }
                identityMisses[key] = nil
                if storeFetchedIdentity(identity, for: key) { anyChanged = true }
                // one more "no name" in a row backs the next ask off further
                unnamedAnswers[key] = identity.label == nil ? (unnamedAnswers[key] ?? 0) + 1 : nil
            }
            if anyChanged { identitiesChanged() }
            return
        }
        // No batch (the chain walker - local lookups - or an indexer without the endpoint yet):
        // four at a time, the people you talk to most recently first.
        let due = Array(targets.prefix(40))
        var start = 0
        while start < due.count {
            guard UIApplication.shared.applicationState == .active else { return }
            let slice = due[start..<min(start + 4, due.count)]
            start += slice.count
            // per address: nil when the lookup failed, else whether the answer has no name
            let answers = await withTaskGroup(of: (String, Bool?).self) { group in
                for key in slice {
                    group.addTask { (key, await self.refreshIdentity(address: key).map { $0.label == nil }) }
                }
                var collected: [(String, Bool?)] = []
                for await answer in group { collected.append(answer) }
                return collected
            }
            for (key, unnamed) in answers {
                guard let unnamed else { continue }
                unnamedAnswers[key] = unnamed ? (unnamedAnswers[key] ?? 0) + 1 : nil
            }
        }
    }

    /// How long a "no name" answer is trusted by the sweep, by how many came in a row.
    private static let unnamedBackoff: [TimeInterval] = [60, 300, 900, 3600]
    /// "No name" answers in a row, per address (in memory: a relaunch starts over at a minute).
    private var unnamedAnswers: [String: Int] = [:]

    /// Looks the address's identity up now, whatever the cache holds (User Info > Rescan
    /// Profile), and stores the answer for every view that reads `cachedIdentity`.
    @discardableResult
    func refreshIdentity(address: String) async -> KachatNames.Identity? {
        guard KachatNamesService.profilesEnabled else { return nil }
        let key = address.lowercased()
        guard NetworkType(address: key) != nil, NetworkType.isOnActiveNetwork(key),
              let found = try? await identity(address: key) else { return nil }
        identityMisses[key] = nil
        if storeFetchedIdentity(found, for: key) { identitiesChanged() }
        return found
    }

    /// `refreshIdentity` for many at once: one `/identity/batch` request per 200 (audit 2026-12-10 M8). The answers
    /// filed, by lowercased address; nil when the batch isn't served (the chain walker, or an indexer without it), and
    /// the caller asks one by one.
    func refreshIdentities(addresses: [String]) async -> [String: KachatNames.Identity]? {
        guard KachatNamesService.profilesEnabled else { return nil }
        let keys = Array(Set(addresses.map { $0.lowercased() }.filter {
            NetworkType(address: $0) != nil && NetworkType.isOnActiveNetwork($0)
        }))
        guard !keys.isEmpty, let found = await identitiesBatch(keys) else { return nil }
        var anyChanged = false
        for (key, identity) in found {
            identityMisses[key] = nil
            if storeFetchedIdentity(identity, for: key) { anyChanged = true }
        }
        if anyChanged { identitiesChanged() }
        return found
    }

    /// Everyone at once: `POST /identity/batch` (one request and two set queries on the indexer,
    /// against one GET per address), keyed back by lowercased address. nil when the source is
    /// the chain walker (each lookup is local anyway) or the indexer doesn't serve the endpoint
    /// yet - the caller falls back to per-address lookups.
    private func identitiesBatch(_ addresses: [String]) async -> [String: KachatNames.Identity]? {
        guard KachatNamesService.isLaunched, !addresses.isEmpty else { return nil }
        guard (try? await prepare()) != nil, case .indexer(let base) = source else { return nil }
        struct BatchBody: Encodable { let addresses: [String] }
        struct BatchJSON: Decodable { let identities: [String: KachatNames.IndexerAPI.IdentityJSON] }
        var out: [String: KachatNames.Identity] = [:]
        // the indexer takes at most 200 per call
        for chunk in stride(from: 0, to: addresses.count, by: 200).map({ Array(addresses[$0..<min($0 + 200, addresses.count)]) }) {
            do {
                let answer: BatchJSON = try await Self.post(base, "/identity/batch", BatchBody(addresses: chunk))
                noteIndexerGaveData()
                // only the addresses asked for: an answer can't fill the cache with others
                let asked = Set(chunk)
                for (address, identity) in answer.identities {
                    let key = address.lowercased()
                    guard asked.contains(key) else { continue }
                    out[key] = identity.identity
                }
            } catch {
                if Self.indexerIsDown(error), indexerOutageConfirmed() { failOverToChain(after: error) }
                return nil
            }
        }
        return out
    }

    /// An identity changed: chats, contacts and the Address Book show people by these names and
    /// avatars, so they re-render, and the names shared with the extensions are synced.
    /// The two stores are told once for a burst, a second after its first change (smoothness
    /// audit 2026-11-27 C2): each answered batch pinged them at once, and every screen observing
    /// them (chats, groups, rooms, the Chats list) redrew mid-fling. Avatars and chat rows already
    /// redraw from the registry through `IdentityChangeTicker`.
    private func identitiesChanged() {
        ContactsManager.shared.scheduleSharedNameSync()
        guard !identityStorePingScheduled else { return }
        identityStorePingScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.identityStorePingDelay)
            self?.identityStorePingScheduled = false
            ContactsManager.shared.objectWillChange.send()
            AddressBookManager.shared.objectWillChange.send()
        }
    }
    private var identityStorePingScheduled = false
    private static let identityStorePingDelay: UInt64 = 1_000_000_000

    /// The address's cached `.kachat` label, never queuing a lookup: for work that isn't drawing
    /// (the names copied to the notification extension, audit 2026-11-27 T4), where
    /// `cachedIdentity` would ask the indexer again for every contact older than five minutes.
    func cachedIdentityLabelWithoutLookup(for address: String) -> String? {
        guard KachatNamesService.profilesEnabled else { return nil }
        let key = address.lowercased()
        guard NetworkType.isOnActiveNetwork(key) else { return nil }
        return identities[key]?.identity.label
    }

    /// The same for the whole identity: nil when this address was never looked up.
    func cachedIdentityWithoutLookup(for address: String) -> KachatNames.Identity? {
        guard KachatNamesService.profilesEnabled else { return nil }
        let key = address.lowercased()
        guard NetworkType.isOnActiveNetwork(key) else { return nil }
        return identities[key]?.identity
    }

    /// Files a fetched identity in the cache; true when it changed (the caller then calls
    /// `identitiesChanged`, once per batch rather than per address). An unchanged answer only
    /// stamps the entry fresh.
    /// `announce: false` leaves `objectWillChange` to the caller, once for a whole batch.
    private func storeFetchedIdentity(_ found: KachatNames.Identity, for key: String, announce: Bool = true) -> Bool {
        if identities[key]?.identity != found {
            if announce { objectWillChange.send() }
            identities[key] = CachedIdentity(identity: found, revision: revision, at: Date())
            trimIdentitiesInMemory()
            persistIdentities()
            return true
        }
        identities[key]?.revision = revision
        identities[key]?.at = Date()
        return false
    }

    /// Every cached identity with a name, as the app shows it ("alice.kachat"), keyed by lowercased
    /// address: the newest `limit`. For the notification extension (`SharedDataManager`). Empty
    /// while profiles are off.
    func knownIdentityNames(limit: Int) -> [String: String] {
        guard KachatNamesService.profilesEnabled else { return [:] }
        var out: [String: String] = [:]
        for (key, entry) in identities.sorted(by: { $0.value.at > $1.value.at }) {
            guard out.count < limit, NetworkType.isOnActiveNetwork(key),
                  let label = entry.identity.label, !label.isEmpty else { continue }
            out[key] = KachatNameLabel.display(label)
        }
        return out
    }

    /// The address's `.kachat` identity as the app shows it, from a cache that fills in the
    /// background: callable from any view body (on mainnet, profile only). An answer is
    /// re-asked once the registry moved on or after five minutes, and this wallet's own saved
    /// profile always wins for its own address. When an answer lands, views that read contact
    /// and Address Book names re-render (`identitiesChanged`).
    func cachedIdentity(for address: String) -> KachatNames.Identity? {
        guard KachatNamesService.profilesEnabled else { return nil }
        let key = address.lowercased()
        // the prefix alone (the key is already lowercased): this runs for every avatar and name
        // on screen, on every redraw while scrolling
        let network: NetworkType? = key.hasPrefix("kaspa:") ? .mainnet : (key.hasPrefix("kaspatest:") ? .testnet : nil)
        guard let network, network == AppSettings.activeNetwork else { return nil }
        let entry = identities[key]
        let now = Date()
        // Five minutes old, or older than a minute once the registry changed: every refresh
        // bumps `revision`, and re-asking for every address on screen after each one cost a
        // request per avatar and redrew the whole list as each answer came back.
        let stale = entry.map {
            let age = now.timeIntervalSince($0.at)
            return age > 300 || ($0.revision != revision && age > 60)
        } ?? true
        // a failed lookup (the registry still loading, a network blip) is asked again after a
        // minute, not five - until then the person shows as their address
        let missedRecently = identityMisses[key].map { now.timeIntervalSince($0) < 60 } ?? false
        if stale, !missedRecently, !identityLookups.contains(key) {
            identityLookups.insert(key)
            identityBatchQueue.append(key)
            if !identityBatchScheduled {
                identityBatchScheduled = true
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: Self.identityBatchDelay)
                    await self?.flushIdentityBatch()
                }
            }
        }
        var identity = entry?.identity
        if let own = ownProfile(for: key)?.profile {
            identity = identity ?? KachatNames.Identity(address: key, label: nil, names: [], profile: nil)
            identity?.profile = own
        }
        return identity
    }

    /// Looks up everyone `cachedIdentity` queued in the last moment: one `/identity/batch`
    /// request (200 a call), or, where there's no batch (the chain walker, an older indexer),
    /// eight at a time. The answers are filed together and views redraw once (audit 2026-11-21,
    /// #31).
    private func flushIdentityBatch() async {
        let keys = identityBatchQueue
        identityBatchQueue = []
        identityBatchScheduled = false
        guard !keys.isEmpty else { return }
        var found: [String: KachatNames.Identity] = [:]
        var answered = Set<String>()
        if let batch = await identitiesBatch(keys) {
            found = batch
            answered = Set(keys)
        } else {
            var start = 0
            while start < keys.count {
                let slice = keys[start..<min(start + 8, keys.count)]
                start += slice.count
                let answers = await withTaskGroup(of: (String, KachatNames.Identity?).self) { group in
                    for key in slice {
                        group.addTask { (key, try? await self.identity(address: key)) }
                    }
                    var collected: [(String, KachatNames.Identity?)] = []
                    for await answer in group { collected.append(answer) }
                    return collected
                }
                for (key, identity) in answers {
                    if let identity { found[key] = identity }
                    answered.insert(key)
                }
            }
        }
        var anyChanged = false
        for key in keys {
            identityLookups.remove(key)
            guard answered.contains(key), let identity = found[key] else {
                // failed, or not in the batch's answer: asked again in a minute
                identityMisses[key] = Date()
                continue
            }
            identityMisses[key] = nil
            if storeFetchedIdentity(identity, for: key, announce: false) { anyChanged = true }
        }
        if anyChanged {
            objectWillChange.send()
            identitiesChanged()
        }
    }

    // MARK: Profile cache on disk

    private nonisolated static let identitiesFile = "identities.json"
    private static let identitiesKeep = 1000

    /// The identities cached on the last run. Each is marked stale (an impossible revision), so it
    /// is shown at once and re-fetched on first use.
    private nonisolated static func loadIdentities() -> [String: CachedIdentity] {
        guard let data = KachatProfileCache.read(identitiesFile),
              let stored = try? JSONDecoder().decode([String: CachedIdentity].self, from: data) else { return [:] }
        return stored.mapValues { var c = $0; c.revision = -1; return c }
    }

    /// Reads the saved identities off the main thread and files them under whatever was looked up meanwhile (those
    /// are newer). A clear before they land keeps them out (audit 2026-12-10-4 L7).
    private func loadSavedIdentities() {
        Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { Self.loadIdentities() }.value
            guard let self, !self.identitiesLoaded else { return }
            self.identitiesLoaded = true
            if !loaded.isEmpty {
                var merged = loaded
                for (key, entry) in self.identities { merged[key] = entry }
                self.objectWillChange.send()
                self.identities = merged
                self.trimIdentitiesInMemory()
                self.identitiesChanged()
            }
            if self.identitiesPersistWanted {
                self.identitiesPersistWanted = false
                self.persistIdentities()
            }
        }
    }

    /// Past the cap, the least recently stamped go, a hundred at a time so it isn't a sort per lookup.
    private func trimIdentitiesInMemory() {
        guard identities.count > Self.identitiesInMemoryCap else { return }
        let drop = identities.count - Self.identitiesInMemoryCap + 100
        var kept = identities
        for (key, _) in identities.sorted(by: { $0.value.at < $1.value.at }).prefix(drop) { kept[key] = nil }
        identities = kept
    }

    private func persistIdentities() {
        guard !identitiesPersistScheduled else { return }
        identitiesPersistScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self else { return }
            self.identitiesPersistScheduled = false
            self.writeIdentities()
        }
    }

    /// The trim, the encoding and the write run off the main thread, in order with every other profile-cache write
    /// and clear (audit 2026-12-10-4 L2, L7).
    private func writeIdentities() {
        guard identitiesLoaded else {
            identitiesPersistWanted = true
            return
        }
        let snapshot = identities
        let keepCount = Self.identitiesKeep
        KachatProfileCache.writeInOrder(Self.identitiesFile) {
            var keep = snapshot
            if keep.count > keepCount {
                for (k, _) in keep.sorted(by: { $0.value.at < $1.value.at }).prefix(keep.count - keepCount) { keep[k] = nil }
            }
            return try? JSONEncoder().encode(keep)
        }
    }

    /// Settings > Storage > Cache > Profiles: forgets every cached identity (on disk too). Views
    /// re-fetch them as they need them. This device's own saved profile record is not cache and
    /// stays.
    func clearProfileCache() {
        objectWillChange.send()
        identities = [:]
        // a launch's read of the file still under way must not bring them back
        identitiesLoaded = true
        identitiesPersistWanted = false
        identityMisses = [:]
        identityLookups = []
        KachatProfileCache.removeInOrder(Self.identitiesFile)
        revision += 1
        ContactsManager.shared.objectWillChange.send()
        AddressBookManager.shared.objectWillChange.send()
    }

    /// The profile record this device last wrote for `address`.
    func ownProfile(for address: String) -> OwnProfile? {
        let address = address.lowercased()
        if let p = ownProfiles[address] { return p }
        guard !ownProfileMisses.contains(address) else { return nil }
        guard let data = Self.readFile(Self.profileFile(address), network: Self.profileNetwork(address)), let p = try? JSONDecoder().decode(OwnProfile.self, from: data) else {
            ownProfileMisses.insert(address)
            return nil
        }
        ownProfiles[address] = p
        return p
    }

    func noteOwnProfile(_ profile: KachatNames.Profile, address: String, txId: String) {
        storeOwnProfile(OwnProfile(address: address.lowercased(), profile: profile.sanitized(), txId: txId, at: KachatNames.nowMs()))
    }

    private func storeOwnProfile(_ record: OwnProfile) {
        ownProfiles[record.address] = record
        ownProfileMisses.remove(record.address)
        if let data = try? JSONEncoder().encode(record) {
            Self.writeFile(Self.profileFile(record.address), data, network: Self.profileNetwork(record.address))
        }
        revision += 1
    }

    /// Brings this device's copy of its own profile up to date with the chain, so a profile saved
    /// on another device - KaChat for Android or Desktop, another iPhone - shows here too, and the
    /// editor starts from it instead of overwriting it with an older one. The indexer's record
    /// (`GET /profiles/{address}`, every network) is adopted when this device has none (a fresh
    /// import) or when it is a different, newer record. The local copy stays when it is the same
    /// record or newer (the indexer hasn't seen this device's latest save yet).
    /// False when the indexer didn't answer, so what this phone holds may be old or nothing.
    @discardableResult
    func syncOwnProfile(address: String) async -> Bool {
        guard KachatNamesService.profilesEnabled, let base = Self.indexerBase() else { return true }
        let key = address.lowercased()
        guard NetworkType.isOnActiveNetwork(key) else { return true }
        guard let j: KachatNames.IndexerAPI.ProfileJSON = try? await Self.get(base, "/profiles/\(key)"),
              j.address.lowercased() == key else { return false }
        guard let remote = j.profile?.sanitized(), let txId = j.txId else { return true }
        if let local = ownProfile(for: key) {
            guard local.txId != txId, let at = j.updatedAt, at > local.at else { return true }
        }
        AppLog.log("[KachatNames] own profile updated from the chain (saved on another device): %@", String(txId.prefix(12)))
        storeOwnProfile(OwnProfile(address: key, profile: remote, txId: txId, at: j.updatedAt ?? KachatNames.nowMs()))
        return true
    }

    /// An offer this wallet just created: tracked by the walker from now on.
    func trackOffer(_ offer: KachatNames.OfferInfo) {
        if walkTask != nil { offersTrackedDuringWalk.append(offer) }
        guard var st = chainState else {
            // let go while the indexer answers (audit 2026-12-10-4 M13): read back, tracked and saved, so a failover
            // still knows this device's offer
            guard walkTask == nil, let m = service.manifest else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.loadChainCopyIfNeeded(m)
                guard self.walkTask == nil, self.cacheNetwork == m.network, var loaded = self.chainState else {
                    if self.walkTask != nil { self.offersTrackedDuringWalk.append(offer) }
                    return
                }
                loaded.trackOffer(offer, at: KachatNames.nowMs())
                self.chainState = loaded
                self.saveChainCopy(loaded)
                self.revision += 1
                self.releaseChainCopyIfIndexerServes()
            }
            return
        }
        st.trackOffer(offer, at: KachatNames.nowMs())
        chainState = st
        saveChainCopy(st)
        revision += 1
    }

    // MARK: - Addresses

    nonisolated static func address(of xonly: Data) -> String? {
        guard xonly.count == 32 else { return nil }
        return KaspaAddress(hrp: KachatNamesService.addressPrefix, type: .pubKey, payload: xonly).address
    }

    /// The x-only key of a Schnorr address on the network the app runs on.
    nonisolated static func keyOf(_ address: String) -> Data? {
        guard let a = KaspaAddress(address: address.lowercased()), a.hrp == KachatNamesService.addressPrefix, a.type == .pubKey, a.payload.count == 32 else { return nil }
        return a.payload
    }

    /// The network prefix plus both ends of the address on one line:
    /// `kaspatest:qr4x7k...a9z2pq`. Used where the full address doesn't fit (the Owner card).
    nonisolated static func compactAddress(_ address: String) -> String {
        guard let colon = address.firstIndex(of: ":") else { return address }
        let prefix = address[...colon]
        let body = address[address.index(after: colon)...]
        guard body.count > 14 else { return address }
        return "\(prefix)\(body.prefix(6))...\(body.suffix(6))"
    }

    /// `kaspatest:qr...xyz4`.
    nonisolated static func shortAddress(_ address: String) -> String {
        guard address.count > 20 else { return address }
        return "\(address.prefix(14))...\(address.suffix(6))"
    }

    // MARK: - HTTP

    private nonisolated static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    /// The largest answer from the names indexer that is decoded at all: a page of 200 events or
    /// listings, or 200 identities, is far below it (audit 2026-11-21, #19).
    private nonisolated static let maxResponseBytes = 4_000_000

    /// Off the main actor: listings, history and activity answers decode on the shared pool.
    private nonisolated static func get<T: Decodable & SendableMetatype>(_ base: String, _ path: String) async throws -> T {
        guard let url = URL(string: base + path) else { throw KachatNames.Failure("bad indexer URL") }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            if code == 404 { throw KachatNames.Failure("not found") }
            throw KachatNames.Failure("the names indexer answered \(code)")
        }
        guard data.count <= maxResponseBytes else { throw KachatNames.Failure("the names indexer's answer is too large") }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Off the main actor, like `get`: a JSON POST to the names indexer.
    private nonisolated static func post<Body: Encodable, T: Decodable>(_ base: String, _ path: String, _ body: Body) async throws -> T {
        guard let url = URL(string: base + path) else { throw KachatNames.Failure("bad indexer URL") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            if code == 404 { throw KachatNames.Failure("not found") }
            throw KachatNames.Failure("the names indexer answered \(code)")
        }
        guard data.count <= maxResponseBytes else { throw KachatNames.Failure("the names indexer's answer is too large") }
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - Cache files (Application Support/KachatNames/<network>/)

    private nonisolated static func directory(network: String = KachatNamesService.networkName) -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("KachatNames", isDirectory: true).appendingPathComponent(network, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static func readFile(_ name: String, network: String = KachatNamesService.networkName) -> Data? {
        guard let dir = directory(network: network) else { return nil }
        return try? Data(contentsOf: dir.appendingPathComponent(name))
    }

    nonisolated static func writeFile(_ name: String, _ data: Data, network: String = KachatNamesService.networkName) {
        guard let dir = directory(network: network) else { return }
        try? data.write(to: dir.appendingPathComponent(name), options: .atomic)
    }

    /// The cache folder an address's own profile lives in: its network's (testnet keeps the
    /// registry's folder, so profiles saved before mainnet profiles existed are still found).
    private static func profileNetwork(_ address: String) -> String {
        NetworkType(address: address) == .mainnet ? "mainnet" : "testnet-10"
    }

    static func walletSuffix(_ address: String) -> String {
        KeychainService.walletHashSuffix(address.lowercased())
    }

    private static func profileFile(_ address: String) -> String { "profile-\(walletSuffix(address)).json" }

    private nonisolated static func loadCache(_ m: KachatNames.Manifest) -> KachatNames.RegistryState? {
        guard let data = readFile("registry.json"),
              let st = try? JSONDecoder().decode(KachatNames.RegistryState.self, from: data),
              st.matches(m), (try? st.checkInvariants()) != nil else { return nil }
        return st
    }

    /// The whole registry as JSON. Called off the main thread (`saveChainCopy`), which keeps the
    /// writes in order.
    private nonisolated static func saveCache(_ st: KachatNames.RegistryState, network: String) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(st) { writeFile("registry.json", data, network: network) }
    }
}

// MARK: - Social profile: avatar, banner and bio (looked up on the device)

/// The profile cache folder (Caches/KachatProfiles): what the app knows about people's profiles -
/// their identity records and the avatars, banners and bios looked up from their social links.
/// Rebuilt on demand, so it lives in Caches and is measured and cleared by Settings > Storage >
/// Cache > Profiles (with the avatar and banner images, `KNSProfileImageCacheControl`).
enum KachatProfileCache {
    static var directory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("KachatProfiles", isDirectory: true)
    }

    static func read(_ name: String) -> Data? {
        guard let url = directory?.appendingPathComponent(name) else { return nil }
        return try? Data(contentsOf: url)
    }

    static func write(_ name: String, _ data: Data) {
        guard let dir = directory else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: dir.appendingPathComponent(name), options: .atomic)
    }

    static func remove(_ name: String) {
        guard let url = directory?.appendingPathComponent(name) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Writes and removes run here one after another, in the order asked: unordered detached writes let an older
    /// snapshot land last, or a write undo a clear (audit 2026-12-10-4 L2).
    private static let queue = DispatchQueue(label: "kachat.profile-cache", qos: .utility)

    static func writeInOrder(_ name: String, _ data: Data) {
        queue.async { KachatProfileCache.write(name, data) }
    }

    /// `make` runs on the queue (a sort and an encode kept off the main thread); nil writes nothing.
    static func writeInOrder(_ name: String, _ make: @escaping @Sendable () -> Data?) {
        queue.async {
            guard let data = make() else { return }
            KachatProfileCache.write(name, data)
        }
    }

    static func removeInOrder(_ name: String) {
        queue.async { KachatProfileCache.remove(name) }
    }
}

/// Turns a profile's social link (`KachatNames.SocialSource`) into what that platform shows right
/// now - avatar, banner, bio - and caches the answer on this device; no indexer involved.
///
/// The cache holds the picture URLs and the bio; `KNSAvatarView` / `KNSBannerImageView` download
/// and keep the images. An answer is fresh for 5 days; a stale one is still shown while it is
/// looked up again. When the platform answers but no longer shows something (taken down, account
/// gone), it is dropped at once, so the platform's moderation carries over. When the platform
/// can't be reached, the last answer stays.
@MainActor
final class KachatSocialImageResolver: ObservableObject {
    static let shared = KachatSocialImageResolver()

    private struct Entry: Codable {
        var profile: KachatNames.SocialProfile
        var checkedAt: Date
        /// Shown for you, a contact, an Address Book entry or a profile you opened: evicted last
        /// (audit 2026-12-10-2 L10). Nil in files saved before.
        var kept: Bool? = nil
    }

    /// The cache file in `KachatProfileCache` (it lived in UserDefaults before 2026-10-07).
    private static let cacheFile = "social.json"
    private static let legacyDefaultsKey = "kachat_social_profile_cache"
    /// Avatars, banners and bios are looked up afresh once their answer is 5 days old, so an
    /// updated profile reaches everyone eventually (the last answer shows meanwhile).
    private static let freshFor: TimeInterval = 5 * 24 * 3600
    /// Answers kept for anyone else (Posts authors, room members).
    private static let maxEntries = 500
    /// All answers, kept ones included: still bounded.
    private static let maxEntriesWithKept = 2_000
    /// The link-preview crawler user agent: X, TikTok and others serve their Open Graph tags to it.
    private static let crawlerAgent = "facebookexternalhit/1.1"
    /// A desktop browser: YouTube's desktop channel page carries the banner in plain form (the
    /// mobile page escapes it); GitHub's API wants a User-Agent.
    private static let browserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    /// Not `@Published`: a re-check that finds the same profile only stamps `checkedAt`, and
    /// that must not redraw every avatar on screen. `objectWillChange` is sent by hand when a
    /// profile really changes.
    private var entries: [String: Entry] = [:]
    private var inFlight: [String: Task<Lookup, Never>] = [:]
    /// Links a view body already started a lookup for: `profile(for:address:)` runs on every redraw of
    /// every avatar, and must start one lookup, not one per redraw.
    private var requested: Set<String> = []
    /// When a link's platform last couldn't be reached: not asked again for ten minutes, so an
    /// unreachable platform isn't hit again on every redraw.
    private var unreachableAt: [String: Date] = [:]
    private static let unreachableRetry: TimeInterval = 600
    private var persistScheduled = false

    private init() {
        if let data = KachatProfileCache.read(Self.cacheFile),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = decoded
        } else if let data = UserDefaults.standard.data(forKey: Self.legacyDefaultsKey),
                  let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            // moved out of UserDefaults into the measurable, clearable profile cache folder
            entries = decoded
            KachatProfileCache.write(Self.cacheFile, data)
        }
        UserDefaults.standard.removeObject(forKey: Self.legacyDefaultsKey)
        // Answers with nothing at all are looked up again once: earlier builds cached FxTwitter's
        // wrong "User not found" as an account with no avatar, banner or bio for a day.
        if !UserDefaults.standard.bool(forKey: Self.emptyRecheckKey) {
            entries = entries.filter { $0.value.profile != KachatNames.SocialProfile() }
            UserDefaults.standard.set(true, forKey: Self.emptyRecheckKey)
        }
    }

    private static let emptyRecheckKey = "kachat_social_empty_rechecked_v1"

    /// Settings > Storage > Cache > Profiles: forgets every looked-up avatar, banner and bio;
    /// they are looked up again when next shown.
    func clearAll() {
        objectWillChange.send()
        entries = [:]
        requested = []
        openedAddresses = []
        unreachableAt = [:]
        inFlight.values.forEach { $0.cancel() }
        inFlight = [:]
        KachatProfileCache.removeInOrder(Self.cacheFile)
    }

    /// The stored answer for `source`, however old - read only, no lookup started. The profile
    /// editor's preview rows use it: a Form rebuilds rows on scroll, and one scrolled back in
    /// must show its answer again at once instead of debouncing and looking it up afresh.
    func cachedProfile(_ source: KachatNames.SocialSource) -> KachatNames.SocialProfile? {
        entries[source.link]?.profile
    }

    // MARK: Who may be looked up (audit 2026-11-21, #17)

    /// Addresses whose profile screen the person opened this session (a tap): their social links
    /// may be looked up from then on, wherever they show.
    private var openedAddresses: Set<String> = []

    /// Log Out and every switch: the profiles one account opened don't open lookups for the next (audit 2026-12-10-5 L3).
    func forgetOpenedProfiles() {
        openedAddresses = []
    }

    /// THE gate for every social lookup a view starts. A lookup tells X, YouTube, GitHub and the
    /// rest the viewer's IP and whose profile they looked at, so it happens only for your own
    /// account, people in your Contacts (Address Book) or chats, and anyone whose profile you
    /// opened. Anyone else (a KaPost author, a room member scrolled past) shows the initials avatar
    /// and contacts no one.
    /// `SocialSource(link:for: .avatar)`, parsed once per link: every avatar on screen asks on
    /// every redraw while scrolling, and the parse runs URLComponents and splits the path.
    private var avatarSources: [String: KachatNames.SocialSource?] = [:]

    private func avatarSource(_ link: String) -> KachatNames.SocialSource? {
        if let cached = avatarSources[link] { return cached }
        let source = KachatNames.SocialSource(link: link, for: .avatar)
        if avatarSources.count > 1000 { avatarSources.removeAll() }
        avatarSources[link] = source
        return source
    }

    func mayLookUp(address: String?) -> Bool {
        guard let address, !address.isEmpty else { return false }
        let key = address.lowercased()
        if openedAddresses.contains(key) { return true }
        if let own = WalletManager.shared.currentWallet?.publicAddress, own.lowercased() == key { return true }
        if AddressBookManager.shared.entry(for: address) != nil { return true }
        if ContactsManager.shared.getContact(byAddress: address) != nil || ContactsManager.shared.getContact(byAddress: key) != nil {
            return true
        }
        return false
    }

    /// A profile screen for `address` is open (the person tapped it): its links may be looked
    /// up, and avatars already on screen for it redraw once so they show it too.
    func noteProfileOpened(_ address: String?) {
        guard let address, !address.isEmpty else { return }
        let (inserted, _) = openedAddresses.insert(address.lowercased())
        guard inserted else { return }
        // called from view bodies: never publish during one
        DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
    }

    /// For a profile SCREEN the person opened (`KachatLive.profileBanner` / `profileBio`,
    /// `ChatInfoView`): notes the address as opened, then answers like `profile(for:address:)`.
    func openedProfile(for link: String?, address: String?) -> KachatNames.SocialProfile? {
        noteProfileOpened(address)
        return profile(for: link, address: address)
    }

    /// The cached profile for `link` (the social link `address` set on its profile), starting a
    /// lookup when there is none or it is stale. Nil, with no lookup and no cached answer, when
    /// `mayLookUp(address:)` says no. Views read this in `body`; the published cache re-renders
    /// them when the lookup lands.
    /// `allowLookUp`: inside Posts, any author may be looked up (owner, 2026-11-30). Otherwise an
    /// address `mayLookUp` refuses starts no lookup, but an answer already saved still shows
    /// (the in-memory `openedAddresses` emptied on every restart, so avatars went blank again).
    func profile(for link: String?, address: String?, allowLookUp: Bool = false) -> KachatNames.SocialProfile? {
        guard let link, let source = avatarSource(link) else { return nil }
        let key = source.link
        let entry = entries[key]
        if !allowLookUp {
            guard mayLookUp(address: address) else { return entry?.profile }
            // a contact's (or yours, or an opened profile's) answer outlasts strangers' in the cache
            if let entry, entry.kept != true { entries[key]?.kept = true }
        }
        let now = Date()
        let stale = entry.map { now.timeIntervalSince($0.checkedAt) > Self.freshFor } ?? true
        let unreachableRecently = unreachableAt[key].map { now.timeIntervalSince($0) < Self.unreachableRetry } ?? false
        if stale, !unreachableRecently, inFlight[key] == nil, !requested.contains(key) {
            requested.insert(key)
            Task {
                _ = await self.resolve(source, maxAge: Self.freshFor)
                self.requested.remove(key)
            }
        }
        return entry?.profile
    }

    /// Looks these profile links up again now, whatever the cache holds (User Info > Rescan
    /// Profile): an avatar, banner or bio changed on the platform shows at once. Returns the
    /// fresh answers by link.
    func rescan(_ links: [String?]) async -> [String: KachatNames.SocialProfile] {
        var answers: [String: KachatNames.SocialProfile] = [:]
        for link in Set(links.compactMap { $0 }) {
            guard let source = KachatNames.SocialSource(link: link, for: .avatar) else { continue }
            unreachableAt[source.link] = nil
            if let profile = await resolve(source, maxAge: 0).profile { answers[link] = profile }
        }
        return answers
    }

    /// What a lookup came back with.
    enum Lookup: Equatable {
        /// The platform answered (possibly with nothing: taken down, account gone).
        case answered(KachatNames.SocialProfile)
        /// It couldn't be reached in time; the last answer this device had, if any.
        case unreachable(KachatNames.SocialProfile?)

        var profile: KachatNames.SocialProfile? {
            switch self {
            case .answered(let p): return p
            case .unreachable(let p): return p
            }
        }
    }

    /// Hard limit for one lookup, every request and fallback included: a preview never spins
    /// longer than this. Each step has its own shorter timeout (`fetch(timeout:)`), so a slow
    /// first source can't use up the time the next one needs.
    private static let deadline: UInt64 = 20_000_000_000

    /// Looks the profile up now, sharing a lookup in flight.
    @discardableResult
    func resolve(_ source: KachatNames.SocialSource, maxAge: TimeInterval = 300) async -> Lookup {
        let key = source.link
        // A recent answer is the answer: three fields on one account cost one request.
        if let entry = entries[key], Date().timeIntervalSince(entry.checkedAt) < maxAge {
            return .answered(entry.profile)
        }
        if let running = inFlight[key] { return await running.value }
        let task = Task<Lookup, Never> { [weak self] in
            let started = Date()
            let outcome = await Self.withDeadline { await Self.lookUp(source) }
            AppLog.log("[KachatSocial] %@ %@ in %.1fs", source.platform.rawValue,
                       outcome == nil ? "unreachable" : "answered", Date().timeIntervalSince(started))
            guard let self else { return .unreachable(nil) }
            guard let answered = outcome else {
                self.unreachableAt[key] = Date()
                return .unreachable(self.entries[key]?.profile) // keep the last answer
            }
            self.unreachableAt[key] = nil
            if self.entries[key]?.profile != answered { self.objectWillChange.send() }
            self.entries[key] = Entry(profile: answered, checkedAt: Date(), kept: self.entries[key]?.kept)
            self.persist()
            return .answered(answered)
        }
        inFlight[key] = task
        let value = await task.value
        inFlight[key] = nil
        return value
    }

    /// `work`'s result, or nil once the deadline passes (the work is cancelled).
    private nonisolated static func withDeadline(_ work: @escaping @Sendable () async -> KachatNames.SocialProfile?) async -> KachatNames.SocialProfile? {
        await withTaskGroup(of: KachatNames.SocialProfile??.self) { group in
            group.addTask { .some(await work()) }
            group.addTask {
                try? await Task.sleep(nanoseconds: deadline)
                return .none
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? nil
        }
    }

    /// One disk write for a burst of answers, off the main thread.
    private func persist() {
        guard !persistScheduled else { return }
        persistScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self else { return }
            self.persistScheduled = false
            self.writeEntries()
        }
    }

    private func writeEntries() {
        // Strangers' answers go first, oldest first; kept ones only past the overall cap
        // (audit 2026-12-10-2 L10: contacts' pictures used to be the first to go).
        let unkept = entries.filter { $0.value.kept != true }
        if unkept.count > Self.maxEntries {
            let oldest = unkept.sorted { $0.value.checkedAt < $1.value.checkedAt }.prefix(unkept.count - Self.maxEntries)
            for (k, _) in oldest { entries[k] = nil }
        }
        if entries.count > Self.maxEntriesWithKept {
            let oldest = entries.sorted { $0.value.checkedAt < $1.value.checkedAt }.prefix(entries.count - Self.maxEntriesWithKept)
            for (k, _) in oldest { entries[k] = nil }
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        // in order with the clear below (audit 2026-12-10-4 L2)
        KachatProfileCache.writeInOrder(Self.cacheFile, data)
    }

    /// The platform's answer (possibly empty: taken down, account gone), or nil when it
    /// couldn't be reached or answered with an error - nothing is known then.
    private nonisolated static func lookUp(_ source: KachatNames.SocialSource) async -> KachatNames.SocialProfile? {
        typealias S = KachatNames.SocialSource
        switch source.platform {
        case .discord:
            guard let url = URL(string: "https://discord.com/api/v10/invites/\(source.handle)"),
                  let (data, status) = await fetch(url, agent: browserAgent) else { return nil }
            // no such invite (a username typed instead of an invite code, or one that expired)
            if status == 404 { return KachatNames.SocialProfile(notFound: true) }
            guard status == 200 else { return nil }
            return KachatNames.SocialProfile(avatar: S.discordImage(fromInviteJSON: data, kind: .avatar),
                                             banner: S.discordImage(fromInviteJSON: data, kind: .banner),
                                             bio: S.discordDescription(fromInviteJSON: data))
        case .x:
            // FxTwitter first: one small JSON answer with avatar, banner and bio. X's own page
            // (served to link-preview crawlers) is the fallback, and unavatar.io the last resort
            // for the avatar alone. Each step's outcome is logged: a phone network can be
            // challenged or rate-limited where a desktop is not.
            if let url = URL(string: "https://api.fxtwitter.com/\(source.handle)") {
                let answer = await fetch(url, agent: browserAgent, timeout: 5)
                // Only a profile is taken from FxTwitter. Its "User not found" is not final: it
                // says that for real accounts too (@Curiousbeing99, 2026-10-07), so X's own page
                // below decides whether the account is gone.
                if let (data, status) = answer, status == 200,
                   let p = S.fxTwitterProfile(fromJSON: data), p != KachatNames.SocialProfile() {
                    return p
                }
                AppLog.log("[KachatSocial] x %@: FxTwitter %@", KachatNamesActions.logTag(source.handle),
                           answer.map { "HTTP \($0.1)" } ?? "no answer")
            }
        case .github:
            guard let url = URL(string: "https://api.github.com/users/\(source.handle)"),
                  let (data, status) = await fetch(url, agent: browserAgent) else { return nil }
            if status == 404 { return KachatNames.SocialProfile() }
            guard status == 200 else { return nil }
            let gh = S.githubProfile(fromJSON: data)
            return KachatNames.SocialProfile(avatar: gh.avatar, banner: nil, bio: gh.bio)
        default:
            break
        }
        guard let url = URL(string: source.link), let (data, status) = await fetch(url, agent: crawlerAgent) else {
            AppLog.log("[KachatSocial] %@ %@: page no answer", source.platform.rawValue, KachatNamesActions.logTag(source.handle))
            return await xAvatarOnly(source)
        }
        if status == 404 || status == 410 { return KachatNames.SocialProfile() }
        guard status == 200 else {
            AppLog.log("[KachatSocial] %@ %@: page HTTP %d", source.platform.rawValue, KachatNamesActions.logTag(source.handle), status)
            return await xAvatarOnly(source)
        }
        let html = String(decoding: data, as: UTF8.self)
        // A page with no profile tags at all is not a profile without an avatar: it's a login
        // wall, a challenge or a script shell. That is "couldn't look it up", never cached as
        // an empty answer that would read as "this account has no avatar".
        guard S.openGraphImage(in: html) != nil || S.openGraphDescription(in: html) != nil else {
            AppLog.log("[KachatSocial] %@ %@: page has no profile tags (%d bytes)", source.platform.rawValue, KachatNamesActions.logTag(source.handle), data.count)
            return await xAvatarOnly(source)
        }
        var result = KachatNames.SocialProfile()
        if let image = S.openGraphImage(in: html) {
            result.avatar = source.platform == .x ? S.xAvatar(fromOpenGraph: image) : image
        }
        result.bio = S.bio(for: source.platform, openGraphDescription: S.openGraphDescription(in: html))
        switch source.platform {
        case .x:
            result.banner = S.xBanner(in: html)
        case .youtube:
            // no consent cookie: K never accepts Google's consent for the person (audit 2026-11-21,
            // #17). Where YouTube answers with its consent page instead, there's no banner.
            if let (page, st) = await fetch(url, agent: browserAgent), st == 200 {
                result.banner = S.youtubeBanner(in: String(decoding: page, as: UTF8.self))
            }
        default:
            break
        }
        return result
    }

    /// X only, when FxTwitter and X's page both failed: the avatar from unavatar.io, which answers
    /// with the image itself (404 when the account has none). nil = still unreachable.
    private nonisolated static func xAvatarOnly(_ source: KachatNames.SocialSource) async -> KachatNames.SocialProfile? {
        guard source.platform == .x,
              let url = URL(string: "https://unavatar.io/x/\(source.handle)?fallback=false"),
              let (data, status) = await fetch(url, agent: browserAgent, timeout: 5) else { return nil }
        guard status == 200, data.count > 0 else {
            AppLog.log("[KachatSocial] x %@: unavatar HTTP %d", KachatNamesActions.logTag(source.handle), status)
            return nil
        }
        var p = KachatNames.SocialProfile()
        p.avatar = url.absoluteString
        return p
    }

    /// Ephemeral (nothing written to the shared cookie store or cache), and no request outlives 8 s.
    private nonisolated static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 8
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private nonisolated static func fetch(_ url: URL, agent: String, cookie: String? = nil, timeout: TimeInterval = 6) async -> (Data, Int)? {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        request.setValue("en-US,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        if let cookie { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        return (data.prefix(3_000_000), http.statusCode)
    }
}

// MARK: - The Profile bell: what happened to your names and offers

/// Turns registry changes into Profile-bell rows (`GlobalNotificationCenter`, source `.kachat`),
/// so a missed push still leaves a trace: an offer on one of your names, a name sold or
/// reclaimed, its renewal window opening, its expiry and lapse, and what became of your own
/// offers (accepted, declined, expired and returned). It compares what the registry says now
/// with what it saw on the last check (persisted per wallet), after every registry refresh.
/// The first check of a wallet only records where things stand.
@MainActor
final class KachatNamesNotifier {
    static let shared = KachatNamesNotifier()
    /// Push registration decides which reminders the phone schedules itself (`pushCoversChatting`),
    /// and it's false for a while after every launch and account switch: check again whenever it
    /// changes, so the phone's reminders never double the pushes (audit 2026-11-27 L9).
    private var registrationWatch: AnyCancellable?
    private init() {
        registrationWatch = PushNotificationManager.shared.$isRegistered
            .removeDuplicates()
            .dropFirst()
            .sink { _ in Task { @MainActor in await KachatNamesNotifier.shared.check(rerunIfBusy: true) } }
    }

    private struct Snapshot: Codable {
        struct Name: Codable {
            var expiresAt: Int64
            var renewNoted = false
            var graceNoted = false
            var lapsedNoted = false
        }
        /// the names this wallet owned at the last check
        var names: [String: Name] = [:]
        /// open offers on those names, by id
        var offersOnMine: Set<String> = []
        /// this wallet's own open offers: id -> name
        var myOffers: [String: String] = [:]
    }

    private var checking = false
    /// A settings change's check asked for while one was running (`rerunIfBusy`): run again when
    /// it ends, so the reminders follow the switch even if the running check scheduled them
    /// before it moved. Registry refreshes don't queue: the next one checks anyway.
    private var checkAgain = false
    /// Offers this person closed themselves (Withdraw, Refund): not news when they disappear.
    var selfClosedOffers: Set<String> = []

    private func key(_ wallet: String) -> String { "kachatNamesNotifier.\(wallet)" }

    /// When each wallet's last whole check ended (in memory: a launch checks once).
    private var lastCheckedAt: [String: Date] = [:]
    /// How often a registry refresh that found nothing new checks anyway: the indexer can't say whether anything
    /// changed, and the push covers what's urgent (audit 2026-12-10-4 M13).
    private static let quietCheckInterval: TimeInterval = 20 * 60

    /// After a registry refresh: a check when `force` (something may have changed), else only once the last whole
    /// check of this wallet is 20 minutes old. Every foreground read names and offers for every key (audit
    /// 2026-12-10-4 M13).
    func checkAfterRefresh(force: Bool) async {
        if !force, let wallet = KachatNamesActions.shared.myAddress, let at = lastCheckedAt[wallet],
           Date().timeIntervalSince(at) < Self.quietCheckInterval {
            return
        }
        await check()
    }

    func check(rerunIfBusy: Bool = false) async {
        if checking {
            if rerunIfBusy { checkAgain = true }
            return
        }
        guard KachatNamesService.isLaunched,
              let me = KachatNamesActions.shared.myKey, let wallet = KachatNamesActions.shared.myAddress,
              let p = KachatNamesService.shared.manifest?.params else { return }
        checking = true
        defer {
            checking = false
            if checkAgain {
                checkAgain = false
                Task { await self.check() }
            }
        }
        let registry = KachatNamesRegistry.shared
        // every address of this wallet, not only the main one: a name claimed with Buy From
        // gets its notices too (IOS-085 / XP-024)
        guard let own = try? await KachatNamesActions.shared.ownNamesAndOffers(heldOnly: false) else { return }
        let owned = own.names
        let myOpenOffers = own.offers
        let ownKeys = KachatNamesActions.shared.allOwnKeys
        var offersOnMine: [KachatNames.OfferInfo] = []
        for n in owned where n.status(graceMs: p.graceMs) == .active {
            // a failed read isn't "no offers": comparing it would announce them all gone, then new
            guard let offers = try? await registry.offers(for: n.name) else { return }
            offersOnMine += offers.filter { ownKeys.contains($0.seller) }
        }
        // The indexer pushes name reminders only to the chatting address, and none before grace
        // ends: the phone schedules its own for every name (`KachatNameReminders`), all of them
        // for a name on another address or when push isn't on, and the ones push doesn't send
        // for the chatting address's (owner, 2026-11-27: "make sure no one misses it").
        // a different wallet signed in meanwhile: this answer isn't its
        guard KachatNamesActions.shared.myAddress == wallet else { return }
        await KachatNameReminders.schedule(for: owned, params: p, wallet: wallet, chattingKey: me,
                                           pushCoversChatting: PushNotificationManager.shared.isRegistered && !WalletOnly.isOn)

        var old: Snapshot? = UserDefaults.standard.data(forKey: key(wallet)).flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
        // Name rows reach the Profile bell since 2026-11-27; before, the bell refused them. Once
        // per wallet, a name already noted as in grace or up for renewal is noted again, so its
        // row lands now instead of never.
        // A new account has nothing to catch up on (its first check is quiet), so it's marked
        // done at once; the flag is set only after a whole check for the same account, or the
        // catch-up rows of an interrupted one were lost (audit 2026-11-27 L8).
        let bellKey = "kachatNamesNotifier.bell.\(wallet)"
        var catchingUp = false
        if old == nil {
            UserDefaults.standard.set(true, forKey: bellKey)
        } else if !UserDefaults.standard.bool(forKey: bellKey) {
            catchingUp = true
            for name in old!.names.keys {
                old!.names[name]?.graceNoted = false
                old!.names[name]?.renewNoted = false
            }
        }
        let quiet = old == nil // the first check only records where things stand
        var new = Snapshot()
        let now = KachatNames.nowMs()

        func post(_ id: String, _ name: String, _ title: String, _ body: String) {
            // the history reads below can outlast a sign-out: the bell is the signed-in account's
            guard !quiet, KachatNamesActions.shared.myAddress == wallet else { return }
            GlobalNotificationCenter.shared.record(id: "kachat-\(id)", source: .kachat, title: title, body: body,
                                                   timestamp: now, targetId: name)
        }
        func S(_ key: String, _ args: CVarArg...) -> String {
            KaspaUnit.label(String(format: AppLocalization.string(key), locale: AppLocalization.locale, arguments: args))
        }

        // Your names: renewal open, expired (grace), lapsed - once per paid period.
        for n in owned {
            let display = KachatNameLabel.display(n.name)
            var s = old?.names[n.name].flatMap { $0.expiresAt == n.expiresAt ? $0 : nil } ?? Snapshot.Name(expiresAt: n.expiresAt)
            switch n.status(graceMs: p.graceMs, nowMs: now) {
            case .active:
                if n.renewOpen(p, nowMs: now), !s.renewNoted {
                    post("renew-\(n.name)-\(n.expiresAt)", n.name, S("Renew %@", display),
                         S("Renewal is open: renew it before %@ to keep it.", KachatNamesActions.dayString(n.expiresAt)))
                    s.renewNoted = true
                }
            case .grace:
                s.renewNoted = true
                if !s.graceNoted {
                    post("grace-\(n.name)-\(n.expiresAt)", n.name, S("%@ has expired", display),
                         S("Renew it before %@ or anyone can claim it.", KachatNamesActions.dayString(KachatNames.clampedSum(n.expiresAt, p.graceMs))))
                    s.graceNoted = true
                }
            case .lapsed:
                s.renewNoted = true
                s.graceNoted = true
                if !s.lapsedNoted {
                    post("lapsed-\(n.name)-\(n.expiresAt)", n.name, S("%@ is no longer yours", display),
                         AppLocalization.string("It expired and wasn't renewed, so it's now available to anyone in the marketplace. Your bond comes back to you when someone claims it."))
                    s.lapsedNoted = true
                }
            }
            new.names[n.name] = s
        }

        // Names that left this wallet: sold, bought through an offer, or reclaimed by someone.
        // A transfer or release is your own doing and needs no notice.
        for name in old.map({ Array($0.names.keys) }) ?? [] where new.names[name] == nil {
            // unreadable now: kept, and looked at again at the next check, or its "sold" row was lost (audit 2026-12-29)
            guard let history = try? await registry.history(name: name) else {
                new.names[name] = old?.names[name]
                continue
            }
            guard let last = history.first(where: { ["sale", "offer_accepted", "offer_accept", "transfer", "release", "reclaim"].contains($0.op) }) else { continue }
            let display = KachatNameLabel.display(name)
            switch last.op {
            case "sale":
                post("sold-\(last.txId)", name, S("%@ sold", display),
                     last.price.map { S("%@ KAS was paid to you.", KaspaAmountEntry.grouped(KaspaUnit.plain($0))) } ?? AppLocalization.string("Your listing was bought."))
            case "offer_accepted", "offer_accept":
                post("sold-\(last.txId)", name, S("%@ sold", display), AppLocalization.string("You accepted an offer for it."))
            case "reclaim":
                post("reclaimed-\(last.txId)", name, S("%@ was freed", display),
                     AppLocalization.string("It expired and was cleared from the registry. Your bond is back with you."))
            default:
                break
            }
        }

        // The chain copy knows only the offers this device tracked. Another device's offer isn't
        // gone just because the registry is being read from the chain: those stay as they were,
        // and are compared once the indexer is back.
        let offersAreComplete = registry.source != .chain
        if !offersAreComplete {
            new.offersOnMine = old?.offersOnMine ?? []
            new.myOffers = old?.myOffers ?? [:]
        }

        // Offers on your names.
        for o in offersOnMine {
            new.offersOnMine.insert(o.id)
            guard old?.offersOnMine.contains(o.id) != true, let name = o.name else { continue }
            post("offer-\(o.id)", name, S("New offer on %@", KachatNameLabel.display(name)), S("%@ KAS offered for it.", KaspaAmountEntry.grouped(KaspaUnit.plain(o.amount))))
        }

        // Your offers: accepted, or back with you.
        for o in myOpenOffers { new.myOffers[o.id] = o.name ?? "" }
        for (id, name) in old?.myOffers ?? [:] where offersAreComplete && new.myOffers[id] == nil && !name.isEmpty {
            if selfClosedOffers.contains(id) { continue }
            let display = KachatNameLabel.display(name)
            if owned.contains(where: { $0.name == name }) {
                post("myoffer-\(id)", name, AppLocalization.string("Offer accepted"), S("%@ is yours now.", display))
                continue
            }
            guard let history = try? await registry.history(name: name) else {
                new.myOffers[id] = name
                continue
            }
            switch history.first(where: { ["offer_decline", "offer_refund", "offer_withdraw"].contains($0.op) })?.op {
            case "offer_decline":
                post("myoffer-\(id)", name, S("Offer on %@ declined", display), AppLocalization.string("The owner declined it. The KAS is back with you."))
            case "offer_refund":
                post("myoffer-\(id)", name, S("Offer on %@ expired", display), AppLocalization.string("Nobody accepted it in time. The KAS is back with you."))
            default:
                post("myoffer-\(id)", name, S("Offer on %@ returned", display), AppLocalization.string("It can no longer be accepted. The KAS is back with you."))
            }
        }

        // signed out or switched while this ran: its rows weren't posted, so nothing is noted
        guard KachatNamesActions.shared.myAddress == wallet else { return }
        if let data = try? JSONEncoder().encode(new) { UserDefaults.standard.set(data, forKey: key(wallet)) }
        if catchingUp { UserDefaults.standard.set(true, forKey: bellKey) }
        lastCheckedAt[wallet] = Date()
    }
}

/// Local reminders for this wallet's .kachat names: renewal opens, 3 days and 1 day before
/// expiry, the name expired, a week before grace ends (mainnet) and a day before (the last call). The indexer's renewal and expiry
/// pushes reach only the chatting address and stop at expiry, so the phone schedules every
/// reminder for a name on another address (XP-024) or when push is off, and the grace-ending ones
/// for every name (owner, 2026-11-27). Nothing leaves the phone. Rescheduled on every notifier check: a
/// renewed name moves its reminders, a name that left the wallet loses them. Tapping one opens
/// the name (thread "kachat-names", like the pushes).
@MainActor
enum KachatNameReminders {
    /// `kachat-reminder-<network>-<wallet tag>-<name>-<expiresAt>-<kind>`: each wallet and
    /// network keeps its own set, so a check on one never removes another's (IOS-088).
    private static let root = "kachat-reminder-"
    /// The first build's ids, one device-wide set: removed wherever they are found.
    private static let legacyPrefix = "kachat-local-"
    /// The most reminders waiting at once across this phone's accounts (iOS keeps 64 in all,
    /// for every kind of notification), and what the signed-in account always gets.
    private static let maximumPending = 48

    /// Which reminders a short budget keeps first: each name's last call, then its expiry, then
    /// the rest by date (L24).
    private static func rank(_ id: String) -> Int {
        if id.hasSuffix("-lastcall") { return 0 }
        if id.hasSuffix("-grace") { return 1 }
        return 2
    }

    /// A waiting reminder's ring time (they're all time-interval triggers).
    private static func triggerDate(_ request: UNNotificationRequest) -> Date {
        (request.trigger as? UNTimeIntervalNotificationTrigger)?.nextTriggerDate() ?? .distantFuture
    }

    /// The account and network a reminder id belongs to: `kachat-reminder-<network>-<tag>-`
    /// (the network may hold a "-", as testnet-10 does; the tag is 12 address characters).
    private static func walletGroup(_ id: String) -> String {
        let rest = String(id.dropFirst(root.count))
        guard let regex = try? NSRegularExpression(pattern: "^(.+?-[a-z0-9]{12})-"),
              let match = regex.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)),
              let range = Range(match.range(at: 1), in: rest) else { return rest }
        return String(rest[range])
    }

    /// A short, stable tag for a wallet in the ids (the address's last 12 characters).
    private static func walletTag(_ wallet: String) -> String {
        String(wallet.lowercased().suffix(12))
    }

    private static func prefix(wallet: String, network: String) -> String {
        "\(root)\(network)-\(walletTag(wallet))-"
    }

    /// A wallet's reminders, for when it leaves this phone. The tag comes from the address as
    /// given, whose checksum differs between kaspa: and kaspatest:, so a caller removing an
    /// account calls this for each of its network variants (`accountAddressVariants`).
    static func removeAll(forWallet wallet: String) async {
        let center = UNUserNotificationCenter.current()
        let tag = "-\(walletTag(wallet))-"
        let ids = await center.pendingNotificationRequests().map(\.identifier)
            .filter { $0.hasPrefix(root) && $0.contains(tag) }
        if !ids.isEmpty { center.removePendingNotificationRequests(withIdentifiers: ids) }
    }

    /// Settings > Notifications, Play sound or Show in Notifications changed: switched off, this wallet's reminders go at
    /// once (no registry read needed); either way the notifier checks again, and its `schedule`
    /// puts back what the switches now allow, with the sound they now ask for (audit 2026-11-24
    /// notifications).
    static func notificationSettingsChanged() {
        Task { @MainActor in
            if !AppSettings.load().notificationsEnabled, let wallet = KachatNamesActions.shared.myAddress {
                await removeAll(forWallet: wallet)
            }
            await KachatNamesNotifier.shared.check(rerunIfBusy: true)
        }
    }

    /// `chattingKey`: the chatting address's owner key. Its names get the renewal and expiry
    /// pushes from the indexer when `pushCoversChatting` (push registered), so only the reminders
    /// push never sends (grace about to end) are scheduled for them here; every other name, or
    /// any name with push off, gets them all.
    static func schedule(for names: [KachatNames.NameInfo], params p: KachatNames.Params, wallet: String,
                         chattingKey: Data? = nil, pushCoversChatting: Bool = false) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        let requests = await center.pendingNotificationRequests()
        let all = requests.map(\.identifier)
        let legacy = all.filter { $0.hasPrefix(legacyPrefix) }
        if !legacy.isEmpty { center.removePendingNotificationRequests(withIdentifiers: legacy) }
        let prefix = prefix(wallet: wallet, network: KachatNamesService.networkName)
        // only this wallet's reminders on this network are this call's to keep or drop
        let pending = all.filter { $0.hasPrefix(prefix) }
        // The app's own switches count as much as iOS's: with Notifications off in K nothing is
        // kept waiting, and Play sound decides the sound (audit 2026-11-24 notifications).
        let appSettings = AppSettings.load()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional,
              appSettings.notificationsEnabled else {
            center.removePendingNotificationRequests(withIdentifiers: pending)
            return
        }
        let playSound = appSettings.incomingNotificationSoundEnabled
        let preview = NotificationPrivacy.current.rawValue
        // A reminder already waiting keeps its id, so one scheduled under the other Play sound
        // setting, or another Show in Notifications (audit 2026-12-21 L-Push), is replaced (same
        // id), not left ringing the old way.
        let pendingStyle = Dictionary(
            requests.filter { $0.identifier.hasPrefix(prefix) }.map {
                ($0.identifier, "\($0.content.sound != nil)|\($0.content.userInfo["preview"] as? String ?? "")")
            },
            uniquingKeysWith: { a, _ in a })
        let style = "\(playSound)|\(preview)"
        let now = KachatNames.nowMs()
        var wanted: [String: (date: Int64, title: String, body: String, name: String)] = [:]
        func S(_ key: String, _ args: CVarArg...) -> String {
            KaspaUnit.label(String(format: AppLocalization.string(key), locale: AppLocalization.locale, arguments: args))
        }
        let week: Int64 = 7 * 86_400_000
        for n in names {
            let display = KachatNameLabel.display(n.name)
            let base = "\(prefix)\(n.name)-\(n.expiresAt)-"
            let graceEnds = KachatNames.clampedSum(n.expiresAt, p.graceMs)
            let renewBy = S("Renew it before %@ or anyone can claim it.", KachatNamesActions.dayString(graceEnds))
            // the indexer already pushes renewal-open and expired for the chatting address's names
            let pushCovered = pushCoversChatting && chattingKey != nil && n.owner == chattingKey
            if !pushCovered {
                let renewAt = p.renewOpens(expiresAt: n.expiresAt)
                let renewBody = S("Renewal is open: renew it before %@ to keep it.", KachatNamesActions.dayString(n.expiresAt))
                if renewAt > now {
                    wanted[base + "renew"] = (renewAt, S("Renew %@", display), renewBody, n.name)
                }
                // 3 days and 1 day before expiry, as the indexer's pushes for the chatting address
                // (audit 2026-12-01 M9). Never before renewal opens: on testnet's short clock both
                // land on renewal opening, where the renew reminder already rings, so they're skipped.
                let day: Int64 = 86_400_000
                let threeDays = max(KachatNames.clampedSum(n.expiresAt, -3 * day), renewAt)
                let oneDay = max(KachatNames.clampedSum(n.expiresAt, -day), renewAt)
                if threeDays > now, threeDays != renewAt, threeDays < n.expiresAt {
                    wanted[base + "3days"] = (threeDays, S("%@ expires in 3 days", display), renewBody, n.name)
                }
                if oneDay > now, oneDay != renewAt, oneDay != threeDays, oneDay < n.expiresAt {
                    wanted[base + "1day"] = (oneDay, S("%@ expires tomorrow", display), renewBody, n.name)
                }
                if n.expiresAt > now {
                    wanted[base + "grace"] = (n.expiresAt, S("%@ has expired", display), renewBy, n.name)
                }
            }
            // A week before grace ends (where grace is long enough to warn that early), then the
            // last call: a day before, or halfway through a short testnet grace. Push sends
            // neither, so every name gets them.
            if p.graceMs > 2 * week {
                let weekBefore = KachatNames.clampedSum(graceEnds, -week)
                if weekBefore > now {
                    wanted[base + "graceweek"] = (weekBefore, S("%@ has expired", display), renewBy, n.name)
                }
            }
            let lastCall = KachatNames.clampedSum(graceEnds, -min(p.graceMs / 2, 86_400_000))
            if lastCall > now {
                wanted[base + "lastcall"] = (lastCall, S("%@ has expired", display), renewBy, n.name)
            }
        }
        // iOS keeps at most 64 waiting notifications and silently drops the rest, so only the
        // soonest are scheduled, leaving room for the app's others and other accounts' reminders;
        // the later ones are added by a later check as these ring (audit 2026-12-01 M9). What's
        // planned is all that's added, so nothing iOS dropped is re-added on every check.
        // The budget is planned across the phone's accounts (audit 2026-12-01 L24): another
        // account's plan, left waiting since it was signed in, is trimmed to a fair share, so it
        // can't starve this one; each keeps its last calls and expiries first, then the soonest.
        // Its later reminders come back when that account is signed in and checks again.
        let others = requests.filter { $0.identifier.hasPrefix(root) && !$0.identifier.hasPrefix(prefix) }
        let otherGroups = Dictionary(grouping: others) { walletGroup($0.identifier) }
        let share = max(1, Self.maximumPending / (otherGroups.count + 1))
        var trimmed: [String] = []
        for (_, group) in otherGroups where group.count > share {
            let ranked = group.sorted {
                (rank($0.identifier), triggerDate($0), $0.identifier) < (rank($1.identifier), triggerDate($1), $1.identifier)
            }
            trimmed += ranked.dropFirst(share).map(\.identifier)
        }
        if !trimmed.isEmpty { center.removePendingNotificationRequests(withIdentifiers: trimmed) }
        let budget = max(share, Self.maximumPending - (others.count - trimmed.count))
        let planned = Dictionary(
            uniqueKeysWithValues: wanted.sorted {
                (rank($0.key), $0.value.date, $0.key) < (rank($1.key), $1.value.date, $1.key)
            }.prefix(budget).map { ($0.key, $0.value) })
        let stale = pending.filter { planned[$0] == nil }
        if !stale.isEmpty { center.removePendingNotificationRequests(withIdentifiers: stale) }
        for (id, r) in planned where pendingStyle[id] != style {
            let content = UNMutableNotificationContent()
            content.title = r.title
            content.body = r.body
            content.sound = playSound ? .default : nil
            content.threadIdentifier = "kachat-names"
            content.userInfo = ["name": r.name, "preview": preview]
            let seconds = max(1, TimeInterval(r.date - now) / 1000)
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
            try? await center.add(UNNotificationRequest(identifier: id, content: NotificationPrivacy.inApp(content), trigger: trigger))
        }
    }
}
