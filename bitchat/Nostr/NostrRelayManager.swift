import BitLogger
import Foundation
import Combine
import os

/// Manages WebSocket connections to Nostr relays
@MainActor
final class NostrRelayManager: ObservableObject {
    static let shared = NostrRelayManager()
    // Track gift-wraps (kind 1059) we initiated so we can log OK acks at info.
    // Bounded FIFO so relays that never ack cannot grow this set unboundedly
    // across long sessions.
    private static let maxPendingGiftWrapIDs = 512
    private(set) static var pendingGiftWrapIDs = Set<String>()
    private(set) static var pendingGiftWrapOrder: [String] = []
    static func registerPendingGiftWrap(id: String) {
        guard pendingGiftWrapIDs.insert(id).inserted else { return }
        pendingGiftWrapOrder.append(id)
        while pendingGiftWrapOrder.count > maxPendingGiftWrapIDs {
            let oldest = pendingGiftWrapOrder.removeFirst()
            pendingGiftWrapIDs.remove(oldest)
        }
    }
    private static func removePendingGiftWrap(id: String) -> Bool {
        let removed = pendingGiftWrapIDs.remove(id) != nil
        if removed {
            if pendingGiftWrapIDs.isEmpty {
                pendingGiftWrapOrder.removeAll(keepingCapacity: false)
            } else if let idx = pendingGiftWrapOrder.firstIndex(of: id) {
                pendingGiftWrapOrder.remove(at: idx)
            }
        }
        return removed
    }
    private static func clearPendingGiftWraps() {
        pendingGiftWrapIDs.removeAll()
        pendingGiftWrapOrder.removeAll()
    }
    
    struct Relay: Identifiable {
        let id = UUID()
        let url: String
        var isConnected: Bool = false
        var lastError: Error?
        var messagesSent: Int = 0
        var messagesReceived: Int = 0
        var reconnectAttempts: Int = 0
        var lastDisconnectedAt: Date?
        var nextReconnectTime: Date?
    }
    
    // Built-in relays carry private-message envelopes, so avoid relays known to
    // reject the kinds they use.
    nonisolated private static let builtInRelays = [
        "wss://relay.damus.io",
        "wss://nos.lol",
        "wss://relay.primal.net",
        "wss://offchain.pub"
        // For local testing, you can add: "ws://localhost:8080"
    ]
    /// Exposed so the relay settings UI can reject re-adding a built-in.
    /// `nonisolated` because it is an immutable constant with no actor state.
    nonisolated static let builtInRelayURLs = Set(
        builtInRelays.compactMap { NostrRelayURL.normalized($0) }
    )

    /// The relays private messages target: the built-in set plus any added by
    /// hand. Four hardcoded hostnames are four names for a censor to block, so
    /// the added ones are what keeps this reachable without a new build.
    ///
    /// Cached rather than computed per access: `allowedRelayList` consults the
    /// set once per candidate URL, and recomputing would mean a `UserDefaults`
    /// read and a fresh normalize-and-dedupe pass inside that loop. Refreshed
    /// from `reloadDefaultRelays()` on construction and whenever the relay
    /// settings change.
    private var defaultRelays: [String] = []
    private var defaultRelaySet: Set<String> = []

    private func reloadDefaultRelays() {
        var seen = Set<String>()
        defaultRelays = (Self.builtInRelays + dependencies.customRelays())
            .compactMap { NostrRelayURL.normalized($0) }
            .filter { seen.insert($0).inserted }
        defaultRelaySet = Set(defaultRelays)
    }

    // Kept non-@Published: no UI observes `$relays`, and mutating per-relay
    // packet counters (`messagesReceived`/`messagesSent`) on every frame
    // previously triggered `objectWillChange` storms on the main actor.
    // `relayIndexByURL` keeps per-URL lookups O(1); `relays` merges the
    // off-main `messagesReceived` counters on read.
    private var relayStates: [Relay] = []
    private var relayIndexByURL: [String: Int] = [:]
    var relays: [Relay] {
        let receivedCounts = inboundRouter.receivedCountsSnapshot()
        guard !receivedCounts.isEmpty else { return relayStates }
        return relayStates.map { relay in
            guard let count = receivedCounts[relay.url], count != relay.messagesReceived else {
                return relay
            }
            var copy = relay
            copy.messagesReceived = count
            return copy
        }
    }

    private func appendRelayIfMissing(_ url: String) {
        guard relayIndexByURL[url] == nil else { return }
        relayIndexByURL[url] = relayStates.count
        relayStates.append(Relay(url: url))
    }

    private func removeRelays(in urls: Set<String>) {
        guard !urls.isEmpty else { return }
        relayStates.removeAll { urls.contains($0.url) }
        relayIndexByURL.removeAll(keepingCapacity: true)
        for (idx, relay) in relayStates.enumerated() {
            relayIndexByURL[relay.url] = idx
        }
        inboundRouter.dropRelayReceivedCounts(for: urls)
    }
    @Published private(set) var isConnected = false
    /// Whether a relay that carries private messages is connected. DMs
    /// target the default (gift-wrap-capable) relay set, so a connected
    /// geohash/custom relay alone must not count — sends would still queue.
    @Published private(set) var isDMRelayConnected = false
    
    private let dependencies: NostrRelayManagerDependencies
    private var allowDefaultRelays: Bool = false
    private var hasMutualFavorites: Bool = false
    private var hasLocationPermission: Bool = false
    private var hasNostrGroups: Bool = false
    private var connections: [String: NostrRelayConnectionProtocol] = [:]
    private var subscriptions: [String: Set<String>] = [:] // relay URL -> active subscription IDs
    // Not-yet-flushed REQs per relay, bounded by a per-relay cap (oldest by
    // insertion order evicted) and an age sweep on connect attempts. Dicts are
    // unordered, so each entry carries an insertion sequence and queue time.
    private struct PendingSubscription {
        let messageString: String // encoded REQ JSON
        let queuedAt: Date
        let sequence: UInt64
    }
    private var pendingSubscriptions: [String: [String: PendingSubscription]] = [:] // relay URL -> (subscription id -> pending REQ)
    private var pendingSubscriptionSequence: UInt64 = 0
    private var messageHandlers: [String: (NostrEvent) -> Void] = [:]
    private var inboundEventLogCount = 0
    // Coalesce duplicate subscribe requests for the same id within a short window.
    private let subscribeCoalesceInterval: TimeInterval = 1.0
    private var subscribeCoalesce: [String: Date] = [:]
    private var pendingTorConnectionURLs = Set<String>()
    private var awaitingTorForConnections = false
    private var torReadyWaitAttempts = 0
    private var cancellables = Set<AnyCancellable>()

    private struct SubscriptionRequestState: Equatable {
        let messageString: String
        var relayURLs: Set<String>
        let usesDefaultRelays: Bool
    }
    private var subscriptionRequestState: [String: SubscriptionRequestState] = [:]

    // Track EOSE per subscription to signal when initial stored events are
    // done. Completion is scoped to relays the REQ actually reached: targets
    // still mid-connect must not hold the callback hostage until the fallback
    // timer (a dead relay of five used to pin "loading" for the full 10s).
    private var eoseTrackers: [String: NostrRelayEOSETracker] = [:]
    private var eoseTrackerEpoch = 0
    private struct ParkedEOSECallback {
        let epoch: Int
        let callback: () -> Void
    }
    private var pendingEOSECallbacks: [String: ParkedEOSECallback] = [:]
    
    // Message queue for reliability
    // Pending sends held only for relays that are not yet connected.
    private struct PendingSend {
        var event: NostrEvent
        var pendingRelays: Set<String>
        var encodedMessage: String? = nil
        var requiresLocationAuthorization: Bool
    }
    private var messageQueue: [PendingSend] = []
    /// Non-queued sends whose callers require relay durability. A WebSocket
    /// write only proves bytes left this process; NIP-01 `OK` is the relay's
    /// accept/reject acknowledgment.
    private struct ConfirmedSendState {
        let token: UUID
        var awaitingRelays: Set<String>
        let completion: (Bool) -> Void
    }
    private var confirmedSends: [String: ConfirmedSendState] = [:]
    // Total pending sends dropped at the queue cap; drives the sampled
    // overflow warning (first + every Nth drop).
    private var pendingSendDropCount = 0
    private let encoder = JSONEncoder()
    private var shouldUseTor: Bool { dependencies.userTorEnabled() }
    
    // Exponential backoff & failure classification policy
    private let backoffPolicy: NostrRelayBackoffPolicy = .default
    private var maxReconnectAttempts: Int { backoffPolicy.maxReconnectAttempts }
    
    // Bump generation to invalidate scheduled reconnects when we reset/disconnect
    private var connectionGeneration: Int = 0
    /// Per-relay cancellation tokens for scheduled idle teardowns of non-default relays.
    private var idleTeardownTokens: [String: UUID] = [:]
    /// Per-relay keepalive ping tasks so silently dead Tor circuits / half-open
    /// mobile TCP sockets are detected without polluting `dependencies.scheduleAfter`.
    private var keepaliveTasks: [String: Task<Void, Never>] = [:]
    /// Per-relay tokens invalidating in-flight keepalive ping callbacks when cancelled.
    private var keepaliveTokens: [String: UUID] = [:]

