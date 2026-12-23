import XCTest
import BitFoundation
@testable import bitchat

final class NoiseRateLimiterTests: XCTestCase {
    func test_allowLocalHandshake_blocksAfterPerPeerLimit() {
        let limiter = NoiseRateLimiter()
        let peerID = makePeerID(1)

        for _ in 0..<NoiseSecurityConstants.maxHandshakesPerMinute {
            XCTAssertTrue(limiter.allowLocalHandshake(with: peerID))
        }

        XCTAssertFalse(limiter.allowLocalHandshake(with: peerID))
    }

    func test_allowLocalHandshake_blocksAfterGlobalLimitAcrossPeers() {
        let limiter = NoiseRateLimiter()

        for index in 0..<NoiseSecurityConstants.maxGlobalHandshakesPerMinute {
            XCTAssertTrue(limiter.allowLocalHandshake(with: makePeerID(index)))
        }

        XCTAssertFalse(limiter.allowLocalHandshake(with: makePeerID(10_000)))
    }

    func test_reset_clearsPerPeerHandshakeLimit() async {
        let limiter = NoiseRateLimiter()
        let peerID = makePeerID(7)

        for _ in 0..<NoiseSecurityConstants.maxHandshakesPerMinute {
            XCTAssertTrue(limiter.allowLocalHandshake(with: peerID))
        }
        XCTAssertFalse(limiter.allowLocalHandshake(with: peerID))

        limiter.reset(for: peerID)
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(limiter.allowLocalHandshake(with: peerID))
    }

    func test_allowMessage_blocksAfterPerPeerLimit() {
        let limiter = NoiseRateLimiter()
        let peerID = makePeerID(9)

        for _ in 0..<NoiseSecurityConstants.maxMessagesPerSecond {
            XCTAssertTrue(limiter.allowMessage(from: peerID))
        }

        XCTAssertFalse(limiter.allowMessage(from: peerID))
    }

    func test_resetAll_clearsGlobalHandshakeLimit() async {
        let limiter = NoiseRateLimiter()

        for index in 0..<NoiseSecurityConstants.maxGlobalHandshakesPerMinute {
            XCTAssertTrue(limiter.allowLocalHandshake(with: makePeerID(index)))
        }
        XCTAssertFalse(limiter.allowLocalHandshake(with: makePeerID(20_000)))

        limiter.resetAll()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(limiter.allowLocalHandshake(with: makePeerID(20_001)))
    }

    private func makePeerID(_ value: Int) -> PeerID {
        PeerID(str: String(format: "%016x", value))
    }

    // MARK: - Separate handshake budgets

    func test_allowInboundHandshake_limitsEachIngressOnItsOwn() {
        let limiter = NoiseRateLimiter()
        let flooded = NoiseHandshakeIngress.relayed(link: "c:relay")

        for _ in 0..<NoiseSecurityConstants.maxHandshakesPerMinute {
            XCTAssertTrue(limiter.allowInboundHandshake(via: flooded))
        }
        XCTAssertFalse(limiter.allowInboundHandshake(via: flooded))

        // The same link's bound peer, another link, and a packet with no
        // link each keep a budget the flooded one cannot reach.
        for other in [
            NoiseHandshakeIngress.linkPeer(link: "c:relay"),
            .relayed(link: "c:other"),
            .linkPeer(link: "p:other"),
            .unattributed
        ] {
            for _ in 0..<NoiseSecurityConstants.maxHandshakesPerMinute {
                XCTAssertTrue(limiter.allowInboundHandshake(via: other))
            }
            XCTAssertFalse(limiter.allowInboundHandshake(via: other))
        }
    }

