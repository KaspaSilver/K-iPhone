import Foundation
import Combine
import UIKit

/// Unified node pool service that integrates all POOLS_v2 components
/// This is the main entry point for the node pool system
@MainActor
final class NodePoolService: ObservableObject {
    // MARK: - Singleton

    static let shared = NodePoolService()

    // MARK: - Published Properties

    @Published private(set) var isReady = false
    @Published private(set) var poolHealth: PoolHealth = .failed
    @Published private(set) var networkQuality: NetworkQuality = .good
    @Published private(set) var activeNodeCount: Int = 0

    // Subscription state
    @Published private(set) var subscriptionState: SubscriptionState = .disconnected
    @Published private(set) var primaryEndpoint: Endpoint?

    // Pool counts by state (for UI)
    @Published private(set) var activeCount: Int = 0
    @Published private(set) var verifiedCount: Int = 0
    @Published private(set) var profiledCount: Int = 0
    @Published private(set) var candidateCount: Int = 0
    @Published private(set) var suspectCount: Int = 0
    @Published private(set) var quarantinedCount: Int = 0

    // Connection status (for UI)
    @Published private(set) var lastPingLatencyMs: Int?
    @Published private(set) var isRefreshing = false

    /// True when the pattern of failures says gRPC node connections are blocked wholesale on
    /// this network (censorship/DPI, corporate firewall): the device is online, zero nodes are
    /// active, and many DISTINCT nodes have failed recently with not a single success. The
    /// connection status screen surfaces this honestly (receiving messages still works over the
    /// indexer's HTTPS; sending needs a node). Cleared automatically the moment any node
    /// answers, and both the flag and its failure accounting reset on every boot, pin switch,
    /// and network path change, so a verdict earned on hotel WiFi cannot outlive that network.
    /// No verdict is formed inside the grace window after any of those events: the parallel
    /// boot/switch racing intentionally burns through stale and dead candidates fast, and eight
    /// distinct failures can pile up in seconds while the eventual winner is still dialing.
    @Published private(set) var nodeNetworkBlockedSuspected = false

    /// True while public wss nodes stand in for gRPC nodes that don't answer
    /// (`evaluatePublicFallback`).
    @Published private(set) var usingPublicFallback = false
    /// A pinned node saved in Settings that this build can't use (an address `Endpoint(url:)` no longer takes, such as a
    /// ws:// node on a public host): its log label, shown in Connection Status instead of being ignored with nothing
    /// said (audit 2026-12-10-5 M13). Nil when the pin is used or there is none.
    @Published private(set) var unusablePinnedNode: String?
    /// Off when the user pinned a node of their own: "Connected only to this node" holds. On for
    /// the default node and Automatic Scan.
    private var publicFallbackAllowed = true
    private var publicFallbackSince: Date?
    private var publicFallbackTask: Task<Void, Never>?
    private var lastPublicFallbackAttempt: Date?
    /// How long after a walk of the resolvers the next may start: 60 s, doubling (to 15 minutes)
    /// while walks find nothing new, back to 60 s once one does.
    private var publicFallbackCooldown: TimeInterval = 60
    /// Stand-ins dropped as dead this outage: not taken again from the resolvers.
    private var deadStandInKeys: Set<String> = []
    /// Since when gRPC has been serving while stand-ins are in the pool (`considerHandBack`).
    private var handBackSince: Date?
    private var lastHandBackAttempt: Date?
    /// Since when gRPC has answered at every look (`considerHandBack`); nil after a look with no
    /// recent answer.
    private var grpcSteadySince: Date?
    /// How long after a hand-back the next may be tried: 60 s, doubling (to 30 minutes) each
    /// time one doesn't hold; back to 60 s once the stand-ins leave.
    private var handBackBackoff: TimeInterval = 60
    /// A hand-back was made and the stand-ins haven't left since: if the subscription lands on a
    /// stand-in again, it didn't hold.
    private var handBackUnproven = false
    /// Runs `evaluatePublicFallback` while the app is open, whatever tab is on screen
    /// (`startPublicFallbackWatch`).
    private var publicFallbackWatchTask: Task<Void, Never>?
    /// The pinned node is asked again while stand-ins serve: the profiler doesn't probe it.
    private var lastPinnedProbeOnFallback: Date?
    /// A stand-in that hasn't answered in this long is dead, and replaced.
    private static let standInGrace: TimeInterval = 60
    /// How long gRPC must serve before the stand-ins go: one small success under partial DPI
    /// isn't enough.
    private static let handBackAfter: TimeInterval = 120
    /// Boot, pin switches and network path changes: no fallback in the first seconds after one,
    /// while the gRPC nodes are still being dialed.
    private var publicFallbackAnchor = Date()

    /// Failures before this instant never count toward a blocked verdict, and no verdict is
    /// formed until `blockedDetectionGracePeriod` has elapsed past it. Bumped on initialize,
    /// pin/unpin switches, and network epoch changes (see resetBlockedNetworkDetection).
    private var blockedDetectionAnchor = Date()
    private static let blockedDetectionGracePeriod: TimeInterval = 90

    // MARK: - Components

    let registry: NodeRegistry
    private let epochMonitor: NetworkEpochMonitor
    private let selector: NodeSelector
    private let connectionPool: GRPCConnectionPool
    private var profiler: NodeProfiler?
    private var subscriptionManager: UtxoSubscriptionManager?

    // MARK: - State

    private(set) var networkType: NetworkType = .mainnet
    private var isInitialized = false
    private var isInitializing = false
    private var quickBootTask: Task<Void, Never>?
    private var statsUpdateTask: Task<Void, Never>?
    private var previousPoolHealth: PoolHealth?
    /// When the pool stats were last worked out (`updatePoolStats`).
    private var lastStatsUpdateAt: Date = .distantPast
    /// Client tokens currently wanting block-added notifications - see subscribeBlockAdded.
    private var blockAddedClients: Set<String> = []

    // MARK: - Initialization

    private init() {
        self.registry = NodeRegistry()
        self.epochMonitor = NetworkEpochMonitor.shared
        self.connectionPool = GRPCConnectionPool()
        self.selector = NodeSelector(registry: registry)

        setupBindings()
    }

    private func setupBindings() {
        // Bind network quality
        epochMonitor.$networkQuality
            .receive(on: DispatchQueue.main)
            .assign(to: &$networkQuality)

        // Bind subscription state when manager is created

        // Reset per-node health stats (latency EWMA, error rates) on a network path change
        // (WiFi<->cellular, VPN toggle) - a node's observed latency/error history from the old
        // path is meaningless on the new one and would otherwise bias selection with stale data.
        epochMonitor.onEpochChange { [weak self] newEpochId in
            Task {
                guard let self else { return }
                // New network path: any blocked verdict (and the failure accounting behind it)
                // belonged to the old path - clear both instantly, even while discovery/stats
                // loops are paused, so a stale "Blocked" can never be shown on a new network.
                await self.resetBlockedNetworkDetection(reason: "network epoch change")
                await self.registry.resetEpochStats(newEpochId: newEpochId)
                // Then immediately redial every tracked connection that is dead on the new
                // path (bounded to the existing pool; cheap no-op for live connections) - a
                // WiFi<->cellular or VPN flip kills sockets that would otherwise only get
                // reconnected lazily when something happens to pick that exact endpoint.
                // UtxoSubscriptionManager independently resubscribes on this same signal.
                await self.connectionPool.reconnectDisconnected()
            }
        }
    }

    // MARK: - Lifecycle

    /// Initialize the node pool for a network
    func initialize(network: NetworkType) async {
        // Already fully initialized - nothing to do
        if isInitialized {
            AppLog.log("[NodePool] Already initialized")
            return
        }

        // Initialization already in progress - wait for quickBoot to complete
        if isInitializing {
            AppLog.log("[NodePool] Initialization already in progress, waiting for quickBoot...")
            // Wait for the existing quickBoot task if available
            if let bootTask = quickBootTask {
                await bootTask.value
            }
            // Wait until initialization completes
            while isInitializing && !isInitialized {
                try? await Task.sleep(nanoseconds: 100_000_000)  // 100ms
            }
            AppLog.log("[NodePool] Existing initialization complete, ready")
            return
        }

        isInitializing = true
        self.networkType = network
        AppLog.log("[NodePool] Initializing for %@", network.displayName)

        // A quick reply, a background refresh or a push wake can be the first connect: launched in
        // the background, nothing but the connect itself runs (no profiler, stats loop, fallback
        // watch or block stream) until `enterForeground` lifts the pause (audit 2026-12-10-2 M9).
        let launchedInBackground = UIApplication.shared.applicationState == .background
        if launchedInBackground {
            discoveryPauseReasons.insert(.background)
            // Left nil so the resume runs the quickBoot skipped here.
            discoveryPausedAt = nil
            AppLog.log("[NodePool] Launched in the background: discovery paused until the foreground")
        }

        // Fresh session, fresh verdict window - persisted records may carry failure timestamps
        // from a launch minutes ago on some other network.
        await resetBlockedNetworkDetection(reason: "initialize")

        // Load persisted records FIRST - this network's list only
        await registry.load(network: network)

        // Initialize seed nodes
        await registry.initializeSeeds(for: network)

        // Migrate from old format if needed
        await migrateFromOldFormat()

        // Apply a pinned trusted node (Kaspium-style fixed-node mode) before any
        // discovery/quickBoot work starts, so nothing else gets a chance to upsert.
        let trustedAddress = AppSettings.load().trustedNodeAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let trustedEndpoint = trustedAddress.isEmpty ? nil : Endpoint(url: trustedAddress)
        noteUnusablePin(trustedAddress, parsed: trustedEndpoint)
        publicFallbackAllowed = Self.allowsPublicFallback(pinned: trustedAddress)
        publicFallbackSince = nil
        usingPublicFallback = false
        if let trustedEndpoint {
            await registry.setTrustedNode(trustedEndpoint)
        }

        // Check if we have cached active nodes - if yes, we can be ready immediately.
        // Computed AFTER setTrustedNode above (not before): setTrustedNode discards every
        // record but the pinned one, so counting active nodes from the pre-pin registry
        // could see leftover discovered/seed nodes from a prior normal-discovery session and
        // wrongly conclude the pool was already healthy - skipping the trusted node's own
        // direct-probe path below even though the pinned node itself had never been probed,
        // which left it stuck showing "candidate" forever (quickBoot() never reaches
        // .userAdded-origin nodes - see the branch below).
        let cachedActiveCount = await registry.stateCounts()[.active] ?? 0
        let hasCachedActiveNodes = cachedActiveCount > 0

        if hasCachedActiveNodes {
            AppLog.log("[NodePool] Found %d cached active nodes - ready for immediate connection", cachedActiveCount)
        }

        // Create profiler
        profiler = NodeProfiler(
            registry: registry,
            connectionPool: connectionPool,
            epochMonitor: epochMonitor
        )

        // Set up better node detection callbacks
        await profiler?.setBetterNodeCallbacks(
            getPrimaryEndpoint: { [weak self] in
                await MainActor.run { self?.primaryEndpoint }
            },
            onBetterNodeDetected: { [weak self] betterEndpoint in
                await self?.handleBetterNodeDetected(betterEndpoint)
            }
        )

        // Create subscription manager
        subscriptionManager = UtxoSubscriptionManager(
            registry: registry,
            selector: selector,
            connectionPool: connectionPool,
            epochMonitor: epochMonitor
        )
        // A scan that asked for block-added before the manager existed (subscribeBlockAdded's
        // optional call did nothing) still gets it for this run.
        if !blockAddedClients.isEmpty {
            await subscriptionManager?.setBlockAddedWanted(true)
        }

        // Bind subscription manager state
        subscriptionManager?.$state
            .receive(on: DispatchQueue.main)
            .assign(to: &$subscriptionState)

        subscriptionManager?.$primaryEndpoint
            .receive(on: DispatchQueue.main)
            .assign(to: &$primaryEndpoint)

        if launchedInBackground {
            subscriptionManager?.setBlockAddedSuspended(true)
        }

        // Start epoch monitoring
        epochMonitor.start()

        // Start profiler (not in a background launch: `resumeDiscovery` starts it; audit 2026-12-10-2 M9)
        if launchedInBackground {
            await profiler?.setNetwork(network)
        } else {
            await profiler?.start(network: network)
        }

        // If we have cached active nodes, mark as ready BEFORE quickBoot
        // This allows subscription to start immediately
        if hasCachedActiveNodes {
            isInitialized = true
            isInitializing = false
            isReady = true
            activeNodeCount = cachedActiveCount
            await updatePoolStats()
            AppLog.log("[NodePool] Ready with cached nodes - quickBoot will run in background")

            // Run quickBoot in background to refresh/expand pool. Not in a background launch,
            // where the cached nodes are enough to connect; the resume runs it (audit 2026-12-10-2 M9).
            if !discoveryPauseReasons.contains(.background) {
                quickBootTask = Task {
                    await self.profiler?.quickBoot()
                    await self.updatePoolStats()
                    AppLog.log("[NodePool] Background quickBoot complete")
                }
            }
        } else if let trustedEndpoint {
            // Trusted mode with no cached active state (first pin, or a fresh install
            // already defaulted to one): quickBoot()'s discovery loops only ever consider
            // .seed/.discovered origin candidates, and registry.upsert() rejects every
            // endpoint but this one while pinned, so quickBoot would find nothing and just
            // burn several seconds polling for seeds that can never arrive. Probe the
            // pinned node directly instead, bypassing the priority/interval gate that
            // selectNodesForProbing() uses to throttle a large discovery pool (which would
            // otherwise leave a freshly-added node sitting in .candidate for minutes) -
            // twice, so it clears the two-consecutive-success bar rebalanceActivePool()
            // requires before promoting anything out of .candidate.
            AppLog.log("[NodePool] Trusted node pinned - probing directly instead of quickBoot")
            await profiler?.profileEndpoint(trustedEndpoint)
            await profiler?.profileEndpoint(trustedEndpoint)
            await registry.rebalanceActivePool()
            await updatePoolStats()
            isInitialized = true
            isInitializing = false
            isReady = true
        } else {
            // No cached nodes - must wait for quickBoot
            AppLog.log("[NodePool] No cached active nodes - waiting for quickBoot")

            // Store the quickBoot task so other callers can wait on it
            quickBootTask = Task {
                await self.profiler?.quickBoot()
            }
            await quickBootTask?.value
            await updatePoolStats()
            isInitialized = true
            isInitializing = false
            isReady = true
        }

        // Start periodic stats update. The phase is read again here: `enterForeground` /
        // `enterBackground` do nothing on a pool that isn't initialized yet, so a change while this
        // ran is applied now (audit 2026-12-10-2 M9).
        let backgroundNow = UIApplication.shared.applicationState == .background
        if backgroundNow {
            if !discoveryPauseReasons.contains(.background) {
                subscriptionManager?.setBlockAddedSuspended(true)
                await pauseDiscovery(for: .background)
                await subscriptionManager?.applyBlockAddedSuspension()
            }
        } else if discoveryPauseReasons.contains(.background) {
            subscriptionManager?.setBlockAddedSuspended(false)
            await resumeDiscovery(for: .background)
            await subscriptionManager?.applyBlockAddedSuspension()
            startPublicFallbackWatch()
        } else {
            startPeriodicStatsUpdate()
            startPublicFallbackWatch()
        }

        AppLog.log("[NodePool] Initialization complete")
    }

