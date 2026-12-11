import Foundation
import GRPC
import NIO
import SwiftProtobuf

// MARK: - Request Type for Matching

/// Enumeration of request types we send to Kaspa nodes
enum KaspaRequestType: Hashable {
    case getInfo
    case getUtxosByAddresses
    case submitTransaction
    case notifyUtxosChanged
    case notifyBlockAdded
    case getPeerAddresses
    case getConnectedPeerInfo
    case getBlockDagInfo
    case getCurrentNetwork
    case getMempoolEntry
    case getFeeEstimate
}

// MARK: - Pending Request

/// A pending request waiting for response
struct PendingRequest {
    let id: UInt64
    let type: KaspaRequestType
    /// Nil once the caller has been resumed by cancellation (`abandonRequest`). The request
    /// itself stays registered until its response or timeout, so the FIFO-by-type matching in
    /// `handleResponse` is undisturbed; only the waiting caller is gone.
    var continuation: CheckedContinuation<Protowire_KaspadMessage, Error>?
    let sentAt: Date
    let timeout: TimeInterval
    var timeoutTask: Task<Void, Never>
    /// The caller has had its timeout; the entry stays for `lateResponseGrace` to absorb the
    /// node's late answer (see `handleTimeout`).
    var timedOut = false
    /// The connection it was sent on: once that stream is gone no late answer can come.
    var generation = 0
}

// MARK: - Connection State

/// Connection state machine
enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case reconnecting
}

// MARK: - Circuit Breaker

/// Circuit breaker for fast-failing when connection is known bad
struct CircuitBreaker {
    enum State { case closed, open, halfOpen }

    private(set) var state: State = .closed
    private(set) var failureCount: Int = 0
    private(set) var lastFailure: Date?
    private let threshold: Int
    private let resetTimeout: TimeInterval

    init(threshold: Int = 3, resetTimeout: TimeInterval = 30) {
        self.threshold = threshold
        self.resetTimeout = resetTimeout
    }

    mutating func recordFailure() {
        failureCount += 1
        lastFailure = Date()
        if failureCount >= threshold {
            state = .open
        }
    }

    mutating func recordSuccess() {
        state = .closed
        failureCount = 0
        lastFailure = nil
    }

    mutating func checkState() -> Bool {
        switch state {
        case .closed:
            return true
        case .open:
            guard let last = lastFailure else {
                state = .halfOpen
                return true
            }
            if Date().timeIntervalSince(last) > resetTimeout {
                state = .halfOpen
                return true
            }
            return false
        case .halfOpen:
            return true
        }
    }

    mutating func reset() {
        state = .closed
        failureCount = 0
        lastFailure = nil
    }
}

// MARK: - gRPC Stream Connection

/// Actor that manages a single gRPC stream connection to a Kaspa node
/// Handles request/response matching, timeouts, and circuit breaker pattern
/// A block as the scanners need it: only the transactions that carry a payload, and of each
/// only what a KaChat payload scan reads. Built ONCE per block on the stream, in place of the
/// old path that re-serialized the decoded protobuf into bytes and had every scanner decode
/// the whole block again - three protobuf passes per block, ten blocks a second, for as long
/// as any group or room wanted the stream. The single biggest CPU cost in the app.
struct ScannedBlock: Sendable {
    struct Transaction: Sendable {
        let txId: String
        let blockTime: Int64
        /// Hex, as the node sends it.
        let payloadHex: String
        /// Hex of the first output's script public key - the address a payload with no sender
        /// field claims (group control). Only trustworthy once input 0 is shown to
        /// spend from that same address (XP-012).
        let firstOutputScriptHex: String
        /// Input 0's previous outpoint: the coin that was spent, whose address is the real sender.
        let firstInputTxId: String
        let firstInputIndex: UInt32
    }
    let transactions: [Transaction]
    /// The Explorer's summary of the block: only while the Explorer shows (`ExplorerBlockDetail.wanted`).
    let explorer: ExplorerBlockDetail?

    init(_ notification: Protowire_BlockAddedNotificationMessage) {
        explorer = ExplorerBlockDetail.wanted ? ExplorerBlockDetail(notification.block) : nil
        var kept: [Transaction] = []
        for tx in notification.block.transactions where !tx.payload.isEmpty {
            let txId = tx.verboseData.transactionID
            guard !txId.isEmpty else { continue }
            let input = tx.inputs.first?.previousOutpoint
            kept.append(Transaction(
                txId: txId,
                // From a node found through peer gossip: clamp, never trap on a value past Int64. Some nodes send no
                // time on a block's transactions: the block's own time then, never 0 (a room message dated 1969, 2026-12-11).
                blockTime: tx.verboseData.blockTime > 0 ? Int64(clamping: tx.verboseData.blockTime) : notification.block.header.timestamp,
                payloadHex: tx.payload,
                firstOutputScriptHex: tx.outputs.first?.scriptPublicKey.scriptPublicKey ?? "",
                firstInputTxId: input?.transactionID ?? "",
                firstInputIndex: input?.index ?? 0
            ))
            // Remembered so a later payload that spends this one's change (a poster's next post)
            // can be attributed without a lookup.
            RecentOutputScripts.shared.record(txId: txId, scripts: tx.outputs.map { $0.scriptPublicKey.scriptPublicKey })
        }
        transactions = kept
    }
}

/// A new block as the Explorer lists it (owner, 2026-11-25: the Explorer's live blocks come from K's
/// own node, kaspa.stream's API has no live feed). Built on the stream only while the Explorer is
/// on screen, so the chats' block scanners pay nothing for it.
struct ExplorerBlockDetail: Sendable {
    struct Output: Sendable {
        let address: String
        let amount: UInt64
        let covenantId: String
    }
    struct Transaction: Sendable {
        let id: String
        let subnetwork: String
        let payloadHex: String
        let inputCount: Int
        /// Only the ones long enough to show a contract of K's (`CovenantReader`).
        let covenantScripts: [String]
        let outputs: [Output]
        let mass: UInt64
    }
    let hash: String
    let blueScore: UInt64
    let daaScore: UInt64
    /// Milliseconds.
    let timestamp: Int64
    let isChainBlock: Bool
    let difficulty: Double
    let parents: [String]
    let children: [String]
    let mergeSetBlues: Int
    let mergeSetReds: Int
    let transactionIds: [String]
    let transactions: [Transaction]

    private static let lock = NSLock()
    private static var isWanted = false
    /// Set by the Explorer while it shows.
    static var wanted: Bool {
        get { lock.lock(); defer { lock.unlock() }; return isWanted }
        set { lock.lock(); isWanted = newValue; lock.unlock() }
    }

