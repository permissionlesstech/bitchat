//
// RelayWatcher.swift
// PushGatewayCore
//
// Persistent Nostr DM relay watcher subscribing to kind-1059 gift wraps for
// registered pubkeys and forwarding blind APNs wake-ups whenever a new
// encrypted envelope arrives.
//
// Replay protection against relays that ignore NIP-01 `limit: 0` or replay
// historical gift wraps across reconnects/restarts:
// - Owned pubkeys are chunked into bounded `#p` filters (default 256 per `REQ`,
//   named `gw-sub-0`, `gw-sub-1`, ...) with both `"limit": 0` and `"since": now - 72h`.
// - Each relay connection enforces per-chunk EOSE gating: all `EVENT` frames
//   received before `["EOSE", subID]` are dropped without dispatching APNs.
// - Subscription refreshes are serialized on a dedicated queue with make-before-break:
//   previous live chunks stay active until every replacement chunk hits `EOSE`,
//   then old chunks are `CLOSE`d in strict wire order.
// - Inbound WebSocket text frames exceeding `maxInboundFrameBytes` (default 128 KiB)
//   are dropped before JSON parsing.
// - Live events must carry a plausible gift-wrap `created_at` (within 54h past /
//   30m future of current time; NIP-59 backdates up to 48h and legacy `v2:`
//   gift wraps randomize up to ±15m).
//
// This is free and unencumbered software released into the public domain.
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
#if os(Linux)
import NIOCore
import NIOPosix
import WebSocketKit
#endif

public final class RelayWatcher: @unchecked Sendable {
    public static let defaultRelays: [String] = [
        "wss://relay.damus.io",
        "wss://nos.lol",
        "wss://relay.primal.net",
        "wss://offchain.pub"
    ]

    /// NIP-59 randomizes outer kind-1059 `created_at` up to 48 hours in the past;
    /// allow 6 hours of clock skew before rejecting an event as stale.
    public static let maxGiftWrapLookbackSeconds: TimeInterval = 54 * 60 * 60
    /// Legacy `v2:` gift wraps randomize outer `created_at` up to ±15 minutes;
    /// allow 15 minutes of clock skew on top of that jitter.
    public static let maxGiftWrapFutureSkewSeconds: TimeInterval = 30 * 60
    /// Lower bound included in `REQ` alongside `"limit": 0` so relays that treat
    /// `limit: 0` as unset only scan recent history before sending `EOSE`, while
    /// still accepting all future live NIP-59 gift wraps (whose `created_at` is
    /// always `>= now - 48h > reqTime - 72h`).
    public static let subscriptionSinceLookbackSeconds: TimeInterval = 72 * 60 * 60
    /// Maximum `#p` pubkeys included in a single NIP-01 `REQ` filter so relay filter caps
    /// are never exceeded while keeping subscription counts well below typical relay
    /// `max_subscriptions` limits.
    public static let defaultMaxPubkeysPerSubscription = 512
    /// Upper bound for adaptive per-relay chunk coalescing when a relay rejects
    /// concurrent subscriptions with a `CLOSED` limit error.
    public static let maxAdaptivePubkeysPerSubscription = 2_048
    /// Maximum inbound WebSocket text frame size in UTF-8 bytes accepted before JSON parsing.
    public static let defaultMaxInboundFrameBytes = 128 * 1024
    /// Default short asynchronous backoff delays for transient per-device APNs failures
    /// (`5xx`, `429`, `408`, network timeout) when no sibling relay re-delivers first.
    public static let defaultTransientRetryDelays: [TimeInterval] = [0.25, 0.75]
    public static let defaultPingIntervalSeconds: TimeInterval = 30.0
    public static let defaultConnectTimeoutSeconds: TimeInterval = 15.0
    public static let defaultReconnectBaseDelaySeconds: TimeInterval = 1.0
    public static let defaultReconnectMaxDelaySeconds: TimeInterval = 60.0
    public static let defaultEOSETimeoutSeconds: TimeInterval = 30.0
    public static let defaultClosedRecoveryDelaySeconds: TimeInterval = 5.0
    public static let defaultMaxConcurrentDeliveries = 32
    public static let defaultMaxPushesPerMinutePerPubkey = 60
    /// Maximum aggregate UTF-8 bytes of unprocessed inbound relay text frames buffered
    /// per relay serial queue before shedding excess `EVENT` frames.
    public static let defaultMaxQueuedInboundBytesPerRelay = 2 * 1024 * 1024
    /// Fixed charge added to the bytes of each queued inbound frame. A queued frame holds
    /// its closure, the Dispatch block and continuation (160 bytes measured on macOS) and
    /// a string buffer header (32 bytes); 256 rounds that up. Without the charge a relay
    /// could queue empty frames without limit. With it, one relay can queue at most
    /// (byte budget + control reserve) / 256 frames, about 8,400 at the defaults.
    internal static let inboundFrameOverheadBytes = 256

    private struct ChunkSlot {
        let slotID: Int
        var pubkeys: [String]
    }

    private struct BuiltChunk {
        let slotID: Int
        let subID: String
        let frame: String
    }

    private struct RelaySubscriptionState {
        var liveSubIDs: Set<String> = []
        var pendingSubIDs: Set<String> = []
        var pendingEOSEDSubIDs: Set<String> = []
        var pendingGeneration: UInt64 = 0
        var consecutiveClosedCount: Int = 0
        var subscriptionLimitClosedCount: Int = 0
        var preferCloseBeforeOpen: Bool = false
        var adaptiveChunkSize: Int? = nil
        var consecutiveEOSEStalls: Int = 0
        var pendingIsFullRebuild: Bool = true
        var slotLiveSubID: [Int: String] = [:]
        var slotPendingSubID: [Int: String] = [:]
        var slotBySubID: [String: Int] = [:]
        var replacesLiveSubID: [String: String] = [:]
    }

    private struct OutboundPushBucket {
        var tokens: Double
        var lastRefill: Date
    }

    /// Bounded per-relay ingress byte budget preventing bursty near-128 KiB WebSocket
    /// frames from accumulating unboundedly in the per-relay serial queue.
    internal final class RelayIngressBudget: @unchecked Sendable {
        private static let dropReportIntervalSeconds: TimeInterval = 60

        private let lock = NSLock()
        private let maxQueuedBytes: Int
        private let controlReserveBytes: Int
        private var queuedBytes = 0
        private var droppedFrames = 0
        private var reportedDrops = 0
        private var lastDropReportAt: Date?

        init(maxQueuedBytes: Int, controlReserveBytes: Int = 64 * 1024) {
            self.maxQueuedBytes = max(1, maxQueuedBytes)
            self.controlReserveBytes = max(0, controlReserveBytes)
        }

        func tryReserve(byteCount: Int, isControlFrame: Bool = false) -> Bool {
            guard byteCount > 0 else { return true }
            let cap = isControlFrame ? (maxQueuedBytes + controlReserveBytes) : maxQueuedBytes
            return lock.withLock {
                guard queuedBytes + byteCount <= cap else {
                    droppedFrames += 1
                    return false
                }
                queuedBytes += byteCount
                return true
            }
        }

        func release(byteCount: Int) {
            guard byteCount > 0 else { return }
            lock.withLock {
                queuedBytes = max(0, queuedBytes - byteCount)
            }
        }

        /// Returns the drops since the last report, or `nil` when no report is due.
        /// The limit keeps a burst from writing one log line per frame.
        func takeDropReport(now: Date) -> Int? {
            lock.withLock {
                guard droppedFrames > reportedDrops else { return nil }
                if let last = lastDropReportAt, now.timeIntervalSince(last) < Self.dropReportIntervalSeconds {
                    return nil
                }
                let count = droppedFrames - reportedDrops
                reportedDrops = droppedFrames
                lastDropReportAt = now
                return count
            }
        }

        var totalDroppedFrames: Int { lock.withLock { droppedFrames } }
    }

    /// Cancellation-safe async concurrency semaphore bounding concurrent outbound APNs requests,
    /// using an amortized-O(1) head-indexed FIFO queue with cancellation tombstones and compaction.
    internal final class AsyncDeliveryLimiter: @unchecked Sendable {
        private enum FastAcquire {
            case acquired
            case rejected
            case queued(UInt64)
        }

        private let lock = NSLock()
        private let limit: Int
        private var active = 0
        private var isClosed = false
        private var nextWaiterID: UInt64 = 1
        private var waiterQueue: [UInt64] = []
        private var headIndex = 0
        private var waitersByID: [UInt64: CheckedContinuation<Bool, Never>] = [:]

        init(limit: Int) {
            self.limit = max(1, limit)
        }

        func reopen() {
            lock.withLock {
                isClosed = false
            }
        }

        func close() {
            let pending: [CheckedContinuation<Bool, Never>] = lock.withLock {
                isClosed = true
                var list: [CheckedContinuation<Bool, Never>] = []
                list.reserveCapacity(waitersByID.count)
                for idx in headIndex..<waiterQueue.count {
                    if let cont = waitersByID.removeValue(forKey: waiterQueue[idx]) {
                        list.append(cont)
                    }
                }
                waiterQueue.removeAll()
                headIndex = 0
                waitersByID.removeAll()
                return list
            }
            for cont in pending {
                cont.resume(returning: false)
            }
        }

