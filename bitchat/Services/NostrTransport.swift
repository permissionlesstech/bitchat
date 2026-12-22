import BitLogger
import BitFoundation
import Foundation
import Combine
import os
import Tor

// Minimal Nostr transport conforming to Transport for offline sending
final class NostrTransport: Transport, @unchecked Sendable {
    struct Dependencies: @unchecked Sendable {
        let notificationCenter: NotificationCenter
        let loadFavorites: @MainActor () -> [Data: FavoritesPersistenceService.FavoriteRelationship]
        let favoriteStatusForNoiseKey: @MainActor (Data) -> FavoritesPersistenceService.FavoriteRelationship?
        let favoriteStatusForPeerID: @MainActor (PeerID) -> FavoritesPersistenceService.FavoriteRelationship?
        let currentIdentity: @MainActor () throws -> NostrIdentity?
        let registerPendingGiftWrap: @MainActor (String) -> Void
        let sendEvent: @MainActor (NostrEvent) -> Void
        /// Confirmed relay send (NIP-01 `OK` on at least one connected DM relay).
        /// Used by durable outboxes (e.g. hybrid group Nostr deliveries) so sends
        /// stay queued until a relay actually accepts the event.
        let sendEventImmediately: @MainActor (NostrEvent, @escaping @MainActor (Bool) -> Void) -> Void
        private let customSendEventIsolated: (@MainActor (NostrEvent, TorURLSession.IsolationContext) -> Void)?
        private let customSendEventWithCompletionIsolated: (@MainActor (NostrEvent, TorURLSession.IsolationContext, @escaping @MainActor @Sendable () -> Void) -> Void)?
        private let customSendEventImmediatelyIsolated: (@MainActor (NostrEvent, TorURLSession.IsolationContext, @escaping @MainActor (Bool) -> Void) -> Void)?
        let geohashForIdentity: @MainActor (NostrIdentity) -> String?
        /// Emits whether a relay that carries private messages is up
        /// (fail-closed behind Tor). A connected geohash/custom relay alone
        /// doesn't count: DM sends target the default relay set and would
        /// still queue.
        let relayConnectivity: @MainActor () -> AnyPublisher<Bool, Never>
        /// Paces outbound acks. Defaults to an isolated pacer so tests don't
        /// serialize behind each other; `live` passes the process-wide one.
        let ackPacer: AckPacer
        /// Tracks per-pubkey wire modes. Defaults to an isolated store so tests
        /// don't race on `.shared`; `live` passes the process-wide one.
        let peerInteropStore: NostrPeerInteropStore
        /// Re-checked right before queued READ acks are built and dispatched so
        /// switching to Stealth Mode or disabling read receipts cancels pending
        /// READ disclosures already sitting in the pacer or in-flight wrap task.
        let readReceiptsAllowed: @MainActor () -> Bool

        init(
            notificationCenter: NotificationCenter,
            loadFavorites: @escaping @MainActor () -> [Data: FavoritesPersistenceService.FavoriteRelationship],
            favoriteStatusForNoiseKey: @escaping @MainActor (Data) -> FavoritesPersistenceService.FavoriteRelationship?,
            favoriteStatusForPeerID: @escaping @MainActor (PeerID) -> FavoritesPersistenceService.FavoriteRelationship?,
            currentIdentity: @escaping @MainActor () throws -> NostrIdentity?,
            registerPendingGiftWrap: @escaping @MainActor (String) -> Void,
            sendEvent: @escaping @MainActor @Sendable (NostrEvent) -> Void,
            sendEventImmediately: (@MainActor (NostrEvent, @escaping @MainActor (Bool) -> Void) -> Void)? = nil,
            scheduleAfter: @escaping @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void,
            relayConnectivity: @escaping @MainActor () -> AnyPublisher<Bool, Never>,
            ackPacer: AckPacer? = nil,
            peerInteropStore: NostrPeerInteropStore = NostrPeerInteropStore(),
            sendEventIsolated: (@MainActor (NostrEvent, TorURLSession.IsolationContext) -> Void)? = nil,
            sendEventWithCompletionIsolated: (@MainActor (NostrEvent, TorURLSession.IsolationContext, @escaping @MainActor @Sendable () -> Void) -> Void)? = nil,
            sendEventImmediatelyIsolated: (@MainActor (NostrEvent, TorURLSession.IsolationContext, @escaping @MainActor (Bool) -> Void) -> Void)? = nil,
            geohashForIdentity: (@MainActor (NostrIdentity) -> String?)? = nil,
            readReceiptsAllowed: (@MainActor () -> Bool)? = nil
        ) {
            self.notificationCenter = notificationCenter
            self.loadFavorites = loadFavorites
            self.favoriteStatusForNoiseKey = favoriteStatusForNoiseKey
            self.favoriteStatusForPeerID = favoriteStatusForPeerID
            self.currentIdentity = currentIdentity
            self.registerPendingGiftWrap = registerPendingGiftWrap
            self.sendEvent = sendEvent
            self.sendEventImmediately = sendEventImmediately ?? { event, completion in
                sendEvent(event)
                completion(true)
            }
            self.customSendEventIsolated = sendEventIsolated
            self.customSendEventWithCompletionIsolated = sendEventWithCompletionIsolated
            self.customSendEventImmediatelyIsolated = sendEventImmediatelyIsolated
            self.geohashForIdentity = geohashForIdentity ?? { _ in nil }
            self.relayConnectivity = relayConnectivity
            // Default pacer drives its throttle through the same injected
            // scheduler, so tests that step scheduleAfter manually keep
            // control of the ack cadence.
            self.ackPacer = ackPacer ?? AckPacer(scheduleAfter: scheduleAfter)
            self.peerInteropStore = peerInteropStore
            self.readReceiptsAllowed = readReceiptsAllowed ?? { true }
        }

        @MainActor
        func dispatchEvent(
            _ event: NostrEvent,
            isolationContext: TorURLSession.IsolationContext,
            completion: (@MainActor @Sendable () -> Void)? = nil
        ) {
            if let customSendEventWithCompletionIsolated {
                if let completion {
                    customSendEventWithCompletionIsolated(event, isolationContext, completion)
                } else {
                    customSendEventWithCompletionIsolated(event, isolationContext) {}
                }
            } else if let customSendEventIsolated {
                customSendEventIsolated(event, isolationContext)
                completion?()
            } else {
                sendEvent(event)
                completion?()
            }
        }

        @MainActor
        func dispatchEventImmediately(
            _ event: NostrEvent,
            isolationContext: TorURLSession.IsolationContext,
            completion: @escaping @MainActor (Bool) -> Void
        ) {
            if let customSendEventImmediatelyIsolated {
                customSendEventImmediatelyIsolated(event, isolationContext, completion)
            } else if let customSendEventIsolated {
                customSendEventIsolated(event, isolationContext)
                completion(true)
            } else {
                sendEventImmediately(event, completion)
            }
        }

        @MainActor
        static func live(idBridge: NostrIdentityBridge) -> Dependencies {
            Dependencies(
                notificationCenter: .default,
                loadFavorites: { FavoritesPersistenceService.shared.favorites },
                favoriteStatusForNoiseKey: { FavoritesPersistenceService.shared.getFavoriteStatus(for: $0) },
                favoriteStatusForPeerID: { FavoritesPersistenceService.shared.getFavoriteStatus(forPeerID: $0) },
                currentIdentity: { try idBridge.getCurrentNostrIdentity() },
                registerPendingGiftWrap: { NostrRelayManager.registerPendingGiftWrap(id: $0) },
                sendEvent: { NostrRelayManager.shared.sendEvent($0, isolationContext: .nostrDM) },
                sendEventImmediately: { event, completion in
                    NostrRelayManager.shared.sendEventImmediately(event, isolationContext: .nostrDM, completion: completion)
                },
                scheduleAfter: { delay, action in
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
                },
                relayConnectivity: { ObservationToken.publisher { NostrRelayManager.shared.isDMRelayConnected } },
                ackPacer: NostrTransport.sharedAckPacer,
                peerInteropStore: .shared,
                sendEventIsolated: { event, context in
                    NostrRelayManager.shared.sendEvent(event, isolationContext: context)
                },
                sendEventWithCompletionIsolated: { event, context, completion in
                    NostrRelayManager.shared.sendEvent(event, isolationContext: context, completion: completion)
                },
                sendEventImmediatelyIsolated: { event, context, completion in
                    NostrRelayManager.shared.sendEventImmediately(event, isolationContext: context, completion: completion)
                },
                geohashForIdentity: { identity in
                    let pubHex = identity.publicKeyHex.lowercased()
                    if let cached = NostrRelayManager.shared.geohash(forDerivedPubkeyHex: pubHex) {
                        return cached
                    }
                    if case .location(let ch) = LocationChannelManager.shared.selectedChannel,
                       (try? idBridge.deriveIdentity(forGeohash: ch.geohash))?.publicKeyHex.lowercased() == pubHex {
                        NostrRelayManager.shared.recordDerivedGeohashIdentity(pubkeyHex: pubHex, geohash: ch.geohash)
                        return ch.geohash.lowercased()
                    }
                    for channel in LocationChannelManager.shared.availableChannels {
                        if (try? idBridge.deriveIdentity(forGeohash: channel.geohash))?.publicKeyHex.lowercased() == pubHex {
                            NostrRelayManager.shared.recordDerivedGeohashIdentity(pubkeyHex: pubHex, geohash: channel.geohash)
                            return channel.geohash.lowercased()
                        }
                    }
                    return nil
                },
                readReceiptsAllowed: { PrivacyModeSettings.sendReadReceipts }
            )
        }
    }