    /// Shutdown the node pool
    func shutdown() async {
        guard isInitialized || isInitializing else { return }

        AppLog.log("[NodePool] Shutting down")

        // Cancel any in-progress quickBoot
        quickBootTask?.cancel()
        quickBootTask = nil

        // Stop periodic stats update
        statsUpdateTask?.cancel()
        statsUpdateTask = nil
        trailingStatsUpdateTask?.cancel()
        trailingStatsUpdateTask = nil
        stopPublicFallbackWatch()

        // Stop profiler
        await profiler?.stop()

        // Unsubscribe
        subscriptionManager?.unsubscribe()

        // Stop epoch monitoring
        epochMonitor.stop()

        // Disconnect all connections
        await connectionPool.disconnectAll()

        // Persist registry
        await registry.persistNow()

        isInitialized = false
        isInitializing = false
        isReady = false
        // The next initialize starts every loop afresh; a pause from before must not stop the
        // next pause from taking effect.
        discoveryPauseReasons = []
        discoveryPausedAt = nil

        AppLog.log("[NodePool] Shutdown complete")
    }

    /// Why discovery is paused. The two don't undo each other: coming back to the foreground
    /// doesn't resume scanning on a tab that paused it, nor does the Chats tab resume it while
    /// the app is in the background.
    private enum DiscoveryPauseReason: Hashable {
        /// Off the Chats tab (`pauseDiscovery()`).
        case screen
        /// Browsing a website (`pauseDiscoveryForBrowsing()`): closing the site lifts only this,
        /// so a site closed over another tab doesn't resume scanning there (audit 2026-12-01 L20).
        case browsing
        /// The app is in the background (`enterBackground`).
        case background
    }
    private var discoveryPauseReasons: Set<DiscoveryPauseReason> = []
    private var discoveryPausedAt: Date?

    /// True while discovery/probe loops are paused (off the chat tab, or in the background).
    var isDiscoveryPaused: Bool { !discoveryPauseReasons.isEmpty }

    /// Pauses the node discovery/probe loops (the aggressive background scanning), the periodic
    /// stats loop, and any in-flight quickBoot - WITHOUT tearing the pool down. The registry, the
    /// cached active nodes, the connection pool, the epoch monitor and any live UTXO subscription
    /// all stay intact, so on-demand work (sending, balance refresh, transaction history) and
    /// message/balance delivery keep working; only the background scanning stops. Idempotent.
    /// Used to stop scanning while the user is away from the chat tab. Contrast with `shutdown()`,
    /// which is the destructive all-or-nothing teardown.
    func pauseDiscovery() async {
        await pauseDiscovery(for: .screen)
    }

    /// A website opened in K's browser (`InAppBrowserScreen`): paused for as long as it shows,
    /// whatever tab is under it.
    func pauseDiscoveryForBrowsing() async {
        await pauseDiscovery(for: .browsing)
    }

    /// The website closed: lifts only the browsing pause, so a tab that paused discovery keeps it
    /// paused.
    func resumeDiscoveryAfterBrowsing() async {
        await resumeDiscovery(for: .browsing)
    }

    private func pauseDiscovery(for reason: DiscoveryPauseReason) async {
        guard isInitialized else { return }
        let wasPaused = isDiscoveryPaused
        discoveryPauseReasons.insert(reason)
        guard !wasPaused else { return }
        discoveryPausedAt = Date()
        quickBootTask?.cancel()
        quickBootTask = nil
        statsUpdateTask?.cancel()
        statsUpdateTask = nil
        await profiler?.stop()
        AppLog.log("[NodePool] Discovery paused (pool + subscription kept alive)")
    }

    /// Resumes the loops paused by `pauseDiscovery()`. Mirrors `initialize`'s cached-nodes path:
    /// restarts the profiler loops + stats loop, and a background quickBoot to restore DNS/peer
    /// discovery (which `profiler.stop()` cancelled) - only after a pause of over 5 minutes or on
    /// a pool that isn't healthy: every return to the Chats tab used to pay for probes, a peer
    /// list and a registry write. No-op if not initialized, not paused, or still paused for the
    /// other reason.
    func resumeDiscovery() async {
        await resumeDiscovery(for: .screen)
    }

    private func resumeDiscovery(for reason: DiscoveryPauseReason) async {
        guard isInitialized, discoveryPauseReasons.remove(reason) != nil, discoveryPauseReasons.isEmpty else { return }
        let pausedFor = Date().timeIntervalSince(discoveryPausedAt ?? .distantPast)
        discoveryPausedAt = nil
        // The stats loop was frozen while paused; restart the verdict window rather than let
        // pre-pause failures (possibly from another network) combine with the resume burst.
        await resetBlockedNetworkDetection(reason: "discovery resumed")
        await profiler?.start(network: networkType)
        startPeriodicStatsUpdate()
        let health = await registry.poolHealth()
        if pausedFor > 5 * 60 || health != .healthy {
            quickBootTask?.cancel()
            quickBootTask = Task {
                await self.profiler?.quickBoot()
                await self.updatePoolStats()
            }
        }
        AppLog.log("[NodePool] Discovery resumed (paused %.0fs)", pausedFor)
    }

    /// Bumped, synchronously, by every `enterBackground` / `enterForeground`. A phase change's
    /// async steps stop after any await once it moved: the two used to run as separate Tasks
    /// and interleave, so a late block-added stop switched the stream off while K was open, and
    /// the push-mode close could drop a connection the foreground was subscribing on (audit
    /// 2026-11-25 N2).
    private var lifecycleGeneration = 0
    /// The phase changes' async steps, one after another (`enterBackground`, `enterForeground`).
    private var lifecycleChain: Task<Void, Never>?

    /// The app went to the background (call from the scene phase handler, after ChatService has
    /// paused the UTXO subscription in push mode). Stops what has no use there: discovery, the
    /// profiler and stats loops, and the block stream on the wire (its clients are kept, so the
    /// foreground brings it back). In push mode the subscription is already gone, so the pool's
    /// connections are closed too, the former primary's included: an open one was redialed and
    /// probed on every push wake. The registry is saved, since the app may not come back.
    /// Not async: the phase and the block-added hold are set before anything can interleave;
    /// the rest runs after any earlier phase change's steps, and stops if the app comes back.
    func enterBackground(pushMode: Bool) {
        lifecycleGeneration += 1
        let generation = lifecycleGeneration
        subscriptionManager?.setBlockAddedSuspended(true)
        stopPublicFallbackWatch()
        let previous = lifecycleChain
        lifecycleChain = Task { @MainActor [weak self] in
            await previous?.value
            await self?.runEnterBackground(pushMode: pushMode, generation: generation)
        }
    }

    private func runEnterBackground(pushMode: Bool, generation: Int) async {
        guard isInitialized, lifecycleGeneration == generation else { return }
        await pauseDiscovery(for: .background)
        guard lifecycleGeneration == generation else { return }
        await registry.persistNow()
        guard lifecycleGeneration == generation else { return }
        if pushMode {
            // Each connection is re-checked as it's closed: back in the foreground meanwhile, or
            // one the subscription now uses, it stays.
            await subscriptionManager?.closeIdleConnectionsForBackground { [weak self] in
                self?.lifecycleGeneration == generation
            }
            guard lifecycleGeneration == generation else { return }
        }
        await subscriptionManager?.applyBlockAddedSuspension()
        AppLog.log("[NodePool] In the background (push mode: %@)", pushMode ? "yes" : "no")
    }

    /// Back in the foreground: resumes discovery (unless the tab on screen keeps it paused) and
    /// the block stream if a client still wants it. Dead connections and the subscription come
    /// back through `reconnectStaleConnections` and ChatService's own resume.
    func enterForeground() {
        lifecycleGeneration += 1
        let generation = lifecycleGeneration
        subscriptionManager?.setBlockAddedSuspended(false)
        let previous = lifecycleChain
        lifecycleChain = Task { @MainActor [weak self] in
            await previous?.value
            await self?.runEnterForeground(generation: generation)
        }
    }

    private func runEnterForeground(generation: Int) async {
        guard isInitialized, lifecycleGeneration == generation else { return }
        await resumeDiscovery(for: .background)
        guard lifecycleGeneration == generation else { return }
        await subscriptionManager?.applyBlockAddedSuspension()
        // A dead pinned node is noticed from here too, not only from the Chats tab's stats loop.
        startPublicFallbackWatch()
    }

    /// Start node discovery early (before wallet is created/imported)
    /// This pre-warms the node pool so it's ready when the user finishes onboarding
    func startEarlyDiscovery(network: NetworkType = .mainnet) async {
        // Initialize if not already done
        if !isInitialized {
            await initialize(network: network)
        }

        AppLog.log("[NodePool] Starting early discovery warmup")

        // Do a test getInfo call to verify connectivity and trigger activity
        Task {
            do {
                // Try to get info from the network as a warmup
                let info = try await self.getInfo()
                AppLog.log("[NodePool] Early discovery warmup successful - network: %@, synced: %d",
                      info.serverVersion, info.isSynced)
            } catch {
                AppLog.log("[NodePool] Early discovery warmup failed: %@", error.localizedDescription)
                // Continue anyway - probing will happen in background
            }
        }
    }

    // MARK: - RPC Operations

    /// Get node info
    func getInfo() async throws -> NodeInfo {
        try await executeWithFailover(op: .profileGetInfo) { conn in
            var msg = Protowire_KaspadMessage()
            msg.getInfoRequest = Protowire_GetInfoRequestMessage()

            let response = try await conn.sendRequest(msg, type: .getInfo, timeout: 5.0)

            guard case .getInfoResponse(let info) = response.payload else {
                throw KasiaError.networkError("Unexpected response")
            }

            if info.hasError && !info.error.message.isEmpty {
                throw KasiaError.networkError(info.error.message)
            }

            return NodeInfo(
                p2pId: info.p2PID,
                mempoolSize: info.mempoolSize,
                serverVersion: info.serverVersion,
                isUtxoIndexed: info.isUtxoIndexed,
                isSynced: info.isSynced,
                hasNotifyCommand: true,
                hasMessageId: true
            )
        }
    }

    /// Get UTXOs by addresses
    /// Uses ordered failover: active nodes by lowest latency first, then selector fallback.
    /// `allowRestFallback: false` asks nodes only - for a check whose point is a source other
    /// than the REST API (`ChatService.nodeConfirmsIncomingPayment`).
    /// When each address's coins were last read from the REST API alone (no node answered). An empty answer from there
    /// says nothing about the address: callers ask `answeredByRestOnly` (audit 2026-12-08-3 L16).
    private var restAnsweredAt: [String: Date] = [:]

    /// The last coin read of every one of `addresses`, within a minute, came from the REST API alone.
    func answeredByRestOnly(_ addresses: [String]) -> Bool {
        guard !addresses.isEmpty else { return false }
        return addresses.allSatisfy { restAnsweredAt[$0.lowercased()].map { Date().timeIntervalSince($0) < 60 } ?? false }
    }

    func getUtxosByAddresses(_ addresses: [String], allowRestFallback: Bool = true) async throws -> [UTXO] {
        try await readUtxos(addresses, allowRestFallback: allowRestFallback).utxos
    }

    /// `getUtxosByAddresses`, saying whether only the REST API answered. Where an empty answer decides something, read this:
    /// the shared `answeredByRestOnly` can be cleared by a node read finishing in between (audit 2026-12-08-4 L13).
    func getUtxosByAddressesSourced(_ addresses: [String]) async throws -> (utxos: [UTXO], fromRest: Bool) {
        try await readUtxos(addresses, allowRestFallback: true)
    }

    /// A coin read asks at most this many nodes, within this long in all, before the REST API (audit 2026-12-10-3 M14:
    /// every active node and five more, one after another, took 85 s to over 4 minutes on bad Wi-Fi).
    private static let utxoReadMaxNodes = 3
    private static let utxoReadDeadline: TimeInterval = 20
    /// A node not yet connected is only dialled with this much of the deadline left (its connect takes up to 5 s).
    private static let utxoReadConnectReserve: TimeInterval = 6

