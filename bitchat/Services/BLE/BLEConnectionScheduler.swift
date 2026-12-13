import Foundation

struct BLEConnectionCandidate<Peripheral> {
    let peripheral: Peripheral
    let peripheralID: String
    let rssi: Int
    let name: String
    let isConnectable: Bool
    let discoveredAt: ContinuousClock.Instant
}

struct BLEExistingConnectionState {
    let isConnecting: Bool
    let isConnected: Bool
    let lastConnectionAttempt: ContinuousClock.Instant?
}

enum BLEPeripheralConnectionState {
    case disconnected
    case connecting
    case connected
}

enum BLEDiscoveryDecision: Equatable {
    case ignore
    case queued
    case scheduleRetry(after: TimeInterval)
    case cancelStaleConnection
    case connectNow
}

enum BLEConnectionQueueDecision<Peripheral> {
    case none
    case retryAfter(TimeInterval)
    case connect(BLEConnectionCandidate<Peripheral>)
}

/// Decides which discovered peripheral to connect to, and when.
///
/// Times come from `ContinuousClock`, not the wall clock. A wall-clock step
/// (NTP, a manual change) can then neither pin a timeout, disconnect or
/// attempt stamp in the future, which kept a peripheral from being connected
/// for the size of the step, nor end a cooldown early.
final class BLEConnectionScheduler<Peripheral> {
    private let maxCentralLinks: Int
    private let connectRateLimitInterval: TimeInterval
    private let candidateCap: Int
    private let weakLinkCooldownSeconds: TimeInterval
    private let weakLinkRSSICutoff: Int

    private var lastGlobalConnectAttempt: ContinuousClock.Instant?
    private var candidatesByID: [String: BLEConnectionCandidate<Peripheral>] = [:]
    private var failureCounts: [String: Int] = [:]
    private var recentConnectTimeouts: [String: ContinuousClock.Instant] = [:]
    // Tracked separately from connect timeouts: a peer we held a connection
    // with and lost (walked out of range) usually comes back, so it only gets
    // a brief rediscovery ignore — not the timeout backoff/cooldown treatment
    // reserved for peers that never answered a connect attempt.
    private var recentDisconnects: [String: ContinuousClock.Instant] = [:]
    // Peripheral UUIDs explicitly retired because another live link is already
    // bound to the same logical peer; suppressed from scan/queue reconnects
    // until expiry so CoreBluetooth doesn't immediately reconnect 100ms later.
    private var redundantLinkCooldownUntil: [String: ContinuousClock.Instant] = [:]
    private var lastIsolatedAt: ContinuousClock.Instant?

    private let initialDynamicRSSIThreshold: Int
    private(set) var dynamicRSSIThreshold: Int

    var candidateCount: Int {
        candidatesByID.count
    }

    init(
        maxCentralLinks: Int = TransportConfig.bleMaxCentralLinks,
        connectRateLimitInterval: TimeInterval = TransportConfig.bleConnectRateLimitInterval,
        candidateCap: Int = TransportConfig.bleConnectionCandidatesMax,
        weakLinkCooldownSeconds: TimeInterval = TransportConfig.bleWeakLinkCooldownSeconds,
        weakLinkRSSICutoff: Int = TransportConfig.bleWeakLinkRSSICutoff,
        dynamicRSSIThreshold: Int = TransportConfig.bleDynamicRSSIThresholdDefault
    ) {
        self.maxCentralLinks = maxCentralLinks
        self.connectRateLimitInterval = connectRateLimitInterval
        self.candidateCap = candidateCap
        self.weakLinkCooldownSeconds = weakLinkCooldownSeconds
        self.weakLinkRSSICutoff = weakLinkRSSICutoff
        self.initialDynamicRSSIThreshold = dynamicRSSIThreshold
        self.dynamicRSSIThreshold = dynamicRSSIThreshold
    }