    // BLE short peer ID embedded in favorites (recipient-addressed) envelopes.
    // Geohash envelopes never carry it (see NostrEmbeddedBitChat).
    // When `senderPeerIDProvider` is wired (production bootstrap), this reads
    // the live mesh peer ID at send time so a panic-wipe identity rotation
    // never embeds the pre-wipe peer ID in subsequent Nostr envelopes.
    private let stateLock = NSLock()
    private var storedSenderPeerID = PeerID(str: "")
    /// Preserves the original kind-14 rumor `created_at` per outgoing NIP-17
    /// `messageID` across retries so recipients deduplicate retries as the same rumor ID.
    private var nip17RumorCreatedAtByKey = BoundedCache<String, Date>(capacity: 256)
    private var nip17RumorCacheGeneration: UInt64 = 0
    private var _senderPeerIDProvider: (@Sendable () -> PeerID)?
    var senderPeerIDProvider: (@Sendable () -> PeerID)? {
        get { stateLock.withLock { _senderPeerIDProvider } }
        set { stateLock.withLock { _senderPeerIDProvider = newValue } }
    }
    var senderPeerID: PeerID {
        get {
            let (provider, stored) = stateLock.withLock { (_senderPeerIDProvider, storedSenderPeerID) }
            return provider?() ?? stored
        }
        set {
            stateLock.withLock {
                _senderPeerIDProvider = nil
                storedSenderPeerID = newValue
            }
        }
    }

    private func resolveNIP17RumorCreatedAt(for rumorKey: String, expectedGeneration: UInt64) -> Date {
        stateLock.withLock {
            if nip17RumorCacheGeneration != expectedGeneration {
                nip17RumorCreatedAtByKey.removeAll(keepingCapacity: false)
                nip17RumorCacheGeneration = expectedGeneration
            }
            if let cached = nip17RumorCreatedAtByKey.value(for: rumorKey) {
                return cached
            }
            let now = Date()
            nip17RumorCreatedAtByKey.set(rumorKey, value: now, refreshOrder: false)
            return now
        }
    }

    private func clearNIP17RumorCreatedAt(for rumorKey: String) {
        stateLock.withLock {
            _ = nip17RumorCreatedAtByKey.remove(rumorKey)
        }
    }

    enum DeliveryAckFailure: Sendable {
        case direct(messageID: String, peerID: PeerID)
        case geohash(messageID: String, recipientHex: String, identity: NostrIdentity)
    }

    // Throttle outbound acks — READ receipts and DELIVERED acks, direct and
    // geohash — to avoid relay rate limits. Reconnect redelivery produces a
    // burst of acks at once: 8 DELIVERED in under a second tripped damus's
    // "noting too much" during July 2026 device testing.
    private enum QueuedAck {
        case readDirect(ReadReceipt, PeerID)
        case deliveredDirect(messageID: String, peerID: PeerID)
        case deliveredGeohash(messageID: String, recipientHex: String, identity: NostrIdentity)
        case readGeohash(messageID: String, recipientHex: String, identity: NostrIdentity, threadPeerID: PeerID?)

        /// A READ is recorded as sent when it is queued, so the next read scan
        /// never retries it. DELIVERED acks are dropped first.
        var isEvictable: Bool {
            switch self {
            case .readDirect, .readGeohash: return false
            case .deliveredDirect, .deliveredGeohash: return true
            }
        }

        var isReadReceipt: Bool {
            switch self {
            case .readDirect, .readGeohash: return true
            case .deliveredDirect, .deliveredGeohash: return false
            }
        }

        /// The pacing lane: one per sending identity. Direct acks go out from
        /// the account identity on the `.nostrDM` stream; geohash acks from
        /// the identity they carry, on that identity's `.nostrGeo` stream. So
        /// each relay stream still sees at most one paced lane.
        var paceLane: String {
            switch self {
            case .readDirect, .deliveredDirect:
                return AckPacer.directLane
            case .deliveredGeohash(_, _, let identity), .readGeohash(_, _, let identity, _):
                return identity.publicKeyHex.lowercased()
            }
        }
    }

    /// Ack pacing shared across transport instances. Geohash acks are sent
    /// through short-lived transports created per ack
    /// (`makeGeohashNostrTransport()`), so a per-instance queue would only
    /// ever hold one item and never pace a burst (flagged by Codex on
    /// #1398). Production wires `sharedAckPacer` via `Dependencies.live`;
    /// tests get an isolated instance per `Dependencies` by default.
    /// Each sending identity has its own lane with its own pacing and caps:
    /// a burst of acks for one identity never delays or drops the acks of
    /// another, so ack timing cannot show that two identities share a device.
    /// @unchecked Sendable: all mutable state (`lanes`, `generation`) is
    /// confined to the serial `queue`; the class is only touched via
    /// `enqueue` and the scheduler callback, both of which hop onto it.
    final class AckPacer: @unchecked Sendable {
        typealias Scheduler = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void

        /// Lane of acks sent from the account identity over direct routes.
        static let directLane = "direct"

        final class DispatchCompletionToken: @unchecked Sendable {
            private let lock = NSLock()
            private var onComplete: (@Sendable () -> Void)?

            init(onComplete: @escaping @Sendable () -> Void) {
                self.onComplete = onComplete
            }

            func complete() {
                let action: (@Sendable () -> Void)? = lock.withLock {
                    let pending = onComplete
                    onComplete = nil
                    return pending
                }
                action?()
            }

            deinit {
                complete()
            }
        }

        private struct PendingAck {
            let send: (DispatchCompletionToken) -> Void
            let onPurged: (@Sendable () -> Void)?
            let evictable: Bool
            let isReadReceipt: Bool
        }

        private struct Lane {
            var pending: [PendingAck] = []
            var pendingHead = 0
            var evictableCount = 0
            var isSending = false
        }

        private static let maxPendingAcks = 256
        /// Above `TransportConfig.privateChatCap`, so one full chat of READs fits.
        private static let maxPendingReadAcks = 2048
        private let queue = DispatchQueue(label: "chat.bitchat.nostr-ack-pacer")
        private var lanes: [String: Lane] = [:]
        private var inFlightTokens: Set<UUID> = []
        private var idleWaiters: [UUID: @Sendable (Bool) -> Void] = [:]
        private var generation: UInt64 = 0
        private let generationLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        private var readReceiptGeneration: UInt64 = 0
        private let readReceiptGenerationLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        private let interval: TimeInterval
        private let scheduleAfter: Scheduler

        init(
            interval: TimeInterval = TransportConfig.nostrReadAckInterval,
            scheduleAfter: @escaping Scheduler = { delay, action in
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: action)
            }
        ) {
            self.interval = interval
            self.scheduleAfter = scheduleAfter
        }

        /// At the cap, the oldest evictable ack in the lane is dropped. With
        /// none queued, a new evictable ack is dropped, and READs wait up to a
        /// higher limit.
        func enqueue(
            lane laneKey: String = directLane,
            evictable: Bool = true,
            isReadReceipt: Bool = false,
            onPurged: (@Sendable () -> Void)? = nil,
            onDropped: (@Sendable () -> Void)? = nil,
            _ send: @escaping @Sendable () -> Void
        ) {
            enqueueTracked(
                lane: laneKey,
                evictable: evictable,
                isReadReceipt: isReadReceipt,
                onPurged: onPurged,
                onDropped: onDropped
            ) { token in
                send()
                token.complete()
            }
        }

        func enqueueTracked(
            lane laneKey: String = directLane,
            evictable: Bool = true,
            isReadReceipt: Bool = false,
            onPurged: (@Sendable () -> Void)? = nil,
            onDropped: (@Sendable () -> Void)? = nil,
            _ send: @escaping @Sendable (DispatchCompletionToken) -> Void
        ) {
            queue.async {
                let wasDropped = self.enqueueLocked(
                    laneKey: laneKey,
                    evictable: evictable,
                    isReadReceipt: isReadReceipt,
                    onPurged: onPurged,
                    send: send
                )
                if wasDropped {
                    onDropped?()
                } else {
                    self.processNext(laneKey)
                }
            }
        }

        /// Must be called on `queue`. Mutates `lanes[laneKey]` in place via
        /// subscript `_modify` to avoid O(N) CoW cloning of `pending`.
        /// Returns `true` when the new item was dropped due to queue capacity.
        @discardableResult
        private func enqueueLocked(
            laneKey: String,
            evictable: Bool,
            isReadReceipt: Bool,
            onPurged: (@Sendable () -> Void)?,
            send: @escaping @Sendable (DispatchCompletionToken) -> Void
        ) -> Bool {
            var shouldLogEviction = false
            var shouldLogDrop = false
            Self.mutateLane(&lanes[laneKey, default: Lane()]) { lane in
                let waiting = lane.pending.count - lane.pendingHead
                if waiting >= Self.maxPendingAcks {
                    if lane.evictableCount > 0,
                       let index = lane.pending[lane.pendingHead...].firstIndex(where: \.evictable) {
                        lane.pending.remove(at: index)
                        lane.evictableCount -= 1
                        shouldLogEviction = true
                    } else if evictable || waiting >= Self.maxPendingReadAcks {
                        shouldLogDrop = true
                        return
                    }
                }
                lane.pending.append(PendingAck(send: send, onPurged: onPurged, evictable: evictable, isReadReceipt: isReadReceipt))
                if evictable {
                    lane.evictableCount += 1
                }
            }
            if shouldLogEviction {
                SecureLogger.warning("NostrTransport: ack queue full; dropped the oldest DELIVERED ack", category: .nostr)
            } else if shouldLogDrop {
                SecureLogger.warning("NostrTransport: ack queue full; dropped a new ack", category: .nostr)
            }
            return shouldLogDrop
        }

