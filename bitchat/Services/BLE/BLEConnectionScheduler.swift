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
    private let reservedFringeLinks: Int
    private let fringeLinkRSSICeiling: Int
    private let fringeLinkRSSIFloor: Int
    private let connectRateLimitInterval: TimeInterval
    private let candidateCap: Int
    private let weakLinkCooldownSeconds: TimeInterval
    private let weakLinkRSSICutoff: Int

    private var lastGlobalConnectAttempt: ContinuousClock.Instant?
    private var candidatesByID: [String: BLEConnectionCandidate<Peripheral>] = [:]
    private static var maxTrackedFailureEntries: Int { 512 }
    private var failureCounts: [String: Int] = [:]
    private var lastFailureAt: [String: ContinuousClock.Instant] = [:]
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

    private var strongLinkBudget: Int {
        max(0, maxCentralLinks - reservedFringeLinks)
    }

    func isFringeCandidate(rssi: Int) -> Bool {
        BLELinkStateStore.isFringeRSSI(
            rssi,
            rssiCeiling: fringeLinkRSSICeiling,
            rssiFloor: fringeLinkRSSIFloor
        )
    }

    init(
        maxCentralLinks: Int = TransportConfig.bleMaxCentralLinks,
        reservedFringeLinks: Int = TransportConfig.bleReservedFringeLinks,
        fringeLinkRSSICeiling: Int = TransportConfig.bleFringeLinkRSSICeiling,
        fringeLinkRSSIFloor: Int = TransportConfig.bleFringeLinkRSSIFloor,
        connectRateLimitInterval: TimeInterval = TransportConfig.bleConnectRateLimitInterval,
        candidateCap: Int = TransportConfig.bleConnectionCandidatesMax,
        weakLinkCooldownSeconds: TimeInterval = TransportConfig.bleWeakLinkCooldownSeconds,
        weakLinkRSSICutoff: Int = TransportConfig.bleWeakLinkRSSICutoff,
        dynamicRSSIThreshold: Int = TransportConfig.bleDynamicRSSIThresholdDefault
    ) {
        self.maxCentralLinks = maxCentralLinks
        self.reservedFringeLinks = min(max(0, reservedFringeLinks), max(0, maxCentralLinks - 1))
        self.fringeLinkRSSICeiling = max(fringeLinkRSSICeiling, fringeLinkRSSIFloor)
        self.fringeLinkRSSIFloor = min(fringeLinkRSSICeiling, fringeLinkRSSIFloor)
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
        fringeLinkCount: Int = 0,
        existingState: BLEExistingConnectionState?,
        peripheralState: BLEPeripheralConnectionState,
        now: ContinuousClock.Instant,
        isBackground: Bool = false
    ) -> BLEDiscoveryDecision {
        guard candidate.isConnectable else { return .ignore }

        if let cooldownUntil = redundantLinkCooldownUntil[candidate.peripheralID],
           now < cooldownUntil {
            return .ignore
        }

        if let existingState, existingState.isConnected || existingState.isConnecting {
            return .ignore
        }

        let onlyReservedFringeSlotsRemain = areOnlyReservedFringeSlotsOpen(
            connectedOrConnectingCount: connectedOrConnectingCount,
            fringeLinkCount: fringeLinkCount
        )
        let isFringe = isFringeCandidate(rssi: candidate.rssi)
        // When all normal strong slots are full and only the reserved fringe
        // slot remains, admit a non-cooled-down fringe peer directly even if
        // `dynamicRSSIThreshold` has tightened to -85/-90 dBm.
        let qualifiesForReservedFringeSlot = !isBackground
            && onlyReservedFringeSlotsRemain
            && isFringe
            && weakLinkRetryDelay(for: candidate, now: now) == nil

        // In background, CoreBluetooth coalesces duplicates (`AllowDuplicates`
        // is ignored by iOS) and delivers `didDiscover` at most once per
        // peripheral RPA per scan session. Never park that single wake in a
        // maintenance queue over RSSI — maintenance timers are suspended while
        // at rest, so queuing would silently lose the encounter.
        if !isBackground && !qualifiesForReservedFringeSlot && candidate.rssi <= dynamicRSSIThreshold {
            enqueue(candidate)
            return .queued
        }

        if connectedOrConnectingCount >= maxCentralLinks {
            enqueue(candidate)
            return .queued
        }

        // In foreground, keep `reservedFringeLinks` slot(s) open for fringe peers
        // instead of letting a 6th close neighbor consume the final central slot.
        // Background wakes stay unrestricted so single coalesced encounters are
        // never dropped.
        if !isBackground && onlyReservedFringeSlotsRemain && !isFringe {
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

        if let existingState,
           !isBackground,
           let lastAttempt = existingState.lastConnectionAttempt,
           lastAttempt.duration(to: now) < .seconds(2) {
            return .ignore
        }

        if !isBackground {
            if let lastTimeout = recentConnectTimeouts[candidate.peripheralID],
               lastTimeout.duration(to: now) < .seconds(TransportConfig.bleTimeoutDiscoveryIgnoreSeconds) {
                return .ignore
            }

            if let lastDisconnect = recentDisconnects[candidate.peripheralID],
               lastDisconnect.duration(to: now) < .seconds(TransportConfig.bleDisconnectDiscoveryIgnoreSeconds) {
                return .ignore
            }
        } else {
            if let lastTimeout = recentConnectTimeouts[candidate.peripheralID],
               lastTimeout.duration(to: now) < .seconds(TransportConfig.bleDisconnectDiscoveryIgnoreSeconds) {
                let remaining = max(0.1, TransportConfig.bleDisconnectDiscoveryIgnoreSeconds - Self.seconds(from: lastTimeout, to: now))
                enqueue(candidate)
                return .scheduleRetry(after: remaining)
            }

            if let lastDisconnect = recentDisconnects[candidate.peripheralID],
               lastDisconnect.duration(to: now) < .seconds(TransportConfig.bleDisconnectDiscoveryIgnoreSeconds) {
                let remaining = max(0.1, TransportConfig.bleDisconnectDiscoveryIgnoreSeconds - Self.seconds(from: lastDisconnect, to: now))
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
    /// RSSI / fringe-slot reservation and connect rate limit, existing-link state,
    /// and timeout/disconnect suppression) so preempting a speculative background
    /// pending connect will actually yield an immediate `.connectNow`.
    func canConnectImmediatelyIfSlotAvailable(
        _ candidate: BLEConnectionCandidate<Peripheral>,
        connectedOrConnectingCountAfterEviction: Int = 0,
        fringeLinkCountAfterEviction: Int = 0,
        existingState: BLEExistingConnectionState?,
        peripheralState: BLEPeripheralConnectionState,
        now: ContinuousClock.Instant,
        isBackground: Bool = false
    ) -> Bool {
        guard candidate.isConnectable,
              peripheralState == .disconnected else { return false }

        if let cooldownUntil = redundantLinkCooldownUntil[candidate.peripheralID],
           now < cooldownUntil {
            return false
        }

        let onlyReservedFringeSlotsRemain = areOnlyReservedFringeSlotsOpen(
            connectedOrConnectingCount: connectedOrConnectingCountAfterEviction,
            fringeLinkCount: fringeLinkCountAfterEviction
        )
        let isFringe = isFringeCandidate(rssi: candidate.rssi)
        let qualifiesForReservedFringeSlot = !isBackground
            && onlyReservedFringeSlotsRemain
            && isFringe
            && weakLinkRetryDelay(for: candidate, now: now) == nil

        if !isBackground && !qualifiesForReservedFringeSlot && candidate.rssi <= dynamicRSSIThreshold {
            return false
        }

        if connectedOrConnectingCountAfterEviction >= maxCentralLinks {
            return false
        }

        if !isBackground && onlyReservedFringeSlotsRemain && !isFringe {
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
               lastAttempt.duration(to: now) < .seconds(2) {
                return false
            }
        }

        let timeoutWindow = isBackground
            ? TransportConfig.bleDisconnectDiscoveryIgnoreSeconds
            : TransportConfig.bleTimeoutDiscoveryIgnoreSeconds
        if let lastTimeout = recentConnectTimeouts[candidate.peripheralID],
           lastTimeout.duration(to: now) < .seconds(timeoutWindow) {
            return false
        }
        if let lastDisconnect = recentDisconnects[candidate.peripheralID],
           lastDisconnect.duration(to: now) < .seconds(TransportConfig.bleDisconnectDiscoveryIgnoreSeconds) {
            return false
        }

        return true
    }

    func enqueue(_ candidate: BLEConnectionCandidate<Peripheral>) {
        candidatesByID[candidate.peripheralID] = candidate
        if candidatesByID.count > candidateCap {
            // Protect a small slice of fringe candidates so a dense crowd of
            // strong peers cannot evict every distant bridge candidate.
            let protectedFringeSlice = reservedFringeLinks > 0
                ? min(candidateCap / 4, max(1, reservedFringeLinks * 8))
                : 0
            let evictionPool: [BLEConnectionCandidate<Peripheral>]
            if protectedFringeSlice > 0 {
                let fringeCount = candidatesByID.values.reduce(0) { count, item in
                    count + (isFringeCandidate(rssi: item.rssi) ? 1 : 0)
                }
                if fringeCount <= protectedFringeSlice {
                    let nonFringe = candidatesByID.values.filter { !isFringeCandidate(rssi: $0.rssi) }
                    evictionPool = nonFringe.isEmpty ? Array(candidatesByID.values) : nonFringe
                } else {
                    evictionPool = Array(candidatesByID.values)
                }
            } else {
                evictionPool = Array(candidatesByID.values)
            }

            // Evict the worst candidate in the pool (lowest RSSI, tie-breaking on newest discoveredAt).
            if let worstKey = evictionPool.min(by: { lhs, rhs in
                if lhs.rssi != rhs.rssi { return lhs.rssi < rhs.rssi }
                return lhs.discoveredAt > rhs.discoveredAt
            })?.peripheralID {
                candidatesByID.removeValue(forKey: worstKey)
            }
        }
    }

    func hasEligibleQueuedCandidate(
        connectedOrConnectingCount: Int,
        fringeLinkCount: Int = 0,
        isBackground: Bool = false
    ) -> Bool {
        guard connectedOrConnectingCount < maxCentralLinks, !candidatesByID.isEmpty else {
            return false
        }
        if !isBackground,
           areOnlyReservedFringeSlotsOpen(
               connectedOrConnectingCount: connectedOrConnectingCount,
               fringeLinkCount: fringeLinkCount
           ) {
            return candidatesByID.values.contains { isFringeCandidate(rssi: $0.rssi) }
        }
        return true
    }

    func nextCandidate(
        connectedOrConnectingCount: Int,
        fringeLinkCount: Int = 0,
        isAlreadyConnectingOrConnected: (String) -> Bool,
        now: ContinuousClock.Instant,
        isBackground: Bool = false
    ) -> BLEConnectionQueueDecision<Peripheral> {
        guard connectedOrConnectingCount < maxCentralLinks else { return .none }
        guard !candidatesByID.isEmpty else { return .none }

        let onlyReservedFringeSlotsRemain = !isBackground && areOnlyReservedFringeSlotsOpen(
            connectedOrConnectingCount: connectedOrConnectingCount,
            fringeLinkCount: fringeLinkCount
        )
        let eligibleCandidates: [BLEConnectionCandidate<Peripheral>]
        if onlyReservedFringeSlotsRemain {
            eligibleCandidates = candidatesByID.values.filter { isFringeCandidate(rssi: $0.rssi) }
            guard !eligibleCandidates.isEmpty else { return .none }
        } else {
            eligibleCandidates = Array(candidatesByID.values)
        }

        // Mirror `handleDiscovery`: background queue drains skip the 0.5 s
        // foreground rate limit so a retry timer cannot freeze if iOS suspends
        // the wake window.
        if !isBackground, let retryDelay = rateLimitRetryDelay(now: now) {
            return .retryAfter(retryDelay)
        }

        // Sort once by descending score only when actually selecting a connection target.
        let ordered = eligibleCandidates.sorted { score($0, now: now) > score($1, now: now) }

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

    func recordConnectionAttempt(at now: ContinuousClock.Instant) {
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
        at now: ContinuousClock.Instant
    ) {
        candidatesByID.removeValue(forKey: peripheralID)
        redundantLinkCooldownUntil[peripheralID] = now.advanced(by: .seconds(cooldown))
    }

    func isInRedundantLinkCooldown(peripheralID: String, now: ContinuousClock.Instant) -> Bool {
        guard let cooldownUntil = redundantLinkCooldownUntil[peripheralID] else { return false }
        return now < cooldownUntil
    }

    func recordConnectionFailure(peripheralID: String, at now: ContinuousClock.Instant = ContinuousClock.now) {
        failureCounts[peripheralID, default: 0] += 1
        lastFailureAt[peripheralID] = now
        if failureCounts.count > Self.maxTrackedFailureEntries,
           let oldestKey = lastFailureAt.min(by: { $0.value < $1.value })?.key {
            failureCounts.removeValue(forKey: oldestKey)
            lastFailureAt.removeValue(forKey: oldestKey)
        }
    }

    func recordDisconnectError(peripheralID: String, at now: ContinuousClock.Instant) {
        recentDisconnects[peripheralID] = now
    }

    func recordConnectionTimeout(peripheralID: String, at now: ContinuousClock.Instant) {
        recentConnectTimeouts[peripheralID] = now
        recordConnectionFailure(peripheralID: peripheralID, at: now)
    }

    func pruneConnectionTimeouts(olderThan window: TimeInterval, now: ContinuousClock.Instant) {
        let window = Duration.seconds(window)
        recentConnectTimeouts = recentConnectTimeouts.filter { $0.value.duration(to: now) <= window }
        recentDisconnects = recentDisconnects.filter { $0.value.duration(to: now) <= window }
        lastFailureAt = lastFailureAt.filter { $0.value.duration(to: now) <= window }
        failureCounts = failureCounts.filter { lastFailureAt[$0.key] != nil }
        redundantLinkCooldownUntil = redundantLinkCooldownUntil.filter { $0.value > now }
    }

    func reset() {
        lastGlobalConnectAttempt = nil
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

    private func areOnlyReservedFringeSlotsOpen(
        connectedOrConnectingCount: Int,
        fringeLinkCount: Int
    ) -> Bool {
        guard reservedFringeLinks > 0 else { return false }
        let clampedFringe = min(max(0, fringeLinkCount), max(0, connectedOrConnectingCount))
        let strongLinkCount = max(0, connectedOrConnectingCount - clampedFringe)
        return clampedFringe < reservedFringeLinks && strongLinkCount >= strongLinkBudget
    }

    func rateLimitRetryDelay(now: ContinuousClock.Instant) -> TimeInterval? {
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
