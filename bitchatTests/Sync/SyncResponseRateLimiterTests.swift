import Foundation
import Testing
import BitFoundation
@testable import bitchat

struct SyncResponseRateLimiterTests {

    private let peer = PeerID(str: "1122334455667788")
    private let otherPeer = PeerID(str: "8899aabbccddeeff")

    @Test func allowsResponsesUpToBudgetThenBlocks() {
        var limiter = SyncResponseRateLimiter(maxResponses: 2, window: 30)
        let now = ContinuousClock.now

        let first = limiter.shouldRespond(to: peer, now: now)
        let second = limiter.shouldRespond(to: peer, now: now + .seconds(1))
        let third = limiter.shouldRespond(to: peer, now: now + .seconds(2))

        #expect(first)
        #expect(second)
        #expect(!third)
    }

    @Test func budgetIsPerPeer() {
        var limiter = SyncResponseRateLimiter(maxResponses: 1, window: 30)
        let now = ContinuousClock.now

        let first = limiter.shouldRespond(to: peer, now: now)
        let repeated = limiter.shouldRespond(to: peer, now: now)
        let other = limiter.shouldRespond(to: otherPeer, now: now)

        #expect(first)
        #expect(!repeated)
        #expect(other)
    }

    @Test func allowsAgainAfterWindowSlides() {
        var limiter = SyncResponseRateLimiter(maxResponses: 1, window: 30)
        let now = ContinuousClock.now

        let first = limiter.shouldRespond(to: peer, now: now)
        let insideWindow = limiter.shouldRespond(to: peer, now: now + .seconds(29))
        let afterWindow = limiter.shouldRespond(to: peer, now: now + .seconds(31))

        #expect(first)
        #expect(!insideWindow)
        #expect(afterWindow)
    }

    @Test func pruneDropsExpiredHistory() {
        var limiter = SyncResponseRateLimiter(maxResponses: 1, window: 30)
        let now = ContinuousClock.now

        let first = limiter.shouldRespond(to: peer, now: now)
        #expect(limiter.trackedPeerCount == 1)

        limiter.prune(now: now + .seconds(31))
        #expect(limiter.trackedPeerCount == 0)

        let afterPrune = limiter.shouldRespond(to: peer, now: now + .seconds(32))

        #expect(first)
        #expect(afterPrune)
    }

    @Test func shouldRespondEvictsExpiredPeersWithoutExternalPrune() {
        var limiter = SyncResponseRateLimiter(maxResponses: 1, window: 30)
        let now = ContinuousClock.now

        let initial = limiter.shouldRespond(to: peer, now: now)
        #expect(initial)
        #expect(limiter.trackedPeerCount == 1)

        let later = now + .seconds(31)
        let other = limiter.shouldRespond(to: otherPeer, now: later)
        #expect(other)
        #expect(limiter.trackedPeerCount == 1)

        let peerAgain = limiter.shouldRespond(to: peer, now: later)
        #expect(peerAgain)
    }

    @Test func shouldRespondKeepsActivePeersWhenPruningOthers() {
        var limiter = SyncResponseRateLimiter(maxResponses: 1, window: 30)
        let now = ContinuousClock.now

        let firstPeer = limiter.shouldRespond(to: peer, now: now)
        let firstOther = limiter.shouldRespond(to: otherPeer, now: now + .seconds(15))
        #expect(firstPeer)
        #expect(firstOther)
        #expect(limiter.trackedPeerCount == 2)

        // At +31s, `peer` has aged out while `otherPeer` is still inside its window.
        let later = now + .seconds(31)
        let otherBlocked = limiter.shouldRespond(to: otherPeer, now: later)
        #expect(!otherBlocked)
        #expect(limiter.trackedPeerCount == 1)

        let peerAllowed = limiter.shouldRespond(to: peer, now: later)
        #expect(peerAllowed)
        #expect(limiter.trackedPeerCount == 2)
    }
}