        private static func mutateLane<R>(_ lane: inout Lane, _ body: (inout Lane) -> R) -> R {
            body(&lane)
        }

        /// Tracks an asynchronous crypto/relay dispatch handed off from a popped
        /// ACK so `awaitIdle(timeout:)` waits until the gift-wrap is actually
        /// written to the relay pool before background teardown disconnects.
        func trackAsyncDispatch() -> DispatchCompletionToken {
            let tokenID = UUID()
            let capturedGeneration = queue.sync { () -> UInt64 in
                self.inFlightTokens.insert(tokenID)
                return self.generation
            }
            return DispatchCompletionToken { [weak self] in
                guard let self else { return }
                self.queue.async {
                    if self.generation == capturedGeneration {
                        self.inFlightTokens.remove(tokenID)
                        self.notifyIdleWaitersIfDrained()
                    }
                }
            }
        }

        /// Suspends until all queued ACKs across all lanes have popped and their
        /// detached gift-wrap dispatches have finished writing to connected relay
        /// sockets, or `timeout` elapses or the calling task is cancelled.
        /// Returns `true` when fully drained.
        @discardableResult
        func awaitIdle(timeout: TimeInterval) async -> Bool {
            if Task.isCancelled {
                return queue.sync { isDrainedLocked }
            }
            guard timeout > 0 else {
                return queue.sync { isDrainedLocked }
            }
            let waiterID = UUID()
            enum WaiterState {
                case pending
                case active(CheckedContinuation<Bool, Never>)
                case cancelledBeforeContinuation
                case resumed
            }
            let state = OSAllocatedUnfairLock(initialState: WaiterState.pending)
            let finish: @Sendable (Bool) -> Void = { result in
                let continuation: CheckedContinuation<Bool, Never>? = state.withLock { current in
                    switch current {
                    case .active(let cont):
                        current = .resumed
                        return cont
                    case .pending:
                        current = .cancelledBeforeContinuation
                        return nil
                    case .cancelledBeforeContinuation, .resumed:
                        return nil
                    }
                }
                continuation?.resume(returning: result)
            }

            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let shouldEnqueue: Bool = state.withLock { current in
                        switch current {
                        case .pending:
                            current = .active(continuation)
                            return true
                        case .cancelledBeforeContinuation, .active, .resumed:
                            current = .resumed
                            return false
                        }
                    }
                    guard shouldEnqueue else {
                        continuation.resume(returning: false)
                        return
                    }
                    self.queue.async { [weak self] in
                        guard let self else {
                            finish(true)
                            return
                        }
                        if self.isDrainedLocked {
                            finish(true)
                            return
                        }
                        let alreadyResumed = state.withLock {
                            if case .resumed = $0 { return true }
                            return false
                        }
                        guard !alreadyResumed else { return }
                        self.idleWaiters[waiterID] = finish
                        self.scheduleAfter(timeout) { [weak self] in
                            guard let self else {
                                finish(false)
                                return
                            }
                            self.queue.async {
                                _ = self.idleWaiters.removeValue(forKey: waiterID)
                                finish(false)
                            }
                        }
                    }
                }
            } onCancel: {
                finish(false)
                self.queue.async { [weak self] in
                    _ = self?.idleWaiters.removeValue(forKey: waiterID)
                }
            }
        }

        private var isDrainedLocked: Bool {
            inFlightTokens.isEmpty && lanes.values.allSatisfy { $0.pendingHead >= $0.pending.count }
        }

        private func notifyIdleWaitersIfDrained() {
            guard isDrainedLocked, !idleWaiters.isEmpty else { return }
            let waiters = Array(idleWaiters.values)
            idleWaiters.removeAll(keepingCapacity: false)
            for resume in waiters {
                resume(true)
            }
        }

        /// Lock-free-fast generation read without blocking on pending ack queue items.
        func fastGeneration() -> UInt64 {
            generationLock.withLock { $0 }
        }

        /// Lock-free-fast read-receipt policy generation bumped on Stealth Mode
        /// activation, read-receipt disable, and panic wipe.
        func fastReadReceiptGeneration() -> UInt64 {
            readReceiptGenerationLock.withLock { $0 }
        }

        /// Returns the current panic-wipe generation synchronized with the pacer
        /// queue (also acts as a queue barrier for tests).
        func currentGeneration() -> UInt64 {
            queue.sync { generation }
        }

        /// Synchronously purges all queued READ acks across every lane while
        /// preserving queued DELIVERED acks, bumps `readReceiptGeneration`
        /// so any READ ack already hopped off the pacer or mid-encryption is
        /// dropped before relay dispatch, and settles each purged READ via its
        /// `onPurged` hook so pending-confirmation tracking never leaks.
        func purgeReadReceipts() {
            let purgedCallbacks: [@Sendable () -> Void] = queue.sync {
                self.readReceiptGeneration &+= 1
                let updatedReadGen = self.readReceiptGeneration
                self.readReceiptGenerationLock.withLock { $0 = updatedReadGen }
                var callbacks: [@Sendable () -> Void] = []
                var emptyLanes: [String] = []
                for key in Array(self.lanes.keys) {
                    Self.mutateLane(&self.lanes[key, default: Lane()]) { lane in
                        if lane.pendingHead < lane.pending.count {
                            var kept: [PendingAck] = []
                            kept.reserveCapacity(lane.pending.count - lane.pendingHead)
                            for item in lane.pending[lane.pendingHead...] {
                                if item.isReadReceipt {
                                    if let onPurged = item.onPurged {
                                        callbacks.append(onPurged)
                                    }
                                } else {
                                    kept.append(item)
                                }
                            }
                            lane.pending = kept
                            lane.pendingHead = 0
                            lane.evictableCount = kept.reduce(into: 0) { count, item in
                                if item.evictable { count += 1 }
                            }
                        } else {
                            lane.pending.removeAll(keepingCapacity: false)
                            lane.pendingHead = 0
                            lane.evictableCount = 0
                        }
                        if lane.pending.isEmpty && !lane.isSending {
                            emptyLanes.append(key)
                        }
                    }
                }
                for key in emptyLanes {
                    self.lanes.removeValue(forKey: key)
                }
                self.notifyIdleWaitersIfDrained()
                return callbacks
            }
            for callback in purgedCallbacks {
                callback()
            }
        }

        /// Synchronously drops all queued ACK closures (which may capture
        /// pre-panic Nostr identities and peer IDs) and fences any in-flight
        /// pacing timer callback.
        func resetForPanic() {
            queue.sync {
                self.generation &+= 1
                let updated = self.generation
                self.generationLock.withLock { $0 = updated }
                self.readReceiptGeneration &+= 1
                let updatedReadGen = self.readReceiptGeneration
                self.readReceiptGenerationLock.withLock { $0 = updatedReadGen }
                self.lanes.removeAll(keepingCapacity: false)
                self.inFlightTokens.removeAll(keepingCapacity: false)
                self.notifyIdleWaitersIfDrained()
            }
        }

        private static func compactIfNeeded(_ lane: inout Lane) {
            if lane.pendingHead == lane.pending.count {
                lane.pending.removeAll(keepingCapacity: true)
                lane.pendingHead = 0
                lane.evictableCount = 0
            } else if lane.pendingHead >= 32 && lane.pendingHead * 2 >= lane.pending.count {
                lane.pending.removeFirst(lane.pendingHead)
                lane.pendingHead = 0
            }
        }

        /// Must be called on `queue`. An idle, empty lane is dropped.
        private func processNext(_ laneKey: String) {
            guard lanes[laneKey] != nil else { return }
            var poppedSend: ((DispatchCompletionToken) -> Void)?
            var shouldRemoveLane = false
            Self.mutateLane(&lanes[laneKey, default: Lane()]) { lane in
                guard !lane.isSending else { return }
                guard lane.pendingHead < lane.pending.count else {
                    shouldRemoveLane = true
                    return
                }
                lane.isSending = true
                let item = lane.pending[lane.pendingHead]
                if item.evictable {
                    lane.evictableCount = max(0, lane.evictableCount - 1)
                }
                poppedSend = item.send
                lane.pendingHead += 1
                Self.compactIfNeeded(&lane)
            }
            if shouldRemoveLane {
                lanes.removeValue(forKey: laneKey)
                notifyIdleWaitersIfDrained()
                return
            }
            guard let send = poppedSend else { return }
            let currentGeneration = generation
            let tokenID = UUID()
            inFlightTokens.insert(tokenID)
            let token = DispatchCompletionToken { [weak self] in
                guard let self else { return }
                self.queue.async {
                    self.inFlightTokens.remove(tokenID)
                    self.notifyIdleWaitersIfDrained()
                }
            }
            send(token)
            scheduleAfter(interval) { [weak self] in
                guard let self else { return }
                self.queue.async {
                    guard self.generation == currentGeneration else { return }
                    self.lanes[laneKey]?.isSending = false
                    self.processNext(laneKey)
                }
            }
        }
    }
    static let sharedAckPacer = AckPacer()
    private let dependencies: Dependencies
    private var favoriteStatusObserver: NSObjectProtocol?

    // Reachability Cache (thread-safe)
    /// Peers eligible for normal Nostr DM/ack routing: mutual favorites with a
    /// valid 32-byte Nostr public key.
    private var reachablePeers: Set<PeerID> = []
    private var reachableShortPeers: Set<PeerID> = []
    /// Additional 1:1 Nostr routes learned from mutual 1:1 DM exchanges or
    /// shared encrypted private groups (keyed by both 16-hex short ID and
    /// 64-hex Noise key when known -> normalized Bech32 npub).
    private var additionalReachableNpubs: [PeerID: String] = [:]
    /// Peers with any stored valid Nostr public key (including one-sided
    /// relationships) so `[FAVORITED]`/`[UNFAVORITED]` notifications can be
    /// resolved synchronously before a removal deletes the relationship.
    private var favoriteNotificationNpubs: [PeerID: String] = [:]
    // Mirror of the relay manager's connection state, cached here because
    // canDeliverPromptly is called synchronously off the main actor.
    private var relaysConnected = false
    private var relayConnectivityCancellable: AnyCancellable?
    /// Invoked on the main actor after `relaysConnected` transitions, so
    /// higher layers (e.g. MessageRouter outbox flush) always observe the
    /// updated `canDeliverPromptly` state with no barrier race.
    var onRelayConnectivityChanged: (@MainActor (Bool) -> Void)?
    /// Invoked on the main actor when a 1:1 Nostr DM send settles with NIP-01
    /// `OK` confirmation (`accepted == true`) or failure/offline drop (`false`).
    var onPrivateMessageSendResult: (@MainActor (_ messageID: String, _ peerID: PeerID, _ accepted: Bool) -> Void)?
    /// Invoked on the main actor when a Nostr READ receipt enters the confirmed
    /// ACK pipeline so callers can defer persisting it as sent until NIP-01 `OK`.
    var onReadReceiptEnqueued: (@MainActor (_ messageID: String, _ peerID: PeerID?) -> Void)?
    /// Invoked on the main actor when a confirmed Nostr READ receipt settles.
    /// `accepted == true` means at least one relay returned NIP-01 `OK`.
    /// `suppressedByPolicy == true` means the receipt was intentionally skipped
    /// (read receipts disabled, Stealth Mode, or plaintext NIP-17 peer) and
    /// must remain marked handled without retrying.
    var onReadReceiptCompleted: (@MainActor (_ messageID: String, _ peerID: PeerID?, _ accepted: Bool, _ suppressedByPolicy: Bool) -> Void)?
    /// Invoked on the main actor when a confirmed Nostr DELIVERED ACK fails to
    /// receive NIP-01 `OK` while no panic wipe occurred.
    var onDeliveryAckSendFailed: (@MainActor (DeliveryAckFailure) -> Void)?
    /// Hook enabled when multi-device linking has at least one linked device
    /// and the destination conversation permits persistent multi-device sync;
    /// publishes a standard NIP-17 self-copy to our own pubkey so Mac ↔ iPhone
    /// timelines stay synchronized over Nostr.
    var shouldPublishMultiDeviceSelfCopies: (@MainActor (PeerID) -> Bool)?
    private let queue = DispatchQueue(label: "nostr.transport.state", attributes: .concurrent)

    @MainActor
    init(
        keychain _: KeychainManagerProtocol,
        idBridge: NostrIdentityBridge,
        dependencies: Dependencies? = nil
    ) {
        self.dependencies = dependencies ?? .live(idBridge: idBridge)
        
        setupObservers()
        
        // Synchronously warm the cache to avoid startup race
        refreshReachablePeersSynchronously()

        relayConnectivityCancellable = self.dependencies.relayConnectivity()
            .removeDuplicates()
            .sink { [weak self] connected in
                guard let self else { return }
                let didChange: Bool = self.queue.sync(flags: .barrier) {
                    let changed = self.relaysConnected != connected
                    self.relaysConnected = connected
                    return changed
                }
                if didChange {
                    Task { @MainActor [weak self] in
                        self?.onRelayConnectivityChanged?(connected)
                    }
                }
            }
    }

    deinit {
        if let favoriteStatusObserver {
            dependencies.notificationCenter.removeObserver(favoriteStatusObserver)
        }
    }

    private func setupObservers() {
        favoriteStatusObserver = dependencies.notificationCenter.addObserver(
            forName: .favoriteStatusChanged,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.refreshReachablePeers()
        }
    }

    private func refreshReachablePeers() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.refreshReachablePeersSynchronously()
            }
            return
        }
        Task { @MainActor [weak self] in
            self?.refreshReachablePeersSynchronously()
        }
    }

    @MainActor
    private func refreshReachablePeersSynchronously() {
        let favorites = dependencies.loadFavorites()
        var reachableSet = Set<PeerID>()
        var reachableShortSet = Set<PeerID>()
        var notificationNpubs: [PeerID: String] = [:]

        for relationship in favorites.values {
            guard let npub = FavoritesPersistenceService.normalizeNostrNpub(relationship.peerNostrPublicKey) else {
                continue
            }
            let fullID = PeerID(hexData: relationship.peerNoisePublicKey)
            let shortID = PeerID(publicKey: relationship.peerNoisePublicKey)
            notificationNpubs[fullID] = npub
            notificationNpubs[shortID] = npub

            // Normal Nostr DM reachability requires a mutual favorite.
            if relationship.isMutual {
                reachableSet.insert(fullID)
                reachableSet.insert(shortID)
                reachableShortSet.insert(shortID)
            }
        }

        queue.sync(flags: .barrier) {
            self.reachablePeers = reachableSet
            self.reachableShortPeers = reachableShortSet
            self.favoriteNotificationNpubs = notificationNpubs
        }
    }

    /// Updates supplemental 1:1 Nostr routes learned from mutual 1:1 DM
    /// key exchanges and shared encrypted private groups. Values may be `npub1...`
    /// or 64-char hex and are normalized before storage.
    @MainActor
    @discardableResult
    func updateAdditionalNostrRoutes(_ routes: [PeerID: String]) -> Set<PeerID> {
        var normalized: [PeerID: String] = [:]
        normalized.reserveCapacity(routes.count * 2)
        for (peerID, rawKey) in routes {
            guard let npub = FavoritesPersistenceService.normalizeNostrNpub(rawKey) else { continue }
            normalized[peerID] = npub
            let short = peerID.toShort()
            if short != peerID {
                normalized[short] = npub
            }
        }
        return queue.sync(flags: .barrier) {
            let changed = normalized.compactMap { peerID, npub in
                self.additionalReachableNpubs[peerID] == npub ? nil : peerID.toShort()
            }
            self.additionalReachableNpubs = normalized
            return Set(changed)
        }
    }

    // MARK: - Transport Protocol Conformance

    weak var eventDelegate: TransportEventDelegate?
    weak var peerEventsDelegate: TransportPeerEventsDelegate?

    var myPeerID: PeerID { senderPeerID }

    // Nostr has no radio to start, stop, or cut on panic.
    func startServices() {}
    func stopServices() {}
    func emergencyDisconnectAll() {}

    func isPeerReachable(_ peerID: PeerID) -> Bool {
        // Callers address peers by either the short 16-hex ID or the full
        // 64-hex noise key (offline favorites), so compare in short form.
        let short = peerID.toShort()
        return queue.sync {
            reachablePeers.contains(peerID)
                || reachableShortPeers.contains(short)
                || additionalReachableNpubs[peerID] != nil
                || additionalReachableNpubs[short] != nil
        }
    }

    private func cachedFavoriteNotificationNpub(for peerID: PeerID) -> String? {
        let short = peerID.toShort()
        return queue.sync {
            let favoriteNpub = favoriteNotificationNpubs[peerID] ?? favoriteNotificationNpubs[short]
            let isMutualFavorite = reachablePeers.contains(peerID) || reachableShortPeers.contains(short)
            if isMutualFavorite, let favoriteNpub {
                return favoriteNpub
            }
            // Prefer verified supplemental routes over a one-sided favorite entry,
            // matching `resolveRecipientNpub(for:)`.
            let additionalNpub = additionalReachableNpubs[peerID] ?? additionalReachableNpubs[short]
            return additionalNpub ?? favoriteNpub
        }
    }

    /// True when we know a valid Nostr npub for `peerID` (even if one-sided
    /// or learned via supplemental 1:1 routes) so `[FAVORITED]`/`[UNFAVORITED]`
    /// notifications can still be delivered.
    func canSendFavoriteNotification(to peerID: PeerID) -> Bool {
        cachedFavoriteNotificationNpub(for: peerID) != nil
    }

    /// Returns a normalized Bech32 `npub1...` for `peerID` when currently
    /// resolvable from favorites or supplemental 1:1 Nostr routes, so callers
    /// queuing favorite toggles while offline can snapshot it before removal.
    @MainActor
    func favoriteNotificationNpub(for peerID: PeerID) -> String? {
        cachedFavoriteNotificationNpub(for: peerID) ?? resolveRecipientNpub(for: peerID)
    }

    var hasConnectedDMRelay: Bool {
        queue.sync { relaysConnected }
    }

    func canDeliverPromptly(to peerID: PeerID) -> Bool {
        // A known npub makes a peer "reachable", but with no relay
        // connection a send only joins the local queue. Answering honestly
        // here lets the router hand a sealed copy to a courier in parallel
        // instead of waiting for internet that may never come.
        isPeerReachable(peerID) && queue.sync { relaysConnected }
    }

    func canDeliverSecurely(to peerID: PeerID) -> Bool {
        // Nostr has no link bindings to forge; a known recipient key plus a
        // connected relay is the strongest delivery signal it has. The router
        // already retains + couriers for Nostr sends, so keep that behavior.
        canDeliverPromptly(to: peerID)
    }

    // Mesh-only discovery, Noise, and broadcast Transport hooks use the inert
    // defaults defined in `extension Transport`.

    func sendPrivateMessage(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String) {
        sendPrivateMessageConfirmed(content, to: peerID, messageID: messageID, timestamp: nil) { [weak self] accepted, _ in
            self?.onPrivateMessageSendResult?(messageID, peerID, accepted)
        }
    }

    /// Returns the relay result and the recipient npub when the wire format
    /// supports a subsequent BitChat delivery receipt.
    func sendPrivateMessageConfirmed(
        _ content: String,
        to peerID: PeerID,
        messageID: String,
        timestamp: Date?,
        completion: @escaping @MainActor @Sendable (_ accepted: Bool, _ receiptNpub: String?) -> Void
    ) {
        let generation = dependencies.ackPacer.fastGeneration()
        Task { @MainActor [weak self] in
            guard let self else {
                completion(false, nil)
                return
            }
            guard dependencies.ackPacer.fastGeneration() == generation else {
                completion(false, nil)
                return
            }
            guard let recipientNpub = resolveRecipientNpub(for: peerID),
                  let recipientHex = npubToHex(recipientNpub),
                  let senderIdentity = try? dependencies.currentIdentity() else {
                completion(false, nil)
                return
            }
            SecureLogger.debug("NostrTransport: preparing PM to \(recipientNpub.prefix(16))… id=\(messageID.prefix(8))…", category: .nostr)
            let wireMode = dependencies.peerInteropStore.mode(forPubkeyHex: recipientHex)
            if wireMode == .standardNIP17Plaintext {
                sendNIP17PlaintextConfirmed(
                    content: content,
                    messageID: messageID,
                    timestamp: timestamp,
                    peerID: peerID,
                    recipientHex: recipientHex,
                    senderIdentity: senderIdentity,
                    expectedGeneration: generation
                ) { accepted in
                    completion(accepted, nil)
                }
                return
            }
            let createdAt = timestamp ?? Date()
            guard let embedded = NostrEmbeddedBitChat.encodePMForNostr(
                content: content,
                messageID: messageID,
                recipientPeerID: peerID,
                senderPeerID: senderPeerID,
                timestamp: createdAt
            ) else {
                SecureLogger.error("NostrTransport: failed to embed PM packet", category: .nostr)
                completion(false, nil)
                return
            }
            sendWrappedMessageConfirmed(
                content: embedded,
                recipientHex: recipientHex,
                senderIdentity: senderIdentity,
                rumorCreatedAt: createdAt,
                expectedGeneration: generation
            ) { [weak self] accepted in
                completion(accepted, recipientNpub)
                if accepted {
                    self?.sendMultiDeviceSelfCopyIfLinked(
                        content: content,
                        messageID: messageID,
                        peerID: peerID,
                        peerRecipientHex: recipientHex,
                        senderIdentity: senderIdentity,
                        peerWireMode: wireMode ?? .bitchatLegacyV2,
                        rumorCreatedAt: createdAt,
                        expectedGeneration: generation
                    )
                }
            }
        }
    }

    func sendReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) {
        enqueueAck(.readDirect(receipt, peerID))
    }

    /// Enqueue an ack for paced sending. Captures self strongly on purpose:
    /// geohash acks ride throwaway transport instances that must stay alive
    /// until their ack leaves the queue.
    private func enqueueAck(_ ack: QueuedAck) {
        let generation = dependencies.ackPacer.fastGeneration()
        let readGeneration = dependencies.ackPacer.fastReadReceiptGeneration()
        let onPurged: (@Sendable () -> Void)?
        let onDropped: (@Sendable () -> Void)?
        switch ack {
        case .readDirect(let receipt, let peerID):
            notifyReadReceiptEnqueued(messageID: receipt.originalMessageID, peerID: peerID)
            onPurged = { [self] in
                self.notifyReadReceiptCompleted(
                    messageID: receipt.originalMessageID,
                    peerID: peerID,
                    accepted: false,
                    suppressedByPolicy: true,
                    expectedGeneration: generation
                )
            }
            onDropped = { [self] in
                self.notifyReadReceiptCompleted(
                    messageID: receipt.originalMessageID,
                    peerID: peerID,
                    accepted: false,
                    suppressedByPolicy: false,
                    expectedGeneration: generation
                )
            }
        case .readGeohash(let messageID, _, _, let threadPeerID):
            notifyReadReceiptEnqueued(messageID: messageID, peerID: threadPeerID)
            onPurged = { [self] in
                self.notifyReadReceiptCompleted(
                    messageID: messageID,
                    peerID: threadPeerID,
                    accepted: false,
                    suppressedByPolicy: true,
                    expectedGeneration: generation
                )
            }
            onDropped = { [self] in
                self.notifyReadReceiptCompleted(
                    messageID: messageID,
                    peerID: threadPeerID,
                    accepted: false,
                    suppressedByPolicy: false,
                    expectedGeneration: generation
                )
            }
        case .deliveredDirect, .deliveredGeohash:
            onPurged = nil
            onDropped = nil
        }
        dependencies.ackPacer.enqueueTracked(
            lane: ack.paceLane,
            evictable: ack.isEvictable,
            isReadReceipt: ack.isReadReceipt,
            onPurged: onPurged,
            onDropped: onDropped
        ) { token in
            self.sendAckItem(
                ack,
                generation: generation,
                readReceiptGeneration: readGeneration,
                completionToken: token
            )
        }
    }

    private func notifyReadReceiptEnqueued(messageID: String, peerID: PeerID?) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.onReadReceiptEnqueued?(messageID, peerID)
            }
        } else {
            Task { @MainActor [weak self] in
                self?.onReadReceiptEnqueued?(messageID, peerID)
            }
        }
    }

    private func notifyReadReceiptCompleted(
        messageID: String,
        peerID: PeerID?,
        accepted: Bool,
        suppressedByPolicy: Bool,
        expectedGeneration: UInt64
    ) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                guard self.dependencies.ackPacer.fastGeneration() == expectedGeneration else { return }
                self.onReadReceiptCompleted?(messageID, peerID, accepted, suppressedByPolicy)
            }
        } else {
            Task { @MainActor [self] in
                guard self.dependencies.ackPacer.fastGeneration() == expectedGeneration else { return }
                self.onReadReceiptCompleted?(messageID, peerID, accepted, suppressedByPolicy)
            }
        }
    }

    /// Returns the active Nostr sender public key (lowercased hex), used to bind
    /// queued offline favorite notifications to the identity that created them.
    @MainActor
    func currentFavoriteNotificationSenderPubkeyHex() -> String? {
        (try? dependencies.currentIdentity())?.publicKeyHex.lowercased()
    }

    func sendFavoriteNotification(to peerID: PeerID, isFavorite: Bool) {
        sendFavoriteNotification(
            to: peerID,
            isFavorite: isFavorite,
            recipientNpubOverride: nil,
            expectedSenderPubkeyHex: nil
        )
    }

    /// Sends `[FAVORITED]` or `[UNFAVORITED]` over Nostr, using
    /// `recipientNpubOverride` when a queued offline toggle flushes after the
    /// peer's favorite or route entry was removed from persistence. When
    /// `expectedSenderPubkeyHex` is provided, the send is dropped if the active
    /// Nostr identity changed before signing.
    func sendFavoriteNotification(
        to peerID: PeerID,
        isFavorite: Bool,
        recipientNpubOverride: String?,
        expectedSenderPubkeyHex: String? = nil,
        customFavoritePayload: String? = nil
    ) {
        let generation = dependencies.ackPacer.fastGeneration()
        // Snapshot the recipient npub synchronously BEFORE any caller removes
        // the favorite entry from persistence (e.g. unfavoriting a one-sided
        // favorite deletes the record on the very next line).
        let cachedNpub = cachedFavoriteNotificationNpub(for: peerID)
        let overrideNpub: String?
        if let recipientNpubOverride {
            guard let normalized = FavoritesPersistenceService.normalizeNostrNpub(recipientNpubOverride) else {
                SecureLogger.error("NostrTransport: invalid favorite notification npub override", category: .nostr)
                return
            }
            overrideNpub = normalized
        } else {
            overrideNpub = nil
        }
        let expectedSenderHex = expectedSenderPubkeyHex?.lowercased()
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard dependencies.ackPacer.fastGeneration() == generation else { return }
            guard let recipientNpub = overrideNpub ?? cachedNpub ?? resolveRecipientNpub(for: peerID),
                  let recipientHex = npubToHex(recipientNpub),
                  let senderIdentity = try? dependencies.currentIdentity() else { return }
            if let expectedSenderHex,
               senderIdentity.publicKeyHex.lowercased() != expectedSenderHex {
                SecureLogger.warning("NostrTransport: dropping favorite notification after identity change", category: .nostr)
                return
            }
            let content: String
            if isFavorite, let customFavoritePayload, !customFavoritePayload.isEmpty {
                content = customFavoritePayload
            } else {
                content = isFavorite ? "[FAVORITED]:\(senderIdentity.npub)" : "[UNFAVORITED]:\(senderIdentity.npub)"
            }
            SecureLogger.debug("NostrTransport: preparing FAVORITE(\(isFavorite)) to \(recipientNpub.prefix(16))…", category: .nostr)
            guard let embedded = NostrEmbeddedBitChat.encodePMForNostr(content: content, messageID: UUID().uuidString, recipientPeerID: peerID, senderPeerID: senderPeerID) else {
                SecureLogger.error("NostrTransport: failed to embed favorite notification", category: .nostr)
                return
            }
            sendWrappedMessage(content: embedded, recipientHex: recipientHex, senderIdentity: senderIdentity, expectedGeneration: generation)
        }
    }

    /// Sends a `[FAVORITED]` notification carrying the acceptor's signed
    /// multi-key identity bundle so a remote invite creator who has never met
    /// the acceptor over BLE can verify and store their identity.
    func sendFriendInviteAcceptance(to peerID: PeerID, payload: String) {
        let generation = dependencies.ackPacer.fastGeneration()
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard dependencies.ackPacer.fastGeneration() == generation else { return }
            guard let recipientNpub = resolveRecipientNpub(for: peerID),
                  let recipientHex = npubToHex(recipientNpub),
                  let senderIdentity = try? dependencies.currentIdentity() else { return }
            SecureLogger.debug("NostrTransport: preparing signed invite acceptance to \(recipientNpub.prefix(16))…", category: .nostr)
            guard let embedded = NostrEmbeddedBitChat.encodePMForNostr(content: payload, messageID: UUID().uuidString, recipientPeerID: peerID, senderPeerID: senderPeerID) else {
                SecureLogger.error("NostrTransport: failed to embed invite acceptance", category: .nostr)
                return
            }
            sendWrappedMessage(content: embedded, recipientHex: recipientHex, senderIdentity: senderIdentity, expectedGeneration: generation)
        }
    }

    func sendDeliveryAck(for messageID: String, to peerID: PeerID) {
        enqueueAck(.deliveredDirect(messageID: messageID, peerID: peerID))
    }

    func sendGroupInvite(_ payload: Data, to peerID: PeerID) {
        sendGroupState(type: .groupInvite, payload: payload, to: peerID)
    }

    func sendGroupInvite(_ payload: Data, toPubkeyHex recipientHex: String) {
        sendGroupState(type: .groupInvite, payload: payload, toPubkeyHex: recipientHex)
    }

    func sendGroupKeyUpdate(_ payload: Data, to peerID: PeerID) {
        sendGroupState(type: .groupKeyUpdate, payload: payload, to: peerID)
    }

    func sendGroupKeyUpdate(_ payload: Data, toPubkeyHex recipientHex: String) {
        sendGroupState(type: .groupKeyUpdate, payload: payload, toPubkeyHex: recipientHex)
    }

    func sendGroupMessage(_ payload: Data, to peerID: PeerID) {
        let generation = dependencies.ackPacer.fastGeneration()
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard dependencies.ackPacer.fastGeneration() == generation else { return }
            guard let recipientNpub = resolveRecipientNpub(for: peerID),
                  let recipientHex = npubToHex(recipientNpub) else { return }
            sendGroupMessage(payload, toPubkeyHex: recipientHex, recipientPeerID: peerID, generation: generation)
        }
    }

    /// Sends an already-sealed group message envelope directly to a roster
    /// member's creator-distributed Nostr x-only public key (hex), enabling
    /// group members to reach each other over Nostr without having added each
    /// other as 1:1 favorites.
    func sendGroupMessage(_ payload: Data, toPubkeyHex recipientHex: String) {
        let generation = dependencies.ackPacer.fastGeneration()
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard dependencies.ackPacer.fastGeneration() == generation else { return }
            let normalized = recipientHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard normalized.count == 64, Data(hexString: normalized)?.count == 32 else { return }
            sendGroupMessage(payload, toPubkeyHex: normalized, recipientPeerID: PeerID(nostr_: normalized), generation: generation)
        }
    }

    /// Sends an already-sealed group message envelope to `recipientHex` over
    /// currently connected default DM relays and invokes `completion(true)`
    /// only after at least one relay explicitly accepts the gift wrap via
    /// NIP-01 `OK`. Used by `ChatGroupCoordinator`'s durable group outbox so
    /// offline/disconnected sends stay queued until confirmed.
    func sendGroupPacketConfirmed(
        _ payload: Data,
        toPubkeyHex recipientHex: String,
        stateKind: GroupStore.PendingKeyDelivery.Kind? = nil,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        let generation = dependencies.ackPacer.fastGeneration()
        Task { @MainActor [weak self] in
            guard let self else {
                completion(false)
                return
            }
            guard dependencies.ackPacer.fastGeneration() == generation else {
                completion(false)
                return
            }
            let normalized = recipientHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard normalized.count == 64,
                  Data(hexString: normalized)?.count == 32,
                  let senderIdentity = try? dependencies.currentIdentity() else {
                completion(false)
                return
            }
            let recipientPeerID = PeerID(nostr_: normalized)
            let encoded: String?
            if let stateKind {
                encoded = NostrEmbeddedBitChat.encodeGroupStateForNostr(
                    type: stateKind == .invite ? .groupInvite : .groupKeyUpdate,
                    payload: payload,
                    recipientPeerID: recipientPeerID,
                    senderPeerID: senderPeerID
                )
            } else {
                encoded = NostrEmbeddedBitChat.encodeGroupMessageForNostr(
                    payload: payload,
                    recipientPeerID: recipientPeerID,
                    senderPeerID: senderPeerID
                )
            }
            guard let embedded = encoded else {
                SecureLogger.error("NostrTransport: failed to embed confirmed group packet", category: .nostr)
                completion(false)
                return
            }
            sendWrappedMessageConfirmed(
                content: embedded,
                recipientHex: normalized,
                senderIdentity: senderIdentity,
                expectedGeneration: generation,
                completion: completion
            )
        }
    }

    @MainActor
    private func sendGroupMessage(
        _ payload: Data,
        toPubkeyHex recipientHex: String,
        recipientPeerID: PeerID,
        generation: UInt64
    ) {
        guard let senderIdentity = try? dependencies.currentIdentity() else { return }
        guard let embedded = NostrEmbeddedBitChat.encodeGroupMessageForNostr(
            payload: payload,
            recipientPeerID: recipientPeerID,
            senderPeerID: senderPeerID
        ) else {
            SecureLogger.error("NostrTransport: failed to embed group message packet", category: .nostr)
            return
        }
        sendWrappedMessage(
            content: embedded,
            recipientHex: recipientHex,
            senderIdentity: senderIdentity,
            expectedGeneration: generation
        )
    }

    private func sendGroupState(type: NoisePayloadType, payload: Data, to peerID: PeerID) {
        let generation = dependencies.ackPacer.fastGeneration()
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard dependencies.ackPacer.fastGeneration() == generation else { return }
            guard let recipientNpub = resolveRecipientNpub(for: peerID),
                  let recipientHex = npubToHex(recipientNpub) else { return }
            sendGroupState(type: type, payload: payload, toPubkeyHex: recipientHex, recipientPeerID: peerID, generation: generation)
        }
    }

    private func sendGroupState(type: NoisePayloadType, payload: Data, toPubkeyHex recipientHex: String) {
        let generation = dependencies.ackPacer.fastGeneration()
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard dependencies.ackPacer.fastGeneration() == generation else { return }
            let normalized = recipientHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard normalized.count == 64, Data(hexString: normalized)?.count == 32 else { return }
            sendGroupState(
                type: type,
                payload: payload,
                toPubkeyHex: normalized,
                recipientPeerID: PeerID(nostr_: normalized),
                generation: generation
            )
        }
    }

    @MainActor
    private func sendGroupState(
        type: NoisePayloadType,
        payload: Data,
        toPubkeyHex recipientHex: String,
        recipientPeerID: PeerID,
        generation: UInt64
    ) {
        guard let senderIdentity = try? dependencies.currentIdentity() else { return }
        guard let embedded = NostrEmbeddedBitChat.encodeGroupStateForNostr(
            type: type,
            payload: payload,
            recipientPeerID: recipientPeerID,
            senderPeerID: senderPeerID
        ) else {
            SecureLogger.error("NostrTransport: failed to embed group state packet", category: .nostr)
            return
        }
        sendWrappedMessage(
            content: embedded,
            recipientHex: recipientHex,
            senderIdentity: senderIdentity,
            expectedGeneration: generation
        )
    }
}