    func test_inboundAndRecoveryHandshakes_doNotSpendTheLocalBudget() {
        let limiter = NoiseRateLimiter()
        let peerID = makePeerID(1)

        // More inbound handshakes, over more links, than the device starts
        // in total, and every recovery one peer is allowed.
        for link in 0..<NoiseSecurityConstants.maxGlobalHandshakesPerMinute {
            XCTAssertTrue(limiter.allowInboundHandshake(via: .relayed(link: "c:\(link)")))
            XCTAssertTrue(limiter.allowInboundHandshake(via: .linkPeer(link: "c:\(link)")))
        }
        for _ in 0..<NoiseSecurityConstants.maxHandshakesPerMinute {
            XCTAssertTrue(limiter.allowRecoveryHandshake(with: peerID))
        }
        XCTAssertFalse(limiter.allowRecoveryHandshake(with: peerID))

        for _ in 0..<NoiseSecurityConstants.maxHandshakesPerMinute {
            XCTAssertTrue(limiter.allowLocalHandshake(with: peerID))
        }
        XCTAssertFalse(limiter.allowLocalHandshake(with: peerID))
        let otherPeers = NoiseSecurityConstants.maxGlobalHandshakesPerMinute
            - NoiseSecurityConstants.maxHandshakesPerMinute
        for index in 0..<otherPeers {
            XCTAssertTrue(limiter.allowLocalHandshake(with: makePeerID(100 + index)))
        }
        XCTAssertFalse(limiter.allowLocalHandshake(with: makePeerID(10_000)))

        // A full local budget leaves inbound handshakes and recoveries alone.
        XCTAssertTrue(limiter.allowInboundHandshake(via: .relayed(link: "c:fresh")))
        XCTAssertTrue(limiter.allowRecoveryHandshake(with: makePeerID(2)))
    }

    func test_inboundMap_doesNotRetainIngressPastItsWindow() {
        let (limiter, advance) = makeLimiter()

        for link in 0..<20 {
            XCTAssertTrue(limiter.allowInboundHandshake(via: .relayed(link: "c:\(link)")))
        }
        XCTAssertEqual(limiter.trackedInboundHandshakeIngressCount, 20)

        advance(NoiseSecurityConstants.handshakeRateLimitWindow + 1)
        XCTAssertTrue(limiter.allowMessage(from: makePeerID(1)))

        XCTAssertEqual(
            limiter.trackedInboundHandshakeIngressCount,
            0,
            "links that are gone must not be retained once their window has passed"
        )
    }

    // MARK: - Peer-map retention

    private func makeLimiter() -> (limiter: NoiseRateLimiter, advance: (TimeInterval) -> Void) {
        var current = ContinuousClock.now
        let limiter = NoiseRateLimiter(now: { current })
        return (limiter, { seconds in
            current = current.advanced(by: .seconds(seconds))
        })
    }

    func test_handshakeMap_doesNotRetainPeersPastTheirWindow() {
        let (limiter, advance) = makeLimiter()

        // Stay inside the global per-minute budget so every peer is admitted.
        let peerCount = 20
        for index in 0..<peerCount {
            XCTAssertTrue(limiter.allowLocalHandshake(with: makePeerID(index + 1)))
        }
        XCTAssertEqual(limiter.trackedHandshakePeerCount, peerCount)

        advance(NoiseSecurityConstants.handshakeRateLimitWindow + 1)
        XCTAssertTrue(limiter.allowLocalHandshake(with: makePeerID(200)))

        XCTAssertEqual(
            limiter.trackedHandshakePeerCount,
            1,
            "departed peers must not be retained once their handshake window has passed"
        )
    }

    func test_messageMap_doesNotRetainPeersPastTheirWindow() {
        let (limiter, advance) = makeLimiter()

        let peerCount = 10
        for index in 0..<peerCount {
            XCTAssertTrue(limiter.allowMessage(from: makePeerID(index + 1)))
        }
        XCTAssertEqual(limiter.trackedMessagePeerCount, peerCount)

        advance(NoiseSecurityConstants.messageRateLimitWindow + 1)
        XCTAssertTrue(limiter.allowMessage(from: makePeerID(200)))

        XCTAssertEqual(
            limiter.trackedMessagePeerCount,
            1,
            "departed peers must not be retained once their message window has passed"
        )
    }

