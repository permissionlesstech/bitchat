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
// - Every `REQ` uses a monotonic subscription ID (`bitchat-push-1059-<seq>`)
//   with both `"limit": 0` and `"since": now - 72h`.
// - Each relay connection enforces an EOSE gate: all `EVENT` frames received
//   before `["EOSE", subID]` are recorded in the persisted dedup store and
//   dropped without dispatching APNs.
// - Subscription refreshes use make-before-break: the previous live sub stays
//   active until the replacement sub hits `EOSE`, then the old sub is `CLOSE`d.
// - Live events must carry a plausible NIP-59 `created_at` (within 54h past /
//   15m future of current time; NIP-59 backdates up to 48h).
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
    public static let maxGiftWrapFutureSkewSeconds: TimeInterval = 15 * 60
    /// Lower bound included in `REQ` alongside `"limit": 0` so relays that treat
    /// `limit: 0` as unset only scan recent history before sending `EOSE`, while
    /// still accepting all future live NIP-59 gift wraps (whose `created_at` is
    /// always `>= now - 48h > reqTime - 72h`).
    public static let subscriptionSinceLookbackSeconds: TimeInterval = 72 * 60 * 60

    private struct RelaySubscriptionState {
        var liveSubID: String?
        var pendingSubID: String?
    }

    private let relayURLs: [URL]
    private let store: RegistrationStore
    private let apns: APNSClient
    private let frameSender: (@Sendable (String) -> Void)?
    private let ownedPubkeysFilter: (@Sendable ([String]) -> [String])?
    private let onTokenInvalidated: (@Sendable (String, String, Date) -> Void)?
    private let clock: @Sendable () -> Date
    private let lock = NSLock()
    private var isRunning = false
    private var sweepTimer: DispatchSourceTimer?
    private var lastSubscribedPubkeys: [String]?
    private let subscriptionIDPrefix = "bitchat-push-1059"
    private var subscriptionSequence: UInt64 = 0
    private var logicalActiveSubID: String?
    private var subStateByRelay: [String: RelaySubscriptionState] = [:]
    private var simulatedSendersByRelay: [String: @Sendable (String) -> Void] = [:]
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
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.relayURLs = relayURLs.compactMap { URL(string: $0) }
        self.store = store
        self.apns = apns
        self.frameSender = frameSender
        self.ownedPubkeysFilter = ownedPubkeysFilter
        self.onTokenInvalidated = onTokenInvalidated
        self.clock = now
        #if !os(Linux)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: config)
        #endif
    }

    public var relayCount: Int { relayURLs.count }

    public func start() {
        lock.withLock {
            isRunning = true
            startExpirySweepTimerLocked()
        }
        for url in relayURLs {
            connect(url: url)
        }
    }

    public func stop() {
        #if os(Linux)
        let (sockets, timer): ([WebSocket], DispatchSourceTimer?) = lock.withLock {
            isRunning = false
            let t = sweepTimer
            sweepTimer = nil
            let all = Array(socketsByURL.values)
            socketsByURL.removeAll()
            subStateByRelay.removeAll()
            return (all, t)
        }
        timer?.cancel()
        for ws in sockets {
            _ = ws.close(code: .goingAway)
        }
        #else
        let (tasks, timer): ([URLSessionWebSocketTask], DispatchSourceTimer?) = lock.withLock {
            isRunning = false
            let t = sweepTimer
            sweepTimer = nil
            let all = Array(tasksByURL.values)
            tasksByURL.removeAll()
            subStateByRelay.removeAll()
            return (all, t)
        }
        timer?.cancel()
        for task in tasks {
            task.cancel(with: .goingAway, reason: nil)
        }
        #endif
    }

    /// Attaches a simulated relay connection (used by unit tests) and opens its
    /// initial pending subscription awaiting `EOSE`.
    @discardableResult
    public func attachSimulatedRelay(
        key: String,
        send: @escaping @Sendable (String) -> Void
    ) -> String? {
        let pubkeys = currentOwnedPubkeys()
        let now = clock()
        let frameToSend: (subID: String, frame: String)? = lock.withLock {
            simulatedSendersByRelay[key] = send
            lastSubscribedPubkeys = pubkeys
            guard !pubkeys.isEmpty else {
                subStateByRelay[key] = RelaySubscriptionState(liveSubID: nil, pendingSubID: nil)
                return nil
            }
            let subID = nextSubscriptionIDLocked()
            guard let frame = makeReqFrame(subID: subID, for: pubkeys, now: now) else {
                subStateByRelay[key] = RelaySubscriptionState(liveSubID: nil, pendingSubID: nil)
                return nil
            }
            subStateByRelay[key] = RelaySubscriptionState(liveSubID: nil, pendingSubID: subID)
            return (subID, frame)
        }
        if let frameToSend {
            send(frameToSend.frame)
            return frameToSend.subID
        }
        return nil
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
        subscriptionSequence &+= 1
        return "\(subscriptionIDPrefix)-\(subscriptionSequence)"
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
        lock.withLock {
            lastSubscribedPubkeys = pubkeys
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
                if let active = logicalActiveSubID {
                    outgoingLogicalFrames.append(makeCloseFrame(subID: active))
                    logicalActiveSubID = nil
                }
            } else {
                let newSubID = nextSubscriptionIDLocked()
                guard let reqFrame = makeReqFrame(subID: newSubID, for: pubkeys, now: now) else { return }
                for (url, ws) in socketsByURL {
                    let key = url.absoluteString
                    let frames = openPendingSubscriptionLocked(newSubID: newSubID, reqFrame: reqFrame, forRelayKey: key)
                    outgoingSockets.append((ws, frames))
                }
                for (key, sender) in simulatedSendersByRelay {
                    let frames = openPendingSubscriptionLocked(newSubID: newSubID, reqFrame: reqFrame, forRelayKey: key)
                    outgoingSimulated.append((sender, frames))
                }
                logicalActiveSubID = newSubID
                outgoingLogicalFrames.append(reqFrame)
            }
        }
        for (ws, frames) in outgoingSockets {
            for frame in frames { ws.send(frame) }
        }
        #else
        var outgoingTasks: [(URLSessionWebSocketTask, [String])] = []
        lock.withLock {
            lastSubscribedPubkeys = pubkeys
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
                if let active = logicalActiveSubID {
                    outgoingLogicalFrames.append(makeCloseFrame(subID: active))
                    logicalActiveSubID = nil
                }
            } else {
                let newSubID = nextSubscriptionIDLocked()
                guard let reqFrame = makeReqFrame(subID: newSubID, for: pubkeys, now: now) else { return }
                for (url, task) in tasksByURL {
                    let key = url.absoluteString
                    let frames = openPendingSubscriptionLocked(newSubID: newSubID, reqFrame: reqFrame, forRelayKey: key)
                    outgoingTasks.append((task, frames))
                }
                for (key, sender) in simulatedSendersByRelay {
                    let frames = openPendingSubscriptionLocked(newSubID: newSubID, reqFrame: reqFrame, forRelayKey: key)
                    outgoingSimulated.append((sender, frames))
                }
                logicalActiveSubID = newSubID
                outgoingLogicalFrames.append(reqFrame)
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
        var frames: [String] = []
        if let pending = state.pendingSubID {
            frames.append(makeCloseFrame(subID: pending))
            state.pendingSubID = nil
        }
        if let live = state.liveSubID {
            frames.append(makeCloseFrame(subID: live))
            state.liveSubID = nil
        }
        subStateByRelay[key] = state
        return frames
    }

    private func openPendingSubscriptionLocked(
        newSubID: String,
        reqFrame: String,
        forRelayKey key: String
    ) -> [String] {
        var state = subStateByRelay[key] ?? RelaySubscriptionState()
        var frames: [String] = []
        // Close any superseded pending subscription that never reached EOSE,
        // while keeping `liveSubID` open (make-before-break) until `newSubID` hits EOSE.
        if let oldPending = state.pendingSubID, oldPending != state.liveSubID {
            frames.append(makeCloseFrame(subID: oldPending))
        }
        state.pendingSubID = newSubID
        subStateByRelay[key] = state
        frames.append(reqFrame)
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

    private func connect(url: URL) {
        guard lock.withLock({ isRunning }) else { return }
        let relayKey = url.absoluteString
        #if os(Linux)
        WebSocket.connect(to: url.absoluteString, on: eventLoopGroup) { [weak self] ws in
            guard let self else {
                _ = ws.close()
                return
            }
            let pubkeys = self.currentOwnedPubkeys()
            let now = self.clock()
            let connectOutcome: (stillRunning: Bool, initialReq: String?) = self.lock.withLock {
                guard self.isRunning else {
                    return (false, nil)
                }
                self.socketsByURL[url] = ws
                if self.lastSubscribedPubkeys?.isEmpty ?? true {
                    self.lastSubscribedPubkeys = pubkeys
                }
                let activePubkeys = self.lastSubscribedPubkeys ?? pubkeys
                guard !activePubkeys.isEmpty else {
                    self.subStateByRelay[relayKey] = RelaySubscriptionState(liveSubID: nil, pendingSubID: nil)
                    return (true, nil)
                }
                let subID = self.nextSubscriptionIDLocked()
                self.subStateByRelay[relayKey] = RelaySubscriptionState(liveSubID: nil, pendingSubID: subID)
                return (true, self.makeReqFrame(subID: subID, for: activePubkeys, now: now))
            }
            guard connectOutcome.stillRunning else {
                _ = ws.close()
                return
            }
            if let msg = connectOutcome.initialReq {
                ws.send(msg)
            }
            ws.onText { [weak self] _, text in
                self?.handleRelayMessage(text, fromRelay: relayKey)
            }
            ws.onClose.whenComplete { [weak self] _ in
                guard let self else { return }
                let shouldReconnect = self.lock.withLock { () -> Bool in
                    if self.socketsByURL[url] === ws {
                        self.socketsByURL.removeValue(forKey: url)
                        self.subStateByRelay.removeValue(forKey: relayKey)
                    }
                    return self.isRunning
                }
                guard shouldReconnect else { return }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in
                    self?.connect(url: url)
                }
            }
        }.whenFailure { [weak self] _ in
            guard let self, self.lock.withLock({ self.isRunning }) else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.connect(url: url)
            }
        }
        #else
        let task = session.webSocketTask(with: url)
        let pubkeys = currentOwnedPubkeys()
        let now = clock()
        let initialReq: String? = lock.withLock {
            tasksByURL[url] = task
            lastSubscribedPubkeys = pubkeys
            guard !pubkeys.isEmpty else {
                subStateByRelay[relayKey] = RelaySubscriptionState(liveSubID: nil, pendingSubID: nil)
                return nil
            }
            let subID = nextSubscriptionIDLocked()
            subStateByRelay[relayKey] = RelaySubscriptionState(liveSubID: nil, pendingSubID: subID)
            return makeReqFrame(subID: subID, for: pubkeys, now: now)
        }
        task.resume()
        if let msg = initialReq {
            task.send(.string(msg)) { _ in }
        }
        receiveLoop(task: task, url: url)
        #endif
    }

    #if !os(Linux)
    private func receiveLoop(task: URLSessionWebSocketTask, url: URL) {
        let relayKey = url.absoluteString
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                if case .string(let text) = message {
                    self.handleRelayMessage(text, fromRelay: relayKey)
                }
                self.receiveLoop(task: task, url: url)
            case .failure:
                let shouldReconnect = self.lock.withLock { () -> Bool in
                    if self.tasksByURL[url] === task {
                        self.tasksByURL.removeValue(forKey: url)
                        self.subStateByRelay.removeValue(forKey: relayKey)
                    }
                    return self.isRunning
                }
                guard shouldReconnect else { return }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in
                    self?.connect(url: url)
                }
            }
        }
    }
    #endif

    /// Parses a Nostr relay `["EOSE", subID]` or `["EVENT", subID, eventDict]` frame
    /// and dispatches APNs wake-ups for fresh, post-EOSE kind-1059 gift wraps.
    public func handleRelayMessage(_ text: String, fromRelay relayKey: String? = nil) {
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

        // Enforce per-relay EOSE gating: any event arriving on a pending (pre-EOSE)
        // subscription or an unrecognized subscription is historical backlog and must
        // be dropped without dispatching APNs (and without poisoning seenEventIDs for
        // another already-live relay that may legitimately deliver a concurrent new DM).
        if let relayKey {
            let isLiveForSub = lock.withLock { () -> Bool in
                guard let state = subStateByRelay[relayKey] else { return false }
                return state.liveSubID == subID
            }
            guard isLiveForSub else { return }
        }

        // Enforce NIP-59 `created_at` freshness: outer timestamps are randomized up to
        // 48h in the past, so anything older than 54h cannot be a newly sent DM.
        // Reject booleans and out-of-range numeric literals (e.g. 2^63, where
        // `Double(Int.max)` rounds up to `2^63` and `Int(doubleVal)` would trap).
        let rawCreatedAt = event["created_at"]
        let createdAtInt: Int
        if let number = rawCreatedAt as? NSNumber {
            #if canImport(CoreFoundation)
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return }
            #else
            guard !(rawCreatedAt is Bool) else { return }
            #endif
            if let exactInt = Int(exactly: number) {
                createdAtInt = exactInt
            } else {
                return
            }
        } else if let intVal = rawCreatedAt as? Int {
            createdAtInt = intVal
        } else if let doubleVal = rawCreatedAt as? Double,
                  doubleVal.isFinite,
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
        let subscribedSnapshot = lock.withLock { Set(lastSubscribedPubkeys ?? []) }
        for pubkey in recipientPubkeys {
            let devices = store.devices(forPubkeyHex: pubkey, now: currentNow)
            if devices.isEmpty {
                if subscribedSnapshot.contains(pubkey) {
                    prunedPreviouslySubscribed = true
                }
                continue
            }
            deliveries.append((pubkey: pubkey, devices: devices))
        }
        if prunedPreviouslySubscribed {
            sweepExpiredAndRefreshIfNeeded()
        }
        guard !deliveries.isEmpty else { return }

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

        guard store.markEventSeenIfNew(eventID, now: currentNow) else { return }

        for (pubkey, devices) in deliveries {
            for device in devices {
                Task {
                    do {
                        let result = try await self.apns.sendWakeup(
                            deviceToken: device.token,
                            bundleID: device.bundleID,
                            sandbox: device.sandbox,
                            silentOnly: device.silentOnly,
                            eventID: eventID,
                            giftWrapPubkey: ephemeralPubkey,
                            giftWrapCiphertext: ciphertext
                        )
                        if case .invalidToken = result {
                            let deletedAt = Date()
                            self.store.unregister(pubkeyHex: pubkey, token: device.token, now: deletedAt)
                            self.onTokenInvalidated?(pubkey, device.token, deletedAt)
                            self.sweepExpiredAndRefreshIfNeeded()
                        }
                    } catch {
                        // Transient APNs network error; never log sensitive tokens.
                    }
                }
            }
        }
    }

    private func handleEOSE(subID: String, relayKey: String?) {
        guard let relayKey else { return }
        #if os(Linux)
        var closeFrameAndSocket: (WebSocket, String)?
        var closeFrameAndSim: (@Sendable (String) -> Void, String)?
        lock.withLock {
            guard var state = subStateByRelay[relayKey], state.pendingSubID == subID else { return }
            let oldLive = state.liveSubID
            state.liveSubID = subID
            state.pendingSubID = nil
            subStateByRelay[relayKey] = state
            if let oldLive, oldLive != subID {
                let closeFrame = makeCloseFrame(subID: oldLive)
                if let url = URL(string: relayKey), let ws = socketsByURL[url] {
                    closeFrameAndSocket = (ws, closeFrame)
                }
                if let sim = simulatedSendersByRelay[relayKey] {
                    closeFrameAndSim = (sim, closeFrame)
                }
            }
        }
        if let (ws, frame) = closeFrameAndSocket {
            ws.send(frame)
        }
        if let (sim, frame) = closeFrameAndSim {
            sim(frame)
        }
        #else
        var closeFrameAndTask: (URLSessionWebSocketTask, String)?
        var closeFrameAndSim: (@Sendable (String) -> Void, String)?
        lock.withLock {
            guard var state = subStateByRelay[relayKey], state.pendingSubID == subID else { return }
            let oldLive = state.liveSubID
            state.liveSubID = subID
            state.pendingSubID = nil
            subStateByRelay[relayKey] = state
            if let oldLive, oldLive != subID {
                let closeFrame = makeCloseFrame(subID: oldLive)
                if let url = URL(string: relayKey), let task = tasksByURL[url] {
                    closeFrameAndTask = (task, closeFrame)
                }
                if let sim = simulatedSendersByRelay[relayKey] {
                    closeFrameAndSim = (sim, closeFrame)
                }
            }
        }
        if let (task, frame) = closeFrameAndTask {
            task.send(.string(frame)) { _ in }
        }
        if let (sim, frame) = closeFrameAndSim {
            sim(frame)
        }
        #endif
    }
}