// MARK: - Geohash Helpers

extension NostrTransport {

    // MARK: Geohash ACK helpers
    func sendDeliveryAckGeohash(for messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity) {
        enqueueAck(.deliveredGeohash(messageID: messageID, recipientHex: recipientHex, identity: identity))
    }

    func sendReadReceiptGeohash(
        _ messageID: String,
        toRecipientHex recipientHex: String,
        from identity: NostrIdentity,
        threadPeerID: PeerID? = nil
    ) {
        enqueueAck(.readGeohash(messageID: messageID, recipientHex: recipientHex, identity: identity, threadPeerID: threadPeerID))
    }

    // MARK: Geohash DMs (per-geohash identity)
    @MainActor
    private func geohashIsolationContext(for identity: NostrIdentity) -> TorURLSession.IsolationContext {
        if let geohash = dependencies.geohashForIdentity(identity), !geohash.isEmpty {
            return .nostrGeo(geohash)
        }
        let pubkeyHex = identity.publicKeyHex.lowercased()
        if !pubkeyHex.isEmpty,
           let currentIdentity = try? dependencies.currentIdentity(),
           pubkeyHex == currentIdentity.publicKeyHex.lowercased() {
            return .nostrDM
        }
        return .nostrGeo("dm-\(pubkeyHex.prefix(12))")
    }

