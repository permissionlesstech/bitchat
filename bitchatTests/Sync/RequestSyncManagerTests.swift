import XCTest
import BitFoundation
@testable import bitchat

final class RequestSyncManagerTests: XCTestCase {
    func test_isValidResponse_returnsFalseWhenPacketIsNotRSR() {
        let clock = MutableSyncClock(now: 1_000)
        let manager = RequestSyncManager(responseWindow: 30, now: { clock.now })

        manager.registerRequest(to: PeerID(str: "aaaaaaaaaaaaaaaa"))
        XCTAssertFalse(manager.isValidResponse(from: PeerID(str: "aaaaaaaaaaaaaaaa"), isRSR: false))
    }

    func test_isValidResponse_returnsFalseForUnsolicitedRSR() {
        let clock = MutableSyncClock(now: 1_000)
        let manager = RequestSyncManager(responseWindow: 30, now: { clock.now })

        XCTAssertFalse(manager.isValidResponse(from: PeerID(str: "bbbbbbbbbbbbbbbb"), isRSR: true))
    }

    func test_isValidResponse_acceptsRecentRequest() async {
        let clock = MutableSyncClock(now: 1_000)
        let manager = RequestSyncManager(responseWindow: 30, now: { clock.now })
        let peerID = PeerID(str: "cccccccccccccccc")

        manager.registerRequest(to: peerID)
        let registered = await waitUntil {
            manager.debugPendingRequestCount == 1
        }
        XCTAssertTrue(registered)

        clock.now = 1_020
        XCTAssertTrue(manager.isValidResponse(from: peerID, isRSR: true))
    }

    func test_cleanup_removesExpiredRequestsAndPreservesFreshOnes() async {
        let clock = MutableSyncClock(now: 1_000)
        let manager = RequestSyncManager(responseWindow: 30, now: { clock.now })
        let expiredPeer = PeerID(str: "dddddddddddddddd")
        let freshPeer = PeerID(str: "eeeeeeeeeeeeeeee")

        manager.registerRequest(to: expiredPeer)
        _ = await waitUntil { manager.debugPendingRequestCount == 1 }

        clock.now = 1_010
        manager.registerRequest(to: freshPeer)
        let bothRegistered = await waitUntil {
            manager.debugPendingRequestCount == 2
        }
        XCTAssertTrue(bothRegistered)

        clock.now = 1_035
        XCTAssertFalse(manager.isValidResponse(from: expiredPeer, isRSR: true))
        XCTAssertTrue(manager.isValidResponse(from: freshPeer, isRSR: true))

        manager.cleanup()
        let cleaned = await waitUntil {
            manager.debugPendingRequestCount == 1
        }
        XCTAssertTrue(cleaned)
        XCTAssertFalse(manager.isValidResponse(from: expiredPeer, isRSR: true))
        XCTAssertTrue(manager.isValidResponse(from: freshPeer, isRSR: true))
    }

    func test_isValidResponse_acceptsResponseToBroadcastRequestWithinWindow() {
        let clock = MutableSyncClock(now: 1_000)
        let manager = RequestSyncManager(responseWindow: 30, now: { clock.now })
        let responder = PeerID(str: "1234567890abcdef")

        XCTAssertFalse(manager.isValidResponse(from: responder, isRSR: true))

        manager.registerBroadcastRequest()
        clock.now = 1_015
        XCTAssertTrue(manager.isValidResponse(from: responder, isRSR: true))

        clock.now = 1_031
        XCTAssertFalse(manager.isValidResponse(from: responder, isRSR: true))

        manager.cleanup()
        XCTAssertFalse(manager.isValidResponse(from: responder, isRSR: true))
    }

    func test_isValidResponse_slidesActiveUnicastStreamUpToMaxLifetime() {
        let clock = MutableSyncClock(now: 1_000)
        let manager = RequestSyncManager(
            responseWindow: 30,
            maxResponseLifetime: 100,
            now: { clock.now }
        )
        let responder = PeerID(str: "abababababababab")
        let idlePeer = PeerID(str: "cdcdcdcdcdcdcdcd")

        manager.registerRequest(to: responder)
        manager.registerRequest(to: idlePeer)

        // Streaming RSR chunks every 25s keeps `responder` valid past the initial 30s
        // window (supporting ~60s 1 MiB synced media transfers), while `idlePeer` expires.
        for tick in [1_025.0, 1_050.0, 1_075.0, 1_095.0] {
            clock.now = tick
            XCTAssertTrue(manager.isValidResponse(from: responder, isRSR: true), "tick \(tick)")
        }
        clock.now = 1_035
        XCTAssertFalse(manager.isValidResponse(from: idlePeer, isRSR: true))

        // Hard `maxResponseLifetime` ceiling bounds total duration even under continuous traffic.
        clock.now = 1_101
        XCTAssertFalse(manager.isValidResponse(from: responder, isRSR: true))
    }

    func test_recordActivityFalse_checksWindowWithoutSlidingUntilRecorded() {
        let clock = MutableSyncClock(now: 1_000)
        let manager = RequestSyncManager(
            responseWindow: 30,
            maxResponseLifetime: 100,
            now: { clock.now }
        )
        let responder = PeerID(str: "efefefefefefefef")
        manager.registerRequest(to: responder)

        // Read-only ingress checks at t = 1_025 must not slide `lastActivityAt` when the
        // packet later fails authentication or duplicate filtering.
        clock.now = 1_025
        XCTAssertTrue(manager.isValidResponse(from: responder, isRSR: true, recordActivity: false))

        clock.now = 1_031
        XCTAssertFalse(manager.isValidResponse(from: responder, isRSR: true, recordActivity: false))
        // `recordResponseActivity` cannot revive an already-expired request either.
        manager.recordResponseActivity(from: responder)
        XCTAssertFalse(manager.isValidResponse(from: responder, isRSR: true))

        // Once re-requested, an authenticated arrival calling `recordResponseActivity` slides the window.
        manager.registerRequest(to: responder)
        clock.now = 1_055
        XCTAssertTrue(manager.isValidResponse(from: responder, isRSR: true, recordActivity: false))
        manager.recordResponseActivity(from: responder)
        clock.now = 1_080
        XCTAssertTrue(manager.isValidResponse(from: responder, isRSR: true, recordActivity: false))
    }

    private func waitUntil(
        timeout: TimeInterval = TestConstants.settleTimeout,
        condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }
}

private final class MutableSyncClock {
    var now: TimeInterval

    init(now: TimeInterval) {
        self.now = now
    }
}
