//
// MessageRateLimiterTests.swift
// bitchatTests
//
// Tests for the public-intake token buckets.
//

import Foundation
import Testing
@testable import bitchat

struct MessageRateLimiterTests {

    private func makeLimiter(
        senderCapacity: Double = 2,
        contentCapacity: Double = 100
    ) -> MessageRateLimiter {
        MessageRateLimiter(
            senderCapacity: senderCapacity,
            senderRefillPerSec: 0.0001,
            contentCapacity: contentCapacity,
            contentRefillPerSec: 0.0001
        )
    }

    @Test func senderBucketBlocksAfterCapacity() {
        var limiter = makeLimiter()
        let now = ContinuousClock.now

        let first = limiter.allow(senderKey: "s", contentKey: "c1", now: now)
        let second = limiter.allow(senderKey: "s", contentKey: "c2", now: now)
        let third = limiter.allow(senderKey: "s", contentKey: "c3", now: now)
        let otherSender = limiter.allow(senderKey: "other", contentKey: "c4", now: now)

        #expect(first)
        #expect(second)
        #expect(!third)
        #expect(otherSender)
    }

    @Test func contentFloodBucketBlocksRepeatedContentAcrossSenders() {
        var limiter = makeLimiter(senderCapacity: 100, contentCapacity: 1)
        let now = ContinuousClock.now

        let first = limiter.allow(senderKey: "a", contentKey: "same", now: now)
        let sameContent = limiter.allow(senderKey: "b", contentKey: "same", now: now)
        let newContent = limiter.allow(senderKey: "b", contentKey: "different", now: now)

        #expect(first)
        #expect(!sameContent)
        #expect(newContent)
    }

    @Test("Content buckets do not grow when sender is rate limited")
    func contentBucketsDoNotGrowAfterSenderLimit() {
        var limiter = MessageRateLimiter(
            senderCapacity: 1,
            senderRefillPerSec: 0,
            contentCapacity: 1,
            contentRefillPerSec: 0,
            maxSenderBuckets: 10,
            maxContentBuckets: 10,
            bucketIdleTTL: 60
        )
        let now = ContinuousClock.now

        let first = limiter.allow(senderKey: "sender", contentKey: "content-0", now: now)
        var rejected = true
        for index in 1...100 {
            if limiter.allow(senderKey: "sender", contentKey: "content-\(index)", now: now) {
                rejected = false
            }
        }

        #expect(first)
        #expect(rejected)
        #expect(limiter.bucketCountsForTesting.sender == 1)
        #expect(limiter.bucketCountsForTesting.content == 1)
    }

    @Test("Bucket maps evict entries at configured caps")
    func bucketMapsEvictAtConfiguredCaps() {
        let maxEntries = 3
        var limiter = MessageRateLimiter(
            senderCapacity: 1,
            senderRefillPerSec: 0,
            contentCapacity: 1,
            contentRefillPerSec: 0,
            maxSenderBuckets: maxEntries,
            maxContentBuckets: maxEntries,
            bucketIdleTTL: 60
        )
        let now = ContinuousClock.now

        for index in 0..<25 {
            _ = limiter.allow(
                senderKey: "sender-\(index)",
                contentKey: "content-\(index)",
                now: now.advanced(by: .seconds(index))
            )
        }

        #expect(limiter.bucketCountsForTesting.sender == maxEntries)
        #expect(limiter.bucketCountsForTesting.content == maxEntries)
    }