    func sendPrivateMessageGeohash(content: String, toRecipientHex recipientHex: String, from identity: NostrIdentity, messageID: String) {
        let generation = dependencies.ackPacer.fastGeneration()
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard dependencies.ackPacer.fastGeneration() == generation else { return }
            guard !recipientHex.isEmpty else { return }
            SecureLogger.debug("GeoDM: send PM mid=\(messageID.prefix(8))…", category: .nostr)
            guard let embedded = NostrEmbeddedBitChat.encodePMForNostrNoRecipient(content: content, messageID: messageID) else {
                SecureLogger.error("NostrTransport: failed to embed geohash PM packet", category: .nostr)
                return
            }
            let context = geohashIsolationContext(for: identity)
            sendWrappedMessage(
                content: embedded,
                recipientHex: recipientHex,
                senderIdentity: identity,
                registerPending: true,
                isolationContext: context,
                expectedGeneration: generation
            )
        }
    }

    /// Sends a geohash DM over currently connected default DM relays and
    /// invokes `completion(true)` only after at least one relay confirms `OK`.
    func sendPrivateMessageGeohashConfirmed(
        content: String,
        toRecipientHex recipientHex: String,
        from identity: NostrIdentity,
        messageID: String,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        let generation = dependencies.ackPacer.fastGeneration()
        Task { @MainActor [weak self] in
            guard let self,
                  self.dependencies.ackPacer.fastGeneration() == generation,
                  !recipientHex.isEmpty else {
                completion(false)
                return
            }
            SecureLogger.debug("GeoDM: send confirmed PM mid=\(messageID.prefix(8))…", category: .nostr)
            guard let embedded = NostrEmbeddedBitChat.encodePMForNostrNoRecipient(content: content, messageID: messageID) else {
                SecureLogger.error("NostrTransport: failed to embed geohash PM packet", category: .nostr)
                completion(false)
                return
            }
            let context = self.geohashIsolationContext(for: identity)
            self.sendWrappedMessageConfirmed(
                content: embedded,
                recipientHex: recipientHex,
                senderIdentity: identity,
                registerPending: true,
                isolationContext: context,
                expectedGeneration: generation,
                completion: completion
            )
        }
    }
}

