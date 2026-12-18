import Foundation
import Testing
@testable import bitchat

struct BLEConnectionSchedulerTests {
    @Test
    func discoveryQueuesWeakSignalCandidates() {
        let scheduler = BLEConnectionScheduler<String>(dynamicRSSIThreshold: -80)
        let now = Date()
        let candidate = makeCandidate(id: "p1", rssi: -85, now: now)

        let decision = scheduler.handleDiscovery(
            candidate,
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now
        )

        #expect(decision == .queued)
        #expect(scheduler.candidateCount == 1)
    }

    @Test
    func discoveryQueuesAndSchedulesRetryWhenRateLimited() {
        let scheduler = BLEConnectionScheduler<String>(connectRateLimitInterval: 1.0)
        let now = Date()
        scheduler.recordConnectionAttempt(at: now)

        let decision = scheduler.handleDiscovery(
            makeCandidate(id: "p1", rssi: -50, now: now),
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.addingTimeInterval(0.25)
        )

        guard case .scheduleRetry(let delay) = decision else {
            Issue.record("Expected scheduleRetry, got \(decision)")
            return
        }
        #expect(delay > 0)
        #expect(scheduler.candidateCount == 1)
    }

    @Test
    func nextCandidateSelectsBestScoredCandidate() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date()
        scheduler.enqueue(makeCandidate(id: "weak", rssi: -88, now: now))
        scheduler.enqueue(makeCandidate(id: "strong", rssi: -60, now: now.addingTimeInterval(1)))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(2)
        )

        guard case .connect(let candidate) = decision else {
            Issue.record("Expected connect decision")
            return
        }
        #expect(candidate.peripheralID == "strong")
    }

    @Test
    func enqueueReplacesExistingPeripheralCandidate() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date()
        scheduler.enqueue(makeCandidate(id: "same", rssi: -90, now: now))
        scheduler.enqueue(makeCandidate(id: "same", rssi: -55, now: now.addingTimeInterval(1)))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(2)
        )

        guard case .connect(let candidate) = decision else {
            Issue.record("Expected connect decision")
            return
        }
        #expect(scheduler.candidateCount == 0)
        #expect(candidate.peripheralID == "same")
        #expect(candidate.rssi == -55)
    }

    @Test
    func weakTimedOutCandidateIsRequeuedWithRetryDelay() {
        let scheduler = BLEConnectionScheduler<String>(
            weakLinkCooldownSeconds: 30,
            weakLinkRSSICutoff: -90
        )
        let now = Date()
        scheduler.recordConnectionTimeout(peripheralID: "weak", at: now)
        scheduler.enqueue(makeCandidate(id: "weak", rssi: -95, now: now))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(5)
        )

        guard case .retryAfter(let delay) = decision else {
            Issue.record("Expected retryAfter decision")
            return
        }
        #expect(delay == 15)
        #expect(scheduler.candidateCount == 1)
    }

    @Test
    func disconnectErrorOnlyBrieflyBlocksRediscovery() {
        // A dropped established connection (walked out of range) gets a short
        // settle window, not the full connect-timeout backoff.
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date()
        scheduler.recordDisconnectError(peripheralID: "p1", at: now)

        let during = scheduler.handleDiscovery(
            makeCandidate(id: "p1", rssi: -80, now: now.addingTimeInterval(1)),
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.addingTimeInterval(1)
        )
        #expect(during == .ignore)

        let afterWindow = now.addingTimeInterval(TransportConfig.bleDisconnectDiscoveryIgnoreSeconds + 1)
        let after = scheduler.handleDiscovery(
            makeCandidate(id: "p1", rssi: -80, now: afterWindow),
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: afterWindow
        )
        #expect(after == .connectNow)
    }

    @Test
    func disconnectSettleWindowAppliesToQueuedCandidates() {
        // A candidate can already be queued when its peripheral drops (weak
        // adverts are enqueued even while connected). The post-disconnect
        // queue drain must honor the settle window, not reconnect instantly.
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date()
        scheduler.enqueue(makeCandidate(id: "p1", rssi: -85, now: now))
        scheduler.recordDisconnectError(peripheralID: "p1", at: now)

        let during = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(0.1)
        )
        guard case .retryAfter(let delay) = during else {
            Issue.record("Expected retryAfter during settle window, got \(during)")
            return
        }
        #expect(delay > 0)
        #expect(scheduler.candidateCount == 1)

        let after = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(TransportConfig.bleDisconnectDiscoveryIgnoreSeconds + 1)
        )
        guard case .connect(let candidate) = after else {
            Issue.record("Expected connect after settle window, got \(after)")
            return
        }
        #expect(candidate.peripheralID == "p1")
    }

    @Test
    func connectTimeoutBlocksRediscoveryForFullWindow() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date()
        scheduler.recordConnectionTimeout(peripheralID: "p1", at: now)

        let midWindow = scheduler.handleDiscovery(
            makeCandidate(id: "p1", rssi: -80, now: now.addingTimeInterval(10)),
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.addingTimeInterval(10)
        )
        #expect(midWindow == .ignore)
    }

    @Test
    func repeatedTimeoutsDoNotTightenGlobalRSSIThreshold() {
        // Flaky links are penalized per-peripheral only; timeouts from a few
        // distant peers must not blind us to every other edge-of-range peer.
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date()
        scheduler.recordConnectionTimeout(peripheralID: "p1", at: now)
        scheduler.recordConnectionTimeout(peripheralID: "p2", at: now)
        scheduler.recordConnectionTimeout(peripheralID: "p3", at: now)

        let threshold = scheduler.updateRSSIThreshold(
            connectedCount: 1,
            connectedOrConnectingLinkCount: 1,
            now: now.addingTimeInterval(1)
        )

        #expect(threshold == TransportConfig.bleDynamicRSSIThresholdDefault)
    }

    @Test
    func isolationRelaxesRSSIThresholdOverTime() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date()

        let initial = scheduler.updateRSSIThreshold(
            connectedCount: 0,
            connectedOrConnectingLinkCount: 0,
            now: now
        )
        #expect(initial == TransportConfig.bleRSSIIsolatedBase)

        let relaxed = scheduler.updateRSSIThreshold(
            connectedCount: 0,
            connectedOrConnectingLinkCount: 0,
            now: now.addingTimeInterval(TransportConfig.bleIsolationRelaxThresholdSeconds + 1)
        )
        #expect(relaxed == TransportConfig.bleRSSIIsolatedRelaxed)
    }

    @Test
    func rssiThresholdTightensWhenCandidateQueueIsFull() {
        let scheduler = BLEConnectionScheduler<String>(candidateCap: 2)
        let now = Date()
        scheduler.enqueue(makeCandidate(id: "p1", rssi: -65, now: now))
        scheduler.enqueue(makeCandidate(id: "p2", rssi: -66, now: now))

        let threshold = scheduler.updateRSSIThreshold(
            connectedCount: 1,
            connectedOrConnectingLinkCount: 1,
            now: now
        )

        #expect(threshold == TransportConfig.bleRSSIConnectedThreshold)
    }

    @Test
    func redundantLinkRetirementSuppressesReconnectUntilCooldownOrIsolation() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date()
        let candidate = makeCandidate(id: "redundant-uuid", rssi: -55, now: now)

        scheduler.enqueue(candidate)
        scheduler.recordRedundantLinkRetirement(peripheralID: "redundant-uuid", cooldown: 30, at: now)
        #expect(scheduler.candidateCount == 0)

        let duringCooldown = scheduler.handleDiscovery(
            candidate,
            connectedOrConnectingCount: 1,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.addingTimeInterval(0.2)
        )
        #expect(duringCooldown == .ignore)

        // After cooldown elapses, the UUID is connectable again.
        let afterCooldown = scheduler.handleDiscovery(
            candidate,
            connectedOrConnectingCount: 1,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.addingTimeInterval(31)
        )
        #expect(afterCooldown == .connectNow)

        // Re-arming cooldown and losing all connected peers lifts suppression immediately.
        scheduler.recordRedundantLinkRetirement(peripheralID: "redundant-uuid", cooldown: 30, at: now)
        _ = scheduler.updateRSSIThreshold(
            connectedCount: 0,
            connectedOrConnectingLinkCount: 0,
            now: now.addingTimeInterval(1)
        )
        let afterIsolation = scheduler.handleDiscovery(
            candidate,
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.addingTimeInterval(1)
        )
        #expect(afterIsolation == .connectNow)
    }

    @Test
    func backgroundDiscoveryBypassesRSSIGateAndConnectRateLimit() {
        let scheduler = BLEConnectionScheduler<String>(
            connectRateLimitInterval: 1.0,
            dynamicRSSIThreshold: -80
        )
        let now = Date()
        scheduler.recordConnectionAttempt(at: now)

        // In background, CoreBluetooth delivers a single coalesced didDiscover
        // per RPA — weak RSSI and the foreground 0.5s/1.0s connect rate limit
        // must not defer the peer onto a suspended maintenance timer.
        let decision = scheduler.handleDiscovery(
            makeCandidate(id: "bg-weak", rssi: -98, now: now.addingTimeInterval(0.1)),
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.addingTimeInterval(0.1),
            isBackground: true
        )
        #expect(decision == .connectNow)
    }

    @Test
    func backgroundDiscoverySchedulesShortRetryDuringDisconnectSettleWindow() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date()
        scheduler.recordDisconnectError(peripheralID: "p-bg", at: now)

        let decision = scheduler.handleDiscovery(
            makeCandidate(id: "p-bg", rssi: -88, now: now.addingTimeInterval(0.5)),
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.addingTimeInterval(0.5),
            isBackground: true
        )
        guard case .scheduleRetry(let delay) = decision else {
            Issue.record("Expected scheduleRetry during background settle window, got \(decision)")
            return
        }
        #expect(delay > 0)
        #expect(scheduler.candidateCount == 1)
    }

    @Test
    func backgroundDiscoveryHonorsRedundantLinkCooldown() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date()
        scheduler.recordRedundantLinkRetirement(peripheralID: "dup-bg", cooldown: 30, at: now)

        #expect(scheduler.isInRedundantLinkCooldown(peripheralID: "dup-bg", now: now.addingTimeInterval(5)))
        #expect(!scheduler.isInRedundantLinkCooldown(peripheralID: "dup-bg", now: now.addingTimeInterval(31)))

        let duringCooldown = scheduler.handleDiscovery(
            makeCandidate(id: "dup-bg", rssi: -60, now: now.addingTimeInterval(5)),
            connectedOrConnectingCount: 1,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.addingTimeInterval(5),
            isBackground: true
        )
        #expect(duringCooldown == .ignore)
    }

    @Test
    func preemptionEligibilityEnforcesForegroundAdmissionGates() {
        let scheduler = BLEConnectionScheduler<String>(
            connectRateLimitInterval: 1.0,
            dynamicRSSIThreshold: -80
        )
        let now = Date()

        // Weak foreground advertisement that would only be queued must not preempt.
        #expect(!scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "weak-fg", rssi: -88, now: now),
            existingState: nil,
            peripheralState: .disconnected,
            now: now,
            isBackground: false
        ))

        // Strong foreground advertisement blocked by connect rate limit must not preempt.
        scheduler.recordConnectionAttempt(at: now)
        #expect(!scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "rate-limited", rssi: -55, now: now.addingTimeInterval(0.2)),
            existingState: nil,
            peripheralState: .disconnected,
            now: now.addingTimeInterval(0.2),
            isBackground: false
        ))

        // Recently timed-out peripheral must not preempt in foreground or background.
        let later = now.addingTimeInterval(2.0)
        scheduler.recordConnectionTimeout(peripheralID: "timed-out", at: later)
        #expect(!scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "timed-out", rssi: -55, now: later.addingTimeInterval(1.0)),
            existingState: nil,
            peripheralState: .disconnected,
            now: later.addingTimeInterval(1.0),
            isBackground: false
        ))
        #expect(!scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "timed-out", rssi: -55, now: later.addingTimeInterval(1.0)),
            existingState: nil,
            peripheralState: .disconnected,
            now: later.addingTimeInterval(1.0),
            isBackground: true
        ))

        // Recently disconnected peripheral in settle window must not preempt.
        scheduler.recordDisconnectError(peripheralID: "recent-disc", at: later)
        #expect(!scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "recent-disc", rssi: -55, now: later.addingTimeInterval(1.0)),
            existingState: nil,
            peripheralState: .disconnected,
            now: later.addingTimeInterval(1.0),
            isBackground: false
        ))

        // Strong eligible foreground discovery and weak eligible background discovery may preempt.
        #expect(scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "eligible-fg", rssi: -60, now: later),
            existingState: nil,
            peripheralState: .disconnected,
            now: later,
            isBackground: false
        ))
        #expect(scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "eligible-bg", rssi: -96, now: now.addingTimeInterval(0.1)),
            existingState: nil,
            peripheralState: .disconnected,
            now: now.addingTimeInterval(0.1),
            isBackground: true
        ))
    }

    @Test
    func reservedWeakLinkSlotHoldsFinalSlotForFringePeerInDenseCluster() {
        let scheduler = BLEConnectionScheduler<String>(
            maxCentralLinks: 6,
            reservedWeakLinks: 1,
            dynamicRSSIThreshold: -85
        )
        let now = Date()

        // 5 strong links held, 0 weak links -> 6th strong peer must queue rather
        // than consuming the reserved fringe slot.
        let sixthStrong = scheduler.handleDiscovery(
            makeCandidate(id: "close-6", rssi: -60, now: now),
            connectedOrConnectingCount: 5,
            weakLinkCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now
        )
        #expect(sixthStrong == .queued)
        #expect(scheduler.candidateCount == 1)

        // Fringe bridge peer (-92 dBm, inside -95...-85 dBm band) is admitted
        // directly into slot #6 even though dynamicRSSIThreshold tightened to -85.
        let fringe = scheduler.handleDiscovery(
            makeCandidate(id: "fringe-bridge", rssi: -92, now: now),
            connectedOrConnectingCount: 5,
            weakLinkCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now
        )
        #expect(fringe == .connectNow)

        // Once 1 fringe link is held (4 strong + 1 weak = 5), a 5th strong peer
        // fills the 6th slot normally so all 6 slots are utilized.
        let fifthStrongWithFringe = scheduler.handleDiscovery(
            makeCandidate(id: "close-5", rssi: -58, now: now),
            connectedOrConnectingCount: 5,
            weakLinkCount: 1,
            existingState: nil,
            peripheralState: .disconnected,
            now: now
        )
        #expect(fifthStrongWithFringe == .connectNow)
    }

    @Test
    func queueSelectionPicksFringeCandidateForReservedSlotWithoutDroppingStrongCandidates() {
        let scheduler = BLEConnectionScheduler<String>(
            maxCentralLinks: 6,
            reservedWeakLinks: 1
        )
        let now = Date()
        scheduler.enqueue(makeCandidate(id: "strong-queued", rssi: -55, now: now))

        // Only the reserved weak slot is open and only a strong peer is queued ->
        // return .none (no busy retry) and keep the strong peer queued.
        let noFringeDecision = scheduler.nextCandidate(
            connectedOrConnectingCount: 5,
            weakLinkCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(1)
        )
        guard case .none = noFringeDecision else {
            Issue.record("Expected .none when only reserved weak slot is open and no fringe candidate is queued")
            return
        }
        #expect(!scheduler.hasEligibleQueuedCandidate(connectedOrConnectingCount: 5, weakLinkCount: 0))
        #expect(scheduler.candidateCount == 1)

        // Enqueue a fringe candidate -> reserved slot immediately selects it
        // while preserving the queued strong peer.
        scheduler.enqueue(makeCandidate(id: "fringe-queued", rssi: -89, now: now.addingTimeInterval(1)))
        #expect(scheduler.hasEligibleQueuedCandidate(connectedOrConnectingCount: 5, weakLinkCount: 0))

        let fringeDecision = scheduler.nextCandidate(
            connectedOrConnectingCount: 5,
            weakLinkCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(2)
        )
        guard case .connect(let pickedFringe) = fringeDecision else {
            Issue.record("Expected reserved weak slot to connect fringe-queued")
            return
        }
        #expect(pickedFringe.peripheralID == "fringe-queued")
        #expect(scheduler.candidateCount == 1)

        // Once a strong slot opens (4 strong + 1 weak = 5), the retained strong
        // peer is selected from the queue cleanly.
        let strongDecision = scheduler.nextCandidate(
            connectedOrConnectingCount: 5,
            weakLinkCount: 1,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(3)
        )
        guard case .connect(let pickedStrong) = strongDecision else {
            Issue.record("Expected queued strong peer to fill opened strong slot")
            return
        }
        #expect(pickedStrong.peripheralID == "strong-queued")
        #expect(scheduler.candidateCount == 0)
    }

    @Test
    func backgroundQueueSelectionBypassesForegroundWeakLinkReservation() {
        let scheduler = BLEConnectionScheduler<String>(
            maxCentralLinks: 6,
            reservedWeakLinks: 1,
            connectRateLimitInterval: 1.0
        )
        let now = Date()
        scheduler.recordConnectionAttempt(at: now)
        scheduler.recordDisconnectError(peripheralID: "bg-strong", at: now)

        // Background discovery during disconnect settle schedules a short retry
        // while 5 strong links (0 weak links) are already held.
        let discovery = scheduler.handleDiscovery(
            makeCandidate(id: "bg-strong", rssi: -58, now: now.addingTimeInterval(0.2)),
            connectedOrConnectingCount: 5,
            weakLinkCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.addingTimeInterval(0.2),
            isBackground: true
        )
        guard case .scheduleRetry = discovery else {
            Issue.record("Expected scheduleRetry during background settle window, got \(discovery)")
            return
        }

        // Foreground queue selection keeps slot #6 reserved, while background
        // queue selection bypasses the foreground reservation and connects.
        #expect(!scheduler.hasEligibleQueuedCandidate(
            connectedOrConnectingCount: 5,
            weakLinkCount: 0,
            isBackground: false
        ))
        #expect(scheduler.hasEligibleQueuedCandidate(
            connectedOrConnectingCount: 5,
            weakLinkCount: 0,
            isBackground: true
        ))

        let afterSettle = now.addingTimeInterval(TransportConfig.bleDisconnectDiscoveryIgnoreSeconds + 0.5)
        let bgDrain = scheduler.nextCandidate(
            connectedOrConnectingCount: 5,
            weakLinkCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: afterSettle,
            isBackground: true
        )
        guard case .connect(let candidate) = bgDrain else {
            Issue.record("Expected background queue drain to bypass weak-link reservation and connect bg-strong")
            return
        }
        #expect(candidate.peripheralID == "bg-strong")
    }

    @Test
    func preemptionRespectsPostEvictionWeakLinkReservation() {
        let scheduler = BLEConnectionScheduler<String>(
            maxCentralLinks: 6,
            reservedWeakLinks: 1,
            dynamicRSSIThreshold: -85
        )
        let now = Date()

        // 5 strong live links + 1 speculative pending connect -> evicting the
        // pending connect leaves 5 strong / 0 weak (only reserved slot open).
        // A 6th strong foreground peer must NOT preempt for nothing.
        #expect(!scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "strong-6", rssi: -60, now: now),
            connectedOrConnectingCountAfterEviction: 5,
            weakLinkCountAfterEviction: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now,
            isBackground: false
        ))

        // An eligible fringe foreground peer MAY preempt and immediately fill slot #6.
        #expect(scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "fringe-6", rssi: -91, now: now),
            connectedOrConnectingCountAfterEviction: 5,
            weakLinkCountAfterEviction: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now,
            isBackground: false
        ))

        // A background strong discovery MAY preempt and fill slot #6.
        #expect(scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "bg-strong-6", rssi: -60, now: now),
            connectedOrConnectingCountAfterEviction: 5,
            weakLinkCountAfterEviction: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now,
            isBackground: true
        ))
    }

    @Test
    func candidateEvictionProtectsFringeSliceFromStrongCrowdOverflow() {
        let scheduler = BLEConnectionScheduler<String>(
            maxCentralLinks: 6,
            reservedWeakLinks: 1,
            candidateCap: 12
        )
        let now = Date()
        scheduler.enqueue(makeCandidate(id: "distant-bridge", rssi: -91, now: now))

        // Flood the queue with 20 close/strong peers; the protected fringe slice
        // must keep `distant-bridge` from being evicted.
        for i in 0..<20 {
            scheduler.enqueue(makeCandidate(
                id: "close-\(i)",
                rssi: -50 - (i % 15),
                now: now.addingTimeInterval(Double(i + 1))
            ))
        }
        #expect(scheduler.candidateCount == 12)

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 5,
            weakLinkCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(30)
        )
        guard case .connect(let candidate) = decision else {
            Issue.record("Expected distant-bridge to survive queue eviction and fill reserved slot")
            return
        }
        #expect(candidate.peripheralID == "distant-bridge")
    }

    @Test
    func reservedWeakSlotEnforcesRSSIFloorCooldownBackgroundAndHeadOfLineSkip() {
        let scheduler = BLEConnectionScheduler<String>(
            maxCentralLinks: 6,
            reservedWeakLinks: 1,
            weakLinkCooldownSeconds: 30,
            weakLinkRSSICutoff: -90
        )
        let now = Date()

        // 1. Sub-floor signal (-98 dBm) and CoreBluetooth unavailable sentinel (127)
        // must NOT qualify as reserved fringe links.
        #expect(!scheduler.isWeakLinkCandidate(rssi: -98))
        #expect(!scheduler.isWeakLinkCandidate(rssi: 127))
        #expect(!BLELinkStateStore.isWeakLinkRSSI(127))
        #expect(BLELinkStateStore.isWeakLinkRSSI(-90))
        #expect(!BLELinkStateStore.isWeakLinkRSSI(-84))
        #expect(!BLELinkStateStore.isWeakLinkRSSI(-96))

        let tooWeak = scheduler.handleDiscovery(
            makeCandidate(id: "sub-floor", rssi: -98, now: now),
            connectedOrConnectingCount: 5,
            weakLinkCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now
        )
        #expect(tooWeak == .queued)

        // 2. Background discovery is NOT blocked by foreground weak-link reservation.
        let bgStrong = scheduler.handleDiscovery(
            makeCandidate(id: "bg-close", rssi: -60, now: now),
            connectedOrConnectingCount: 5,
            weakLinkCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now,
            isBackground: true
        )
        #expect(bgStrong == .connectNow)

        // 3. Connected peripheral re-advertising at 5 strong links returns .ignore
        // instead of polluting the candidate queue.
        let countBefore = scheduler.candidateCount
        let alreadyConnected = scheduler.handleDiscovery(
            makeCandidate(id: "already-live", rssi: -55, now: now),
            connectedOrConnectingCount: 5,
            weakLinkCount: 0,
            existingState: BLEExistingConnectionState(isConnecting: false, isConnected: true, lastConnectionAttempt: nil),
            peripheralState: .connected,
            now: now
        )
        #expect(alreadyConnected == .ignore)
        #expect(scheduler.candidateCount == countBefore)

        // 4. A timed-out weak peer stays cooled down (past 15s ignore, inside 30s
        // weakLinkCooldown) and does NOT head-of-line block a healthy second fringe peer.
        scheduler.recordConnectionTimeout(peripheralID: "flaky-fringe", at: now)
        let midCooldown = now.addingTimeInterval(20)
        let flakyDiscovery = scheduler.handleDiscovery(
            makeCandidate(id: "flaky-fringe", rssi: -91, now: midCooldown),
            connectedOrConnectingCount: 5,
            weakLinkCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: midCooldown
        )
        #expect(flakyDiscovery == .queued)

        scheduler.enqueue(makeCandidate(id: "healthy-fringe", rssi: -93, now: midCooldown))
        let nextDecision = scheduler.nextCandidate(
            connectedOrConnectingCount: 5,
            weakLinkCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: midCooldown.addingTimeInterval(1)
        )
        guard case .connect(let picked) = nextDecision else {
            Issue.record("Expected healthy-fringe to bypass head-of-line cooled-down flaky-fringe")
            return
        }
        #expect(picked.peripheralID == "healthy-fringe")
    }
}

private func makeCandidate(id: String, rssi: Int, now: Date) -> BLEConnectionCandidate<String> {
    BLEConnectionCandidate(
        peripheral: id,
        peripheralID: id,
        rssi: rssi,
        name: id,
        isConnectable: true,
        discoveredAt: now
    )
}