    // Per-relay off-main inbound pipeline: raw socket frames are parsed and
    // Schnorr-verified in arrival order OFF the main actor (this is the single
    // signature verification for the whole inbound path — downstream handlers
    // receive only verified events), then hop back to the main actor for dedup
    // recording and handler dispatch.
    //
    // Each relay connection owns its OWN AsyncStream + consumer task, so N
    // relays verify in parallel while every relay's frames stay in arrival
    // order (a single subscription's events for a relay all arrive on that
    // relay's socket, so per-relay ordering preserves per-subscription
    // ordering). A burst of EVENT frames from one busy/malicious relay only
    // blocks that relay's own verification backlog — DMs, OKs, EOSEs, and
    // events from every other relay keep flowing on their own pipelines.
    //
    // Each stream is bounded (`.bufferingNewest`) so a relay flooding faster
    // than its verification drains sheds its own oldest frames instead of
    // growing memory without bound; it can never starve other relays.
    //
    // Continuations live in a lock-guarded, `Sendable` router (see
    // `InboundFrameRouter` at file scope) so the raw socket receive callback
    // (which is NOT main-actor isolated) can route a frame to the right relay
    // stream without a per-frame main hop, while the main actor owns pipeline
    // creation/teardown. The expensive work (Schnorr verify) is what runs
    // off-main; the yield stays cheap.
    private let inboundRouter = InboundFrameRouter()

    convenience init() {
        self.init(dependencies: .live())
    }