// MARK: - Private Helpers

extension NostrTransport {
    /// Converts npub bech32 string (or 64-char hex) to hex pubkey
    @MainActor
    private func npubToHex(_ npub: String) -> String? {
        if let hex = FavoritesPersistenceService.nostrPubkeyHex(from: npub) {
            return hex
        }
        SecureLogger.error("NostrTransport: failed to decode npub -> hex", category: .nostr)
        return nil
    }

    /// Creates and sends a gift-wrapped private message event.
    /// The NIP-17 wrap (2× ECDH + ChaCha20 + 2× Schnorr) runs off the main actor
    /// while fencing delivery against panic-wipe generation bumps.
    @MainActor
    private func sendWrappedMessage(
        content: String,
        recipientHex: String,
        senderIdentity: NostrIdentity,
        rumorCreatedAt: Date = Date(),
        registerPending: Bool = false,
        isolationContext: TorURLSession.IsolationContext = .nostrDM,
        expectedGeneration: UInt64? = nil,
        expectedReadReceiptGeneration: UInt64? = nil,
        confirmedCompletion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        let generation = expectedGeneration ?? dependencies.ackPacer.fastGeneration()
        let keyCacheGeneration = NostrProtocol.currentSharedKeyCacheGeneration()
        let dependencies = self.dependencies
        let wrapToken = dependencies.ackPacer.trackAsyncDispatch()
        Task.detached(priority: .userInitiated) {
            guard let event = try? NostrProtocol.createPrivateMessage(
                content: content,
                recipientPubkey: recipientHex,
                senderIdentity: senderIdentity,
                peerWireMode: dependencies.peerInteropStore.mode(forPubkeyHex: recipientHex),
                rumorCreatedAt: rumorCreatedAt,
                sharedKeyCacheGeneration: keyCacheGeneration
            ) else {
                SecureLogger.error("NostrTransport: failed to build \(confirmedCompletion != nil ? "confirmed " : "")Nostr event", category: .nostr)
                if let confirmedCompletion {
                    await MainActor.run { confirmedCompletion(false) }
                }
                wrapToken.complete()
                return
            }
            await MainActor.run {
                guard dependencies.ackPacer.fastGeneration() == generation else {
                    confirmedCompletion?(false)
                    wrapToken.complete()
                    return
                }
                if let expectedReadReceiptGeneration {
                    guard dependencies.ackPacer.fastReadReceiptGeneration() == expectedReadReceiptGeneration,
                          dependencies.readReceiptsAllowed() else {
                        confirmedCompletion?(false)
                        wrapToken.complete()
                        return
                    }
                }
                if registerPending {
                    dependencies.registerPendingGiftWrap(event.id)
                }
                if let confirmedCompletion {
                    dependencies.dispatchEventImmediately(event, isolationContext: isolationContext) { accepted in
                        confirmedCompletion(accepted)
                        wrapToken.complete()
                    }
                } else {
                    dependencies.dispatchEvent(event, isolationContext: isolationContext) {
                        wrapToken.complete()
                    }
                }
            }
        }
    }