    func handleDiscovery(
        _ candidate: BLEConnectionCandidate<Peripheral>,
        connectedOrConnectingCount: Int,
        existingState: BLEExistingConnectionState?,
        peripheralState: BLEPeripheralConnectionState,
        now: ContinuousClock.Instant
    ) -> BLEDiscoveryDecision {
        guard candidate.isConnectable else { return .ignore }

        if let cooldownUntil = redundantLinkCooldownUntil[candidate.peripheralID],
           now < cooldownUntil {
            return .ignore
        }

        if candidate.rssi <= dynamicRSSIThreshold {
            enqueue(candidate)
            return .queued
        }

        if connectedOrConnectingCount >= maxCentralLinks {
            enqueue(candidate)
            return .queued
        }

        if let retryDelay = rateLimitRetryDelay(now: now) {
            enqueue(candidate)
            return .scheduleRetry(after: retryDelay)
        }

        if let existingState {
            if existingState.isConnected || existingState.isConnecting {
                return .ignore
            }

            if let lastAttempt = existingState.lastConnectionAttempt,
               lastAttempt.duration(to: now) < .seconds(2) {
                return .ignore
            }
        }

        if let lastTimeout = recentConnectTimeouts[candidate.peripheralID],
           lastTimeout.duration(to: now) < .seconds(TransportConfig.bleTimeoutDiscoveryIgnoreSeconds) {
            return .ignore
        }

        if let lastDisconnect = recentDisconnects[candidate.peripheralID],
           lastDisconnect.duration(to: now) < .seconds(TransportConfig.bleDisconnectDiscoveryIgnoreSeconds) {
            return .ignore
        }

        switch peripheralState {
        case .disconnected:
            return .connectNow
        case .connecting, .connected:
            return .cancelStaleConnection
        }
    }

    func enqueue(_ candidate: BLEConnectionCandidate<Peripheral>) {
        candidatesByID[candidate.peripheralID] = candidate
        if candidatesByID.count > candidateCap {
            // Evict the worst candidate (lowest RSSI, tie-breaking on newest discoveredAt).
            if let worstKey = candidatesByID.min(by: { lhs, rhs in
                if lhs.value.rssi != rhs.value.rssi { return lhs.value.rssi < rhs.value.rssi }
                return lhs.value.discoveredAt > rhs.value.discoveredAt
            })?.key {
                candidatesByID.removeValue(forKey: worstKey)
            }
        }
    }

    func nextCandidate(
        connectedOrConnectingCount: Int,
        isAlreadyConnectingOrConnected: (String) -> Bool,
        now: ContinuousClock.Instant
    ) -> BLEConnectionQueueDecision<Peripheral> {
        guard connectedOrConnectingCount < maxCentralLinks else { return .none }
        guard !candidatesByID.isEmpty else { return .none }

        if let retryDelay = rateLimitRetryDelay(now: now) {
            return .retryAfter(retryDelay)
        }

        // Sort once by descending score only when actually selecting a connection target.
        let ordered = candidatesByID.values.sorted { score($0, now: now) > score($1, now: now) }

        for candidate in ordered {
            candidatesByID.removeValue(forKey: candidate.peripheralID)
            guard candidate.isConnectable else { continue }

            if let cooldownUntil = redundantLinkCooldownUntil[candidate.peripheralID],
               now < cooldownUntil {
                continue
            }

            if let delay = weakLinkRetryDelay(for: candidate, now: now) {
                enqueue(candidate)
                return .retryAfter(delay)
            }

            if let delay = disconnectSettleDelay(for: candidate, now: now) {
                enqueue(candidate)
                return .retryAfter(delay)
            }

            if isAlreadyConnectingOrConnected(candidate.peripheralID) {
                continue
            }

            return .connect(candidate)
        }

        return .none
    }

    func recordConnectionAttempt(at now: ContinuousClock.Instant) {
        lastGlobalConnectAttempt = now
    }

    func recordConnectionSuccess(peripheralID: String) {
        failureCounts[peripheralID] = 0
        recentConnectTimeouts.removeValue(forKey: peripheralID)
        recentDisconnects.removeValue(forKey: peripheralID)
        redundantLinkCooldownUntil.removeValue(forKey: peripheralID)
    }

    func recordRedundantLinkRetirement(
        peripheralID: String,
        cooldown: TimeInterval = TransportConfig.bleRedundantLinkCooldownSeconds,
        at now: ContinuousClock.Instant
    ) {
        candidatesByID.removeValue(forKey: peripheralID)
        redundantLinkCooldownUntil[peripheralID] = now.advanced(by: .seconds(cooldown))
    }

    func recordConnectionFailure(peripheralID: String) {
        failureCounts[peripheralID, default: 0] += 1
    }

    func recordDisconnectError(peripheralID: String, at now: ContinuousClock.Instant) {
        recentDisconnects[peripheralID] = now
    }

    func recordConnectionTimeout(peripheralID: String, at now: ContinuousClock.Instant) {
        recentConnectTimeouts[peripheralID] = now
        recordConnectionFailure(peripheralID: peripheralID)
    }