    private func readUtxos(_ addresses: [String], allowRestFallback: Bool) async throws -> (utxos: [UTXO], fromRest: Bool) {
        let op: OperationClass = .getUtxosByAddress
        let deadline = Date().addingTimeInterval(Self.utxoReadDeadline)
        var orderedEndpoints: [Endpoint] = []
        // offline, no node can answer: straight to the REST fallback (M14)
        if epochMonitor.isOnline {
            let activeCandidates = await registry.records(inState: .active)
                .filter { $0.canHandle(op) }
                .sorted { $0.rankingLatencyMs < $1.rankingLatencyMs }
                .map(\.endpoint)

            orderedEndpoints = activeCandidates
            if orderedEndpoints.isEmpty {
                orderedEndpoints = await endpointsForRequest(op: op, count: Self.utxoReadMaxNodes)
            }

            if orderedEndpoints.count < Self.utxoReadMaxNodes {
                let excluded = Set(orderedEndpoints.map(\.key))
                let fallbackEndpoints = await selector.pickBest(for: op, count: Self.utxoReadMaxNodes, excluding: excluded)
                orderedEndpoints.append(contentsOf: fallbackEndpoints)
            }
            var seen = Set<String>()
            orderedEndpoints = Array(orderedEndpoints.filter { seen.insert($0.key).inserted }.prefix(Self.utxoReadMaxNodes))
        } else {
            AppLog.log("[NodePool] getUtxosByAddresses: offline, skipping nodes")
        }

        var lastError: Error?

        for endpoint in orderedEndpoints {
            if Task.isCancelled { throw CancellationError() }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 1 else { break }
            let conn = await connectionPool.connection(for: endpoint)

            do {
                if await !conn.isConnected {
                    // too little time left to dial this one: a connected node may still be further down (M14)
                    guard remaining > Self.utxoReadConnectReserve else { continue }
                    try await conn.connect()
                }
                if Task.isCancelled { throw CancellationError() }
                let requestTimeout = min(op.timeout, deadline.timeIntervalSinceNow)
                guard requestTimeout > 1 else { break }

                let startTime = Date()
                let utxos = try await requestUtxosByAddresses(addresses, from: conn, timeout: requestTimeout)
                let latencyMs = Date().timeIntervalSince(startTime) * 1000

                await registry.recordResult(
                    endpoint: endpoint,
                    epochId: epochMonitor.epochId,
                    latencyMs: latencyMs,
                    isTimeout: false,
                    isError: false
                )

                await updatePoolStatsAfterRequest()
                // a node answered, empty or not (audit 2026-12-08-3 L16, L17)
                for address in addresses { restAnsweredAt[address.lowercased()] = nil }
                NodeAnswerWatch.shared.noted(nodeAnswered: true)
                return (utxos, false)
            } catch is CancellationError where Task.isCancelled {
                throw CancellationError()
            } catch {
                let isTimeout = error.localizedDescription.lowercased().contains("timeout")
                await registry.recordResult(
                    endpoint: endpoint,
                    epochId: epochMonitor.epochId,
                    latencyMs: nil,
                    isTimeout: isTimeout,
                    isError: true
                )
                lastError = error
                AppLog.log("[NodePool] getUtxosByAddresses failed on %@: %@ (trying next node)",
                      endpoint.logLabel, error.localizedDescription)
            }
        }

        await updatePoolStatsAfterRequest()
        if Task.isCancelled { throw CancellationError() }

        guard allowRestFallback else {
            throw lastError ?? KasiaError.networkError(NodePoolService.noAnswerMessage)
        }

        // Every gRPC endpoint failed (or none were eligible) - fall back to the Kaspa REST API
        // over HTTPS, which typically survives networks that block raw gRPC on 16110
        // (censorship/DPI, corporate firewalls). Read-only: balance display, fee estimation and
        // spendable-UTXO lookups keep working; transaction submission still needs a node (the
        // REST submit endpoint cannot carry the payload field KaChat messages live in).
        do {
            let utxos = try await getUtxosByAddressesViaRest(addresses)
            AppLog.log("[NodePool] getUtxosByAddresses: gRPC unavailable, served %d UTXOs via REST fallback", utxos.count)
            let now = Date()
            if restAnsweredAt.count > 2_000 { restAnsweredAt = restAnsweredAt.filter { now.timeIntervalSince($0.value) < 60 } }
            for address in addresses { restAnsweredAt[address.lowercased()] = now }
            NodeAnswerWatch.shared.noted(nodeAnswered: false)
            return (utxos, true)
        } catch {
            AppLog.log("[NodePool] getUtxosByAddresses REST fallback failed: %@", error.localizedDescription)
        }

        throw lastError ?? KasiaError.networkError(NodePoolService.noAnswerMessage)
    }

    /// A saved pin that doesn't parse: logged and kept for Connection Status, never dropped silently. K connects as with
    /// Automatic Scan meanwhile (audit 2026-12-10-5 M13).
    private func noteUnusablePin(_ address: String, parsed: Endpoint?) {
        guard !address.isEmpty, parsed == nil else {
            if unusablePinnedNode != nil { unusablePinnedNode = nil }
            return
        }
        // host only: a WebSocket address's path or query can carry a key (audit 2026-12-10-4 L3)
        let host = URLComponents(string: address)?.host ?? String(address.prefix(64))
        AppLog.log("[NodePool] The pinned node in Settings can't be used by this build (%@); scanning for nodes instead", host)
        unusablePinnedNode = host
    }

    // MARK: - REST Fallback (UTXO reads)

    /// 100 addresses a request (`RestUtxoReader`, audit 2026-12-10-2 L10), at most four at once,
    /// decoded off the main actor; the coins come back in address order and any failed read fails
    /// the whole read, as before (audit 2026-12-10 M15).
    private func getUtxosByAddressesViaRest(_ addresses: [String]) async throws -> [UTXO] {
        let baseURL = AppSettings.load().kaspaRestAPIURL
        return try await RestUtxoReader.read(addresses, baseURL: baseURL)
    }

    /// Current virtual DAA score from the pool, used to decide coinbase maturity: a coinbase UTXO
    /// (mining reward) is only spendable once `blockDaaScore + 1000 < virtualDaaScore` (matching
    /// Kaspa consensus and Kaspium). Tries a fresh GetBlockDagInfo on the best nodes; falls back to
    /// the most recent value the profiler already recorded in the registry. Returns nil only if
    /// nothing is known yet (callers then treat coinbase conservatively / let the node arbitrate).
    func currentVirtualDaaScore() async -> UInt64? {
        do {
            return try await executeHedged(op: .getUtxosByAddress) { conn in
                var msg = Protowire_KaspadMessage()
                msg.getBlockDagInfoRequest = Protowire_GetBlockDagInfoRequestMessage()
                let response = try await conn.sendRequest(msg, type: .getBlockDagInfo, timeout: 10.0)
                guard case .getBlockDagInfoResponse(let dagInfo) = response.payload else {
                    throw KasiaError.networkError("Unexpected response")
                }
                return dagInfo.virtualDaaScore
            }
        } catch {
            // Only a score profiled in the last 2 minutes stands in: a saved probe's score can be hours
            // old, which made offer refund times and invite counts wrong (audit 2026-12-10-4 M3).
            let cutoff = Date().addingTimeInterval(-120)
            let known = await registry.records(inState: .active).compactMap { record -> UInt64? in
                guard let at = record.profile.lastProfiledAt, at >= cutoff else { return nil }
                return record.profile.virtualDaaScore
            }
            return known.max()
        }
    }

    /// The virtual's DAA score and past median time (unix ms) and the node's network name: the
    /// point time-locked transactions are judged at (GetBlockDagInfo).
    func currentDagPoint() async throws -> (networkName: String, virtualDaaScore: UInt64, pastMedianTimeMs: UInt64) {
        try await executeHedged(op: .getUtxosByAddress) { conn in
            var msg = Protowire_KaspadMessage()
            msg.getBlockDagInfoRequest = Protowire_GetBlockDagInfoRequestMessage()
            let response = try await conn.sendRequest(msg, type: .getBlockDagInfo, timeout: 10.0)
            guard case .getBlockDagInfoResponse(let dagInfo) = response.payload else {
                throw KasiaError.networkError("Unexpected response")
            }
            if dagInfo.hasError && !dagInfo.error.message.isEmpty {
                throw KasiaError.networkError(dagInfo.error.message)
            }
            return (dagInfo.networkName, dagInfo.virtualDaaScore, UInt64(max(dagInfo.pastMedianTime, 0)))
        }
    }

    /// Submit transaction (broadcast to multiple nodes)
    ///
    /// A failed submit is not always a failed send: node A can accept the transaction while its
    /// answer times out, and the node raced against it then rejects the same transaction
    /// ("already in the mempool", orphan, double spend). Reporting that as a failure invites a
    /// resend that pays twice. So before throwing, the transaction's own id (computed locally) is
    /// looked up: found in a mempool or accepted, the send succeeded. If a node may have received it
    /// and never answered, the look-up goes on for longer, and a transaction still not found ends in
    /// `SendOutcomeUnknownError` rather than a failure: it may yet land.
    ///
    /// Sent, or with an unknown outcome, its inputs are reserved (`ChatService.reserveSpentOutpoints`)
    /// so no other send, from any part of the app, picks those coins again before the node shows
    /// them spent.
    ///
    /// `escalateOrphan: false` stops it resubmitting with `allowOrphan: true` after orphan
    /// rejections, for sends that move money and must not sit in a node's orphan pool.
    ///
    /// `marksUnknownOutcome`: only a send that moves money out (a payment, a withdrawal, a swap's
    /// send) has its coins remembered after an unknown outcome, so the next automatic pick leads
    /// with one of them. A message's or a self-send's would steer the next payment onto a coin
    /// that may already be spent, refused as a double spend (audit 2026-12-01-2 L3).
    func submitTransaction(_ transaction: KaspaRpcTransaction, allowOrphan: Bool = false, escalateOrphan: Bool = true, marksUnknownOutcome: Bool = false) async throws -> (txId: String, endpoint: String) {
        let spent = transaction.inputs.map(\.previousOutpoint)
        // Its leftover going to a fresh quantum-protected address is noted before it goes out, so
        // the push for it reads as that, not "Funds received" (owner, 2026-12-10).
        OwnChangeLedger.note(transaction)
        let owner = WalletManager.shared.currentWallet?.publicAddress
        // Held from before the submit, not after: a send running beside this one must not pick
        // the same coins while it is on its way.
        let hold = ChatService.shared.holdOutpointsForSubmit(spent)
        do {
            let sent = try await submitTransactionLookingUp(transaction, allowOrphan: allowOrphan, escalateOrphan: escalateOrphan)
            ChatService.shared.reserveSpentOutpoints(spent, owner: owner)
            // a private message, payment record or note sealed the quantum-safe way: what its chat shows
            if !transaction.payload.isEmpty, QuantumSafeLedger.isSealed(payload: transaction.payload) {
                QuantumSafeLedger.shared.note(sent.txId)
            }
            return sent
        } catch let unknown as SendOutcomeUnknownError {
            // Coins are deliberately not held: a resend then picks the same ones, so at most one
            // of the two can land. Held, it would pick others and both could pay. Remembered, so
            // the next automatic pick leads with one of them (`conflictingOutpoint`).
            ChatService.shared.releaseSubmitHold(hold)
            if marksUnknownOutcome { ChatService.shared.markUnknownOutcome(spent, owner: owner) }
            ChatService.shared.invalidateUtxoCache()
            throw unknown
        } catch {
            ChatService.shared.releaseSubmitHold(hold)
            throw error
        }
    }

    /// Puts a payment in the place of one still waiting that spends the same coins (`SlowSends`). A node that doesn't hold the first any more
    /// takes it as a new one: the same coins, so only one of the two can ever land.
    /// Each node's answer is kept (audit 2026-12-17-2 M2): a refusal from any node is the answer, even when another timed out; it goes as a
    /// new one only when every node that answered held no first try; and it's "unknown" only when no node gave a verdict.
    func replaceTransaction(_ transaction: KaspaRpcTransaction) async throws {
        let txId = KasiaTransactionBuilder.computeTransactionId(transaction).lowercased()
        let owner = WalletManager.shared.currentWallet?.publicAddress
        let answerLost = SubmitAnswerLostFlag()
        let verdicts = ReplacementVerdicts()
        do {
            try await executeHedged(op: .submitTransaction) { conn in
                var msg = Protowire_KaspadMessage()
                var req = Protowire_SubmitTransactionReplacementRequestMessage()
                req.transaction = transaction.toProtobuf()
                msg.submitTransactionReplacementRequest = req
                let response: Protowire_KaspadMessage
                do {
                    response = try await conn.sendRequest(msg, type: .submitTransactionReplacement, timeout: 15.0)
                } catch {
                    if !Self.isNotSentError(error) { answerLost.set() }
                    throw error
                }
                guard case .submitTransactionReplacementResponse(let answer) = response.payload else {
                    answerLost.set()
                    throw KasiaError.networkError("Unexpected response")
                }
                if answer.hasError, !answer.error.message.isEmpty {
                    let message = answer.error.message
                    if message.lowercased().contains("no double spending transaction") { verdicts.holdsNoFirst() } else { verdicts.refuse(message) }
                    throw NodeRejectedTransactionError(message: message)
                }
                guard answer.transactionID.lowercased() == txId else {
                    answerLost.set()
                    throw KasiaError.networkError("The node answered for another transaction")
                }
            }
        } catch {
            if await isTransactionKnown(txId: txId, afterRejection: !answerLost.isSet) {
                ChatService.shared.reserveSpentOutpoints(transaction.inputs.map(\.previousOutpoint), owner: owner)
                return
            }
            if let refusal = verdicts.refusal { throw NodeRejectedTransactionError(message: refusal) }
            if verdicts.heldNoFirst, !answerLost.isSet {
                _ = try await submitTransaction(transaction, allowOrphan: false, escalateOrphan: false)
                return
            }
            if answerLost.isSet { throw SendOutcomeUnknownError(txId: txId) }
            throw error
        }
        ChatService.shared.reserveSpentOutpoints(transaction.inputs.map(\.previousOutpoint), owner: owner)
    }

    /// What the nodes asked to replace a waiting payment said.
    private final class ReplacementVerdicts: @unchecked Sendable {
        private let lock = NSLock()
        private var firstRefusal: String?
        private var noFirst = false
        var refusal: String? { lock.withLock { firstRefusal } }
        var heldNoFirst: Bool { lock.withLock { noFirst } }
        func refuse(_ message: String) { lock.withLock { if firstRefusal == nil { firstRefusal = message } } }
        func holdsNoFirst() { lock.withLock { noFirst = true } }
    }

    private func submitTransactionLookingUp(_ transaction: KaspaRpcTransaction, allowOrphan: Bool, escalateOrphan: Bool) async throws -> (txId: String, endpoint: String) {
        let answers = SubmitAnswers()
        do {
            return try await submitRpcTransactionRecording(transaction.toProtobuf(), allowOrphan: allowOrphan, answers: answers)
        } catch {
            var answerLost = error is SubmitAnswerLostError
            // "Orphan where orphan is disallowed": its inputs came from a node that already has
            // their parent transaction (the UTXO query), but the node this submit reached hasn't
            // caught up yet - a reaction or message sent right after the previous one. Give the
            // parent a moment to propagate and try once more; then let the node hold it as an
            // orphan until the parent arrives.
            if !allowOrphan, Self.isOrphanRejection(error) {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                do {
                    return try await submitRpcTransactionRecording(transaction.toProtobuf(), allowOrphan: false, answers: answers)
                } catch {
                    answerLost = answerLost || error is SubmitAnswerLostError
                }
                if escalateOrphan {
                    do {
                        let sent = try await submitRpcTransactionRecording(transaction.toProtobuf(), allowOrphan: true, answers: answers)
                        AppLog.log("[NodePool] %@ submitted as an orphan: its parent hadn't reached that node yet", String(sent.txId.prefix(12)))
                        return sent
                    } catch {
                        answerLost = answerLost || error is SubmitAnswerLostError
                    }
                }
            }
            let txId = KasiaTransactionBuilder.computeTransactionId(transaction)
            if await isTransactionKnown(txId: txId, afterRejection: !answerLost, answers: answers) {
                AppLog.log("[NodePool] submit of %@ reported \"%@\" but the network has it: treated as sent",
                           String(txId.prefix(12)), error.localizedDescription)
                return (txId: txId, endpoint: "already-known")
            }
            if answerLost { return try await confirmAfterLostAnswer(txId: txId) }
            throw error
        }
    }

