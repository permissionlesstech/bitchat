//
// RelayWatcher.swift
// PushGatewayCore
//
// Persistent Nostr DM relay watcher subscribing to kind-1059 gift wraps for
// registered pubkeys and forwarding blind APNs wake-ups.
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
        // Current client built-in DM relays (verified live + stored kind 1059 over Tor & clearnet)
        "wss://relay.primal.net",
        "wss://relay.ditto.pub",
        "wss://nostr.bitcoiner.social",
        "wss://nostr.data.haus",
        // Transition clearnet relays still used by v2.2.3 iOS and Android clients
        // (the gateway connects over clearnet, so Tor exit blocks do not affect it).
        "wss://nos.lol",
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

    internal struct ChunkSlot {
        let slotID: Int
        var pubkeys: [String]
    }

    internal struct BuiltChunk {
        let slotID: Int
        let subID: String
        let frame: String
    }

    internal struct RelaySubscriptionState {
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

    internal struct OutboundPushBucket {
        var tokens: Double
        var lastRefill: Date
    }

    /// Bounded per-relay ingress byte budget preventing bursty near-128 KiB WebSocket
    /// frames from accumulating unboundedly in the per-relay serial queue.


    internal let relayURLs: [URL]
    internal let store: RegistrationStore
    internal let apns: APNSClient
    internal let frameSender: (@Sendable (String) -> Void)?
    internal let ownedPubkeysFilter: (@Sendable ([String]) -> [String])?
    internal let topologyGenerationProvider: (@Sendable () -> UInt64)?
    internal let onTokenInvalidated: (@Sendable (String, String, Date) -> Void)?
    internal let clock: @Sendable () -> Date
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

    internal let lock = NSLock()
    /// Serializes all subscription state transitions and outbound `REQ`/`CLOSE` frame
    /// emissions so stale pubkey snapshots can never overwrite newer registrations and
    /// `REQ` can never be transmitted after its corresponding `CLOSE`.
    internal let subscriptionQueue = DispatchQueue(label: "chat.bitchat.push-gateway.relay-subs")
    internal let deliveryLimiter: AsyncDeliveryLimiter
    internal let maxQueuedDeliveryTasks: Int
    internal var isRunning = false
    internal var isStopped = false
    internal var runEpoch: UInt64 = 0
    internal var sweepTimer: DispatchSourceTimer?
    internal var debouncedRefreshWorkItem: DispatchWorkItem?
    internal var lastSubscribedPubkeys: [String]?
    internal var lastSubscribedPubkeySet: Set<String> = []
    internal var lastSubscribedStoreGen: UInt64?
    internal var lastSubscribedTopologyGen: UInt64?
    internal var logicalChunkSlots: [ChunkSlot] = []
    internal var nextChunkSlotID = 0
    internal var logicalSlotSubIDs: [Int: String] = [:]
    internal static let oversizedCiphertextSentinel = String(repeating: "x", count: APNSClient.maxAPNSBodyBytes + 1)
    internal let subscriptionIDPrefix = "gw-sub"
    internal var subscriptionSequence: UInt64 = 0
    internal var logicalActiveSubIDs: [String] = []
    internal var subStateByRelay: [String: RelaySubscriptionState] = [:]
    internal var simulatedSendersByRelay: [String: @Sendable (String) -> Void] = [:]
    internal var connectedRelayKeys: Set<String> = []
    internal var eoseTimersByRelay: [String: DispatchWorkItem] = [:]
    internal var closedRecoveryWorkItemsByRelay: [String: DispatchWorkItem] = [:]
    internal var reconnectAttemptByURL: [URL: Int] = [:]
    internal var reconnectTimersByURL: [URL: DispatchWorkItem] = [:]
    internal var inboundQueuesByRelay: [String: DispatchQueue] = [:]
    internal var inboundBudgetsByRelay: [String: RelayIngressBudget] = [:]
    internal var deliveryTasks: [UUID: Task<Void, Never>] = [:]
    internal var outboundPushBuckets: [String: OutboundPushBucket] = [:]
    internal var signatureVerificationCount: Int = 0
    internal static let eventProcessingStripeCount = 64
    internal let eventProcessingLocks: [NSLock] = (0..<RelayWatcher.eventProcessingStripeCount).map { _ in NSLock() }
    internal static let maxOutboundPushBuckets = 16_384
    internal static let expirySweepIntervalSeconds: TimeInterval = 3600

    internal var signatureVerificationCountForTesting: Int {
        lock.withLock { signatureVerificationCount }
    }

    internal func eventProcessingLock(forEventID eventID: String) -> NSLock {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in eventID.utf8 {
            let lower = (byte >= 0x41 && byte <= 0x5A) ? (byte &+ 32) : byte
            hash ^= UInt64(lower)
            hash &*= 1_099_511_628_211
        }
        return eventProcessingLocks[Int(hash % UInt64(eventProcessingLocks.count))]
    }

    #if os(Linux)
    internal struct LinuxWebSocketBox: @unchecked Sendable {
        let ws: WebSocket
    }
    internal let eventLoopGroup = MultiThreadedEventLoopGroup.singleton
    internal var socketsByURL: [URL: WebSocket] = [:]
    internal var connectAttemptsByURL: [URL: (id: UUID, timeout: DispatchWorkItem)] = [:]
    #else
    internal let session: URLSession
    internal var tasksByURL: [URL: URLSessionWebSocketTask] = [:]
    internal var sendersByURL: [URL: SerialWebSocketTaskSender] = [:]
    internal var pingTimersByURL: [URL: DispatchSourceTimer] = [:]
    internal var awaitingPongByURL: [URL: Bool] = [:]
    internal var handshakeTimeoutsByURL: [URL: DispatchWorkItem] = [:]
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

    internal func resetSubscriptionsLocked() {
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

    internal func inboundQueue(forRelayKey relayKey: String) -> DispatchQueue {
        lock.withLock {
            if let existing = inboundQueuesByRelay[relayKey] {
                return existing
            }
            let queue = DispatchQueue(label: "chat.bitchat.push-gateway.relay-in.\(Self.relayHostLabel(relayKey))")
            inboundQueuesByRelay[relayKey] = queue
            return queue
        }
    }

    internal func inboundBudget(forRelayKey relayKey: String) -> RelayIngressBudget {
        lock.withLock {
            if let existing = inboundBudgetsByRelay[relayKey] {
                return existing
            }
            let budget = RelayIngressBudget(maxQueuedBytes: maxQueuedInboundBytesPerRelay)
            inboundBudgetsByRelay[relayKey] = budget
            return budget
        }
    }

    internal static func isSmallControlFrame(_ text: String, utf8Count: Int) -> Bool {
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

    internal func startExpirySweepTimerLocked() {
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

    internal func currentOwnedPubkeysWithGenerations() -> (pubkeys: [String], storeGen: UInt64, topoGen: UInt64?) {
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

    internal func currentOwnedPubkeys() -> [String] {
        currentOwnedPubkeysWithGenerations().pubkeys
    }

    internal func nextSubscriptionIDLocked() -> String {
        let id = "\(subscriptionIDPrefix)-\(subscriptionSequence)"
        subscriptionSequence &+= 1
        return id
    }

    internal func reserveSubscriptionIDsLocked(count: Int) -> [String] {
        guard count > 0 else { return [] }
        var ids: [String] = []
        ids.reserveCapacity(count)
        for _ in 0..<count {
            ids.append(nextSubscriptionIDLocked())
        }
        return ids
    }

    internal func partitionIntoChunkSlots(_ pubkeys: [String], startingSlotID: Int) -> [ChunkSlot] {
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

    internal func activeChunkSlotsLocked(forRelayKey relayKey: String, fallbackPubkeys: [String]) -> [ChunkSlot] {
        if let adaptiveSize = subStateByRelay[relayKey]?.adaptiveChunkSize,
           adaptiveSize > maxPubkeysPerSubscription {
            let activePubkeys = lastSubscribedPubkeys ?? fallbackPubkeys
            return Self.buildChunkSlots(pubkeys: activePubkeys, chunkSize: adaptiveSize)
        }
        return activeChunkSlotsLocked(fallbackPubkeys: fallbackPubkeys)
    }

    internal func activeChunkSlotsLocked(fallbackPubkeys: [String]) -> [ChunkSlot] {
        if incrementalChunkRefresh && !logicalChunkSlots.isEmpty {
            return logicalChunkSlots
        }
        let activePubkeys = lastSubscribedPubkeys ?? fallbackPubkeys
        return partitionIntoChunkSlots(activePubkeys, startingSlotID: 0)
    }

    internal func serializeBuiltChunks(slots: [ChunkSlot], subIDs: [String], now: Date) -> [BuiltChunk] {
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
    internal func installFullConnectionStateLocked(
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

    internal func scheduleDebouncedRefresh() {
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

    internal enum RefreshPlan {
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
    internal func performRefreshOnSubscriptionQueue(force: Bool) {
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
    internal func recoverSingleRelayOnSubscriptionQueue(relayKey: String) {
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

}
