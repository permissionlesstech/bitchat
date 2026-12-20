import Foundation
import Testing
@testable import bitchat

struct BLEConnectionSchedulerTests {
    @Test
    func discoveryQueuesWeakSignalCandidates() {
        let scheduler = BLEConnectionScheduler<String>(dynamicRSSIThreshold: -80)
        let now = ContinuousClock.now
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
        let now = ContinuousClock.now
        scheduler.recordConnectionAttempt(at: now)

        let decision = scheduler.handleDiscovery(
            makeCandidate(id: "p1", rssi: -50, now: now),
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.advanced(by: .seconds(0.25))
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
        let now = ContinuousClock.now
        scheduler.enqueue(makeCandidate(id: "weak", rssi: -88, now: now))
        scheduler.enqueue(makeCandidate(id: "strong", rssi: -60, now: now.advanced(by: .seconds(1))))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.advanced(by: .seconds(2))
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
        let now = ContinuousClock.now
        scheduler.enqueue(makeCandidate(id: "same", rssi: -90, now: now))
        scheduler.enqueue(makeCandidate(id: "same", rssi: -55, now: now.advanced(by: .seconds(1))))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.advanced(by: .seconds(2))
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
        let now = ContinuousClock.now
        scheduler.recordConnectionTimeout(peripheralID: "weak", at: now)
        scheduler.enqueue(makeCandidate(id: "weak", rssi: -95, now: now))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.advanced(by: .seconds(5))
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
        let now = ContinuousClock.now
        scheduler.recordDisconnectError(peripheralID: "p1", at: now)

        let during = scheduler.handleDiscovery(
            makeCandidate(id: "p1", rssi: -80, now: now.advanced(by: .seconds(1))),
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.advanced(by: .seconds(1))
        )
        #expect(during == .ignore)

        let afterWindow = now.advanced(by: .seconds(TransportConfig.bleDisconnectDiscoveryIgnoreSeconds + 1))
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
        let now = ContinuousClock.now
        scheduler.enqueue(makeCandidate(id: "p1", rssi: -85, now: now))
        scheduler.recordDisconnectError(peripheralID: "p1", at: now)

        let during = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.advanced(by: .seconds(0.1))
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
            now: now.advanced(by: .seconds(TransportConfig.bleDisconnectDiscoveryIgnoreSeconds + 1))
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
        let now = ContinuousClock.now
        scheduler.recordConnectionTimeout(peripheralID: "p1", at: now)

        let midWindow = scheduler.handleDiscovery(
            makeCandidate(id: "p1", rssi: -80, now: now.advanced(by: .seconds(10))),
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.advanced(by: .seconds(10))
        )
        #expect(midWindow == .ignore)
    }

    @Test
    func repeatedTimeoutsDoNotTightenGlobalRSSIThreshold() {
        // Flaky links are penalized per-peripheral only; timeouts from a few
        // distant peers must not blind us to every other edge-of-range peer.
        let scheduler = BLEConnectionScheduler<String>()
        let now = ContinuousClock.now
        scheduler.recordConnectionTimeout(peripheralID: "p1", at: now)
        scheduler.recordConnectionTimeout(peripheralID: "p2", at: now)
        scheduler.recordConnectionTimeout(peripheralID: "p3", at: now)

        let threshold = scheduler.updateRSSIThreshold(
            connectedCount: 1,
            connectedOrConnectingLinkCount: 1,
            now: now.advanced(by: .seconds(1))
        )

        #expect(threshold == TransportConfig.bleDynamicRSSIThresholdDefault)
    }

    @Test
    func isolationRelaxesRSSIThresholdOverTime() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = ContinuousClock.now

        let initial = scheduler.updateRSSIThreshold(
            connectedCount: 0,
            connectedOrConnectingLinkCount: 0,
            now: now
        )
        #expect(initial == TransportConfig.bleRSSIIsolatedBase)

        let relaxed = scheduler.updateRSSIThreshold(
            connectedCount: 0,
            connectedOrConnectingLinkCount: 0,
            now: now.advanced(by: .seconds(TransportConfig.bleIsolationRelaxThresholdSeconds + 1))
        )
        #expect(relaxed == TransportConfig.bleRSSIIsolatedRelaxed)
    }