    /// The node's own fee estimate (sompi per gram, and how many seconds it expects a transaction
    /// paying that to wait): the priority bucket, and the first normal bucket (KaPay's).
    func feeEstimate() async throws -> (priority: (feerate: Double, seconds: Double), normal: (feerate: Double, seconds: Double)) {
        try await executeHedged(op: .getUtxosByAddress) { conn in
            var msg = Protowire_KaspadMessage()
            msg.getFeeEstimateRequest = Protowire_GetFeeEstimateRequestMessage()
            let response = try await conn.sendRequest(msg, type: .getFeeEstimate, timeout: 10.0)
            guard case .getFeeEstimateResponse(let r) = response.payload else {
                throw KasiaError.networkError("Unexpected response")
            }
            if r.hasError && !r.error.message.isEmpty {
                throw KasiaError.networkError(r.error.message)
            }
            let priority = r.estimate.priorityBucket
            let normal = r.estimate.normalBuckets.first ?? priority
            return ((priority.feerate, priority.estimatedSeconds), (normal.feerate, normal.estimatedSeconds))
        }
    }

    /// Submit an already-converted transaction, with the same lookup as `submitTransaction`: a
    /// failed submit of a transaction the network already has (by its locally computed
    /// `expectedTxId`) is a send. For the version-1 (Toccata) builders (`.kachat`, kUSDT), which
    /// fill `computeBudget`, `covenant` and `storageMass` themselves and whose transactions
    /// aren't `KaspaRpcTransaction`s.
    /// `marksUnknownOutcome`: false for a self-send (kUSDT Combine Coins), which mustn't steer the next send's coin pick
    /// (audit 2026-12-10-2 L7; audit 2026-12-01-2 L3).
    func submitRpcTransaction(_ rpcTransaction: Protowire_RpcTransaction, expectedTxId: String,
                              marksUnknownOutcome: Bool = true) async throws -> (txId: String, endpoint: String) {
        let spent = rpcTransaction.inputs.map {
            UTXO.Outpoint(transactionId: $0.previousOutpoint.transactionID, index: $0.previousOutpoint.index)
        }
        let owner = WalletManager.shared.currentWallet?.publicAddress
        let hold = ChatService.shared.holdOutpointsForSubmit(spent)
        do {
            let sent = try await submitRpcTransactionLookingUp(rpcTransaction, expectedTxId: expectedTxId)
            ChatService.shared.reserveSpentOutpoints(spent, owner: owner)
            return sent
        } catch let unknown as SendOutcomeUnknownError {
            // not held, for the reason in `submitTransaction`; remembered, so the next kUSDT send
            // from these coins spends one of them again (`KusdtTransfer.prepare`)
            ChatService.shared.releaseSubmitHold(hold)
            if marksUnknownOutcome { ChatService.shared.markUnknownOutcome(spent, owner: owner) }
            ChatService.shared.invalidateUtxoCache()
            throw unknown
        } catch {
            ChatService.shared.releaseSubmitHold(hold)
            throw error
        }
    }

    private func submitRpcTransactionLookingUp(_ rpcTransaction: Protowire_RpcTransaction, expectedTxId: String) async throws -> (txId: String, endpoint: String) {
        let answers = SubmitAnswers()
        do {
            return try await submitRpcTransactionRecording(rpcTransaction, allowOrphan: false, answers: answers)
        } catch {
            if await isTransactionKnown(txId: expectedTxId, afterRejection: !(error is SubmitAnswerLostError), answers: answers) {
                AppLog.log("[NodePool] submit of %@ reported \"%@\" but the network has it: treated as sent",
                           String(expectedTxId.prefix(12)), error.localizedDescription)
                return (txId: expectedTxId, endpoint: "already-known")
            }
            if error is SubmitAnswerLostError { return try await confirmAfterLostAnswer(txId: expectedTxId) }
            throw error
        }
    }

    /// A node may have the transaction and its answer never came, so a resend could pay twice. Asks
    /// the network for longer than `isTransactionKnown` does, for one that's still on its way.
    private func confirmAfterLostAnswer(txId: String) async throws -> (txId: String, endpoint: String) {
        for _ in 0..<6 {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if await verifiedMempoolHolders(txId: txId, excluding: []) >= 1 { return (txId: txId, endpoint: "already-known") }
            // only the built-in REST server: a custom one's word alone would turn an unknown outcome into Sent and
            // skip the coin marks that keep a resend from paying twice (audit 2026-12-10-6 MO3)
            if await Self.isAcceptedViaREST(txId: txId, builtInOnly: true) { return (txId: txId, endpoint: "already-known") }
        }
        AppLog.log("[NodePool] submit of %@ got no answer and the network doesn't have it yet: outcome unknown", String(txId.prefix(12)))
        throw SendOutcomeUnknownError(txId: txId)
    }

    private static func isOrphanRejection(_ error: Error) -> Bool {
        error.localizedDescription.lowercased().contains("orphan")
    }