    init(_ block: Protowire_RpcBlock) {
        let v = block.verboseData
        hash = v.hash.isEmpty ? block.header.hash : v.hash
        blueScore = v.blueScore != 0 ? v.blueScore : block.header.blueScore
        daaScore = block.header.daaScore
        timestamp = block.header.timestamp
        isChainBlock = v.isChainBlock
        difficulty = v.difficulty
        parents = block.header.parents.first?.parentHashes ?? []
        children = v.childrenHashes
        mergeSetBlues = v.mergeSetBluesHashes.count
        mergeSetReds = v.mergeSetRedsHashes.count
        transactionIds = v.transactionIds
        transactions = block.transactions.map { tx in
            Transaction(
                id: tx.verboseData.transactionID,
                subnetwork: tx.subnetworkID,
                payloadHex: tx.payload,
                inputCount: tx.inputs.count,
                covenantScripts: Array(tx.inputs.lazy.map(\.signatureScript).filter(CovenantReader.isLong).prefix(2)),
                outputs: tx.outputs.map {
                    Output(address: $0.verboseData.scriptPublicKeyAddress, amount: $0.amount,
                           covenantId: $0.hasCovenant ? $0.covenant.covenantID : "")
                },
                mass: tx.verboseData.computeMass
            )
        }
    }
}

/// The output scripts of recent payload transactions, by outpoint, so the sender of a public
/// chat post that spends one (input 0) is known without asking the REST API (XP-012). Bounded:
/// the oldest are forgotten first.
final class RecentOutputScripts: @unchecked Sendable {
    static let shared = RecentOutputScripts()
    private let lock = NSLock()
    private var scripts: [String: String] = [:]
    /// Keys oldest first, as a ring: `head` is the oldest once full. Shifting a 20,000-entry array on every block cost
    /// more than the block (audit 2026-12-10-3 L8).
    private var order: [String] = []
    private var head = 0
    private let capacity = 20_000

    func record(txId: String, scripts outputScripts: [String]) {
        lock.lock(); defer { lock.unlock() }
        for (i, script) in outputScripts.enumerated() where !script.isEmpty {
            let key = "\(txId.lowercased()):\(i)"
            if scripts[key] == nil {
                if order.count < capacity {
                    order.append(key)
                } else {
                    // full: the oldest goes and the new key takes its slot
                    scripts[order[head]] = nil
                    order[head] = key
                    head = (head + 1) % capacity
                }
            }
            scripts[key] = script
        }
    }

    func script(txId: String, index: UInt32) -> String? {
        lock.lock(); defer { lock.unlock() }
        return scripts["\(txId.lowercased()):\(index)"]
    }
}

/// Where the scanners register for blocks. Lock-protected rather than actor-isolated so the
/// stream can hand a block over without an actor hop, and the scanners can take it straight
/// to their own serial queues, as they already do.
final class BlockScanRegistry: @unchecked Sendable {
    static let shared = BlockScanRegistry()

    typealias Handler = (ScannedBlock) -> Void
    private let lock = NSLock()
    private var handlers: [UUID: Handler] = [:]

    func add(_ handler: @escaping Handler) -> UUID {
        let id = UUID()
        lock.lock(); handlers[id] = handler; lock.unlock()
        return id
    }

    func remove(_ id: UUID) {
        lock.lock(); handlers.removeValue(forKey: id); lock.unlock()
    }

    /// Whether any scanner listens. With none, a block isn't parsed at all.
    var hasHandlers: Bool {
        lock.lock(); defer { lock.unlock() }
        return !handlers.isEmpty
    }

    fileprivate func dispatch(_ block: ScannedBlock) {
        lock.lock(); let current = Array(handlers.values); lock.unlock()
        for handler in current { handler(block) }
    }
}

