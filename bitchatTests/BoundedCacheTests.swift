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

    @Test func orderedKeysAndKeySetReflectLiveEntriesAfterRemovalAndEviction() {
        var cache = BoundedCache<String, Int>(capacity: 3)
        cache.set("a", value: 1, refreshOrder: false)
        cache.set("b", value: 2, refreshOrder: false)
        cache.set("c", value: 3, refreshOrder: false)
        cache.set("a", value: 10, refreshOrder: false)
        cache.remove("b")
        cache.set("d", value: 4, refreshOrder: false)

        #expect(cache.orderedKeys == ["a", "c", "d"])
        #expect(cache.keySet == ["a", "c", "d"])

        // Capacity is still enforced in FIFO order when inserting a fourth live key.
        cache.set("e", value: 5, refreshOrder: false)
        #expect(cache.orderedKeys == ["c", "d", "e"])
        #expect(cache.keySet == ["c", "d", "e"])
    }

    @Test func drainingSmallCacheCompactsOrderHistory() {
        var cache = BoundedCache<String, Int>(capacity: 4)
        for index in 0..<4 {
            cache.set("k\(index)", value: index, refreshOrder: false)
        }
        for index in 0..<4 {
            cache.remove("k\(index)")
        }
        cache.pruneExpired(now: Date())
        cache.shrinkIfOversized()
        #expect(cache.count == 0)
        #expect(cache.orderedKeys.isEmpty)
        #expect(cache.historyCountForTesting == 0)
    }

    @MainActor
    @Test func pendingGiftWrapTrackerEvictsFIFOAndRemovesWithoutOrderDrift() {
        let tracker = NostrPendingGiftWrapTracker(capacity: 3)
        tracker.register(id: "id-1")
        tracker.register(id: "id-2")
        tracker.register(id: "id-3")
        // Duplicate registration must keep original FIFO order.
        tracker.register(id: "id-1")
        #expect(tracker.order == ["id-1", "id-2", "id-3"])
        #expect(tracker.ids == ["id-1", "id-2", "id-3"])

        #expect(tracker.remove(id: "id-2"))
        #expect(!tracker.remove(id: "id-2"))
        #expect(tracker.order == ["id-1", "id-3"])
        #expect(tracker.ids == ["id-1", "id-3"])

        tracker.register(id: "id-4")
        tracker.register(id: "id-5")
        #expect(tracker.order == ["id-3", "id-4", "id-5"])
        #expect(tracker.ids == ["id-3", "id-4", "id-5"])

        tracker.clear()
        #expect(tracker.order.isEmpty)
        #expect(tracker.ids.isEmpty)
    }
}