    /// Whether the network already has `txId`: in a mempool, or accepted (REST API). Checked
    /// twice, a moment apart, since a just-accepted transaction may not have propagated yet.
    /// `afterRejection`: a node refused it, so a REST "accepted" counts only from the built-in
    /// REST server. A custom one in Settings could otherwise turn a refused send into Sent.
    ///
    /// A mempool answer counts only when its transaction hashes to `txId` and isn't an orphan,
    /// and never from a node that answered this submit (`answers`): one bad node must not turn
    /// a refused send into Sent. After a node gave a real verdict against the transaction, two
    /// other nodes must hold it (or the built-in REST server must have it accepted).
    private func isTransactionKnown(txId: String, afterRejection: Bool, answers: SubmitAnswers? = nil) async -> Bool {
        let skip = answers?.answeredKeys ?? []
        let needed = (answers?.sawVerdict ?? false) ? 2 : 1
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
            if await verifiedMempoolHolders(txId: txId, excluding: skip) >= needed { return true }
            // Only the built-in REST server, after a refusal or a lost answer alike: a custom one's word alone isn't
            // node evidence (audit 2026-12-10-6 MO3). `afterRejection` stays for the callers' reading.
            _ = afterRejection
            if await Self.isAcceptedViaREST(txId: txId, builtInOnly: true) { return true }
        }
        return false
    }

    /// How many nodes (the primary, then the three fastest other active ones, never those in
    /// `excluding`) hold `txId` in their mempool: not as an orphan, and as a transaction whose
    /// recomputed id is `txId`.
    private func verifiedMempoolHolders(txId: String, excluding: Set<String>) async -> Int {
        let activeRecords = await registry.records(inState: .active)
        let sorted = activeRecords
            .filter { !excluding.contains($0.endpoint.key) }
            .sorted { $0.rankingLatencyMs < $1.rankingLatencyMs }
        let primaryKey = primaryEndpoint?.key
        var endpoints = sorted.filter { $0.endpoint.key != primaryKey }.prefix(3).map(\.endpoint)
        if let primary = sorted.first(where: { $0.endpoint.key == primaryKey })?.endpoint {
            endpoints.insert(primary, at: 0)
        }
        guard !endpoints.isEmpty else { return 0 }
        return await withTaskGroup(of: Bool.self) { group in
            for endpoint in endpoints {
                group.addTask { await self.hasVerifiedMempoolEntry(txId: txId, endpoint: endpoint) }
            }
            var count = 0
            for await held in group where held { count += 1 }
            return count
        }
    }

    private func hasVerifiedMempoolEntry(txId: String, endpoint: Endpoint) async -> Bool {
        let conn = await connectionPool.connection(for: endpoint)
        do {
            if await !conn.isConnected { try await conn.connect() }
        } catch {
            return false
        }
        var msg = Protowire_KaspadMessage()
        var req = Protowire_GetMempoolEntryRequestMessage()
        req.txID = txId
        req.includeOrphanPool = false
        req.filterTransactionPool = false
        msg.getMempoolEntryRequest = req
        guard let response = try? await conn.sendRequest(msg, type: .getMempoolEntry, timeout: 2.0),
              case .getMempoolEntryResponse(let mempoolResponse) = response.payload,
              !(mempoolResponse.hasError && !mempoolResponse.error.message.isEmpty),
              mempoolResponse.hasEntry, !mempoolResponse.entry.isOrphan,
              mempoolResponse.entry.hasTransaction,
              let recomputed = Self.recomputedTransactionId(mempoolResponse.entry.transaction) else { return false }
        guard recomputed == txId.lowercased() else {
            AppLog.log("[NodePool] %@ answered for %@ with a transaction that hashes to %@: ignored",
                       endpoint.logLabel, String(txId.prefix(12)), String(recomputed.prefix(12)))
            return false
        }
        return true
    }

    /// The id the chain gives a transaction a node returned, recomputed from its fields (v0 and
    /// v1, `KasiaTransactionBuilder.restTransactionId`). Nil when a field can't be read or an
    /// output script isn't version 0 (no transaction this app sends has one).
    nonisolated static func recomputedTransactionId(_ tx: Protowire_RpcTransaction) -> String? {
        guard tx.version <= UInt32(UInt16.max) else { return nil }
        let inputs = tx.inputs.map {
            (hash: $0.previousOutpoint.transactionID, index: $0.previousOutpoint.index, sequence: $0.sequence)
        }
        var outputs: [(amount: UInt64, script: Data, covenant: KasiaTransactionBuilder.OutputCovenant?)] = []
        for output in tx.outputs {
            guard output.scriptPublicKey.version == 0,
                  let script = Data(hexString: output.scriptPublicKey.scriptPublicKey) else { return nil }
            var covenant: KasiaTransactionBuilder.OutputCovenant?
            if output.hasCovenant {
                guard output.covenant.authorizingInput <= UInt32(UInt16.max),
                      let id = Data(hexString: output.covenant.covenantID) else { return nil }
                covenant = KasiaTransactionBuilder.OutputCovenant(
                    authorizingInput: UInt16(output.covenant.authorizingInput), covenantId: id)
            }
            outputs.append((amount: output.amount, script: script, covenant: covenant))
        }
        guard let subnetwork = Data(hexString: tx.subnetworkID),
              let payload = Data(hexString: tx.payload) else { return nil }
        return KasiaTransactionBuilder.restTransactionId(
            version: UInt16(tx.version), inputs: inputs, outputs: outputs,
            lockTime: tx.lockTime, subnetworkId: subnetwork, gas: tx.gas, payload: payload
        )?.lowercased()
    }

    static func isAcceptedViaREST(txId: String, builtInOnly: Bool = false) async -> Bool {
        let settings = AppSettings.load()
        let base = (builtInOnly ? AppSettings.defaultKaspaRestURL(for: settings.networkType) : settings.kaspaRestAPIURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "\(base.hasSuffix("/") ? String(base.dropLast()) : base)/transactions/\(txId)?inputs=false&outputs=false&resolve_previous_outpoints=no") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return (j["is_accepted"] as? Bool) == true
    }

    /// `submitRpcTransaction`, noting in `answers` which nodes answered with a rejection, for the
    /// "did it go out anyway" look-up that follows a failure.
    private func submitRpcTransactionRecording(_ rpcTransaction: Protowire_RpcTransaction, allowOrphan: Bool, answers: SubmitAnswers?) async throws -> (txId: String, endpoint: String) {
        let answerLost = SubmitAnswerLostFlag()
        do {
            return try await hedgedSubmit(rpcTransaction, allowOrphan: allowOrphan, answerLost: answerLost, answers: answers)
        } catch {
            // A node that refused the transaction as invalid has given a verdict on it: the race
            // isn't lost, even if another node timed out. An "already known" style refusal is no
            // verdict (see `rejectionMayMeanAlreadyKnown`), so it never sets `wasRejected`.
            if answerLost.isSet && !answerLost.wasRejected { throw SubmitAnswerLostError(underlying: error) }
            throw error
        }
    }

    /// `answerLost` is set only around the request itself: a node that couldn't be connected to
    /// never saw the transaction, and one that rejected it has answered.
    private func hedgedSubmit(_ rpcTransaction: Protowire_RpcTransaction, allowOrphan: Bool, answerLost: SubmitAnswerLostFlag, answers: SubmitAnswers? = nil) async throws -> (txId: String, endpoint: String) {
        #if DEBUG
        if FakeSends.stopsAtSubmit {
            let txId = Self.recomputedTransactionId(rpcTransaction) ?? UUID().uuidString
            try? await Task.sleep(nanoseconds: 220_000_000)
            return (txId: txId, endpoint: "nowhere")
        }
        #endif
        return try await executeHedged(op: .submitTransaction) { conn in
            var msg = Protowire_KaspadMessage()
            var req = Protowire_SubmitTransactionRequestMessage()
            req.transaction = rpcTransaction
            req.allowOrphan = allowOrphan
            msg.submitTransactionRequest = req

            let response: Protowire_KaspadMessage
            do {
                response = try await conn.sendRequest(msg, type: .submitTransaction, timeout: 15.0)
            } catch {
                // A request refused before it was written never reached the node: no answer is
                // lost, the send simply didn't go (`GRPCStreamConnection.sendRequest`).
                if !Self.isNotSentError(error) { answerLost.set() }
                throw error
            }

            guard case .submitTransactionResponse(let txResponse) = response.payload else {
                throw KasiaError.networkError("Unexpected response")
            }

            if txResponse.hasError && !txResponse.error.message.isEmpty {
                // Only a verdict that the transaction can't be valid ends the lost-answer path.
                // "Already in the mempool", "already accepted", orphan or already-spent answers
                // are what a node says when another node (the one whose answer was lost) has
                // already taken and relayed this very transaction: they mean it may well land,
                // so they leave the longer check (`confirmAfterLostAnswer`) in place.
                let isVerdict = !Self.rejectionMayMeanAlreadyKnown(txResponse.error.message)
                if isVerdict {
                    answerLost.markRejected()
                }
                answers?.note(conn.endpoint.key, verdict: isVerdict)
                throw NodeRejectedTransactionError(message: txResponse.error.message)
            }

            // Answers are matched to requests by type in order: a late one can be another send's. Only this transaction's id
            // is this send's answer; anything else says nothing about it (audit 2026-12-05 M3).
            if let expected = Self.recomputedTransactionId(rpcTransaction), txResponse.transactionID.lowercased() != expected {
                answerLost.set()
                throw KasiaError.networkError("The node answered for another transaction")
            }
            return (txId: txResponse.transactionID, endpoint: conn.endpoint.key)
        }
    }

    /// A rejection a node also gives for a transaction the network already has (sent through
    /// another node): in a mempool, accepted, its inputs spent by it, or its parents not yet seen.
    /// A bad signature, a low fee or too much mass is a verdict on the transaction itself.
    private static func rejectionMayMeanAlreadyKnown(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("already") || lower.contains("orphan") || lower.contains("double spend")
            || lower.contains("spent") || lower.contains("missing outpoint") || lower.contains("mempool")
    }

    /// `GRPCStreamConnection.sendRequest`'s refusals before anything is written: no connection, or
    /// the connection dropped while the request waited for its slot, or an open circuit breaker.
    private static func isNotSentError(_ error: Error) -> Bool {
        guard case .networkError(let message)? = error as? KasiaError else { return false }
        return message.hasPrefix("Not connected to ") || message.hasPrefix("Circuit breaker open")
    }

    /// A submit reached a node and no answer came back. Says what the underlying error says, since
    /// callers read those messages.
    private struct SubmitAnswerLostError: LocalizedError {
        let underlying: Error
        var errorDescription: String? { underlying.localizedDescription }
    }

    /// The nodes that answered a submit with a rejection, and whether any of those was a verdict
    /// against the transaction itself. Their own mempool answer is then not taken as proof.
    private final class SubmitAnswers: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: Set<String> = []
        private var verdict = false
        var answeredKeys: Set<String> { lock.withLock { keys } }
        var sawVerdict: Bool { lock.withLock { verdict } }
        func note(_ key: String, verdict isVerdict: Bool) {
            lock.withLock {
                keys.insert(key)
                if isVerdict { verdict = true }
            }
        }
    }

    private final class SubmitAnswerLostFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        private var rejected = false
        var isSet: Bool { lock.withLock { value } }
        /// Some node refused the transaction as invalid (not merely as already known).
        var wasRejected: Bool { lock.withLock { rejected } }
        func set() { lock.withLock { value = true } }
        func markRejected() { lock.withLock { rejected = true } }
    }

    /// A node answered a submit by rejecting the TRANSACTION (bad fee, spent input, orphan,
    /// already accepted...). That is a verdict on the transaction, not on the node, which just
    /// proved it is up and answering - so `executeHedged` records it as a healthy response
    /// instead of a failure. Counting these as failures used to trip breakers on the three
    /// hedged nodes every time a doomed transaction was retried, until the pool had no
    /// eligible node left and every send met "No suitable endpoints" for the next 30s.
    /// Callers see the same `KasiaError.networkError(message)` they always did.
    struct NodeRejectedTransactionError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Get mempool entry for a transaction (returns nil if not in mempool)
    /// Queries top 10 active nodes by latency in parallel with single immediate attempt
    /// - Parameters:
    ///   - txId: Transaction ID to look up
    ///   - attempt: Optional attempt number for logging (tracks how many times this was called)
    func getMempoolEntry(txId: String, attempt: Int = 0) async -> MempoolEntryResult? {
        // Get active nodes sorted by latency, limited to top 10
        let activeRecords = await registry.records(inState: .active)
        let sortedRecords = activeRecords.sorted { $0.rankingLatencyMs < $1.rankingLatencyMs }
        // The primary first - the node most likely to hold a transaction just submitted - then
        // the three fastest others.
        let primaryKey = primaryEndpoint?.key
        let filteredRecords = sortedRecords.filter { $0.endpoint.key != primaryKey }
        var endpoints = filteredRecords.prefix(3).map { $0.endpoint }
        if let primary = sortedRecords.first(where: { $0.endpoint.key == primaryKey })?.endpoint {
            endpoints.insert(primary, at: 0)
        }

        guard !endpoints.isEmpty else {
            return nil
        }

        // Query endpoints in parallel with single immediate attempt
        return await withTaskGroup(of: (MempoolEntryResult?, Endpoint)?.self) { group in
            for endpoint in endpoints {
                group.addTask {
                    let result = await self.queryMempoolEntrySingle(txId: txId, endpoint: endpoint)
                    return (result, endpoint)
                }
            }

            // Return first non-nil result
            for await tuple in group {
                if let (entry, endpoint) = tuple, let entry = entry {
                    group.cancelAll()
                    AppLog.log("[NodePool] getMempoolEntry: FOUND %@ in mempool on attempt %d from %@ (payload: %d chars, outputs: %d, fee: %llu)",
                          String(txId.prefix(12)), attempt, endpoint.logLabel, entry.payload.count, entry.outputs.count, entry.fee)
                    return entry
                }
            }

            return nil
        }
    }

    /// Single mempool entry query (internal helper)
    private func queryMempoolEntrySingle(txId: String, endpoint: Endpoint) async -> MempoolEntryResult? {
        let conn = await connectionPool.connection(for: endpoint)

        do {
            if await !conn.isConnected {
                try await conn.connect()
            }
        } catch {
            return nil
        }

        return await queryMempoolEntryFromConnection(txId: txId, conn: conn)
    }

    /// Query mempool entry from an established connection (internal helper)
    private func queryMempoolEntryFromConnection(txId: String, conn: GRPCStreamConnection) async -> MempoolEntryResult? {
        do {
            var msg = Protowire_KaspadMessage()
            var req = Protowire_GetMempoolEntryRequestMessage()
            req.txID = txId
            req.includeOrphanPool = true
            req.filterTransactionPool = false
            msg.getMempoolEntryRequest = req

            let response = try await conn.sendRequest(msg, type: .getMempoolEntry, timeout: 2.0)

            guard case .getMempoolEntryResponse(let mempoolResponse) = response.payload else {
                return nil
            }

            // Check for error (tx not in mempool)
            if mempoolResponse.hasError && !mempoolResponse.error.message.isEmpty {
                return nil
            }

            guard mempoolResponse.hasEntry else {
                return nil
            }

            let entry = mempoolResponse.entry
            guard entry.hasTransaction else {
                return nil
            }

            let tx = entry.transaction

            // Extract inputs (outpoints only; address resolution happens elsewhere)
            var inputs: [(txId: String, index: UInt32)] = []
            for input in tx.inputs {
                if input.hasPreviousOutpoint {
                    inputs.append((txId: input.previousOutpoint.transactionID, index: input.previousOutpoint.index))
                }
            }

            // Extract outputs
            var outputs: [(address: String, amount: UInt64)] = []
            for output in tx.outputs {
                if output.hasVerboseData && !output.verboseData.scriptPublicKeyAddress.isEmpty {
                    outputs.append((address: output.verboseData.scriptPublicKeyAddress, amount: output.amount))
                }
            }

            return MempoolEntryResult(
                txId: txId,
                sender: nil,
                inputs: inputs,
                outputs: outputs,
                payload: tx.payload,
                fee: entry.fee,
                isOrphan: entry.isOrphan
            )
        } catch {
            return nil
        }
    }

    private func requestUtxosByAddresses(
        _ addresses: [String],
        from conn: GRPCStreamConnection,
        timeout: TimeInterval = OperationClass.getUtxosByAddress.timeout
    ) async throws -> [UTXO] {
        var msg = Protowire_KaspadMessage()
        var req = Protowire_GetUtxosByAddressesRequestMessage()
        req.addresses = addresses
        msg.getUtxosByAddressesRequest = req

        let response = try await conn.sendRequest(
            msg,
            type: .getUtxosByAddresses,
            timeout: timeout
        )

        guard case .getUtxosByAddressesResponse(let utxoResponse) = response.payload else {
            throw KasiaError.networkError("Unexpected response")
        }

        if utxoResponse.hasError && !utxoResponse.error.message.isEmpty {
            throw KasiaError.networkError(utxoResponse.error.message)
        }

        // Responses are matched by type alone, so coins for addresses not asked about are a crossed
        // or broken answer: refused, and the next node asked.
        let requested = Set(addresses.map { $0.lowercased() })
        guard utxoResponse.entries.allSatisfy({ $0.address.isEmpty || requested.contains($0.address.lowercased()) }) else {
            throw KasiaError.networkError("UTXO response for addresses not requested")
        }

        let coins = try utxoResponse.entries.compactMap { entry -> UTXO? in
            guard entry.hasUtxoEntry, entry.hasOutpoint else { return nil }

            let utxoEntry = entry.utxoEntry
            let outpoint = entry.outpoint
            let scriptHex = utxoEntry.scriptPublicKey.scriptPublicKey
            let scriptData = Data(hexString: scriptHex) ?? Data()

            return UTXO(
                address: entry.address,
                outpoint: UTXO.Outpoint(
                    transactionId: outpoint.transactionID,
                    index: UInt32(outpoint.index)
                ),
                amount: utxoEntry.amount,
                scriptPublicKey: scriptData,
                blockDaaScore: utxoEntry.blockDaaScore,
                isCoinbase: utxoEntry.isCoinbase,
                covenantId: utxoEntry.covenantID.isEmpty ? nil : utxoEntry.covenantID
            )
        }.checkedFromNetwork()
        // a node can leave a coin's address off: filled in from its script, for every reader (audit 2026-12-31-2 L)
        return UTXOsByAddress.filled(coins, asked: addresses)
    }

    // MARK: - Subscriptions

    /// Subscribe to UTXO changes. Adding addresses reuses the subscription that is up
    /// (`UtxoSubscriptionManager.subscribe(reuseConnection:)`).
    func subscribeUtxosChanged(addresses: [String]) async throws {
        guard let manager = subscriptionManager else {
            throw KasiaError.networkError("Subscription manager not initialized")
        }
        try await manager.subscribe(addresses: addresses, reuseConnection: true)
    }

    /// Unsubscribe from UTXO changes
    func unsubscribeUtxosChanged() {
        subscriptionManager?.unsubscribe()
    }

    /// Subscribe to block-added notifications (piggybacks on the primary UTXO connection).
    /// Tracked per client token: GroupChatService gates its block scans
    /// independently (group count, open rooms, expensive-path state), and the underlying
    /// wanted-flag is a single bool - without the token set, one client unsubscribing would
    /// silently stop re-registration for the other on the next reconnect.
    func subscribeBlockAdded(client: String) async {
        blockAddedClients.insert(client)
        await subscriptionManager?.setBlockAddedWanted(true)
    }

    /// Stop wanting block-added notifications for one client; the wanted-flag only drops when
    /// no client is left, and then the node is told to stop sending blocks on the primary
    /// connection (`UtxoSubscriptionManager.setBlockAddedWanted`), which stays up for utxosChanged.
    func unsubscribeBlockAdded(client: String) async {
        blockAddedClients.remove(client)
        guard blockAddedClients.isEmpty else { return }
        await subscriptionManager?.setBlockAddedWanted(false)
    }

    /// Add notification handler
    func addNotificationHandler(_ handler: @escaping (KaspaRPCNotification, Data) -> Void) -> UUID {
        subscriptionManager?.addNotificationHandler(handler) ?? UUID()
    }

    /// When the primary UTXO subscription was last verified alive (a subscribe, a keepalive
    /// answered, or a notification from it) - see `UtxoSubscriptionManager.lastHealthyAt`. Nil
    /// before the pool has one.
    var subscriptionLastHealthyAt: Date? {
        subscriptionManager?.lastHealthyAt
    }

    /// How old `subscriptionLastHealthyAt` may be on a healthy subscription: about 40 s on WiFi,
    /// 100 s on an expensive path, where the keepalive runs every 45 s and is skipped when the
    /// node has just pushed something (`UtxoSubscriptionManager.healthyWindow`).
    var subscriptionHealthyWindow: TimeInterval {
        subscriptionManager?.healthyWindow ?? 45
    }

    /// The subscription manager is retrying a failed subscribe on its own backoff (and waits out
    /// an offline spell). It owns the retry; a consumer needn't run another.
    var isRetryingSubscription: Bool {
        subscriptionManager?.isRetryingSubscribe ?? false
    }

    /// Blocks, parsed once on the stream (see `ScannedBlock`). Called off the main actor;
    /// the scanners take the block to their own serial queues.
    func addBlockHandler(_ handler: @escaping BlockScanRegistry.Handler) -> UUID {
        BlockScanRegistry.shared.add(handler)
    }

    /// Remove notification handler
    func removeNotificationHandler(_ id: UUID) {
        subscriptionManager?.removeNotificationHandler(id)
    }

    // MARK: - Request Execution

    /// What a request (a send among them) says when no node could take it: a key, so
    /// `UserFacingError.message(for:)` shows it in the app's language (audit 2026-12-01-2 M9).
    /// It replaced "No suitable endpoints", which nothing matches on.
    nonisolated static let noNodeMessage = "Couldn't reach a Kaspa node. Check your connection and try again."
    /// Every node tried failed with no error of its own to pass on (was "All endpoints failed").
    nonisolated static let noAnswerMessage = "No Kaspa node answered. Try again in a moment."

    /// Endpoints for a user-facing request, never an empty list while any node could possibly
    /// serve it. Strict selection first. If that is empty because the pool is still booting
    /// (cold launch, or a wallet switch re-initialising it), wait up to six seconds for
    /// quickBoot to profile something rather than fail a send the user tapped a second too
    /// early. If it is empty on a ready pool - every node breaker-open after a burst, say -
    /// widen to breaker-open and unprofiled nodes, then to anything not proven unfit. Only a
    /// pool with no possible node at all yields the empty list callers turn into
    /// "No suitable endpoints".
    private func endpointsForRequest(op: OperationClass, count: Int) async -> [Endpoint] {
        var endpoints = await selector.pickBest(for: op, count: count)
        if endpoints.isEmpty && (isInitializing || !isReady) {
            for _ in 0..<24 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                endpoints = await selector.pickBest(for: op, count: count)
                if !endpoints.isEmpty || (isReady && !isInitializing) { break }
            }
        }
        if endpoints.isEmpty {
            endpoints = await selector.pickBest(for: op, count: count, relaxation: .ignoreBreakers)
            if !endpoints.isEmpty {
                AppLog.log("[NodePool] No strictly eligible node for %@ - trying breaker-open/unprofiled nodes", String(describing: op))
            }
        }
        if endpoints.isEmpty {
            endpoints = await selector.pickBest(for: op, count: count, relaxation: .anyPossible)
            if !endpoints.isEmpty {
                AppLog.log("[NodePool] No eligible node for %@ - trying any node not proven unfit", String(describing: op))
            }
        }
        return endpoints
    }

    /// Execute a request with automatic failover
    /// Prioritizes already-connected endpoints
    private func executeWithFailover<T>(
        op: OperationClass,
        _ execute: (GRPCStreamConnection) async throws -> T
    ) async throws -> T {
        let endpoints = await endpointsForRequest(op: op, count: 5)

        guard !endpoints.isEmpty else {
            throw KasiaError.networkError(NodePoolService.noNodeMessage)
        }

        // Get currently connected endpoints and sort them first
        let connectedKeys = await connectionPool.connectedEndpoints()
        let sortedEndpoints = endpoints.sorted { a, b in
            let aConnected = connectedKeys.contains(a.key)
            let bConnected = connectedKeys.contains(b.key)
            if aConnected != bConnected {
                return aConnected
            }
            return false
        }

        var lastError: Error?

        for endpoint in sortedEndpoints.prefix(3) {
            let conn = await connectionPool.connection(for: endpoint)

            do {
                if await !conn.isConnected {
                    try await conn.connect()
                }

                let startTime = Date()
                let result = try await execute(conn)
                let latencyMs = Date().timeIntervalSince(startTime) * 1000

                // Record success
                await registry.recordResult(
                    endpoint: endpoint,
                    epochId: epochMonitor.epochId,
                    latencyMs: latencyMs,
                    isTimeout: false,
                    isError: false
                )

                await updatePoolStatsAfterRequest()
                return result

            } catch {
                let isTimeout = error.localizedDescription.contains("timeout")
                await registry.recordResult(
                    endpoint: endpoint,
                    epochId: epochMonitor.epochId,
                    latencyMs: nil,
                    isTimeout: isTimeout,
                    isError: true
                )
                lastError = error
                AppLog.log("[NodePool] Request failed on %@: %@", endpoint.logLabel, error.localizedDescription)
            }
        }

        await updatePoolStatsAfterRequest()
        throw lastError ?? KasiaError.networkError(NodePoolService.noAnswerMessage)
    }

    /// Execute a hedged request to multiple nodes
    /// Prioritizes already-connected endpoints to avoid slow connection establishment
    private func executeHedged<T>(
        op: OperationClass,
        _ execute: @escaping (GRPCStreamConnection) async throws -> T
    ) async throws -> T {
        let endpoints = await endpointsForRequest(op: op, count: 5)  // Get more candidates

        guard !endpoints.isEmpty else {
            throw KasiaError.networkError(NodePoolService.noNodeMessage)
        }

        // Get currently connected endpoints
        let connectedKeys = await connectionPool.connectedEndpoints()

        // Sort: connected endpoints first, then others
        let sortedEndpoints = endpoints.sorted { a, b in
            let aConnected = connectedKeys.contains(a.key)
            let bConnected = connectedKeys.contains(b.key)
            if aConnected != bConnected {
                return aConnected  // Connected first
            }
            return false  // Keep original order from selector
        }

        // Take top 3 after sorting
        let selectedEndpoints = Array(sortedEndpoints.prefix(3))

        // effectiveHedgeDelayMs: on expensive paths the hedge never fires sooner than on WiFi,
        // so metered connections don't pay for duplicate racing requests.
        let hedgeDelay = epochMonitor.effectiveHedgeDelayMs * 1_000_000

        // One node's try: the same for a child started by its timer or early (below).
        let attempt: @Sendable (Endpoint) async -> Result<T, Error> = { endpoint in
            if Task.isCancelled {
                return .failure(CancellationError())
            }

            let conn = await self.connectionPool.connection(for: endpoint)
            let startTime = Date()

            do {
                if await !conn.isConnected {
                    try await conn.connect()
                }

                let result = try await execute(conn)
                let latencyMs = Date().timeIntervalSince(startTime) * 1000

                await self.registry.recordResult(
                    endpoint: endpoint,
                    epochId: await MainActor.run { self.epochMonitor.epochId },
                    latencyMs: latencyMs,
                    isTimeout: false,
                    isError: false
                )

                return .success(result)
            } catch let rejection as NodeRejectedTransactionError {
                // The node is fine; the transaction was refused. Healthy response.
                await self.registry.recordResult(
                    endpoint: endpoint,
                    epochId: await MainActor.run { self.epochMonitor.epochId },
                    latencyMs: Date().timeIntervalSince(startTime) * 1000,
                    isTimeout: false,
                    isError: false
                )
                AppLog.log("[NodePool] %@ rejected the transaction: %@", endpoint.logLabel, rejection.message)
                return .failure(KasiaError.networkError(rejection.message))
            } catch {
                let isTimeout = error.localizedDescription.lowercased().contains("timeout")
                await self.registry.recordResult(
                    endpoint: endpoint,
                    epochId: await MainActor.run { self.epochMonitor.epochId },
                    latencyMs: nil,
                    isTimeout: isTimeout,
                    isError: true
                )
                AppLog.log("[NodePool] Hedged request failed on %@: %@", endpoint.logLabel, error.localizedDescription)
                return .failure(error)
            }
        }

        // Each child is (index, outcome); a nil outcome is that index's hedge timer firing. A node
        // starts when its timer fires or, sooner, when a node before it fails: an instant failure
        // used to leave the request waiting 3-6 s for the next timer (audit 2026-12-10 L8).
        let value = await withTaskGroup(of: (Int, Result<T, Error>?).self, returning: Result<T, Error>.self) { group in
            var started = Set<Int>()
            var finished = 0
            func start(_ index: Int) {
                guard index < selectedEndpoints.count, started.insert(index).inserted else { return }
                let endpoint = selectedEndpoints[index]
                group.addTask { (index, await attempt(endpoint)) }
            }

            for (index, endpoint) in selectedEndpoints.enumerated() {
                // Connected endpoints get no delay, unconnected get longer delays
                let isConnected = connectedKeys.contains(endpoint.key)
                let delay: UInt64
                if isConnected {
                    delay = index == 0 ? 0 : hedgeDelay * UInt64(index)
                } else {
                    // Unconnected endpoints get extra delay since connection takes time
                    delay = hedgeDelay * UInt64(index + 1)
                }
                if delay == 0 {
                    start(index)
                } else {
                    group.addTask {
                        try? await Task.sleep(nanoseconds: delay)
                        return (index, nil)
                    }
                }
            }

            // Every node can reject a genuinely invalid transaction (bad fee, bad signature,
            // mass over the limit) just as consistently as they'd all fail to connect - losing
            // that real per-node error behind a generic "All hedged requests failed" made both
            // cases look identical and impossible to tell apart from the error alone. Surface
            // whichever real error came back last instead.
            var lastError: Error = KasiaError.networkError(NodePoolService.noAnswerMessage)
            while let event = await group.next() {
                let index = event.0
                guard let outcome = event.1 else {
                    // a timer fired: its node starts, unless a failure started it already
                    if !Task.isCancelled { start(index) }
                    continue
                }
                finished += 1
                switch outcome {
                case .success(let value):
                    group.cancelAll()
                    return .success(value)
                case .failure(let error):
                    lastError = error
                    // the next node not yet started goes now
                    if !Task.isCancelled, let next = (0..<selectedEndpoints.count).first(where: { !started.contains($0) }) {
                        start(next)
                    }
                }
                // every node tried and failed: no need to wait out the remaining timers
                if started.count == selectedEndpoints.count, finished == started.count {
                    group.cancelAll()
                    break
                }
            }

            return .failure(lastError)
        }

        await updatePoolStatsAfterRequest()
        switch value {
        case .success(let result):
            return result
        case .failure(let error):
            throw error
        }
    }

    // MARK: - Pool Stats

    /// After a request: the stats at most every 5 s, as `allNodeRecords` does, with one update
    /// at the end of a burst so the last answer still counts (audit 2026-12-10 L8). Every request
    /// used to work them all out again.
    private func updatePoolStatsAfterRequest() async {
        let since = Date().timeIntervalSince(lastStatsUpdateAt)
        if since >= Self.requestStatsInterval {
            await updatePoolStats()
            return
        }
        guard trailingStatsUpdateTask == nil else { return }
        let wait = Self.requestStatsInterval - since
        trailingStatsUpdateTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.trailingStatsUpdateTask = nil
            guard self.isInitialized else { return }
            await self.updatePoolStats()
        }
    }

    private static let requestStatsInterval: TimeInterval = 5
    private var trailingStatsUpdateTask: Task<Void, Never>?

    private func updatePoolStats() async {
        lastStatsUpdateAt = Date()
        let health = await registry.poolHealth()
        let counts = await registry.stateCounts()

        // Detect pool health transition to healthy
        let wasNonHealthy = previousPoolHealth != nil && previousPoolHealth != .healthy
        let isNowHealthy = health == .healthy

        let newActiveNodeCount = counts[.active] ?? 0

        // Update individual state counts
        let newActive = counts[.active] ?? 0
        let newVerified = counts[.verified] ?? 0
        let newProfiled = counts[.profiled] ?? 0
        let newCandidate = counts[.candidate] ?? 0
        let newSuspect = counts[.suspect] ?? 0
        let newQuarantined = counts[.quarantined] ?? 0

        // Update latency from primary connection
        var newLatency: Int?
        if let primary = primaryEndpoint {
            let record = await registry.get(primary)
            if let latency = record?.health.latencyMs.value ?? record?.health.globalLatencyMs.value {
                newLatency = Int(latency)
            }
        }

        // Avoid unnecessary @Published writes to reduce UI re-render churn.
        if poolHealth != health { poolHealth = health }
        if activeNodeCount != newActiveNodeCount { activeNodeCount = newActiveNodeCount }
        if activeCount != newActive { activeCount = newActive }
        if verifiedCount != newVerified { verifiedCount = newVerified }
        if profiledCount != newProfiled { profiledCount = newProfiled }
        if candidateCount != newCandidate { candidateCount = newCandidate }
        if suspectCount != newSuspect { suspectCount = newSuspect }
        if quarantinedCount != newQuarantined { quarantinedCount = newQuarantined }
        if lastPingLatencyMs != newLatency { lastPingLatencyMs = newLatency }

        // Blocked-network heuristic (see nodeNetworkBlockedSuspected's doc comment). Requires
        // 8+ distinct failed nodes, so a single broken pinned node can never trip it, and a
        // sustained zero-success grace window past the last boot/switch/path change, so the
        // deliberate burst of fast failures from parallel boot racing cannot.
        let newBlockedSuspected: Bool
        let sinceAnchor = Date().timeIntervalSince(blockedDetectionAnchor)
        if newActive == 0 && epochMonitor.isOnline && sinceAnchor >= Self.blockedDetectionGracePeriod {
            let snapshot = await registry.connectivitySnapshot(since: blockedDetectionAnchor, window: 10 * 60)
            newBlockedSuspected = snapshot.recentSuccessfulNodes == 0 && snapshot.recentFailedNodes >= 8
            if newBlockedSuspected && !nodeNetworkBlockedSuspected {
                // One diagnosable line per trip: counts plus the distinct endpoints behind them.
                AppLog.log("[NodePool] Blocked-network verdict tripped: %d distinct nodes failed, %d succeeded, 0 active, %.0fs since anchor. Failed: %@",
                      snapshot.recentFailedNodes,
                      snapshot.recentSuccessfulNodes,
                      sinceAnchor,
                      snapshot.failedKeys.sorted().prefix(12).joined(separator: ", "))
            }
        } else {
            newBlockedSuspected = false
        }
        if nodeNetworkBlockedSuspected != newBlockedSuspected {
            nodeNetworkBlockedSuspected = newBlockedSuspected
        }

        // If pool just became healthy, check if we should reconnect to lowest latency node
        if wasNonHealthy && isNowHealthy {
            await reconnectToBestNodeIfNeeded()
        }

        previousPoolHealth = health
        // The public fallback is looked at on its own timer (`startPublicFallbackWatch`), not
        // here: this loop pauses off the Chats tab (audit 2026-11-25 N4).
    }

    /// Looks at the public fallback every 20 s while the app is open, on any tab: the stats loop
    /// it used to ride pauses off the Chats tab, so on Wallet, Profile or the Hub a dead pinned
    /// node never brought a stand-in in (audit 2026-11-25 N4). Each look is a few registry
    /// reads unless something needs doing. Stopped in the background, where nothing is served.
    private func startPublicFallbackWatch() {
        guard isInitialized, !discoveryPauseReasons.contains(.background),
              publicFallbackWatchTask == nil else { return }
        publicFallbackWatchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard !Task.isCancelled, let self else { return }
                await self.evaluatePublicFallback()
            }
        }
    }

    private func stopPublicFallbackWatch() {
        publicFallbackWatchTask?.cancel()
        publicFallbackWatchTask = nil
    }

    // MARK: - Public wss fallback

    /// The default node and Automatic Scan may fall back; a node the user pinned themselves
    /// ("Connected only to this node") may not, nor does a pinned wss node need to. Compared as
    /// endpoints, so "node.kaspium.io" with or without its scheme or port is still the default.
    private static func allowsPublicFallback(pinned address: String) -> Bool {
        let pinned = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if pinned.isEmpty { return true }
        // this network's own default: testnet's counted as a node of the user's own (audit 2026-12-16 N5)
        let standard = AppSettings.defaultNodeAddress(for: AppSettings.activeNetwork)
        guard let key = Endpoint(url: pinned)?.key, let defaultKey = Endpoint(url: standard)?.key else {
            return pinned.lowercased() == standard.lowercased()
        }
        return key.lowercased() == defaultKey.lowercased()
    }

    /// Run with every stats pass. When no gRPC node has answered for 30 s while one was being
    /// tried and the phone is online - gRPC blocked (DPI, a firewall that refuses HTTP/2), or the
    /// pinned node down - up to two public nodes speaking wRPC over `wss://` join the pool
    /// (`PublicNodeResolver`), ranked below every gRPC node. A stand-in that stops answering is
    /// replaced. They leave once gRPC has served for two minutes (`considerHandBack`). Your
    /// addresses are then known to the public node, as they are to the Kaspa REST API the app
    /// already falls back to.
    private func evaluatePublicFallback() async {
        guard isInitialized else { return }
        var standIns = await registry.publicFallbackEndpoints()
        guard publicFallbackAllowed else {
            if !standIns.isEmpty { await dropPublicFallback(reason: "a node of your own is pinned") }
            return
        }
        let now = Date()

        if !standIns.isEmpty {
            // Dead stand-ins go, and new ones are asked for below (on the same cooldown).
            let dead = await registry.removeDeadPublicFallbacks(grace: Self.standInGrace)
            if !dead.isEmpty {
                for endpoint in dead {
                    deadStandInKeys.insert(endpoint.key)
                    await connectionPool.removeConnection(for: endpoint)
                }
                await subscriptionManager?.forgetStandby(amongKeys: Set(dead.map(\.key)))
                AppLog.log("[NodePool] Public wss node(s) stopped answering, replacing: %@",
                           dead.map(\.logLabel).joined(separator: ", "))
                standIns = await registry.publicFallbackEndpoints()
            }
        }
        // A subscription live on a node the registry no longer has is on a stand-in that was
        // dropped (a failover onto a stand-in standby): the hand-back must still run, or it
        // stays there (audit 2026-12-01 M8). Only while subscribed: one that failed there moves
        // on by itself, and the search for new stand-ins below must not wait on it.
        var standInKeys = Set(standIns.map(\.key))
        if let manager = subscriptionManager, manager.state == .subscribed,
           let primary = manager.primaryEndpoint, await registry.get(primary) == nil {
            standInKeys.insert(primary.key)
        }
        if !standInKeys.isEmpty {
            await considerHandBack(standIns: standInKeys, now: now)
            return
        }
        if usingPublicFallback {
            // Nothing stands in now: every stand-in died, or the registry was replaced (a
            // network switch).
            publicFallbackSince = nil
            usingPublicFallback = false
            handBackSince = nil
            grpcSteadySince = nil
            handBackUnproven = false
        }

        guard publicFallbackTask == nil, epochMonitor.isOnline,
              now.timeIntervalSince(publicFallbackAnchor) >= 20 else { return }
        let grpc = await registry.grpcConnectivity(window: 60)
        if let last = grpc.lastSuccess, now.timeIntervalSince(last) < 30 { return }
        guard grpc.recentFailures > 0 else { return }
        if let last = lastPublicFallbackAttempt, now.timeIntervalSince(last) < publicFallbackCooldown { return }
        lastPublicFallbackAttempt = now

        let network = networkType
        let avoiding = deadStandInKeys
        AppLog.log("[NodePool] No gRPC node has answered for 30s - asking for public wss nodes")
        publicFallbackTask = Task { [weak self] in
            let found = await PublicNodeResolver.resolve(network: network, count: 2, avoiding: avoiding)
            await self?.adoptPublicFallback(found, network: network)
        }
    }

    /// Stand-ins are in the pool. Once gRPC has answered steadily for `handBackAfter` the
    /// subscription moves back to it (stand-ins rank far below it), and once it has served there
    /// for `handBackAfter` too the stand-ins go. With nothing subscribed (signed out), gRPC
    /// answering for that long is enough.
    ///
    /// Steadily: an answer within the last 45 s at every look for two minutes. One answer used
    /// to be enough, so under partial DPI the subscription could flap between a stand-in and
    /// gRPC every minute (audit 2026-11-25 N5). A hand-back that doesn't hold (the
    /// subscription is back on a stand-in, or failed) doubles the wait before the next.
    private func considerHandBack(standIns: Set<String>, now: Date) async {
        // The keepalive is on a stand-in now and the profiler may be paused (off the Chats tab)
        // or never probes this node (a pinned one), so nothing else would show gRPC answering
        // again: every 30 s ask the pinned node, or under Automatic Scan the gRPC node that
        // answered last.
        if now.timeIntervalSince(lastPinnedProbeOnFallback ?? .distantPast) >= 30 {
            lastPinnedProbeOnFallback = now
            let records = await registry.allRecords().filter { $0.origin != .publicFallback }
            let probe: Endpoint?
            if let pinned = records.first(where: { $0.origin == .userAdded }) {
                probe = pinned.endpoint
            } else {
                probe = records
                    .filter { $0.health.lastSuccessAt != nil }
                    .max { ($0.health.lastSuccessAt ?? .distantPast) < ($1.health.lastSuccessAt ?? .distantPast) }?
                    .endpoint
            }
            if let probe { await profiler?.profileEndpoint(probe) }
        }

        let grpc = await registry.grpcConnectivity(window: 60)
        let grpcAnswers = grpc.lastSuccess.map {
            now.timeIntervalSince($0) < 45 && $0 > (publicFallbackSince ?? .distantPast)
        } ?? false
        if grpcAnswers {
            if grpcSteadySince == nil { grpcSteadySince = now }
        } else {
            grpcSteadySince = nil
        }
        let grpcSteady = grpcSteadySince.map { now.timeIntervalSince($0) >= Self.handBackAfter } ?? false

        let healthy: Bool
        if let manager = subscriptionManager, manager.state != .disconnected {
            let primaryIsStandIn = manager.primaryEndpoint.map { standIns.contains($0.key) } ?? true
            if handBackUnproven, primaryIsStandIn || manager.state == .failed {
                // The last hand-back didn't hold: wait twice as long before the next.
                handBackUnproven = false
                handBackBackoff = min(30 * 60, handBackBackoff * 2)
                AppLog.log("[NodePool] The subscription didn't stay on gRPC - next hand-back in %.0fs at the earliest",
                           handBackBackoff)
            }
            if grpcSteady, primaryIsStandIn || manager.state != .subscribed,
               now.timeIntervalSince(lastHandBackAttempt ?? .distantPast) >= handBackBackoff {
                lastHandBackAttempt = now
                handBackUnproven = true
                AppLog.log("[NodePool] gRPC has answered for two minutes - moving the subscription back to gRPC")
                await manager.reconnectToBestNodeIfNeeded()
            }
            let onGrpc = manager.primaryEndpoint.map { !standIns.contains($0.key) } ?? false
            let fresh = manager.lastHealthyAt.map { now.timeIntervalSince($0) < manager.healthyWindow } ?? false
            healthy = manager.state == .subscribed && onGrpc && fresh
        } else {
            healthy = grpcSteady
        }

        if healthy {
            if handBackSince == nil { handBackSince = now }
        } else {
            handBackSince = nil
        }
        if let since = handBackSince, now.timeIntervalSince(since) >= Self.handBackAfter {
            await dropPublicFallback(reason: "gRPC has served for two minutes", reconnect: false)
        }
    }

    private func adoptPublicFallback(_ endpoints: [Endpoint], network: NetworkType) async {
        // Called off by `dropPublicFallback` (which also cleared the task) while the resolvers
        // were asked.
        guard !Task.isCancelled else { return }
        defer { publicFallbackTask = nil }
        // Answered while the resolvers were asked, or the network was switched meanwhile.
        guard network == networkType, publicFallbackAllowed else { return }
        let grpc = await registry.grpcConnectivity(window: 60)
        if let last = grpc.lastSuccess, Date().timeIntervalSince(last) < 30 { return }

        var added: [Endpoint] = []
        for endpoint in endpoints {
            if await registry.addPublicFallback(endpoint) { added.append(endpoint) }
        }
        guard !added.isEmpty else {
            // Nothing new: the next walk waits longer.
            publicFallbackCooldown = min(15 * 60, publicFallbackCooldown * 2)
            AppLog.log("[NodePool] No new public wss node found - next try in %.0fs", publicFallbackCooldown)
            return
        }
        publicFallbackCooldown = 60
        if !usingPublicFallback { publicFallbackSince = Date() }
        usingPublicFallback = true
        handBackSince = nil
        AppLog.log("[NodePool] Using public wss node(s) while gRPC is unreachable: %@",
                   added.map(\.logLabel).joined(separator: ", "))
        // Twice each, as for a pinned node: two answers in a row promote it out of candidate.
        for endpoint in added {
            await profiler?.profileEndpoint(endpoint)
            await profiler?.profileEndpoint(endpoint)
        }
        await registry.rebalanceActivePool()

        // What arrived while nothing was subscribed is caught up, as after any re-subscribe:
        // `reconnectToBestNodeIfNeeded` posts `.rpcSubscriptionsRestored` itself when it brings
        // the subscription back.
        await subscriptionManager?.reconnectToBestNodeIfNeeded()
    }

    private func dropPublicFallback(reason: String, reconnect: Bool = true) async {
        publicFallbackTask?.cancel()
        publicFallbackTask = nil
        let gone = await registry.removePublicFallbacks()
        let wasUsing = usingPublicFallback
        publicFallbackSince = nil
        usingPublicFallback = false
        handBackSince = nil
        grpcSteadySince = nil
        handBackBackoff = 60
        handBackUnproven = false
        publicFallbackCooldown = 60
        deadStandInKeys = []
        for endpoint in gone { await connectionPool.removeConnection(for: endpoint) }
        // A stand-in left as the subscription's standby goes too, or the next failover lands on
        // a node that's gone (audit 2026-12-01 M8).
        await subscriptionManager?.forgetStandby(amongKeys: Set(gone.map(\.key)))
        guard !gone.isEmpty || wasUsing else { return }
        AppLog.log("[NodePool] Public wss nodes dropped (%@)", reason)
        if reconnect { await subscriptionManager?.reconnectToBestNodeIfNeeded() }
    }

    /// Restart the blocked-network detector: clear the flag and move the accounting anchor so
    /// only failures from here on can build a new verdict, after a fresh grace window. Called
    /// on boot, pin/unpin switches, discovery restarts, and network epoch changes.
    private func resetBlockedNetworkDetection(reason: String) async {
        blockedDetectionAnchor = Date()
        publicFallbackAnchor = Date()
        if nodeNetworkBlockedSuspected {
            AppLog.log("[NodePool] Blocked-network verdict cleared (%@)", reason)
            nodeNetworkBlockedSuspected = false
        }
    }

    /// Reconnect to best node when pool becomes healthy
    private func reconnectToBestNodeIfNeeded() async {
        guard let subManager = subscriptionManager else { return }

        AppLog.log("[NodePool] Pool became healthy - checking if reconnect needed")
        await subManager.reconnectToBestNodeIfNeeded()
    }

    /// Handle detection of a significantly better node (70% lower latency for 2 consecutive probes)
    private func handleBetterNodeDetected(_ betterEndpoint: Endpoint) async {
        guard let subManager = subscriptionManager else { return }

        AppLog.log("[NodePool] Better node detected: %@ - triggering reconnect", betterEndpoint.logLabel)
        await subManager.reconnectToEndpoint(betterEndpoint)
    }

    /// Start periodic stats update task. Every 30 s: every request already works the stats out
    /// again, and Connection Status, the one screen that shows them live, asks every 2 s
    /// (`allNodeRecords`), which refreshes them at most every 5 s while it shows.
    private func startPeriodicStatsUpdate() {
        statsUpdateTask?.cancel()
        statsUpdateTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)

                if !Task.isCancelled {
                    await updatePoolStats()
                }
            }
        }
    }

    // MARK: - Pool Refresh

    /// Refresh the pool (probe all nodes and discover new ones)
    func refreshPool() async {
        guard !isRefreshing else { return }

        isRefreshing = true
        AppLog.log("[NodePool] Starting pool refresh")

        await profiler?.forceProbeAll()
        await profiler?.forceDiscovery()
        await updatePoolStats()

        isRefreshing = false
        AppLog.log("[NodePool] Pool refresh complete")
    }

    /// Reconnect any currently-tracked connection that's dead right now - cheap, non-disruptive
    /// alternative to `refreshPool()`/`clearConnectionPool()` meant to be called every time the app
    /// returns to the foreground (see `KaChatApp.handleScenePhaseChange`), since a batch of
    /// connections can die silently while backgrounded/asleep and otherwise only get reconnected
    /// lazily, one at a time, whenever something happens to pick that exact endpoint for a request.
    func reconnectStaleConnections() async {
        // Back from the background, the last gRPC answer is old because the app was asleep, not
        // because gRPC is blocked: a fresh grace window, or the fallback would start at once.
        publicFallbackAnchor = Date()
        await connectionPool.reconnectDisconnected()
        // Reconnecting the primary stream does NOT bring the node-side utxosChanged
        // subscription back with it - re-arm it now if the primary was re-established,
        // instead of waiting for the subscription manager's next health tick.
        await subscriptionManager?.verifyPrimarySubscription()
    }

    /// Clear discovered nodes and restart pool discovery/connection.
    func clearConnectionPool() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        AppLog.log("[NodePool] Clearing connection pool")
        await resetBlockedNetworkDetection(reason: "connection pool cleared")

        // Stop active subscription and connections.
        subscriptionManager?.unsubscribe()
        await connectionPool.disconnectAll()

        // Clear discovered nodes and reset remaining records.
        await registry.clearDiscoveredNodes(resetRemaining: true)
        await updatePoolStats()

        // Restart profiler and quick boot discovery. While discovery is paused (another tab, a
        // website, the background) only the one-shot boot runs, so the pool has nodes again; the
        // loops, and the boot's background expansion, stay off until the pause lifts. Later
        // pauses return early once paused, so nothing else would stop them (audit 2026-12-10 M6).
        await profiler?.stop()
        if !isDiscoveryPaused {
            await profiler?.start(network: networkType)
        }
        await profiler?.quickBoot()
        if isDiscoveryPaused {
            await profiler?.stop()
        }
        await updatePoolStats()

        isRefreshing = false
        AppLog.log("[NodePool] Connection pool cleared and restarted")
    }

    // MARK: - Connection (Compatibility)

    /// Connect to the network (initializes pool if needed)
    func connect(network: NetworkType, requireUtxoIndex: Bool = true) async throws {
        if !isInitialized {
            await initialize(network: network)
        } else if network != networkType {
            // Network changed, reinitialize
            await shutdown()
            await initialize(network: network)
        }

        // Check if we already have active nodes (from cache or quickBoot)
        await updatePoolStats()
        if activeCount > 0 {
            AppLog.log("[NodePool] Connect: already have %d active nodes", activeCount)
            return
        }

        // Wait for pool to get at least one active node (up to 10 seconds)
        // This only happens on first launch with no cached nodes
        AppLog.log("[NodePool] Connect: no active nodes yet, waiting...")
        for _ in 0..<10 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await updatePoolStats()
            if activeCount > 0 {
                AppLog.log("[NodePool] Connect: found %d active nodes", activeCount)
                break
            }
        }

        if activeCount == 0 {
            throw KasiaError.networkError("No active nodes available")
        }
    }

    /// Disconnect (for compatibility)
    func disconnect() {
        subscriptionManager?.unsubscribe()
    }

    // MARK: - Migration

    private func migrateFromOldFormat() async {
        // Check if we have old format data to migrate
        let settings = AppSettings.load()
        guard !settings.grpcEndpointPool.isEmpty else { return }

        // Convert old GrpcEndpoint to NodeRecord
        await registry.migrateFromOldFormat(settings.grpcEndpointPool)

        AppLog.log("[NodePool] Migrated %d endpoints from old format", settings.grpcEndpointPool.count)
    }

    // MARK: - UI/Debug Support

    /// Get all node records for UI display. Connection Status asks every 2 s while it shows; the
    /// pool stats are refreshed with it, at most every 5 s (the stats loop itself runs every 30 s).
    func allNodeRecords() async -> [NodeRecord] {
        if isInitialized, Date().timeIntervalSince(lastStatsUpdateAt) >= 5 {
            await updatePoolStats()
        }
        return await registry.allRecords()
    }

    /// Get node counts by state
    func nodeStateCounts() async -> [NodeState: Int] {
        await registry.stateCounts()
    }
}

