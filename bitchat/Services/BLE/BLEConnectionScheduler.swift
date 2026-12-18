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
    private static var maxTrackedFailureEntries: Int { 512 }
    private var failureCounts: [String: Int] = [:]
    private var lastFailureAt: [String: Date] = [:]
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
        now: Date,
        isBackground: Bool = false
    ) -> BLEDiscoveryDecision {
        guard candidate.isConnectable else { return .ignore }

        if let cooldownUntil = redundantLinkCooldownUntil[candidate.peripheralID],
           now < cooldownUntil {
            return .ignore
        }

        // In background, CoreBluetooth coalesces duplicates (`AllowDuplicates`
        // is ignored by iOS) and delivers `didDiscover` at most once per
        // peripheral RPA per scan session. Never park that single wake in a
        // maintenance queue over RSSI — maintenance timers are suspended while
        // at rest, so queuing would silently lose the encounter.
        if !isBackground && candidate.rssi <= dynamicRSSIThreshold {
            enqueue(candidate)
            return .queued
        }

        if connectedOrConnectingCount >= maxCentralLinks {
            enqueue(candidate)
            return .queued
        }

        // In background, connect immediately when slots are available rather
        // than scheduling a 0.5s retry timer that could freeze if iOS suspends
        // the wake window.
        if !isBackground, let retryDelay = rateLimitRetryDelay(now: now) {
            enqueue(candidate)
            return .scheduleRetry(after: retryDelay)
        }

        if let existingState {
            if existingState.isConnected || existingState.isConnecting {
                return .ignore
            }

            if !isBackground,
               let lastAttempt = existingState.lastConnectionAttempt,
               now.timeIntervalSince(lastAttempt) < 2.0 {
                return .ignore
            }
        }

        if !isBackground {
            if let lastTimeout = recentConnectTimeouts[candidate.peripheralID],
               now.timeIntervalSince(lastTimeout) < TransportConfig.bleTimeoutDiscoveryIgnoreSeconds {
                return .ignore
            }

            if let lastDisconnect = recentDisconnects[candidate.peripheralID],
               now.timeIntervalSince(lastDisconnect) < TransportConfig.bleDisconnectDiscoveryIgnoreSeconds {
                return .ignore
            }
        } else {
            if let lastTimeout = recentConnectTimeouts[candidate.peripheralID],
               now.timeIntervalSince(lastTimeout) < TransportConfig.bleDisconnectDiscoveryIgnoreSeconds {
                let remaining = max(0.1, TransportConfig.bleDisconnectDiscoveryIgnoreSeconds - now.timeIntervalSince(lastTimeout))
                enqueue(candidate)
                return .scheduleRetry(after: remaining)
            }

            if let lastDisconnect = recentDisconnects[candidate.peripheralID],
               now.timeIntervalSince(lastDisconnect) < TransportConfig.bleDisconnectDiscoveryIgnoreSeconds {
                let remaining = max(0.1, TransportConfig.bleDisconnectDiscoveryIgnoreSeconds - now.timeIntervalSince(lastDisconnect))
                enqueue(candidate)
                return .scheduleRetry(after: remaining)
            }
        }

        switch peripheralState {
        case .disconnected:
            return .connectNow
        case .connecting, .connected:
            return .cancelStaleConnection
        }
    }

    /// Returns `true` only when `candidate` passes every discovery admission
    /// gate (connectable, `.disconnected`, redundant-link cooldown, foreground
    /// RSSI and connect rate limit, existing-link state, and timeout/disconnect
    /// suppression) so preempting a speculative background pending connect will
    /// actually yield an immediate `.connectNow`.
    func canConnectImmediatelyIfSlotAvailable(
        _ candidate: BLEConnectionCandidate<Peripheral>,
        existingState: BLEExistingConnectionState?,
        peripheralState: BLEPeripheralConnectionState,
        now: Date,
        isBackground: Bool = false
    ) -> Bool {
        guard candidate.isConnectable,
              peripheralState == .disconnected else { return false }

        if let cooldownUntil = redundantLinkCooldownUntil[candidate.peripheralID],
           now < cooldownUntil {
            return false
        }

        if !isBackground && candidate.rssi <= dynamicRSSIThreshold {
            return false
        }

        if !isBackground && rateLimitRetryDelay(now: now) != nil {
            return false
        }

        if let existingState {
            if existingState.isConnected || existingState.isConnecting {
                return false
            }
            if !isBackground,
               let lastAttempt = existingState.lastConnectionAttempt,
               now.timeIntervalSince(lastAttempt) < 2.0 {
                return false
            }
        }

        let timeoutWindow = isBackground
            ? TransportConfig.bleDisconnectDiscoveryIgnoreSeconds
            : TransportConfig.bleTimeoutDiscoveryIgnoreSeconds
        if let lastTimeout = recentConnectTimeouts[candidate.peripheralID],
           now.timeIntervalSince(lastTimeout) < timeoutWindow {
            return false
        }
        if let lastDisconnect = recentDisconnects[candidate.peripheralID],
           now.timeIntervalSince(lastDisconnect) < TransportConfig.bleDisconnectDiscoveryIgnoreSeconds {
            return false
        }

        return true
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

        var earliestRetryDelay: TimeInterval?
        for candidate in ordered {
            candidatesByID.removeValue(forKey: candidate.peripheralID)
            guard candidate.isConnectable else { continue }

            if let cooldownUntil = redundantLinkCooldownUntil[candidate.peripheralID],
               now < cooldownUntil {
                continue
            }

            if let delay = weakLinkRetryDelay(for: candidate, now: now) {
                enqueue(candidate)
                earliestRetryDelay = earliestRetryDelay.map { min($0, delay) } ?? delay
                continue
            }

            if let delay = disconnectSettleDelay(for: candidate, now: now) {
                enqueue(candidate)
                earliestRetryDelay = earliestRetryDelay.map { min($0, delay) } ?? delay
                continue
            }

            if isAlreadyConnectingOrConnected(candidate.peripheralID) {
                continue
            }

            return .connect(candidate)
        }

        if let earliestRetryDelay {
            return .retryAfter(earliestRetryDelay)
        }
        return .none
    }

    func recordConnectionAttempt(at now: Date) {
        lastGlobalConnectAttempt = now
    }

    func recordConnectionSuccess(peripheralID: String) {
        failureCounts.removeValue(forKey: peripheralID)
        lastFailureAt.removeValue(forKey: peripheralID)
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

    func isInRedundantLinkCooldown(peripheralID: String, now: Date) -> Bool {
        guard let cooldownUntil = redundantLinkCooldownUntil[peripheralID] else { return false }
        return now < cooldownUntil
    }

    func recordConnectionFailure(peripheralID: String, at now: Date = Date()) {
        failureCounts[peripheralID, default: 0] += 1
        lastFailureAt[peripheralID] = now
        if failureCounts.count > Self.maxTrackedFailureEntries,
           let oldestKey = lastFailureAt.min(by: { $0.value < $1.value })?.key {
            failureCounts.removeValue(forKey: oldestKey)
            lastFailureAt.removeValue(forKey: oldestKey)
        }
    }

    func recordDisconnectError(peripheralID: String, at now: Date) {
        recentDisconnects[peripheralID] = now
    }

    func recordConnectionTimeout(peripheralID: String, at now: Date) {
        recentConnectTimeouts[peripheralID] = now
        recordConnectionFailure(peripheralID: peripheralID, at: now)
    }

    func pruneConnectionTimeouts(before cutoff: Date) {
        recentConnectTimeouts = recentConnectTimeouts.filter { $0.value >= cutoff }
        recentDisconnects = recentDisconnects.filter { $0.value >= cutoff }
        lastFailureAt = lastFailureAt.filter { $0.value >= cutoff }
        failureCounts = failureCounts.filter { lastFailureAt[$0.key] != nil }
        redundantLinkCooldownUntil = redundantLinkCooldownUntil.filter { $0.value > Date() }
    }

    func reset() {
        lastGlobalConnectAttempt = .distantPast
        candidatesByID.removeAll()
        failureCounts.removeAll()
        lastFailureAt.removeAll()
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

    var queuedCandidateCount: Int {
        candidatesByID.count
    }

    func rateLimitRetryDelay(now: Date) -> TimeInterval? {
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