    func test_pruningUsesEachMapsWindow() {
        let (limiter, advance) = makeLimiter()
        let peerID = makePeerID(1)
        XCTAssertTrue(limiter.allowLocalHandshake(with: peerID))
        XCTAssertTrue(limiter.allowMessage(from: peerID))

        advance(NoiseSecurityConstants.messageRateLimitWindow)
        XCTAssertTrue(limiter.allowLocalHandshake(with: makePeerID(2)))
        XCTAssertEqual(limiter.trackedMessagePeerCount, 0)
        XCTAssertEqual(limiter.trackedHandshakePeerCount, 2)

        advance(NoiseSecurityConstants.handshakeRateLimitWindow)
        XCTAssertTrue(limiter.allowMessage(from: peerID))
        XCTAssertEqual(limiter.trackedHandshakePeerCount, 0)
        XCTAssertEqual(limiter.trackedMessagePeerCount, 1)
    }

    func test_pruningKeepsAPeerStillInsideItsWindow() {
        let (limiter, advance) = makeLimiter()
        let peerID = makePeerID(7)

        for _ in 0..<NoiseSecurityConstants.maxHandshakesPerMinute {
            XCTAssertTrue(limiter.allowLocalHandshake(with: peerID))
        }
        XCTAssertFalse(limiter.allowLocalHandshake(with: peerID))

        // Inside the one-minute window, pruning must keep the peer's budget spent.
        advance(5)
        XCTAssertFalse(
            limiter.allowLocalHandshake(with: peerID),
            "a peer still inside its window must stay rate limited across a prune"
        )
        XCTAssertEqual(limiter.trackedHandshakePeerCount, 1)

        advance(NoiseSecurityConstants.handshakeRateLimitWindow - 5)
        XCTAssertTrue(limiter.allowLocalHandshake(with: peerID))
        XCTAssertEqual(limiter.trackedHandshakePeerCount, 1)
    }

    func test_resetForPeer_preservesGlobalBudgetAndPostResetExpiry() {
        let (limiter, advance) = makeLimiter()
        let targetPeer = makePeerID(1)
        let perPeerLimit = NoiseSecurityConstants.maxHandshakesPerMinute
        let globalLimit = NoiseSecurityConstants.maxGlobalHandshakesPerMinute

        for _ in 0..<perPeerLimit {
            XCTAssertTrue(limiter.allowLocalHandshake(with: targetPeer))
        }
        XCTAssertFalse(limiter.allowLocalHandshake(with: targetPeer))
        XCTAssertEqual(limiter.trackedHandshakePeerCount, 1)

        limiter.reset(for: targetPeer)
        XCTAssertEqual(limiter.trackedHandshakePeerCount, 0)

        advance(10)
        for _ in 0..<perPeerLimit {
            XCTAssertTrue(limiter.allowLocalHandshake(with: targetPeer))
        }
        XCTAssertFalse(limiter.allowLocalHandshake(with: targetPeer))

        let remainingPeers = globalLimit - 2 * perPeerLimit
        for index in 0..<remainingPeers {
            XCTAssertTrue(limiter.allowLocalHandshake(with: makePeerID(100 + index)))
        }
        XCTAssertFalse(limiter.allowLocalHandshake(with: makePeerID(200)))

        // At t = 60, the t = 0 reset slots expire without clearing targetPeer's t = 10 budget.
        advance(NoiseSecurityConstants.handshakeRateLimitWindow - 10)
        XCTAssertFalse(limiter.allowLocalHandshake(with: targetPeer))
        XCTAssertTrue(limiter.allowLocalHandshake(with: makePeerID(200)))
        XCTAssertEqual(limiter.trackedHandshakePeerCount, remainingPeers + 2)

        advance(10)
        XCTAssertTrue(limiter.allowLocalHandshake(with: targetPeer))
        XCTAssertEqual(limiter.trackedHandshakePeerCount, 2)
    }
}