// MARK: - Compatibility Layer

extension NodePoolService {
    /// Check if connected (for compatibility with old KaspaRPCClient API)
    var isConnected: Bool {
        poolHealth != .failed && activeNodeCount > 0
    }

    /// Current URL (for compatibility)
    var connectedNodeURL: String? {
        primaryEndpoint?.url
    }

    /// Active protocol string (for UI)
    var activeProtocol: String {
        guard let endpoint = primaryEndpoint, endpoint.isWebSocket else { return "gRPC" }
        return endpoint.secure ? "wss" : "ws"
    }

    /// Active transport security description (for UI)
    var activeProtocolSecurity: String {
        primaryEndpoint?.secure == true ? "secure" : "plaintext"
    }

    /// Total node count
    var totalNodeCount: Int {
        activeCount + verifiedCount + profiledCount + candidateCount + suspectCount + quarantinedCount
    }

    /// Pin the pool to exactly one node (Kaspium-style fixed-node mode), or clear the pin
    /// and resume normal discovery when `address` is empty/blank.
    func setTrustedNodeAddress(_ address: String?) async {
        let trimmed = address?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        noteUnusablePin(trimmed, parsed: trimmed.isEmpty ? nil : Endpoint(url: trimmed))
        var staleEndpoint: Endpoint?
        // The new choice starts on its own nodes; a public stand-in comes back only if needed.
        publicFallbackAllowed = Self.allowsPublicFallback(pinned: trimmed)
        await dropPublicFallback(reason: "node selection changed", reconnect: false)
        // Switching modes intentionally races/burns candidates - never let that burst, or
        // failures from the previous mode, feed a blocked-network verdict.
        await resetBlockedNetworkDetection(reason: "node selection changed")
        if trimmed.isEmpty {
            staleEndpoint = await registry.setTrustedNode(nil)
            // Automatic Scan probes and discovers again.
            await profiler?.applyTrustedMode()
            await updatePoolStats()
            // Instant switch to Automatic Scan: setTrustedNode(nil) just restored the pre-pin
            // pool (if any) - dial the best-known nodes RIGHT NOW, racing several in parallel
            // (bootstrapProbe's happy-eyeballs + double-probe promotes the first responder to
            // .active immediately), while normal discovery keeps profiling in the background.
            // The old forceProbeAll() here was a no-op: pinning wipes the registry, so after
            // unpinning it probed an empty pool and, with no DNS re-resolution scheduled
            // anywhere, the app stayed nodeless until the next cold launch.
            let known = await registry.allRecords()
            if known.isEmpty {
                // Pinned since first launch (or stash lost): full quickBoot resolves DNS seeds
                // (with bundled bootstrap fallback) and races the resolved IPs in parallel.
                await profiler?.quickBoot()
            } else {
                let dialFirst = known
                    .sorted { lhs, rhs in
                        if (lhs.state == .active) != (rhs.state == .active) {
                            return lhs.state == .active
                        }
                        return lhs.rankingLatencyMs < rhs.rankingLatencyMs
                    }
                    .prefix(6)
                    .map(\.endpoint)
                await profiler?.bootstrapProbe(Array(dialFirst))

                // A stash from the era when pinning wiped the registry can be tiny or entirely
                // stale - if racing it produced no active node, fall through to the full
                // quickBoot (persisted -> DNS seeds + bundled bootstrap IPs) instead of leaving
                // the user to wait for the background loops.
                if (await registry.stateCounts()[.active] ?? 0) == 0 {
                    AppLog.log("[NodePool] Restored known-good nodes all failed - falling back to quickBoot")
                    await profiler?.quickBoot()
                }
            }
            await updatePoolStats()
        } else if let endpoint = Endpoint(url: trimmed) {
            staleEndpoint = await registry.setTrustedNode(endpoint)
            // Pinned: no probing or discovery (see NodeProfiler.start).
            await profiler?.applyTrustedMode()
            await updatePoolStats()
            // Probe directly rather than forceProbeAll()/selectNodesForProbing() - that
            // path gates a freshly-added node on a several-minute cold-start interval meant
            // to throttle probing across a large discovery pool, which would leave this
            // one just-pinned node stuck in .candidate. Twice, so it clears the
            // two-consecutive-success bar rebalanceActivePool() requires before promoting
            // anything out of .candidate.
            await profiler?.profileEndpoint(endpoint)
            await profiler?.profileEndpoint(endpoint)
            await registry.rebalanceActivePool()
            await updatePoolStats()
        }

        // A GRPCStreamConnection has no idea it's no longer trusted/relevant and will otherwise
        // keep reconnecting to it forever in the background, completely independently of
        // whatever we do next - this is what was causing a node to keep seeing repeated
        // connection attempts (and "resource exhausted" rejections) minutes after being
        // cleared/switched away from in Settings.
        if let staleEndpoint {
            await connectionPool.removeConnection(for: staleEndpoint)
        }

        // A subscription already open on a now-unpinned node won't notice on its own - its
        // health ping would keep succeeding against a perfectly reachable node that just
        // isn't the trusted one anymore, so force it to re-evaluate against the pinned registry.
        await subscriptionManager?.reconnectToBestNodeIfNeeded()
    }
}

