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
// - Subscription refreshes use make-before-break: previous live chunks stay
//   active until every replacement chunk hits `EOSE`, then old chunks are `CLOSE`d.
// - Inbound WebSocket text frames exceeding `maxInboundFrameBytes` (default 128 KiB)
//   are dropped before JSON parsing.
// - Live events must carry a plausible gift-wrap `created_at` (within 54h past /
//   30m future of current time; NIP-59 backdates up to 48h and legacy `v2:`
//   gift wraps randomize up to ±15m).
//
// This is free and unencumbered software released into the public domain.
//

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
    /// are never exceeded.
    public static let defaultMaxPubkeysPerSubscription = 256
    /// Maximum inbound WebSocket text frame size in UTF-8 bytes accepted before JSON parsing.
    public static let defaultMaxInboundFrameBytes = 128 * 1024
    /// Default short asynchronous backoff delays for transient per-device APNs failures
    /// (`5xx`, `429`, `408`, network timeout) when no sibling relay re-delivers first.
    public static let defaultTransientRetryDelays: [TimeInterval] = [0.25, 0.75]

    private struct RelaySubscriptionState {
        var liveSubIDs: Set<String> = []
        var pendingSubIDs: Set<String> = []
        var pendingEOSEDSubIDs: Set<String> = []
    }

    private let relayURLs: [URL]
    private let store: RegistrationStore
    private let apns: APNSClient
    private let frameSender: (@Sendable (String) -> Void)?
    private let ownedPubkeysFilter: (@Sendable ([String]) -> [String])?
    private let onTokenInvalidated: (@Sendable (String, String, Date) -> Void)?
    private let clock: @Sendable () -> Date
    public let maxPubkeysPerSubscription: Int
    public let maxInboundFrameBytes: Int
    public let transientRetryDelays: [TimeInterval]
    private let lock = NSLock()
    private var isRunning = false
    private var isStopped = false
    private var runEpoch: UInt64 = 0
    private var sweepTimer: DispatchSourceTimer?
    private var lastSubscribedPubkeys: [String]?
    private var lastSubscribedPubkeySet: Set<String> = []
    private static let oversizedCiphertextSentinel = String(repeating: "x", count: APNSClient.maxAPNSBodyBytes + 1)
    private let subscriptionIDPrefix = "gw-sub"
    private var subscriptionSequence: UInt64 = 0
    private var logicalActiveSubIDs: [String] = []
    private var subStateByRelay: [String: RelaySubscriptionState] = [:]
    private var simulatedSendersByRelay: [String: @Sendable (String) -> Void] = [:]
    private var deliveryTasks: [UUID: Task<Void, Never>] = [:]
    private static let expirySweepIntervalSeconds: TimeInterval = 3600

    #if os(Linux)
    private let eventLoopGroup = MultiThreadedEventLoopGroup.singleton
    private var socketsByURL: [URL: WebSocket] = [:]
    #else
    private let session: URLSession
    private var tasksByURL: [URL: URLSessionWebSocketTask] = [:]
    #endif

    public init(
        relayURLs: [String] = defaultRelays,
        store: RegistrationStore,
        apns: APNSClient,
        frameSender: (@Sendable (String) -> Void)? = nil,
        ownedPubkeysFilter: (@Sendable ([String]) -> [String])? = nil,
        onTokenInvalidated: (@Sendable (String, String, Date) -> Void)? = nil,
        maxPubkeysPerSubscription: Int = defaultMaxPubkeysPerSubscription,
        maxInboundFrameBytes: Int = defaultMaxInboundFrameBytes,
        transientRetryDelays: [TimeInterval] = defaultTransientRetryDelays,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.relayURLs = relayURLs.compactMap { URL(string: $0) }
        self.store = store
        self.apns = apns
        self.frameSender = frameSender
        self.ownedPubkeysFilter = ownedPubkeysFilter
        self.onTokenInvalidated = onTokenInvalidated
        self.maxPubkeysPerSubscription = max(1, maxPubkeysPerSubscription)
        self.maxInboundFrameBytes = max(1024, maxInboundFrameBytes)
        self.transientRetryDelays = transientRetryDelays.prefix(4).map { max(0, $0) }
        self.clock = now
        #if !os(Linux)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: config)
        #endif
    }

    public var relayCount: Int { relayURLs.count }

    public func start() {
        let pubkeys = currentOwnedPubkeys()
        lock.withLock {
            isRunning = true
            isStopped = false
            runEpoch &+= 1
            // Relays that connect later get this set; after this, only broadcasts change it.
            if lastSubscribedPubkeys == nil {
                lastSubscribedPubkeys = pubkeys
                lastSubscribedPubkeySet = Set(pubkeys)
            }
            startExpirySweepTimerLocked()
        }
        for url in relayURLs {
            connect(url: url)
        }
    }

    public func stop() {
        #if os(Linux)
        let (sockets, timer, tasksToCancel): ([WebSocket], DispatchSourceTimer?, [Task<Void, Never>]) = lock.withLock {
            isRunning = false
            isStopped = true
            runEpoch &+= 1
            let t = sweepTimer
            sweepTimer = nil
            let all = Array(socketsByURL.values)
            socketsByURL.removeAll()
            resetSubscriptionsLocked()
            let pendingTasks = Array(deliveryTasks.values)
            deliveryTasks.removeAll()
            return (all, t, pendingTasks)
        }
        timer?.cancel()
        for deliveryTask in tasksToCancel {
            deliveryTask.cancel()
        }
        for ws in sockets {
            _ = ws.close(code: .goingAway)
        }
        #else
        let (tasks, timer, tasksToCancel): ([URLSessionWebSocketTask], DispatchSourceTimer?, [Task<Void, Never>]) = lock.withLock {
            isRunning = false
            isStopped = true
            runEpoch &+= 1
            let t = sweepTimer
            sweepTimer = nil
            let all = Array(tasksByURL.values)
            tasksByURL.removeAll()
            resetSubscriptionsLocked()
            let pendingTasks = Array(deliveryTasks.values)
            deliveryTasks.removeAll()
            return (all, t, pendingTasks)
        }
        timer?.cancel()
        for deliveryTask in tasksToCancel {
            deliveryTask.cancel()
        }
        for task in tasks {
            task.cancel(with: .goingAway, reason: nil)
        }
        #endif
    }

    private func resetSubscriptionsLocked() {
        // The next start must seed its filters from the current registrations.
        // Keep subscriptionSequence monotonic so late frames cannot match a new subscription.
        lastSubscribedPubkeys = nil
        lastSubscribedPubkeySet.removeAll()
        logicalActiveSubIDs.removeAll()
        subStateByRelay.removeAll()
        simulatedSendersByRelay.removeAll()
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
        let pubkeys = currentOwnedPubkeys()
        let now = clock()
        let chunksToSend: [(subID: String, frame: String)] = lock.withLock {
            guard !isStopped else { return [] }
            simulatedSendersByRelay[key] = send
            return registerRelayConnectionLocked(relayKey: key, fallbackPubkeys: pubkeys, now: now)
        }
        for chunk in chunksToSend {
            send(chunk.frame)
        }
        return chunksToSend.map(\.subID)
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

    private func currentOwnedPubkeys() -> [String] {
        let all = store.allRegisteredPubkeys
        guard let filter = ownedPubkeysFilter else { return all }
        return filter(all).sorted()
    }

    private func nextSubscriptionIDLocked() -> String {
        let id = "\(subscriptionIDPrefix)-\(subscriptionSequence)"
        subscriptionSequence &+= 1
        return id
    }

    private func makeChunkedReqFramesLocked(for pubkeys: [String], now: Date) -> [(subID: String, frame: String)] {
        guard !pubkeys.isEmpty else { return [] }
        let chunkSize = maxPubkeysPerSubscription
        var result: [(subID: String, frame: String)] = []
        result.reserveCapacity((pubkeys.count + chunkSize - 1) / chunkSize)
        var start = 0
        while start < pubkeys.count {
            let end = min(start + chunkSize, pubkeys.count)
            let slice = Array(pubkeys[start..<end])
            let subID = nextSubscriptionIDLocked()
            if let frame = makeReqFrame(subID: subID, for: slice, now: now) {
                result.append((subID, frame))
            }
            start = end
        }
        return result
    }

    /// Opens a new relay's pending chunks for the snapshot that the other relays hold.
    /// It never writes `lastSubscribedPubkeys`, so the next refresh still reaches every relay.
    private func registerRelayConnectionLocked(
        relayKey: String,
        fallbackPubkeys: [String],
        now: Date
    ) -> [(subID: String, frame: String)] {
        let activePubkeys = lastSubscribedPubkeys ?? fallbackPubkeys
        guard !activePubkeys.isEmpty else {
            subStateByRelay[relayKey] = RelaySubscriptionState()
            return []
        }
        let chunks = makeChunkedReqFramesLocked(for: activePubkeys, now: now)
        subStateByRelay[relayKey] = RelaySubscriptionState(
            liveSubIDs: [],
            pendingSubIDs: Set(chunks.map(\.subID)),
            pendingEOSEDSubIDs: []
        )
        return chunks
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
    /// since the last frame sent to relays.
    public func refreshSubscriptionsIfNeeded() {
        let currentPubkeys = currentOwnedPubkeys()
        let changed = lock.withLock { lastSubscribedPubkeys != currentPubkeys }
        if changed {
            refreshSubscriptions(for: currentPubkeys)
        }
    }

    /// Re-sends the kind-1059 `#p` filter across all connected relays unconditionally.
    public func refreshSubscriptions() {
        refreshSubscriptions(for: currentOwnedPubkeys())
    }

    private func refreshSubscriptions(for pubkeys: [String]) {
        let now = clock()
        var outgoingLogicalFrames: [String] = []
        var outgoingSimulated: [(@Sendable (String) -> Void, [String])] = []

        #if os(Linux)
        var outgoingSockets: [(WebSocket, [String])] = []
        let pubkeySet = Set(pubkeys)
        lock.withLock {
            guard !isStopped else { return }
            lastSubscribedPubkeys = pubkeys
            lastSubscribedPubkeySet = pubkeySet
            if pubkeys.isEmpty {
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
            } else {
                let chunks = makeChunkedReqFramesLocked(for: pubkeys, now: now)
                guard !chunks.isEmpty else { return }
                for (url, ws) in socketsByURL {
                    let key = url.absoluteString
                    let frames = openPendingSubscriptionsLocked(newChunks: chunks, forRelayKey: key)
                    outgoingSockets.append((ws, frames))
                }
                for (key, sender) in simulatedSendersByRelay {
                    let frames = openPendingSubscriptionsLocked(newChunks: chunks, forRelayKey: key)
                    outgoingSimulated.append((sender, frames))
                }
                logicalActiveSubIDs = chunks.map(\.subID)
                outgoingLogicalFrames.append(contentsOf: chunks.map(\.frame))
            }
        }
        for (ws, frames) in outgoingSockets {
            for frame in frames { ws.send(frame) }
        }
        #else
        var outgoingTasks: [(URLSessionWebSocketTask, [String])] = []
        let pubkeySet = Set(pubkeys)
        lock.withLock {
            guard !isStopped else { return }
            lastSubscribedPubkeys = pubkeys
            lastSubscribedPubkeySet = pubkeySet
            if pubkeys.isEmpty {
                for (url, task) in tasksByURL {
                    let key = url.absoluteString
                    let frames = closeAllSubscriptionsLocked(forRelayKey: key)
                    if !frames.isEmpty { outgoingTasks.append((task, frames)) }
                }
                for (key, sender) in simulatedSendersByRelay {
                    let frames = closeAllSubscriptionsLocked(forRelayKey: key)
                    if !frames.isEmpty { outgoingSimulated.append((sender, frames)) }
                }
                for active in logicalActiveSubIDs {
                    outgoingLogicalFrames.append(makeCloseFrame(subID: active))
                }
                logicalActiveSubIDs.removeAll()
            } else {
                let chunks = makeChunkedReqFramesLocked(for: pubkeys, now: now)
                guard !chunks.isEmpty else { return }
                for (url, task) in tasksByURL {
                    let key = url.absoluteString
                    let frames = openPendingSubscriptionsLocked(newChunks: chunks, forRelayKey: key)
                    outgoingTasks.append((task, frames))
                }
                for (key, sender) in simulatedSendersByRelay {
                    let frames = openPendingSubscriptionsLocked(newChunks: chunks, forRelayKey: key)
                    outgoingSimulated.append((sender, frames))
                }
                logicalActiveSubIDs = chunks.map(\.subID)
                outgoingLogicalFrames.append(contentsOf: chunks.map(\.frame))
            }
        }
        for (task, frames) in outgoingTasks {
            for frame in frames { task.send(.string(frame)) { _ in } }
        }
        #endif

        for (sender, frames) in outgoingSimulated {
            for frame in frames { sender(frame) }
        }
        for frame in outgoingLogicalFrames {
            frameSender?(frame)
        }
    }

    private func closeAllSubscriptionsLocked(forRelayKey key: String) -> [String] {
        var state = subStateByRelay[key] ?? RelaySubscriptionState()
        let allIDs = state.pendingSubIDs
            .union(state.pendingEOSEDSubIDs)
            .union(state.liveSubIDs)
            .sorted()
        state.pendingSubIDs.removeAll()
        state.pendingEOSEDSubIDs.removeAll()
        state.liveSubIDs.removeAll()
        subStateByRelay[key] = state
        return allIDs.map { makeCloseFrame(subID: $0) }
    }

    private func openPendingSubscriptionsLocked(
        newChunks: [(subID: String, frame: String)],
        forRelayKey key: String
    ) -> [String] {
        var state = subStateByRelay[key] ?? RelaySubscriptionState()
        var frames: [String] = []
        // Close any superseded pending chunks that never finished EOSE as a full generation,
        // while keeping `liveSubIDs` open (make-before-break) until all new chunks hit EOSE.
        let supersededPending = state.pendingSubIDs
            .union(state.pendingEOSEDSubIDs)
            .subtracting(state.liveSubIDs)
            .sorted()
        for oldPending in supersededPending {
            frames.append(makeCloseFrame(subID: oldPending))
        }
        state.pendingSubIDs = Set(newChunks.map(\.subID))
        state.pendingEOSEDSubIDs.removeAll()
        subStateByRelay[key] = state
        frames.append(contentsOf: newChunks.map(\.frame))
        return frames
    }

    private func makeCloseFrame(subID: String) -> String {
        "[\"CLOSE\",\"\(subID)\"]"
    }

    private func makeReqFrame(subID: String, for pubkeys: [String], now: Date) -> String? {
        guard !pubkeys.isEmpty else { return nil }
        let since = max(0, Int(now.timeIntervalSince1970 - Self.subscriptionSinceLookbackSeconds))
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

    private func connect(url: URL, expectedEpoch: UInt64? = nil) {
        let epoch: UInt64? = lock.withLock {
            guard isRunning else { return nil }
            if let expectedEpoch, expectedEpoch != runEpoch { return nil }
            return runEpoch
        }
        guard let epoch else { return }
        let relayKey = url.absoluteString
        #if os(Linux)
        WebSocket.connect(
            to: url.absoluteString,
            configuration: WebSocketClient.Configuration(maxFrameSize: maxInboundFrameBytes),
            on: eventLoopGroup
        ) { [weak self] ws in
            guard let self else {
                _ = ws.close()
                return
            }
            let pubkeys = self.currentOwnedPubkeys()
            let now = self.clock()
            let connectOutcome: (stillRunning: Bool, displaced: WebSocket?, initialReqs: [String]) = self.lock.withLock {
                guard self.isRunning, self.runEpoch == epoch else {
                    return (false, nil, [])
                }
                let displaced = self.socketsByURL.updateValue(ws, forKey: url)
                let chunks = self.registerRelayConnectionLocked(relayKey: relayKey, fallbackPubkeys: pubkeys, now: now)
                return (true, displaced, chunks.map(\.frame))
            }
            if let displaced = connectOutcome.displaced, displaced !== ws {
                _ = displaced.close(code: .goingAway)
            }
            guard connectOutcome.stillRunning else {
                _ = ws.close()
                return
            }
            for msg in connectOutcome.initialReqs {
                ws.send(msg)
            }
            ws.onText { [weak self] _, text in
                self?.handleRelayMessage(text, fromRelay: relayKey)
            }
            ws.onClose.whenComplete { [weak self] _ in
                guard let self else { return }
                let shouldReconnect = self.lock.withLock { () -> Bool in
                    guard self.socketsByURL[url] === ws else { return false }
                    self.socketsByURL.removeValue(forKey: url)
                    self.subStateByRelay.removeValue(forKey: relayKey)
                    return self.isRunning && self.runEpoch == epoch
                }
                guard shouldReconnect else { return }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in
                    self?.connect(url: url, expectedEpoch: epoch)
                }
            }
        }.whenFailure { [weak self] _ in
            guard let self, self.lock.withLock({ self.isRunning && self.runEpoch == epoch && self.socketsByURL[url] == nil }) else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.connect(url: url, expectedEpoch: epoch)
            }
        }
        #else
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = maxInboundFrameBytes
        let pubkeys = currentOwnedPubkeys()
        let now = clock()
        let connectOutcome: (stillRunning: Bool, displaced: URLSessionWebSocketTask?, initialReqs: [String]) = lock.withLock {
            guard isRunning, runEpoch == epoch else {
                return (false, nil, [])
            }
            let displaced = tasksByURL.updateValue(task, forKey: url)
            let reqs = registerRelayConnectionLocked(relayKey: relayKey, fallbackPubkeys: pubkeys, now: now).map(\.frame)
            return (true, displaced, reqs)
        }
        if let displaced = connectOutcome.displaced, displaced !== task {
            displaced.cancel(with: .goingAway, reason: nil)
        }
        guard connectOutcome.stillRunning else {
            task.cancel(with: .goingAway, reason: nil)
            return
        }
        task.resume()
        for msg in connectOutcome.initialReqs {
            task.send(.string(msg)) { _ in }
        }
        receiveLoop(task: task, url: url, epoch: epoch)
        #endif
    }

    #if !os(Linux)
    private func receiveLoop(task: URLSessionWebSocketTask, url: URL, epoch: UInt64) {
        let relayKey = url.absoluteString
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                if case .string(let text) = message {
                    self.handleRelayMessage(text, fromRelay: relayKey)
                }
                self.receiveLoop(task: task, url: url, epoch: epoch)
            case .failure:
                let shouldReconnect = self.lock.withLock { () -> Bool in
                    guard self.tasksByURL[url] === task else { return false }
                    self.tasksByURL.removeValue(forKey: url)
                    self.subStateByRelay.removeValue(forKey: relayKey)
                    return self.isRunning && self.runEpoch == epoch
                }
                guard shouldReconnect else { return }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in
                    self?.connect(url: url, expectedEpoch: epoch)
                }
            }
        }
    }
    #endif

    /// Parses a Nostr relay `["EOSE", subID]` or `["EVENT", subID, eventDict]` frame
    /// and dispatches APNs wake-ups for fresh, post-EOSE kind-1059 gift wraps.
    public func handleRelayMessage(_ text: String, fromRelay relayKey: String? = nil) {
        // Enforce explicit inbound WebSocket text frame cap BEFORE JSON parsing to protect
        // against rogue/compromised relays sending multi-megabyte JSON bombs.
        guard text.utf8.count <= maxInboundFrameBytes else {
            return
        }
        guard let data = text.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
              arr.count >= 2,
              let frameType = arr[0] as? String,
              let subID = arr[1] as? String else {
            return
        }

        if frameType == "EOSE" {
            handleEOSE(subID: subID, relayKey: relayKey)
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
                self?.sweepExpiredAndRefreshIfNeeded()
            }
        }
        guard !deliveries.isEmpty else { return }

        // Fast read-only precheck: if every registered device for this recipient has ALREADY
        // been permanently delivered `eventID`, skip redundant BIP-340 verification across
        // sibling relays while still allowing partial retries when any device failed transiently.
        let allAlreadyDelivered = deliveries.allSatisfy { _, devices in
            devices.allSatisfy { store.hasDelivered(eventID: eventID, deviceToken: $0.token, now: currentNow) }
        }
        guard !allAlreadyDelivered else { return }

        // Verify canonical NIP-01 event ID and BIP-340 Schnorr signature BEFORE accepting
        // or recording in the persisted seenEventIDs cache (stops rogue relays from
        // forging APNs spam or evicting the 8,192-entry dedup table).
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

        let storeRef = self.store
        // Avoid retaining up to 128 KiB of ciphertext per in-flight APNs retry when it already
        // exceeds APNSClient's 4 KiB envelope cap (APNSClient strips `gw` and sends `gw_oversized`).
        let deliveryCiphertext = ciphertext.utf8.count > APNSClient.maxAPNSBodyBytes
            ? Self.oversizedCiphertextSentinel
            : ciphertext
        for (pubkey, devices) in deliveries {
            for device in devices {
                guard !lock.withLock({ isStopped }) else { return }
                guard storeRef.tryBeginDelivery(eventID: eventID, deviceToken: device.token, now: currentNow) else {
                    continue
                }
                let initialToken = device.token
                let taskID = UUID()
                let scheduled = lock.withLock { () -> Bool in
                    guard !isStopped else { return false }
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
                sweepExpiredAndRefreshIfNeeded()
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

    private func handleEOSE(subID: String, relayKey: String?) {
        guard let relayKey else { return }
        #if os(Linux)
        var closeFramesAndSocket: (WebSocket, [String])?
        var closeFramesAndSim: (@Sendable (String) -> Void, [String])?
        lock.withLock {
            guard var state = subStateByRelay[relayKey], state.pendingSubIDs.contains(subID) else { return }
            state.pendingSubIDs.remove(subID)
            state.pendingEOSEDSubIDs.insert(subID)
            var closeFrames: [String] = []
            if state.pendingSubIDs.isEmpty {
                let oldLive = state.liveSubIDs.subtracting(state.pendingEOSEDSubIDs).sorted()
                state.liveSubIDs = state.pendingEOSEDSubIDs
                state.pendingEOSEDSubIDs.removeAll()
                closeFrames = oldLive.map { makeCloseFrame(subID: $0) }
            }
            subStateByRelay[relayKey] = state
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
            for frame in frames { ws.send(frame) }
        }
        if let (sim, frames) = closeFramesAndSim {
            for frame in frames { sim(frame) }
        }
        #else
        var closeFramesAndTask: (URLSessionWebSocketTask, [String])?
        var closeFramesAndSim: (@Sendable (String) -> Void, [String])?
        lock.withLock {
            guard var state = subStateByRelay[relayKey], state.pendingSubIDs.contains(subID) else { return }
            state.pendingSubIDs.remove(subID)
            state.pendingEOSEDSubIDs.insert(subID)
            var closeFrames: [String] = []
            if state.pendingSubIDs.isEmpty {
                let oldLive = state.liveSubIDs.subtracting(state.pendingEOSEDSubIDs).sorted()
                state.liveSubIDs = state.pendingEOSEDSubIDs
                state.pendingEOSEDSubIDs.removeAll()
                closeFrames = oldLive.map { makeCloseFrame(subID: $0) }
            }
            subStateByRelay[relayKey] = state
            if !closeFrames.isEmpty {
                if let url = URL(string: relayKey), let task = tasksByURL[url] {
                    closeFramesAndTask = (task, closeFrames)
                }
                if let sim = simulatedSendersByRelay[relayKey] {
                    closeFramesAndSim = (sim, closeFrames)
                }
            }
        }
        if let (task, frames) = closeFramesAndTask {
            for frame in frames { task.send(.string(frame)) { _ in } }
        }
        if let (sim, frames) = closeFramesAndSim {
            for frame in frames { sim(frame) }
        }
        #endif
    }
}