actor GRPCStreamConnection {
    // MARK: - Types

    typealias NotificationHandler = (KaspaRPCNotification, Data) -> Void

    // MARK: - Properties

    let endpoint: Endpoint
    /// Shared EventLoopGroup - owned by GRPCConnectionPool, not by this connection
    private let sharedGroup: EventLoopGroup
    private var channel: GRPCChannel?
    private var stream: BidirectionalStreamingCall<Protowire_KaspadMessage, Protowire_KaspadMessage>?
    /// A `ws://` / `wss://` node's socket (wRPC JSON, `WRPCTransport.swift`), in place of `stream`.
    /// Everything else - request matching, timeouts, health, reconnects - is shared.
    private var socket: WRPCSocket?

    /// The stream or socket is up.
    private var hasLiveTransport: Bool { stream != nil || socket != nil }

    /// Closes the WebSocket, if this connection has one.
    private func closeSocket() {
        let old = socket
        socket = nil
        old?.close()
    }

    private var state: ConnectionState = .disconnected
    private var circuitBreaker = CircuitBreaker()

    /// Pending requests keyed by request ID
    private var pendingRequests: [UInt64: PendingRequest] = [:]

    /// Request ID counter
    private var requestIdCounter: UInt64 = 0

    /// Queue of pending requests per type (for response matching)
    private var requestQueues: [KaspaRequestType: [UInt64]] = [:]

    /// Callers waiting for their turn to send a request of a given type, and the types whose
    /// slot has been handed out but not yet entered `requestQueues`. See `awaitTypeSlot`.
    private var typeSlotWaiters: [KaspaRequestType: [CheckedContinuation<Void, Never>]] = [:]
    private var reservedTypes: Set<KaspaRequestType> = []

    /// ONE request per type may be in flight per connection.
    ///
    /// `handleResponse` matches an incoming message to a request by TYPE, taking the oldest
    /// entry in that type's queue - kaspad's KaspadMessage carries only a payload oneof, with
    /// no request id to correlate on, so FIFO-by-type is the only correlation available. That
    /// is correct only while a single request of a type is outstanding: with two concurrent
    /// ones, whichever response arrives first is handed to whichever request was sent first,
    /// so the answers cross. Two balance reads issued together (the chatting address and the
    /// spending address, both `getUtxosByAddresses`) could therefore each receive the other's
    /// UTXOs, which is what made the two balances swap on screen.
    ///
    /// Gating here keeps the existing FIFO matching provably correct instead of guessing at a
    /// correlation the wire format cannot provide. Different types still overlap freely, and
    /// different connections are unaffected, so hedged requests keep racing as before.
    private func awaitTypeSlot(_ type: KaspaRequestType) async {
        // Loops rather than waits once: a resumed waiter has no guarantee the slot is still
        // free by the time it runs, since resuming is a hop and another caller can arrive.
        while requestQueues[type]?.isEmpty == false || reservedTypes.contains(type) {
            await withCheckedContinuation { continuation in
                typeSlotWaiters[type, default: []].append(continuation)
            }
        }
        // Synchronous with the loop's exit (no await between), so the slot cannot be taken
        // in the gap before the request reaches `requestQueues`.
        reservedTypes.insert(type)
    }

    /// Hands the type's slot to the next waiter, if the type is genuinely free again.
    private func releaseTypeSlot(_ type: KaspaRequestType) {
        guard requestQueues[type]?.isEmpty != false, !reservedTypes.contains(type) else { return }
        guard var waiters = typeSlotWaiters[type], !waiters.isEmpty else { return }
        let next = waiters.removeFirst()
        typeSlotWaiters[type] = waiters.isEmpty ? nil : waiters
        next.resume()
    }

    /// Teardown: every waiter must be released or it hangs forever on a dead connection.
    private func releaseAllTypeSlots() {
        reservedTypes.removeAll()
        let waiters = typeSlotWaiters
        typeSlotWaiters.removeAll()
        for (_, list) in waiters {
            for continuation in list { continuation.resume() }
        }
    }

    /// Notification handlers
    private var notificationHandlers: [UUID: NotificationHandler] = [:]
    /// When a block-added last went on to the handlers (`handleResponse`, audit 2026-12-10-2 L10).
    private var lastBlockAddedForwardedUptime: TimeInterval = -.infinity

    /// Latency EWMA (for health tracking)
    private var latencyEwma = EWMA()

    /// Consecutive successes/failures
    private var consecutiveSuccesses: Int = 0
    private var consecutiveFailures: Int = 0

    /// How long a timed-out request keeps its type's slot, waiting for the node's late answer.
    private let lateResponseGrace: TimeInterval = 5

    /// Connection timestamp
    private var connectedAt: Date?

    /// Bumped on every (re)connect attempt and every `disconnect()`, so it also tells a gRPC
    /// callback whether the stream it came from is still the current one. A gRPC stream's
    /// server-side notification subscriptions (notifyUtxosChanged / notifyBlockAdded) die with the stream - they are
    /// NOT carried over when this connection transparently self-reconnects (`scheduleAutoReconnect`,
    /// `GRPCConnectionPool.reconnectDisconnected`). Subscribers record the generation they
    /// subscribed on and compare against this to know the subscription must be re-sent.
    private(set) var connectionGeneration: Int = 0

    /// Last activity timestamp (for idle connection pruning)
    private(set) var lastActivityAt: Date = Date()

    /// Consecutive auto-reconnect attempts since the last successful connect - drives backoff
    /// so a node that's actively rejecting connections (e.g. gRPC RESOURCE_EXHAUSTED, a real
    /// status a smaller/personal node can send under load) gets breathing room instead of being
    /// hammered with a new attempt every ~100ms-1s indefinitely, which risks perpetuating
    /// exactly the resource pressure causing the rejections in the first place.
    private var reconnectAttempts: Int = 0

    /// The sleeping or running self-reconnect, which a deliberate `disconnect()` calls off.
    private var autoReconnectTask: Task<Void, Never>?

    /// The subscription's primary or standby (`GRPCConnectionPool.setPinned`): reconnects for as
    /// long as it takes, and is never pruned or evicted.
    private(set) var isPinned = false

    /// When a caller last sent a request on it. Unlike `lastActivityAt`, a reconnect doesn't
    /// count: a connection only reconnects on its own while someone is still using it.
    private(set) var lastRequestAt: Date?

    /// A request is waiting for its answer: closing now would fail it.
    var hasPendingRequests: Bool { !pendingRequests.isEmpty }

    /// A caller is still waiting for an answer. Unlike `hasPendingRequests`, an entry whose
    /// caller already timed out or was cancelled doesn't count: it only holds its type's slot for
    /// `lateResponseGrace`, and closing fails no one. The live move's "close the old primary if it
    /// refused the stop" asks this, since the stop that timed out is itself such an entry
    /// (audit 2026-12-01-3 R3).
    var hasLiveRequests: Bool { pendingRequests.values.contains { $0.continuation != nil && !$0.timedOut } }

    func setPinned(_ pinned: Bool) {
        isPinned = pinned
    }

    /// The stream ended while its connect was still waiting for the connection to be ready.
    private var streamClosedWhileConnecting = false

    // MARK: - Initialization

    init(endpoint: Endpoint, eventLoopGroup: EventLoopGroup) {
        self.endpoint = endpoint
        self.sharedGroup = eventLoopGroup
    }

    // Note: No deinit cleanup needed - EventLoopGroup is owned by GRPCConnectionPool

    // MARK: - Connection State

    var isConnected: Bool {
        state == .connected
    }

    var isCircuitOpen: Bool {
        !circuitBreaker.checkState()
    }

    // MARK: - Connection Lifecycle

    /// Connection timeout in seconds: TCP, TLS and HTTP/2 setup on a slow cellular link must fit.
    private let connectionTimeout: TimeInterval = 5.0

    /// The connect running now, which a second caller joins.
    private var connectingTask: Task<Void, Error>?

    /// Connect to the endpoint with timeout. A caller arriving while a connect is under way waits
    /// for it: on a warm foreground the reconnect sweep and the UTXO subscription resume hit the
    /// same node together, and the second used to fail with "Connection in progress" - moving
    /// the subscription to a worse node, or into its retry backoff.
    func connect() async throws {
        if state == .connected { return }
        if state == .connecting, let running = connectingTask {
            do {
                try await running.value
            } catch is CancellationError where !Task.isCancelled {
                // the caller who started that connect lost its hedged race, and this one didn't
                try await connect()
            }
            return
        }
        guard state == .disconnected else {
            throw KasiaError.networkError("Connection in progress")
        }

        state = .connecting
        connectionGeneration += 1
        streamClosedWhileConnecting = false
        let generation = connectionGeneration
        let task = Task { try await self.connectWithTimeout(generation: generation) }
        connectingTask = task
        defer { if connectingTask == task { connectingTask = nil } }
        // A hedged request that lost the race is awaited by its group, so it must not sit out
        // the connect timeout here.
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func connectWithTimeout(generation: Int) async throws {
        // Use a task with timeout for the connection
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                // Timeout task
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(self.connectionTimeout * 1_000_000_000))
                    throw KasiaError.networkError("Connection timeout")
                }

                // Actual connection task
                group.addTask {
                    try await self.performConnect(generation: generation)
                }

                // Wait for first to complete (success or timeout)
                try await group.next()
                group.cancelAll()
            }

            // disconnect() ran during the wait and has closed this attempt.
            guard generation == connectionGeneration else {
                throw KasiaError.networkError("Connection closed")
            }
            // Refused before the connect finished (see handleStreamClosed).
            if streamClosedWhileConnecting {
                throw KasiaError.networkError("Stream closed during connect")
            }

            // The breaker and reconnectAttempts are left alone until the node really answers
            // (handleResponse): a connection that opens says nothing about a stream it refuses.
            state = .connected
            connectedAt = Date()
            lastActivityAt = Date()

            // Suppress noisy connection logs

        } catch {
            // disconnect() closed this attempt already; a newer connect may own the channel now.
            guard generation == connectionGeneration else { throw error }

            state = .disconnected
            // A caller walking away (a hedged request that lost) says nothing about the node.
            if !(error is CancellationError) {
                circuitBreaker.recordFailure()
            }
            // Clean up partial connection state (channel only - group is shared)
            stream?.sendEnd(promise: nil)
            stream = nil
            closeSocket()
            // Properly close the channel and wait for completion to prevent leaks. Taken off the
            // property first: a new connect can start during the await.
            let ch = channel
            channel = nil
            if let ch {
                _ = try? await ch.close().get()
            }
            throw error
        }
    }

    /// Internal connection logic (separated for timeout handling)
    private func performConnect(generation: Int) async throws {
        // disconnect() got in before this task started: a socket opened now would be orphaned.
        guard generation == connectionGeneration else {
            throw KasiaError.networkError("Connection closed")
        }

        if endpoint.isWebSocket {
            try await connectWebSocket(generation: generation)
            return
        }

#if DEBUG
        // Debug builds launched with KACHAT_BLOCK_GRPC=1 can't reach any gRPC node, as on a
        // network that blocks it: the public wss fallback then has to carry the app. With
        // KACHAT_BLOCK_GRPC_SECONDS=N gRPC comes back N seconds after launch, so the fallback's
        // hand-back can be watched too.
        if DebugGRPCBlock.isBlocked {
            throw KasiaError.networkError("gRPC blocked (KACHAT_BLOCK_GRPC)")
        }
#endif

        // Use ClientConnection instead of GRPCChannelPool to avoid retain cycle memory leaks
        // GRPCChannelPool.with() creates internal ConnectionManager/ConnectionPool objects
        // that have retain cycles (connectivityDelegate -> CYCLE BACK) and never get released
        var configuration = ClientConnection.Configuration.default(
            target: .hostAndPort(endpoint.host, endpoint.port), eventLoopGroup: sharedGroup
        )
        // 4 MB by default: the coins of an address anyone can send to (the invite pot) could outgrow it, and an answer over
        // the limit drops the whole connection. As wRPC's (audit 2026-12-04, invites).
        configuration.maximumReceiveMessageLength = 32 * 1024 * 1024
        if endpoint.secure {
            // TLS-terminated nodes (e.g. Kaspium's own - see Endpoint.secure's doc comment)
            // reject plaintext HTTP/2 entirely, so a plain .insecure() connection to one of
            // these never completes. Default NIOSSL configuration (.makeClientConfigurationBackedByNIOSSL())
            // validates against the system trust store and uses `host` for SNI/hostname verification.
            configuration.tlsConfiguration = .makeClientConfigurationBackedByNIOSSL()
        }
        let channel = ClientConnection(configuration: configuration)
        self.channel = channel

        // Create RPC client
        let client = Protowire_RPCNIOClient(channel: channel)

        // Messages are handled in arrival order by one consumer, as the wss path does: a Task
        // per message let a later answer or notification overtake an earlier one (audit
        // 2026-12-10 L8). The stream ends when the call does.
        var incomingContinuation: AsyncStream<Protowire_KaspadMessage>.Continuation!
        let incoming = AsyncStream<Protowire_KaspadMessage> { incomingContinuation = $0 }
        let continuation = incomingContinuation!
        Task { [weak self] in
            for await message in incoming {
                guard let self else { return }
                await self.handleResponse(message, generation: generation)
            }
        }

        // Start bidirectional stream with response handler
        let stream = client.messageStream { response in
            continuation.yield(response)
        }
        self.stream = stream

        // Monitor stream status to detect when server closes connection
        stream.status.whenComplete { [weak self] result in
            continuation.finish()
            Task {
                await self?.handleStreamClosed(result: result, generation: generation)
            }
        }

        // ClientConnection connects lazily and starting the call above returns at once, so wait
        // here (under the timeout) for the connection to really be up. A first failure ends the
        // attempt: the caller has other nodes, and grpc-swift's own retries end with the close.
        // Polled every 25 ms for the first 200 ms (a near node is up by then), then every 100 ms:
        // a slow connect no longer wakes 40 times a second (audit 2026-12-10 L8).
        var polls = 0
        while true {
            switch channel.connectivity.state {
            case .ready:
                return
            case .transientFailure, .shutdown:
                throw KasiaError.networkError("Connection failed")
            case .idle, .connecting:
                break
            }
            polls += 1
            try await Task.sleep(nanoseconds: polls <= 8 ? 25_000_000 : 100_000_000)
        }
    }

    /// Opens a WebSocket node's socket. Its frames are decoded off this actor, in order, and come
    /// back through `handleResponse` exactly as a gRPC stream's messages do.
    private func connectWebSocket(generation: Int) async throws {
        guard let url = endpoint.webSocketURL else {
            throw KasiaError.networkError("Invalid node address")
        }
        let socket = WRPCSocket(url: url)
        socket.onClose = { [weak self] error in
            Task { await self?.handleSocketClosed(error: error, generation: generation) }
        }
        self.socket = socket
        try await socket.open()
        guard generation == connectionGeneration, self.socket === socket else {
            socket.close()
            throw KasiaError.networkError("Connection closed")
        }
        Task { [weak self] in
            for await message in socket.incoming {
                guard let self else { return }
                await self.handleResponse(message, generation: generation)
            }
        }
    }

    /// The WebSocket ended (the node closed it, or the network went).
    private func handleSocketClosed(error: Error?, generation: Int) {
        guard generation == connectionGeneration else { return }
        if state == .connecting {
            streamClosedWhileConnecting = true
            return
        }
        guard state == .connected else { return }
        AppLog.log("[GRPCStream] Socket closed on %@: %@", endpoint.logLabel, error?.localizedDescription ?? "closed")
        state = .disconnected
        connectedAt = nil
        closeSocket()
        failRequestsOfClosedTransport()
        scheduleAutoReconnect()
    }

    /// The stream or socket every pending request went out on is gone, so none of them can be
    /// answered: each fails now with "Connection lost" (as `markDisconnected` does) and its type's
    /// slot is freed. Left to time out, they held their slots and counted as node failures
    /// (audit 2026-12-01 L22). A submit failing this way reached the node, so it still takes the
    /// lost-answer path and looks the transaction up (`NodePoolService.hedgedSubmit`).
    private func failRequestsOfClosedTransport() {
        let pending = pendingRequests
        pendingRequests.removeAll()
        requestQueues.removeAll()
        releaseAllTypeSlots()
        for (_, request) in pending {
            request.timeoutTask.cancel()
            request.continuation?.resume(throwing: KasiaError.networkError("Connection lost"))
        }
    }

    /// Handle stream being closed (by server or error)
    private func handleStreamClosed(result: Result<GRPCStatus, Error>, generation: Int) {
        // The close of an older stream says nothing about the one running now.
        guard generation == connectionGeneration else { return }

        // Dead before its connect finished: the connect reports that as a failure.
        if state == .connecting {
            streamClosedWhileConnecting = true
            return
        }

        // Only process if we think we're connected
        guard state == .connected else { return }

        switch result {
        case .success(let status):
            if status.code != .ok {
                AppLog.log("[GRPCStream] Stream closed on %@ with status: %@",
                      endpoint.logLabel, status.code.description)
            }
        case .failure(let error):
            AppLog.log("[GRPCStream] Stream failed on %@: %@",
                  endpoint.logLabel, error.localizedDescription)
        }

        // Marked disconnected; the pending requests are failed below, since no answer can
        // come on a stream that is gone.
        state = .disconnected
        connectedAt = nil
        stream = nil

        // ClientConnection (unlike `stream`, the bidi RPC layered on top of it) is a
        // persistent, self-reconnecting abstraction - grpc-swift keeps retrying to
        // re-establish it in the background on its own until explicitly closed. Overwriting
        // `channel` in performConnect() below without closing this one first would abandon it
        // still retrying forever, completely independently of (and in addition to) the new
        // channel - every stream drop leaked one more of these, which is exactly how a node
        // ends up seeing a growing pile of concurrent connection attempts from us and starts
        // refusing them for exceeding its connection capacity.
        if let ch = channel {
            channel = nil
            Task {
                _ = try? await ch.close().get()
            }
        }

        // No answer, late or not, can come on a stream that is gone: every request on it fails
        // now and frees its slot for the next stream.
        failRequestsOfClosedTransport()

        scheduleAutoReconnect()
    }

    /// Self-heal from an unexpected drop (e.g. the OS killing sockets on sleep/wake, or a brief
    /// network hiccup) instead of passively waiting for the next caller to notice this connection
    /// is dead and reconnect it. Without this, a batch of connections that all die at once (as
    /// happens on wake/foreground) only got reconnected one-by-one, lazily, whenever something
    /// happened to pick that exact endpoint for a request - which could take a while, or never
    /// happen before a hedge round already exhausted its (small) candidate list and failed.
    ///
    /// Only started from `handleStreamClosed` (its own retry aside), which already guards on `state == .connected` at
    /// the time of the unexpected drop - a deliberate `disconnect()` call sets `state` to
    /// `.disconnected` itself first, so `handleStreamClosed`'s guard fails and this never fires
    /// for intentional disconnects (pool teardown, wallet switch, etc).
    private func reconnectAfterLateAnswer() { scheduleAutoReconnect() }

    private func scheduleAutoReconnect() {
        reconnectAttempts += 1
        let attempt = reconnectAttempts
        autoReconnectTask?.cancel()
        autoReconnectTask = Task { [weak self] in
            guard let self else { return }
            // First attempt: small jitter only, in case many connections drop in the same
            // instant (observed: ~20+ sockets aborting within the same second on a network path
            // change), so reconnects don't all slam the network at once. Later attempts: capped
            // exponential backoff (1, 2, 4, 8, 16, 30, 30...s) - a node that's actively rejecting
            // connections (e.g. gRPC RESOURCE_EXHAUSTED) needs breathing room, not a retry every
            // ~100ms-1s forever, which just keeps re-triggering the same rejection.
            let delaySeconds: Double
            if attempt <= 1 {
                delaySeconds = Double.random(in: 0.1...1.0)
            } else {
                let backoff = min(30.0, pow(2.0, Double(attempt - 2)))
                delaySeconds = backoff + Double.random(in: 0...0.3) * backoff
            }
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard !Task.isCancelled, await self.state == .disconnected else { return }
            // Offline, every attempt fails: stop here. Coming back online is a new network epoch,
            // and `NodePoolService` then redials the pool's dead connections at once
            // (`GRPCConnectionPool.reconnectDisconnected`), this one included.
            guard await MainActor.run(body: { NetworkEpochMonitor.shared.isOnline }) else {
                AppLog.log("[GRPCStream] Offline - %@ waits for the network to reconnect", self.endpoint.logLabel)
                return
            }
            // Only the subscription's nodes reconnect without end. Any other connection - a
            // probe's, a node used once - tries a few times while it was in use lately, then
            // stays down until a request needs it (and the pool prunes it).
            guard await self.shouldKeepReconnecting(attempt: attempt) else { return }
            do {
                try await self.connect()
            } catch {
                // connect() can really fail now that it waits for the connection: keep trying
                // on the backoff until the node answers or disconnect() calls this off.
                guard !Task.isCancelled else { return }
                await self.scheduleAutoReconnect()
            }
        }
    }

    private func shouldKeepReconnecting(attempt: Int) -> Bool {
        if isPinned { return true }
        guard attempt <= 3, let lastRequestAt else { return false }
        return Date().timeIntervalSince(lastRequestAt) < 10 * 60
    }

    /// Disconnect from the endpoint
    func disconnect() async {
        // Before the guard: a self-reconnect sleeping out its backoff has state == .disconnected.
        autoReconnectTask?.cancel()
        autoReconnectTask = nil

        guard state != .disconnected else { return }

        // Before the first await, so a stream close landing during it can't look like an
        // unexpected drop and schedule a reconnect. The new generation ends any connect under way.
        state = .disconnected
        connectedAt = nil
        reconnectAttempts = 0
        connectionGeneration += 1

        // Cancel all pending requests
        for (_, pending) in pendingRequests {
            pending.timeoutTask.cancel()
            pending.continuation?.resume(throwing: KasiaError.networkError("Connection closed"))
        }
        pendingRequests.removeAll()
        requestQueues.removeAll()
        releaseAllTypeSlots()

        // Close stream and channel (group is shared, don't shut it down)
        stream?.sendEnd(promise: nil)
        stream = nil
        closeSocket()

        // Properly close the channel and wait for completion to prevent leaks. Taken off the
        // property first: a new connect can start during the await.
        let ch = channel
        channel = nil
        if let ch {
            _ = try? await ch.close().get()
        }

        AppLog.log("[GRPCStream] Disconnected from %@", endpoint.logLabel)
    }

    // MARK: - Request/Response

    /// Send a request and wait for response with timeout
    func sendRequest(
        _ message: Protowire_KaspadMessage,
        type: KaspaRequestType,
        timeout: TimeInterval
    ) async throws -> Protowire_KaspadMessage {
        lastRequestAt = Date()
        // Check connection first
        guard hasLiveTransport, state == .connected else {
            // Only check circuit breaker if not connected
            guard circuitBreaker.checkState() else {
                throw KasiaError.networkError("Circuit breaker open for \(endpoint.key)")
            }
            throw KasiaError.networkError("Not connected to \(endpoint.key)")
        }

        // If we're connected but circuit breaker is open, reset it
        // A live connection is evidence the node is responsive
        if !circuitBreaker.checkState() {
            circuitBreaker.reset()
            AppLog.log("[GRPCStream] Reset circuit breaker for live connection %@", endpoint.logLabel)
        }

        // At most one request of this type in flight - see `awaitTypeSlot`.
        await awaitTypeSlot(type)

        // A caller cancelled while waiting for the slot must not go on to send the request it
        // was cancelled out of. The reservation `awaitTypeSlot` just took is handed back so the
        // next waiter gets through.
        if Task.isCancelled {
            reservedTypes.remove(type)
            releaseTypeSlot(type)
            throw CancellationError()
        }

        // The connection can drop while this caller sat in the slot queue, and may be back on a
        // new stream by now, so the stream is read only here: sending on a dead one would register
        // a request that only its timeout ever cleans up, and its send failure would then take
        // the new stream down. With no stream, fail the same way as a never-connected call.
        let stream = self.stream
        let socket = self.socket
        guard state == .connected, stream != nil || socket != nil else {
            reservedTypes.remove(type)
            releaseTypeSlot(type)
            throw KasiaError.networkError("Not connected to \(endpoint.key)")
        }

        // Generate request ID
        requestIdCounter += 1
        let requestId = requestIdCounter

        let startTime = Date()
        let generation = connectionGeneration

        // Cancellation stops the CALLER waiting; it does not touch the wire. Responses are
        // matched FIFO by type (see `awaitTypeSlot`), so pulling a cancelled request out of its
        // queue would hand the node's eventual reply to the next request of that type. The entry
        // stays registered and its response or timeout cleans it up exactly as before; only the
        // continuation is resumed early, and only once.
        //
        // Without this a hedged request that lost the race sat here until its own timeout, and
        // `sendHedged` awaits its losers, so a payment ACKed by one node in 300ms still spun for
        // the slowest node's full 20s - the failure hedging exists to mask, turned into a
        // worst-case-latency guarantee.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Create timeout task
                let timeoutTask = Task {
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    if !Task.isCancelled {
                        self.handleTimeout(requestId: requestId)
                    }
                }

                // Store pending request
                let pending = PendingRequest(
                    id: requestId,
                    type: type,
                    continuation: continuation,
                    sentAt: startTime,
                    timeout: timeout,
                    timeoutTask: timeoutTask
                )
                pendingRequests[requestId] = pending
                pendingRequests[requestId]?.generation = connectionGeneration

                // Add to type queue, handing the reservation over to the queue entry itself.
                if requestQueues[type] == nil {
                    requestQueues[type] = []
                }
                requestQueues[type]?.append(requestId)
                reservedTypes.remove(type)

                // Send message
                if let stream {
                    let promise = stream.eventLoop.makePromise(of: Void.self)
                    stream.sendMessage(message, promise: promise)

                    promise.futureResult.whenFailure { [weak self] error in
                        Task {
                            await self?.handleSendFailure(requestId: requestId, error: error, generation: generation)
                        }
                    }
                } else if let socket {
                    socket.send(message, type: type) { [weak self] error in
                        guard let error else { return }
                        // A socket that can't take a write is gone: handled as a dead stream.
                        let closed = KasiaError.networkError("Connection closed: \(error.localizedDescription)")
                        Task {
                            await self?.handleSendFailure(requestId: requestId, error: closed, generation: generation)
                        }
                    }
                }

                // The cancellation handler fires immediately when the task was already cancelled
                // as it was installed - before this entry existed for it to find.
                if Task.isCancelled {
                    abandonRequest(requestId: requestId)
                }
            }
        } onCancel: {
            Task { await self.abandonRequest(requestId: requestId) }
        }
    }

    /// Resumes a pending request's caller with `CancellationError`, once, leaving the request
    /// registered so its eventual response or timeout still runs the normal cleanup.
    private func abandonRequest(requestId: UInt64) {
        guard let continuation = pendingRequests[requestId]?.continuation else { return }
        pendingRequests[requestId]?.continuation = nil
        continuation.resume(throwing: CancellationError())
    }

    /// Handle incoming response
    private func handleResponse(_ message: Protowire_KaspadMessage, generation: Int) {
        // From a stream since replaced: it could only be matched to a request it doesn't answer.
        guard generation == connectionGeneration else { return }

        // The node really is talking on this stream, so the reconnect backoff can start over.
        reconnectAttempts = 0

        // Check for notifications first
        if let payload = message.payload {
            switch payload {
            case .utxosChangedNotification(let notification):
                handleNotification(.utxosChanged, notification)
                return

            case .blockAddedNotification(let notification):
                // Scanners get the slim record; the notification path gets an empty payload
                // so the subscription manager's staleness clock still sees the block. Nothing is
                // built (nor output scripts remembered) while no scanner listens: a block left
                // arriving before its stop is answered costs only the decode.
                if BlockScanRegistry.shared.hasHandlers {
                    BlockScanRegistry.shared.dispatch(ScannedBlock(notification))
                }
                // The notification path only stamps times with it (the scanners above get every
                // block), so at most one a second goes on to the main actor, not about ten
                // (audit 2026-12-10-2 L10). utxosChanged is never held.
                // DispatchTime, not `ProcessInfo.systemUptime`: that one is a required-reason API (boot time) the
                // privacy manifest would have to declare (audit 2026-12-10-4 U1)
                let uptime = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
                if uptime - lastBlockAddedForwardedUptime >= 1 {
                    lastBlockAddedForwardedUptime = uptime
                    handleNotification(.blockAdded, nil)
                }
                return

            // All other notification types
            case .virtualChainChangedNotification,
                 .finalityConflictNotification,
                 .finalityConflictResolvedNotification,
                 .sinkBlueScoreChangedNotification,
                 .pruningPointUtxoSetOverrideNotification,
                 .virtualDaaScoreChangedNotification,
                 .newBlockTemplateNotification:
                return

            default:
                break
            }
        }

        // Determine response type and find matching request
        let responseType = determineResponseType(message)
        guard let type = responseType,
              let queue = requestQueues[type],
              let requestId = queue.first else {
            // Even if we can't match the response, it's evidence the node is responsive
            // Reset circuit breaker for late/unmatched responses
            if let knownType = responseType {
                circuitBreaker.recordSuccess()

                // Unexpected unmatched response - log for debugging
                AppLog.log("[GRPCStream] Unmatched response on %@: %@", endpoint.logLabel, String(describing: knownType))
            }
            return
        }

        // Remove from queue
        requestQueues[type]?.removeFirst()
        if requestQueues[type]?.isEmpty == true {
            requestQueues.removeValue(forKey: type)
        }
        // Let the next same-type caller through, before the early return below.
        releaseTypeSlot(type)

        // Get pending request
        guard let pending = pendingRequests.removeValue(forKey: requestId) else {
            return
        }

        // Cancel timeout task
        pending.timeoutTask.cancel()

        // Calculate latency
        let latencyMs = Date().timeIntervalSince(pending.sentAt) * 1000
        latencyEwma.update(sample: latencyMs, alpha: 0.25)

        // Record success
        consecutiveSuccesses += 1
        consecutiveFailures = 0
        circuitBreaker.recordSuccess()
        lastActivityAt = Date()

        // Resume continuation
        pending.continuation?.resume(returning: message)
    }

    /// Handle request timeout
    private func handleTimeout(requestId: UInt64) {
        guard let pending = pendingRequests[requestId] else {
            return
        }

        // Second firing: the grace below is over and the node never answered. Its answer can still come, and would be
        // taken for the next request of its type (a balance read empty, another send's id): the stream starts again, so
        // nothing late reaches anyone (audit 2026-12-05 L16).
        if pending.timedOut {
            forgetTimedOutRequest(pending)
            let wasPinned = isPinned
            Task {
                await self.disconnect()
                if wasPinned { await self.reconnectAfterLateAnswer() }
            }
            return
        }

        // Responses are matched FIFO by type, so a node's late answer would go to the next request
        // of this type. The entry stays queued, holding the type's slot, for a while: a late answer
        // is then matched to it and dropped, as the caller is gone.
        pendingRequests[requestId]?.timedOut = true
        pendingRequests[requestId]?.continuation = nil
        pendingRequests[requestId]?.timeoutTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(lateResponseGrace * 1_000_000_000))
            if !Task.isCancelled {
                self.handleTimeout(requestId: requestId)
            }
        }

        // Record failure
        consecutiveSuccesses = 0
        consecutiveFailures += 1
        circuitBreaker.recordFailure()

        pending.continuation?.resume(throwing: KasiaError.networkError("Request timeout"))
        if pending.generation != connectionGeneration { forgetTimedOutRequest(pending) }

        AppLog.log("[GRPCStream] Request timeout on %@ (type: %@)",
              endpoint.logLabel, String(describing: pending.type))
    }

    /// Drops a timed-out request kept for its late answer and frees its type's slot.
    private func forgetTimedOutRequest(_ pending: PendingRequest) {
        pendingRequests.removeValue(forKey: pending.id)
        pending.timeoutTask.cancel()

        if var queue = requestQueues[pending.type] {
            queue.removeAll { $0 == pending.id }
            if queue.isEmpty {
                requestQueues.removeValue(forKey: pending.type)
            } else {
                requestQueues[pending.type] = queue
            }
        }
        releaseTypeSlot(pending.type)
    }

    /// Handle send failure
    private func handleSendFailure(requestId: UInt64, error: Error, generation: Int) {
        guard let pending = pendingRequests.removeValue(forKey: requestId) else {
            return
        }

        pending.timeoutTask.cancel()

        // Remove from type queue
        if var queue = requestQueues[pending.type] {
            queue.removeAll { $0 == requestId }
            if queue.isEmpty {
                requestQueues.removeValue(forKey: pending.type)
            } else {
                requestQueues[pending.type] = queue
            }
        }
        releaseTypeSlot(pending.type)

        // Record failure
        consecutiveSuccesses = 0
        consecutiveFailures += 1
        circuitBreaker.recordFailure()

        // Check if the error indicates the stream is dead (AlreadyComplete, closed, etc.)
        // If so, mark connection as disconnected to force reconnection on retry
        // (Of the stream this request went out on: a newer one is not the one that died.)
        let errorDesc = String(describing: error).lowercased()
        if generation == connectionGeneration,
           errorDesc.contains("alreadycomplete") ||
           errorDesc.contains("already complete") ||
           errorDesc.contains("connection closed") ||
           errorDesc.contains("stream closed") {
            AppLog.log("[GRPCStream] Stream dead on %@ - marking disconnected: %@",
                  endpoint.logLabel, error.localizedDescription)
            markDisconnected()
        }

        pending.continuation?.resume(throwing: error)
    }

    /// Mark connection as disconnected and clean up stream resources
    private func markDisconnected() {
        state = .disconnected
        connectedAt = nil

        // Clean up stale stream
        stream?.sendEnd(promise: nil)
        stream = nil
        closeSocket()

        // Close channel in background to prevent leaks
        if let ch = channel {
            Task {
                _ = try? await ch.close().get()
            }
        }
        channel = nil

        // Cancel any remaining pending requests
        for (_, pending) in pendingRequests {
            pending.timeoutTask.cancel()
            pending.continuation?.resume(throwing: KasiaError.networkError("Connection lost"))
        }
        pendingRequests.removeAll()
        requestQueues.removeAll()
        releaseAllTypeSlots()
    }

    /// Determine the request type from a response message
    private func determineResponseType(_ message: Protowire_KaspadMessage) -> KaspaRequestType? {
        guard let payload = message.payload else { return nil }

        switch payload {
        case .getInfoResponse:
            return .getInfo
        case .getUtxosByAddressesResponse:
            return .getUtxosByAddresses
        case .submitTransactionResponse:
            return .submitTransaction
        case .notifyUtxosChangedResponse:
            return .notifyUtxosChanged
        case .notifyBlockAddedResponse:
            return .notifyBlockAdded
        case .getPeerAddressesResponse:
            return .getPeerAddresses
        case .getConnectedPeerInfoResponse:
            return .getConnectedPeerInfo
        case .getBlockDagInfoResponse:
            return .getBlockDagInfo
        case .getCurrentNetworkResponse:
            return .getCurrentNetwork
        case .getMempoolEntryResponse:
            return .getMempoolEntry
        case .getFeeEstimateResponse:
            return .getFeeEstimate
        default:
            return nil
        }
    }

    // MARK: - Notifications

    /// Handle a notification message
    private func handleNotification(_ type: KaspaRPCNotification, _ message: SwiftProtobuf.Message?) {
        let data: Data
        if let message {
            guard let serialized = try? message.serializedData() else { return }
            data = serialized
        } else {
            data = Data()
        }

        for handler in notificationHandlers.values {
            handler(type, data)
        }
    }

    /// Add notification handler
    func addNotificationHandler(_ handler: @escaping NotificationHandler) -> UUID {
        let id = UUID()
        notificationHandlers[id] = handler
        return id
    }

    /// Remove notification handler
    func removeNotificationHandler(_ id: UUID) {
        notificationHandlers.removeValue(forKey: id)
    }

    // MARK: - Health Metrics

    /// Reset the circuit breaker (call after confirmed successful communication)
    func resetCircuitBreaker() {
        circuitBreaker.reset()
    }
}