// MARK: - REST Fallback (UTXO reads)

/// The Kaspa REST API's UTXO read, kept off the main actor (audit 2026-12-10 M15).
private enum RestUtxoReader {
    /// Response shape of the Kaspa REST API's `GET /addresses/{address}/utxos`
    /// (kaspa-rest-server; amounts and DAA scores are decimal strings).
    struct Entry: Decodable {
        struct RestOutpoint: Decodable {
            let transactionId: String
            let index: UInt32
        }
        struct RestScriptPublicKey: Decodable {
            let scriptPublicKey: String
        }
        struct RestEntry: Decodable {
            let amount: String
            let scriptPublicKey: RestScriptPublicKey
            let blockDaaScore: String
            let isCoinbase: Bool?
        }
        let address: String
        let outpoint: RestOutpoint
        let utxoEntry: RestEntry
    }

    static let maxConcurrent = 4
    /// Addresses per `POST /addresses/utxos` (audit 2026-12-10-2 L10).
    static let batchSize = 100

    /// REST APIs that don't serve the batch read (404 / 405 / 501) or answered it in another shape: read one address at a
    /// time there (audit 2026-12-10-3 R5, 2026-12-10-4 L1).
    private final class BatchSupport: @unchecked Sendable {
        private let lock = NSLock()
        private var unsupported: Set<String> = []
        func isUnsupported(_ base: String) -> Bool { lock.lock(); defer { lock.unlock() }; return unsupported.contains(base) }
        func markUnsupported(_ base: String) { lock.lock(); unsupported.insert(base); lock.unlock() }
    }
    private static let batchSupport = BatchSupport()

