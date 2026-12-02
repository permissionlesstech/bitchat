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
    static let pendingGiftWrapTracker = NostrPendingGiftWrapTracker(capacity: 512)
    static var pendingGiftWrapIDs: Set<String> { pendingGiftWrapTracker.ids }
    static var pendingGiftWrapOrder: [String] { pendingGiftWrapTracker.order }
    static func registerPendingGiftWrap(id: String) {
        pendingGiftWrapTracker.register(id: id)
    }
    static func removePendingGiftWrap(id: String) -> Bool {
        pendingGiftWrapTracker.remove(id: id)
    }
    static func clearPendingGiftWraps() {
        pendingGiftWrapTracker.clear()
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
    nonisolated static let builtInRelays = [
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
    var defaultRelays: [String] = []
    var defaultRelaySet: Set<String> = []

    func reloadDefaultRelays() {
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
    var relayStates: [Relay] = []
    var relayIndexByURL: [String: Int] = [:]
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

    func appendRelayIfMissing(_ url: String) {
        guard relayIndexByURL[url] == nil else { return }
        relayIndexByURL[url] = relayStates.count
        relayStates.append(Relay(url: url))
    }

    func removeRelays(in urls: Set<String>) {
        guard !urls.isEmpty else { return }
        relayStates.removeAll { urls.contains($0.url) }
        relayIndexByURL.removeAll(keepingCapacity: true)
        for (idx, relay) in relayStates.enumerated() {
            relayIndexByURL[relay.url] = idx
        }
        inboundRouter.dropRelayReceivedCounts(for: urls)
    }
    @Published var isConnected = false
    /// Whether a relay that carries private messages is connected. DMs
    /// target the default (gift-wrap-capable) relay set, so a connected
    /// geohash/custom relay alone must not count — sends would still queue.
    @Published var isDMRelayConnected = false
    
    let dependencies: NostrRelayManagerDependencies
    var allowDefaultRelays: Bool = false
    var hasMutualFavorites: Bool = false
    var hasLocationPermission: Bool = false
    var hasNostrGroups: Bool = false
    var connections: [String: NostrRelayConnectionProtocol] = [:]
    var subscriptions: [String: Set<String>] = [:] // relay URL -> active subscription IDs
    // Not-yet-flushed REQs per relay, bounded by a per-relay cap (oldest by
    // insertion order evicted) and an age sweep on connect attempts. Dicts are
    // unordered, so each entry carries an insertion sequence and queue time.
    struct PendingSubscription {
        let messageString: String // encoded REQ JSON
        let queuedAt: Date
        let sequence: UInt64
    }
    var pendingSubscriptions: [String: [String: PendingSubscription]] = [:] // relay URL -> (subscription id -> pending REQ)
    var pendingSubscriptionSequence: UInt64 = 0
    var messageHandlers: [String: (NostrEvent) -> Void] = [:]
    var inboundEventLogCount = 0
    // Coalesce duplicate subscribe requests for the same id within a short window.
    let subscribeCoalesceInterval: TimeInterval = 1.0
    var subscribeCoalesce: [String: Date] = [:]
    var pendingTorConnectionURLs = Set<String>()
    var awaitingTorForConnections = false
    var torReadyWaitAttempts = 0
    var cancellables = Set<AnyCancellable>()

    struct SubscriptionRequestState: Equatable {
        let messageString: String
        var relayURLs: Set<String>
        let usesDefaultRelays: Bool
    }
    var subscriptionRequestState: [String: SubscriptionRequestState] = [:]

    // Track EOSE per subscription to signal when initial stored events are
    // done. Completion is scoped to relays the REQ actually reached: targets
    // still mid-connect must not hold the callback hostage until the fallback
    // timer (a dead relay of five used to pin "loading" for the full 10s).
    var eoseTrackers: [String: NostrRelayEOSETracker] = [:]
    var eoseTrackerEpoch = 0
    struct ParkedEOSECallback {
        let epoch: Int
        let callback: () -> Void
    }
    var pendingEOSECallbacks: [String: ParkedEOSECallback] = [:]
    
    // Message queue for reliability
    // Pending sends held only for relays that are not yet connected.
    struct PendingSend {
        var event: NostrEvent
        var pendingRelays: Set<String>
        var encodedMessage: String? = nil
        var requiresLocationAuthorization: Bool
    }
    var messageQueue: [PendingSend] = []
    /// Non-queued sends whose callers require relay durability. A WebSocket
    /// write only proves bytes left this process; NIP-01 `OK` is the relay's
    /// accept/reject acknowledgment.
    struct ConfirmedSendState {
        let token: UUID
        let event: NostrEvent
        let encodedMessage: String
        var awaitingRelays: Set<String>
        var deferredRelays: Set<String>
        let completion: (Bool) -> Void
    }
    var confirmedSends: [String: ConfirmedSendState] = [:]
    // Total pending sends dropped at the queue cap; drives the sampled
    // overflow warning (first + every Nth drop).
    var pendingSendDropCount = 0
    let encoder = JSONEncoder()
    var shouldUseTor: Bool { dependencies.userTorEnabled() }
    
    // Exponential backoff & failure classification policy
    let backoffPolicy: NostrRelayBackoffPolicy = .default
    var maxReconnectAttempts: Int { backoffPolicy.maxReconnectAttempts }
    
    // Bump generation to invalidate scheduled reconnects when we reset/disconnect
    var connectionGeneration: Int = 0
    /// Per-relay cancellation tokens for scheduled idle teardowns of non-default relays.
    var idleTeardownTokens: [String: UUID] = [:]
    /// Per-relay keepalive ping tasks so silently dead Tor circuits / half-open
    /// mobile TCP sockets are detected without polluting `dependencies.scheduleAfter`.
    var keepaliveTasks: [String: Task<Void, Never>] = [:]
    /// Per-relay tokens invalidating in-flight keepalive ping callbacks when cancelled.
    var keepaliveTokens: [String: UUID] = [:]
    /// Per-relay initial connect timeout tasks so wedged SOCKS5/WebSocket
    /// handshakes cannot leave `connections[url]` occupied forever.
    var connectTimeoutTasks: [String: Task<Void, Never>] = [:]
    /// Initial handshake + ping deadline before treating a connect attempt as
    /// timed out. Mutable internally so unit tests can exercise timeout paths
    /// without real 20s waits.
    var connectPingTimeoutSeconds: TimeInterval = NostrRelayManager.defaultConnectPingTimeoutSeconds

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
    let inboundRouter = InboundFrameRouter()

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
    func ensureRelayInboundPipeline(for relayUrl: String, connectionID: ObjectIdentifier) {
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
    func teardownRelayInboundPipeline(for relayUrl: String) {
        inboundRouter.finishPipeline(for: relayUrl)
    }

    func teardownAllRelayInboundPipelines(cancelTasks: Bool = false) {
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
        cancelAllConnectTimeoutTasks()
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
        cancelAllConnectTimeoutTasks()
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

    func markRelaySocketsClosed(resetState: Bool) {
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

        let connectedRelaySet = Set(connectedTargets.map(\.0))
        let deferredRelays = Set(targetRelays.filter { !isPermanentlyFailed($0) }).subtracting(connectedRelaySet)

        let token = UUID()
        let eventID = event.id
        if let replaced = confirmedSends.removeValue(forKey: eventID) {
            replaced.completion(false)
        }
        confirmedSends[eventID] = ConfirmedSendState(
            token: token,
            event: event,
            encodedMessage: encodedMessage,
            awaitingRelays: connectedRelaySet,
            deferredRelays: deferredRelays,
            completion: completion
        )
        dependencies.scheduleAfter(TransportConfig.nostrConfirmedSendAckTimeoutSeconds) { [weak self] in
            Task { @MainActor [weak self] in
                self?.timeoutConfirmedSend(eventID: eventID, token: token)
            }
        }

        if !deferredRelays.isEmpty {
            // Bring up remaining target relays so they can receive the gift
            // wrap once confirmed instead of stranding DMs on a single relay.
            ensureConnections(to: Array(deferredRelays))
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

    func resolveConfirmedSend(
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
            fanOutConfirmedEventToDeferredRelays(state)
            state.completion(true)
        } else if state.awaitingRelays.isEmpty {
            confirmedSends.removeValue(forKey: eventID)
            state.completion(false)
        } else {
            confirmedSends[eventID] = state
        }
    }

    /// Fans out a relay-confirmed event to any remaining target relays that were
    /// still connecting when `sendEventImmediately` fired, preventing DMs from
    /// being stranded on whichever single relay happened to connect first.
    private func fanOutConfirmedEventToDeferredRelays(_ state: ConfirmedSendState) {
        guard !state.deferredRelays.isEmpty else { return }
        let allowed = Set(allowedRelayList(from: Array(state.deferredRelays)).filter { !isPermanentlyFailed($0) })
        guard !allowed.isEmpty else { return }

        var stillPending = Set<String>()
        for relayUrl in allowed {
            if let connection = connectedConnection(for: relayUrl) {
                sendEncodedToRelay(
                    event: state.event,
                    encodedMessage: state.encodedMessage,
                    connection: connection,
                    relayUrl: relayUrl
                )
            } else {
                stillPending.insert(relayUrl)
            }
        }
        if !stillPending.isEmpty {
            enqueuePendingSend(
                state.event,
                pendingRelays: stillPending,
                requiresLocationAuthorization: false
            )
        }
    }

    func timeoutConfirmedSend(eventID: String, token: UUID) {
        guard let state = confirmedSends[eventID], state.token == token else { return }
        confirmedSends.removeValue(forKey: eventID)
        // A confirmed send that timed out with no NIP-01 OK may have hit a
        // silently dead / half-open Tor circuit or mobile socket. Probe the
        // silent relay(s) immediately instead of waiting for the 45s keepalive.
        if !TestEnvironment.isRunningTests {
            let gen = connectionGeneration
            for relayUrl in state.awaitingRelays {
                guard let connection = connectedConnection(for: relayUrl) else { continue }
                let probeToken = UUID()
                cancelKeepaliveTask(for: relayUrl)
                keepaliveTokens[relayUrl] = probeToken
                sendKeepalivePing(
                    for: relayUrl,
                    connection: connection,
                    generation: gen,
                    token: probeToken,
                    intervalSeconds: Self.keepalivePingIntervalSeconds,
                    ignoreTestGuard: false
                )
            }
        }
        state.completion(false)
    }

    func enqueuePendingSend(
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
    func flushMessageQueue(for relayUrl: String? = nil) {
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

    func connectedConnection(for relayUrl: String) -> NostrRelayConnectionProtocol? {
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
        let now = dependencies.now()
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

            // Only coalesce rapid duplicate subscribe requests when the requested
            // filter and relay set are identical — never drop a genuine filter or
            // relay-set update.
            let isIdenticalRequest = subscriptionRequestState[id] == requestState
            let withinCoalesceWindow = subscribeCoalesce[id].map { now.timeIntervalSince($0) < subscribeCoalesceInterval } ?? false
            if isIdenticalRequest && (withinCoalesceWindow || subscriptionStateExists(id: id, requestState: requestState)) {
                messageHandlers[id] = handler
                if eoseTrackers[id] == nil && pendingEOSECallbacks[id] == nil {
                    onEOSE?()
                }
                return
            }
            subscribeCoalesce[id] = now
            messageHandlers[id] = handler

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
                // Clear coalesce timestamp so an immediate retry after
                // `allowDefaultRelays` opens or relays recover is not dropped.
                subscribeCoalesce.removeValue(forKey: id)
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

    func applyDefaultRelayPolicy(force: Bool = false) {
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
    func dropRelays(_ urls: Set<String>, pruneSubscriptionIntent: Bool = true) {
        guard !urls.isEmpty else { return }
        for url in urls {
            idleTeardownTokens.removeValue(forKey: url)
            cancelConnectTimeoutTask(for: url)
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
    func attachAddedDefaultRelaysToSubscriptions(_ added: Set<String>) {
        guard !added.isEmpty else { return }
        for (id, var state) in subscriptionRequestState where state.usesDefaultRelays {
            state.relayURLs.formUnion(added)
            subscriptionRequestState[id] = state
            for url in added {
                queuePendingSubscription(id: id, messageString: state.messageString, for: url)
            }
        }
    }

    func allowedRelayList(from urls: [String]) -> [String] {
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

    func hasPendingMessages(for relayUrl: String) -> Bool {
        return messageQueue.contains { $0.pendingRelays.contains(relayUrl) }
    }

    func isRelayIdle(_ relayUrl: String) -> Bool {
        let hasActiveSubs = !(subscriptions[relayUrl]?.isEmpty ?? true)
        let hasPendingSubs = !(pendingSubscriptions[relayUrl]?.isEmpty ?? true)
        let hasConfirmedSends = confirmedSends.values.contains {
            $0.awaitingRelays.contains(relayUrl) || $0.deferredRelays.contains(relayUrl)
        }
        return !hasActiveSubs && !hasPendingSubs && !hasConfirmedSends && !hasPendingMessages(for: relayUrl)
    }

    func scheduleIdleTeardownIfUnused(for relayUrl: String) {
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
    
}