    func pruneConnectionTimeouts(olderThan window: TimeInterval, now: ContinuousClock.Instant) {
        let window = Duration.seconds(window)
        recentConnectTimeouts = recentConnectTimeouts.filter { $0.value.duration(to: now) <= window }
        recentDisconnects = recentDisconnects.filter { $0.value.duration(to: now) <= window }
        redundantLinkCooldownUntil = redundantLinkCooldownUntil.filter { $0.value > now }
    }

    func reset() {
        lastGlobalConnectAttempt = nil
        candidatesByID.removeAll()
        failureCounts.removeAll()
        recentConnectTimeouts.removeAll()
        recentDisconnects.removeAll()
        redundantLinkCooldownUntil.removeAll()
        lastIsolatedAt = nil
        dynamicRSSIThreshold = initialDynamicRSSIThreshold
    }

    @discardableResult
    func updateRSSIThreshold(
        connectedCount: Int,
        connectedOrConnectingLinkCount: Int,
        now: ContinuousClock.Instant
    ) -> Int {
        if connectedCount == 0 {
            // If every live peer link is gone, lift redundant-link suppression
            // immediately so we can reconnect on whichever UUID answers first.
            redundantLinkCooldownUntil.removeAll()
            if lastIsolatedAt == nil { lastIsolatedAt = now }
            let isolatedAt = lastIsolatedAt ?? now
            let elapsed = isolatedAt.duration(to: now)
            dynamicRSSIThreshold = elapsed > .seconds(TransportConfig.bleIsolationRelaxThresholdSeconds)
                ? TransportConfig.bleRSSIIsolatedRelaxed
                : TransportConfig.bleRSSIIsolatedBase
            return dynamicRSSIThreshold
        }

        lastIsolatedAt = nil
        // Flaky links are handled per-peripheral (weak-link cooldown, discovery
        // ignore window, score bias) — never globally, so one flaky distant peer
        // can't blind us to every other edge-of-range peer.
        var threshold = TransportConfig.bleDynamicRSSIThresholdDefault
        if connectedOrConnectingLinkCount >= maxCentralLinks || candidatesByID.count >= candidateCap {
            threshold = TransportConfig.bleRSSIConnectedThreshold
        }

        dynamicRSSIThreshold = threshold
        return threshold
    }

    private func rateLimitRetryDelay(now: ContinuousClock.Instant) -> TimeInterval? {
        guard let lastAttempt = lastGlobalConnectAttempt else { return nil }
        let elapsed = Self.seconds(from: lastAttempt, to: now)
        guard elapsed < connectRateLimitInterval else { return nil }
        return connectRateLimitInterval - elapsed + 0.05
    }

    private func weakLinkRetryDelay(
        for candidate: BLEConnectionCandidate<Peripheral>,
        now: ContinuousClock.Instant
    ) -> TimeInterval? {
        guard let lastTimeout = recentConnectTimeouts[candidate.peripheralID] else { return nil }
        let elapsed = Self.seconds(from: lastTimeout, to: now)
        guard elapsed < weakLinkCooldownSeconds && candidate.rssi <= weakLinkRSSICutoff else { return nil }
        let remaining = weakLinkCooldownSeconds - elapsed
        return min(max(2.0, remaining), 15.0)
    }

    // The disconnect settle window must hold on the queue path too: a stale
    // candidate enqueued while the peripheral was still connected would
    // otherwise reconnect immediately via the post-disconnect queue drain,
    // bypassing the window and recreating reconnect/cancel thrash.
    private func disconnectSettleDelay(
        for candidate: BLEConnectionCandidate<Peripheral>,
        now: ContinuousClock.Instant
    ) -> TimeInterval? {
        guard let lastDisconnect = recentDisconnects[candidate.peripheralID] else { return nil }
        let remaining = TransportConfig.bleDisconnectDiscoveryIgnoreSeconds - Self.seconds(from: lastDisconnect, to: now)
        guard remaining > 0 else { return nil }
        return remaining + 0.05
    }

    private func score(_ candidate: BLEConnectionCandidate<Peripheral>, now: ContinuousClock.Instant) -> Int {
        let failures = failureCounts[candidate.peripheralID] ?? 0
        let penalty = min(20, 1 << min(4, failures))
        let timeoutBias = recentConnectTimeouts[candidate.peripheralID].map {
            $0.duration(to: now) < .seconds(60) ? 10 : 0
        } ?? 0
        let base = (candidate.isConnectable ? 1000 : 0) + (candidate.rssi + 100) * 2
        let recency = -Int(Self.seconds(from: candidate.discoveredAt, to: now) * 10)
        return base + recency - penalty - timeoutBias
    }

    private static func seconds(
        from start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant
    ) -> TimeInterval {
        let parts = start.duration(to: end).components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