    @Test
    func rssiThresholdTightensWhenCandidateQueueIsFull() {
        let scheduler = BLEConnectionScheduler<String>(candidateCap: 2)
        let now = ContinuousClock.now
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
        let now = ContinuousClock.now
        let candidate = makeCandidate(id: "redundant-uuid", rssi: -55, now: now)

        scheduler.enqueue(candidate)
        scheduler.recordRedundantLinkRetirement(peripheralID: "redundant-uuid", cooldown: 30, at: now)
        #expect(scheduler.candidateCount == 0)

        let duringCooldown = scheduler.handleDiscovery(
            candidate,
            connectedOrConnectingCount: 1,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.advanced(by: .seconds(0.2))
        )
        #expect(duringCooldown == .ignore)

        // After cooldown elapses, the UUID is connectable again.
        let afterCooldown = scheduler.handleDiscovery(
            candidate,
            connectedOrConnectingCount: 1,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.advanced(by: .seconds(31))
        )
        #expect(afterCooldown == .connectNow)

        // Re-arming cooldown and losing all connected peers lifts suppression immediately.
        scheduler.recordRedundantLinkRetirement(peripheralID: "redundant-uuid", cooldown: 30, at: now)
        _ = scheduler.updateRSSIThreshold(
            connectedCount: 0,
            connectedOrConnectingLinkCount: 0,
            now: now.advanced(by: .seconds(1))
        )
        let afterIsolation = scheduler.handleDiscovery(
            candidate,
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.advanced(by: .seconds(1))
        )
        #expect(afterIsolation == .connectNow)
    }

    @Test
    func pruneDropsBackoffStampsOlderThanTheWindow() {
        // A cooldown longer than the prune window keeps the stamp observable:
        // while the stamp is held, the weak candidate is delayed.
        let scheduler = BLEConnectionScheduler<String>(
            weakLinkCooldownSeconds: 300,
            weakLinkRSSICutoff: -90
        )
        let now = ContinuousClock.now
        scheduler.recordConnectionTimeout(peripheralID: "weak", at: now)
        scheduler.enqueue(makeCandidate(id: "weak", rssi: -95, now: now))

        scheduler.pruneConnectionTimeouts(olderThan: 120, now: now.advanced(by: .seconds(60)))
        let insideWindow = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.advanced(by: .seconds(61))
        )
        guard case .retryAfter = insideWindow else {
            Issue.record("Expected the timeout stamp to survive pruning inside the window")
            return
        }

