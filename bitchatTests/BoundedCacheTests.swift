import Foundation
import Testing
@testable import bitchat

struct BoundedCacheTests {
    @Test func repeatedSingleKeyRefreshesKeepHistoryBounded() {
        var cache = BoundedCache<String, Int>(capacity: 64)
        for index in 0..<10_000 {
            cache.set("hot", value: index)
        }
        #expect(cache.count == 1)
        #expect(cache.value(for: "hot") == 9_999)
        #expect(cache.historyCountForTesting <= 128)
    }

    @Test func repeatedHotKeyRefreshWithColdFrontEntryCompactsHistory() {
        var cache = BoundedCache<String, Int>(capacity: 64)
        cache.set("cold", value: 0)
        for index in 1...10_000 {
            cache.set("hot", value: index)
        }
        #expect(cache.count == 2)
        #expect(cache.value(for: "cold") == 0)
        #expect(cache.value(for: "hot") == 10_000)
        #expect(cache.historyCountForTesting <= 128)
    }

    @Test func fifoModePreservesInsertionOrderAndReportsDuplicates() {
        var cache = BoundedCache<String, Void>(capacity: 3)

        let insertedA = cache.set("a", value: (), refreshOrder: false)
        let insertedB = cache.set("b", value: (), refreshOrder: false)
        let insertedC = cache.set("c", value: (), refreshOrder: false)
        #expect(insertedA)
        #expect(insertedB)
        #expect(insertedC)
        // Re-inserting an existing key returns false without refreshing its FIFO slot.
        let reinsertedA = cache.set("a", value: (), refreshOrder: false)
        #expect(!reinsertedA)

        // Inserting a fourth key evicts "a" (the oldest insertion), not "b".
        let insertedD = cache.set("d", value: (), refreshOrder: false)
        #expect(insertedD)
        #expect(!cache.contains("a"))
        #expect(cache.contains("b"))
        #expect(cache.contains("c"))
        #expect(cache.contains("d"))
    }

    @Test func timedContainsDropsAnEntryAfterItsTTL() {
        var cache = BoundedCache<String, Void>(capacity: 4, ttl: 10)
        let inserted = cache.containsOrInsert("announce-back-peer", value: (), nowSeconds: 1_000)
        let stillLive = cache.contains("announce-back-peer", nowSeconds: 1_009)
        let expired = cache.contains("announce-back-peer", nowSeconds: 1_011)
        #expect(!inserted)
        #expect(stillLive)
        #expect(!expired)
    }

    @Test func removedEntriesDoNotConsumeCapacitySlots() {
        var cache = BoundedCache<String, Set<String>>(capacity: 2)

        cache.set("t1", value: ["alice"], refreshOrder: false)
        cache.set("t2", value: ["bob"], refreshOrder: false)
        cache.remove("t1")

        // Adding a new entry fills the freed slot rather than evicting "t2".
        cache.set("t3", value: ["carol"], refreshOrder: false)
        #expect(cache.count == 2)
        #expect(cache.value(for: "t2") == ["bob"])
        #expect(cache.value(for: "t3") == ["carol"])
    }

    @Test func fifoTTLUpdatesDoNotStallExpiryPruningAndExpiredReinsertReturnsTrue() {
        var cache = BoundedCache<String, Int>(capacity: 4, ttl: 10)
        let t0 = Date(timeIntervalSinceReferenceDate: 1_000)

        let insertedA = cache.set("a", value: 1, now: t0, refreshOrder: false)
        let insertedB = cache.set("b", value: 2, now: t0.addingTimeInterval(2), refreshOrder: false)
        #expect(insertedA)
        #expect(insertedB)

        // Updating live key "a" with refreshOrder: false keeps FIFO timestamp monotonic.
        let updatedA = cache.set("a", value: 10, now: t0.addingTimeInterval(5), refreshOrder: false)
        #expect(!updatedA)

        // At t0 + 13 both "a" and "b" have expired; pruning must not stall on "a".
        let tExpired = t0.addingTimeInterval(13)
        cache.pruneExpired(now: tExpired)
        #expect(cache.count == 0)

        // Reinserting an expired key with refreshOrder: false returns true.
        let insertedC = cache.set("c", value: 3, now: t0, refreshOrder: false)
        let reinsertedC = cache.set("c", value: 30, now: t0.addingTimeInterval(20), refreshOrder: false)
        #expect(insertedC)
        #expect(reinsertedC)
        #expect(cache.value(for: "c") == 30)
    }

    @Test func futureDatedHeadDoesNotKeepExpiredEntriesBehindIt() {
        var cache = BoundedCache<String, Int>(capacity: 4, ttl: 10)
        let t0 = Date(timeIntervalSinceReferenceDate: 1_000)

        cache.set("future", value: 1, now: t0.addingTimeInterval(10_000))
        cache.set("old", value: 2, now: t0)

        let now = t0.addingTimeInterval(11)
        cache.pruneExpired(now: now)

        #expect(cache.count == 1)
        #expect(cache.value(for: "future", now: now) == 1)
        #expect(cache.value(for: "old", now: now) == nil)
    }

