import BitLogger
import Combine
import Foundation
import Observation
import os
import Tor

/// Composite key isolating Nostr WebSocket connections by both canonical relay
/// URL and Tor SOCKS5 stream-isolation context (`.nostrDM`, `.nostrGeo(...)`,
/// `.nostrCourier`, etc.) so permanent account DMs, per-geohash channels/DMs,
/// and throwaway courier drops never share a WebSocket or Tor exit circuit.
struct RelayPoolKey: Hashable, Sendable {
    let url: String
    let context: TorURLSession.IsolationContext

    init(url: String, context: TorURLSession.IsolationContext = .nostrDM) {
        self.url = url
        self.context = context
    }

    var pipelineKey: String {
        context == .nostrDM ? url : "\(context.rawValue)|\(url)"
    }
}

/// Manages WebSocket connections to Nostr relays
@Observable
@MainActor
final class NostrRelayManager {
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
        var isolationContext: TorURLSession.IsolationContext = .nostrDM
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
    @ObservationIgnored var defaultRelays: [String] = []
    @ObservationIgnored var defaultRelaySet: Set<String> = []

    /// False while network activation is blocked; `sendEvent` then drops events.
    var isNetworkActivationAllowed: Bool { dependencies.activationAllowed() }

    func reloadDefaultRelays() {
        var seen = Set<String>()
        defaultRelays = (Self.builtInRelays + dependencies.customRelays())
            .compactMap { NostrRelayURL.normalized($0) }
            .filter { seen.insert($0).inserted }
        defaultRelaySet = Set(defaultRelays)
    }

    // Kept `@ObservationIgnored`: no UI observes `relays`, and mutating per-relay
    // packet counters (`messagesReceived`/`messagesSent`) on every frame must
    // not churn observation tracking on the main actor.
    @ObservationIgnored var relayStates: [Relay] = []
    @ObservationIgnored var relayIndexByKey: [RelayPoolKey: Int] = [:]
    @ObservationIgnored var knownNormalizedURLs = Set<String>()
    var relays: [Relay] {
        let receivedCounts = inboundRouter.receivedCountsSnapshot()
        guard !receivedCounts.isEmpty else { return relayStates }
        return relayStates.map { relay in
            let key = RelayPoolKey(url: relay.url, context: relay.isolationContext)
            guard let count = receivedCounts[key.pipelineKey], count != relay.messagesReceived else {
                return relay
            }
            var copy = relay
            copy.messagesReceived = count
            return copy
        }
    }

    func appendRelayIfMissing(_ key: RelayPoolKey) {
        guard relayIndexByKey[key] == nil else { return }
        relayIndexByKey[key] = relayStates.count
        knownNormalizedURLs.insert(key.url)
        relayStates.append(Relay(url: key.url, isolationContext: key.context))
    }

    func removeRelayPools(in keys: Set<RelayPoolKey>) {
        guard !keys.isEmpty else { return }
        relayStates.removeAll { keys.contains(RelayPoolKey(url: $0.url, context: $0.isolationContext)) }
        relayIndexByKey.removeAll(keepingCapacity: true)
        knownNormalizedURLs.removeAll(keepingCapacity: true)
        for (idx, relay) in relayStates.enumerated() {
            let key = RelayPoolKey(url: relay.url, context: relay.isolationContext)
            relayIndexByKey[key] = idx
            knownNormalizedURLs.insert(relay.url)
        }
        inboundRouter.dropRelayReceivedCounts(for: Set(keys.map(\.pipelineKey)))
    }

    var isConnected = false
    /// Whether a relay that carries private messages in the `.nostrDM` pool is
    /// connected. DMs target the default (gift-wrap-capable) relay set on
    /// `.nostrDM`, so a connected geohash/courier/custom relay alone must not count.
    var isDMRelayConnected = false
    /// Whether a default relay in the `.nostrFeed` pool is connected. These
    /// pools open on demand and close when idle, so a connected `.nostrDM`
    /// relay says nothing about them.
    var isFeedRelayConnected = false

    @ObservationIgnored let dependencies: NostrRelayManagerDependencies
    @ObservationIgnored var allowDefaultRelays: Bool = false
    @ObservationIgnored private let defaultRelayPolicySubject = PassthroughSubject<Bool, Never>()
    var defaultRelayPolicyPublisher: AnyPublisher<Bool, Never> {
        defaultRelayPolicySubject.eraseToAnyPublisher()
    }
    @ObservationIgnored var hasMutualFavorites: Bool = false
    @ObservationIgnored var hasLocationPermission: Bool = false
    @ObservationIgnored var hasNostrGroups: Bool = false
    @ObservationIgnored var hasFollowedAuthors: Bool = false
    @ObservationIgnored var connections: [RelayPoolKey: NostrRelayConnectionProtocol] = [:]
    /// Per-context live connection count for dynamic `.nostrGeo` pools so
    /// `syncActiveGeohashContexts` runs in O(activeGeoContexts) instead of
    /// scanning all `connections.keys` on every socket open/close.
    @ObservationIgnored private var activeGeohashContextCounts: [TorURLSession.IsolationContext: Int] = [:]
    @ObservationIgnored var subscriptions: [RelayPoolKey: Set<String>] = [:] // pool key -> active subscription IDs
    struct PendingSubscription {
        let messageString: String // encoded REQ JSON
        let queuedAt: Date
        let sequence: UInt64
    }
    @ObservationIgnored var pendingSubscriptions: [RelayPoolKey: [String: PendingSubscription]] = [:] // pool key -> (subscription id -> pending REQ)
    @ObservationIgnored var pendingSubscriptionSequence: UInt64 = 0
    @ObservationIgnored var messageHandlers: [String: (NostrEvent) -> Void] = [:]
    @ObservationIgnored var inboundEventLogCount = 0
    // Coalesce duplicate subscribe requests for the same id within a short window.
    @ObservationIgnored let subscribeCoalesceInterval: TimeInterval = 1.0
    @ObservationIgnored var subscribeCoalesce: [String: Date] = [:]
    @ObservationIgnored var pendingTorConnectionKeys = Set<RelayPoolKey>()
    @ObservationIgnored var awaitingTorForConnections = false
    @ObservationIgnored var torReadyWaitAttempts = 0
    @ObservationIgnored var cancellables = Set<AnyCancellable>()

    struct SubscriptionRequestState: Equatable {
        let messageString: String
        var relayURLs: Set<String>
        let usesDefaultRelays: Bool
        let isolationContext: TorURLSession.IsolationContext
    }
    @ObservationIgnored var subscriptionRequestState: [String: SubscriptionRequestState] = [:]

    @ObservationIgnored var eoseTrackers: [String: NostrRelayEOSETracker] = [:]
    @ObservationIgnored var eoseTrackerEpoch = 0
    struct ParkedEOSECallback {
        let epoch: Int
        let allowsEOSEGrace: Bool
        var callback: () -> Void
    }
    @ObservationIgnored var pendingEOSECallbacks: [String: ParkedEOSECallback] = [:]

    // Bounded lookup from derived per-geohash Nostr pubkey hex -> canonical geohash
    // so outbound Geohash DMs & ACKs route on `.nostrGeo(geohash)` instead of `.nostrDM`.
    private static let derivedGeohashIdentityCap = 128
    @ObservationIgnored private var geohashByDerivedPubkeyHex: [String: String] = [:]
    @ObservationIgnored private var derivedPubkeyInsertionOrder: [String] = []

    func recordDerivedGeohashIdentity(pubkeyHex: String, geohash: String) {
        let normPub = pubkeyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normGeo = geohash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normPub.isEmpty, !normGeo.isEmpty else { return }
        if geohashByDerivedPubkeyHex[normPub] == nil {
            derivedPubkeyInsertionOrder.append(normPub)
            while derivedPubkeyInsertionOrder.count > Self.derivedGeohashIdentityCap {
                let evicted = derivedPubkeyInsertionOrder.removeFirst()
                geohashByDerivedPubkeyHex.removeValue(forKey: evicted)
            }
        }
        geohashByDerivedPubkeyHex[normPub] = normGeo
    }