        scheduler.pruneConnectionTimeouts(olderThan: 120, now: now.advanced(by: .seconds(121)))
        let pastWindow = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.advanced(by: .seconds(122))
        )
        guard case .connect(let candidate) = pastWindow else {
            Issue.record("Expected the timeout stamp to be pruned past the window")
            return
        }
        #expect(candidate.peripheralID == "weak")
    }

    @Test
    func backgroundDiscoveryBypassesRSSIGateAndConnectRateLimit() {
        let scheduler = BLEConnectionScheduler<String>(
            connectRateLimitInterval: 1.0,
            dynamicRSSIThreshold: -80
        )
        let now = ContinuousClock.now
        scheduler.recordConnectionAttempt(at: now)

        // In background, CoreBluetooth delivers a single coalesced didDiscover
        // per RPA — weak RSSI and the foreground 0.5s/1.0s connect rate limit
        // must not defer the peer onto a suspended maintenance timer.
        let decision = scheduler.handleDiscovery(
            makeCandidate(id: "bg-weak", rssi: -98, now: now.advanced(by: .seconds(0.1))),
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.advanced(by: .seconds(0.1)),
            isBackground: true
        )
        #expect(decision == .connectNow)
    }

    @Test
    func backgroundDiscoverySchedulesShortRetryDuringDisconnectSettleWindow() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = ContinuousClock.now
        scheduler.recordDisconnectError(peripheralID: "p-bg", at: now)

        let decision = scheduler.handleDiscovery(
            makeCandidate(id: "p-bg", rssi: -88, now: now.advanced(by: .seconds(0.5))),
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.advanced(by: .seconds(0.5)),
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
        let now = ContinuousClock.now
        scheduler.recordRedundantLinkRetirement(peripheralID: "dup-bg", cooldown: 30, at: now)

        #expect(scheduler.isInRedundantLinkCooldown(peripheralID: "dup-bg", now: now.advanced(by: .seconds(5))))
        #expect(!scheduler.isInRedundantLinkCooldown(peripheralID: "dup-bg", now: now.advanced(by: .seconds(31))))

        let duringCooldown = scheduler.handleDiscovery(
            makeCandidate(id: "dup-bg", rssi: -60, now: now.advanced(by: .seconds(5))),
            connectedOrConnectingCount: 1,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.advanced(by: .seconds(5)),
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
        let now = ContinuousClock.now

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
            makeCandidate(id: "rate-limited", rssi: -55, now: now.advanced(by: .seconds(0.2))),
            existingState: nil,
            peripheralState: .disconnected,
            now: now.advanced(by: .seconds(0.2)),
            isBackground: false
        ))

        // Recently timed-out peripheral must not preempt in foreground or background.
        let later = now.advanced(by: .seconds(2.0))
        scheduler.recordConnectionTimeout(peripheralID: "timed-out", at: later)
        #expect(!scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "timed-out", rssi: -55, now: later.advanced(by: .seconds(1.0))),
            existingState: nil,
            peripheralState: .disconnected,
            now: later.advanced(by: .seconds(1.0)),
            isBackground: false
        ))
        #expect(!scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "timed-out", rssi: -55, now: later.advanced(by: .seconds(1.0))),
            existingState: nil,
            peripheralState: .disconnected,
            now: later.advanced(by: .seconds(1.0)),
            isBackground: true
        ))

        // Recently disconnected peripheral in settle window must not preempt.
        scheduler.recordDisconnectError(peripheralID: "recent-disc", at: later)
        #expect(!scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "recent-disc", rssi: -55, now: later.advanced(by: .seconds(1.0))),
            existingState: nil,
            peripheralState: .disconnected,
            now: later.advanced(by: .seconds(1.0)),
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
            makeCandidate(id: "eligible-bg", rssi: -96, now: now.advanced(by: .seconds(0.1))),
            existingState: nil,
            peripheralState: .disconnected,
            now: now.advanced(by: .seconds(0.1)),
            isBackground: true
        ))
    }

    @Test
    func reservedFringeSlotHoldsFinalSlotForFringePeerInDenseCluster() {
        let scheduler = BLEConnectionScheduler<String>(
            maxCentralLinks: 6,
            reservedFringeLinks: 1,
            fringeLinkRSSICeiling: -85,
            fringeLinkRSSIFloor: -95,
            dynamicRSSIThreshold: -85
        )
        let now = ContinuousClock.now

        // With 5 strong links and 0 fringe links, the 6th central slot is held
        // for a fringe peer — another close neighbor is queued instead.
        let sixthStrong = scheduler.handleDiscovery(
            makeCandidate(id: "strong-6", rssi: -60, now: now),
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now
        )
        #expect(sixthStrong == .queued)
        #expect(scheduler.candidateCount == 1)

        // A fringe peer (-92 dBm) takes the reserved 6th slot directly even
        // though dynamicRSSIThreshold tightened to -85 dBm.
        let fringe = scheduler.handleDiscovery(
            makeCandidate(id: "fringe-1", rssi: -92, now: now.advanced(by: .seconds(1))),
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.advanced(by: .seconds(1))
        )
        #expect(fringe == .connectNow)

        // Once the fringe quota is already satisfied (4 strong + 1 fringe = 5),
        // the remaining slot is open to a strong peer.
        let fifthStrongWithFringeFilled = scheduler.handleDiscovery(
            makeCandidate(id: "strong-5", rssi: -60, now: now.advanced(by: .seconds(2))),
            connectedOrConnectingCount: 5,
            fringeLinkCount: 1,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.advanced(by: .seconds(2))
        )
        #expect(fifthStrongWithFringeFilled == .connectNow)
    }

    @Test
    func queueSelectionPicksFringeCandidateForReservedSlotWithoutDroppingStrongCandidates() {
        let scheduler = BLEConnectionScheduler<String>(
            maxCentralLinks: 6,
            reservedFringeLinks: 1,
            fringeLinkRSSICeiling: -85,
            fringeLinkRSSIFloor: -95
        )
        let now = ContinuousClock.now
        scheduler.enqueue(makeCandidate(id: "strong-queued", rssi: -55, now: now))
        scheduler.enqueue(makeCandidate(id: "fringe-queued", rssi: -90, now: now))

        // Only the reserved fringe slot is open: pick the fringe candidate and
        // leave the strong candidate queued for when a normal slot opens.
        #expect(scheduler.hasEligibleQueuedCandidate(
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0
        ))
        let first = scheduler.nextCandidate(
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.advanced(by: .seconds(1))
        )
        guard case .connect(let pickedFringe) = first else {
            Issue.record("Expected fringe candidate for reserved slot, got \(first)")
            return
        }
        #expect(pickedFringe.peripheralID == "fringe-queued")
        #expect(scheduler.candidateCount == 1)

        // No fringe candidates remain, so the reserved slot stays open without
        // evicting the queued strong candidate.
        #expect(!scheduler.hasEligibleQueuedCandidate(
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0
        ))
        let second = scheduler.nextCandidate(
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.advanced(by: .seconds(2))
        )
        guard case .none = second else {
            Issue.record("Expected .none when only strong candidates remain for reserved slot, got \(second)")
            return
        }
        #expect(scheduler.candidateCount == 1)

        // Once a strong slot opens, the preserved strong candidate connects.
        let third = scheduler.nextCandidate(
            connectedOrConnectingCount: 4,
            fringeLinkCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.advanced(by: .seconds(3))
        )
        guard case .connect(let pickedStrong) = third else {
            Issue.record("Expected preserved strong candidate once normal slot opens, got \(third)")
            return
        }
        #expect(pickedStrong.peripheralID == "strong-queued")
    }

    @Test
    func backgroundQueueSelectionBypassesForegroundFringeReservationAndRateLimit() {
        let scheduler = BLEConnectionScheduler<String>(
            maxCentralLinks: 6,
            reservedFringeLinks: 1,
            connectRateLimitInterval: 1.0
        )
        let now = ContinuousClock.now
        scheduler.recordConnectionAttempt(at: now)
        scheduler.enqueue(makeCandidate(id: "strong-bg", rssi: -58, now: now.advanced(by: .seconds(0.1))))

        // Foreground queue selection keeps slot 6 reserved for fringe peers.
        #expect(!scheduler.hasEligibleQueuedCandidate(
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0,
            isBackground: false
        ))
        let foreground = scheduler.nextCandidate(
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.advanced(by: .seconds(0.1)),
            isBackground: false
        )
        guard case .none = foreground else {
            Issue.record("Expected foreground queue drain to preserve slot 6, got \(foreground)")
            return
        }

        // Background queue drains mirror background discovery: bypass both the
        // foreground fringe reservation and the 0.5s/1.0s foreground rate limit
        // so a coalesced wake is not lost when iOS suspends.
        #expect(scheduler.hasEligibleQueuedCandidate(
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0,
            isBackground: true
        ))
        let background = scheduler.nextCandidate(
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.advanced(by: .seconds(0.1)),
            isBackground: true
        )
        guard case .connect(let candidate) = background else {
            Issue.record("Expected background queue drain to connect immediately, got \(background)")
            return
        }
        #expect(candidate.peripheralID == "strong-bg")
    }

    @Test
    func preemptionRespectsPostEvictionFringeReservation() {
        let scheduler = BLEConnectionScheduler<String>(
            maxCentralLinks: 6,
            reservedFringeLinks: 1,
            fringeLinkRSSICeiling: -85,
            fringeLinkRSSIFloor: -95,
            dynamicRSSIThreshold: -85
        )
        let now = ContinuousClock.now

        // Evicting a speculative pending connect down to (5 total, 0 fringe)
        // leaves only the reserved fringe slot open, so a strong foreground
        // discovery must NOT preempt a pending connect it cannot immediately use.
        #expect(!scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "strong-fg", rssi: -58, now: now),
            connectedOrConnectingCountAfterEviction: 5,
            fringeLinkCountAfterEviction: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now,
            isBackground: false
        ))

        // A fringe foreground discovery CAN immediately take that freed slot 6.
        #expect(scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "fringe-fg", rssi: -90, now: now),
            connectedOrConnectingCountAfterEviction: 5,
            fringeLinkCountAfterEviction: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now,
            isBackground: false
        ))

        // If a fringe link already holds the reserved slot after eviction, a
        // strong foreground peer can take the freed strong slot.
        #expect(scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "strong-fg-2", rssi: -58, now: now),
            connectedOrConnectingCountAfterEviction: 5,
            fringeLinkCountAfterEviction: 1,
            existingState: nil,
            peripheralState: .disconnected,
            now: now,
            isBackground: false
        ))

        // Background discoveries remain unrestricted after eviction.
        #expect(scheduler.canConnectImmediatelyIfSlotAvailable(
            makeCandidate(id: "strong-bg", rssi: -58, now: now),
            connectedOrConnectingCountAfterEviction: 5,
            fringeLinkCountAfterEviction: 0,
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
            reservedFringeLinks: 1,
            fringeLinkRSSICeiling: -85,
            fringeLinkRSSIFloor: -95,
            candidateCap: 12
        )
        let now = ContinuousClock.now

        scheduler.enqueue(makeCandidate(id: "fringe-bridge", rssi: -90, now: now))
        for index in 0..<20 {
            scheduler.enqueue(makeCandidate(
                id: "strong-\(index)",
                rssi: -55 - (index % 20),
                now: now.advanced(by: .seconds(index + 1))
            ))
        }

        #expect(scheduler.candidateCount == 12)
        #expect(scheduler.hasEligibleQueuedCandidate(
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0
        ))
        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.advanced(by: .seconds(30))
        )
        guard case .connect(let picked) = decision else {
            Issue.record("Expected protected fringe candidate to survive crowd overflow, got \(decision)")
            return
        }
        #expect(picked.peripheralID == "fringe-bridge")
    }

    @Test
    func reservedFringeSlotEnforcesRSSIFloorCooldownBackgroundAndHeadOfLineSkip() {
        // CoreBluetooth uses 127 for unavailable RSSI; non-negative and out-of-band
        // readings must never count as fringe candidates.
        #expect(!BLELinkStateStore.isFringeRSSI(nil))
        #expect(!BLELinkStateStore.isFringeRSSI(127))
        #expect(!BLELinkStateStore.isFringeRSSI(0))
        #expect(!BLELinkStateStore.isFringeRSSI(-84))
        #expect(BLELinkStateStore.isFringeRSSI(-85))
        #expect(BLELinkStateStore.isFringeRSSI(-90))
        #expect(BLELinkStateStore.isFringeRSSI(-95))
        #expect(!BLELinkStateStore.isFringeRSSI(-96))

        let scheduler = BLEConnectionScheduler<String>(
            maxCentralLinks: 6,
            reservedFringeLinks: 1,
            fringeLinkRSSICeiling: -85,
            fringeLinkRSSIFloor: -95,
            weakLinkCooldownSeconds: 30,
            weakLinkRSSICutoff: -90,
            dynamicRSSIThreshold: -85
        )
        let now = ContinuousClock.now

        // Below the -95 dBm floor stays queued rather than occupying slot 6.
        let tooWeak = scheduler.handleDiscovery(
            makeCandidate(id: "too-weak", rssi: -98, now: now),
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now
        )
        #expect(tooWeak == .queued)

        // Already-connected peers return .ignore before enqueuing.
        let countBefore = scheduler.candidateCount
        let alreadyConnected = scheduler.handleDiscovery(
            makeCandidate(id: "connected-peer", rssi: -60, now: now),
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0,
            existingState: BLEExistingConnectionState(
                isConnecting: false,
                isConnected: true,
                lastConnectionAttempt: nil
            ),
            peripheralState: .connected,
            now: now
        )
        #expect(alreadyConnected == .ignore)
        #expect(scheduler.candidateCount == countBefore)

        // Background discovery of a strong peer bypasses foreground slot-6 reservation.
        let backgroundStrong = scheduler.handleDiscovery(
            makeCandidate(id: "bg-strong", rssi: -60, now: now),
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now,
            isBackground: true
        )
        #expect(backgroundStrong == .connectNow)

        // A timed-out flaky fringe peer is not admitted immediately into slot 6
        // and does not head-of-line block a healthy second fringe peer in the queue.
        scheduler.recordConnectionTimeout(peripheralID: "flaky-fringe", at: now)
        let flakyDecision = scheduler.handleDiscovery(
            makeCandidate(id: "flaky-fringe", rssi: -92, now: now.advanced(by: .seconds(5))),
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.advanced(by: .seconds(5))
        )
        #expect(flakyDecision == .queued)

        scheduler.enqueue(makeCandidate(id: "healthy-fringe", rssi: -93, now: now.advanced(by: .seconds(5))))
        let queueDecision = scheduler.nextCandidate(
            connectedOrConnectingCount: 5,
            fringeLinkCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.advanced(by: .seconds(6))
        )
        guard case .connect(let picked) = queueDecision else {
            Issue.record("Expected healthy fringe peer to bypass cooled-down flaky fringe peer, got \(queueDecision)")
            return
        }
        #expect(picked.peripheralID == "healthy-fringe")
    }
}

private func makeCandidate(id: String, rssi: Int, now: ContinuousClock.Instant) -> BLEConnectionCandidate<String> {
    BLEConnectionCandidate(
        peripheral: id,
        peripheralID: id,
        rssi: rssi,
        name: id,
        isConnectable: true,
        discoveredAt: now
    )
}