    // `ContinuousClock` does not step back in production. This test keeps a
    // bucket stamped after `now` from counting as idle: that rule would
    // evict every live bucket in one pass.
    @Test func aBackwardInstantDoesNotTreatLiveBucketsAsIdle() {
        var limiter = MessageRateLimiter(
            senderCapacity: 1,
            senderRefillPerSec: 0,
            contentCapacity: 1,
            contentRefillPerSec: 0,
            maxSenderBuckets: 2,
            maxContentBuckets: 2,
            bucketIdleTTL: 60
        )
        let now = ContinuousClock.now
        _ = limiter.allow(senderKey: "a", contentKey: "a", now: now)
        _ = limiter.allow(senderKey: "b", contentKey: "b", now: now)
        _ = limiter.allow(senderKey: "c", contentKey: "c", now: now.advanced(by: .milliseconds(-1)))
        #expect(limiter.bucketCountsForTesting.sender == 2)
        #expect(limiter.bucketCountsForTesting.content == 2)
    }

    @Test func fractionalRefillRestoresATokenAndIdleTTLDropsTheBucket() {
        var limiter = MessageRateLimiter(
            senderCapacity: 1,
            senderRefillPerSec: 2,
            contentCapacity: 10,
            contentRefillPerSec: 10,
            maxSenderBuckets: 2,
            maxContentBuckets: 2,
            bucketIdleTTL: 1
        )
        let t0 = ContinuousClock.now
        let first = limiter.allow(senderKey: "a", contentKey: "a", now: t0)
        let tooSoon = limiter.allow(senderKey: "a", contentKey: "a", now: t0.advanced(by: .milliseconds(100)))
        let refilled = limiter.allow(senderKey: "a", contentKey: "a", now: t0.advanced(by: .milliseconds(600)))
        #expect(first)
        #expect(!tooSoon)
        #expect(refilled)
        _ = limiter.allow(senderKey: "b", contentKey: "b", now: t0.advanced(by: .milliseconds(600)))
        #expect(limiter.bucketCountsForTesting.sender == 2)
        _ = limiter.allow(senderKey: "c", contentKey: "c", now: t0.advanced(by: .seconds(2)))
        #expect(limiter.bucketCountsForTesting.sender == 1)
    }

    @Test func refillCountsWholeSecondsOfALongerGap() {
        var limiter = MessageRateLimiter(
            senderCapacity: 3,
            senderRefillPerSec: 1,
            contentCapacity: 100,
            contentRefillPerSec: 100,
            maxSenderBuckets: 10,
            maxContentBuckets: 10,
            bucketIdleTTL: 600
        )
        let t0 = ContinuousClock.now
        for index in 0..<3 {
            let spent = limiter.allow(senderKey: "s", contentKey: "c\(index)", now: t0)
            #expect(spent)
        }
        // A 2.5 s gap refills 2.5 tokens: two messages pass, the third does not.
        let later = t0.advanced(by: .milliseconds(2_500))
        let fourth = limiter.allow(senderKey: "s", contentKey: "c3", now: later)
        let fifth = limiter.allow(senderKey: "s", contentKey: "c4", now: later)
        let sixth = limiter.allow(senderKey: "s", contentKey: "c5", now: later)
        #expect(fourth)
        #expect(fifth)
        #expect(!sixth)
    }

    @Test("Nil content key enforces sender limit without touching content buckets")
    func nilContentKeyEnforcesSenderLimitWithoutContentBuckets() {
        var limiter = MessageRateLimiter(
            senderCapacity: 2,
            senderRefillPerSec: 0,
            contentCapacity: 1,
            contentRefillPerSec: 0,
            maxSenderBuckets: 16,
            maxContentBuckets: 16,
            bucketIdleTTL: 60
        )
        let now = ContinuousClock.now

        for peerIndex in 0..<5 {
            let allowed = limiter.allow(senderKey: "peer-\(peerIndex)", contentKey: nil, now: now)
            #expect(allowed)
        }
        #expect(limiter.bucketCountsForTesting.content == 0)

        let secondAllowed = limiter.allow(senderKey: "peer-0", contentKey: nil, now: now)
        let thirdAllowed = limiter.allow(senderKey: "peer-0", contentKey: nil, now: now)
        #expect(secondAllowed)
        #expect(!thirdAllowed)
        #expect(limiter.bucketCountsForTesting.content == 0)
    }
}
