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
}