    internal init(dependencies: NostrRelayManagerDependencies) {
        self.dependencies = dependencies
        hasMutualFavorites = dependencies.hasMutualFavorites()
        hasLocationPermission = dependencies.hasLocationPermission()
        hasNostrGroups = dependencies.hasNostrGroups()
        reloadDefaultRelays()
        applyDefaultRelayPolicy(force: true)
        // Deterministic JSON shape for outbound requests
        self.encoder.outputFormatting = .sortedKeys
        dependencies.mutualFavoritesPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] favorites in
                guard let self = self else { return }
                self.hasMutualFavorites = !favorites.isEmpty
                self.applyDefaultRelayPolicy()
            }
            .store(in: &cancellables)
        dependencies.locationPermissionPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self = self else { return }
                let authorized = (state == .authorized)
                if !authorized {
                    self.messageQueue.removeAll { $0.requiresLocationAuthorization }
                }
                if authorized == self.hasLocationPermission { return }
                self.hasLocationPermission = authorized
                self.applyDefaultRelayPolicy()
            }
            .store(in: &cancellables)
        dependencies.selectedChannelPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.applyDefaultRelayPolicy()
            }
            .store(in: &cancellables)
        dependencies.hasNostrGroupsPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hasGroups in
                guard let self = self else { return }
                if hasGroups == self.hasNostrGroups { return }
                self.hasNostrGroups = hasGroups
                self.applyDefaultRelayPolicy()
            }
            .store(in: &cancellables)
        // Adding or removing a relay by hand changes the target set, so
        // reconcile connections now rather than at the next send.
        dependencies.notificationCenter
            .publisher(for: NostrRelaySettings.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                // Reconcile against the previous set: a removed relay is no
                // longer in `defaultRelays`, so nothing downstream would ever
                // close its socket or drop its queued sends.
                let previous = self.defaultRelaySet
                self.reloadDefaultRelays()
                let removed = previous.subtracting(self.defaultRelaySet)
                let added = self.defaultRelaySet.subtracting(previous)
                self.dropRelays(removed)
                self.attachAddedDefaultRelaysToSubscriptions(added)
                self.applyDefaultRelayPolicy(force: true)
            }
            .store(in: &cancellables)
        // Recover if Tor later finishes bootstrapping after earlier readiness
        // wait attempts were exhausted (e.g. network recovered in foreground).
        dependencies.notificationCenter
            .publisher(for: .TorDidBecomeReady)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self,
                      self.shouldUseTor,
                      self.dependencies.activationAllowed() else { return }
                self.torReadyWaitAttempts = 0
                self.promoteAllPendingEOSECallbacks()
                let pending = Array(self.pendingTorConnectionURLs)
                self.pendingTorConnectionURLs.removeAll()
                self.awaitingTorForConnections = false
                if !pending.isEmpty {
                    self.connectToRelays(pending, shouldLog: true)
                } else if !self.isConnected {
                    self.resetForNetworkRecovery()
                }
            }
            .store(in: &cancellables)
    }

    deinit {
        inboundRouter.finishAll()
    }

    /// Ensure a serial off-main consumer pipeline exists for a relay. Called on
    /// the main actor when a socket is (re)armed for receiving. Idempotent.
    ///
    /// Ordering within the relay is deliberate and security/performance-critical:
    /// 1. `inboundRouter.precheckInboundEvent` (off-main leaf lock): per-relay
    ///    receive accounting plus a cheap duplicate LOOKUP — duplicate fan-in
    ///    from multiple relays is dropped off-main with ZERO main-actor hops
    ///    and never pays for Schnorr verification.
    /// 2. `verifySignatureCoalesced` runs off the main actor — the ONLY
    ///    signature verification on the inbound path (JSON re-serialization +
    ///    SHA-256 + secp256k1 Schnorr per event).
    /// 3. `inboundRouter.recordVerifiedInboundEvent` (off-main leaf lock):
    ///    authoritative check-and-RECORD with subscription-generation fencing
    ///    so simultaneous fan-in losers also drop off-main with ZERO main-actor
    ///    hops, and forged-signature copies can never poison the dedup cache.
    /// 4. `deliverVerifiedInboundEvent` (single main-actor hop): handler dispatch.
    private func ensureRelayInboundPipeline(for relayUrl: String, connectionID: ObjectIdentifier) {
        let started = inboundRouter.startPipeline(for: relayUrl, connectionID: connectionID) { [weak self] stream in
            Task.detached(priority: .userInitiated) {
                for await frame in stream {
                    guard let parsed = ParsedInbound(frame.message) else { continue }
                    guard let self else { return }
                    switch parsed {
                    case .event(let subId, let event):
                        let resetEpoch: UInt64
                        let subscriptionGeneration: UInt64
                        switch self.inboundRouter.precheckInboundEvent(
                            subscriptionID: subId,
                            eventID: event.id,
                            relayUrl: relayUrl
                        ) {
                        case .proceed(let epoch, let generation):
                            resetEpoch = epoch
                            subscriptionGeneration = generation
                        case .duplicate(let total, let subTotal):
                            Self.logDuplicateInboundEventDropIfSampled(
                                total: total,
                                subscriptionID: subId,
                                subscriptionTotal: subTotal
                            )
                            continue
                        }
                        guard !Task.isCancelled,
                              await self.inboundRouter.verifySignatureCoalesced(event) else {
                            if !Task.isCancelled {
                                SecureLogger.warning(
                                    "⚠️ Dropped invalid Nostr event id=\(event.id.prefix(16))… sub=\(subId) relay=\(relayUrl)",
                                    category: .nostr
                                )
                            }
                            continue
                        }
                        switch self.inboundRouter.recordVerifiedInboundEvent(
                            subscriptionID: subId,
                            eventID: event.id,
                            expectedResetEpoch: resetEpoch,
                            expectedGeneration: subscriptionGeneration
                        ) {
                        case .recorded:
                            await self.deliverVerifiedInboundEvent(subscriptionID: subId, event: event, from: relayUrl)
                        case .staleSubscription:
                            continue
                        case .duplicate(let total, let subTotal):
                            Self.logDuplicateInboundEventDropIfSampled(
                                total: total,
                                subscriptionID: subId,
                                subscriptionTotal: subTotal
                            )
                            continue
                        }
                    case .eose, .ok:
                        await self.handleParsedMessage(parsed, from: relayUrl)
                    }
                }
            }
        }
        if started {
            SecureLogger.debug("🧵 Started inbound verify pipeline for \(relayUrl)", category: .nostr)
        }
    }

    nonisolated private static func logDuplicateInboundEventDropIfSampled(
        total: Int,
        subscriptionID: String,
        subscriptionTotal: Int
    ) {
        if total == 1 || total.isMultiple(of: TransportConfig.nostrDuplicateEventLogInterval) {
            SecureLogger.debug(
                "Dropped duplicate Nostr event deliveries total=\(total) sub=\(subscriptionID) sub_total=\(subscriptionTotal)",
                category: .nostr
            )
        }
    }

    /// Tear down a relay's inbound pipeline (socket gone or state wiped). The
    /// consumer drains any already-buffered frames before finishing, so
    /// in-flight verified events are still delivered.
    private func teardownRelayInboundPipeline(for relayUrl: String) {
        inboundRouter.finishPipeline(for: relayUrl)
    }

    private func teardownAllRelayInboundPipelines(cancelTasks: Bool = false) {
        inboundRouter.finishAll(cancelTasks: cancelTasks)
    }

    /// Connect to all configured relays
    func connect() {
        // Global network policy gate
        guard dependencies.activationAllowed() else { return }
        connectToRelays(relayStates.map(\.url), shouldLog: true)
    }

    /// Reconnects after an offline → online transition or gate reopening.
    /// Clears transient DNS and backoff failure state accumulated while the
    /// network was dropping, ensures relays referenced by durable
    /// subscriptions are present, and connects immediately.
    func resetForNetworkRecovery() {
        guard dependencies.activationAllowed() else { return }
        for index in relayStates.indices {
            relayStates[index].reconnectAttempts = 0
            relayStates[index].nextReconnectTime = nil
            relayStates[index].lastError = nil
        }
        let requiredSubRelays = subscriptionRequestState.values.flatMap(\.relayURLs)
        for url in allowedRelayList(from: requiredSubRelays) {
            appendRelayIfMissing(url)
        }
        connect()
    }

    /// Retries only disconnected relays that accumulated backoff or DNS
    /// failures (e.g. during a brief Wi-Fi ↔ Cellular handoff) without
    /// touching already-connected sockets.
    func recoverFailedRelays() {
        guard dependencies.activationAllowed() else { return }
        var recoveredURLs: [String] = []
        for index in relayStates.indices {
            let url = relayStates[index].url
            guard !relayStates[index].isConnected,
                  connections[url] == nil,
                  relayStates[index].reconnectAttempts > 0 || relayStates[index].lastError != nil else {
                continue
            }
            relayStates[index].reconnectAttempts = 0
            relayStates[index].nextReconnectTime = nil
            relayStates[index].lastError = nil
            recoveredURLs.append(url)
        }
        guard !recoveredURLs.isEmpty else { return }
        SecureLogger.info(
            "🌐 Recovering \(recoveredURLs.count) failed Nostr relay(s) after network path change",
            category: .nostr
        )
        connectToRelays(recoveredURLs, shouldLog: true)
    }

    /// Whether a durable subscription with `id` is currently registered with
    /// at least one target relay (active or pending). Used after offline →
    /// online transitions to detect subscriptions that were dropped while the
    /// network gate was closed.
    func hasRegisteredSubscription(id: String) -> Bool {
        guard messageHandlers[id] != nil,
              let state = subscriptionRequestState[id] else {
            return false
        }
        return !state.relayURLs.isEmpty
    }
    
    /// Disconnect from all relays
    func disconnect() {
        connectionGeneration &+= 1
        idleTeardownTokens.removeAll()
        cancelAllKeepaliveTasks()
        for (_, task) in connections {
            task.cancel(with: .goingAway, reason: nil)
        }
        connections.removeAll()
        // Sockets are gone; drop every relay's inbound verify pipeline.
        teardownAllRelayInboundPipelines()
        markRelaySocketsClosed(resetState: false)
        // Sockets are gone, so per-relay subscription state is cleared — but
        // durable intent (subscriptionRequestState, messageHandlers, parked
        // EOSE callbacks) is kept so REQs replay when relays reconnect
        // (e.g. background → foreground).
        subscriptions.removeAll()
        pendingSubscriptions.removeAll()
        // Settle in-flight initial loads instead of leaving callers hanging.
        let trackers = eoseTrackers
        eoseTrackers.removeAll()
        for (_, tracker) in trackers {
            tracker.callback()
        }
        let confirmed = confirmedSends.values.map(\.completion)
        confirmedSends.removeAll()
        confirmed.forEach { $0(false) }
        pendingTorConnectionURLs.removeAll()
        awaitingTorForConnections = false
        torReadyWaitAttempts = 0
        updateConnectionStatus()
    }

    /// Panic wipe reset: close sockets and drop every user/session-specific
    /// relay intent without invoking old callbacks. Unlike `disconnect()`, this
    /// must not preserve subscription replay state because geohash DM handlers
    /// can capture pre-wipe Nostr private keys.
    func resetForPanicWipe() {
        connectionGeneration &+= 1
        idleTeardownTokens.removeAll()
        cancelAllKeepaliveTasks()
        for (_, task) in connections {
            task.cancel(with: .goingAway, reason: nil)
        }
        connections.removeAll()
        teardownAllRelayInboundPipelines(cancelTasks: true)
        markRelaySocketsClosed(resetState: true)
        subscriptions.removeAll()
        pendingSubscriptions.removeAll()
        messageHandlers.removeAll()
        subscriptionRequestState.removeAll()
        subscribeCoalesce.removeAll()
        eoseTrackers.removeAll()
        pendingEOSECallbacks.removeAll()
        pendingTorConnectionURLs.removeAll()
        awaitingTorForConnections = false
        torReadyWaitAttempts = 0
        inboundRouter.resetInboundTracking(clearReceivedCounts: true)
        inboundEventLogCount = 0
        Self.clearPendingGiftWraps()
        confirmedSends.removeAll()

        messageQueue.removeAll()
        pendingSendDropCount = 0

        updateConnectionStatus()
    }

    private func markRelaySocketsClosed(resetState: Bool) {
        let now = dependencies.now()
        for index in relayStates.indices {
            relayStates[index].isConnected = false
            relayStates[index].nextReconnectTime = nil
            if resetState {
                relayStates[index].lastError = nil
                relayStates[index].lastDisconnectedAt = nil
                relayStates[index].messagesSent = 0
                relayStates[index].messagesReceived = 0
                relayStates[index].reconnectAttempts = 0
            } else {
                relayStates[index].lastDisconnectedAt = now
            }
        }
    }
    
    /// Ensure connections exist to the given relay URLs (idempotent).
    func ensureConnections(to relayUrls: [String]) {
        // Global network policy gate
        guard dependencies.activationAllowed() else { return }
        let targets = allowedRelayList(from: relayUrls)
        guard !targets.isEmpty else { return }
        for url in targets {
            idleTeardownTokens.removeValue(forKey: url)
            appendRelayIfMissing(url)
        }
        connectToRelays(targets)
    }

    /// Send an event to specified relays (or all if none specified)
    func sendEvent(
        _ event: NostrEvent,
        to relayUrls: [String]? = nil,
        queueIfDisconnected: Bool = true,
        requiresLocationAuthorization: Bool = false
    ) {
        // Global network policy gate
        guard dependencies.activationAllowed() else { return }
        if requiresLocationAuthorization,
           !(hasLocationPermission && dependencies.hasLocationPermission()) {
            return
        }
        if shouldUseTor && dependencies.torEnforced() && !dependencies.torIsReady() {
            // Fail-closed: nothing touches the network until Tor is up. Queue the
            // event locally so it survives a slow bootstrap (queued sends flush
            // when relays connect), then kick off connection setup, which itself
            // waits for Tor readiness.
            let targetRelays = allowedRelayList(from: relayUrls ?? defaultRelays)
            guard !targetRelays.isEmpty else { return }
            if queueIfDisconnected {
                enqueuePendingSend(
                    event,
                    pendingRelays: Set(targetRelays),
                    requiresLocationAuthorization: requiresLocationAuthorization
                )
            }
            ensureConnections(to: targetRelays)
            return
        }
        let requestedRelays = relayUrls ?? defaultRelays
        let targetRelays = allowedRelayList(from: requestedRelays)
        guard !targetRelays.isEmpty else { return }
        ensureConnections(to: targetRelays)

        // Attempt immediate send to relays with active connections; queue the rest
        var stillPending = Set<String>()
        var encodedMessage: String?
        for relayUrl in targetRelays {
            if let connection = connectedConnection(for: relayUrl) {
                if encodedMessage == nil {
                    guard let encoded = encodeEventMessage(event) else { return }
                    encodedMessage = encoded
                }
                sendEncodedToRelay(
                    event: event,
                    encodedMessage: encodedMessage!,
                    connection: connection,
                    relayUrl: relayUrl
                )
            } else {
                stillPending.insert(relayUrl)
            }
        }
        if !stillPending.isEmpty && queueIfDisconnected {
            enqueuePendingSend(
                event,
                pendingRelays: stillPending,
                requiresLocationAuthorization: requiresLocationAuthorization
            )
        }
    }

    /// Attempts an event only on currently connected target relays and
    /// reports whether at least one relay explicitly accepted it via NIP-01
    /// `OK`. A successful WebSocket write alone is not durable acceptance.
    /// Unlike `sendEvent`, this never enters the process-local pending queue;
    /// callers use it when success unlocks durable state or user-visible
    /// delivery progress.
    func sendEventImmediately(
        _ event: NostrEvent,
        to relayUrls: [String]? = nil,
        completion: @escaping (Bool) -> Void
    ) {
        guard dependencies.activationAllowed() else {
            completion(false)
            return
        }
        guard !(shouldUseTor && dependencies.torEnforced() && !dependencies.torIsReady()) else {
            completion(false)
            return
        }

        let requestedRelays = relayUrls ?? defaultRelays
        let targetRelays = allowedRelayList(from: requestedRelays)
        let connectedTargets = targetRelays.compactMap { relayUrl -> (String, NostrRelayConnectionProtocol)? in
            guard let connection = connectedConnection(for: relayUrl) else { return nil }
            return (relayUrl, connection)
        }
        guard !connectedTargets.isEmpty else {
            completion(false)
            return
        }
        guard let encodedMessage = encodeEventMessage(event) else {
            completion(false)
            return
        }

        let token = UUID()
        let eventID = event.id
        if let replaced = confirmedSends.removeValue(forKey: eventID) {
            replaced.completion(false)
        }
        confirmedSends[eventID] = ConfirmedSendState(
            token: token,
            awaitingRelays: Set(connectedTargets.map(\.0)),
            completion: completion
        )
        dependencies.scheduleAfter(TransportConfig.nostrConfirmedSendAckTimeoutSeconds) { [weak self] in
            Task { @MainActor [weak self] in
                self?.timeoutConfirmedSend(eventID: eventID, token: token)
            }
        }

        for (relayUrl, connection) in connectedTargets {
            sendEncodedToRelay(
                event: event,
                encodedMessage: encodedMessage,
                connection: connection,
                relayUrl: relayUrl
            ) { [weak self] succeeded in
                guard let self else { return }
                // Success only means the bytes reached the socket; wait for
                // the matching relay OK. A failed write settles this target
                // as rejected because no OK can arrive for it.
                if !succeeded {
                    self.resolveConfirmedSend(
                        eventID: eventID,
                        relayURL: relayUrl,
                        accepted: false,
                        token: token
                    )
                }
            }
        }
    }

    private func resolveConfirmedSend(
        eventID: String,
        relayURL: String,
        accepted: Bool,
        token: UUID? = nil
    ) {
        guard var state = confirmedSends[eventID],
              token == nil || state.token == token,
              state.awaitingRelays.remove(relayURL) != nil else { return }
        if accepted {
            confirmedSends.removeValue(forKey: eventID)
            state.completion(true)
        } else if state.awaitingRelays.isEmpty {
            confirmedSends.removeValue(forKey: eventID)
            state.completion(false)
        } else {
            confirmedSends[eventID] = state
        }
    }

    private func timeoutConfirmedSend(eventID: String, token: UUID) {
        guard let state = confirmedSends[eventID], state.token == token else { return }
        confirmedSends.removeValue(forKey: eventID)
        state.completion(false)
    }

    private func enqueuePendingSend(
        _ event: NostrEvent,
        pendingRelays: Set<String>,
        requiresLocationAuthorization: Bool
    ) {
        messageQueue.append(
            PendingSend(
                event: event,
                pendingRelays: pendingRelays,
                requiresLocationAuthorization: requiresLocationAuthorization
            )
        )
        let overflow = messageQueue.count - TransportConfig.nostrPendingSendQueueCap
        if overflow > 0 {
            messageQueue.removeFirst(overflow)
        }
        guard overflow > 0 else { return }
        // Dropped events are ephemeral (presence/geo), so no status surfacing
        // is needed — but the drops should be visible. Sampled so a sustained
        // relay stall can't flood the log.
        pendingSendDropCount += overflow
        if pendingSendDropCount == 1 ||
            pendingSendDropCount.isMultiple(of: TransportConfig.nostrPendingSendDropLogInterval) {
            SecureLogger.warning(
                "📤 Relay send queue full — dropped \(pendingSendDropCount) oldest event(s)",
                category: .nostr
            )
        }
    }

    /// Try to flush any queued messages for relays that are now connected,
    /// preserving FIFO delivery order and encoding each event at most once.
    private func flushMessageQueue(for relayUrl: String? = nil) {
        guard !messageQueue.isEmpty else { return }
        let locationAuthorized = hasLocationPermission && dependencies.hasLocationPermission()
        var remaining: [PendingSend] = []
        remaining.reserveCapacity(messageQueue.count)

        if let target = relayUrl {
            guard let conn = connectedConnection(for: target) else { return }
            for var item in messageQueue {
                if item.requiresLocationAuthorization && !locationAuthorized {
                    continue
                }
                if item.pendingRelays.contains(target) {
                    if item.encodedMessage == nil {
                        item.encodedMessage = encodeEventMessage(item.event)
                    }
                    if let message = item.encodedMessage {
                        sendEncodedToRelay(
                            event: item.event,
                            encodedMessage: message,
                            connection: conn,
                            relayUrl: target
                        )
                    }
                    item.pendingRelays.remove(target)
                }
                if !item.pendingRelays.isEmpty {
                    remaining.append(item)
                }
            }
        } else {
            for var item in messageQueue {
                if item.requiresLocationAuthorization && !locationAuthorized {
                    continue
                }
                for url in item.pendingRelays {
                    guard let conn = connectedConnection(for: url) else { continue }
                    if item.encodedMessage == nil {
                        item.encodedMessage = encodeEventMessage(item.event)
                    }
                    guard let message = item.encodedMessage else { break }
                    sendEncodedToRelay(
                        event: item.event,
                        encodedMessage: message,
                        connection: conn,
                        relayUrl: url
                    )
                    item.pendingRelays.remove(url)
                }
                if !item.pendingRelays.isEmpty {
                    remaining.append(item)
                }
            }
        }
        messageQueue = remaining
    }

    private func connectedConnection(for relayUrl: String) -> NostrRelayConnectionProtocol? {
        guard let connection = connections[relayUrl],
              let index = relayIndexByURL[relayUrl],
              relayStates[index].isConnected else {
            return nil
        }
        return connection
    }
    
    /// Subscribe to events matching a filter. If `relayUrls` provided, targets only those relays.
    func subscribe(
        filter: NostrFilter,
        id: String = UUID().uuidString,
        relayUrls: [String]? = nil,
        handler: @escaping (NostrEvent) -> Void,
        onEOSE: (() -> Void)? = nil
    ) {
        // Global network policy gate. Always settle an EOSE waiter when
        // disallowed so callers (e.g. LocationNotesManager) transition to
        // their connecting/retry state instead of hanging in `.loading`.
        guard dependencies.activationAllowed() else {
            onEOSE?()
            return
        }
        // Coalesce rapid duplicate subscribe requests even while Tor readiness is pending.
        let now = dependencies.now()
        if let last = subscribeCoalesce[id], now.timeIntervalSince(last) < subscribeCoalesceInterval {
            if eoseTrackers[id] == nil && pendingEOSECallbacks[id] == nil {
                onEOSE?()
            }
            return
        }
        subscribeCoalesce[id] = now
        messageHandlers[id] = handler
        
        let req = NostrRequest.subscribe(id: id, filters: [filter])
        
        do {
            let message = try encoder.encode(req)
            guard let messageString = String(data: message, encoding: .utf8) else { 
                SecureLogger.error("❌ Failed to encode subscription request", category: .nostr)
                onEOSE?()
                return 
            }
            
            // Target specific relays if provided; else default. Filter permanently failed relays.
            let usesDefaultRelays = (relayUrls == nil)
            let baseUrls = relayUrls ?? defaultRelays
            let urls = allowedRelayList(from: baseUrls).filter { !isPermanentlyFailed($0) }
            let targetSet = Set(urls)
            let requestState = SubscriptionRequestState(
                messageString: messageString,
                relayURLs: targetSet,
                usesDefaultRelays: usesDefaultRelays
            )
            if subscriptionRequestState[id] == requestState, subscriptionStateExists(id: id, requestState: requestState) {
                if eoseTrackers[id] == nil && pendingEOSECallbacks[id] == nil {
                    onEOSE?()
                }
                return
            }

            // If updating an existing subscription ID with a changed filter or
            // relay set, send CLOSE to removed relays and clear active flags on
            // retained relays so the new REQ filter is actually transmitted.
            if let previous = subscriptionRequestState[id] {
                let removedRelays = previous.relayURLs.subtracting(targetSet)
                if !removedRelays.isEmpty,
                   let closeData = try? encoder.encode(NostrRequest.close(id: id)),
                   let closeString = String(data: closeData, encoding: .utf8) {
                    for oldRelay in removedRelays {
                        pendingSubscriptions[oldRelay]?.removeValue(forKey: id)
                        if subscriptions[oldRelay]?.remove(id) != nil,
                           let conn = connections[oldRelay] {
                            conn.send(.string(closeString)) { _ in }
                            scheduleIdleTeardownIfUnused(for: oldRelay)
                        }
                    }
                }
                if previous.messageString != messageString {
                    for retained in targetSet {
                        subscriptions[retained]?.remove(id)
                    }
                }
            }
            if targetSet.isEmpty {
                subscriptionRequestState.removeValue(forKey: id)
                messageHandlers.removeValue(forKey: id)
                onEOSE?()
                return
            }
            subscriptionRequestState[id] = requestState

            // Always queue subscriptions; sending happens when a relay reports connected
            for url in urls {
                appendRelayIfMissing(url)
            }
            for url in urls {
                queuePendingSubscription(id: id, messageString: messageString, for: url)
            }
            // Initialize EOSE tracking if requested
            if let onEOSE = onEOSE {
                if urls.isEmpty {
                    onEOSE()
                } else if shouldWaitForTorBeforeConnecting {
                    parkEOSECallbackUntilTorReady(id: id, callback: onEOSE)
                } else {
                    startEOSETracking(id: id, relayURLs: targetSet, callback: onEOSE)
                }
            }
            SecureLogger.debug("📋 Queued subscription id=\(id) for \(urls.count) relay(s)", category: .nostr)
            // Ensure we actually have sockets opening to these relays so queued REQs can flush
            ensureConnections(to: urls)
            // If some targets are already connected, flush immediately for them
            for url in urls {
                if let index = relayIndexByURL[url], relayStates[index].isConnected {
                    flushPendingSubscriptions(for: url)
                }
            }
        } catch {
            SecureLogger.error("❌ Failed to encode subscription request: \(error)", category: .nostr)
            onEOSE?()
        }
    }

    private func applyDefaultRelayPolicy(force: Bool = false) {
        let shouldAllow = hasMutualFavorites || hasLocationPermission || dependencies.isInLocationChannel() || hasNostrGroups
        if !force && shouldAllow == allowDefaultRelays { return }
        allowDefaultRelays = shouldAllow
        if shouldAllow {
            for url in defaultRelays {
                appendRelayIfMissing(url)
            }
            attachAddedDefaultRelaysToSubscriptions(defaultRelaySet)
            if dependencies.activationAllowed() {
                ensureConnections(to: defaultRelays)
            }
        } else {
            dropRelays(defaultRelaySet, pruneSubscriptionIntent: false)
        }
    }

    /// Closes and forgets a set of relays: connection, inbound pipeline,
    /// subscriptions, queued sends addressed only to them, EOSE/confirmed-send
    /// waiters, optionally durable subscription references, and the published row.
    private func dropRelays(_ urls: Set<String>, pruneSubscriptionIntent: Bool = true) {
        guard !urls.isEmpty else { return }
        for url in urls {
            idleTeardownTokens.removeValue(forKey: url)
            cancelKeepaliveTask(for: url)
            if let connection = connections[url] {
                connection.cancel(with: .goingAway, reason: nil)
            }
            connections.removeValue(forKey: url)
            teardownRelayInboundPipeline(for: url)
            subscriptions.removeValue(forKey: url)
            pendingSubscriptions.removeValue(forKey: url)
            let awaitingConfirmation = confirmedSends.compactMap { eventID, state in
                state.awaitingRelays.contains(url) ? eventID : nil
            }
            for eventID in awaitingConfirmation {
                resolveConfirmedSend(eventID: eventID, relayURL: url, accepted: false)
            }
            settleEOSETrackers(droppingRelay: url)
        }
        // Only prune durable subscription intent on explicit relay removal (e.g.
        // deleting a custom relay), not during temporary policy closures so
        // default-relay subscriptions replay automatically when policy reopens.
        if pruneSubscriptionIntent {
            for (id, var state) in subscriptionRequestState {
                let before = state.relayURLs.count
                state.relayURLs.subtract(urls)
                if state.relayURLs.count != before {
                    subscriptionRequestState[id] = state
                }
            }
        }
        for index in (0..<messageQueue.count).reversed() {
            var item = messageQueue[index]
            item.pendingRelays.subtract(urls)
            if item.pendingRelays.isEmpty {
                messageQueue.remove(at: index)
            } else {
                messageQueue[index] = item
            }
        }
        // A relay queued while Tor bootstraps would otherwise reconnect when
        // the queue drains, overriding the explicit removal.
        pendingTorConnectionURLs.subtract(urls)
        removeRelays(in: urls)
        updateConnectionStatus()
    }

    /// Attaches newly added custom relays to existing default-relay durable
    /// subscriptions (e.g. `chat-messages`) so they receive live DM REQs
    /// immediately without waiting for app restart.
    private func attachAddedDefaultRelaysToSubscriptions(_ added: Set<String>) {
        guard !added.isEmpty else { return }
        for (id, var state) in subscriptionRequestState where state.usesDefaultRelays {
            state.relayURLs.formUnion(added)
            subscriptionRequestState[id] = state
            for url in added {
                queuePendingSubscription(id: id, messageString: state.messageString, for: url)
            }
        }
    }

    private func allowedRelayList(from urls: [String]) -> [String] {
        var seen = Set<String>()
        seen.reserveCapacity(urls.count)
        var result: [String] = []
        result.reserveCapacity(urls.count)
        for rawURL in urls {
            // Fast path: skip URLComponents normalization for already-known canonical relay URLs.
            let url: String
            if defaultRelaySet.contains(rawURL) || relayIndexByURL[rawURL] != nil {
                url = rawURL
            } else if let normalized = NostrRelayURL.normalized(rawURL) {
                url = normalized
            } else {
                continue
            }
            if !allowDefaultRelays && defaultRelaySet.contains(url) { continue }
            if seen.insert(url).inserted {
                result.append(url)
            }
        }
        return result
    }
    
    /// Unsubscribe from a subscription
    func unsubscribe(id: String) {
        messageHandlers.removeValue(forKey: id)
        inboundRouter.removeRecentInboundEvents(forSubscriptionID: id)
        // Allow immediate re-subscription by clearing coalescer timestamp
        subscribeCoalesce.removeValue(forKey: id)
        subscriptionRequestState.removeValue(forKey: id)
        pendingEOSECallbacks.removeValue(forKey: id)
        eoseTrackers.removeValue(forKey: id)
        var affectedRelays = Set<String>()
        for url in Array(pendingSubscriptions.keys) {
            if pendingSubscriptions[url]?.removeValue(forKey: id) != nil {
                affectedRelays.insert(url)
            }
        }
        
        let req = NostrRequest.close(id: id)
        let message = try? encoder.encode(req)
        
        guard let messageData = message,
              let messageString = String(data: messageData, encoding: .utf8) else { return }
        
        // Send unsubscribe to all relays
        for (relayUrl, connection) in connections {
            if subscriptions[relayUrl]?.contains(id) == true {
                subscriptions[relayUrl]?.remove(id)
                affectedRelays.insert(relayUrl)
                connection.send(.string(messageString)) { _ in
                    // Local state is cleared before sending so callers can re-subscribe immediately.
                }
            }
        }

        // Reclaim idle non-default (geohash/notes) relay sockets after a short
        // grace window so switching channels does not accumulate dead sockets.
        for relayUrl in affectedRelays {
            scheduleIdleTeardownIfUnused(for: relayUrl)
        }
    }

    private func hasPendingMessages(for relayUrl: String) -> Bool {
        return messageQueue.contains { $0.pendingRelays.contains(relayUrl) }
    }

    private func isRelayIdle(_ relayUrl: String) -> Bool {
        let hasActiveSubs = !(subscriptions[relayUrl]?.isEmpty ?? true)
        let hasPendingSubs = !(pendingSubscriptions[relayUrl]?.isEmpty ?? true)
        let hasConfirmedSends = confirmedSends.values.contains { $0.awaitingRelays.contains(relayUrl) }
        return !hasActiveSubs && !hasPendingSubs && !hasConfirmedSends && !hasPendingMessages(for: relayUrl)
    }

    private func scheduleIdleTeardownIfUnused(for relayUrl: String) {
        guard !defaultRelaySet.contains(relayUrl),
              connections[relayUrl] != nil,
              isRelayIdle(relayUrl) else {
            return
        }
        let token = UUID()
        idleTeardownTokens[relayUrl] = token
        let generation = connectionGeneration
        dependencies.scheduleAfter(TransportConfig.nostrIdleRelayTeardownSeconds) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.connectionGeneration == generation,
                      self.idleTeardownTokens[relayUrl] == token else {
                    return
                }
                self.idleTeardownTokens.removeValue(forKey: relayUrl)
                guard !self.defaultRelaySet.contains(relayUrl),
                      self.connections[relayUrl] != nil,
                      self.isRelayIdle(relayUrl) else {
                    return
                }
                SecureLogger.debug("🧹 Closing idle non-default Nostr relay: \(relayUrl)", category: .nostr)
                self.dropRelays([relayUrl])
            }
        }
    }
    
    // MARK: - Private Methods

    private var shouldWaitForTorBeforeConnecting: Bool {
        shouldUseTor && dependencies.torEnforced() && !dependencies.torIsReady()
    }

    private func connectToRelays(_ relayUrls: [String], shouldLog: Bool = false) {
        guard dependencies.activationAllowed() else { return }
        sweepStalePendingSubscriptions()
        let targets = allowedRelayList(from: relayUrls).filter {
            connections[$0] == nil && !isPermanentlyFailed($0)
        }
        guard !targets.isEmpty else { return }

        if shouldWaitForTorBeforeConnecting {
            queueConnectionsUntilTorReady(targets)
            return
        }

        if shouldLog {
            let route = shouldUseTor ? "via Tor" : "direct"
            SecureLogger.debug("🌐 Connecting to \(targets.count) Nostr relay(s) (\(route))", category: .nostr)
        }

        for url in targets {
            connectToRelay(url)
        }
    }

    private func queueConnectionsUntilTorReady(_ relayUrls: [String]) {
        let targets = allowedRelayList(from: relayUrls).filter {
            connections[$0] == nil && !isPermanentlyFailed($0)
        }
        guard !targets.isEmpty else { return }

        pendingTorConnectionURLs.formUnion(targets)
        guard !awaitingTorForConnections else { return }

        awaitingTorForConnections = true
        let generation = connectionGeneration
        dependencies.awaitTorReady { [weak self] ready in
            guard let self else { return }
            guard generation == self.connectionGeneration else { return }

            let pending = Array(self.pendingTorConnectionURLs)
            self.pendingTorConnectionURLs.removeAll()
            self.awaitingTorForConnections = false

            guard ready else {
                self.torReadyWaitAttempts += 1
                if self.torReadyWaitAttempts < TransportConfig.nostrTorReadyMaxWaitAttempts {
                    SecureLogger.warning("Tor not ready; re-queueing \(pending.count) relay connection(s) (attempt \(self.torReadyWaitAttempts))", category: .nostr)
                    self.queueConnectionsUntilTorReady(pending)
                } else {
                    // Still fail-closed (no network), but unblock any callers
                    // waiting on EOSE so the UI doesn't hang indefinitely.
                    // Queued subscriptions/sends are kept and flush if a later
                    // trigger (e.g. app foreground) brings Tor up.
                    SecureLogger.error("❌ Tor not ready after \(self.torReadyWaitAttempts) wait(s); aborting relay connections (fail-closed)", category: .nostr)
                    self.torReadyWaitAttempts = 0
                    self.unblockPendingEOSECallbacks(reason: "tor-unavailable")
                }
                return
            }

            self.torReadyWaitAttempts = 0
            self.promoteAllPendingEOSECallbacks()
            self.connectToRelays(pending, shouldLog: true)
        }
    }

    /// Park an EOSE callback while Tor is not yet ready, and schedule the same
    /// fallback timeout `startEOSETracking` uses. Without it, a parked callback
    /// would only be unblocked by Tor-readiness retry exhaustion (several
    /// awaitReady timeouts, i.e. minutes), leaving callers hanging far past the
    /// normal EOSE fallback. If Tor recovers first the callback is promoted to
    /// a real EOSE tracker (`startPendingEOSETrackingIfNeeded`), and if retry
    /// exhaustion fires first it is drained by `unblockPendingEOSECallbacks`;
    /// either way it leaves `pendingEOSECallbacks` and this timer is a no-op.
    private func parkEOSECallbackUntilTorReady(id: String, callback: @escaping () -> Void) {
        eoseTrackerEpoch += 1
        let epoch = eoseTrackerEpoch
        pendingEOSECallbacks[id] = ParkedEOSECallback(epoch: epoch, callback: callback)
        let generation = connectionGeneration
        dependencies.scheduleAfter(TransportConfig.nostrSubscriptionEOSEFallbackSeconds) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Stale timers from a previous connection generation or a
                // replaced subscription epoch are void.
                guard generation == self.connectionGeneration,
                      let parked = self.pendingEOSECallbacks[id],
                      parked.epoch == epoch else { return }
                self.pendingEOSECallbacks.removeValue(forKey: id)
                SecureLogger.warning("Unblocking Tor-parked EOSE callback for \(id) after fallback timeout", category: .nostr)
                parked.callback()
            }
        }
    }

    /// Fire and clear all EOSE callbacks that are parked waiting for Tor.
    /// Callers treat EOSE as "initial fetch finished"; firing with no data is
    /// safe and prevents indefinite hangs when Tor cannot bootstrap.
    private func unblockPendingEOSECallbacks(reason: String) {
        guard !pendingEOSECallbacks.isEmpty else { return }
        let callbacks = pendingEOSECallbacks
        pendingEOSECallbacks.removeAll()
        SecureLogger.warning("Unblocking \(callbacks.count) pending EOSE callback(s) without data (\(reason))", category: .nostr)
        for (_, parked) in callbacks {
            parked.callback()
        }
    }

    private func subscriptionStateExists(id: String, requestState: SubscriptionRequestState) -> Bool {
        guard !requestState.relayURLs.isEmpty else { return true }
        return requestState.relayURLs.allSatisfy { url in
            pendingSubscriptions[url]?[id]?.messageString == requestState.messageString ||
                subscriptions[url]?.contains(id) == true
        }
    }

    private func queuePendingSubscription(id: String, messageString: String, for url: String) {
        var map = pendingSubscriptions[url] ?? [:]
        pendingSubscriptionSequence &+= 1
        map[id] = PendingSubscription(
            messageString: messageString,
            queuedAt: dependencies.now(),
            sequence: pendingSubscriptionSequence
        )
        // Bound per-relay pending REQs; evict oldest by insertion order. The
        // durable intent stays in subscriptionRequestState, so an evicted REQ
        // is still replayed if its subscription is active when the relay
        // (re)connects.
        var evictedCount = 0
        while map.count > TransportConfig.nostrPendingSubscriptionsPerRelayCap,
              let oldest = map.min(by: { $0.value.sequence < $1.value.sequence }) {
            map.removeValue(forKey: oldest.key)
            evictedCount += 1
        }
        if evictedCount > 0 {
            // Bounds proof: the cap eviction actually removed entries.
            SecureLogger.warning(
                "📋 Evicted \(evictedCount) pending sub(s) over cap for \(url)",
                category: .nostr
            )
        }
        pendingSubscriptions[url] = map
    }

    /// Drop pending REQs older than the TTL. Runs on connect attempts (the
    /// natural maintenance path: connect/ensureConnections/reconnects all
    /// funnel through connectToRelays) so stale entries for relays that never
    /// come up cannot accumulate without bound.
    private func sweepStalePendingSubscriptions() {
        let now = dependencies.now()
        for (url, map) in pendingSubscriptions {
            let fresh = map.filter {
                now.timeIntervalSince($0.value.queuedAt) <= TransportConfig.nostrPendingSubscriptionTTLSeconds
            }
            guard fresh.count != map.count else { continue }
            // Bounds proof: the age sweep actually removed entries. Warning
            // (not debug) — stale pending REQs mean a relay never came up.
            SecureLogger.warning(
                "📋 Swept \(map.count - fresh.count) stale pending sub(s) for \(url)",
                category: .nostr
            )
            pendingSubscriptions[url] = fresh.isEmpty ? nil : fresh
        }
    }

    private func startEOSETracking(id: String, relayURLs: Set<String>, callback: @escaping () -> Void) {
        eoseTrackerEpoch += 1
        let epoch = eoseTrackerEpoch
        eoseTrackers[id] = NostrRelayEOSETracker(relayURLs: relayURLs, epoch: epoch, callback: callback)
        // Fallback timeout to avoid hanging if a relay never sends EOSE.
        dependencies.scheduleAfter(TransportConfig.nostrSubscriptionEOSEFallbackSeconds) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let tracker = self.eoseTrackers[id], tracker.epoch == epoch else { return }
                self.eoseTrackers.removeValue(forKey: id)
                tracker.callback()
            }
        }
    }

    private func promoteAllPendingEOSECallbacks() {
        let ids = Array(pendingEOSECallbacks.keys)
        for id in ids {
            startPendingEOSETrackingIfNeeded(id: id)
        }
    }

    private func startPendingEOSETrackingIfNeeded(id: String) {
        guard eoseTrackers[id] == nil,
              let parked = pendingEOSECallbacks.removeValue(forKey: id),
              let requestState = subscriptionRequestState[id]
        else {
            return
        }

        if requestState.relayURLs.isEmpty {
            parked.callback()
        } else {
            startEOSETracking(id: id, relayURLs: requestState.relayURLs, callback: parked.callback)
        }
    }

    private func connectToRelay(_ urlString: String) {
        // Global network policy gate
        guard dependencies.activationAllowed() else { return }
        guard let url = URL(string: urlString) else { 
            SecureLogger.warning("Invalid relay URL: \(urlString)", category: .nostr)
            return 
        }

        // Avoid initiating connections while app is backgrounded; we'll reconnect on foreground
        if shouldUseTor && dependencies.torEnforced() && !dependencies.torIsForeground() {
            return
        }
        
        // Skip if we already have a connection object
        if connections[urlString] != nil {
            return
        }
        if isPermanentlyFailed(urlString) {
            return
        }
        // If this relay previously reached maxReconnectAttempts and its cooldown
        // has now decayed, reset attempts so it gets full exponential backoff
        // instead of an instant 1-strike re-ban on a single transient error.
        if let index = relayIndexByURL[urlString],
           relayStates[index].reconnectAttempts >= maxReconnectAttempts {
            relayStates[index].reconnectAttempts = 0
            relayStates[index].lastError = nil
        }
        
        // Attempting to connect to Nostr relay via the proxied session
        
        // If Tor is enforced but not ready, delay connection until it is.
        if shouldWaitForTorBeforeConnecting {
            queueConnectionsUntilTorReady([urlString])
            return
        }
        
        let session = dependencies.makeSession()
        let task = session.webSocketTask(with: url)
        
        connections[urlString] = task
        idleTeardownTokens.removeValue(forKey: urlString)
        task.resume()

        // Bring up this relay's own serial verify pipeline before arming the
        // socket, so inbound frames have somewhere to land.
        let connectionID = ObjectIdentifier(task)
        ensureRelayInboundPipeline(for: urlString, connectionID: connectionID)

        // Start receiving messages (re-arms directly off-main via InboundFrameRouter)
        receiveMessage(from: task, relayUrl: urlString, connectionID: connectionID)
        
        // Send initial ping to verify connection
        let connectGeneration = connectionGeneration
        task.sendPing { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.connections[urlString] === task else { return }
                if error == nil {
                    SecureLogger.debug("✅ Connected to Nostr relay: \(urlString)", category: .nostr)
                    self.updateRelayStatus(urlString, isConnected: true)
                    // Flush any pending subscriptions for this relay
                    self.flushPendingSubscriptions(for: urlString)
                    self.scheduleKeepalivePing(for: urlString, connection: task, generation: connectGeneration)
                } else {
                    SecureLogger.error("❌ Failed to connect to Nostr relay \(urlString): \(error?.localizedDescription ?? "Unknown error")", category: .nostr)
                    self.updateRelayStatus(urlString, isConnected: false, error: error)
                    // Trigger disconnection handler for proper backoff
                    self.handleDisconnection(
                        relayUrl: urlString,
                        error: error ?? NSError(domain: "NostrRelay", code: -1, userInfo: nil),
                        connection: task
                    )
                }
            }
        }
    }

    private static let keepalivePingIntervalSeconds: TimeInterval = 45.0

    private func cancelKeepaliveTask(for relayUrl: String) {
        keepaliveTokens.removeValue(forKey: relayUrl)
        keepaliveTasks.removeValue(forKey: relayUrl)?.cancel()
    }

    private func cancelAllKeepaliveTasks() {
        keepaliveTokens.removeAll(keepingCapacity: false)
        for task in keepaliveTasks.values {
            task.cancel()
        }
        keepaliveTasks.removeAll(keepingCapacity: false)
    }

    /// Periodically pings connected WebSockets so half-open Tor circuits or
    /// silently dropped mobile TCP connections are detected and reconnected
    /// instead of leaving `isConnected == true` indefinitely.
    private func scheduleKeepalivePing(
        for relayUrl: String,
        connection: NostrRelayConnectionProtocol,
        generation: Int,
        intervalSeconds: TimeInterval = keepalivePingIntervalSeconds,
        ignoreTestGuard: Bool = false
    ) {
        guard ignoreTestGuard || !TestEnvironment.isRunningTests else { return }
        cancelKeepaliveTask(for: relayUrl)
        let token = UUID()
        keepaliveTokens[relayUrl] = token
        let intervalNs = UInt64(max(0, intervalSeconds) * 1_000_000_000)
        keepaliveTasks[relayUrl] = Task { @MainActor [weak self, weak connection] in
            if intervalNs > 0 {
                try? await Task.sleep(nanoseconds: intervalNs)
            }
            guard !Task.isCancelled,
                  let self,
                  let connection,
                  self.keepaliveTokens[relayUrl] == token,
                  self.connectionGeneration == generation,
                  self.connections[relayUrl] === connection else { return }
            self.sendKeepalivePing(
                for: relayUrl,
                connection: connection,
                generation: generation,
                token: token,
                intervalSeconds: intervalSeconds,
                ignoreTestGuard: ignoreTestGuard
            )
        }
    }

    private func sendKeepalivePing(
        for relayUrl: String,
        connection: NostrRelayConnectionProtocol,
        generation: Int,
        token: UUID,
        intervalSeconds: TimeInterval,
        ignoreTestGuard: Bool
    ) {
        // Avoid CheckedContinuation around URLSessionWebSocketTask.sendPing:
        // CFNetwork can invoke pongReceiveHandler more than once on concurrent
        // pong/teardown (which fatal-errors CheckedContinuation.resume) or drop
        // it on invalidation (which leaks the continuation). Gate the callback
        // with a one-shot lock and reschedule the next sleep after pong returns.
        let handled = OSAllocatedUnfairLock(initialState: false)
        connection.sendPing { [weak self, weak connection] error in
            let shouldHandle = handled.withLock { alreadyHandled -> Bool in
                if alreadyHandled { return false }
                alreadyHandled = true
                return true
            }
            guard shouldHandle else { return }
            Task { @MainActor [weak self, weak connection] in
                guard let self,
                      let connection,
                      self.keepaliveTokens[relayUrl] == token,
                      self.connectionGeneration == generation,
                      self.connections[relayUrl] === connection else { return }
                if let error {
                    SecureLogger.debug("💔 Relay keepalive ping failed for \(relayUrl): \(error.localizedDescription)", category: .nostr)
                    self.handleDisconnection(relayUrl: relayUrl, error: error, connection: connection)
                } else {
                    self.scheduleKeepalivePing(
                        for: relayUrl,
                        connection: connection,
                        generation: generation,
                        intervalSeconds: intervalSeconds,
                        ignoreTestGuard: ignoreTestGuard
                    )
                }
            }
        }
    }

    /// Send queued subscriptions and replay durable ones for a relay that just
    /// (re)connected. Relays drop subscriptions with the socket, so every
    /// active subscription targeting this relay must be re-sent.
    private func flushPendingSubscriptions(for relayUrl: String) {
        guard let connection = connections[relayUrl] else { return }
        var toSend = (pendingSubscriptions[relayUrl] ?? [:]).mapValues(\.messageString)
        for (id, state) in subscriptionRequestState where state.relayURLs.contains(relayUrl) && toSend[id] == nil {
            toSend[id] = state.messageString
        }
        for (id, messageString) in toSend {
            if self.subscriptions[relayUrl]?.contains(id) == true {
                // Already subscribed on this relay (e.g. a tracker promoted
                // after an earlier flush): its EOSE is coming, count it.
                markEOSESubscribed(id: id, relayUrl: relayUrl)
                continue
            }
            startPendingEOSETrackingIfNeeded(id: id)
            // Mark active and dequeue synchronously at send initiation so:
            // 1) overlapping flushes never double-send the same REQ, and
            // 2) an intervening `unsubscribe(id:)` always sends CLOSE and never
            //    leaks the subscription (blocking idle relay teardown).
            subscriptions[relayUrl, default: []].insert(id)
            pendingSubscriptions[relayUrl]?.removeValue(forKey: id)
            markEOSESubscribed(id: id, relayUrl: relayUrl)
            connection.send(.string(messageString)) { [weak self, weak connection] error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let error = error {
                        SecureLogger.error("❌ Failed to send pending subscription to \(relayUrl): \(error)", category: .nostr)
                        guard let connection, self.connections[relayUrl] === connection else { return }
                        // Revert active mark and re-queue if subscription is still wanted.
                        self.subscriptions[relayUrl]?.remove(id)
                        if self.subscriptionRequestState[id] != nil {
                            self.queuePendingSubscription(id: id, messageString: messageString, for: relayUrl)
                        }
                        if var tracker = self.eoseTrackers[id] {
                            tracker.markSendFailed(relayURL: relayUrl)
                            if tracker.isComplete {
                                self.eoseTrackers.removeValue(forKey: id)
                                tracker.callback()
                            } else {
                                self.eoseTrackers[id] = tracker
                            }
                        }
                    }
                }
            }
        }
    }
    
    nonisolated private func receiveMessage(
        from task: NostrRelayConnectionProtocol,
        relayUrl: String,
        connectionID: ObjectIdentifier
    ) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            
            switch result {
            case .success(let message):
                // Hand the raw frame to this relay's serial inbound pipeline and
                // re-arm directly off-main when this socket is still active —
                // zero main-actor hop per WebSocket frame.
                if self.inboundRouter.yield(InboundFrame(message: message), to: relayUrl, from: connectionID) {
                    self.receiveMessage(from: task, relayUrl: relayUrl, connectionID: connectionID)
                }
                
            case .failure(let error):
                Task { @MainActor in
                    self.handleDisconnection(relayUrl: relayUrl, error: error, connection: task)
                }
            }
        }
    }
    
    // Parsed inbound message type (off-main)
    // Note: declared at file scope below to avoid MainActor isolation inside this class
    // and keep parsing off the main actor.

    /// Single main-actor hop, after off-main precheck, signature verification,
    /// and authoritative dedup recording: handler dispatch only.
    private func deliverVerifiedInboundEvent(subscriptionID subId: String, event: NostrEvent, from relayUrl: String) {
        if event.kind != 1059 {
            // Per-event logging floods dev builds in busy geohashes; sample it.
            inboundEventLogCount += 1
            if inboundEventLogCount == 1 || inboundEventLogCount.isMultiple(of: TransportConfig.nostrInboundEventLogInterval) {
                SecureLogger.debug("📥 Event #\(inboundEventLogCount) kind=\(event.kind) id=\(event.id.prefix(16))… relay=\(relayUrl)", category: .nostr)
            }
        }
        if let handler = self.messageHandlers[subId] {
            handler(event)
        } else {
            SecureLogger.warning("⚠️ No handler for subscription \(subId)", category: .nostr)
        }
    }

    // Handle parsed non-EVENT messages on MainActor (state updates and handlers)
    private func handleParsedMessage(_ parsed: ParsedInbound, from relayUrl: String) {
        switch parsed {
        case .event:
            // Events flow through the serial inbound pipeline (precheck →
            // off-main signature verification → deliverVerifiedInboundEvent)
            // and never reach this fallback.
            assertionFailure("inbound EVENT bypassed the verified pipeline")
        case .eose(let subId):
            if var tracker = eoseTrackers[subId] {
                tracker.recordEOSE(from: relayUrl)
                if tracker.isComplete {
                    eoseTrackers.removeValue(forKey: subId)
                    tracker.callback()
                } else {
                    let shouldScheduleGrace = tracker.consumeGraceSchedule()
                    let epoch = tracker.epoch
                    eoseTrackers[subId] = tracker
                    if shouldScheduleGrace {
                        dependencies.scheduleAfter(TransportConfig.nostrSubscriptionEOSEGraceSeconds) { [weak self] in
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                guard let current = self.eoseTrackers[subId], current.epoch == epoch else { return }
                                self.eoseTrackers.removeValue(forKey: subId)
                                current.callback()
                            }
                        }
                    }
                }
            }
        case .ok(let eventId, let success, let reason):
            resolveConfirmedSend(eventID: eventId, relayURL: relayUrl, accepted: success)
            if success {
                _ = Self.removePendingGiftWrap(id: eventId)
                SecureLogger.debug("✅ Accepted id=\(eventId.prefix(16))… relay=\(relayUrl)", category: .nostr)
            } else {
                let isGiftWrap = Self.removePendingGiftWrap(id: eventId)
                if isGiftWrap {
                    SecureLogger.warning("📮 Rejected id=\(eventId.prefix(16))… relay=\(relayUrl) reason=\(reason)", category: .nostr)
                } else {
                    SecureLogger.error("📮 Rejected id=\(eventId.prefix(16))… relay=\(relayUrl) reason=\(reason)", category: .nostr)
                }
            }
        }
    }
    
    private func encodeEventMessage(_ event: NostrEvent) -> String? {
        let req = NostrRequest.event(event)
        do {
            let data = try encoder.encode(req)
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            SecureLogger.error("Failed to encode event: \(error)", category: .nostr)
            return nil
        }
    }

    private func sendEncodedToRelay(
        event: NostrEvent,
        encodedMessage: String,
        connection: NostrRelayConnectionProtocol,
        relayUrl: String,
        completion: ((Bool) -> Void)? = nil
    ) {
        SecureLogger.debug("📤 Send kind=\(event.kind) id=\(event.id.prefix(16))… relay=\(relayUrl)", category: .nostr)

        connection.send(.string(encodedMessage)) { [weak self] error in
            DispatchQueue.main.async {
                if let error = error {
                    SecureLogger.error("❌ Failed to send event to \(relayUrl): \(error)", category: .nostr)
                    completion?(false)
                } else {
                    // Update relay stats
                    if let index = self?.relayIndexByURL[relayUrl] {
                        self?.relayStates[index].messagesSent += 1
                    }
                    completion?(true)
                }
            }
        }
    }
    
    private func updateRelayStatus(_ url: String, isConnected: Bool, error: Error? = nil) {
        if let index = relayIndexByURL[url] {
            relayStates[index].isConnected = isConnected
            relayStates[index].lastError = error
            if isConnected {
                relayStates[index].reconnectAttempts = 0  // Reset on successful connection
                relayStates[index].nextReconnectTime = nil
            } else {
                relayStates[index].lastDisconnectedAt = dependencies.now()
            }
        }
        updateConnectionStatus()
        // If we just connected to this relay, flush any queued sends targeting it
        if isConnected {
            flushMessageQueue(for: url)
        }
    }
    
    private func updateConnectionStatus() {
        let nextConnected = relayStates.contains { $0.isConnected }
        if nextConnected != isConnected {
            isConnected = nextConnected
        }
        // Relay URLs are normalized before entries are created, so direct
        // set membership is sound.
        let nextDMConnected = relayStates.contains { $0.isConnected && defaultRelaySet.contains($0.url) }
        if nextDMConnected != isDMRelayConnected {
            isDMRelayConnected = nextDMConnected
        }
    }
    
    /// A relay that drops before sending EOSE must not stall initial-load
    /// callbacks; treat it as done and let the remaining relays (or the
    /// fallback timeout) drive completion.
    private func settleEOSETrackers(droppingRelay relayUrl: String) {
        for (id, var tracker) in eoseTrackers where tracker.tracks(relayURL: relayUrl) {
            tracker.dropRelay(relayUrl)
            if tracker.isComplete {
                eoseTrackers.removeValue(forKey: id)
                tracker.callback()
            } else {
                eoseTrackers[id] = tracker
            }
        }
    }

    /// Whether any of `relayUrls` currently holds a live connection. Lets
    /// subscribers distinguish "loaded, empty" from "never reached a relay"
    /// when an EOSE fallback fires.
    func isAnyRelayConnected(among relayUrls: [String]) -> Bool {
        for rawURL in relayUrls {
            let url = NostrRelayURL.normalized(rawURL) ?? rawURL
            if let index = relayIndexByURL[url], relayStates[index].isConnected {
                return true
            }
        }
        return false
    }

    /// Marks the REQ as delivered to `relayUrl`: EOSE completion now waits on
    /// this relay instead of the never-connected remainder.
    private func markEOSESubscribed(id: String, relayUrl: String) {
        guard var tracker = eoseTrackers[id],
              tracker.markSubscribed(relayURL: relayUrl) else { return }
        eoseTrackers[id] = tracker
    }

    private func handleDisconnection(
        relayUrl: String,
        error: Error,
        connection: NostrRelayConnectionProtocol? = nil
    ) {
        if let connection, connections[relayUrl] !== connection { return }
        connections.removeValue(forKey: relayUrl)
        idleTeardownTokens.removeValue(forKey: relayUrl)
        cancelKeepaliveTask(for: relayUrl)
        teardownRelayInboundPipeline(for: relayUrl)
        subscriptions.removeValue(forKey: relayUrl)
        let awaitingConfirmation = confirmedSends.compactMap { eventID, state in
            state.awaitingRelays.contains(relayUrl) ? eventID : nil
        }
        for eventID in awaitingConfirmation {
            resolveConfirmedSend(eventID: eventID, relayURL: relayUrl, accepted: false)
        }
        let hadErrorBefore = relayIndexByURL[relayUrl].map { relayStates[$0].lastError != nil } ?? false
        updateRelayStatus(relayUrl, isConnected: false, error: error)
        settleEOSETrackers(droppingRelay: relayUrl)
        // If networking is disallowed, do not schedule reconnection
        if !dependencies.activationAllowed() {
            return
        }
        
        // Check if this is a DNS or (direct-mode) handshake error; treat as permanent
        let ns = error as NSError
        if backoffPolicy.isPermanentDisconnectError(error, viaTor: shouldUseTor) {
            if let index = relayIndexByURL[relayUrl] {
                if !hadErrorBefore {
                    SecureLogger.warning("Nostr relay permanent failure for \(relayUrl) - not retrying (code=\(ns.code))", category: .nostr)
                }
                relayStates[index].lastError = error
                relayStates[index].reconnectAttempts = maxReconnectAttempts
                relayStates[index].nextReconnectTime = nil
            }
            pendingSubscriptions[relayUrl] = nil
            return
        }
        
        // Implement exponential backoff for non-DNS errors
        guard let index = relayIndexByURL[relayUrl] else { return }
        
        relayStates[index].reconnectAttempts += 1
        
        // Stop attempting after max attempts
        if relayStates[index].reconnectAttempts >= maxReconnectAttempts {
            SecureLogger.warning("Max reconnection attempts (\(maxReconnectAttempts)) reached for \(relayUrl)", category: .nostr)
            return
        }
        
        // Calculate backoff interval with ±jitterRatio random jitter so relays
        // that dropped together don't all reconnect at the same instant.
        let (baseBackoffInterval, backoffInterval) = backoffPolicy.backoffInterval(
            forAttempt: relayStates[index].reconnectAttempts,
            jitterUnit: dependencies.jitterUnit()
        )

        let nextReconnectTime = dependencies.now().addingTimeInterval(backoffInterval)
        relayStates[index].nextReconnectTime = nextReconnectTime

        // Reconnects are bounded by maxReconnectAttempts and exponentially
        // backed off, so this is low-frequency: plain debug, no sampling.
        SecureLogger.debug(
            "🔄 Reconnect \(relayUrl) in \(String(format: "%.1f", backoffInterval))s (base \(String(format: "%.1f", baseBackoffInterval))s, attempt \(relayStates[index].reconnectAttempts)/\(maxReconnectAttempts))",
            category: .nostr
        )

        // Schedule reconnection with exponential backoff
        let gen = connectionGeneration
        dependencies.scheduleAfter(backoffInterval) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                // Ignore stale scheduled reconnects from a previous generation
                guard gen == self.connectionGeneration else { return }
                // Check if we should still reconnect (relay might have been removed)
                if self.relayIndexByURL[relayUrl] != nil {
                    self.connectToRelay(relayUrl)
                }
            }
        }
    }
    
    // MARK: - Public Utility Methods
    
    /// Manually retry connection to a specific relay
    func retryConnection(to relayUrl: String) {
        let normalizedRelayUrl = NostrRelayURL.normalized(relayUrl) ?? relayUrl
        guard let index = relayIndexByURL[normalizedRelayUrl] else { return }
        
        // Reset reconnection attempts and mark disconnected until the new
        // socket completes its ping handshake so writes never race onto an
        // unverified socket and durable subscriptions replay cleanly.
        relayStates[index].isConnected = false
        relayStates[index].reconnectAttempts = 0
        relayStates[index].nextReconnectTime = nil
        relayStates[index].lastError = nil
        subscriptions.removeValue(forKey: normalizedRelayUrl)
        idleTeardownTokens.removeValue(forKey: normalizedRelayUrl)
        cancelKeepaliveTask(for: normalizedRelayUrl)
        let awaitingConfirmation = confirmedSends.compactMap { eventID, state in
            state.awaitingRelays.contains(normalizedRelayUrl) ? eventID : nil
        }
        for eventID in awaitingConfirmation {
            resolveConfirmedSend(eventID: eventID, relayURL: normalizedRelayUrl, accepted: false)
        }
        
        // Disconnect if connected
        if let connection = connections[normalizedRelayUrl] {
            connection.cancel(with: .goingAway, reason: nil)
            connections.removeValue(forKey: normalizedRelayUrl)
            teardownRelayInboundPipeline(for: normalizedRelayUrl)
        }
        updateConnectionStatus()

        // Attempt immediate reconnection
        connectToRelay(normalizedRelayUrl)
    }
    
    /// Get detailed status for all relays
    func getRelayStatuses() -> [(url: String, isConnected: Bool, reconnectAttempts: Int, nextReconnectTime: Date?)] {
        return relayStates.map { relay in
            (url: relay.url, 
             isConnected: relay.isConnected, 
             reconnectAttempts: relay.reconnectAttempts,
             nextReconnectTime: relay.nextReconnectTime)
        }
    }

    #if DEBUG
    var debugPendingMessageQueueCount: Int {
        messageQueue.count
    }

    func debugPendingSubscriptionCount(for relayUrl: String) -> Int {
        pendingSubscriptions[relayUrl]?.count ?? 0
    }

    func debugPendingSubscriptionIDs(for relayUrl: String) -> Set<String> {
        guard let map = pendingSubscriptions[relayUrl] else { return [] }
        return Set(map.keys)
    }

    var debugMessageHandlerCount: Int {
        messageHandlers.count
    }

    var debugSubscriptionRequestCount: Int {
        subscriptionRequestState.count
    }

    var debugPendingEOSECallbackCount: Int {
        pendingEOSECallbacks.count
    }

    var debugDuplicateInboundEventDropCount: Int {
        inboundRouter.totalDuplicateInboundEventDropCount
    }

    func debugDuplicateInboundEventDropCount(forSubscriptionID subscriptionID: String) -> Int {
        inboundRouter.duplicateInboundEventDropCount(forSubscriptionID: subscriptionID)
    }

    func debugFlushMessageQueue() {
        flushMessageQueue(for: nil)
    }

    func debugScheduleKeepalivePing(for relayUrl: String, intervalSeconds: TimeInterval) {
        let normalized = NostrRelayURL.normalized(relayUrl) ?? relayUrl
        guard let connection = connections[normalized] else { return }
        scheduleKeepalivePing(
            for: normalized,
            connection: connection,
            generation: connectionGeneration,
            intervalSeconds: intervalSeconds,
            ignoreTestGuard: true
        )
    }
    #endif
    
    /// Reset all relay connections
    func resetAllConnections() {
        disconnect()
        // New generation begins now
        connectionGeneration &+= 1
        
        // Reset all relay states
        for index in relayStates.indices {
            relayStates[index].reconnectAttempts = 0
            relayStates[index].nextReconnectTime = nil
            relayStates[index].lastError = nil
        }
        
        // Reconnect
        connect()
    }

    // MARK: - Failure classification
    private func isPermanentlyFailed(_ url: String) -> Bool {
        guard let index = relayIndexByURL[url] else { return false }
        let r = relayStates[index]
        return backoffPolicy.isPermanentlyFailed(
            reconnectAttempts: r.reconnectAttempts,
            lastError: r.lastError,
            lastDisconnectedAt: r.lastDisconnectedAt,
            now: dependencies.now(),
            viaTor: shouldUseTor
        )
    }
}
