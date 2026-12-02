import Foundation
import Testing
@testable import bitchat

struct BLEConnectionQueueTests {
    private func candidate(id: String, rssi: Int, at now: Date, connectable: Bool = true) -> BLEConnectionCandidate<String> {
        BLEConnectionCandidate(
            peripheral: id,
            peripheralID: id,
            rssi: rssi,
            name: id,
            isConnectable: connectable,
            discoveredAt: now
        )
    }

    @Test func aSettlingLoudPeerDoesNotBlockAReadyQuieterPeer() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date(timeIntervalSince1970: 10_000)
        scheduler.enqueue(candidate(id: "loud", rssi: -40, at: now))
        scheduler.enqueue(candidate(id: "quiet", rssi: -70, at: now))
        scheduler.recordDisconnectError(peripheralID: "loud", at: now)

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(0.2)
        )

        guard case .connect(let chosen) = decision else {
            Issue.record("Expected to connect the ready peer, got \(decision)")
            return
        }
        #expect(chosen.peripheralID == "quiet")
        #expect(scheduler.candidateCount == 1)
    }

    @Test func theSettlingPeerConnectsAfterItsWindow() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date(timeIntervalSince1970: 10_000)
        scheduler.enqueue(candidate(id: "loud", rssi: -40, at: now))
        scheduler.recordDisconnectError(peripheralID: "loud", at: now)

        let during = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(0.2)
        )
        guard case .retryAfter(let delay) = during else {
            Issue.record("Expected a settle delay, got \(during)")
            return
        }
        #expect(delay > 0)
        #expect(scheduler.candidateCount == 1)

        let later = now.addingTimeInterval(TransportConfig.bleDisconnectDiscoveryIgnoreSeconds + 1)
        let after = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: later
        )
        guard case .connect(let chosen) = after else {
            Issue.record("Expected connect after settle, got \(after)")
            return
        }
        #expect(chosen.peripheralID == "loud")
        #expect(scheduler.candidateCount == 0)
    }

    @Test func aWeakTimeoutDoesNotHideAStrongerPeer() {
        let scheduler = BLEConnectionScheduler<String>(
            weakLinkCooldownSeconds: 30,
            weakLinkRSSICutoff: -90
        )
        let now = Date(timeIntervalSince1970: 20_000)
        scheduler.recordConnectionTimeout(peripheralID: "weak", at: now)
        scheduler.enqueue(candidate(id: "weak", rssi: -95, at: now))
        scheduler.enqueue(candidate(id: "strong", rssi: -55, at: now))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(5)
        )
        guard case .connect(let chosen) = decision else {
            Issue.record("Expected the strong peer, got \(decision)")
            return
        }
        #expect(chosen.peripheralID == "strong")
        #expect(scheduler.candidateCount == 1)
    }

    @Test func twoDelaysReportTheSoonerOne() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date(timeIntervalSince1970: 30_000)
        let window = TransportConfig.bleDisconnectDiscoveryIgnoreSeconds
        scheduler.enqueue(candidate(id: "early", rssi: -40, at: now))
        scheduler.enqueue(candidate(id: "late", rssi: -45, at: now))
        scheduler.recordDisconnectError(peripheralID: "early", at: now.addingTimeInterval(-window + 2))
        scheduler.recordDisconnectError(peripheralID: "late", at: now)

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now
        )
        guard case .retryAfter(let delay) = decision else {
            Issue.record("Expected the sooner settle delay, got \(decision)")
            return
        }
        #expect(delay < window)
        #expect(delay > 1)
        #expect(scheduler.candidateCount == 2)
    }

    @Test func anAlreadyConnectedPeerIsDroppedAndTheNextConnects() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date(timeIntervalSince1970: 40_000)
        scheduler.enqueue(candidate(id: "busy", rssi: -40, at: now))
        scheduler.enqueue(candidate(id: "free", rssi: -60, at: now))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 1,
            isAlreadyConnectingOrConnected: { $0 == "busy" },
            now: now
        )
        guard case .connect(let chosen) = decision else {
            Issue.record("Expected the free peer, got \(decision)")
            return
        }
        #expect(chosen.peripheralID == "free")
        #expect(scheduler.candidateCount == 0)
    }

    @Test func aNonConnectableAdvertIsDiscarded() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date(timeIntervalSince1970: 50_000)
        scheduler.enqueue(candidate(id: "beacon", rssi: -40, at: now, connectable: false))
        scheduler.enqueue(candidate(id: "peer", rssi: -70, at: now))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now
        )
        guard case .connect(let chosen) = decision else {
            Issue.record("Expected the connectable peer, got \(decision)")
            return
        }
        #expect(chosen.peripheralID == "peer")
        let followUp = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now
        )
        guard case .none = followUp else {
            Issue.record("Expected the non-connectable advert to be dropped, got \(followUp)")
            return
        }
        #expect(scheduler.candidateCount == 0)
    }

    @Test func aFullLinkBudgetLeavesTheQueueUntouched() {
        let scheduler = BLEConnectionScheduler<String>(maxCentralLinks: 2)
        let now = Date(timeIntervalSince1970: 60_000)
        scheduler.enqueue(candidate(id: "a", rssi: -50, at: now))
        scheduler.enqueue(candidate(id: "b", rssi: -55, at: now))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 2,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now
        )
        guard case .none = decision else {
            Issue.record("Expected no connection while the link budget is full, got \(decision)")
            return
        }
        #expect(scheduler.candidateCount == 2)
    }

    @Test func theGlobalConnectRateLimitDelaysTheWholeQueue() {
        let scheduler = BLEConnectionScheduler<String>(connectRateLimitInterval: 2)
        let now = Date(timeIntervalSince1970: 70_000)
        scheduler.recordConnectionAttempt(at: now)
        scheduler.enqueue(candidate(id: "a", rssi: -50, at: now))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(0.4)
        )
        guard case .retryAfter(let delay) = decision else {
            Issue.record("Expected a global rate-limit delay, got \(decision)")
            return
        }
        #expect(delay > 1)
        #expect(scheduler.candidateCount == 1)
    }

    @Test func afterTheRateLimitTheBestPeerConnects() {
        let scheduler = BLEConnectionScheduler<String>(connectRateLimitInterval: 1)
        let now = Date(timeIntervalSince1970: 80_000)
        scheduler.recordConnectionAttempt(at: now)
        scheduler.enqueue(candidate(id: "weak", rssi: -80, at: now))
        scheduler.enqueue(candidate(id: "strong", rssi: -50, at: now))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(2)
        )
        guard case .connect(let chosen) = decision else {
            Issue.record("Expected a connection after the rate limit, got \(decision)")
            return
        }
        #expect(chosen.peripheralID == "strong")
        #expect(scheduler.candidateCount == 1)
    }

    @Test func theCandidateCapDropsTheWeakestSignal() {
        let scheduler = BLEConnectionScheduler<String>(candidateCap: 2)
        let now = Date(timeIntervalSince1970: 90_000)
        scheduler.enqueue(candidate(id: "mid", rssi: -70, at: now))
        scheduler.enqueue(candidate(id: "strong", rssi: -50, at: now))
        scheduler.enqueue(candidate(id: "weak", rssi: -90, at: now.addingTimeInterval(1)))
        #expect(scheduler.candidateCount == 2)

        let first = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(2)
        )
        let second = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(2)
        )
        guard case .connect(let best) = first, case .connect(let next) = second else {
            Issue.record("Expected two connections, got \(first) then \(second)")
            return
        }
        #expect(best.peripheralID == "strong")
        #expect(next.peripheralID == "mid")
    }

    @Test func aNewerAdvertReplacesTheQueuedRssi() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date(timeIntervalSince1970: 100_000)
        scheduler.enqueue(candidate(id: "peer", rssi: -88, at: now))
        scheduler.enqueue(candidate(id: "peer", rssi: -48, at: now.addingTimeInterval(1)))
        #expect(scheduler.candidateCount == 1)

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(2)
        )
        guard case .connect(let chosen) = decision else {
            Issue.record("Expected the refreshed advert, got \(decision)")
            return
        }
        #expect(chosen.rssi == -48)
    }

    @Test func successClearsATimeoutSoThePeerCanConnect() {
        let scheduler = BLEConnectionScheduler<String>(
            weakLinkCooldownSeconds: 30,
            weakLinkRSSICutoff: -90
        )
        let now = Date(timeIntervalSince1970: 110_000)
        scheduler.recordConnectionTimeout(peripheralID: "peer", at: now)
        scheduler.recordConnectionSuccess(peripheralID: "peer")
        scheduler.enqueue(candidate(id: "peer", rssi: -95, at: now))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(1)
        )
        guard case .connect(let chosen) = decision else {
            Issue.record("Expected a connection after success cleared the timeout, got \(decision)")
            return
        }
        #expect(chosen.peripheralID == "peer")
    }

    @Test func repeatedFailuresDoNotOutrankACleanPeer() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date(timeIntervalSince1970: 120_000)
        for _ in 0..<6 {
            scheduler.recordConnectionFailure(peripheralID: "flaky")
        }
        scheduler.enqueue(candidate(id: "flaky", rssi: -52, at: now))
        scheduler.enqueue(candidate(id: "clean", rssi: -58, at: now))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now
        )
        guard case .connect(let chosen) = decision else {
            Issue.record("Expected the clean peer, got \(decision)")
            return
        }
        #expect(chosen.peripheralID == "clean")
    }

    @Test func aRedundantLinkCooldownDoesNotBlockAnotherPeer() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date(timeIntervalSince1970: 130_000)
        scheduler.enqueue(candidate(id: "retired", rssi: -40, at: now))
        scheduler.enqueue(candidate(id: "other", rssi: -65, at: now))
        scheduler.recordRedundantLinkRetirement(peripheralID: "retired", cooldown: 30, at: now)
        scheduler.enqueue(candidate(id: "retired", rssi: -40, at: now))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 1,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(1)
        )
        guard case .connect(let chosen) = decision else {
            Issue.record("Expected the other peer during the redundant cooldown, got \(decision)")
            return
        }
        #expect(chosen.peripheralID == "other")
        #expect(scheduler.candidateCount == 1)
    }

    @Test func anEmptyQueueSelectsNobody() {
        let scheduler = BLEConnectionScheduler<String>()
        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: Date(timeIntervalSince1970: 140_000)
        )
        guard case .none = decision else {
            Issue.record("Expected an empty queue to select nobody, got \(decision)")
            return
        }
    }

    @Test func discoveryOfAStrongPeerConnectsImmediatelyWhenIdle() {
        let scheduler = BLEConnectionScheduler<String>(dynamicRSSIThreshold: -80)
        let now = Date(timeIntervalSince1970: 150_000)
        let decision = scheduler.handleDiscovery(
            candidate(id: "peer", rssi: -60, at: now),
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now
        )
        #expect(decision == .connectNow)
        #expect(scheduler.candidateCount == 0)
    }

    @Test func discoveryAtTheLinkCapQueuesInsteadOfConnecting() {
        let scheduler = BLEConnectionScheduler<String>(maxCentralLinks: 1, dynamicRSSIThreshold: -80)
        let now = Date(timeIntervalSince1970: 160_000)
        let decision = scheduler.handleDiscovery(
            candidate(id: "peer", rssi: -60, at: now),
            connectedOrConnectingCount: 1,
            existingState: nil,
            peripheralState: .disconnected,
            now: now
        )
        #expect(decision == .queued)
        #expect(scheduler.candidateCount == 1)
    }

    @Test func aRecentAttemptOnTheSamePeripheralIsIgnored() {
        let scheduler = BLEConnectionScheduler<String>(dynamicRSSIThreshold: -80)
        let now = Date(timeIntervalSince1970: 170_000)
        let existing = BLEExistingConnectionState(
            isConnecting: false,
            isConnected: false,
            lastConnectionAttempt: now
        )
        let decision = scheduler.handleDiscovery(
            candidate(id: "peer", rssi: -60, at: now.addingTimeInterval(0.5)),
            connectedOrConnectingCount: 0,
            existingState: existing,
            peripheralState: .disconnected,
            now: now.addingTimeInterval(0.5)
        )
        #expect(decision == .ignore)
    }

    @Test func aConnectingPeripheralIsCancelledInsteadOfQueued() {
        let scheduler = BLEConnectionScheduler<String>(dynamicRSSIThreshold: -80)
        let now = Date(timeIntervalSince1970: 190_000)
        let decision = scheduler.handleDiscovery(
            candidate(id: "peer", rssi: -55, at: now),
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .connecting,
            now: now
        )
        #expect(decision == .cancelStaleConnection)
        #expect(scheduler.candidateCount == 0)
    }

    @Test func isolationRelaxesTheThresholdAndThenAStrongPeerConnects() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date(timeIntervalSince1970: 200_000)
        let base = scheduler.updateRSSIThreshold(
            connectedCount: 0,
            connectedOrConnectingLinkCount: 0,
            now: now
        )
        let relaxed = scheduler.updateRSSIThreshold(
            connectedCount: 0,
            connectedOrConnectingLinkCount: 0,
            now: now.addingTimeInterval(TransportConfig.bleIsolationRelaxThresholdSeconds + 1)
        )
        #expect(base == TransportConfig.bleRSSIIsolatedBase)
        #expect(relaxed == TransportConfig.bleRSSIIsolatedRelaxed)

        let decision = scheduler.handleDiscovery(
            candidate(id: "distant", rssi: relaxed + 1, at: now),
            connectedOrConnectingCount: 0,
            existingState: nil,
            peripheralState: .disconnected,
            now: now.addingTimeInterval(TransportConfig.bleIsolationRelaxThresholdSeconds + 1)
        )
        #expect(decision == .connectNow)
    }

    @Test func theSoonerDelayStillLeavesBothPeersQueued() {
        let scheduler = BLEConnectionScheduler<String>(
            weakLinkCooldownSeconds: 30,
            weakLinkRSSICutoff: -90
        )
        let now = Date(timeIntervalSince1970: 210_000)
        scheduler.recordConnectionTimeout(peripheralID: "weak", at: now)
        scheduler.recordDisconnectError(peripheralID: "settling", at: now)
        scheduler.enqueue(candidate(id: "weak", rssi: -95, at: now))
        scheduler.enqueue(candidate(id: "settling", rssi: -50, at: now))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(1)
        )
        guard case .retryAfter = decision else {
            Issue.record("Expected a delay while both peers are waiting, got \(decision)")
            return
        }
        #expect(scheduler.candidateCount == 2)
    }

    @Test func resetDropsQueuedPeersAndFailureMemory() {
        let scheduler = BLEConnectionScheduler<String>(
            weakLinkCooldownSeconds: 30,
            weakLinkRSSICutoff: -90
        )
        let now = Date(timeIntervalSince1970: 180_000)
        scheduler.recordConnectionTimeout(peripheralID: "weak", at: now)
        scheduler.enqueue(candidate(id: "weak", rssi: -95, at: now))
        scheduler.enqueue(candidate(id: "other", rssi: -60, at: now))
        scheduler.reset()
        #expect(scheduler.candidateCount == 0)

        scheduler.enqueue(candidate(id: "weak", rssi: -95, at: now))
        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(1)
        )
        guard case .connect(let chosen) = decision else {
            Issue.record("Expected the timeout memory to be gone after reset, got \(decision)")
            return
        }
        #expect(chosen.peripheralID == "weak")
    }
}
