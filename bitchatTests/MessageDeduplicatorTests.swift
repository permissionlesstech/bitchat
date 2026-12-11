import Foundation
import os
import Testing
@testable import bitchat

struct MessageDeduplicatorTests {
    @Test func containsHonorsMaxAgeBoundaryWithoutInsertingOrPruning() {
        let t0 = ContinuousClock.now
        let clock = OSAllocatedUnfairLock(initialState: t0)
        let deduplicator = MessageDeduplicator(
            maxAge: 0.5,
            maxCount: 4,
            now: { clock.withLock { $0 } }
        )

        #expect(!deduplicator.contains("unseen"))
        #expect(!deduplicator.isDuplicate("unseen"))
        #expect(deduplicator.countForTesting == 1)

        clock.withLock { $0 = t0.advanced(by: .seconds(1)) }
        deduplicator.markProcessed("announce-back-peer")
        #expect(deduplicator.contains("announce-back-peer"))

        // Exact 500 ms dyadic boundary at a non-zero offset remains live.
        clock.withLock { $0 = t0.advanced(by: .milliseconds(1_500)) }
        #expect(deduplicator.contains("announce-back-peer"))

        clock.withLock { $0 = t0.advanced(by: .milliseconds(1_501)) }
        #expect(!deduplicator.contains("announce-back-peer"))
        #expect(deduplicator.countForTesting == 1)

        // Re-marking an expired entry refreshes its timestamp for a new window.
        deduplicator.markProcessed("announce-back-peer")
        clock.withLock { $0 = t0.advanced(by: .milliseconds(1_900)) }
        #expect(deduplicator.contains("announce-back-peer"))
    }

    @Test func isDuplicateTracksLiveWindowAndReacceptsExpiredID() {
        let t0 = ContinuousClock.now
        let clock = OSAllocatedUnfairLock(initialState: t0)
        let deduplicator = MessageDeduplicator(
            maxAge: 10,
            maxCount: 4,
            now: { clock.withLock { $0 } }
        )

        #expect(!deduplicator.isDuplicate("pkt-1"))
        clock.withLock { $0 = t0.advanced(by: .seconds(10)) }
        #expect(deduplicator.isDuplicate("pkt-1"))

        clock.withLock { $0 = t0.advanced(by: .milliseconds(10_001)) }
        #expect(!deduplicator.isDuplicate("pkt-1"))
        #expect(deduplicator.isDuplicate("pkt-1"))
    }

    @Test func cleanupEvictsExpiredEntriesFromBackingStorage() {
        let t0 = ContinuousClock.now
        let clock = OSAllocatedUnfairLock(initialState: t0)
        let deduplicator = MessageDeduplicator(
            maxAge: 5,
            maxCount: 8,
            now: { clock.withLock { $0 } }
        )

        deduplicator.markProcessed("a")
        deduplicator.markProcessed("b")
        #expect(deduplicator.countForTesting == 2)

        clock.withLock { $0 = t0.advanced(by: .seconds(6)) }
        #expect(!deduplicator.contains("a"))
        #expect(deduplicator.countForTesting == 2)

        deduplicator.cleanup()
        #expect(deduplicator.countForTesting == 0)
    }

    @Test func capacityEvictsOldestInFIFOOrderAndResetClearsState() {
        let t0 = ContinuousClock.now
        let clock = OSAllocatedUnfairLock(initialState: t0)
        let deduplicator = MessageDeduplicator(
            maxAge: 300,
            maxCount: 2,
            now: { clock.withLock { $0 } }
        )

        #expect(!deduplicator.isDuplicate("a"))
        clock.withLock { $0 = t0.advanced(by: .seconds(1)) }
        #expect(!deduplicator.isDuplicate("b"))
        // Duplicate check on "a" does not promote it ahead of "b" in FIFO order.
        #expect(deduplicator.isDuplicate("a"))

        clock.withLock { $0 = t0.advanced(by: .seconds(2)) }
        #expect(!deduplicator.isDuplicate("c"))
        #expect(!deduplicator.contains("a"))
        #expect(deduplicator.contains("b"))
        #expect(deduplicator.contains("c"))

        deduplicator.reset()
        #expect(deduplicator.countForTesting == 0)
        #expect(!deduplicator.contains("b"))
        #expect(!deduplicator.contains("c"))
    }

    @Test func backwardInjectedClockStepClampsToHighWaterMark() {
        let t0 = ContinuousClock.now
        let clock = OSAllocatedUnfairLock(initialState: t0.advanced(by: .seconds(10)))
        let deduplicator = MessageDeduplicator(
            maxAge: 10,
            maxCount: 2,
            now: { clock.withLock { $0 } }
        )

        #expect(!deduplicator.isDuplicate("first"))
        // Stepping the injected clock back by 5s must clamp "second" to t0 + 10s (not t0 + 5s),
        // so at t0 + 20s "second" is still at its 10s boundary rather than expired at 15s.
        clock.withLock { $0 = t0.advanced(by: .seconds(5)) }
        #expect(!deduplicator.isDuplicate("second"))

        clock.withLock { $0 = t0.advanced(by: .seconds(20)) }
        #expect(deduplicator.contains("second"))

        clock.withLock { $0 = t0.advanced(by: .seconds(21)) }
        #expect(!deduplicator.contains("first"))
        #expect(!deduplicator.contains("second"))
        deduplicator.cleanup()
        #expect(deduplicator.countForTesting == 0)
    }
}
