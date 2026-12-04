import Testing
@testable import bitchat

struct NostrPendingGiftWrapTrackerTests {
    @Test @MainActor func registerDropsTheOldestWhenFull() {
        let tracker = NostrPendingGiftWrapTracker(capacity: 2)
        tracker.register(id: "a")
        tracker.register(id: "b")
        tracker.register(id: "c")
        #expect(tracker.ids.contains("a") == false)
        #expect(tracker.order == ["b", "c"])
    }

    @Test @MainActor func removeDropsTheIdWithoutLosingTheNewerOne() {
        let tracker = NostrPendingGiftWrapTracker(capacity: 4)
        tracker.register(id: "a")
        tracker.register(id: "b")
        #expect(tracker.remove(id: "a"))
        #expect(tracker.order == ["b"])
        tracker.register(id: "a")
        #expect(tracker.order == ["b", "a"])
        #expect(tracker.ids.count == tracker.order.count)
    }

    @Test @MainActor func duplicateRegisterDoesNotConsumeASlot() {
        let tracker = NostrPendingGiftWrapTracker(capacity: 1)
        tracker.register(id: "a")
        tracker.register(id: "a")
        #expect(tracker.order == ["a"])
    }

    @Test @MainActor func compactionStillReportsTheLiveTail() {
        let tracker = NostrPendingGiftWrapTracker(capacity: 2)
        for index in 0..<40 {
            tracker.register(id: "id-\(index)")
        }
        #expect(tracker.order == ["id-38", "id-39"])
    }
}