#if DEBUG
/// See `performConnect`: gRPC made unreachable in debug builds, to exercise the wss fallback.
enum DebugGRPCBlock {
    private static let launchedAt = Date()
    static var isBlocked: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["KACHAT_BLOCK_GRPC"] == "1" { return true }
        if let seconds = env["KACHAT_BLOCK_GRPC_SECONDS"].flatMap(Double.init) {
            return Date().timeIntervalSince(launchedAt) < seconds
        }
        return false
    }
}
#endif

// MARK: - Connection Pool

/// Pool of gRPC connections for reuse
/// Uses a shared EventLoopGroup for all connections to avoid resource exhaustion
actor GRPCConnectionPool {
    private var connections: [String: GRPCStreamConnection] = [:]

    /// Maximum total connections to prevent memory exhaustion
    private let maxTotalConnections = 50

    /// Shared EventLoopGroup for all connections
    /// Using a shared group is much more efficient than one per connection
    private let sharedEventLoopGroup: EventLoopGroup

    init() {
        // Create shared event loop group with reasonable thread count
        // On mobile, 2-4 threads is usually sufficient
        self.sharedEventLoopGroup = PlatformSupport.makeEventLoopGroup(loopCount: 2)
        AppLog.log("[GRPCPool] Initialized with shared EventLoopGroup")
    }

    deinit {
        // Shutdown on background queue to avoid blocking
        let group = sharedEventLoopGroup
        DispatchQueue.global(qos: .utility).async {
            try? group.syncShutdownGracefully()
            AppLog.log("[GRPCPool] Shared EventLoopGroup shut down")
        }
    }

    /// The subscription's primary and standby: never evicted or pruned, always reconnected.
    private var pinnedKeys: Set<String> = []

    /// Get or create a connection for an endpoint
    func connection(for endpoint: Endpoint) async -> GRPCStreamConnection {
        if let existing = connections[endpoint.key] {
            return existing
        }

        // At capacity: make room (a disconnected one first, else the least recently used)
        if connections.count >= maxTotalConnections {
            await evictForRoom()
            // another call may have made it meanwhile (audit 2026-12-05 L17)
            if let made = connections[endpoint.key] { return made }
        }

        let conn = GRPCStreamConnection(endpoint: endpoint, eventLoopGroup: sharedEventLoopGroup)
        // Into the pool before the await below, so a concurrent call finds it instead of making
        // a second, untracked (and, pinned, forever-reconnecting) connection.
        connections[endpoint.key] = conn
        if pinnedKeys.contains(endpoint.key) { await conn.setPinned(true) }
        return conn
    }

    /// Whether the pool holds a live connection for `endpoint` (without creating one).
    func isConnected(_ endpoint: Endpoint) async -> Bool {
        guard let conn = connections[endpoint.key] else { return false }
        return await conn.isConnected
    }

    /// Marks the subscription's primary and standby. Only these reconnect without end.
    func setPinned(_ keys: Set<String>) async {
        pinnedKeys = keys
        for (key, conn) in connections {
            await conn.setPinned(keys.contains(key))
        }
    }

    /// A probe opened this connection for a node not in use: close it, unless it's pinned or a
    /// request is waiting on it. Without this every node ever probed kept a live connection
    /// (and reconnected it on every drop).
    func closeProbeConnection(for endpoint: Endpoint) async {
        guard !pinnedKeys.contains(endpoint.key), let conn = connections[endpoint.key] else { return }
        guard await !conn.hasPendingRequests else { return }
        connections.removeValue(forKey: endpoint.key)
        await conn.disconnect()
    }

    /// LRU eviction to stay at `maxTotalConnections`: the oldest disconnected connection, else
    /// the least recently used connected one with nothing in flight. Pinned ones never go.
    private func evictForRoom() async {
        var oldestDisconnected: (key: String, conn: GRPCStreamConnection, at: Date)?
        var leastUsed: (key: String, conn: GRPCStreamConnection, at: Date)?

        for (key, conn) in connections where !pinnedKeys.contains(key) {
            if await conn.isConnected {
                guard await !conn.hasPendingRequests else { continue }
                let used = await conn.lastRequestAt ?? .distantPast
                if leastUsed == nil || used < leastUsed!.at { leastUsed = (key, conn, used) }
            } else {
                let lastActivity = await conn.lastActivityAt
                if oldestDisconnected == nil || lastActivity < oldestDisconnected!.at {
                    oldestDisconnected = (key, conn, lastActivity)
                }
            }
        }

        // only the connection looked at: one put in its place during the awaits above isn't ours to close
        // (audit 2026-12-10-3 L8)
        if let pick = oldestDisconnected ?? leastUsed, connections[pick.key] === pick.conn {
            let key = pick.key
            let conn = pick.conn
            connections.removeValue(forKey: key)
            await conn.disconnect()
            AppLog.log("[GRPCPool] Evicted %@ to stay within %d connections", key, maxTotalConnections)
        }
    }

    /// Closes and forgets every connection but those in `keys`, except one with a request
    /// waiting. For the background (`UtxoSubscriptionManager.closeIdleConnectionsForBackground`):
    /// an open socket the app no longer uses keeps the radio and the node busy for nothing, and
    /// a request in the foreground dials again on demand.
    /// `mayClose` is asked last, right before each close (the app may have come back meanwhile,
    /// or the subscription moved onto that node); false keeps the connection.
    func closeIdleConnections(
        keeping keys: Set<String>,
        mayClose: @escaping @Sendable (String) async -> Bool = { _ in true }
    ) async {
        var closed = 0
        for (key, conn) in connections where !keys.contains(key) {
            guard await !conn.hasPendingRequests else { continue }
            guard await mayClose(key) else { continue }
            // Replaced while we were asking: that one isn't ours to close.
            guard connections[key] === conn else { continue }
            connections.removeValue(forKey: key)
            await conn.disconnect()
            closed += 1
        }
        if closed > 0 {
            AppLog.log("[GRPCPool] Closed %d idle connections for the background, %d left", closed, connections.count)
        }
    }

    /// Remove a connection
    func removeConnection(for endpoint: Endpoint) async {
        if let conn = connections.removeValue(forKey: endpoint.key) {
            await conn.disconnect()
        }
    }

    /// Disconnect all connections
    func disconnectAll() async {
        for conn in connections.values {
            await conn.disconnect()
        }
        connections.removeAll()
    }

    /// Get current connection count
    func connectionCount() -> Int {
        connections.count
    }

    /// Get endpoints with active connections
    func connectedEndpoints() async -> Set<String> {
        var connected: Set<String> = []
        for (key, conn) in connections {
            if await conn.isConnected {
                connected.insert(key)
            }
        }
        return connected
    }

    /// Proactively reconnect every currently-tracked connection that isn't connected right now,
    /// in parallel - meant to be called when the app returns to the foreground, since backgrounding
    /// can suspend a connection's own stream-completion callback (`GRPCStreamConnection`'s
    /// self-reconnect in `handleStreamClosed`) from running promptly, leaving connections dead
    /// until something happens to pick that exact endpoint for a request. Only touches connections
    /// already in the pool (bounded, cheap) - not a full node discovery/probe cycle.
    func reconnectDisconnected() async {
        await withTaskGroup(of: Void.self) { group in
            for conn in connections.values {
                group.addTask {
                    guard await !conn.isConnected else { return }
                    // The subscription's nodes, and ones requests used in the last 10 minutes:
                    // not every node a probe ever touched.
                    let pinned = await conn.isPinned
                    let recentlyUsed = await conn.lastRequestAt.map { Date().timeIntervalSince($0) < 10 * 60 } ?? false
                    guard pinned || recentlyUsed else { return }
                    try? await conn.connect()
                }
            }
        }
    }

    /// Prune idle/disconnected connections to free memory
    /// Keeps connections that are still connected or were recently used
    func pruneIdleConnections(maxAge: TimeInterval) async {
        var pruned = 0
        let now = Date()

        for (key, conn) in connections where !pinnedKeys.contains(key) {
            // Keep connected connections - unless no request has used one for 10 minutes
            // (its node dropped out of use; a request reconnects it on demand)
            if await conn.isConnected {
                let lastRequest = await conn.lastRequestAt
                let idleSince = lastRequest != nil ? lastRequest! : await conn.lastActivityAt
                guard now.timeIntervalSince(idleSince) > max(maxAge, 10 * 60),
                      await !conn.hasPendingRequests else { continue }
                // replaced during the awaits: that one isn't ours to close (audit 2026-12-10-3 L8)
                guard connections[key] === conn else { continue }
                // out of the pool first: a caller taking it during the close would reconnect one nobody tracks
                connections.removeValue(forKey: key)
                await conn.disconnect()
                pruned += 1
                continue
            }

            // Keep recently active connections (might reconnect soon)
            let lastActivity = await conn.lastActivityAt
            if now.timeIntervalSince(lastActivity) < maxAge {
                continue
            }

            // Remove from the pool, then disconnect (audit 2026-12-05 L17); only the one looked at (audit 2026-12-10-3 L8)
            guard connections[key] === conn else { continue }
            connections.removeValue(forKey: key)
            await conn.disconnect()
            pruned += 1
        }

        if pruned > 0 {
            AppLog.log("[GRPCPool] Pruned %d idle connections, %d remaining", pruned, connections.count)
        }
    }
}
