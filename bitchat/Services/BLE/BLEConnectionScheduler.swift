import Foundation

struct BLEConnectionCandidate<Peripheral> {
    let peripheral: Peripheral
    let peripheralID: String
    let rssi: Int
    let name: String
    let isConnectable: Bool
    let discoveredAt: Date
}

struct BLEExistingConnectionState {
    let isConnecting: Bool
    let isConnected: Bool
    let lastConnectionAttempt: Date?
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

final class BLEConnectionScheduler<Peripheral> {
    private let maxCentralLinks: Int
    private let connectRateLimitInterval: TimeInterval
    private let candidateCap: Int
    private let weakLinkCooldownSeconds: TimeInterval
    private let weakLinkRSSICutoff: Int

    private var lastGlobalConnectAttempt: Date = .distantPast
    private var candidatesByID: [String: BLEConnectionCandidate<Peripheral>] = [:]
    private var failureCounts: [String: Int] = [:]
    private var recentConnectTimeouts: [String: Date] = [:]
    // Tracked separately from connect timeouts: a peer we held a connection
    // with and lost (walked out of range) usually comes back, so it only gets
    // a brief rediscovery ignore — not the timeout backoff/cooldown treatment
    // reserved for peers that never answered a connect attempt.
    private var recentDisconnects: [String: Date] = [:]
    // Peripheral UUIDs explicitly retired because another live link is already
    // bound to the same logical peer; suppressed from scan/queue reconnects
    // until expiry so CoreBluetooth doesn't immediately reconnect 100ms later.
    private var redundantLinkCooldownUntil: [String: Date] = [:]
    private var lastIsolatedAt: Date?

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
        now: Date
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
               now.timeIntervalSince(lastAttempt) < 2.0 {
                return .ignore
            }
        }

        if let lastTimeout = recentConnectTimeouts[candidate.peripheralID],
           now.timeIntervalSince(lastTimeout) < TransportConfig.bleTimeoutDiscoveryIgnoreSeconds {
            return .ignore
        }

        if let lastDisconnect = recentDisconnects[candidate.peripheralID],
           now.timeIntervalSince(lastDisconnect) < TransportConfig.bleDisconnectDiscoveryIgnoreSeconds {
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
        now: Date
    ) -> BLEConnectionQueueDecision<Peripheral> {
        guard connectedOrConnectingCount < maxCentralLinks else { return .none }
        guard !candidatesByID.isEmpty else { return .none }

        if let retryDelay = rateLimitRetryDelay(now: now) {
            return .retryAfter(retryDelay)
        }

        // Sort once by descending score only when actually selecting a connection target.
        let ordered = candidatesByID.values.sorted { score($0, now: now) > score($1, now: now) }

        // A peer that must wait (weak-link cooldown, disconnect settle, or a
        // redundant-link hold) used to abort the scan and return that delay.
        // Everyone sorted behind them waited too, and anyone already removed
        // from the map was gone. Keep walking. Remember the soonest delay
        // only if nobody can connect on this pass.
        var soonestDelay: TimeInterval?
        func noteDelay(_ delay: TimeInterval) {
            if let current = soonestDelay {
                soonestDelay = min(current, delay)
            } else {
                soonestDelay = delay
            }
        }

        for candidate in ordered {
            guard candidate.isConnectable else {
                candidatesByID.removeValue(forKey: candidate.peripheralID)
                continue
            }

            if let cooldownUntil = redundantLinkCooldownUntil[candidate.peripheralID],
               now < cooldownUntil {
                noteDelay(cooldownUntil.timeIntervalSince(now))
                continue
            }

            if let delay = weakLinkRetryDelay(for: candidate, now: now) {
                noteDelay(delay)
                continue
            }

            if let delay = disconnectSettleDelay(for: candidate, now: now) {
                noteDelay(delay)
                continue
            }

            if isAlreadyConnectingOrConnected(candidate.peripheralID) {
                candidatesByID.removeValue(forKey: candidate.peripheralID)
                continue
            }

            candidatesByID.removeValue(forKey: candidate.peripheralID)
            return .connect(candidate)
        }

        if let soonestDelay {
            return .retryAfter(soonestDelay)
        }
        return .none
    }

    func recordConnectionAttempt(at now: Date) {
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
        at now: Date
    ) {
        candidatesByID.removeValue(forKey: peripheralID)
        redundantLinkCooldownUntil[peripheralID] = now.addingTimeInterval(cooldown)
    }

    func recordConnectionFailure(peripheralID: String) {
        failureCounts[peripheralID, default: 0] += 1
    }

    func recordDisconnectError(peripheralID: String, at now: Date) {
        recentDisconnects[peripheralID] = now
    }

    func recordConnectionTimeout(peripheralID: String, at now: Date) {
        recentConnectTimeouts[peripheralID] = now
        recordConnectionFailure(peripheralID: peripheralID)
    }

    func pruneConnectionTimeouts(before cutoff: Date) {
        recentConnectTimeouts = recentConnectTimeouts.filter { $0.value >= cutoff }
        recentDisconnects = recentDisconnects.filter { $0.value >= cutoff }
        redundantLinkCooldownUntil = redundantLinkCooldownUntil.filter { $0.value > Date() }
    }

    func reset() {
        lastGlobalConnectAttempt = .distantPast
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
        now: Date
    ) -> Int {
        if connectedCount == 0 {
            // If every live peer link is gone, lift redundant-link suppression
            // immediately so we can reconnect on whichever UUID answers first.
            redundantLinkCooldownUntil.removeAll()
            if lastIsolatedAt == nil { lastIsolatedAt = now }
            let isolatedAt = lastIsolatedAt ?? now
            let elapsed = now.timeIntervalSince(isolatedAt)
            dynamicRSSIThreshold = elapsed > TransportConfig.bleIsolationRelaxThresholdSeconds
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

    private func rateLimitRetryDelay(now: Date) -> TimeInterval? {
        let elapsed = now.timeIntervalSince(lastGlobalConnectAttempt)
        guard elapsed < connectRateLimitInterval else { return nil }
        return connectRateLimitInterval - elapsed + 0.05
    }

    private func weakLinkRetryDelay(
        for candidate: BLEConnectionCandidate<Peripheral>,
        now: Date
    ) -> TimeInterval? {
        guard let lastTimeout = recentConnectTimeouts[candidate.peripheralID] else { return nil }
        let elapsed = now.timeIntervalSince(lastTimeout)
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
        now: Date
    ) -> TimeInterval? {
        guard let lastDisconnect = recentDisconnects[candidate.peripheralID] else { return nil }
        let remaining = TransportConfig.bleDisconnectDiscoveryIgnoreSeconds - now.timeIntervalSince(lastDisconnect)
        guard remaining > 0 else { return nil }
        return remaining + 0.05
    }

    private func score(_ candidate: BLEConnectionCandidate<Peripheral>, now: Date) -> Int {
        let failures = failureCounts[candidate.peripheralID] ?? 0
        let penalty = min(20, 1 << min(4, failures))
        let timeoutBias = recentConnectTimeouts[candidate.peripheralID].map {
            now.timeIntervalSince($0) < 60 ? 10 : 0
        } ?? 0
        let base = (candidate.isConnectable ? 1000 : 0) + (candidate.rssi + 100) * 2
        let recency = -Int(now.timeIntervalSince(candidate.discoveredAt) * 10)
        return base + recency - penalty - timeoutBias
    }
}