    @Test func smallBackwardStepExpiresTheEntryBehindAStillFreshHead() {
        var cache = BoundedCache<String, Int>(capacity: 4, ttl: 10)
        cache.set("a", value: 1, now: Date(timeIntervalSinceReferenceDate: 1005))
        cache.set("b", value: 2, now: Date(timeIntervalSinceReferenceDate: 1000))

        let atBoundary = Date(timeIntervalSinceReferenceDate: 1010)
        cache.pruneExpired(now: atBoundary)
        #expect(cache.value(for: "b", now: atBoundary) == 2)

        let caughtUp = Date(timeIntervalSinceReferenceDate: 1011)
        cache.pruneExpired(now: caughtUp)
        #expect(cache.value(for: "a", now: caughtUp) == 1)
        #expect(cache.value(for: "b", now: caughtUp) == nil)

        // Boundary must not rescan: a second pass at the same instant stays put.
        cache.pruneExpired(now: caughtUp)
        #expect(cache.count == 1)
    }

    @Test func duplicateHitsStayCheapUntilTheOutOfOrderEntryCanExpire() {
        var cache = BoundedCache<String, Int>(capacity: 8, ttl: 10)
        let insertedA = cache.containsOrInsert("a", value: 1, nowSeconds: 1005)
        let insertedB = cache.containsOrInsert("b", value: 2, nowSeconds: 1000)
        let duplicateA = cache.containsOrInsert("a", value: 9, nowSeconds: 1010)
        #expect(!insertedA)
        #expect(!insertedB)
        #expect(duplicateA)
        #expect(cache.contains("b", nowSeconds: 1010))
        #expect(!cache.contains("b", nowSeconds: 1011))
        #expect(cache.contains("a", nowSeconds: 1011))
    }

    @Test func midQueueInversionExpiresBehindANewerLiveEntry() {
        var cache = BoundedCache<String, Int>(capacity: 4, ttl: 10)
        cache.set("a", value: 1, now: Date(timeIntervalSinceReferenceDate: 1000))
        cache.set("b", value: 2, now: Date(timeIntervalSinceReferenceDate: 1008))
        cache.set("c", value: 3, now: Date(timeIntervalSinceReferenceDate: 1003))

        let now = Date(timeIntervalSinceReferenceDate: 1014)
        cache.pruneExpired(now: now)
        #expect(cache.value(for: "a", now: now) == nil)
        #expect(cache.value(for: "c", now: now) == nil)
        #expect(cache.value(for: "b", now: now) == 2)
    }

    @Test func removedHeadStillExpiresTheOutOfOrderEntryBehindIt() {
        var cache = BoundedCache<String, Int>(capacity: 4, ttl: 10)
        cache.set("a", value: 1, now: Date(timeIntervalSinceReferenceDate: 1000))
        cache.set("b", value: 2, now: Date(timeIntervalSinceReferenceDate: 1008))
        cache.set("c", value: 3, now: Date(timeIntervalSinceReferenceDate: 1003))
        let removed = cache.remove("a")
        #expect(removed == 1)

        let now = Date(timeIntervalSinceReferenceDate: 1014)
        cache.pruneExpired(now: now)
        #expect(cache.value(for: "c", now: now) == nil)
        #expect(cache.value(for: "b", now: now) == 2)
    }

    @Test func fullCacheDropsTheExpiredEntryInsteadOfTheFreshHead() {
        var cache = BoundedCache<String, Int>(capacity: 2, ttl: 10)
        let freshInsert = cache.containsOrInsert("fresh", value: 1, nowSeconds: 1000)
        let freshDuplicate = cache.containsOrInsert("fresh", value: 1, nowSeconds: 1000)
        let staleInsert = cache.containsOrInsert("stale", value: 2, nowSeconds: 990)
        #expect(!freshInsert)
        #expect(freshDuplicate)
        #expect(!staleInsert)

        let inserted = cache.containsOrInsert("next", value: 3, nowSeconds: 1001)
        #expect(!inserted)
        #expect(cache.contains("fresh", nowSeconds: 1001))
        #expect(!cache.contains("stale", nowSeconds: 1001))
        #expect(cache.contains("next", nowSeconds: 1001))
    }

    @Test func emptyingTheCacheClearsTheTimestampWatermark() {
        var cache = BoundedCache<String, Int>(capacity: 2, ttl: 10)
        cache.set("a", value: 1, now: Date(timeIntervalSinceReferenceDate: 10_000))
        cache.pruneExpired(now: Date(timeIntervalSinceReferenceDate: 10_011))
        #expect(cache.count == 0)

        cache.set("b", value: 2, now: Date(timeIntervalSinceReferenceDate: 1000))
        let stillLive = Date(timeIntervalSinceReferenceDate: 1005)
        cache.pruneExpired(now: stillLive)
        #expect(cache.value(for: "b", now: stillLive) == 2)
    }
}