    func geohash(forDerivedPubkeyHex pubkeyHex: String) -> String? {
        geohashByDerivedPubkeyHex[pubkeyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    // Message queue for reliability
    struct PendingSend {
        var event: NostrEvent
        var pendingPools: Set<RelayPoolKey>
        var encodedMessage: String? = nil
        var requiresLocationAuthorization: Bool
        var enqueuedAt: Date
        var retryCountByPool: [RelayPoolKey: Int] = [:]
    }
    @ObservationIgnored var messageQueue: [PendingSend] = []

    struct FireAndForgetWriteKey: Hashable {
        let eventID: String
        let poolKey: RelayPoolKey

        static func == (lhs: FireAndForgetWriteKey, rhs: FireAndForgetWriteKey) -> Bool {
            lhs.eventID == rhs.eventID && lhs.poolKey == rhs.poolKey
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(eventID)
            hasher.combine(poolKey)
        }
    }

    struct InFlightFireAndForgetWrite {
        let token: UUID
        let connectionID: ObjectIdentifier
        let event: NostrEvent
        let encodedMessage: String
        let poolKey: RelayPoolKey
        let requiresLocationAuthorization: Bool
        let enqueuedAt: Date
        let retryCount: Int
    }
    @ObservationIgnored var inFlightFireAndForgetWrites: [FireAndForgetWriteKey: InFlightFireAndForgetWrite] = [:]

    /// Non-queued sends whose callers require relay durability via NIP-01 `OK`.
    struct ConfirmedSendState {
        let token: UUID
        let event: NostrEvent
        var awaitingPools: Set<RelayPoolKey>
        var awaitingConnectPools: Set<RelayPoolKey>
        var pendingOKCountByPool: [RelayPoolKey: Int]
        // A replaced attempt's unfinished writes can still fail locally. Track
        // their callbacks separately from relay OKs, which only carry an event ID.
        var pendingWriteTokensByPool: [RelayPoolKey: Set<UUID>]
        var completion: ((Bool) -> Void)?
    }
    @ObservationIgnored var confirmedSends: [String: ConfirmedSendState] = [:]
    @ObservationIgnored var pendingSendDropCount = 0
    @ObservationIgnored let encoder = JSONEncoder()
    var shouldUseTor: Bool { dependencies.userTorEnabled() }

    // Exponential backoff & failure classification policy
    @ObservationIgnored let backoffPolicy: NostrRelayBackoffPolicy = .default
    var maxReconnectAttempts: Int { backoffPolicy.maxReconnectAttempts }

    // Bump generation to invalidate scheduled reconnects when we reset/disconnect
    @ObservationIgnored var connectionGeneration: Int = 0
    /// Per-pool cancellation tokens for scheduled idle teardowns of non-standing relays.
    @ObservationIgnored var idleTeardownTokens: [RelayPoolKey: UUID] = [:]
    enum KeepalivePhase {
        case sleeping
        case awaitingPong
    }

    struct KeepaliveState {
        let token: UUID
        let connection: NostrRelayConnectionProtocol
        let generation: Int
        var phase: KeepalivePhase
        var task: Task<Void, Never>?
    }

    /// Per-pool keepalive sleep/pong-timeout state and cancellation tokens.
    @ObservationIgnored var keepalives: [RelayPoolKey: KeepaliveState] = [:]
    /// Controls background and send-timeout keepalive probing; disabled by default
    /// under XCTest so `dependencies.scheduleAfter` assertions stay isolated unless
    /// a test opts in.
    @ObservationIgnored var isKeepaliveEnabled: Bool = !TestEnvironment.isRunningTests
    @ObservationIgnored var keepaliveIntervalSeconds: TimeInterval = NostrRelayManager.defaultKeepalivePingIntervalSeconds
    @ObservationIgnored var keepalivePongTimeoutSeconds: TimeInterval = NostrRelayManager.defaultKeepalivePongTimeoutSeconds
    /// Per-pool initial connect timeout tasks.
    @ObservationIgnored var connectTimeoutTasks: [RelayPoolKey: Task<Void, Never>] = [:]
    /// Initial handshake + ping deadline before treating a connect attempt as timed out.
    @ObservationIgnored var connectPingTimeoutSeconds: TimeInterval = NostrRelayManager.defaultConnectPingTimeoutSeconds
    /// Tracks standing `.nostrDM` pools that failed in the current Tor circuit
    /// wave so we rotate the `.nostrDM` circuit once all attempts in a wave fail.
    @ObservationIgnored var dmTorFailedPoolsInCurrentWave = Set<RelayPoolKey>()
    /// Consecutive full `.nostrDM` relay failure waves over Tor while no DM
    /// relay is connected; reaching the threshold triggers an Arti restart to
    /// recover silently blackholed guard connections.
    @ObservationIgnored var dmTorFailedWaveCount: Int = 0
    /// Rate-limits automatic Arti restarts triggered by consecutive all-DM-relay
    /// failures while Tor still reports ready.
    @ObservationIgnored var lastStalledTorRestartAt: Date? = nil
    /// Stalled-Tor restarts since a DM relay last connected. Each one doubles
    /// the wait before the next, so a relay-side block cannot keep Arti in a
    /// fixed restart loop.
    @ObservationIgnored var consecutiveStalledTorRestarts: Int = 0
    /// Rate-limits immediate reconnect kicks triggered by outbound DM sends
    /// while no DM relay is connected or connecting.
    @ObservationIgnored var lastSendTriggeredRecoveryAt: Date? = nil

    enum RelaySecurityError: LocalizedError {
        case forgedSignatureFlood

        var errorDescription: String? {
            switch self {
            case .forgedSignatureFlood:
                return "Relay disconnected after exceeding invalid signature strike threshold"
            }
        }
    }

    /// Per-pool rolling strike window and escalating cooldown state for relays
    /// sending events that fail BIP-340 Schnorr signature verification.
    struct InvalidSignatureStrikeState {
        var strikeTimestamps: [Date] = []
        var escalationCount: Int = 0
        var cooldownUntil: Date?
        var connectedAt: Date?
    }
    @ObservationIgnored var invalidSignatureStrikes: [RelayPoolKey: InvalidSignatureStrikeState] = [:]

    @ObservationIgnored let inboundRouter = InboundFrameRouter()
    @ObservationIgnored private let activeGeoContextsLock = OSAllocatedUnfairLock(initialState: Set<TorURLSession.IsolationContext>())
    @ObservationIgnored private let markSessionContextIdleOnDeinit: (@Sendable (TorURLSession.IsolationContext) -> Void)?

    convenience init() {
        self.init(dependencies: .live())
    }

    internal init(dependencies: NostrRelayManagerDependencies) {
        self.dependencies = dependencies
        self.markSessionContextIdleOnDeinit = dependencies.markSessionContextIdle
        hasMutualFavorites = dependencies.hasMutualFavorites()
        hasLocationPermission = dependencies.hasLocationPermission()
        hasNostrGroups = dependencies.hasNostrGroups()
        hasFollowedAuthors = dependencies.hasFollowedAuthors()
        reloadDefaultRelays()
        applyDefaultRelayPolicy(force: true)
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
                    self.inFlightFireAndForgetWrites = self.inFlightFireAndForgetWrites.filter {
                        !$0.value.requiresLocationAuthorization
                    }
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
        dependencies.hasFollowedAuthorsPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hasFollowed in
                guard let self = self else { return }
                if hasFollowed == self.hasFollowedAuthors { return }
                self.hasFollowedAuthors = hasFollowed
                self.applyDefaultRelayPolicy()
            }
            .store(in: &cancellables)
        dependencies.notificationCenter
            .publisher(for: NostrRelaySettings.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let previous = self.defaultRelaySet
                self.reloadDefaultRelays()
                let removed = previous.subtracting(self.defaultRelaySet)
                let added = self.defaultRelaySet.subtracting(previous)
                self.dropRelays(removed)
                self.attachAddedDefaultRelaysToSubscriptions(added)
                self.applyDefaultRelayPolicy(force: true)
            }
            .store(in: &cancellables)
        // Tear down sockets routed through the restarting Tor instance so relays
        // neither hold half-open SOCKS tasks across arti_stop() nor accrue
        // false reconnect-attempt penalties when those sockets close. Handle
        // synchronously when already on the main thread so `disconnect()` runs
        // before CFNetwork's async `invalidateAndCancel()` error callbacks.
        dependencies.notificationCenter
            .publisher(for: .TorWillRestart)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handleTorWillRestart()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.handleTorWillRestart()
                    }
                }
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
                      self.dependencies.activationAllowed(),
                      !self.shouldWaitForTorBeforeConnecting else { return }
                self.torReadyWaitAttempts = 0
                self.promoteAllPendingEOSECallbacks()
                let pending = Array(self.pendingTorConnectionKeys)
                self.pendingTorConnectionKeys.removeAll()
                self.awaitingTorForConnections = false
                if !pending.isEmpty {
                    self.connectToRelayPools(pending, shouldLog: true)
                }
                if !self.isConnected {
                    self.resetForNetworkRecovery()
                }
            }
            .store(in: &cancellables)
    }

    deinit {
        inboundRouter.finishAll()
        let leftover = activeGeoContextsLock.withLock { contexts -> Set<TorURLSession.IsolationContext> in
            let snapshot = contexts
            contexts.removeAll()
            return snapshot
        }
        for context in leftover {
            markSessionContextIdleOnDeinit?(context)
        }
    }

    func storeConnection(_ connection: NostrRelayConnectionProtocol, for poolKey: RelayPoolKey) {
        let hadExisting = connections.updateValue(connection, forKey: poolKey) != nil
        if !hadExisting, poolKey.context.isDynamicGeohash {
            activeGeohashContextCounts[poolKey.context, default: 0] += 1
        }
    }

    @discardableResult
    func removeConnection(for poolKey: RelayPoolKey) -> NostrRelayConnectionProtocol? {
        guard let removed = connections.removeValue(forKey: poolKey) else { return nil }
        if poolKey.context.isDynamicGeohash {
            let remaining = (activeGeohashContextCounts[poolKey.context] ?? 1) - 1
            if remaining <= 0 {
                activeGeohashContextCounts.removeValue(forKey: poolKey.context)
            } else {
                activeGeohashContextCounts[poolKey.context] = remaining
            }
        }
        return removed
    }

    func removeAllConnections() {
        connections.removeAll()
        activeGeohashContextCounts.removeAll()
    }

    /// Synchronizes active `.nostrGeo` contexts with `TorURLSession` so live
    /// WebSocket pools are never evicted by the idle LRU cap while subscribed.
    func syncActiveGeohashContexts(including extraContext: TorURLSession.IsolationContext? = nil) {
        var nextActive = Set(activeGeohashContextCounts.keys)
        if let extraContext, extraContext.isDynamicGeohash {
            nextActive.insert(extraContext)
        }
        let desiredActive = nextActive
        let (newlyActive, newlyIdle) = activeGeoContextsLock.withLock { current -> (Set<TorURLSession.IsolationContext>, Set<TorURLSession.IsolationContext>) in
            if current == desiredActive {
                return ([], [])
            }
            let added = desiredActive.subtracting(current)
            let removed = current.subtracting(desiredActive)
            current = desiredActive
            return (added, removed)
        }
        for context in newlyActive {
            dependencies.markSessionContextActive?(context)
        }
        for context in newlyIdle {
            dependencies.markSessionContextIdle?(context)
        }
    }

    // MARK: - Stream Isolation Context Resolution

    /// Standing permanent account DM pool sockets stay open while `allowDefaultRelays`
    /// is active; every other pool (custom non-default URLs, `.nostrGeo`, `.nostrCourier`)
    /// reclaims idle sockets automatically.
    func isStandingDefaultPool(_ key: RelayPoolKey) -> Bool {
        key.context == .nostrDM && defaultRelaySet.contains(key.url)
    }

    /// Pools that must come back by themselves after the failure cooldown:
    /// the standing DM pools, and a default-relay `.nostrFeed` pool that a
    /// registered subscription still targets (the Home Feed follow request).
    /// An idle feed pool is not reopened.
    func recoversAfterFailureCooldown(_ key: RelayPoolKey) -> Bool {
        if isStandingDefaultPool(key) { return true }
        guard key.context == .nostrFeed, defaultRelaySet.contains(key.url) else { return false }
        return subscriptionRequestState.values.contains {
            $0.isolationContext == .nostrFeed && $0.relayURLs.contains(key.url)
        }
    }

    func resolveIsolationContext(
        explicit: TorURLSession.IsolationContext?,
        forEvent event: NostrEvent
    ) -> TorURLSession.IsolationContext {
        if let explicit { return explicit }
        if event.kind == NostrProtocol.EventKind.courierDrop.rawValue {
            return .nostrCourier
        }
        if let gTag = event.tags.first(where: { $0.count >= 2 && $0[0].lowercased() == "g" && !$0[1].isEmpty }) {
            return .nostrGeo(gTag[1])
        }
        if let rTag = event.tags.first(where: { $0.count >= 2 && $0[0].lowercased() == "r" && !$0[1].isEmpty }) {
            return .nostrGeo("bridge-\(rTag[1])")
        }
        return .nostrDM
    }

    func resolveIsolationContext(
        explicit: TorURLSession.IsolationContext?,
        forFilter filter: NostrFilter,
        encodedRequestData: Data
    ) -> TorURLSession.IsolationContext {
        if let explicit { return explicit }
        if filter.kinds?.contains(NostrProtocol.EventKind.courierDrop.rawValue) == true {
            return .nostrCourier
        }
        if filter.authors == nil,
           filter.kinds != [1059],
           filter.kinds != [NostrProtocol.EventKind.metadata.rawValue],
           let reqArray = try? JSONSerialization.jsonObject(with: encodedRequestData) as? [Any],
           reqArray.count >= 3,
           let filterDict = reqArray[2] as? [String: Any] {
            if let gValues = filterDict["#g"] as? [String],
               let firstGeo = gValues.first(where: { !$0.isEmpty }) {
                return .nostrGeo(firstGeo)
            }
            if let rValues = filterDict["#r"] as? [String],
               let firstCell = rValues.first(where: { !$0.isEmpty }) {
                return .nostrGeo("bridge-\(firstCell)")
            }
        }
        // Public reads keyed by author (Home Feed follow notes, kind-0 profile
        // lookups) get their own context, as geo channels, courier drops and
        // media do. They then use other sockets and Tor circuits than the
        // account's DM inbox.
        if let authors = filter.authors, !authors.isEmpty,
           filter.kinds == [NostrProtocol.EventKind.textNote.rawValue]
            || filter.kinds == [NostrProtocol.EventKind.metadata.rawValue] {
            return .nostrFeed
        }
        return .nostrDM
    }

    // MARK: - Inbound Pipeline

    func ensureRelayInboundPipeline(for poolKey: RelayPoolKey, connectionID: ObjectIdentifier) {
        let pipelineKey = poolKey.pipelineKey
        let pipelineEpoch = inboundRouter.currentResetEpoch()
        let started = inboundRouter.startBatchedPipeline(for: pipelineKey, connectionID: connectionID) { [weak self] stream in
            Task.detached(priority: .userInitiated) {
                for await frameBatch in stream {
                    guard !Task.isCancelled else { break }
                    guard let self else { return }
                    var verifiedEvents: [(subId: String, event: NostrEvent, expectedResetEpoch: UInt64)] = []
                    var quarantined = false
                    for frame in frameBatch {
                        guard !Task.isCancelled else { break }
                        guard let parsed = ParsedInbound(frame.message) else { continue }
                        switch parsed {
                        case .event(let subId, let event):
                            let resetEpoch: UInt64
                            let subscriptionGeneration: UInt64
                            switch self.inboundRouter.precheckInboundEvent(
                                subscriptionID: subId,
                                eventID: event.id,
                                relayUrl: pipelineKey,
                                isolationContextKey: poolKey.context.rawValue,
                                expectedRelayURL: poolKey.url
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
                            case .rejectedScopeMismatch:
                                SecureLogger.warning(
                                    "⚠️ Dropped cross-pool or unsubscribed Nostr event id=\(event.id.prefix(16))… sub=\(subId) pool=\(poolKey.context.rawValue) relay=\(poolKey.url)",
                                    category: .nostr
                                )
                                continue
                            }
                            guard !Task.isCancelled,
                                  await self.inboundRouter.verifySignatureCoalesced(event) else {
                                if !Task.isCancelled {
                                    SecureLogger.warning(
                                        "⚠️ Dropped invalid Nostr event id=\(event.id.prefix(16))… sub=\(subId) relay=\(poolKey.url)",
                                        category: .nostr
                                    )
                                    if await self.recordInvalidSignatureStrike(
                                        for: poolKey,
                                        connectionID: connectionID,
                                        expectedResetEpoch: pipelineEpoch
                                    ) {
                                        quarantined = true
                                        break
                                    }
                                }
                                continue
                            }
                            switch self.inboundRouter.recordVerifiedInboundEvent(
                                subscriptionID: subId,
                                eventID: event.id,
                                expectedResetEpoch: resetEpoch,
                                expectedGeneration: subscriptionGeneration,
                                isolationContextKey: poolKey.context.rawValue,
                                expectedRelayURL: poolKey.url
                            ) {
                            case .recorded:
                                verifiedEvents.append((subId: subId, event: event, expectedResetEpoch: resetEpoch))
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
                            // Flush preceding verified events before EOSE/OK so
                            // subscription completion ordering stays exact.
                            if !verifiedEvents.isEmpty {
                                let batchToDeliver = verifiedEvents
                                verifiedEvents.removeAll(keepingCapacity: true)
                                await self.deliverVerifiedInboundEvents(batchToDeliver, from: poolKey)
                            }
                            guard !Task.isCancelled,
                                  self.inboundRouter.currentResetEpoch() == pipelineEpoch else { break }
                            await self.handleParsedMessage(
                                parsed,
                                from: poolKey,
                                expectedResetEpoch: pipelineEpoch
                            )
                        }
                    }
                    if quarantined { break }
                    if !Task.isCancelled && !verifiedEvents.isEmpty {
                        await self.deliverVerifiedInboundEvents(verifiedEvents, from: poolKey)
                    }
                }
            }
        }
        if started {
            SecureLogger.debug("🧵 Started inbound verify pipeline for \(pipelineKey)", category: .nostr)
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

    func teardownRelayInboundPipeline(
        for poolKey: RelayPoolKey,
        dropBuffered: Bool = false,
        cancelTask: Bool = false
    ) {
        inboundRouter.finishPipeline(
            for: poolKey.pipelineKey,
            dropBuffered: dropBuffered,
            cancelTask: cancelTask
        )
    }

    func teardownAllRelayInboundPipelines(cancelTasks: Bool = false) {
        inboundRouter.finishAll(cancelTasks: cancelTasks)
    }

    /// Connect to all configured relays
    func connect() {
        guard dependencies.activationAllowed() else { return }
        let keys = relayStates.map { RelayPoolKey(url: $0.url, context: $0.isolationContext) }
        connectToRelayPools(keys, shouldLog: true)
    }

    /// Reconnects after an offline → online transition or gate reopening.
    func resetForNetworkRecovery() {
        guard dependencies.activationAllowed() else { return }
        dmTorFailedPoolsInCurrentWave.removeAll()
        dmTorFailedWaveCount = 0
        for index in relayStates.indices {
            let key = RelayPoolKey(url: relayStates[index].url, context: relayStates[index].isolationContext)
            if isStrikeCooldownActive(key) { continue }
            relayStates[index].reconnectAttempts = 0
            relayStates[index].nextReconnectTime = nil
            relayStates[index].lastError = nil
        }
        for state in subscriptionRequestState.values {
            for url in allowedRelayList(from: Array(state.relayURLs)) {
                appendRelayIfMissing(RelayPoolKey(url: url, context: state.isolationContext))
            }
        }
        connect()
    }

    /// Retries only disconnected relay pools that accumulated backoff or DNS failures.
    func recoverFailedRelays() {
        recoverFailedRelays(in: nil)
    }

    /// Retries failed pools in `context` only, or in every context when nil.
    func recoverFailedRelays(in context: TorURLSession.IsolationContext?) {
        guard dependencies.activationAllowed() else { return }
        var recoveredKeys: [RelayPoolKey] = []
        for index in relayStates.indices {
            let key = RelayPoolKey(url: relayStates[index].url, context: relayStates[index].isolationContext)
            if let context, key.context != context {
                continue
            }
            guard !relayStates[index].isConnected,
                  connections[key] == nil,
                  !isStrikeCooldownActive(key),
                  relayStates[index].reconnectAttempts > 0 || relayStates[index].lastError != nil else {
                continue
            }
            relayStates[index].reconnectAttempts = 0
            relayStates[index].nextReconnectTime = nil
            relayStates[index].lastError = nil
            recoveredKeys.append(key)
        }
        guard !recoveredKeys.isEmpty else { return }
        SecureLogger.info(
            "🌐 Recovering \(recoveredKeys.count) failed Nostr relay pool(s)",
            category: .nostr
        )
        connectToRelayPools(recoveredKeys, shouldLog: true)
    }

    /// Whether a durable subscription with `id` is currently registered with
    /// at least one target relay (active or pending).
    func hasRegisteredSubscription(id: String) -> Bool {
        guard messageHandlers[id] != nil,
              let state = subscriptionRequestState[id] else {
            return false
        }
        return !state.relayURLs.isEmpty
    }

    /// Tear down active Tor-routed sockets when Arti begins restarting so
    /// relays neither hold SOCKS tasks across `arti_stop()` nor accrue false
    /// reconnect-attempt penalties when those sockets close. Unconditionally
    /// defers reconnection until `.TorDidBecomeReady` so sockets are never
    /// recreated against a dying Arti instance even if `torIsReady()` has not
    /// cleared yet when `.TorWillRestart` posts synchronously.
    func handleTorWillRestart() {
        guard shouldUseTor else { return }
        disconnect(preservingPendingEOSE: true)
        for index in relayStates.indices {
            relayStates[index].reconnectAttempts = 0
            relayStates[index].nextReconnectTime = nil
            relayStates[index].lastError = nil
        }
        guard dependencies.activationAllowed() else {
            unblockPendingEOSECallbacks(reason: "tor-restart-inactive")
            return
        }
        rearmPendingEOSECallbacks()
        guard dependencies.torIsForeground() else {
            return
        }
        let keys = relayStates.map { RelayPoolKey(url: $0.url, context: $0.isolationContext) }
        let targets = deduplicatedAllowedPoolKeys(from: keys)
        if !targets.isEmpty {
            pendingTorConnectionKeys.formUnion(targets)
        }
    }

    /// Disconnect from all relays across all isolation pools.
    func disconnect() {
        disconnect(preservingPendingEOSE: false)
    }

    /// Disconnect from all relays across all isolation pools, optionally
    /// keeping Tor-parked EOSE callbacks intact when the caller will re-arm
    /// or unblock them explicitly (such as a Tor restart).
    func disconnect(preservingPendingEOSE: Bool) {
        connectionGeneration &+= 1
        idleTeardownTokens.removeAll()
        cancelAllConnectTimeoutTasks()
        cancelAllKeepaliveTasks()
        let activeContexts = Set(connections.keys.map(\.context)).union(relayStates.map(\.isolationContext))
        for (_, task) in connections {
            task.cancel(with: .goingAway, reason: nil)
        }
        removeAllConnections()
        teardownAllRelayInboundPipelines()
        markRelaySocketsClosed(resetState: false)
        subscriptions.removeAll()
        pendingSubscriptions.removeAll()
        let trackers = eoseTrackers
        eoseTrackers.removeAll()
        for (_, tracker) in trackers {
            tracker.callback()
        }
        let confirmed = confirmedSends.values.compactMap(\.completion)
        confirmedSends.removeAll()
        confirmed.forEach { $0(false) }
        inFlightFireAndForgetWrites.removeAll()
        invalidSignatureStrikes.removeAll()
        pendingTorConnectionKeys.removeAll()
        awaitingTorForConnections = false
        torReadyWaitAttempts = 0
        dmTorFailedPoolsInCurrentWave.removeAll()
        dmTorFailedWaveCount = 0
        syncActiveGeohashContexts()
        for context in activeContexts where context.isDynamicGeohash {
            dependencies.evictSessionForContext?(context)
        }
        updateConnectionStatus()
        if !preservingPendingEOSE {
            unblockPendingEOSECallbacks(reason: "disconnect")
        }
    }

    /// Disconnects and evicts all sockets, subscriptions, and queued sends
    /// scoped to a specific isolation context (for example, when switching away
    /// from an un-sampled `.nostrGeo` location channel).
    func disconnectIsolationContext(
        _ context: TorURLSession.IsolationContext,
        pruneSubscriptionIntent: Bool = true
    ) {
        let matchingKeys = Set(relayIndexByKey.keys.filter { $0.context == context })
            .union(connections.keys.filter { $0.context == context })
            .union(pendingTorConnectionKeys.filter { $0.context == context })
        var unblockedCallbacks: [() -> Void] = []
        if pruneSubscriptionIntent {
            let subIDs = subscriptionRequestState.compactMap { id, state in
                state.isolationContext == context ? id : nil
            }
            for id in subIDs {
                messageHandlers.removeValue(forKey: id)
                inboundRouter.removeRecentInboundEvents(forSubscriptionID: id)
                subscribeCoalesce.removeValue(forKey: id)
                subscriptionRequestState.removeValue(forKey: id)
                if let parked = pendingEOSECallbacks.removeValue(forKey: id) {
                    unblockedCallbacks.append(parked.callback)
                }
                if let tracker = eoseTrackers.removeValue(forKey: id) {
                    unblockedCallbacks.append(tracker.callback)
                }
            }
        }
        if !matchingKeys.isEmpty {
            dropRelayPools(matchingKeys, pruneSubscriptionIntent: pruneSubscriptionIntent)
        }
        dependencies.evictSessionForContext?(context)
        for callback in unblockedCallbacks {
            callback()
        }
    }

    /// Clears derived per-geohash identity mappings and drops queued outbound
    /// geohash/bridge sends bound to the previous device seed, while keeping
    /// primary account `.nostrDM` sends, unchanged-primary-signed `.publicHandle`
    /// place sends, and third-party mesh peer uplinks accepted by `GatewayService`
    /// or `BridgeService`.
    func resetDerivedGeohashStateForSeedChange(
        retainedPrimaryPublicKeyHex: String? = nil,
        isPreservedPeerCarriedEventID: (String) -> Bool = { _ in false }
    ) {
        let retainedPrimaryHex = retainedPrimaryPublicKeyHex?.lowercased()
        func shouldPreserveInDynamicGeohash(_ event: NostrEvent) -> Bool {
            if let retainedPrimaryHex, event.pubkey.lowercased() == retainedPrimaryHex {
                return true
            }
            return isPreservedPeerCarriedEventID(event.id)
        }

        for index in messageQueue.indices {
            if shouldPreserveInDynamicGeohash(messageQueue[index].event) {
                continue
            }
            messageQueue[index].pendingPools = messageQueue[index].pendingPools.filter {
                !$0.context.isDynamicGeohash
            }
        }
        messageQueue.removeAll { $0.pendingPools.isEmpty }
        // A failed write goes back to the queue, so drop unfinished writes too.
        inFlightFireAndForgetWrites = inFlightFireAndForgetWrites.filter {
            !$0.key.poolKey.context.isDynamicGeohash || shouldPreserveInDynamicGeohash($0.value.event)
        }

        var failedConfirmedCompletions: [(Bool) -> Void] = []
        for (eventID, var state) in Array(confirmedSends) {
            if shouldPreserveInDynamicGeohash(state.event) {
                continue
            }
            state.awaitingConnectPools = state.awaitingConnectPools.filter { !$0.context.isDynamicGeohash }
            state.awaitingPools = state.awaitingPools.filter { !$0.context.isDynamicGeohash }
            state.pendingOKCountByPool = state.pendingOKCountByPool.filter { !$0.key.context.isDynamicGeohash }
            state.pendingWriteTokensByPool = state.pendingWriteTokensByPool.filter { !$0.key.context.isDynamicGeohash }
            if state.awaitingPools.isEmpty && state.awaitingConnectPools.isEmpty {
                confirmedSends.removeValue(forKey: eventID)
                if let completion = state.completion {
                    failedConfirmedCompletions.append(completion)
                }
            } else {
                confirmedSends[eventID] = state
            }
        }

        geohashByDerivedPubkeyHex.removeAll()
        derivedPubkeyInsertionOrder.removeAll()
        for completion in failedConfirmedCompletions {
            completion(false)
        }
    }

    /// Purges queued and unfinished outbound events, fails pending confirmed
    /// sends, clears derived per-geohash identity mappings, and resets pending
    /// gift-wrap IDs when replacing the active identity, while keeping standing
    /// relay connections alive for the incoming identity's subscriptions.
    func resetOutboundQueuesAndDerivedIdentitiesForIdentityChange() {
        messageQueue.removeAll()
        inFlightFireAndForgetWrites.removeAll()
        pendingSendDropCount = 0
        let pendingConfirmed = Array(confirmedSends.values)
        confirmedSends.removeAll()
        geohashByDerivedPubkeyHex.removeAll()
        derivedPubkeyInsertionOrder.removeAll()
        Self.clearPendingGiftWraps()
        for state in pendingConfirmed {
            state.completion?(false)
        }
    }

    /// Panic wipe reset: close sockets and drop every user/session-specific
    /// relay intent without invoking old callbacks.
    func resetForPanicWipe() {
        connectionGeneration &+= 1
        idleTeardownTokens.removeAll()
        cancelAllConnectTimeoutTasks()
        cancelAllKeepaliveTasks()
        let allContexts = Set(connections.keys.map(\.context)).union(relayStates.map(\.isolationContext))
        for (_, task) in connections {
            task.cancel(with: .goingAway, reason: nil)
        }
        removeAllConnections()
        teardownAllRelayInboundPipelines(cancelTasks: true)

        // Panic wipe always erases custom operator relays (`NostrRelaySettings.reset()`),
        // even when `NetworkActivationService.stopForPanic()` runs before settings wipe
        // or before `DispatchQueue.main` Combine notifications drain before `start()`.
        var seenBuiltIns = Set<String>()
        defaultRelays = Self.builtInRelays
            .compactMap { NostrRelayURL.normalized($0) }
            .filter { seenBuiltIns.insert($0).inserted }
        defaultRelaySet = Set(defaultRelays)
        hasMutualFavorites = dependencies.hasMutualFavorites()
        hasLocationPermission = dependencies.hasLocationPermission()
        hasNostrGroups = dependencies.hasNostrGroups()
        hasFollowedAuthors = dependencies.hasFollowedAuthors()
        let wasAllowDefaultRelays = allowDefaultRelays
        allowDefaultRelays = hasMutualFavorites
            || hasLocationPermission
            || dependencies.isInLocationChannel()
            || hasNostrGroups
            || hasFollowedAuthors

        let keysToRemove = Set(relayIndexByKey.keys.filter { !allowDefaultRelays || !isStandingDefaultPool($0) })
        removeRelayPools(in: keysToRemove)
        if allowDefaultRelays {
            for url in defaultRelays {
                appendRelayIfMissing(RelayPoolKey(url: url, context: .nostrDM))
            }
        }
        markRelaySocketsClosed(resetState: true)
        subscriptions.removeAll()
        pendingSubscriptions.removeAll()
        messageHandlers.removeAll()
        subscriptionRequestState.removeAll()
        subscribeCoalesce.removeAll()
        eoseTrackers.removeAll()
        pendingEOSECallbacks.removeAll()
        pendingTorConnectionKeys.removeAll()
        awaitingTorForConnections = false
        torReadyWaitAttempts = 0
        dmTorFailedPoolsInCurrentWave.removeAll()
        dmTorFailedWaveCount = 0
        lastStalledTorRestartAt = nil
        consecutiveStalledTorRestarts = 0
        lastSendTriggeredRecoveryAt = nil
        inboundRouter.resetInboundTracking(clearReceivedCounts: true)
        inboundEventLogCount = 0
        geohashByDerivedPubkeyHex.removeAll()
        derivedPubkeyInsertionOrder.removeAll()
        Self.clearPendingGiftWraps()
        confirmedSends.removeAll()
        inFlightFireAndForgetWrites.removeAll()
        invalidSignatureStrikes.removeAll()

        messageQueue.removeAll()
        pendingSendDropCount = 0

        syncActiveGeohashContexts()
        for context in allContexts where context != .nostrDM {
            dependencies.evictSessionForContext?(context)
        }

        updateConnectionStatus()
        if allowDefaultRelays != wasAllowDefaultRelays {
            defaultRelayPolicySubject.send(allowDefaultRelays)
        }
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

    /// Ensure connections exist to the given relay URLs in the requested isolation pool (idempotent).
    func ensureConnections(
        to relayUrls: [String],
        isolationContext: TorURLSession.IsolationContext? = nil
    ) {
        guard dependencies.activationAllowed() else { return }
        let context = isolationContext ?? .nostrDM
        let targets = allowedRelayList(from: relayUrls)
        guard !targets.isEmpty else { return }
        let poolKeys = targets.map { RelayPoolKey(url: $0, context: context) }
        for key in poolKeys {
            idleTeardownTokens.removeValue(forKey: key)
            appendRelayIfMissing(key)
        }
        connectToRelayPools(poolKeys)
    }

    /// Send an event to specified relays (or default relays if none specified).
    func sendEvent(
        _ event: NostrEvent,
        to relayUrls: [String]? = nil,
        isolationContext: TorURLSession.IsolationContext? = nil,
        queueIfDisconnected: Bool = true,
        requiresLocationAuthorization: Bool = false
    ) {
        guard dependencies.activationAllowed() else { return }
        if requiresLocationAuthorization,
           !(hasLocationPermission && dependencies.hasLocationPermission()) {
            return
        }
        let context = resolveIsolationContext(explicit: isolationContext, forEvent: event)
        if shouldUseTor && dependencies.torEnforced() && !dependencies.torIsReady() {
            let targetRelays = allowedRelayList(from: relayUrls ?? defaultRelays)
            guard !targetRelays.isEmpty else { return }
            let targetPools = Set(targetRelays.map { RelayPoolKey(url: $0, context: context) })
            if queueIfDisconnected {
                enqueuePendingSend(
                    event,
                    pendingPools: targetPools,
                    requiresLocationAuthorization: requiresLocationAuthorization
                )
            }
            ensureConnections(to: targetRelays, isolationContext: context)
            return
        }
        let requestedRelays = relayUrls ?? defaultRelays
        let targetRelays = allowedRelayList(from: requestedRelays)
        guard !targetRelays.isEmpty else { return }
        ensureConnections(to: targetRelays, isolationContext: context)

        let now = dependencies.now()
        var stillPending = Set<RelayPoolKey>()
        var encodedMessage: String?
        for relayUrl in targetRelays {
            let poolKey = RelayPoolKey(url: relayUrl, context: context)
            if let connection = connectedConnection(for: poolKey) {
                let message: String
                if let existing = encodedMessage {
                    message = existing
                } else {
                    guard let encoded = encodeEventMessage(event) else { return }
                    encodedMessage = encoded
                    message = encoded
                }
                if queueIfDisconnected {
                    sendFireAndForgetToRelay(
                        event: event,
                        encodedMessage: message,
                        connection: connection,
                        poolKey: poolKey,
                        requiresLocationAuthorization: requiresLocationAuthorization,
                        enqueuedAt: now,
                        retryCount: 0
                    )
                } else {
                    sendEncodedToRelay(
                        event: event,
                        encodedMessage: message,
                        connection: connection,
                        poolKey: poolKey
                    )
                }
            } else {
                stillPending.insert(poolKey)
            }
        }
        if !stillPending.isEmpty && queueIfDisconnected {
            enqueuePendingSend(
                event,
                pendingPools: stillPending,
                encodedMessage: encodedMessage,
                requiresLocationAuthorization: requiresLocationAuthorization,
                enqueuedAt: now
            )
        }
    }

    /// Attempts an event on target relays in the isolated pool and reports
    /// whether at least one relay explicitly accepted it via NIP-01 `OK`.
    func sendEventImmediately(
        _ event: NostrEvent,
        to relayUrls: [String]? = nil,
        isolationContext: TorURLSession.IsolationContext? = nil,
        completion: @escaping (Bool) -> Void
    ) {
        guard dependencies.activationAllowed() else {
            completion(false)
            return
        }
        let context = resolveIsolationContext(explicit: isolationContext, forEvent: event)
        let requestedRelays = relayUrls ?? defaultRelays
        let targetRelays = allowedRelayList(from: requestedRelays)

        if shouldUseTor && dependencies.torEnforced() && !dependencies.torIsReady() {
            // Kick dormant/unstarted Tor and arm pending DM connections so a
            // user sending while queued always wakes the Tor/relay pipeline.
            if context == .nostrDM, !targetRelays.isEmpty {
                dependencies.ensureTorRunning?()
                ensureConnections(to: targetRelays, isolationContext: context)
            }
            completion(false)
            return
        }

        let targetPools = targetRelays.map { RelayPoolKey(url: $0, context: context) }
        let connectedTargets = targetPools.compactMap { poolKey -> (RelayPoolKey, NostrRelayConnectionProtocol)? in
            guard let connection = connectedConnection(for: poolKey) else { return nil }
            return (poolKey, connection)
        }
        let eligiblePoolSet = Set(targetPools.filter { !isPermanentlyFailed($0) })

        // Secondary isolated pools (`.nostrCourier`, `.nostrGeo`) open lazily
        // on demand even when `.nostrDM` is already connected (`isDMRelayConnected`).
        // Allow those isolated sends to open their dedicated sockets within the
        // standard confirmed-send ACK deadline rather than failing solely because
        // the isolated socket hasn't completed its initial PING yet.
        if connectedTargets.isEmpty {
            guard context != .nostrDM, isDMRelayConnected, !eligiblePoolSet.isEmpty else {
                // If an outbound DM finds zero connected AND zero in-flight DM
                // relays (e.g. all standing relays backed off or hit permanent
                // DNS/attempt limits during a transient outage), kick immediate
                // recovery (rate-limited) instead of silently staying dead.
                if context == .nostrDM,
                   !targetRelays.isEmpty,
                   !connections.keys.contains(where: { $0.context == .nostrDM }) {
                    let now = dependencies.now()
                    let canKick = lastSendTriggeredRecoveryAt.map {
                        now.timeIntervalSince($0) >= Self.sendTriggeredRecoveryCooldownSeconds
                    } ?? true
                    if canKick {
                        lastSendTriggeredRecoveryAt = now
                        if shouldUseTor {
                            dmTorFailedPoolsInCurrentWave.removeAll()
                            dependencies.rotateSessionForContext?(.nostrDM)
                        }
                        // DM pools only: a DM send must not reset geohash or
                        // courier backoff or time their reconnects to itself.
                        recoverFailedRelays(in: .nostrDM)
                        ensureConnections(to: targetRelays, isolationContext: .nostrDM)
                    }
                }
                completion(false)
                return
            }
        }

        guard let encodedMessage = encodeEventMessage(event) else {
            completion(false)
            return
        }

        let connectedPoolSet = Set(connectedTargets.map(\.0))
        let awaitingConnectPools = eligiblePoolSet.subtracting(connectedPoolSet)
        guard !connectedPoolSet.isEmpty || !awaitingConnectPools.isEmpty else {
            completion(false)
            return
        }

        let token = UUID()
        let eventID = event.id
        let replaced = confirmedSends.removeValue(forKey: eventID)
        replaced?.completion?(false)

        var pendingOKCountByPool: [RelayPoolKey: Int] = [:]
        var pendingWriteTokensByPool: [RelayPoolKey: Set<UUID>] = [:]
        for poolKey in connectedPoolSet {
            pendingOKCountByPool[poolKey] = (replaced?.pendingOKCountByPool[poolKey] ?? 0) + 1
            var writes = replaced?.pendingWriteTokensByPool[poolKey] ?? []
            writes.insert(token)
            pendingWriteTokensByPool[poolKey] = writes
        }

        confirmedSends[eventID] = ConfirmedSendState(
            token: token,
            event: event,
            awaitingPools: connectedPoolSet,
            awaitingConnectPools: awaitingConnectPools,
            pendingOKCountByPool: pendingOKCountByPool,
            pendingWriteTokensByPool: pendingWriteTokensByPool,
            completion: completion
        )
        dependencies.scheduleAfter(TransportConfig.nostrConfirmedSendAckTimeoutSeconds) { [weak self] in
            Task { @MainActor [weak self] in
                self?.timeoutConfirmedSend(eventID: eventID, token: token)
            }
        }

        if !awaitingConnectPools.isEmpty {
            ensureConnections(to: awaitingConnectPools.map(\.url), isolationContext: context)
        }

        for (poolKey, connection) in connectedTargets {
            sendEncodedToRelay(
                event: event,
                encodedMessage: encodedMessage,
                connection: connection,
                poolKey: poolKey
            ) { [weak self] succeeded in
                self?.finishConfirmedWrite(eventID: eventID, poolKey: poolKey, token: token, succeeded: succeeded)
            }
        }
    }

    func flushConfirmedSendsAwaitingConnect(for poolKey: RelayPoolKey) {
        guard let connection = connectedConnection(for: poolKey) else { return }
        let matchingIDs = confirmedSends.compactMap { eventID, state in
            state.awaitingConnectPools.contains(poolKey) ? eventID : nil
        }
        for eventID in matchingIDs {
            guard var state = confirmedSends[eventID],
                  state.awaitingConnectPools.remove(poolKey) != nil else { continue }
            guard let encodedMessage = encodeEventMessage(state.event) else {
                if state.awaitingPools.isEmpty && state.awaitingConnectPools.isEmpty {
                    confirmedSends.removeValue(forKey: eventID)
                    state.completion?(false)
                } else {
                    confirmedSends[eventID] = state
                }
                continue
            }
            if state.completion == nil {
                // Already accepted by another relay; perform best-effort fan-out
                // to the newly connected relay without queueing in `messageQueue`
                // or re-invoking the caller's completion.
                if state.awaitingConnectPools.isEmpty {
                    confirmedSends.removeValue(forKey: eventID)
                } else {
                    confirmedSends[eventID] = state
                }
                sendEncodedToRelay(
                    event: state.event,
                    encodedMessage: encodedMessage,
                    connection: connection,
                    poolKey: poolKey
                )
                continue
            }
            state.awaitingPools.insert(poolKey)
            state.pendingOKCountByPool[poolKey, default: 0] += 1
            let token = state.token
            state.pendingWriteTokensByPool[poolKey, default: []].insert(token)
            confirmedSends[eventID] = state
            sendEncodedToRelay(
                event: state.event,
                encodedMessage: encodedMessage,
                connection: connection,
                poolKey: poolKey
            ) { [weak self] succeeded in
                self?.finishConfirmedWrite(eventID: eventID, poolKey: poolKey, token: token, succeeded: succeeded)
            }
        }
    }

    private func finishConfirmedWrite(eventID: String, poolKey: RelayPoolKey, token: UUID, succeeded: Bool) {
        guard var state = confirmedSends[eventID],
              state.pendingWriteTokensByPool[poolKey]?.remove(token) != nil else { return }
        if state.pendingWriteTokensByPool[poolKey]?.isEmpty == true {
            state.pendingWriteTokensByPool.removeValue(forKey: poolKey)
        }
        confirmedSends[eventID] = state
        if !succeeded {
            // No relay OK will arrive for this write, even if its caller was
            // already superseded. Release exactly one outstanding ACK slot.
            resolveConfirmedSend(eventID: eventID, poolKey: poolKey, accepted: false)
        }
    }

    func resolveConfirmedSend(eventID: String, poolKey: RelayPoolKey, accepted: Bool) {
        guard var state = confirmedSends[eventID] else { return }
        let isAwaiting = state.awaitingPools.contains(poolKey)
        let isConnecting = state.awaitingConnectPools.contains(poolKey)
        guard isAwaiting || isConnecting else { return }

        if accepted {
            let completion = state.completion
            state.completion = nil
            state.pendingOKCountByPool.removeAll()
            state.pendingWriteTokensByPool.removeAll()
            state.awaitingPools.removeAll()
            state.awaitingConnectPools.remove(poolKey)
            if state.awaitingConnectPools.isEmpty {
                confirmedSends.removeValue(forKey: eventID)
            } else {
                confirmedSends[eventID] = state
            }
            completion?(true)
            return
        }

        // If the socket is still connected and an earlier replaced attempt left
        // an unanswered write on this same pool, consume one pending rejection
        // without failing the active attempt.
        if isAwaiting,
           connectedConnection(for: poolKey) != nil,
           let pendingCount = state.pendingOKCountByPool[poolKey],
           pendingCount > 1 {
            state.pendingOKCountByPool[poolKey] = pendingCount - 1
            confirmedSends[eventID] = state
            return
        }

        state.pendingOKCountByPool.removeValue(forKey: poolKey)
        state.pendingWriteTokensByPool.removeValue(forKey: poolKey)
        state.awaitingPools.remove(poolKey)
        state.awaitingConnectPools.remove(poolKey)
        if state.awaitingPools.isEmpty && state.awaitingConnectPools.isEmpty {
            confirmedSends.removeValue(forKey: eventID)
            state.completion?(false)
        } else {
            confirmedSends[eventID] = state
        }
    }

    func timeoutConfirmedSend(eventID: String, token: UUID) {
        guard let state = confirmedSends[eventID], state.token == token else { return }
        confirmedSends.removeValue(forKey: eventID)
        for poolKey in state.awaitingPools {
            probeKeepaliveNowIfIdle(for: poolKey)
        }
        state.completion?(false)
    }

    func isPendingSendExpired(enqueuedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(enqueuedAt) >= TransportConfig.nostrPendingSendTTLSeconds
    }

    func sendFireAndForgetToRelay(
        event: NostrEvent,
        encodedMessage: String,
        connection: NostrRelayConnectionProtocol,
        poolKey: RelayPoolKey,
        requiresLocationAuthorization: Bool,
        enqueuedAt: Date,
        retryCount: Int
    ) {
        let writeKey = FireAndForgetWriteKey(eventID: event.id, poolKey: poolKey)
        let token = UUID()
        inFlightFireAndForgetWrites[writeKey] = InFlightFireAndForgetWrite(
            token: token,
            connectionID: ObjectIdentifier(connection),
            event: event,
            encodedMessage: encodedMessage,
            poolKey: poolKey,
            requiresLocationAuthorization: requiresLocationAuthorization,
            enqueuedAt: enqueuedAt,
            retryCount: retryCount
        )
        sendEncodedToRelay(
            event: event,
            encodedMessage: encodedMessage,
            connection: connection,
            poolKey: poolKey
        ) { [weak self] succeeded in
            self?.finishFireAndForgetWrite(key: writeKey, token: token, succeeded: succeeded)
        }
    }

    private func finishFireAndForgetWrite(
        key: FireAndForgetWriteKey,
        token: UUID,
        succeeded: Bool
    ) {
        guard let entry = inFlightFireAndForgetWrites[key],
              entry.token == token else { return }
        inFlightFireAndForgetWrites.removeValue(forKey: key)
        guard !succeeded else { return }
        requeueFailedFireAndForgetWrite(entry)
        probeKeepaliveNowIfIdle(for: key.poolKey)
    }

    func requeueInFlightFireAndForgetWrites(
        for poolKey: RelayPoolKey,
        connectionID: ObjectIdentifier
    ) {
        let matchingKeys = inFlightFireAndForgetWrites.compactMap { key, entry -> FireAndForgetWriteKey? in
            guard key.poolKey == poolKey, entry.connectionID == connectionID else { return nil }
            return key
        }
        guard !matchingKeys.isEmpty else { return }
        let entries = matchingKeys
            .compactMap { inFlightFireAndForgetWrites.removeValue(forKey: $0) }
            .sorted { $0.enqueuedAt < $1.enqueuedAt }
        for entry in entries {
            requeueFailedFireAndForgetWrite(entry)
        }
    }

    private func requeueFailedFireAndForgetWrite(_ entry: InFlightFireAndForgetWrite) {
        guard dependencies.activationAllowed(),
              relayIndexByKey[entry.poolKey] != nil else { return }
        if entry.requiresLocationAuthorization,
           !(hasLocationPermission && dependencies.hasLocationPermission()) {
            return
        }
        let nextRetry = entry.retryCount + 1
        guard nextRetry <= TransportConfig.nostrPendingSendMaxRetries else {
            SecureLogger.warning(
                "📤 Dropping fire-and-forget event id=\(entry.event.id.prefix(16))… for \(entry.poolKey.pipelineKey) after \(entry.retryCount) retries",
                category: .nostr
            )
            return
        }
        let now = dependencies.now()
        guard !isPendingSendExpired(enqueuedAt: entry.enqueuedAt, now: now) else { return }
        if let existingIndex = messageQueue.firstIndex(where: { $0.event.id == entry.event.id }) {
            messageQueue[existingIndex].pendingPools.insert(entry.poolKey)
            let priorRetries = messageQueue[existingIndex].retryCountByPool[entry.poolKey] ?? 0
            messageQueue[existingIndex].retryCountByPool[entry.poolKey] = max(priorRetries, nextRetry)
            if messageQueue[existingIndex].encodedMessage == nil {
                messageQueue[existingIndex].encodedMessage = entry.encodedMessage
            }
            return
        }
        enqueuePendingSend(
            entry.event,
            pendingPools: [entry.poolKey],
            encodedMessage: entry.encodedMessage,
            requiresLocationAuthorization: entry.requiresLocationAuthorization,
            enqueuedAt: entry.enqueuedAt,
            retryCountByPool: [entry.poolKey: nextRetry]
        )
    }

    func resolveFireAndForgetOK(eventID: String, poolKey: RelayPoolKey, accepted: Bool) {
        let writeKey = FireAndForgetWriteKey(eventID: eventID, poolKey: poolKey)
        inFlightFireAndForgetWrites.removeValue(forKey: writeKey)
        guard accepted, !messageQueue.isEmpty else { return }
        for index in (0..<messageQueue.count).reversed() {
            guard messageQueue[index].event.id == eventID,
                  messageQueue[index].pendingPools.remove(poolKey) != nil else { continue }
            messageQueue[index].retryCountByPool.removeValue(forKey: poolKey)
            if messageQueue[index].pendingPools.isEmpty {
                messageQueue.remove(at: index)
            }
        }
    }

    func enqueuePendingSend(
        _ event: NostrEvent,
        pendingPools: Set<RelayPoolKey>,
        encodedMessage: String? = nil,
        requiresLocationAuthorization: Bool,
        enqueuedAt: Date? = nil,
        retryCountByPool: [RelayPoolKey: Int] = [:]
    ) {
        let now = dependencies.now()
        let timestamp = enqueuedAt ?? now
        guard !isPendingSendExpired(enqueuedAt: timestamp, now: now) else { return }
        messageQueue.removeAll { isPendingSendExpired(enqueuedAt: $0.enqueuedAt, now: now) }
        messageQueue.append(
            PendingSend(
                event: event,
                pendingPools: pendingPools,
                encodedMessage: encodedMessage,
                requiresLocationAuthorization: requiresLocationAuthorization,
                enqueuedAt: timestamp,
                retryCountByPool: retryCountByPool
            )
        )
        let overflow = messageQueue.count - TransportConfig.nostrPendingSendQueueCap
        if overflow > 0 {
            messageQueue.removeFirst(overflow)
        }
        guard overflow > 0 else { return }
        pendingSendDropCount += overflow
        if pendingSendDropCount == 1 ||
            pendingSendDropCount.isMultiple(of: TransportConfig.nostrPendingSendDropLogInterval) {
            SecureLogger.warning(
                "📤 Relay send queue full — dropped \(pendingSendDropCount) oldest event(s)",
                category: .nostr
            )
        }
    }

    func flushMessageQueue(for targetPool: RelayPoolKey? = nil) {
        guard !messageQueue.isEmpty else { return }
        let now = dependencies.now()
        let locationAuthorized = hasLocationPermission && dependencies.hasLocationPermission()
        var remaining: [PendingSend] = []
        remaining.reserveCapacity(messageQueue.count)

        if let target = targetPool {
            guard let conn = connectedConnection(for: target) else { return }
            for var item in messageQueue {
                if item.requiresLocationAuthorization && !locationAuthorized {
                    continue
                }
                if isPendingSendExpired(enqueuedAt: item.enqueuedAt, now: now) {
                    continue
                }
                if item.pendingPools.contains(target) {
                    let retryCount = item.retryCountByPool.removeValue(forKey: target) ?? 0
                    item.pendingPools.remove(target)
                    if item.encodedMessage == nil {
                        item.encodedMessage = encodeEventMessage(item.event)
                    }
                    if let message = item.encodedMessage {
                        sendFireAndForgetToRelay(
                            event: item.event,
                            encodedMessage: message,
                            connection: conn,
                            poolKey: target,
                            requiresLocationAuthorization: item.requiresLocationAuthorization,
                            enqueuedAt: item.enqueuedAt,
                            retryCount: retryCount
                        )
                    }
                }
                if !item.pendingPools.isEmpty {
                    remaining.append(item)
                }
            }
        } else {
            for var item in messageQueue {
                if item.requiresLocationAuthorization && !locationAuthorized {
                    continue
                }
                if isPendingSendExpired(enqueuedAt: item.enqueuedAt, now: now) {
                    continue
                }
                for poolKey in item.pendingPools {
                    guard let conn = connectedConnection(for: poolKey) else { continue }
                    if item.encodedMessage == nil {
                        item.encodedMessage = encodeEventMessage(item.event)
                    }
                    guard let message = item.encodedMessage else { break }
                    let retryCount = item.retryCountByPool.removeValue(forKey: poolKey) ?? 0
                    item.pendingPools.remove(poolKey)
                    sendFireAndForgetToRelay(
                        event: item.event,
                        encodedMessage: message,
                        connection: conn,
                        poolKey: poolKey,
                        requiresLocationAuthorization: item.requiresLocationAuthorization,
                        enqueuedAt: item.enqueuedAt,
                        retryCount: retryCount
                    )
                }
                if !item.pendingPools.isEmpty {
                    remaining.append(item)
                }
            }
        }
        messageQueue = remaining
    }

    func connectedConnection(for poolKey: RelayPoolKey) -> NostrRelayConnectionProtocol? {
        guard let connection = connections[poolKey],
              let index = relayIndexByKey[poolKey],
              relayStates[index].isConnected else {
            return nil
        }
        return connection
    }

    /// Subscribe to events matching a filter. If `relayUrls` provided, targets only those relays.
    /// `allowsEOSEGrace` fires `onEOSE` 2 s after the first EOSE instead of waiting for every
    /// relay: opt in only when EOSE just ends a spinner and the subscription stays open.
    func subscribe(
        filter: NostrFilter,
        id: String = UUID().uuidString,
        relayUrls: [String]? = nil,
        isolationContext: TorURLSession.IsolationContext? = nil,
        allowsEOSEGrace: Bool = false,
        handler: @escaping (NostrEvent) -> Void,
        onEOSE: (() -> Void)? = nil
    ) {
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

            let resolvedContext = resolveIsolationContext(
                explicit: isolationContext,
                forFilter: filter,
                encodedRequestData: message
            )
            let usesDefaultRelays = (relayUrls == nil)
            let baseUrls = relayUrls ?? defaultRelays
            let desiredUrls = allowedRelayList(from: baseUrls)
            let desiredSet = Set(desiredUrls)
            let activeUrls = desiredUrls.filter {
                !isPermanentlyFailed(RelayPoolKey(url: $0, context: resolvedContext))
            }
            let activeSet = Set(activeUrls)
            let requestState = SubscriptionRequestState(
                messageString: messageString,
                relayURLs: desiredSet,
                usesDefaultRelays: usesDefaultRelays,
                isolationContext: resolvedContext
            )

            let isIdenticalRequest = subscriptionRequestState[id] == requestState
            let withinCoalesceWindow = subscribeCoalesce[id].map { now.timeIntervalSince($0) < subscribeCoalesceInterval } ?? false
            if isIdenticalRequest && (withinCoalesceWindow || subscriptionStateExists(id: id, requestState: requestState)) {
                messageHandlers[id] = handler
                if let onEOSE {
                    if var tracker = eoseTrackers[id] {
                        let existing = tracker.callback
                        tracker.callback = {
                            existing()
                            onEOSE()
                        }
                        eoseTrackers[id] = tracker
                    } else if var parked = pendingEOSECallbacks[id] {
                        let existing = parked.callback
                        parked.callback = {
                            existing()
                            onEOSE()
                        }
                        pendingEOSECallbacks[id] = parked
                    } else {
                        onEOSE()
                    }
                }
                return
            }
            subscribeCoalesce[id] = now
            messageHandlers[id] = handler

            // Release any displaced EOSE callbacks before overwriting/tearing down
            // this subscription ID so previous callers cannot hang indefinitely.
            var displacedEOSECallbacks: [() -> Void] = []
            if let oldParked = pendingEOSECallbacks.removeValue(forKey: id) {
                displacedEOSECallbacks.append(oldParked.callback)
            }
            if let oldTracker = eoseTrackers.removeValue(forKey: id) {
                displacedEOSECallbacks.append(oldTracker.callback)
            }

            let targetPoolSet = Set(activeUrls.map { RelayPoolKey(url: $0, context: resolvedContext) })
            if let previous = subscriptionRequestState[id] {
                let previousPoolSet = Set(previous.relayURLs.map { RelayPoolKey(url: $0, context: previous.isolationContext) })
                let removedPools = previousPoolSet.subtracting(targetPoolSet)
                if !removedPools.isEmpty,
                   let closeData = try? encoder.encode(NostrRequest.close(id: id)),
                   let closeString = String(data: closeData, encoding: .utf8) {
                    for oldPool in removedPools {
                        pendingSubscriptions[oldPool]?.removeValue(forKey: id)
                        if subscriptions[oldPool]?.remove(id) != nil,
                           let conn = connections[oldPool] {
                            conn.send(.string(closeString)) { _ in }
                            scheduleIdleTeardownIfUnused(for: oldPool)
                        }
                    }
                }
                if previous.messageString != messageString {
                    for retained in targetPoolSet {
                        subscriptions[retained]?.remove(id)
                    }
                }
            }
            if desiredSet.isEmpty {
                subscriptionRequestState.removeValue(forKey: id)
                inboundRouter.unregisterSubscriptionScope(subscriptionID: id)
                messageHandlers.removeValue(forKey: id)
                subscribeCoalesce.removeValue(forKey: id)
                displacedEOSECallbacks.forEach { $0() }
                onEOSE?()
                return
            }
            // Retain the full desired relay set (including currently failed pools)
            // so `resetForNetworkRecovery()` and `recoverFailedRelays()` restore
            // the subscription once connectivity returns.
            subscriptionRequestState[id] = requestState
            inboundRouter.registerSubscriptionScope(
                subscriptionID: id,
                contextKey: requestState.isolationContext.rawValue,
                relayURLs: requestState.relayURLs
            )

            for poolKey in targetPoolSet {
                appendRelayIfMissing(poolKey)
            }
            for url in activeUrls {
                queuePendingSubscription(
                    id: id,
                    messageString: messageString,
                    for: RelayPoolKey(url: url, context: resolvedContext)
                )
            }
            displacedEOSECallbacks.forEach { $0() }
            if let onEOSE = onEOSE {
                if activeUrls.isEmpty {
                    onEOSE()
                } else if shouldWaitForTorBeforeConnecting {
                    parkEOSECallbackUntilTorReady(id: id, allowsEOSEGrace: allowsEOSEGrace, callback: onEOSE)
                } else {
                    startEOSETracking(
                        id: id,
                        relayURLs: activeSet,
                        allowsEOSEGrace: allowsEOSEGrace,
                        keepsTargetsUntilFirstSend: false,
                        callback: onEOSE
                    )
                }
            }
            guard !activeUrls.isEmpty else {
                SecureLogger.debug("📋 Retained subscription id=\(id) context=\(resolvedContext.rawValue) for \(desiredSet.count) temporarily failed relay(s)", category: .nostr)
                return
            }
            SecureLogger.debug("📋 Queued subscription id=\(id) context=\(resolvedContext.rawValue) for \(activeUrls.count) relay(s)", category: .nostr)
            ensureConnections(to: activeUrls, isolationContext: resolvedContext)
            for url in activeUrls {
                let poolKey = RelayPoolKey(url: url, context: resolvedContext)
                if let index = relayIndexByKey[poolKey], relayStates[index].isConnected {
                    flushPendingSubscriptions(for: poolKey)
                }
            }
        } catch {
            SecureLogger.error("❌ Failed to encode subscription request: \(error)", category: .nostr)
            onEOSE?()
        }
    }

    func applyDefaultRelayPolicy(force: Bool = false) {
        let shouldAllow = hasMutualFavorites
            || hasLocationPermission
            || dependencies.isInLocationChannel()
            || hasNostrGroups
            || hasFollowedAuthors
        let wasAllowed = allowDefaultRelays
        if !force && shouldAllow == wasAllowed { return }
        allowDefaultRelays = shouldAllow
        if shouldAllow {
            for url in defaultRelays {
                appendRelayIfMissing(RelayPoolKey(url: url, context: .nostrDM))
            }
            attachAddedDefaultRelaysToSubscriptions(defaultRelaySet)
            if dependencies.activationAllowed() {
                ensureConnections(to: defaultRelays, isolationContext: .nostrDM)
            }
        } else {
            dropRelays(defaultRelaySet, pruneSubscriptionIntent: false)
        }
        if shouldAllow != wasAllowed {
            defaultRelayPolicySubject.send(shouldAllow)
        }
    }

    /// Closes and forgets a set of relay URLs across all isolation pools.
    func dropRelays(_ urls: Set<String>, pruneSubscriptionIntent: Bool = true) {
        guard !urls.isEmpty else { return }
        let matchingPools = Set(relayIndexByKey.keys.filter { urls.contains($0.url) })
            .union(connections.keys.filter { urls.contains($0.url) })
            .union(pendingTorConnectionKeys.filter { urls.contains($0.url) })
            .union(messageQueue.flatMap(\.pendingPools).filter { urls.contains($0.url) })
        if !matchingPools.isEmpty {
            dropRelayPools(matchingPools, pruneSubscriptionIntent: pruneSubscriptionIntent)
        } else if pruneSubscriptionIntent {
            let unblocked = pruneSubscriptionIntentRelays { _ in urls }
            for callback in unblocked {
                callback()
            }
        }
    }

    /// Closes and forgets specific `(relayURL, isolationContext)` pool entries.
    func dropRelayPools(_ poolKeys: Set<RelayPoolKey>, pruneSubscriptionIntent: Bool = true) {
        guard !poolKeys.isEmpty else { return }
        for poolKey in poolKeys {
            idleTeardownTokens.removeValue(forKey: poolKey)
            cancelConnectTimeoutTask(for: poolKey)
            cancelKeepaliveTask(for: poolKey)
            if let connection = removeConnection(for: poolKey) {
                connection.cancel(with: .goingAway, reason: nil)
            }
            teardownRelayInboundPipeline(for: poolKey)
            subscriptions.removeValue(forKey: poolKey)
            pendingSubscriptions.removeValue(forKey: poolKey)
            let awaitingConfirmation = confirmedSends.compactMap { eventID, state in
                (state.awaitingPools.contains(poolKey) || state.awaitingConnectPools.contains(poolKey)) ? eventID : nil
            }
            for eventID in awaitingConfirmation {
                resolveConfirmedSend(eventID: eventID, poolKey: poolKey, accepted: false)
            }
            settleEOSETrackers(droppingPoolKey: poolKey)
            invalidSignatureStrikes.removeValue(forKey: poolKey)
        }
        let droppedInFlightKeys = inFlightFireAndForgetWrites.keys.filter { poolKeys.contains($0.poolKey) }
        for key in droppedInFlightKeys {
            inFlightFireAndForgetWrites.removeValue(forKey: key)
        }
        let unblockedParkedEOSE: [() -> Void]
        if pruneSubscriptionIntent {
            let urlsByContext = Dictionary(grouping: poolKeys, by: \.context)
                .mapValues { Set($0.map(\.url)) }
            unblockedParkedEOSE = pruneSubscriptionIntentRelays { urlsByContext[$0] ?? [] }
        } else {
            unblockedParkedEOSE = []
        }
        for index in (0..<messageQueue.count).reversed() {
            var item = messageQueue[index]
            item.pendingPools.subtract(poolKeys)
            for poolKey in poolKeys {
                item.retryCountByPool.removeValue(forKey: poolKey)
            }
            if item.pendingPools.isEmpty {
                messageQueue.remove(at: index)
            } else {
                messageQueue[index] = item
            }
        }
        pendingTorConnectionKeys.subtract(poolKeys)
        removeRelayPools(in: poolKeys)
        syncActiveGeohashContexts()
        updateConnectionStatus()
        for callback in unblockedParkedEOSE {
            callback()
        }
    }

    private func pruneSubscriptionIntentRelays(
        matchingURLsForContext: (TorURLSession.IsolationContext) -> Set<String>
    ) -> [() -> Void] {
        var unblockedCallbacks: [() -> Void] = []
        for id in subscriptionRequestState.keys.sorted() {
            guard var state = subscriptionRequestState[id] else { continue }
            let matchingURLs = matchingURLsForContext(state.isolationContext)
            guard !matchingURLs.isEmpty else { continue }
            let before = state.relayURLs.count
            state.relayURLs.subtract(matchingURLs)
            guard state.relayURLs.count != before else { continue }
            subscriptionRequestState[id] = state
            inboundRouter.registerSubscriptionScope(
                subscriptionID: id,
                contextKey: state.isolationContext.rawValue,
                relayURLs: state.relayURLs
            )
            if state.relayURLs.isEmpty,
               let parked = pendingEOSECallbacks.removeValue(forKey: id) {
                unblockedCallbacks.append(parked.callback)
            }
        }
        return unblockedCallbacks
    }

    /// Attaches newly added custom relays to existing default-relay durable
    /// subscriptions in each subscription's own isolation pool.
    func attachAddedDefaultRelaysToSubscriptions(_ added: Set<String>) {
        guard !added.isEmpty else { return }
        for (id, var state) in subscriptionRequestState where state.usesDefaultRelays {
            state.relayURLs.formUnion(added)
            subscriptionRequestState[id] = state
            inboundRouter.registerSubscriptionScope(
                subscriptionID: id,
                contextKey: state.isolationContext.rawValue,
                relayURLs: state.relayURLs
            )
            for url in added {
                let poolKey = RelayPoolKey(url: url, context: state.isolationContext)
                appendRelayIfMissing(poolKey)
                queuePendingSubscription(id: id, messageString: state.messageString, for: poolKey)
            }
            if dependencies.activationAllowed() && allowDefaultRelays {
                ensureConnections(to: Array(added), isolationContext: state.isolationContext)
            }
        }
    }

    func allowedRelayList(from urls: [String]) -> [String] {
        var seen = Set<String>()
        seen.reserveCapacity(urls.count)
        var result: [String] = []
        result.reserveCapacity(urls.count)
        for rawURL in urls {
            let url: String
            if defaultRelaySet.contains(rawURL) || knownNormalizedURLs.contains(rawURL) {
                url = rawURL
            } else if let normalized = NostrRelayURL.normalized(rawURL) {
                url = normalized
            } else {
                continue
            }
            if !allowDefaultRelays && defaultRelaySet.contains(url) { continue }
            if NostrRelayURL.isOnionURL(url) && !shouldUseTor { continue }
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
        subscribeCoalesce.removeValue(forKey: id)
        subscriptionRequestState.removeValue(forKey: id)
        var unblockedCallbacks: [() -> Void] = []
        if let parked = pendingEOSECallbacks.removeValue(forKey: id) {
            unblockedCallbacks.append(parked.callback)
        }
        if let tracker = eoseTrackers.removeValue(forKey: id) {
            unblockedCallbacks.append(tracker.callback)
        }
        defer {
            for callback in unblockedCallbacks {
                callback()
            }
        }
        var affectedPools = Set<RelayPoolKey>()
        for poolKey in Array(pendingSubscriptions.keys) {
            if pendingSubscriptions[poolKey]?.removeValue(forKey: id) != nil {
                affectedPools.insert(poolKey)
            }
        }

        let req = NostrRequest.close(id: id)
        let message = try? encoder.encode(req)

        guard let messageData = message,
              let messageString = String(data: messageData, encoding: .utf8) else { return }

        for (poolKey, connection) in connections {
            if subscriptions[poolKey]?.contains(id) == true {
                subscriptions[poolKey]?.remove(id)
                affectedPools.insert(poolKey)
                connection.send(.string(messageString)) { _ in }
            }
        }

        for poolKey in affectedPools {
            scheduleIdleTeardownIfUnused(for: poolKey)
        }
    }

    func hasPendingMessages(for poolKey: RelayPoolKey) -> Bool {
        messageQueue.contains { $0.pendingPools.contains(poolKey) }
    }

    func isRelayPoolIdle(_ poolKey: RelayPoolKey) -> Bool {
        let hasActiveSubs = !(subscriptions[poolKey]?.isEmpty ?? true)
        let hasPendingSubs = !(pendingSubscriptions[poolKey]?.isEmpty ?? true)
        let hasConfirmedSends = confirmedSends.values.contains {
            $0.awaitingPools.contains(poolKey)
                || $0.awaitingConnectPools.contains(poolKey)
        }
        let hasInFlightWrites = inFlightFireAndForgetWrites.keys.contains { $0.poolKey == poolKey }
        return !hasActiveSubs && !hasPendingSubs && !hasConfirmedSends && !hasInFlightWrites && !hasPendingMessages(for: poolKey)
    }

    func scheduleIdleTeardownIfUnused(for poolKey: RelayPoolKey) {
        guard !isStandingDefaultPool(poolKey),
              connections[poolKey] != nil,
              isRelayPoolIdle(poolKey) else {
            return
        }
        let token = UUID()
        idleTeardownTokens[poolKey] = token
        let generation = connectionGeneration
        dependencies.scheduleAfter(TransportConfig.nostrIdleRelayTeardownSeconds) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.connectionGeneration == generation,
                      self.idleTeardownTokens[poolKey] == token else {
                    return
                }
                self.idleTeardownTokens.removeValue(forKey: poolKey)
                guard !self.isStandingDefaultPool(poolKey),
                      self.connections[poolKey] != nil,
                      self.isRelayPoolIdle(poolKey) else {
                    return
                }
                SecureLogger.debug("🧹 Closing idle Nostr relay pool: \(poolKey.pipelineKey)", category: .nostr)
                self.dropRelayPools([poolKey])
                if poolKey.context.isDynamicGeohash,
                   !self.relayStates.contains(where: { $0.isolationContext == poolKey.context }) {
                    self.dependencies.evictSessionForContext?(poolKey.context)
                }
            }
        }
    }
}