        func acquire() async -> Bool {
            if Task.isCancelled { return false }
            let fast: FastAcquire = lock.withLock {
                if isClosed { return .rejected }
                if active < limit {
                    active += 1
                    return .acquired
                }
                let id = nextWaiterID
                nextWaiterID &+= 1
                return .queued(id)
            }
            switch fast {
            case .acquired:
                return true
            case .rejected:
                return false
            case .queued(let waiterID):
                return await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        let immediate: Bool? = lock.withLock {
                            if isClosed || Task.isCancelled {
                                return false
                            }
                            if active < limit {
                                active += 1
                                return true
                            }
                            waiterQueue.append(waiterID)
                            waitersByID[waiterID] = continuation
                            return nil
                        }
                        if let immediate {
                            continuation.resume(returning: immediate)
                        }
                    }
                } onCancel: {
                    let cancelled: CheckedContinuation<Bool, Never>? = lock.withLock {
                        let cont = waitersByID.removeValue(forKey: waiterID)
                        compactQueueIfNeededLocked()
                        return cont
                    }
                    cancelled?.resume(returning: false)
                }
            }
        }

        func release() {
            let nextWaiter: CheckedContinuation<Bool, Never>? = lock.withLock {
                while headIndex < waiterQueue.count {
                    let id = waiterQueue[headIndex]
                    headIndex += 1
                    if let cont = waitersByID.removeValue(forKey: id) {
                        compactQueueIfNeededLocked()
                        return cont
                    }
                }
                if !waiterQueue.isEmpty {
                    waiterQueue.removeAll(keepingCapacity: waiterQueue.capacity <= 1024)
                    headIndex = 0
                }
                if active > 0 {
                    active -= 1
                }
                return nil
            }
            nextWaiter?.resume(returning: true)
        }

        private func compactQueueIfNeededLocked() {
            if waitersByID.isEmpty {
                if !waiterQueue.isEmpty {
                    waiterQueue.removeAll(keepingCapacity: waiterQueue.capacity <= 1024)
                    headIndex = 0
                }
                return
            }
            let remaining = waiterQueue.count - headIndex
            if headIndex >= 64 && headIndex * 2 >= waiterQueue.count {
                waiterQueue.removeFirst(headIndex)
                headIndex = 0
            } else if remaining >= 64 && remaining > waitersByID.count * 2 {
                var compacted: [UInt64] = []
                compacted.reserveCapacity(waitersByID.count)
                for idx in headIndex..<waiterQueue.count {
                    let id = waiterQueue[idx]
                    if waitersByID[id] != nil {
                        compacted.append(id)
                    }
                }
                waiterQueue = compacted
                headIndex = 0
            }
        }

        internal var queuedSlotCountForTesting: Int {
            lock.withLock { waiterQueue.count }
        }
    }

    #if !os(Linux)
    /// Enforces strict FIFO wire ordering for outbound `URLSessionWebSocketTask.send` calls.
    private final class SerialWebSocketTaskSender: @unchecked Sendable {
        private let lock = NSLock()
        private let task: URLSessionWebSocketTask
        private var queue: [String] = []
        private var isSending = false
        private var isClosed = false

        init(task: URLSessionWebSocketTask) {
            self.task = task
        }

        func enqueue(_ frames: [String]) {
            guard !frames.isEmpty else { return }
            let firstToSend: String? = lock.withLock {
                guard !isClosed else { return nil }
                queue.append(contentsOf: frames)
                guard !isSending else { return nil }
                isSending = true
                return queue.removeFirst()
            }
            if let frame = firstToSend {
                sendNext(frame)
            }
        }

        func cancel() {
            lock.withLock {
                isClosed = true
                queue.removeAll()
            }
        }

        private func sendNext(_ frame: String) {
            task.send(.string(frame)) { [weak self] error in
                guard let self else { return }
                let next: String? = self.lock.withLock {
                    if error != nil || self.isClosed || self.queue.isEmpty {
                        self.isSending = false
                        if error != nil {
                            self.queue.removeAll()
                        }
                        return nil
                    }
                    return self.queue.removeFirst()
                }
                if let next {
                    self.sendNext(next)
                }
            }
        }
    }
    #endif

    private let relayURLs: [URL]
    private let store: RegistrationStore
    private let apns: APNSClient
    private let frameSender: (@Sendable (String) -> Void)?
    private let ownedPubkeysFilter: (@Sendable ([String]) -> [String])?
    private let topologyGenerationProvider: (@Sendable () -> UInt64)?
    private let onTokenInvalidated: (@Sendable (String, String, Date) -> Void)?
    private let clock: @Sendable () -> Date
    public let maxPubkeysPerSubscription: Int
    public let maxInboundFrameBytes: Int
    public let maxQueuedInboundBytesPerRelay: Int
    public let incrementalChunkRefresh: Bool
    public let transientRetryDelays: [TimeInterval]
    public let pingIntervalSeconds: TimeInterval
    public let connectTimeoutSeconds: TimeInterval
    public let reconnectBaseDelaySeconds: TimeInterval
    public let reconnectMaxDelaySeconds: TimeInterval
    public let subscriptionRefreshDebounceSeconds: TimeInterval
    public let eoseTimeoutSeconds: TimeInterval
    public let closedRecoveryDelaySeconds: TimeInterval
    public let maxConcurrentDeliveries: Int
    public let maxPushesPerMinutePerPubkey: Int

    private let lock = NSLock()
    /// Serializes all subscription state transitions and outbound `REQ`/`CLOSE` frame
    /// emissions so stale pubkey snapshots can never overwrite newer registrations and
    /// `REQ` can never be transmitted after its corresponding `CLOSE`.
    private let subscriptionQueue = DispatchQueue(label: "chat.bitchat.push-gateway.relay-subs")
    private let deliveryLimiter: AsyncDeliveryLimiter
    private let maxQueuedDeliveryTasks: Int
    private var isRunning = false
    private var isStopped = false
    private var runEpoch: UInt64 = 0
    private var sweepTimer: DispatchSourceTimer?
    private var debouncedRefreshWorkItem: DispatchWorkItem?
    private var lastSubscribedPubkeys: [String]?
    private var lastSubscribedPubkeySet: Set<String> = []
    private var lastSubscribedStoreGen: UInt64?
    private var lastSubscribedTopologyGen: UInt64?
    private var logicalChunkSlots: [ChunkSlot] = []
    private var nextChunkSlotID = 0
    private var logicalSlotSubIDs: [Int: String] = [:]
    private static let oversizedCiphertextSentinel = String(repeating: "x", count: APNSClient.maxAPNSBodyBytes + 1)
    private let subscriptionIDPrefix = "gw-sub"
    private var subscriptionSequence: UInt64 = 0
    private var logicalActiveSubIDs: [String] = []
    private var subStateByRelay: [String: RelaySubscriptionState] = [:]
    private var simulatedSendersByRelay: [String: @Sendable (String) -> Void] = [:]
    private var connectedRelayKeys: Set<String> = []
    private var eoseTimersByRelay: [String: DispatchWorkItem] = [:]
    private var closedRecoveryWorkItemsByRelay: [String: DispatchWorkItem] = [:]
    private var reconnectAttemptByURL: [URL: Int] = [:]
    private var reconnectTimersByURL: [URL: DispatchWorkItem] = [:]
    private var inboundQueuesByRelay: [String: DispatchQueue] = [:]
    private var inboundBudgetsByRelay: [String: RelayIngressBudget] = [:]
    private var deliveryTasks: [UUID: Task<Void, Never>] = [:]
    private var outboundPushBuckets: [String: OutboundPushBucket] = [:]
    private var signatureVerificationCount: Int = 0
    private static let eventProcessingStripeCount = 64
    private let eventProcessingLocks: [NSLock] = (0..<RelayWatcher.eventProcessingStripeCount).map { _ in NSLock() }
    private static let maxOutboundPushBuckets = 16_384
    private static let expirySweepIntervalSeconds: TimeInterval = 3600

    internal var signatureVerificationCountForTesting: Int {
        lock.withLock { signatureVerificationCount }
    }

    private func eventProcessingLock(forEventID eventID: String) -> NSLock {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in eventID.utf8 {
            let lower = (byte >= 0x41 && byte <= 0x5A) ? (byte &+ 32) : byte
            hash ^= UInt64(lower)
            hash &*= 1_099_511_628_211
        }
        return eventProcessingLocks[Int(hash % UInt64(eventProcessingLocks.count))]
    }

    #if os(Linux)
    private struct LinuxWebSocketBox: @unchecked Sendable {
        let ws: WebSocket
    }
    private let eventLoopGroup = MultiThreadedEventLoopGroup.singleton
    private var socketsByURL: [URL: WebSocket] = [:]
    private var connectAttemptsByURL: [URL: (id: UUID, timeout: DispatchWorkItem)] = [:]
    #else
    private let session: URLSession
    private var tasksByURL: [URL: URLSessionWebSocketTask] = [:]
    private var sendersByURL: [URL: SerialWebSocketTaskSender] = [:]
    private var pingTimersByURL: [URL: DispatchSourceTimer] = [:]
    private var awaitingPongByURL: [URL: Bool] = [:]
    private var handshakeTimeoutsByURL: [URL: DispatchWorkItem] = [:]
    #endif

    public init(
        relayURLs: [String] = defaultRelays,
        store: RegistrationStore,
        apns: APNSClient,
        frameSender: (@Sendable (String) -> Void)? = nil,
        ownedPubkeysFilter: (@Sendable ([String]) -> [String])? = nil,
        topologyGenerationProvider: (@Sendable () -> UInt64)? = nil,
        onTokenInvalidated: (@Sendable (String, String, Date) -> Void)? = nil,
        maxPubkeysPerSubscription: Int = defaultMaxPubkeysPerSubscription,
        maxInboundFrameBytes: Int = defaultMaxInboundFrameBytes,
        maxQueuedInboundBytesPerRelay: Int = defaultMaxQueuedInboundBytesPerRelay,
        incrementalChunkRefresh: Bool = false,
        transientRetryDelays: [TimeInterval] = defaultTransientRetryDelays,
        pingIntervalSeconds: TimeInterval = defaultPingIntervalSeconds,
        connectTimeoutSeconds: TimeInterval = defaultConnectTimeoutSeconds,
        reconnectBaseDelaySeconds: TimeInterval = defaultReconnectBaseDelaySeconds,
        reconnectMaxDelaySeconds: TimeInterval = defaultReconnectMaxDelaySeconds,
        subscriptionRefreshDebounceSeconds: TimeInterval = 0.0,
        eoseTimeoutSeconds: TimeInterval = defaultEOSETimeoutSeconds,
        closedRecoveryDelaySeconds: TimeInterval = defaultClosedRecoveryDelaySeconds,
        maxConcurrentDeliveries: Int = defaultMaxConcurrentDeliveries,
        maxPushesPerMinutePerPubkey: Int = defaultMaxPushesPerMinutePerPubkey,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.relayURLs = relayURLs.compactMap { URL(string: $0) }
        self.store = store
        self.apns = apns
        self.frameSender = frameSender
        self.ownedPubkeysFilter = ownedPubkeysFilter
        self.topologyGenerationProvider = topologyGenerationProvider
        self.onTokenInvalidated = onTokenInvalidated
        self.maxPubkeysPerSubscription = max(1, maxPubkeysPerSubscription)
        let clampedInboundFrameBytes = max(1024, maxInboundFrameBytes)
        self.maxInboundFrameBytes = clampedInboundFrameBytes
        // One frame of the largest size must still fit with its fixed charge.
        self.maxQueuedInboundBytesPerRelay = max(
            clampedInboundFrameBytes + Self.inboundFrameOverheadBytes,
            maxQueuedInboundBytesPerRelay
        )
        self.incrementalChunkRefresh = incrementalChunkRefresh
        self.transientRetryDelays = transientRetryDelays.prefix(4).map { max(0, $0) }
        self.pingIntervalSeconds = max(1.0, pingIntervalSeconds)
        self.connectTimeoutSeconds = max(0.1, connectTimeoutSeconds)
        self.reconnectBaseDelaySeconds = max(0.01, reconnectBaseDelaySeconds)
        self.reconnectMaxDelaySeconds = max(self.reconnectBaseDelaySeconds, reconnectMaxDelaySeconds)
        self.subscriptionRefreshDebounceSeconds = max(0.0, subscriptionRefreshDebounceSeconds)
        self.eoseTimeoutSeconds = max(0.02, eoseTimeoutSeconds)
        self.closedRecoveryDelaySeconds = max(0.01, closedRecoveryDelaySeconds)
        let clampedConcurrency = max(1, maxConcurrentDeliveries)
        self.maxConcurrentDeliveries = clampedConcurrency
        self.deliveryLimiter = AsyncDeliveryLimiter(limit: clampedConcurrency)
        self.maxQueuedDeliveryTasks = max(128, clampedConcurrency * 16)
        self.maxPushesPerMinutePerPubkey = max(1, maxPushesPerMinutePerPubkey)
        self.clock = now
        #if !os(Linux)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = self.connectTimeoutSeconds
        self.session = URLSession(configuration: config)
        #endif
    }

    deinit {
        stop()
    }

    public var relayCount: Int { relayURLs.count }

    /// Live count of currently connected relays (after WebSocket handshake succeeds).
    public var connectedRelayCount: Int {
        lock.withLock { connectedRelayKeys.count }
    }

    /// Computes capped exponential reconnect backoff with equal jitter `[0.5 * base, base]`.
    public static func reconnectDelay(
        attempt: Int,
        baseDelay: TimeInterval = defaultReconnectBaseDelaySeconds,
        maxDelay: TimeInterval = defaultReconnectMaxDelaySeconds,
        jitterFraction: Double = Double.random(in: 0.5...1.0)
    ) -> TimeInterval {
        let safeBase = max(0.01, baseDelay)
        let safeMax = max(safeBase, maxDelay)
        let exponent = min(max(0, attempt), 16)
        let raw = min(safeMax, safeBase * pow(2.0, Double(exponent)))
        let clampedJitter = min(1.0, max(0.5, jitterFraction))
        return min(safeMax, raw * clampedJitter)
    }

    public func start() {
        deliveryLimiter.reopen()
        subscriptionQueue.sync {
            let snapshot = currentOwnedPubkeysWithGenerations()
            let seededSlots = partitionIntoChunkSlots(snapshot.pubkeys, startingSlotID: 0)
            lock.withLock {
                isRunning = true
                isStopped = false
                runEpoch &+= 1
                // Relays that connect later get this set; after this, only broadcasts change it.
                if lastSubscribedPubkeys == nil {
                    lastSubscribedPubkeys = snapshot.pubkeys
                    lastSubscribedPubkeySet = Set(snapshot.pubkeys)
                    lastSubscribedStoreGen = snapshot.storeGen
                    lastSubscribedTopologyGen = snapshot.topoGen
                    logicalChunkSlots = seededSlots
                    nextChunkSlotID = seededSlots.count
                }
                startExpirySweepTimerLocked()
            }
        }
        for url in relayURLs {
            connect(url: url)
        }
    }

    public func stop() {
        deliveryLimiter.close()
        #if os(Linux)
        let cleanup: (
            sockets: [WebSocket],
            timer: DispatchSourceTimer?,
            workItems: [DispatchWorkItem],
            tasksToCancel: [Task<Void, Never>]
        ) = lock.withLock {
            isRunning = false
            isStopped = true
            runEpoch &+= 1
            let t = sweepTimer
            sweepTimer = nil
            var items: [DispatchWorkItem] = []
            if let debounced = debouncedRefreshWorkItem {
                items.append(debounced)
                debouncedRefreshWorkItem = nil
            }
            items.append(contentsOf: eoseTimersByRelay.values)
            eoseTimersByRelay.removeAll()
            items.append(contentsOf: closedRecoveryWorkItemsByRelay.values)
            closedRecoveryWorkItemsByRelay.removeAll()
            items.append(contentsOf: reconnectTimersByURL.values)
            reconnectTimersByURL.removeAll()
            items.append(contentsOf: connectAttemptsByURL.values.map(\.timeout))
            connectAttemptsByURL.removeAll()
            reconnectAttemptByURL.removeAll()
            let all = Array(socketsByURL.values)
            socketsByURL.removeAll()
            resetSubscriptionsLocked()
            let pendingTasks = Array(deliveryTasks.values)
            deliveryTasks.removeAll()
            outboundPushBuckets.removeAll()
            return (all, t, items, pendingTasks)
        }
        cleanup.timer?.cancel()
        for item in cleanup.workItems { item.cancel() }
        for deliveryTask in cleanup.tasksToCancel { deliveryTask.cancel() }
        for ws in cleanup.sockets {
            Self.closeAsync(ws)
        }
        #else
        let cleanup: (
            tasks: [URLSessionWebSocketTask],
            senders: [SerialWebSocketTaskSender],
            timer: DispatchSourceTimer?,
            pingTimers: [DispatchSourceTimer],
            workItems: [DispatchWorkItem],
            tasksToCancel: [Task<Void, Never>]
        ) = lock.withLock {
            isRunning = false
            isStopped = true
            runEpoch &+= 1
            let t = sweepTimer
            sweepTimer = nil
            let pTimers = Array(pingTimersByURL.values)
            pingTimersByURL.removeAll()
            awaitingPongByURL.removeAll()
            var items: [DispatchWorkItem] = []
            if let debounced = debouncedRefreshWorkItem {
                items.append(debounced)
                debouncedRefreshWorkItem = nil
            }
            items.append(contentsOf: eoseTimersByRelay.values)
            eoseTimersByRelay.removeAll()
            items.append(contentsOf: closedRecoveryWorkItemsByRelay.values)
            closedRecoveryWorkItemsByRelay.removeAll()
            items.append(contentsOf: reconnectTimersByURL.values)
            reconnectTimersByURL.removeAll()
            items.append(contentsOf: handshakeTimeoutsByURL.values)
            handshakeTimeoutsByURL.removeAll()
            reconnectAttemptByURL.removeAll()
            let allTasks = Array(tasksByURL.values)
            tasksByURL.removeAll()
            let allSenders = Array(sendersByURL.values)
            sendersByURL.removeAll()
            resetSubscriptionsLocked()
            let pendingTasks = Array(deliveryTasks.values)
            deliveryTasks.removeAll()
            outboundPushBuckets.removeAll()
            return (allTasks, allSenders, t, pTimers, items, pendingTasks)
        }
        cleanup.timer?.cancel()
        for pt in cleanup.pingTimers { pt.cancel() }
        for item in cleanup.workItems { item.cancel() }
        for deliveryTask in cleanup.tasksToCancel { deliveryTask.cancel() }
        for sender in cleanup.senders { sender.cancel() }
        for task in cleanup.tasks {
            task.cancel(with: .goingAway, reason: nil)
        }
        #endif
    }

    private func resetSubscriptionsLocked() {
        // The next start must seed its filters from the current registrations.
        // Keep subscriptionSequence monotonic so late frames cannot match a new subscription.
        lastSubscribedPubkeys = nil
        lastSubscribedPubkeySet.removeAll()
        lastSubscribedStoreGen = nil
        lastSubscribedTopologyGen = nil
        logicalChunkSlots.removeAll()
        nextChunkSlotID = 0
        logicalSlotSubIDs.removeAll()
        logicalActiveSubIDs.removeAll()
        subStateByRelay.removeAll()
        simulatedSendersByRelay.removeAll()
        connectedRelayKeys.removeAll()
    }

    /// Attaches a simulated relay connection (used by unit tests) and opens its
    /// initial pending chunked subscriptions awaiting `EOSE`.
    @discardableResult
    public func attachSimulatedRelay(
        key: String,
        send: @escaping @Sendable (String) -> Void
    ) -> String? {
        attachSimulatedRelayAll(key: key, send: send).first
    }

    /// Attaches a simulated relay connection and returns all opened chunk subscription IDs.
    @discardableResult
    public func attachSimulatedRelayAll(
        key: String,
        send: @escaping @Sendable (String) -> Void
    ) -> [String] {
        subscriptionQueue.sync {
            let fallbackPubkeys = currentOwnedPubkeys()
            let now = clock()
            let planned: (slots: [ChunkSlot], subIDs: [String])? = lock.withLock {
                guard !isStopped else { return nil }
                let slots = activeChunkSlotsLocked(forRelayKey: key, fallbackPubkeys: fallbackPubkeys)
                let subIDs = reserveSubscriptionIDsLocked(count: slots.count)
                return (slots, subIDs)
            }
            guard let planned else { return [] }
            let builtChunks = serializeBuiltChunks(slots: planned.slots, subIDs: planned.subIDs, now: now)

            let committed: [BuiltChunk] = lock.withLock {
                guard !isStopped else { return [] }
                simulatedSendersByRelay[key] = send
                connectedRelayKeys.insert(key)
                installFullConnectionStateLocked(relayKey: key, chunks: builtChunks)
                return builtChunks
            }
            for chunk in committed {
                send(chunk.frame)
            }
            return committed.map(\.subID)
        }
    }

    private func inboundQueue(forRelayKey relayKey: String) -> DispatchQueue {
        lock.withLock {
            if let existing = inboundQueuesByRelay[relayKey] {
                return existing
            }
            let queue = DispatchQueue(label: "chat.bitchat.push-gateway.relay-in.\(Self.relayHostLabel(relayKey))")
            inboundQueuesByRelay[relayKey] = queue
            return queue
        }
    }

    private func inboundBudget(forRelayKey relayKey: String) -> RelayIngressBudget {
        lock.withLock {
            if let existing = inboundBudgetsByRelay[relayKey] {
                return existing
            }
            let budget = RelayIngressBudget(maxQueuedBytes: maxQueuedInboundBytesPerRelay)
            inboundBudgetsByRelay[relayKey] = budget
            return budget
        }
    }

    private static func isSmallControlFrame(_ text: String, utf8Count: Int) -> Bool {
        guard utf8Count <= 512 else { return false }
        let trimmed = text.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
        return trimmed.hasPrefix("[\"EOSE\"") || trimmed.hasPrefix("[\"CLOSED\"")
    }

    /// Enqueues a raw inbound relay WebSocket text frame onto the per-relay serial queue
    /// while enforcing both `maxInboundFrameBytes` and the per-relay `RelayIngressBudget`.
    @discardableResult
    internal func enqueueInboundFrame(
        _ text: String,
        fromRelay relayKey: String,
        queue: DispatchQueue,
        budget: RelayIngressBudget
    ) -> Bool {
        let byteCount = text.utf8.count
        guard byteCount <= maxInboundFrameBytes else { return false }
        let isControl = Self.isSmallControlFrame(text, utf8Count: byteCount)
        // The fixed charge bounds the number of queued frames, not only their bytes.
        let charge = byteCount + Self.inboundFrameOverheadBytes
        guard budget.tryReserve(byteCount: charge, isControlFrame: isControl) else {
            if let dropped = budget.takeDropReport(now: clock()) {
                Self.logWarning("inbound budget full for \(Self.relayHostLabel(relayKey)) (dropped_frames=\(dropped))")
            }
            return false
        }
        queue.async { [weak self] in
            defer { budget.release(byteCount: charge) }
            self?.handleRelayMessage(text, fromRelay: relayKey)
        }
        return true
    }

    private func startExpirySweepTimerLocked() {
        sweepTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        let interval = Int(Self.expirySweepIntervalSeconds)
        timer.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval))
        timer.setEventHandler { [weak self] in
            self?.sweepExpiredAndRefreshIfNeeded()
        }
        timer.resume()
        sweepTimer = timer
    }

    private func currentOwnedPubkeysWithGenerations() -> (pubkeys: [String], storeGen: UInt64, topoGen: UInt64?) {
        let topoBefore = topologyGenerationProvider?()
        let (all, storeGen) = store.sortedRegisteredPubkeysWithGeneration()
        let owned: [String]
        if let filter = ownedPubkeysFilter {
            owned = filter(all).sorted()
        } else {
            owned = all
        }
        let topoAfter = topologyGenerationProvider?()
        let consistentTopoGen: UInt64? = (topoBefore != nil && topoBefore == topoAfter) ? topoBefore : nil
        return (owned, storeGen, consistentTopoGen)
    }

    private func currentOwnedPubkeys() -> [String] {
        currentOwnedPubkeysWithGenerations().pubkeys
    }

    private func nextSubscriptionIDLocked() -> String {
        let id = "\(subscriptionIDPrefix)-\(subscriptionSequence)"
        subscriptionSequence &+= 1
        return id
    }

    private func reserveSubscriptionIDsLocked(count: Int) -> [String] {
        guard count > 0 else { return [] }
        var ids: [String] = []
        ids.reserveCapacity(count)
        for _ in 0..<count {
            ids.append(nextSubscriptionIDLocked())
        }
        return ids
    }

    private func partitionIntoChunkSlots(_ pubkeys: [String], startingSlotID: Int) -> [ChunkSlot] {
        guard !pubkeys.isEmpty else { return [] }
        let chunkSize = maxPubkeysPerSubscription
        var slots: [ChunkSlot] = []
        slots.reserveCapacity((pubkeys.count + chunkSize - 1) / chunkSize)
        var start = 0
        var slotID = startingSlotID
        while start < pubkeys.count {
            let end = min(start + chunkSize, pubkeys.count)
            slots.append(ChunkSlot(slotID: slotID, pubkeys: Array(pubkeys[start..<end])))
            slotID += 1
            start = end
        }
        return slots
    }

    private func activeChunkSlotsLocked(forRelayKey relayKey: String, fallbackPubkeys: [String]) -> [ChunkSlot] {
        if let adaptiveSize = subStateByRelay[relayKey]?.adaptiveChunkSize,
           adaptiveSize > maxPubkeysPerSubscription {
            let activePubkeys = lastSubscribedPubkeys ?? fallbackPubkeys
            return Self.buildChunkSlots(pubkeys: activePubkeys, chunkSize: adaptiveSize)
        }
        return activeChunkSlotsLocked(fallbackPubkeys: fallbackPubkeys)
    }

    private func activeChunkSlotsLocked(fallbackPubkeys: [String]) -> [ChunkSlot] {
        if incrementalChunkRefresh && !logicalChunkSlots.isEmpty {
            return logicalChunkSlots
        }
        let activePubkeys = lastSubscribedPubkeys ?? fallbackPubkeys
        return partitionIntoChunkSlots(activePubkeys, startingSlotID: 0)
    }

    private func serializeBuiltChunks(slots: [ChunkSlot], subIDs: [String], now: Date) -> [BuiltChunk] {
        var result: [BuiltChunk] = []
        result.reserveCapacity(slots.count)
        for (slot, subID) in zip(slots, subIDs) {
            if let frame = makeReqFrame(subID: subID, for: slot.pubkeys, now: now) {
                result.append(BuiltChunk(slotID: slot.slotID, subID: subID, frame: frame))
            }
        }
        return result
    }

    /// Installs initial full-generation pending subscriptions for a newly attached relay
    /// without touching `lastSubscribedPubkeys`.
    private func installFullConnectionStateLocked(
        relayKey: String,
        chunks: [BuiltChunk]
    ) {
        let prev = subStateByRelay[relayKey]
        guard !chunks.isEmpty else {
            var emptyState = RelaySubscriptionState()
            if let prev {
                emptyState.pendingGeneration = prev.pendingGeneration &+ 1
                emptyState.preferCloseBeforeOpen = prev.preferCloseBeforeOpen
                emptyState.adaptiveChunkSize = prev.adaptiveChunkSize
            }
            subStateByRelay[relayKey] = emptyState
            cancelEOSETimeoutLocked(forRelayKey: relayKey)
            return
        }
        var slotPending: [Int: String] = [:]
        var slotBySub: [String: Int] = [:]
        slotPending.reserveCapacity(chunks.count)
        slotBySub.reserveCapacity(chunks.count)
        for chunk in chunks {
            slotPending[chunk.slotID] = chunk.subID
            slotBySub[chunk.subID] = chunk.slotID
        }
        var state = RelaySubscriptionState(
            liveSubIDs: [],
            pendingSubIDs: Set(chunks.map(\.subID)),
            pendingEOSEDSubIDs: [],
            pendingGeneration: 1,
            pendingIsFullRebuild: true,
            slotLiveSubID: [:],
            slotPendingSubID: slotPending,
            slotBySubID: slotBySub,
            replacesLiveSubID: [:]
        )
        if let prev {
            state.pendingGeneration = prev.pendingGeneration &+ 1
            state.preferCloseBeforeOpen = prev.preferCloseBeforeOpen
            state.adaptiveChunkSize = prev.adaptiveChunkSize
        }
        subStateByRelay[relayKey] = state
        scheduleEOSETimeoutLocked(forRelayKey: relayKey, generation: state.pendingGeneration)
    }

    /// Prunes expired registrations and updates relay subscriptions whenever the
    /// active owned pubkey set differs from the last filter sent to relays (including
    /// when a read path such as `/health` or `devices(forPubkeyHex:)` already
    /// pruned the expired entry before the sweep ran).
    public func sweepExpiredAndRefreshIfNeeded() {
        _ = store.pruneExpired()
        refreshSubscriptionsIfNeeded()
    }

    /// Re-sends the kind-1059 `#p` filter only if the owned pubkey set changed
    /// since the last frame sent to relays. When `subscriptionRefreshDebounceSeconds > 0`,
    /// coalesces rapid registration bursts into a single refresh.
    public func refreshSubscriptionsIfNeeded() {
        if subscriptionRefreshDebounceSeconds > 0 {
            scheduleDebouncedRefresh()
            return
        }
        subscriptionQueue.sync {
            performRefreshOnSubscriptionQueue(force: false)
        }
    }

    /// Re-sends the kind-1059 `#p` filter across all connected relays unconditionally.
    public func refreshSubscriptions() {
        let cancelled: DispatchWorkItem? = lock.withLock {
            let item = debouncedRefreshWorkItem
            debouncedRefreshWorkItem = nil
            return item
        }
        cancelled?.cancel()
        subscriptionQueue.sync {
            performRefreshOnSubscriptionQueue(force: true)
        }
    }

    private func scheduleDebouncedRefresh() {
        let workItemToSchedule: DispatchWorkItem? = lock.withLock {
            guard !isStopped, debouncedRefreshWorkItem == nil else { return nil }
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.withLock {
                    self.debouncedRefreshWorkItem = nil
                }
                self.performRefreshOnSubscriptionQueue(force: false)
            }
            debouncedRefreshWorkItem = item
            return item
        }
        if let item = workItemToSchedule {
            let delayMs = max(1, Int((subscriptionRefreshDebounceSeconds * 1000).rounded()))
            subscriptionQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: item)
        }
    }

    private enum RefreshPlan {
        case noOp
        case closeAll
        case fullRebuild(slots: [ChunkSlot], subIDs: [String], nextSlotID: Int)
        case incremental(
            updatedSlots: [ChunkSlot],
            dirtySlots: [ChunkSlot],
            dirtySubIDs: [String],
            removedSlotIDs: Set<Int>,
            nextSlotID: Int
        )
    }

    /// Executes inside `subscriptionQueue` so pubkey reads, state mutations, and outbound
    /// `REQ`/`CLOSE` wire dispatch are strictly serialized with zero TOCTOU or wire-order races.
    private func performRefreshOnSubscriptionQueue(force: Bool) {
        let currentStoreGen = store.currentPubkeyGenerationWithPruneIfDue()
        let currentTopoGen = topologyGenerationProvider?()

        // O(1) fast-path when neither store pubkey set nor cluster topology changed.
        if !force {
            let canSkip: Bool = lock.withLock {
                guard !isStopped, lastSubscribedPubkeys != nil else { return false }
                if ownedPubkeysFilter == nil {
                    return lastSubscribedStoreGen == currentStoreGen
                }
                if let currentTopoGen {
                    return lastSubscribedStoreGen == currentStoreGen
                        && lastSubscribedTopologyGen == currentTopoGen
                }
                return false
            }
            if canSkip {
                return
            }
        }

        let snapshot = currentOwnedPubkeysWithGenerations()
        let pubkeys = snapshot.pubkeys
        let postReadStoreGen = snapshot.storeGen
        let effectiveTopoGen = snapshot.topoGen
        let now = clock()
        let pubkeySet = Set(pubkeys)

        // Phase 1 (under lock): inspect change, plan full vs incremental slots,
        // reserve subIDs, and plan full adaptive rebuilds for any relay whose
        // adaptive chunk size diverges from the global `logicalChunkSlots`.
        let phase1: (plan: RefreshPlan, adaptivePlans: [Int: (slots: [ChunkSlot], subIDs: [String])]) = lock.withLock {
            guard !isStopped else { return (.noOp, [:]) }
            if !force && lastSubscribedPubkeys == pubkeys {
                lastSubscribedStoreGen = postReadStoreGen
                lastSubscribedTopologyGen = effectiveTopoGen
                return (.noOp, [:])
            }
            if pubkeys.isEmpty {
                return (.closeAll, [:])
            }

            var adaptivePlans: [Int: (slots: [ChunkSlot], subIDs: [String])] = [:]
            var neededAdaptiveSizes = Set<Int>()
            for state in subStateByRelay.values {
                if let adaptiveSize = state.adaptiveChunkSize, adaptiveSize > maxPubkeysPerSubscription {
                    neededAdaptiveSizes.insert(adaptiveSize)
                }
            }
            for adaptiveSize in neededAdaptiveSizes.sorted() {
                let adaptiveSlots = Self.buildChunkSlots(pubkeys: pubkeys, chunkSize: adaptiveSize)
                let adaptiveSubIDs = reserveSubscriptionIDsLocked(count: adaptiveSlots.count)
                adaptivePlans[adaptiveSize] = (slots: adaptiveSlots, subIDs: adaptiveSubIDs)
            }

            let topologyChanged = (effectiveTopoGen != nil && lastSubscribedTopologyGen != effectiveTopoGen)
                || (topologyGenerationProvider != nil && effectiveTopoGen == nil)
            let anyRelayPendingFull = subStateByRelay.values.contains {
                $0.pendingIsFullRebuild && !$0.pendingSubIDs.isEmpty
            }
            let canIncremental = incrementalChunkRefresh
                && !force
                && !topologyChanged
                && lastSubscribedPubkeys != nil
                && !logicalChunkSlots.isEmpty
                && !anyRelayPendingFull

            if canIncremental {
                let added = pubkeySet.subtracting(lastSubscribedPubkeySet).sorted()
                let removed = lastSubscribedPubkeySet.subtracting(pubkeySet)
                var updatedSlots = logicalChunkSlots
                var nextSlotID = nextChunkSlotID
                var dirtySlotIDs = Set<Int>()
                var removedSlotIDs = Set<Int>()

                if !removed.isEmpty {
                    var keptSlots: [ChunkSlot] = []
                    keptSlots.reserveCapacity(updatedSlots.count)
                    for var slot in updatedSlots {
                        let beforeCount = slot.pubkeys.count
                        slot.pubkeys.removeAll { removed.contains($0) }
                        if slot.pubkeys.count != beforeCount {
                            if slot.pubkeys.isEmpty {
                                removedSlotIDs.insert(slot.slotID)
                            } else {
                                dirtySlotIDs.insert(slot.slotID)
                                keptSlots.append(slot)
                            }
                        } else {
                            keptSlots.append(slot)
                        }
                    }
                    updatedSlots = keptSlots
                }

                for pk in added {
                    // Prefer an already-dirty slot with headroom, then any slot with headroom.
                    if let dirtyIdx = updatedSlots.firstIndex(where: {
                        dirtySlotIDs.contains($0.slotID) && $0.pubkeys.count < maxPubkeysPerSubscription
                    }) {
                        updatedSlots[dirtyIdx].pubkeys.append(pk)
                        updatedSlots[dirtyIdx].pubkeys.sort()
                    } else if let openIdx = updatedSlots.firstIndex(where: {
                        $0.pubkeys.count < maxPubkeysPerSubscription
                    }) {
                        updatedSlots[openIdx].pubkeys.append(pk)
                        updatedSlots[openIdx].pubkeys.sort()
                        dirtySlotIDs.insert(updatedSlots[openIdx].slotID)
                    } else {
                        let newSlot = ChunkSlot(slotID: nextSlotID, pubkeys: [pk])
                        nextSlotID += 1
                        updatedSlots.append(newSlot)
                        dirtySlotIDs.insert(newSlot.slotID)
                    }
                }

                let dirtySlots = updatedSlots.filter { dirtySlotIDs.contains($0.slotID) }
                let dirtySubIDs = reserveSubscriptionIDsLocked(count: dirtySlots.count)
                return (
                    .incremental(
                        updatedSlots: updatedSlots,
                        dirtySlots: dirtySlots,
                        dirtySubIDs: dirtySubIDs,
                        removedSlotIDs: removedSlotIDs,
                        nextSlotID: nextSlotID
                    ),
                    adaptivePlans
                )
            } else {
                let slots = partitionIntoChunkSlots(pubkeys, startingSlotID: 0)
                let subIDs = reserveSubscriptionIDsLocked(count: slots.count)
                return (.fullRebuild(slots: slots, subIDs: subIDs, nextSlotID: slots.count), adaptivePlans)
            }
        }
        let plan = phase1.plan

        // Phase 2 (UNLOCKED): serialize REQ JSON frames without blocking inbound relay handling.
        let builtChunks: [BuiltChunk]
        switch plan {
        case .noOp:
            return
        case .closeAll:
            builtChunks = []
        case .fullRebuild(let slots, let subIDs, _):
            builtChunks = serializeBuiltChunks(slots: slots, subIDs: subIDs, now: now)
            guard !builtChunks.isEmpty else { return }
        case .incremental(_, let dirtySlots, let dirtySubIDs, _, _):
            builtChunks = serializeBuiltChunks(slots: dirtySlots, subIDs: dirtySubIDs, now: now)
        }
        var adaptiveBuiltChunksBySize: [Int: [BuiltChunk]] = [:]
        for (adaptiveSize, adaptivePlan) in phase1.adaptivePlans {
            adaptiveBuiltChunksBySize[adaptiveSize] = serializeBuiltChunks(
                slots: adaptivePlan.slots,
                subIDs: adaptivePlan.subIDs,
                now: now
            )
        }

        // Phase 3 (under lock): commit state and gather outbound frame batches.
        var outgoingLogicalFrames: [String] = []
        var outgoingSimulated: [(@Sendable (String) -> Void, [String])] = []

        #if os(Linux)
        var outgoingSockets: [(WebSocket, [String])] = []
        lock.withLock {
            guard !isStopped else { return }
            lastSubscribedPubkeys = pubkeys
            lastSubscribedPubkeySet = pubkeySet
            lastSubscribedStoreGen = postReadStoreGen
            lastSubscribedTopologyGen = effectiveTopoGen

            switch plan {
            case .noOp:
                return
            case .closeAll:
                logicalChunkSlots.removeAll()
                nextChunkSlotID = 0
                logicalSlotSubIDs.removeAll()
                for (url, ws) in socketsByURL {
                    let key = url.absoluteString
                    let frames = closeAllSubscriptionsLocked(forRelayKey: key)
                    if !frames.isEmpty { outgoingSockets.append((ws, frames)) }
                }
                for (key, sender) in simulatedSendersByRelay {
                    let frames = closeAllSubscriptionsLocked(forRelayKey: key)
                    if !frames.isEmpty { outgoingSimulated.append((sender, frames)) }
                }
                for active in logicalActiveSubIDs {
                    outgoingLogicalFrames.append(makeCloseFrame(subID: active))
                }
                logicalActiveSubIDs.removeAll()

            case .fullRebuild(let slots, _, let nextSlotID):
                logicalChunkSlots = slots
                nextChunkSlotID = nextSlotID
                logicalSlotSubIDs = Dictionary(uniqueKeysWithValues: builtChunks.map { ($0.slotID, $0.subID) })
                for (url, ws) in socketsByURL {
                    let key = url.absoluteString
                    let frames = applyRefreshToRelayLocked(
                        relayKey: key,
                        isFullRebuild: true,
                        globalBuiltChunks: builtChunks,
                        removedSlotIDs: [],
                        adaptiveBuiltChunksBySize: adaptiveBuiltChunksBySize
                    )
                    if !frames.isEmpty { outgoingSockets.append((ws, frames)) }
                }
                for (key, sender) in simulatedSendersByRelay {
                    let frames = applyRefreshToRelayLocked(
                        relayKey: key,
                        isFullRebuild: true,
                        globalBuiltChunks: builtChunks,
                        removedSlotIDs: [],
                        adaptiveBuiltChunksBySize: adaptiveBuiltChunksBySize
                    )
                    if !frames.isEmpty { outgoingSimulated.append((sender, frames)) }
                }
                logicalActiveSubIDs = builtChunks.map(\.subID)
                outgoingLogicalFrames.append(contentsOf: builtChunks.map(\.frame))

            case .incremental(let updatedSlots, _, _, let removedSlotIDs, let nextSlotID):
                logicalChunkSlots = updatedSlots
                nextChunkSlotID = nextSlotID
                for (url, ws) in socketsByURL {
                    let key = url.absoluteString
                    let frames = applyRefreshToRelayLocked(
                        relayKey: key,
                        isFullRebuild: false,
                        globalBuiltChunks: builtChunks,
                        removedSlotIDs: removedSlotIDs,
                        adaptiveBuiltChunksBySize: adaptiveBuiltChunksBySize
                    )
                    if !frames.isEmpty { outgoingSockets.append((ws, frames)) }
                }
                for (key, sender) in simulatedSendersByRelay {
                    let frames = applyRefreshToRelayLocked(
                        relayKey: key,
                        isFullRebuild: false,
                        globalBuiltChunks: builtChunks,
                        removedSlotIDs: removedSlotIDs,
                        adaptiveBuiltChunksBySize: adaptiveBuiltChunksBySize
                    )
                    if !frames.isEmpty { outgoingSimulated.append((sender, frames)) }
                }
                for removedSlot in removedSlotIDs.sorted() {
                    if let oldID = logicalSlotSubIDs.removeValue(forKey: removedSlot) {
                        outgoingLogicalFrames.append(makeCloseFrame(subID: oldID))
                    }
                }
                for chunk in builtChunks {
                    logicalSlotSubIDs[chunk.slotID] = chunk.subID
                    outgoingLogicalFrames.append(chunk.frame)
                }
                logicalActiveSubIDs = updatedSlots.compactMap { logicalSlotSubIDs[$0.slotID] }
            }
        }
        for (ws, frames) in outgoingSockets {
            Self.sendOrdered(frames, on: ws)
        }
        #else
        var outgoingSenders: [(SerialWebSocketTaskSender, [String])] = []
        lock.withLock {
            guard !isStopped else { return }
            lastSubscribedPubkeys = pubkeys
            lastSubscribedPubkeySet = pubkeySet
            lastSubscribedStoreGen = postReadStoreGen
            lastSubscribedTopologyGen = effectiveTopoGen

            switch plan {
            case .noOp:
                return
            case .closeAll:
                logicalChunkSlots.removeAll()
                nextChunkSlotID = 0
                logicalSlotSubIDs.removeAll()
                for (url, sender) in sendersByURL {
                    let key = url.absoluteString
                    let frames = closeAllSubscriptionsLocked(forRelayKey: key)
                    if !frames.isEmpty { outgoingSenders.append((sender, frames)) }
                }
                for (key, sender) in simulatedSendersByRelay {
                    let frames = closeAllSubscriptionsLocked(forRelayKey: key)
                    if !frames.isEmpty { outgoingSimulated.append((sender, frames)) }
                }
                for active in logicalActiveSubIDs {
                    outgoingLogicalFrames.append(makeCloseFrame(subID: active))
                }
                logicalActiveSubIDs.removeAll()

            case .fullRebuild(let slots, _, let nextSlotID):
                logicalChunkSlots = slots
                nextChunkSlotID = nextSlotID
                logicalSlotSubIDs = Dictionary(uniqueKeysWithValues: builtChunks.map { ($0.slotID, $0.subID) })
                for (url, sender) in sendersByURL {
                    let key = url.absoluteString
                    let frames = applyRefreshToRelayLocked(
                        relayKey: key,
                        isFullRebuild: true,
                        globalBuiltChunks: builtChunks,
                        removedSlotIDs: [],
                        adaptiveBuiltChunksBySize: adaptiveBuiltChunksBySize
                    )
                    if !frames.isEmpty { outgoingSenders.append((sender, frames)) }
                }
                for (key, sender) in simulatedSendersByRelay {
                    let frames = applyRefreshToRelayLocked(
                        relayKey: key,
                        isFullRebuild: true,
                        globalBuiltChunks: builtChunks,
                        removedSlotIDs: [],
                        adaptiveBuiltChunksBySize: adaptiveBuiltChunksBySize
                    )
                    if !frames.isEmpty { outgoingSimulated.append((sender, frames)) }
                }
                logicalActiveSubIDs = builtChunks.map(\.subID)
                outgoingLogicalFrames.append(contentsOf: builtChunks.map(\.frame))

            case .incremental(let updatedSlots, _, _, let removedSlotIDs, let nextSlotID):
                logicalChunkSlots = updatedSlots
                nextChunkSlotID = nextSlotID
                for (url, sender) in sendersByURL {
                    let key = url.absoluteString
                    let frames = applyRefreshToRelayLocked(
                        relayKey: key,
                        isFullRebuild: false,
                        globalBuiltChunks: builtChunks,
                        removedSlotIDs: removedSlotIDs,
                        adaptiveBuiltChunksBySize: adaptiveBuiltChunksBySize
                    )
                    if !frames.isEmpty { outgoingSenders.append((sender, frames)) }
                }
                for (key, sender) in simulatedSendersByRelay {
                    let frames = applyRefreshToRelayLocked(
                        relayKey: key,
                        isFullRebuild: false,
                        globalBuiltChunks: builtChunks,
                        removedSlotIDs: removedSlotIDs,
                        adaptiveBuiltChunksBySize: adaptiveBuiltChunksBySize
                    )
                    if !frames.isEmpty { outgoingSimulated.append((sender, frames)) }
                }
                for removedSlot in removedSlotIDs.sorted() {
                    if let oldID = logicalSlotSubIDs.removeValue(forKey: removedSlot) {
                        outgoingLogicalFrames.append(makeCloseFrame(subID: oldID))
                    }
                }
                for chunk in builtChunks {
                    logicalSlotSubIDs[chunk.slotID] = chunk.subID
                    outgoingLogicalFrames.append(chunk.frame)
                }
                logicalActiveSubIDs = updatedSlots.compactMap { logicalSlotSubIDs[$0.slotID] }
            }
        }
        for (sender, frames) in outgoingSenders {
            sender.enqueue(frames)
        }
        #endif

        for (sender, frames) in outgoingSimulated {
            for frame in frames { sender(frame) }
        }
        for frame in outgoingLogicalFrames {
            frameSender?(frame)
        }
    }

    /// Re-subscribes a single relay after a `CLOSED` frame or EOSE stall without disturbing healthy peers.
    private func recoverSingleRelayOnSubscriptionQueue(relayKey: String) {
        let pubkeys = currentOwnedPubkeys()
        let now = clock()
        let planned: (slots: [ChunkSlot], subIDs: [String])? = lock.withLock {
            guard !isStopped else { return nil }
            let url = URL(string: relayKey)
            #if os(Linux)
            let hasTransport = url.flatMap { socketsByURL[$0] } != nil || simulatedSendersByRelay[relayKey] != nil
            #else
            let hasTransport = url.flatMap { sendersByURL[$0] } != nil || simulatedSendersByRelay[relayKey] != nil
            #endif
            guard hasTransport else { return nil }
            guard !pubkeys.isEmpty else { return ([], []) }
            let relayAdaptiveChunk = subStateByRelay[relayKey]?.adaptiveChunkSize
            let slots: [ChunkSlot]
            if let relayAdaptiveChunk, relayAdaptiveChunk > maxPubkeysPerSubscription {
                slots = Self.buildChunkSlots(pubkeys: pubkeys, chunkSize: relayAdaptiveChunk)
            } else {
                slots = activeChunkSlotsLocked(fallbackPubkeys: pubkeys)
            }
            let subIDs = reserveSubscriptionIDsLocked(count: slots.count)
            return (slots, subIDs)
        }
        guard let planned else { return }
        let builtChunks = planned.slots.isEmpty
            ? []
            : serializeBuiltChunks(slots: planned.slots, subIDs: planned.subIDs, now: now)

        var outgoingSimulated: (@Sendable (String) -> Void, [String])?
        #if os(Linux)
        var outgoingSocket: (WebSocket, [String])?
        lock.withLock {
            guard !isStopped else { return }
            let url = URL(string: relayKey)
            let ws = url.flatMap { socketsByURL[$0] }
            let sim = simulatedSendersByRelay[relayKey]
            guard ws != nil || sim != nil else { return }

            let frames: [String]
            if pubkeys.isEmpty {
                frames = closeAllSubscriptionsLocked(forRelayKey: relayKey)
            } else {
                guard !builtChunks.isEmpty else { return }
                frames = openPendingSubscriptionsLocked(newChunks: builtChunks, forRelayKey: relayKey)
            }
            if let ws, !frames.isEmpty { outgoingSocket = (ws, frames) }
            if let sim, !frames.isEmpty { outgoingSimulated = (sim, frames) }
        }
        if let (ws, frames) = outgoingSocket {
            Self.sendOrdered(frames, on: ws)
        }
        #else
        var outgoingSender: (SerialWebSocketTaskSender, [String])?
        lock.withLock {
            guard !isStopped else { return }
            let url = URL(string: relayKey)
            let sender = url.flatMap { sendersByURL[$0] }
            let sim = simulatedSendersByRelay[relayKey]
            guard sender != nil || sim != nil else { return }

            let frames: [String]
            if pubkeys.isEmpty {
                frames = closeAllSubscriptionsLocked(forRelayKey: relayKey)
            } else {
                guard !builtChunks.isEmpty else { return }
                frames = openPendingSubscriptionsLocked(newChunks: builtChunks, forRelayKey: relayKey)
            }
            if let sender, !frames.isEmpty { outgoingSender = (sender, frames) }
            if let sim, !frames.isEmpty { outgoingSimulated = (sim, frames) }
        }
        if let (sender, frames) = outgoingSender {
            sender.enqueue(frames)
        }
        #endif

        if let (sim, frames) = outgoingSimulated {
            for frame in frames { sim(frame) }
        }
    }

    #if os(Linux)
    private static func sendOrdered(_ frames: [String], on ws: WebSocket) {
        guard !frames.isEmpty else { return }
        let box = LinuxWebSocketBox(ws: ws)
        box.ws.eventLoop.execute {
            for frame in frames {
                box.ws.send(frame)
            }
        }
    }

    private static func closeAsync(_ ws: WebSocket) {
        let box = LinuxWebSocketBox(ws: ws)
        box.ws.eventLoop.execute {
            _ = box.ws.close(code: .goingAway)
        }
    }
    #endif

    private func closeAllSubscriptionsLocked(forRelayKey key: String) -> [String] {
        cancelEOSETimeoutLocked(forRelayKey: key)
        var state = subStateByRelay[key] ?? RelaySubscriptionState()
        let allIDs = state.pendingSubIDs
            .union(state.pendingEOSEDSubIDs)
            .union(state.liveSubIDs)
            .sorted()
        state.pendingSubIDs.removeAll()
        state.pendingEOSEDSubIDs.removeAll()
        state.liveSubIDs.removeAll()
        state.slotLiveSubID.removeAll()
        state.slotPendingSubID.removeAll()
        state.slotBySubID.removeAll()
        state.replacesLiveSubID.removeAll()
        state.pendingIsFullRebuild = true
        state.pendingGeneration &+= 1
        subStateByRelay[key] = state
        return allIDs.map { makeCloseFrame(subID: $0) }
    }

    private func openPendingSubscriptionsLocked(
        newChunks: [BuiltChunk],
        forRelayKey key: String
    ) -> [String] {
        var state = subStateByRelay[key] ?? RelaySubscriptionState()
        var frames: [String] = []
        // Close any superseded pending chunks that never finished EOSE as a full generation.
        // Normally keeps `liveSubIDs` open (make-before-break) until all new chunks hit EOSE;
        // when this relay previously rejected subscriptions due to `max_subscriptions` limits
        // (`preferCloseBeforeOpen == true`), close old live subs FIRST so peak open `REQ`s
        // never double during rebuilds.
        let supersededPending = state.pendingSubIDs
            .union(state.pendingEOSEDSubIDs)
            .subtracting(state.liveSubIDs)
            .sorted()
        for oldPending in supersededPending {
            frames.append(makeCloseFrame(subID: oldPending))
            state.slotBySubID.removeValue(forKey: oldPending)
            state.replacesLiveSubID.removeValue(forKey: oldPending)
        }
        if state.preferCloseBeforeOpen && !state.liveSubIDs.isEmpty {
            let oldLive = state.liveSubIDs.sorted()
            for oldID in oldLive {
                frames.append(makeCloseFrame(subID: oldID))
                state.slotBySubID.removeValue(forKey: oldID)
                state.replacesLiveSubID.removeValue(forKey: oldID)
            }
            state.liveSubIDs.removeAll()
            state.slotLiveSubID.removeAll()
        }
        state.pendingSubIDs = Set(newChunks.map(\.subID))
        state.pendingEOSEDSubIDs.removeAll()
        state.pendingIsFullRebuild = true
        state.slotPendingSubID.removeAll()
        state.replacesLiveSubID.removeAll()
        for chunk in newChunks {
            state.slotPendingSubID[chunk.slotID] = chunk.subID
            state.slotBySubID[chunk.subID] = chunk.slotID
        }
        state.pendingGeneration &+= 1
        let gen = state.pendingGeneration
        subStateByRelay[key] = state
        if !state.pendingSubIDs.isEmpty {
            scheduleEOSETimeoutLocked(forRelayKey: key, generation: gen)
        } else {
            cancelEOSETimeoutLocked(forRelayKey: key)
        }
        frames.append(contentsOf: newChunks.map(\.frame))
        return frames
    }

    /// Replaces only the affected chunk slots on a single relay using per-slot make-before-break:
    /// unaffected chunks stay live with zero `REQ`/`CLOSE` churn.
    private func applyIncrementalChunkUpdateLocked(
        dirtyChunks: [BuiltChunk],
        removedSlotIDs: Set<Int>,
        forRelayKey key: String
    ) -> [String] {
        var state = subStateByRelay[key] ?? RelaySubscriptionState()
        var frames: [String] = []

        for removedSlot in removedSlotIDs.sorted() {
            var toClose: [String] = []
            if let liveID = state.slotLiveSubID.removeValue(forKey: removedSlot) {
                state.liveSubIDs.remove(liveID)
                state.slotBySubID.removeValue(forKey: liveID)
                toClose.append(liveID)
            }
            if let pendID = state.slotPendingSubID.removeValue(forKey: removedSlot) {
                state.pendingSubIDs.remove(pendID)
                state.pendingEOSEDSubIDs.remove(pendID)
                state.slotBySubID.removeValue(forKey: pendID)
                state.replacesLiveSubID.removeValue(forKey: pendID)
                if !toClose.contains(pendID) {
                    toClose.append(pendID)
                }
            }
            for id in toClose.sorted() {
                frames.append(makeCloseFrame(subID: id))
            }
        }

        for chunk in dirtyChunks {
            if let oldPending = state.slotPendingSubID[chunk.slotID], oldPending != chunk.subID {
                state.pendingSubIDs.remove(oldPending)
                state.pendingEOSEDSubIDs.remove(oldPending)
                state.slotBySubID.removeValue(forKey: oldPending)
                state.replacesLiveSubID.removeValue(forKey: oldPending)
                frames.append(makeCloseFrame(subID: oldPending))
            }
            if state.preferCloseBeforeOpen, let liveID = state.slotLiveSubID.removeValue(forKey: chunk.slotID) {
                state.liveSubIDs.remove(liveID)
                state.slotBySubID.removeValue(forKey: liveID)
                frames.append(makeCloseFrame(subID: liveID))
            }
            state.slotPendingSubID[chunk.slotID] = chunk.subID
            state.slotBySubID[chunk.subID] = chunk.slotID
            state.pendingSubIDs.insert(chunk.subID)
            if let liveID = state.slotLiveSubID[chunk.slotID] {
                state.replacesLiveSubID[chunk.subID] = liveID
            }
            frames.append(chunk.frame)
        }

        state.pendingIsFullRebuild = false
        state.pendingGeneration &+= 1
        let gen = state.pendingGeneration
        subStateByRelay[key] = state
        if !state.pendingSubIDs.isEmpty {
            scheduleEOSETimeoutLocked(forRelayKey: key, generation: gen)
        } else {
            cancelEOSETimeoutLocked(forRelayKey: key)
        }
        return frames
    }

    /// Applies a global refresh plan to a single relay. Relays with an adaptive chunk size
    /// larger than `maxPubkeysPerSubscription` use their own coalesced slot layout rather
    /// than the smaller global `logicalChunkSlots`, so they must be rebuilt with their
    /// adaptive chunks rather than patched with incompatible global incremental diffs.
    private func applyRefreshToRelayLocked(
        relayKey: String,
        isFullRebuild: Bool,
        globalBuiltChunks: [BuiltChunk],
        removedSlotIDs: Set<Int>,
        adaptiveBuiltChunksBySize: [Int: [BuiltChunk]]
    ) -> [String] {
        if let adaptiveSize = subStateByRelay[relayKey]?.adaptiveChunkSize,
           adaptiveSize > maxPubkeysPerSubscription {
            if let adaptiveChunks = adaptiveBuiltChunksBySize[adaptiveSize], !adaptiveChunks.isEmpty {
                return openPendingSubscriptionsLocked(newChunks: adaptiveChunks, forRelayKey: relayKey)
            }
            scheduleClosedRecoveryLocked(forRelayKey: relayKey, backoffExponent: 0)
            return []
        }
        if isFullRebuild {
            return openPendingSubscriptionsLocked(newChunks: globalBuiltChunks, forRelayKey: relayKey)
        }
        return applyIncrementalChunkUpdateLocked(
            dirtyChunks: globalBuiltChunks,
            removedSlotIDs: removedSlotIDs,
            forRelayKey: relayKey
        )
    }

    private func cancelEOSETimeoutLocked(forRelayKey key: String) {
        if let existing = eoseTimersByRelay.removeValue(forKey: key) {
            existing.cancel()
        }
    }

    private func scheduleEOSETimeoutLocked(forRelayKey key: String, generation: UInt64) {
        cancelEOSETimeoutLocked(forRelayKey: key)
        guard !isStopped else { return }
        let workItem = DispatchWorkItem { [weak self] in
            self?.handleEOSETimeout(relayKey: key, generation: generation)
        }
        eoseTimersByRelay[key] = workItem
        let delayMs = max(20, Int((eoseTimeoutSeconds * 1000).rounded()))
        subscriptionQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: workItem)
    }

    private func scheduleClosedRecoveryLocked(forRelayKey key: String, backoffExponent: Int = 0) {
        guard !isStopped, closedRecoveryWorkItemsByRelay[key] == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            _ = self.lock.withLock {
                self.closedRecoveryWorkItemsByRelay.removeValue(forKey: key)
            }
            self.recoverSingleRelayOnSubscriptionQueue(relayKey: key)
        }
        closedRecoveryWorkItemsByRelay[key] = workItem
        let clampedExp = max(0, min(4, backoffExponent))
        let scaledDelay = min(
            reconnectMaxDelaySeconds,
            closedRecoveryDelaySeconds * pow(2.0, Double(clampedExp))
        )
        let delayMs = max(10, Int((scaledDelay * 1000).rounded()))
        subscriptionQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: workItem)
    }

    private static func buildChunkSlots(pubkeys: [String], chunkSize: Int) -> [ChunkSlot] {
        let size = max(1, chunkSize)
        var slots: [ChunkSlot] = []
        slots.reserveCapacity((pubkeys.count + size - 1) / size)
        var idx = 0
        var slotID = 0
        while idx < pubkeys.count {
            let end = min(idx + size, pubkeys.count)
            slots.append(ChunkSlot(slotID: slotID, pubkeys: Array(pubkeys[idx..<end])))
            slotID += 1
            idx = end
        }
        return slots
    }

    internal static func isSubscriptionLimitClosedReason(_ reason: String) -> Bool {
        let lowered = reason.lowercased()
        if lowered.contains("too many")
            || lowered.contains("max_sub")
            || lowered.contains("max sub")
            || lowered.contains("subscription limit")
            || lowered.contains("rate-limit")
            || lowered.contains("rate limit") {
            return true
        }
        return lowered.contains("subscription") && lowered.contains("limit")
    }

    private func makeCloseFrame(subID: String) -> String {
        "[\"CLOSE\",\"\(subID)\"]"
    }

    private static func isSafeHexToken(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        }
    }

    private func makeReqFrame(subID: String, for pubkeys: [String], now: Date) -> String? {
        guard !pubkeys.isEmpty else { return nil }
        let since = max(0, Int(now.timeIntervalSince1970 - Self.subscriptionSinceLookbackSeconds))
        if pubkeys.allSatisfy(Self.isSafeHexToken) {
            var out = String()
            out.reserveCapacity(64 + subID.utf8.count + pubkeys.count * 67)
            out.append("[\"REQ\",\"")
            out.append(subID)
            out.append("\",{\"kinds\":[1059],\"#p\":[")
            for (idx, pk) in pubkeys.enumerated() {
                if idx > 0 { out.append(",") }
                out.append("\"")
                out.append(pk)
                out.append("\"")
            }
            out.append("],\"limit\":0,\"since\":")
            out.append(String(since))
            out.append("}]")
            return out
        }
        let filter: [String: Any] = [
            "kinds": [1059],
            "#p": pubkeys,
            "limit": 0,
            "since": since
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: ["REQ", subID, filter]),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }

    private func scheduleReconnect(url: URL, epoch: UInt64) {
        let scheduled: (delayMs: Int, workItem: DispatchWorkItem)? = lock.withLock {
            guard isRunning, runEpoch == epoch, reconnectTimersByURL[url] == nil else {
                return nil
            }
            let attempt = reconnectAttemptByURL[url] ?? 0
            reconnectAttemptByURL[url] = attempt + 1
            let delay = Self.reconnectDelay(
                attempt: attempt,
                baseDelay: reconnectBaseDelaySeconds,
                maxDelay: reconnectMaxDelaySeconds
            )
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                _ = self.lock.withLock {
                    self.reconnectTimersByURL.removeValue(forKey: url)
                }
                self.connect(url: url, expectedEpoch: epoch)
            }
            reconnectTimersByURL[url] = workItem
            return (max(10, Int((delay * 1000).rounded())), workItem)
        }
        if let scheduled {
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + .milliseconds(scheduled.delayMs),
                execute: scheduled.workItem
            )
        }
    }

    private func connect(url: URL, expectedEpoch: UInt64? = nil) {
        let epoch: UInt64? = lock.withLock {
            guard isRunning else { return nil }
            if let expectedEpoch, expectedEpoch != runEpoch { return nil }
            return runEpoch
        }
        guard let epoch else { return }
        let relayKey = url.absoluteString
        let relayInbound = inboundQueue(forRelayKey: relayKey)
        let relayBudget = inboundBudget(forRelayKey: relayKey)

        #if os(Linux)
        let attemptID = UUID()
        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let timedOut: Bool = self.lock.withLock {
                guard self.connectAttemptsByURL[url]?.id == attemptID else { return false }
                self.connectAttemptsByURL.removeValue(forKey: url)
                return self.isRunning && self.runEpoch == epoch && self.socketsByURL[url] == nil
            }
            if timedOut {
                Self.logWarning("WebSocket handshake timed out for \(Self.relayHostLabel(relayKey))")
                self.scheduleReconnect(url: url, epoch: epoch)
            }
        }
        let installedAttempt: Bool = lock.withLock {
            guard isRunning, runEpoch == epoch else { return false }
            connectAttemptsByURL[url]?.timeout.cancel()
            connectAttemptsByURL[url] = (id: attemptID, timeout: timeoutWorkItem)
            return true
        }
        guard installedAttempt else { return }
        let timeoutMs = max(50, Int((connectTimeoutSeconds * 1000).rounded()))
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + .milliseconds(timeoutMs),
            execute: timeoutWorkItem
        )

        WebSocket.connect(
            to: url.absoluteString,
            configuration: WebSocketClient.Configuration(maxFrameSize: maxInboundFrameBytes),
            on: eventLoopGroup
        ) { [weak self] ws in
            guard let self else {
                _ = ws.close()
                return
            }
            // Validate connect attempt immediately on upgrade; close stale/timed-out sockets.
            let attemptValid: Bool = self.lock.withLock {
                guard self.isRunning, self.runEpoch == epoch,
                      self.connectAttemptsByURL[url]?.id == attemptID else {
                    return false
                }
                self.connectAttemptsByURL.removeValue(forKey: url)?.timeout.cancel()
                return true
            }
            guard attemptValid else {
                _ = ws.close(code: .goingAway)
                return
            }

            // Enable automatic WebSocket ping/pong keepalive on Linux (closes dead half-open sockets).
            ws.pingInterval = .seconds(Int64(max(1, Int(self.pingIntervalSeconds.rounded()))))

            // Offload all JSON parsing, Schnorr verification, and store access off the NIO EventLoop
            // onto a per-relay serial queue bounded by `RelayIngressBudget` so EventLoop latency
            // stays sub-millisecond and bursty frames cannot accumulate unbounded RAM.
            ws.onText { [weak self] _, text in
                _ = self?.enqueueInboundFrame(text, fromRelay: relayKey, queue: relayInbound, budget: relayBudget)
            }

            // Enqueue subscription registration BEFORE attaching `onClose` so close cleanup
            // can never overtake initial registration on `subscriptionQueue`.
            let wsBox = LinuxWebSocketBox(ws: ws)
            self.subscriptionQueue.async { [weak self] in
                guard let self else {
                    Self.closeAsync(wsBox.ws)
                    return
                }
                let pubkeys = self.currentOwnedPubkeys()
                let now = self.clock()
                let planned: (slots: [ChunkSlot], subIDs: [String])? = self.lock.withLock {
                    guard self.isRunning, self.runEpoch == epoch else { return nil }
                    let slots = self.activeChunkSlotsLocked(forRelayKey: relayKey, fallbackPubkeys: pubkeys)
                    let subIDs = self.reserveSubscriptionIDsLocked(count: slots.count)
                    return (slots, subIDs)
                }
                guard let planned else {
                    Self.closeAsync(wsBox.ws)
                    return
                }
                let builtChunks = self.serializeBuiltChunks(slots: planned.slots, subIDs: planned.subIDs, now: now)
                let connectOutcome: (stillRunning: Bool, displaced: WebSocket?, initialReqs: [String]) = self.lock.withLock {
                    guard self.isRunning, self.runEpoch == epoch else {
                        return (false, nil, [])
                    }
                    let displaced = self.socketsByURL.updateValue(wsBox.ws, forKey: url)
                    self.connectedRelayKeys.insert(relayKey)
                    self.installFullConnectionStateLocked(relayKey: relayKey, chunks: builtChunks)
                    return (true, displaced, builtChunks.map(\.frame))
                }
                if let displaced = connectOutcome.displaced, displaced !== wsBox.ws {
                    Self.closeAsync(displaced)
                }
                guard connectOutcome.stillRunning else {
                    Self.closeAsync(wsBox.ws)
                    return
                }
                Self.sendOrdered(connectOutcome.initialReqs, on: wsBox.ws)
            }

            ws.onClose.whenComplete { [weak self] _ in
                guard let self else { return }
                self.subscriptionQueue.async { [weak self] in
                    guard let self else { return }
                    let shouldReconnect = self.lock.withLock { () -> Bool in
                        guard self.socketsByURL[url] === wsBox.ws else { return false }
                        self.socketsByURL.removeValue(forKey: url)
                        self.connectedRelayKeys.remove(relayKey)
                        self.subStateByRelay.removeValue(forKey: relayKey)
                        self.cancelEOSETimeoutLocked(forRelayKey: relayKey)
                        self.closedRecoveryWorkItemsByRelay.removeValue(forKey: relayKey)?.cancel()
                        return self.isRunning && self.runEpoch == epoch
                    }
                    guard shouldReconnect else { return }
                    Self.logWarning("relay disconnected: \(Self.relayHostLabel(relayKey))")
                    self.scheduleReconnect(url: url, epoch: epoch)
                }
            }
        }.whenFailure { [weak self] error in
            guard let self else { return }
            let shouldReconnect: Bool = self.lock.withLock {
                guard self.connectAttemptsByURL[url]?.id == attemptID else { return false }
                self.connectAttemptsByURL.removeValue(forKey: url)?.timeout.cancel()
                return self.isRunning && self.runEpoch == epoch && self.socketsByURL[url] == nil
            }
            guard shouldReconnect else { return }
            Self.logWarning("relay connect failed for \(Self.relayHostLabel(relayKey)): \(Self.scrubbedErrorSummary(error))")
            self.scheduleReconnect(url: url, epoch: epoch)
        }
        #else
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = maxInboundFrameBytes
        let taskSender = SerialWebSocketTaskSender(task: task)

        let connectOutcome: (stillRunning: Bool, displacedTask: URLSessionWebSocketTask?, displacedSender: SerialWebSocketTaskSender?, initialReqs: [String]) = subscriptionQueue.sync {
            let pubkeys = currentOwnedPubkeys()
            let now = clock()
            let planned: (slots: [ChunkSlot], subIDs: [String])? = lock.withLock {
                guard isRunning, runEpoch == epoch else { return nil }
                let slots = activeChunkSlotsLocked(forRelayKey: relayKey, fallbackPubkeys: pubkeys)
                let subIDs = reserveSubscriptionIDsLocked(count: slots.count)
                return (slots, subIDs)
            }
            guard let planned else {
                return (false, nil, nil, [])
            }
            let builtChunks = serializeBuiltChunks(slots: planned.slots, subIDs: planned.subIDs, now: now)
            let result: (Bool, URLSessionWebSocketTask?, SerialWebSocketTaskSender?, [String]) = lock.withLock {
                guard isRunning, runEpoch == epoch else {
                    return (false, nil, nil, [])
                }
                let displacedTask = tasksByURL.updateValue(task, forKey: url)
                let displacedSender = sendersByURL.updateValue(taskSender, forKey: url)
                pingTimersByURL.removeValue(forKey: url)?.cancel()
                awaitingPongByURL.removeValue(forKey: url)
                handshakeTimeoutsByURL.removeValue(forKey: url)?.cancel()
                connectedRelayKeys.remove(relayKey)
                installFullConnectionStateLocked(relayKey: relayKey, chunks: builtChunks)
                return (true, displacedTask, displacedSender, builtChunks.map(\.frame))
            }
            if result.0 {
                task.resume()
                taskSender.enqueue(result.3)
            }
            return result
        }
        if let displacedSender = connectOutcome.displacedSender {
            displacedSender.cancel()
        }
        if let displacedTask = connectOutcome.displacedTask, displacedTask !== task {
            displacedTask.cancel(with: .goingAway, reason: nil)
        }
        guard connectOutcome.stillRunning else {
            taskSender.cancel()
            task.cancel(with: .goingAway, reason: nil)
            return
        }

        // Enforce connect handshake timeout and start periodic WebSocket ping keepalive on macOS.
        startHandshakeTimeoutAndKeepalive(task: task, url: url, epoch: epoch)
        receiveLoop(task: task, url: url, epoch: epoch, inboundQueue: relayInbound, inboundBudget: relayBudget)
        #endif
    }

    #if !os(Linux)
    private func startHandshakeTimeoutAndKeepalive(task: URLSessionWebSocketTask, url: URL, epoch: UInt64) {
        let relayKey = url.absoluteString
        let handshakeTimeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let timedOut: Bool = self.lock.withLock {
                guard self.tasksByURL[url] === task,
                      !self.connectedRelayKeys.contains(relayKey),
                      self.isRunning, self.runEpoch == epoch else {
                    return false
                }
                self.handshakeTimeoutsByURL.removeValue(forKey: url)
                return true
            }
            if timedOut {
                Self.logWarning("WebSocket handshake timed out for \(Self.relayHostLabel(relayKey))")
                task.cancel(with: .goingAway, reason: nil)
            }
        }
        lock.withLock {
            guard tasksByURL[url] === task else { return }
            handshakeTimeoutsByURL[url]?.cancel()
            handshakeTimeoutsByURL[url] = handshakeTimeout
        }
        let timeoutMs = max(50, Int((connectTimeoutSeconds * 1000).rounded()))
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + .milliseconds(timeoutMs),
            execute: handshakeTimeout
        )

        // An immediate ping resolves as soon as the WebSocket HTTP 101 handshake completes.
        task.sendPing { [weak self] error in
            guard let self else { return }
            if let error {
                let isCurrent = self.lock.withLock { self.tasksByURL[url] === task }
                if isCurrent {
                    Self.logWarning("WebSocket handshake ping failed for \(Self.relayHostLabel(relayKey)): \(Self.scrubbedErrorSummary(error))")
                    task.cancel(with: .goingAway, reason: nil)
                }
                return
            }
            self.markMacRelayConnectedAndStartPings(task: task, url: url, epoch: epoch)
        }
    }

    private func markMacRelayConnectedAndStartPings(task: URLSessionWebSocketTask, url: URL, epoch: UInt64) {
        let relayKey = url.absoluteString
        lock.withLock {
            guard tasksByURL[url] === task, isRunning, runEpoch == epoch else { return }
            handshakeTimeoutsByURL.removeValue(forKey: url)?.cancel()
            connectedRelayKeys.insert(relayKey)
            guard pingTimersByURL[url] == nil else { return }
            let intervalMs = max(1000, Int((pingIntervalSeconds * 1000).rounded()))
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(
                deadline: .now() + .milliseconds(intervalMs),
                repeating: .milliseconds(intervalMs)
            )
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let shouldCancelDead: Bool = self.lock.withLock {
                    guard self.tasksByURL[url] === task, self.isRunning, self.runEpoch == epoch else {
                        return false
                    }
                    if self.awaitingPongByURL[url] == true {
                        return true
                    }
                    self.awaitingPongByURL[url] = true
                    return false
                }
                if shouldCancelDead {
                    Self.logWarning("WebSocket ping timeout for \(Self.relayHostLabel(relayKey))")
                    task.cancel(with: .goingAway, reason: nil)
                    return
                }
                let stillCurrent = self.lock.withLock { self.tasksByURL[url] === task && self.isRunning && self.runEpoch == epoch }
                guard stillCurrent else { return }
                task.sendPing { [weak self] error in
                    guard let self else { return }
                    if let error {
                        let current = self.lock.withLock { self.tasksByURL[url] === task }
                        if current {
                            Self.logWarning("WebSocket keepalive ping failed for \(Self.relayHostLabel(relayKey)): \(Self.scrubbedErrorSummary(error))")
                            task.cancel(with: .goingAway, reason: nil)
                        }
                    } else {
                        self.lock.withLock {
                            if self.tasksByURL[url] === task {
                                self.awaitingPongByURL[url] = false
                            }
                        }
                    }
                }
            }
            timer.resume()
            pingTimersByURL[url] = timer
        }
    }

    private func receiveLoop(
        task: URLSessionWebSocketTask,
        url: URL,
        epoch: UInt64,
        inboundQueue: DispatchQueue,
        inboundBudget: RelayIngressBudget
    ) {
        let relayKey = url.absoluteString
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                self.markMacRelayConnectedAndStartPings(task: task, url: url, epoch: epoch)
                if case .string(let text) = message {
                    _ = self.enqueueInboundFrame(text, fromRelay: relayKey, queue: inboundQueue, budget: inboundBudget)
                }
                self.receiveLoop(task: task, url: url, epoch: epoch, inboundQueue: inboundQueue, inboundBudget: inboundBudget)
            case .failure(let error):
                self.subscriptionQueue.async { [weak self] in
                    guard let self else { return }
                    let (shouldReconnect, senderToCancel): (Bool, SerialWebSocketTaskSender?) = self.lock.withLock {
                        guard self.tasksByURL[url] === task else { return (false, nil) }
                        self.tasksByURL.removeValue(forKey: url)
                        let s = self.sendersByURL.removeValue(forKey: url)
                        self.pingTimersByURL.removeValue(forKey: url)?.cancel()
                        self.awaitingPongByURL.removeValue(forKey: url)
                        self.handshakeTimeoutsByURL.removeValue(forKey: url)?.cancel()
                        self.connectedRelayKeys.remove(relayKey)
                        self.subStateByRelay.removeValue(forKey: relayKey)
                        self.cancelEOSETimeoutLocked(forRelayKey: relayKey)
                        self.closedRecoveryWorkItemsByRelay.removeValue(forKey: relayKey)?.cancel()
                        return (self.isRunning && self.runEpoch == epoch, s)
                    }
                    senderToCancel?.cancel()
                    guard shouldReconnect else { return }
                    Self.logWarning("relay disconnected: \(Self.relayHostLabel(relayKey)) (\(Self.scrubbedErrorSummary(error)))")
                    self.scheduleReconnect(url: url, epoch: epoch)
                }
            }
        }
    }
    #endif

    private func forceReconnectRelay(relayKey: String) {
        guard let url = URL(string: relayKey) else { return }
        #if os(Linux)
        let wsToClose: WebSocket? = lock.withLock { socketsByURL[url] }
        if let ws = wsToClose {
            Self.closeAsync(ws)
        }
        #else
        let taskToCancel: URLSessionWebSocketTask? = lock.withLock { tasksByURL[url] }
        taskToCancel?.cancel(with: .goingAway, reason: nil)
        #endif
    }

    private func allowOutboundPush(forPubkey pubkey: String, now: Date) -> Bool {
        let capacity = Double(maxPushesPerMinutePerPubkey)
        let refillPerSec = capacity / 60.0
        return lock.withLock {
            var bucket = outboundPushBuckets[pubkey] ?? OutboundPushBucket(tokens: capacity, lastRefill: now)
            let elapsed = max(0, now.timeIntervalSince(bucket.lastRefill))
            bucket.tokens = min(capacity, bucket.tokens + elapsed * refillPerSec)
            bucket.lastRefill = now
            guard bucket.tokens >= 1.0 else {
                outboundPushBuckets[pubkey] = bucket
                return false
            }
            bucket.tokens -= 1.0
            if outboundPushBuckets[pubkey] == nil && outboundPushBuckets.count >= Self.maxOutboundPushBuckets {
                let staleCutoff = now.addingTimeInterval(-120)
                var staleKeys: [String] = []
                for (k, v) in outboundPushBuckets where v.lastRefill <= staleCutoff {
                    staleKeys.append(k)
                }
                for k in staleKeys {
                    outboundPushBuckets.removeValue(forKey: k)
                }
                if outboundPushBuckets.count >= Self.maxOutboundPushBuckets {
                    let evictCount = max(1, outboundPushBuckets.count / 4)
                    let oldest = outboundPushBuckets
                        .sorted { $0.value.lastRefill < $1.value.lastRefill }
                        .prefix(evictCount)
                    for (k, _) in oldest {
                        outboundPushBuckets.removeValue(forKey: k)
                    }
                }
            }
            outboundPushBuckets[pubkey] = bucket
            return true
        }
    }

    /// Parses a Nostr relay `["EOSE", subID]`, `["CLOSED", subID, reason]`, `["NOTICE", msg]`,
    /// or `["EVENT", subID, eventDict]` frame and dispatches APNs wake-ups for fresh,
    /// post-EOSE kind-1059 gift wraps.
    public func handleRelayMessage(_ text: String, fromRelay relayKey: String? = nil) {
        // Enforce explicit inbound WebSocket text frame cap BEFORE JSON parsing to protect
        // against rogue/compromised relays sending multi-megabyte JSON bombs.
        guard text.utf8.count <= maxInboundFrameBytes else {
            return
        }
        guard let data = text.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
              arr.count >= 2,
              let frameType = arr[0] as? String else {
            return
        }

        if frameType == "NOTICE" {
            let msg = (arr[1] as? String) ?? ""
            Self.logWarning("NOTICE from \(Self.relayHostLabel(relayKey)): \(Self.sanitizeLogFragment(msg))")
            return
        }

        guard let subID = arr[1] as? String else {
            return
        }

        if frameType == "EOSE" {
            handleEOSE(subID: subID, relayKey: relayKey)
            return
        }

        if frameType == "CLOSED" {
            let reason = arr.count >= 3 ? ((arr[2] as? String) ?? "") : ""
            handleClosed(subID: subID, reason: reason, relayKey: relayKey)
            return
        }

        guard frameType == "EVENT",
              arr.count >= 3,
              let event = arr[2] as? [String: Any],
              let eventID = event["id"] as? String,
              let ephemeralPubkey = event["pubkey"] as? String,
              let sig = event["sig"] as? String,
              let ciphertext = event["content"] as? String,
              (event["kind"] as? Int) == 1059,
              let tags = event["tags"] as? [[String]] else {
            return
        }

        let currentNow = clock()

        // Enforce per-relay, per-chunk EOSE gating: any event arriving on a pending
        // (pre-EOSE) subscription or an unrecognized subscription is historical backlog
        // and must be dropped without dispatching APNs (and without poisoning seenEventIDs
        // for another already-live relay that may legitimately deliver a concurrent new DM).
        if let relayKey {
            let isLiveForSub = lock.withLock { () -> Bool in
                guard let state = subStateByRelay[relayKey] else { return false }
                return state.liveSubIDs.contains(subID) || state.pendingEOSEDSubIDs.contains(subID)
            }
            guard isLiveForSub else { return }
        }

        // Enforce gift-wrap `created_at` freshness: NIP-59 backdates up to 48h (54h cap)
        // and legacy `v2:` randomizes up to +15m (30m future cap with clock-skew margin).
        let createdAtInt: Int
        if let intVal = event["created_at"] as? Int {
            createdAtInt = intVal
        } else if let doubleVal = event["created_at"] as? Double,
                  let exactInt = Int(exactly: doubleVal) {
            createdAtInt = exactInt
        } else {
            return
        }
        let age = currentNow.timeIntervalSince1970 - TimeInterval(createdAtInt)
        guard age >= -Self.maxGiftWrapFutureSkewSeconds,
              age <= Self.maxGiftWrapLookbackSeconds else {
            return
        }

        // NIP-59 gift wraps target a single recipient `#p` tag; rejecting multi-recipient
        // events prevents a single forged/spam event from fanning out across all users.
        let allRecipients = Set(
            tags.compactMap { tag -> String? in
                guard tag.count >= 2, tag[0] == "p",
                      NIP98Verifier.isStrictLowercaseHex(tag[1].lowercased(), expectedLength: 64) else {
                    return nil
                }
                return tag[1].lowercased()
            }
        )
        guard allRecipients.count == 1 else { return }
        let recipientPubkeys: [String]
        if let filter = ownedPubkeysFilter {
            recipientPubkeys = filter(Array(allRecipients))
        } else {
            recipientPubkeys = Array(allRecipients)
        }
        guard !recipientPubkeys.isEmpty else { return }

        // Check registration membership BEFORE running BIP-340 verification or writing
        // to the persisted `seenEventIDs` dedup cache, so rogue relays cannot burn CPU,
        // evict legitimate dedup entries, or force disk rewrites with unregistered pubkeys.
        var deliveries: [(pubkey: String, devices: [DeviceRegistration])] = []
        var prunedPreviouslySubscribed = false
        for pubkey in recipientPubkeys {
            let devices = store.devices(forPubkeyHex: pubkey, now: currentNow)
            if devices.isEmpty {
                if lock.withLock({ lastSubscribedPubkeySet.contains(pubkey) }) {
                    prunedPreviouslySubscribed = true
                }
                continue
            }
            deliveries.append((pubkey: pubkey, devices: devices))
        }
        if prunedPreviouslySubscribed {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.refreshSubscriptionsIfNeeded()
            }
        }
        guard !deliveries.isEmpty else { return }

        // Fast read-only precheck: if every registered device for this recipient has ALREADY
        // been permanently delivered OR currently has an active in-flight delivery for `eventID`,
        // skip redundant BIP-340 verification and per-event lock acquisition across sibling relays
        // while still allowing partial retries when any device failed transiently.
        let storeRef = self.store
        let areAllDevicesHandled: () -> Bool = {
            deliveries.allSatisfy { _, devices in
                devices.allSatisfy { storeRef.isDeliveredOrInFlight(eventID: eventID, deviceToken: $0.token, now: currentNow) }
            }
        }
        guard !areAllDevicesHandled() else { return }

        // Serialize verification, delivery claiming, and outbound rate-limit charging per
        // `eventID` stripe so concurrent sibling relays delivering the same gift wrap verify
        // BIP-340 at most once, never split multi-device claims, and never double-charge the
        // recipient's push quota—while forged frames never poison dedup for genuine events.
        let eventLock = eventProcessingLock(forEventID: eventID)
        eventLock.lock()
        defer { eventLock.unlock() }

        guard !areAllDevicesHandled() else { return }

        // Verify canonical NIP-01 event ID and BIP-340 Schnorr signature BEFORE accepting
        // or recording in the persisted seenEventIDs cache (stops rogue relays from
        // forging APNs spam or evicting the 8,192-entry dedup table).
        lock.withLock {
            signatureVerificationCount &+= 1
        }
        guard NIP98Verifier.verifyNostrEventSignature(
            id: eventID,
            pubkey: ephemeralPubkey,
            createdAt: createdAtInt,
            kind: 1059,
            tags: tags,
            content: ciphertext,
            sig: sig,
            requireStrictLowercaseHex: true
        ) else {
            return
        }

        // Avoid retaining up to 128 KiB of ciphertext per in-flight APNs retry when it already
        // exceeds APNSClient's 4 KiB envelope cap (APNSClient strips `gw` and sends `gw_oversized`).
        let deliveryCiphertext = ciphertext.utf8.count > APNSClient.maxAPNSBodyBytes
            ? Self.oversizedCiphertextSentinel
            : ciphertext
        for (pubkey, devices) in deliveries {
            let availableSlots: Int = lock.withLock {
                guard !isStopped else { return 0 }
                return max(0, maxQueuedDeliveryTasks - deliveryTasks.count)
            }
            guard availableSlots > 0 else { return }

            // Atomically claim unclaimed devices BEFORE charging `allowOutboundPush` so
            // already-delivered or in-flight duplicates never burn outbound push quota.
            var claimedDevices: [DeviceRegistration] = []
            claimedDevices.reserveCapacity(min(devices.count, availableSlots))
            for device in devices {
                guard claimedDevices.count < availableSlots else { break }
                if storeRef.tryBeginDelivery(eventID: eventID, deviceToken: device.token, now: currentNow) {
                    claimedDevices.append(device)
                }
            }
            guard !claimedDevices.isEmpty else {
                continue
            }

            // Per-pubkey outbound push rate limit (checked post-signature AND post-claim so
            // neither forged frames nor duplicate sibling-relay frames burn push quota).
            guard allowOutboundPush(forPubkey: pubkey, now: currentNow) else {
                for device in claimedDevices {
                    storeRef.clearInFlight(eventID: eventID, deviceToken: device.token)
                }
                continue
            }

            for device in claimedDevices {
                let initialToken = device.token
                let taskID = UUID()
                let scheduled = lock.withLock { () -> Bool in
                    guard !isStopped, deliveryTasks.count < maxQueuedDeliveryTasks else { return false }
                    let deliveryTask = Task { [weak self] in
                        defer {
                            self?.removeDeliveryTask(id: taskID)
                        }
                        guard let self else {
                            storeRef.clearInFlight(eventID: eventID, deviceToken: initialToken)
                            return
                        }
                        await self.deliverToDeviceWithBoundedRetry(
                            pubkey: pubkey,
                            initialDevice: device,
                            eventID: eventID,
                            ephemeralPubkey: ephemeralPubkey,
                            ciphertext: deliveryCiphertext
                        )
                    }
                    deliveryTasks[taskID] = deliveryTask
                    return true
                }
                if !scheduled {
                    storeRef.clearInFlight(eventID: eventID, deviceToken: initialToken)
                }
            }
        }
    }

    private func removeDeliveryTask(id: UUID) {
        _ = lock.withLock {
            deliveryTasks.removeValue(forKey: id)
        }
    }

    private func deliverToDeviceWithBoundedRetry(
        pubkey: String,
        initialDevice: DeviceRegistration,
        eventID: String,
        ephemeralPubkey: String,
        ciphertext: String
    ) async {
        let totalAttempts = 1 + transientRetryDelays.count
        for attempt in 0..<totalAttempts {
            let activeDevice: DeviceRegistration
            if attempt == 0 {
                guard !Task.isCancelled, !lock.withLock({ isStopped }) else {
                    store.clearInFlight(eventID: eventID, deviceToken: initialDevice.token)
                    return
                }
                activeDevice = initialDevice
            } else {
                guard !Task.isCancelled, !lock.withLock({ isStopped }) else { return }
                let retryNow = clock()
                guard let currentReg = store.devices(forPubkeyHex: pubkey, now: retryNow).first(where: {
                    $0.token.caseInsensitiveCompare(initialDevice.token) == .orderedSame
                }) else {
                    return
                }
                guard store.tryBeginDelivery(eventID: eventID, deviceToken: currentReg.token, now: retryNow) else {
                    return
                }
                activeDevice = currentReg
            }

            let shouldRetry = await performSingleDeliveryAttempt(
                pubkey: pubkey,
                device: activeDevice,
                eventID: eventID,
                ephemeralPubkey: ephemeralPubkey,
                ciphertext: ciphertext
            )
            guard shouldRetry, attempt < transientRetryDelays.count else {
                return
            }
            guard !Task.isCancelled, !lock.withLock({ isStopped }) else { return }
            let delay = transientRetryDelays[attempt]
            if delay > 0 {
                let ms = max(1, Int((delay * 1_000).rounded()))
                try? await Task.sleep(for: .milliseconds(ms))
            }
        }
    }

    private func performSingleDeliveryAttempt(
        pubkey: String,
        device: DeviceRegistration,
        eventID: String,
        ephemeralPubkey: String,
        ciphertext: String
    ) async -> Bool {
        var claimSettled = false
        defer {
            if !claimSettled {
                store.clearInFlight(eventID: eventID, deviceToken: device.token)
            }
        }

        // Acquire a concurrency slot only around the live APNs HTTP/2 call (never across backoff sleeps).
        guard await deliveryLimiter.acquire() else {
            return false
        }
        defer {
            deliveryLimiter.release()
        }
        guard !Task.isCancelled, !lock.withLock({ isStopped }) else {
            return false
        }

        do {
            let sendTime = clock()
            let result = try await apns.sendWakeup(
                deviceToken: device.token,
                bundleID: device.bundleID,
                sandbox: device.sandbox,
                silentOnly: device.silentOnly,
                eventID: eventID,
                giftWrapPubkey: ephemeralPubkey,
                giftWrapCiphertext: ciphertext,
                now: sendTime
            )
            switch result {
            case .delivered:
                store.markDelivered(eventID: eventID, deviceToken: device.token, now: clock())
                claimSettled = true
                return false
            case .invalidToken:
                let deletedAt = clock()
                store.markDelivered(eventID: eventID, deviceToken: device.token, now: deletedAt)
                claimSettled = true
                store.unregister(pubkeyHex: pubkey, token: device.token, now: deletedAt)
                onTokenInvalidated?(pubkey, device.token, deletedAt)
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    self?.refreshSubscriptionsIfNeeded()
                }
                return false
            case .failed:
                if result.isTransientFailure {
                    store.clearInFlight(eventID: eventID, deviceToken: device.token)
                    claimSettled = true
                    return true
                } else {
                    store.markDelivered(eventID: eventID, deviceToken: device.token, now: clock())
                    claimSettled = true
                    return false
                }
            }
        } catch APNSError.invalidDeviceToken {
            store.markDelivered(eventID: eventID, deviceToken: device.token, now: clock())
            claimSettled = true
            return false
        } catch is CancellationError {
            store.clearInFlight(eventID: eventID, deviceToken: device.token)
            claimSettled = true
            return false
        } catch {
            // Transient APNs network error; clear in-flight so sibling relays or bounded
            // backoff retry can re-attempt this device without logging sensitive tokens.
            store.clearInFlight(eventID: eventID, deviceToken: device.token)
            claimSettled = true
            return true
        }
    }

    private func applyEOSELocked(subID: String, relayKey: String) -> [String] {
        guard var state = subStateByRelay[relayKey], state.pendingSubIDs.contains(subID) else { return [] }
        state.pendingSubIDs.remove(subID)
        state.consecutiveClosedCount = 0
        state.subscriptionLimitClosedCount = 0
        state.consecutiveEOSEStalls = 0
        if let url = URL(string: relayKey) {
            reconnectAttemptByURL[url] = 0
        }
        var closeFrames: [String] = []
        if state.pendingIsFullRebuild {
            state.pendingEOSEDSubIDs.insert(subID)
            if state.pendingSubIDs.isEmpty {
                cancelEOSETimeoutLocked(forRelayKey: relayKey)
                let oldLive = state.liveSubIDs.subtracting(state.pendingEOSEDSubIDs).sorted()
                state.liveSubIDs = state.pendingEOSEDSubIDs
                state.pendingEOSEDSubIDs.removeAll()
                state.slotLiveSubID = state.slotPendingSubID
                state.slotPendingSubID.removeAll()
                state.replacesLiveSubID.removeAll()
                for oldID in oldLive {
                    state.slotBySubID.removeValue(forKey: oldID)
                }
                closeFrames = oldLive.map { makeCloseFrame(subID: $0) }
            }
        } else {
            state.liveSubIDs.insert(subID)
            if let slotID = state.slotBySubID[subID] {
                if state.slotPendingSubID[slotID] == subID {
                    state.slotPendingSubID.removeValue(forKey: slotID)
                }
                state.slotLiveSubID[slotID] = subID
            }
            if let oldLive = state.replacesLiveSubID.removeValue(forKey: subID), oldLive != subID {
                state.liveSubIDs.remove(oldLive)
                state.slotBySubID.removeValue(forKey: oldLive)
                closeFrames.append(makeCloseFrame(subID: oldLive))
            }
            if state.pendingSubIDs.isEmpty {
                cancelEOSETimeoutLocked(forRelayKey: relayKey)
            }
        }
        subStateByRelay[relayKey] = state
        return closeFrames
    }

    private func applyClosedLocked(
        subID: String,
        reason: String,
        relayKey: String,
        hasRealTransport: Bool
    ) -> (closeFrames: [String], shouldForceReconnect: Bool)? {
        guard !isStopped, var state = subStateByRelay[relayKey] else { return nil }
        let wasLive = state.liveSubIDs.remove(subID) != nil
        let wasPending = state.pendingSubIDs.remove(subID) != nil
        let wasPendingEOSED = state.pendingEOSEDSubIDs.remove(subID) != nil
        guard wasLive || wasPending || wasPendingEOSED else { return nil }

        if let slotID = state.slotBySubID.removeValue(forKey: subID) {
            if state.slotLiveSubID[slotID] == subID {
                state.slotLiveSubID.removeValue(forKey: slotID)
            }
            if state.slotPendingSubID[slotID] == subID {
                state.slotPendingSubID.removeValue(forKey: slotID)
            }
        }
        state.replacesLiveSubID.removeValue(forKey: subID)

        var closeFrames: [String] = []
        if wasPending && state.pendingSubIDs.isEmpty {
            cancelEOSETimeoutLocked(forRelayKey: relayKey)
            if state.pendingIsFullRebuild && !state.pendingEOSEDSubIDs.isEmpty {
                let oldLive = state.liveSubIDs.subtracting(state.pendingEOSEDSubIDs).sorted()
                state.liveSubIDs = state.pendingEOSEDSubIDs
                state.pendingEOSEDSubIDs.removeAll()
                var promotedSlots: [Int: String] = [:]
                for promoted in state.liveSubIDs {
                    if let sid = state.slotBySubID[promoted] {
                        promotedSlots[sid] = promoted
                    }
                }
                state.slotLiveSubID = promotedSlots
                state.slotPendingSubID.removeAll()
                for oldID in oldLive {
                    state.slotBySubID.removeValue(forKey: oldID)
                }
                closeFrames = oldLive.map { makeCloseFrame(subID: $0) }
            }
        }

        state.consecutiveClosedCount += 1
        var shouldForceReconnect = false
        if Self.isSubscriptionLimitClosedReason(reason) {
            // Relay hit a subscription/rate limit: stop make-before-break doubling,
            // coalesce chunks adaptively for this relay, and back off recovery
            // instead of force-reconnecting in a tight thrash loop with identical chunks.
            state.preferCloseBeforeOpen = true
            state.subscriptionLimitClosedCount += 1
            let currentEffective = max(maxPubkeysPerSubscription, state.adaptiveChunkSize ?? maxPubkeysPerSubscription)
            let cap = max(Self.maxAdaptivePubkeysPerSubscription, maxPubkeysPerSubscription)
            state.adaptiveChunkSize = min(cap, currentEffective * 2)
            if state.liveSubIDs.isEmpty && state.subscriptionLimitClosedCount >= 5 && hasRealTransport {
                shouldForceReconnect = true
            } else {
                scheduleClosedRecoveryLocked(
                    forRelayKey: relayKey,
                    backoffExponent: state.subscriptionLimitClosedCount - 1
                )
            }
        } else if state.consecutiveClosedCount >= 3 && hasRealTransport {
            shouldForceReconnect = true
        } else {
            scheduleClosedRecoveryLocked(forRelayKey: relayKey)
        }
        subStateByRelay[relayKey] = state
        return (closeFrames, shouldForceReconnect)
    }

    private func applyEOSETimeoutLocked(
        relayKey: String,
        generation: UInt64,
        hasRealTransport: Bool
    ) -> (closeFrames: [String], stalledCount: Int, shouldForceReconnect: Bool)? {
        guard !isStopped,
              var state = subStateByRelay[relayKey],
              state.pendingGeneration == generation,
              !state.pendingSubIDs.isEmpty else {
            return nil
        }
        eoseTimersByRelay.removeValue(forKey: relayKey)
        let stalled = state.pendingSubIDs.sorted()
        let stalledCount = stalled.count
        state.pendingSubIDs.removeAll()
        state.consecutiveEOSEStalls += 1

        for stalledID in stalled {
            if let slotID = state.slotBySubID.removeValue(forKey: stalledID),
               state.slotPendingSubID[slotID] == stalledID {
                state.slotPendingSubID.removeValue(forKey: slotID)
            }
            state.replacesLiveSubID.removeValue(forKey: stalledID)
        }

        var closeFrames = stalled.map { makeCloseFrame(subID: $0) }
        if state.pendingIsFullRebuild && !state.pendingEOSEDSubIDs.isEmpty {
            let oldLive = state.liveSubIDs.subtracting(state.pendingEOSEDSubIDs).sorted()
            state.liveSubIDs = state.pendingEOSEDSubIDs
            state.pendingEOSEDSubIDs.removeAll()
            var promotedSlots: [Int: String] = [:]
            for promoted in state.liveSubIDs {
                if let sid = state.slotBySubID[promoted] {
                    promotedSlots[sid] = promoted
                }
            }
            state.slotLiveSubID = promotedSlots
            state.slotPendingSubID.removeAll()
            for oldID in oldLive {
                state.slotBySubID.removeValue(forKey: oldID)
            }
            closeFrames.append(contentsOf: oldLive.map { makeCloseFrame(subID: $0) })
        }

        var shouldForceReconnect = false
        if hasRealTransport && (state.liveSubIDs.isEmpty || state.consecutiveEOSEStalls >= 2) {
            shouldForceReconnect = true
        } else {
            scheduleClosedRecoveryLocked(forRelayKey: relayKey)
        }
        subStateByRelay[relayKey] = state
        return (closeFrames, stalledCount, shouldForceReconnect)
    }

    private func handleEOSE(subID: String, relayKey: String?) {
        guard let relayKey else { return }
        subscriptionQueue.sync {
            #if os(Linux)
            var closeFramesAndSocket: (WebSocket, [String])?
            var closeFramesAndSim: (@Sendable (String) -> Void, [String])?
            lock.withLock {
                let closeFrames = applyEOSELocked(subID: subID, relayKey: relayKey)
                if !closeFrames.isEmpty {
                    if let url = URL(string: relayKey), let ws = socketsByURL[url] {
                        closeFramesAndSocket = (ws, closeFrames)
                    }
                    if let sim = simulatedSendersByRelay[relayKey] {
                        closeFramesAndSim = (sim, closeFrames)
                    }
                }
            }
            if let (ws, frames) = closeFramesAndSocket {
                Self.sendOrdered(frames, on: ws)
            }
            if let (sim, frames) = closeFramesAndSim {
                for frame in frames { sim(frame) }
            }
            #else
            var closeFramesAndSender: (SerialWebSocketTaskSender, [String])?
            var closeFramesAndSim: (@Sendable (String) -> Void, [String])?
            lock.withLock {
                let closeFrames = applyEOSELocked(subID: subID, relayKey: relayKey)
                if !closeFrames.isEmpty {
                    if let url = URL(string: relayKey), let sender = sendersByURL[url] {
                        closeFramesAndSender = (sender, closeFrames)
                    }
                    if let sim = simulatedSendersByRelay[relayKey] {
                        closeFramesAndSim = (sim, closeFrames)
                    }
                }
            }
            if let (sender, frames) = closeFramesAndSender {
                sender.enqueue(frames)
            }
            if let (sim, frames) = closeFramesAndSim {
                for frame in frames { sim(frame) }
            }
            #endif
        }
    }

    private func handleClosed(subID: String, reason: String, relayKey: String?) {
        Self.logWarning("CLOSED sub=\(Self.sanitizeLogFragment(subID)) from \(Self.relayHostLabel(relayKey)): \(Self.sanitizeLogFragment(reason))")
        guard let relayKey else { return }

        var shouldForceReconnect = false
        subscriptionQueue.sync {
            #if os(Linux)
            var closeFramesAndSocket: (WebSocket, [String])?
            var closeFramesAndSim: (@Sendable (String) -> Void, [String])?
            lock.withLock {
                let hasReal = URL(string: relayKey).flatMap { socketsByURL[$0] } != nil
                guard let outcome = applyClosedLocked(subID: subID, reason: reason, relayKey: relayKey, hasRealTransport: hasReal) else {
                    return
                }
                shouldForceReconnect = outcome.shouldForceReconnect
                if !outcome.closeFrames.isEmpty {
                    if let url = URL(string: relayKey), let ws = socketsByURL[url] {
                        closeFramesAndSocket = (ws, outcome.closeFrames)
                    }
                    if let sim = simulatedSendersByRelay[relayKey] {
                        closeFramesAndSim = (sim, outcome.closeFrames)
                    }
                }
            }
            if let (ws, frames) = closeFramesAndSocket {
                Self.sendOrdered(frames, on: ws)
            }
            if let (sim, frames) = closeFramesAndSim {
                for frame in frames { sim(frame) }
            }
            #else
            var closeFramesAndSender: (SerialWebSocketTaskSender, [String])?
            var closeFramesAndSim: (@Sendable (String) -> Void, [String])?
            lock.withLock {
                let hasReal = URL(string: relayKey).flatMap { tasksByURL[$0] } != nil
                guard let outcome = applyClosedLocked(subID: subID, reason: reason, relayKey: relayKey, hasRealTransport: hasReal) else {
                    return
                }
                shouldForceReconnect = outcome.shouldForceReconnect
                if !outcome.closeFrames.isEmpty {
                    if let url = URL(string: relayKey), let sender = sendersByURL[url] {
                        closeFramesAndSender = (sender, outcome.closeFrames)
                    }
                    if let sim = simulatedSendersByRelay[relayKey] {
                        closeFramesAndSim = (sim, outcome.closeFrames)
                    }
                }
            }
            if let (sender, frames) = closeFramesAndSender {
                sender.enqueue(frames)
            }
            if let (sim, frames) = closeFramesAndSim {
                for frame in frames { sim(frame) }
            }
            #endif
        }

        if shouldForceReconnect {
            forceReconnectRelay(relayKey: relayKey)
        }
    }

    /// Runs on `subscriptionQueue` when pending subscription chunks fail to reach `EOSE` within `eoseTimeoutSeconds`.
    private func handleEOSETimeout(relayKey: String, generation: UInt64) {
        var shouldForceReconnect = false
        var stalledCount = 0
        #if os(Linux)
        var closeFramesAndSocket: (WebSocket, [String])?
        var closeFramesAndSim: (@Sendable (String) -> Void, [String])?
        lock.withLock {
            let hasReal = URL(string: relayKey).flatMap { socketsByURL[$0] } != nil
            guard let outcome = applyEOSETimeoutLocked(relayKey: relayKey, generation: generation, hasRealTransport: hasReal) else {
                return
            }
            stalledCount = outcome.stalledCount
            shouldForceReconnect = outcome.shouldForceReconnect
            if !outcome.closeFrames.isEmpty {
                if let url = URL(string: relayKey), let ws = socketsByURL[url] {
                    closeFramesAndSocket = (ws, outcome.closeFrames)
                }
                if let sim = simulatedSendersByRelay[relayKey] {
                    closeFramesAndSim = (sim, outcome.closeFrames)
                }
            }
        }
        if stalledCount > 0 {
            Self.logWarning("EOSE stall timeout on \(Self.relayHostLabel(relayKey)) (stalled_chunks=\(stalledCount))")
        }
        if let (ws, frames) = closeFramesAndSocket {
            Self.sendOrdered(frames, on: ws)
        }
        if let (sim, frames) = closeFramesAndSim {
            for frame in frames { sim(frame) }
        }
        #else
        var closeFramesAndSender: (SerialWebSocketTaskSender, [String])?
        var closeFramesAndSim: (@Sendable (String) -> Void, [String])?
        lock.withLock {
            let hasReal = URL(string: relayKey).flatMap { tasksByURL[$0] } != nil
            guard let outcome = applyEOSETimeoutLocked(relayKey: relayKey, generation: generation, hasRealTransport: hasReal) else {
                return
            }
            stalledCount = outcome.stalledCount
            shouldForceReconnect = outcome.shouldForceReconnect
            if !outcome.closeFrames.isEmpty {
                if let url = URL(string: relayKey), let sender = sendersByURL[url] {
                    closeFramesAndSender = (sender, outcome.closeFrames)
                }
                if let sim = simulatedSendersByRelay[relayKey] {
                    closeFramesAndSim = (sim, outcome.closeFrames)
                }
            }
        }
        if stalledCount > 0 {
            Self.logWarning("EOSE stall timeout on \(Self.relayHostLabel(relayKey)) (stalled_chunks=\(stalledCount))")
        }
        if let (sender, frames) = closeFramesAndSender {
            sender.enqueue(frames)
        }
        if let (sim, frames) = closeFramesAndSim {
            for frame in frames { sim(frame) }
        }
        #endif

        if shouldForceReconnect {
            forceReconnectRelay(relayKey: relayKey)
        }
    }

    private static func relayHostLabel(_ relayKey: String?) -> String {
        guard let relayKey, !relayKey.isEmpty else { return "unknown" }
        return URL(string: relayKey)?.host ?? "relay"
    }

    private static func sanitizeLogFragment(_ raw: String) -> String {
        let cleaned = raw.unicodeScalars.prefix(160).map { scalar -> Character in
            if scalar.value >= 0x20 && scalar.value < 0x7F {
                return Character(scalar)
            }
            return " "
        }
        return String(cleaned).trimmingCharacters(in: .whitespaces)
    }

    private static func scrubbedErrorSummary(_ error: Error) -> String {
        let nsErr = error as NSError
        return "\(nsErr.domain)(\(nsErr.code))"
    }

    private static func logWarning(_ message: String) {
        fputs("RelayWatcher warning: \(message)\n", stderr)
    }
}
