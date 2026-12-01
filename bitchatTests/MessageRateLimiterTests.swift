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
        let now = Date()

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
        let now = Date()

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
        let now = Date()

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

    @Test func backwardClockStepRefillsFromTheNewTime() {
        var limiter = MessageRateLimiter(
            senderCapacity: 1,
            senderRefillPerSec: 1,
            contentCapacity: 10,
            contentRefillPerSec: 1,
            maxSenderBuckets: 4,
            maxContentBuckets: 4,
            bucketIdleTTL: 60
        )
        let future = Date(timeIntervalSince1970: 10_000)
        let stepped = Date(timeIntervalSince1970: 9_000)

        let filled = limiter.allow(senderKey: "s", contentKey: "c", now: future)
        let atStep = limiter.allow(senderKey: "s", contentKey: "c2", now: stepped)
        let afterOneSecond = limiter.allow(senderKey: "s", contentKey: "c3", now: stepped.addingTimeInterval(1))
        #expect(filled)
        #expect(!atStep)
        #expect(afterOneSecond)
    }

    @Test func backwardClockStepKeepsTheActiveSenderInTheMap() {
        var limiter = MessageRateLimiter(
            senderCapacity: 1,
            senderRefillPerSec: 0,
            contentCapacity: 1,
            contentRefillPerSec: 0,
            maxSenderBuckets: 2,
            maxContentBuckets: 2,
            bucketIdleTTL: 60
        )
        let future = Date(timeIntervalSince1970: 10_000)
        let stepped = Date(timeIntervalSince1970: 9_000)
        let later = stepped.addingTimeInterval(1)

        let activeFirst = limiter.allow(senderKey: "active", contentKey: "a", now: future)
        let quietFirst = limiter.allow(senderKey: "quiet", contentKey: "b", now: future)
        let activeAtStep = limiter.allow(senderKey: "active", contentKey: "a2", now: stepped)
        let third = limiter.allow(senderKey: "third", contentKey: "c", now: later)
        // active was touched after the step, so the quiet key is the one evicted.
        // A fresh bucket would have allowed active; the surviving one is still empty.
        let activeStillEmpty = limiter.allow(senderKey: "active", contentKey: "a3", now: later)
        let quietWasEvicted = limiter.allow(senderKey: "quiet", contentKey: "b2", now: later)
        #expect(activeFirst)
        #expect(quietFirst)
        #expect(!activeAtStep)
        #expect(third)
        #expect(!activeStillEmpty)
        #expect(quietWasEvicted)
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
        let now = Date()

        for index in 0..<25 {
            _ = limiter.allow(
                senderKey: "sender-\(index)",
                contentKey: "content-\(index)",
                now: now.addingTimeInterval(TimeInterval(index))
            )
        }

        #expect(limiter.bucketCountsForTesting.sender == maxEntries)
        #expect(limiter.bucketCountsForTesting.content == maxEntries)
    }
}