    /// kaspa-rest-server's `POST /addresses/utxos`, 100 addresses a request, instead of one GET per
    /// address. Per-address GETs where the batch read isn't served (404 / 405 / 501, remembered for this
    /// API), and for one chunk only when its batch answer is a 2xx that doesn't decode or another 4xx but
    /// 429 (audit 2026-12-10-5 L7). Coins come back in address order, and any failed read fails the whole
    /// read, as before (audit 2026-12-10-2 L10).
    static func read(_ addresses: [String], baseURL: String) async throws -> [UTXO] {
        guard !addresses.isEmpty else { return [] }
        let chunks = stride(from: 0, to: addresses.count, by: batchSize).map {
            Array(addresses[$0..<min($0 + batchSize, addresses.count)])
        }
        var perChunk = [[UTXO]](repeating: [], count: chunks.count)
        try await withThrowingTaskGroup(of: (Int, [UTXO]).self) { group in
            var next = 0
            while next < min(maxConcurrent, chunks.count) {
                let index = next
                let chunk = chunks[index]
                group.addTask { (index, try await Self.readChunk(chunk, baseURL: baseURL)) }
                next += 1
            }
            while let result = try await group.next() {
                perChunk[result.0] = result.1
                if next < chunks.count {
                    let index = next
                    let chunk = chunks[index]
                    group.addTask { (index, try await Self.readChunk(chunk, baseURL: baseURL)) }
                    next += 1
                }
            }
        }
        return try perChunk.flatMap { $0 }.checkedFromNetwork()
    }

    private static func readChunk(_ addresses: [String], baseURL: String) async throws -> [UTXO] {
        if !batchSupport.isUnsupported(baseURL), let utxos = try await readBatch(addresses, baseURL: baseURL) {
            return utxos
        }
        return try await readEach(addresses, baseURL: baseURL)
    }

    /// Nil when this chunk should be read one address at a time (a 4xx but 429, or an answer that doesn't decode).
    private static func readBatch(_ addresses: [String], baseURL: String) async throws -> [UTXO]? {
        guard var components = URLComponents(string: baseURL) else {
            throw KasiaError.networkError("Invalid Kaspa REST API URL")
        }
        components.path += "/addresses/utxos"
        guard let url = components.url else {
            throw KasiaError.networkError("Invalid Kaspa REST API URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["addresses": addresses])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw KasiaError.networkError("Kaspa REST API returned an error for UTXO lookup")
        }
        // 404 / 405 / 501: this API has no batch read, so per-address reads there from now on. Any other 4xx but 429
        // falls back for this chunk only, so one odd answer doesn't end batching for the run (audit 2026-12-10-4 L1;
        // audit 2026-12-10-3 R5 had every refusal fail the whole fallback).
        if [404, 405, 501].contains(http.statusCode) {
            batchSupport.markUnsupported(baseURL)
            return nil
        }
        if (400...499).contains(http.statusCode), http.statusCode != 429 {
            return nil
        }
        guard (200...299).contains(http.statusCode) else {
            throw KasiaError.networkError("Kaspa REST API returned an error for UTXO lookup")
        }
        // an answer in another shape: the per-address reads too (R5)
        guard let decoded = try? JSONDecoder().decode([Entry].self, from: data) else {
            batchSupport.markUnsupported(baseURL)
            return nil
        }
        // In the order asked, and only for addresses asked.
        var byAddress: [String: [UTXO]] = [:]
        for entry in decoded {
            guard let utxo = utxo(from: entry) else { continue }
            byAddress[entry.address.lowercased(), default: []].append(utxo)
        }
        var seen = Set<String>()
        return addresses.flatMap { address -> [UTXO] in
            let key = address.lowercased()
            guard seen.insert(key).inserted else { return [] }
            return byAddress[key] ?? []
        }
    }

    /// One GET per address, at most four at once (audit 2026-12-10 M15).
    private static func readEach(_ addresses: [String], baseURL: String) async throws -> [UTXO] {
        var perAddress = [[UTXO]](repeating: [], count: addresses.count)
        try await withThrowingTaskGroup(of: (Int, [UTXO]).self) { group in
            var next = 0
            while next < min(maxConcurrent, addresses.count) {
                let index = next
                let address = addresses[index]
                group.addTask { (index, try await Self.readOne(address, baseURL: baseURL)) }
                next += 1
            }
            while let result = try await group.next() {
                perAddress[result.0] = result.1
                if next < addresses.count {
                    let index = next
                    let address = addresses[index]
                    group.addTask { (index, try await Self.readOne(address, baseURL: baseURL)) }
                    next += 1
                }
            }
        }
        return perAddress.flatMap { $0 }
    }

    private static func utxo(from entry: Entry) -> UTXO? {
        guard let amount = UInt64(entry.utxoEntry.amount) else { return nil }
        let scriptData = Data(hexString: entry.utxoEntry.scriptPublicKey.scriptPublicKey) ?? Data()
        return UTXO(
            address: entry.address,
            outpoint: UTXO.Outpoint(
                transactionId: entry.outpoint.transactionId,
                index: entry.outpoint.index
            ),
            amount: amount,
            scriptPublicKey: scriptData,
            blockDaaScore: UInt64(entry.utxoEntry.blockDaaScore) ?? 0,
            isCoinbase: entry.utxoEntry.isCoinbase ?? false,
            fromRest: true
        )
    }

    static func readOne(_ address: String, baseURL: String) async throws -> [UTXO] {
        guard var components = URLComponents(string: baseURL) else {
            throw KasiaError.networkError("Invalid Kaspa REST API URL")
        }
        components.path += "/addresses/\(address)/utxos"
        guard let url = components.url else {
            throw KasiaError.networkError("Invalid Kaspa REST API URL")
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw KasiaError.networkError("Kaspa REST API returned an error for UTXO lookup")
        }

        let decoded = try JSONDecoder().decode([Entry].self, from: data)
        return decoded.compactMap(utxo(from:))
    }
}