    /// Sends a standard NIP-17 / NIP-44 v2 plaintext DM to an interoperable
    /// Nostr client (Damus, Amethyst, Primal, etc.) and also dispatches a
    /// NIP-17 self-copy when multi-device sync is permitted for the chat.
    @MainActor
    private func sendNIP17PlaintextConfirmed(
        content: String,
        messageID: String,
        timestamp: Date?,
        peerID: PeerID,
        recipientHex: String,
        senderIdentity: NostrIdentity,
        expectedGeneration: UInt64,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        let rumorKey = "\(senderIdentity.publicKeyHex):\(recipientHex.lowercased()):\(messageID)"
        let rumorCreatedAt = timestamp ?? resolveNIP17RumorCreatedAt(for: rumorKey, expectedGeneration: expectedGeneration)

        let dependencies = self.dependencies
        let keyCacheGeneration = NostrProtocol.currentSharedKeyCacheGeneration()
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let event = try? NostrProtocol.createNIP17PrivateMessage(
                content: content,
                recipientPubkey: recipientHex,
                senderIdentity: senderIdentity,
                extraRumorTags: [["bitchat-mid", messageID]],
                rumorCreatedAt: rumorCreatedAt,
                sharedKeyCacheGeneration: keyCacheGeneration
            ) else {
                await MainActor.run { completion(false) }
                return
            }
            await MainActor.run { [weak self] in
                guard dependencies.ackPacer.fastGeneration() == expectedGeneration else {
                    completion(false)
                    return
                }
                dependencies.registerPendingGiftWrap(event.id)
                dependencies.dispatchEventImmediately(event, isolationContext: .nostrDM) { [weak self] accepted in
                    if accepted {
                        self?.clearNIP17RumorCreatedAt(for: rumorKey)
                    }
                    completion(accepted)
                    if accepted {
                        self?.sendMultiDeviceSelfCopyIfLinked(
                            content: content,
                            messageID: messageID,
                            peerID: peerID,
                            peerRecipientHex: recipientHex,
                            senderIdentity: senderIdentity,
                            peerWireMode: .standardNIP17Plaintext,
                            rumorCreatedAt: rumorCreatedAt,
                            expectedGeneration: expectedGeneration
                        )
                    }
                }
            }
        }
    }

    @MainActor
    private func sendMultiDeviceSelfCopyIfLinked(
        content: String,
        messageID: String,
        peerID: PeerID,
        peerRecipientHex: String,
        senderIdentity: NostrIdentity,
        peerWireMode: NostrPeerWireMode,
        rumorCreatedAt: Date,
        expectedGeneration: UInt64
    ) {
        guard shouldPublishMultiDeviceSelfCopies?(peerID) == true else { return }
        let dependencies = self.dependencies
        let keyCacheGeneration = NostrProtocol.currentSharedKeyCacheGeneration()
        Task.detached(priority: .utility) { [weak self] in
            guard let selfCopy = try? NostrProtocol.createNIP17SelfCopy(
                content: content,
                peerRecipientPubkey: peerRecipientHex,
                senderIdentity: senderIdentity,
                originalMessageID: messageID,
                peerWireMode: peerWireMode,
                rumorCreatedAt: rumorCreatedAt,
                sharedKeyCacheGeneration: keyCacheGeneration
            ) else { return }
            await MainActor.run { [weak self] in
                // Re-check policy after off-main sealing in case privacy mode or
                // disappearing timer tightened while the gift wrap was built.
                guard let self,
                      dependencies.ackPacer.fastGeneration() == expectedGeneration,
                      self.shouldPublishMultiDeviceSelfCopies?(peerID) == true else { return }
                dependencies.registerPendingGiftWrap(selfCopy.id)
                dependencies.dispatchEvent(selfCopy, isolationContext: .nostrDM)
            }
        }
    }

    @MainActor
    private func sendWrappedMessageConfirmed(
        content: String,
        recipientHex: String,
        senderIdentity: NostrIdentity,
        rumorCreatedAt: Date = Date(),
        registerPending: Bool = false,
        isolationContext: TorURLSession.IsolationContext = .nostrDM,
        expectedGeneration: UInt64,
        expectedReadReceiptGeneration: UInt64? = nil,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        sendWrappedMessage(
            content: content,
            recipientHex: recipientHex,
            senderIdentity: senderIdentity,
            rumorCreatedAt: rumorCreatedAt,
            registerPending: registerPending,
            isolationContext: isolationContext,
            expectedGeneration: expectedGeneration,
            expectedReadReceiptGeneration: expectedReadReceiptGeneration,
            confirmedCompletion: completion
        )
    }


    /// Sends a single ack item (invoked by the pacer, one per interval)
    private func sendAckItem(
        _ item: QueuedAck,
        generation: UInt64,
        readReceiptGeneration: UInt64,
        completionToken: AckPacer.DispatchCompletionToken? = nil
    ) {
        Task { @MainActor [self] in
            defer { completionToken?.complete() }
            // Reject ACKs that were already handed off to MainActor before a
            // panic wipe so they cannot sign or publish with pre-panic keys.
            guard dependencies.ackPacer.fastGeneration() == generation else { return }
            switch item {
            case .readDirect(let receipt, let peerID):
                guard dependencies.ackPacer.fastReadReceiptGeneration() == readReceiptGeneration,
                      dependencies.readReceiptsAllowed() else {
                    onReadReceiptCompleted?(receipt.originalMessageID, peerID, false, true)
                    return
                }
                guard let recipientNpub = resolveRecipientNpub(for: peerID),
                      let recipientHex = npubToHex(recipientNpub) else {
                    onReadReceiptCompleted?(receipt.originalMessageID, peerID, false, false)
                    return
                }
                if dependencies.peerInteropStore.mode(forPubkeyHex: recipientHex)?.expectsPlaintextRumor == true {
                    onReadReceiptCompleted?(receipt.originalMessageID, peerID, false, true)
                    return
                }
                guard let senderIdentity = try? dependencies.currentIdentity() else {
                    onReadReceiptCompleted?(receipt.originalMessageID, peerID, false, false)
                    return
                }
                SecureLogger.debug("NostrTransport: preparing READ ack id=\(receipt.originalMessageID.prefix(8))…", category: .nostr)
                guard let ack = NostrEmbeddedBitChat.encodeAckForNostr(type: .readReceipt, messageID: receipt.originalMessageID, recipientPeerID: peerID, senderPeerID: senderPeerID) else {
                    SecureLogger.error("NostrTransport: failed to embed READ ack", category: .nostr)
                    onReadReceiptCompleted?(receipt.originalMessageID, peerID, false, false)
                    return
                }
                sendWrappedMessageConfirmed(
                    content: ack,
                    recipientHex: recipientHex,
                    senderIdentity: senderIdentity,
                    registerPending: true,
                    isolationContext: .nostrDM,
                    expectedGeneration: generation,
                    expectedReadReceiptGeneration: readReceiptGeneration
                ) { [weak self = self] accepted in
                    guard let self, self.dependencies.ackPacer.fastGeneration() == generation else { return }
                    let suppressed = !accepted && (
                        self.dependencies.ackPacer.fastReadReceiptGeneration() != readReceiptGeneration
                            || !self.dependencies.readReceiptsAllowed()
                    )
                    self.onReadReceiptCompleted?(receipt.originalMessageID, peerID, accepted, suppressed)
                }

            case .deliveredDirect(let messageID, let peerID):
                guard let recipientNpub = resolveRecipientNpub(for: peerID),
                      let recipientHex = npubToHex(recipientNpub) else {
                    onDeliveryAckSendFailed?(.direct(messageID: messageID, peerID: peerID))
                    return
                }
                if dependencies.peerInteropStore.mode(forPubkeyHex: recipientHex)?.expectsPlaintextRumor == true {
                    return
                }
                guard let senderIdentity = try? dependencies.currentIdentity() else {
                    onDeliveryAckSendFailed?(.direct(messageID: messageID, peerID: peerID))
                    return
                }
                SecureLogger.debug("NostrTransport: preparing DELIVERED ack id=\(messageID.prefix(8))…", category: .nostr)
                guard let ack = NostrEmbeddedBitChat.encodeAckForNostr(type: .delivered, messageID: messageID, recipientPeerID: peerID, senderPeerID: senderPeerID) else {
                    SecureLogger.error("NostrTransport: failed to embed DELIVERED ack", category: .nostr)
                    onDeliveryAckSendFailed?(.direct(messageID: messageID, peerID: peerID))
                    return
                }
                sendWrappedMessageConfirmed(
                    content: ack,
                    recipientHex: recipientHex,
                    senderIdentity: senderIdentity,
                    registerPending: true,
                    isolationContext: .nostrDM,
                    expectedGeneration: generation
                ) { [weak self = self] accepted in
                    guard !accepted, let self, self.dependencies.ackPacer.fastGeneration() == generation else { return }
                    self.onDeliveryAckSendFailed?(.direct(messageID: messageID, peerID: peerID))
                }

            case .deliveredGeohash(let messageID, let recipientHex, let identity):
                SecureLogger.debug("GeoDM: send DELIVERED mid=\(messageID.prefix(8))…", category: .nostr)
                guard let embedded = NostrEmbeddedBitChat.encodeAckForNostrNoRecipient(type: .delivered, messageID: messageID) else {
                    onDeliveryAckSendFailed?(.geohash(messageID: messageID, recipientHex: recipientHex, identity: identity))
                    return
                }
                let context = geohashIsolationContext(for: identity)
                sendWrappedMessageConfirmed(
                    content: embedded,
                    recipientHex: recipientHex,
                    senderIdentity: identity,
                    registerPending: true,
                    isolationContext: context,
                    expectedGeneration: generation
                ) { [weak self = self] accepted in
                    guard !accepted, let self, self.dependencies.ackPacer.fastGeneration() == generation else { return }
                    self.onDeliveryAckSendFailed?(.geohash(messageID: messageID, recipientHex: recipientHex, identity: identity))
                }

            case .readGeohash(let messageID, let recipientHex, let identity, let threadPeerID):
                guard dependencies.ackPacer.fastReadReceiptGeneration() == readReceiptGeneration,
                      dependencies.readReceiptsAllowed() else {
                    onReadReceiptCompleted?(messageID, threadPeerID, false, true)
                    return
                }
                SecureLogger.debug("GeoDM: send READ mid=\(messageID.prefix(8))…", category: .nostr)
                guard let embedded = NostrEmbeddedBitChat.encodeAckForNostrNoRecipient(type: .readReceipt, messageID: messageID) else {
                    onReadReceiptCompleted?(messageID, threadPeerID, false, false)
                    return
                }
                let context = geohashIsolationContext(for: identity)
                sendWrappedMessageConfirmed(
                    content: embedded,
                    recipientHex: recipientHex,
                    senderIdentity: identity,
                    registerPending: true,
                    isolationContext: context,
                    expectedGeneration: generation,
                    expectedReadReceiptGeneration: readReceiptGeneration
                ) { [weak self = self] accepted in
                    guard let self, self.dependencies.ackPacer.fastGeneration() == generation else { return }
                    let suppressed = !accepted && (
                        self.dependencies.ackPacer.fastReadReceiptGeneration() != readReceiptGeneration
                            || !self.dependencies.readReceiptsAllowed()
                    )
                    self.onReadReceiptCompleted?(messageID, threadPeerID, accepted, suppressed)
                }
            }
        }
    }

    @MainActor
    func resolveRecipientNpub(for peerID: PeerID) -> String? {
        let favorite = peerID.noiseKey.flatMap(dependencies.favoriteStatusForNoiseKey)
            ?? (peerID.prefix == .empty && peerID.isShort ? dependencies.favoriteStatusForPeerID(peerID) : nil)
        let favoriteNpub = FavoritesPersistenceService.normalizeNostrNpub(favorite?.peerNostrPublicKey)
        if favorite?.isMutual == true, let favoriteNpub { return favoriteNpub }
        let short = peerID.toShort()
        let additionalNpub = queue.sync {
            additionalReachableNpubs[peerID] ?? additionalReachableNpubs[short]
        }
        // A one-sided favorite can receive relationship controls, but it
        // cannot redirect an authorized DM away from its signed route.
        return additionalNpub ?? favoriteNpub
    }
}
