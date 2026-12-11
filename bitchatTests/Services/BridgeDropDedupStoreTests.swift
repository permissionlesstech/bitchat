//
// BridgeDropDedupStoreTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("Bridge drop dedup persistence")
struct BridgeDropDedupStoreTests {

    // MARK: - ExpiringIDSet

    @Test func entriesExpireAfterLifetime() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var set = ExpiringIDSet(capacity: 8, lifetime: 60)

        let inserted = set.insert("a", now: start)
        let presentAtStart = set.contains("a", now: start)
        #expect(inserted)
        #expect(presentAtStart)
        let duplicate = set.insert("a", now: start.addingTimeInterval(30))
        #expect(!duplicate)

        // Past the lifetime the slot is free again, and a later backward step cannot resurrect it.
        let later = start.addingTimeInterval(61)
        let presentAfterExpiry = set.contains("a", now: later)
        #expect(!presentAfterExpiry)
        let presentAfterRollback = set.contains("a", now: start.addingTimeInterval(10))
        #expect(!presentAfterRollback)
        let reinserted = set.insert("a", now: later)
        #expect(reinserted)
    }

    @Test func capacityEvictsOldestFirst() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var set = ExpiringIDSet(capacity: 2, lifetime: 3600)

        set.insert("oldest", now: start)
        set.insert("middle", now: start.addingTimeInterval(1))
        set.insert("newest", now: start.addingTimeInterval(2))

        let check = start.addingTimeInterval(3)
        let hasOldest = set.contains("oldest", now: check)
        let hasMiddle = set.contains("middle", now: check)
        let hasNewest = set.contains("newest", now: check)
        #expect(!hasOldest)
        #expect(hasMiddle)
        #expect(hasNewest)
    }

    @Test func removeReleasesSlot() {
        let now = Date()
        var set = ExpiringIDSet(capacity: 8, lifetime: 3600)
        set.insert("a", now: now)
        set.remove("a")
        let hasRemoved = set.contains("a", now: now)
        #expect(!hasRemoved)
        let reinserted = set.insert("a", now: now)
        #expect(reinserted)
    }

    @Test func initPrunesExpiredPersistedEntries() {
        let now = Date()
        var set = ExpiringIDSet(
            capacity: 8,
            lifetime: 3600,
            entries: [
                "stale": now.addingTimeInterval(-7200),
                "fresh": now.addingTimeInterval(-60)
            ],
            now: now
        )
        let hasStale = set.contains("stale", now: now)
        let hasFresh = set.contains("fresh", now: now)
        #expect(!hasStale)
        #expect(hasFresh)
    }

    @Test func initClampsFuturePersistedEntriesPreservingChronologicalFIFOOrder() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var set = ExpiringIDSet(
            capacity: 2,
            lifetime: 60,
            entries: [
                "z-older": now.addingTimeInterval(100),
                "a-newer": now.addingTimeInterval(300)
            ],
            now: now
        )

        let snapshotAtInit = set.liveSnapshot(now: now)
        #expect(snapshotAtInit.entries == ["z-older": now, "a-newer": now])
        #expect(snapshotAtInit.orderedKeys == ["z-older", "a-newer"])

        // Inserting one more key must evict `z-older` (recorded earlier), not `a-newer` (alphabetically first).
        let insertedThird = set.insert("c-post", now: now.addingTimeInterval(10))
        #expect(insertedThird)
        let hasOlder = set.contains("z-older", now: now.addingTimeInterval(10))
        let hasNewer = set.contains("a-newer", now: now.addingTimeInterval(10))
        let hasPost = set.contains("c-post", now: now.addingTimeInterval(10))
        #expect(!hasOlder)
        #expect(hasNewer)
        #expect(hasPost)

        // Clamped future entry expires 60s after `now`, not 300s + 60s.
        let hasNewerAfterLifetime = set.contains("a-newer", now: now.addingTimeInterval(61))
        #expect(!hasNewerAfterLifetime)
    }

    @Test func backwardInProcessClockStepClampsOnContainsAndLiveEntriesWithoutSliding() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var set = ExpiringIDSet(capacity: 2, lifetime: 60)

        let insertedOlder = set.insert("older", now: t0.addingTimeInterval(20))
        let insertedAhead = set.insert("ahead", now: t0.addingTimeInterval(3_600))
        #expect(insertedOlder)
        #expect(insertedAhead)

        // Read-only `contains` after a backward clock step (with zero new `insert`s)
        // clamps `"ahead"` to `steppedBack` immediately rather than pinning for 1h.
        let steppedBack = t0.addingTimeInterval(40)
        let presentAtStep = set.contains("ahead", now: steppedBack)
        #expect(presentAtStep)

        // At `t0 + 85`, `"older"` aged 65s (> 60s) while `"ahead"` aged 45s from `steppedBack`.
        let afterOlderExpires = t0.addingTimeInterval(85)
        let snapshotMidWindow = set.liveSnapshot(now: afterOlderExpires)
        #expect(snapshotMidWindow == ExpiringIDSet.Snapshot(
            entries: ["ahead": steppedBack],
            orderedKeys: ["ahead"]
        ))

        // At `t0 + 101` (61s after `steppedBack`), `"ahead"` expires on both `liveSnapshot` and `contains`
        // rather than sliding forward to `t0 + 101`.
        let afterAllExpire = t0.addingTimeInterval(101)
        let expiredSnapshot = set.liveSnapshot(now: afterAllExpire)
        let presentAfterAllExpire = set.contains("ahead", now: afterAllExpire)
        #expect(expiredSnapshot.entries.isEmpty)
        #expect(expiredSnapshot.orderedKeys.isEmpty)
        #expect(!presentAfterAllExpire)
    }

    @Test func clampedEntriesPreserveFIFOOrderAcrossDiskReloadsAndRepeatedBackwardSteps() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-fifo-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        // Relaunch 1 clamps two future-dated entries (where the older key sorts
        // alphabetically AFTER the newer key) onto the exact same timestamp `t0`.
        var firstLaunch = ExpiringIDSet(
            capacity: 2,
            lifetime: 60,
            entries: [
                "z-older": t0.addingTimeInterval(100),
                "a-newer": t0.addingTimeInterval(300)
            ],
            now: t0
        )
        let clamped = firstLaunch.liveSnapshot(now: t0)
        #expect(clamped.entries == ["z-older": t0, "a-newer": t0])
        #expect(clamped.orderedKeys == ["z-older", "a-newer"])

        let store = BridgeDropDedupStore(fileURL: fileURL)
        store.save(BridgeDropDedupStore.Snapshot(
            publishedDropKeys: clamped.entries,
            seenDropEventIDs: [:],
            publishedDropOrder: clamped.orderedKeys,
            seenDropOrder: []
        ))

        // Relaunch 2 loads equal-timestamp entries from disk, endures a second
        // backward clock step, and must still evict `z-older` before `a-newer`.
        let reloaded = BridgeDropDedupStore(fileURL: fileURL).load()
        var secondLaunch = ExpiringIDSet(
            capacity: 2,
            lifetime: 60,
            entries: reloaded.publishedDropKeys,
            orderedKeys: reloaded.publishedDropOrder,
            now: t0.addingTimeInterval(5)
        )
        let steppedAgain = t0.addingTimeInterval(-10)
        let stillHasOlderAtStep = secondLaunch.contains("z-older", now: steppedAgain)
        #expect(stillHasOlderAtStep)

        let postInsertTime = steppedAgain.addingTimeInterval(1)
        let insertedThird = secondLaunch.insert("m-third", now: postInsertTime)
        #expect(insertedThird)
        let hasOlderAfterEvict = secondLaunch.contains("z-older", now: postInsertTime)
        let hasNewerAfterEvict = secondLaunch.contains("a-newer", now: postInsertTime)
        let hasThirdAfterEvict = secondLaunch.contains("m-third", now: postInsertTime)
        #expect(!hasOlderAfterEvict)
        #expect(hasNewerAfterEvict)
        #expect(hasThirdAfterEvict)
    }

    @Test func sameTimestampInsertsPreserveFIFOAcrossRepeatedInProcessBackwardSteps() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var set = ExpiringIDSet(capacity: 2, lifetime: 60)

        let insertedFirst = set.insert("z-first", now: t0.addingTimeInterval(100))
        let insertedSecond = set.insert("a-second", now: t0.addingTimeInterval(100))
        #expect(insertedFirst)
        #expect(insertedSecond)

        _ = set.contains("z-first", now: t0.addingTimeInterval(50))
        _ = set.contains("z-first", now: t0)

        let insertedThird = set.insert("m-third", now: t0.addingTimeInterval(1))
        #expect(insertedThird)
        let hasFirst = set.contains("z-first", now: t0.addingTimeInterval(1))
        let hasSecond = set.contains("a-second", now: t0.addingTimeInterval(1))
        let hasThird = set.contains("m-third", now: t0.addingTimeInterval(1))
        #expect(!hasFirst)
        #expect(hasSecond)
        #expect(hasThird)
    }

    // MARK: - Store & Service flush round trip

    @MainActor
    @Test func courierServiceFlushUsesInjectedClockToClampAndPruneIdleSnapshot() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-flush-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let store = BridgeDropDedupStore(fileURL: fileURL)
        store.save(BridgeDropDedupStore.Snapshot(
            publishedDropKeys: [
                "z-older-pub": t0.addingTimeInterval(86_400 * 2),
                "a-newer-pub": t0.addingTimeInterval(86_400 * 5)
            ],
            seenDropEventIDs: ["recent-seen": t0.addingTimeInterval(-10)]
        ))

        var currentNow = t0
        let service = BridgeCourierService(
            now: { currentNow },
            dedupStore: store
        )

        // First flush clamps both future keys to `t0` and persists their FIFO order.
        service.flushDedupSnapshot()
        let clampedSnapshot = BridgeDropDedupStore(fileURL: fileURL).load()
        #expect(clampedSnapshot.publishedDropKeys == ["z-older-pub": t0, "a-newer-pub": t0])
        #expect(clampedSnapshot.publishedDropOrder == ["z-older-pub", "a-newer-pub"])
        #expect(clampedSnapshot.seenDropEventIDs == ["recent-seen": t0.addingTimeInterval(-10)])
        #expect(clampedSnapshot.seenDropOrder == ["recent-seen"])

        // Simulated relaunch after clamping keeps `z-older-pub` ahead of `a-newer-pub` despite equal dates.
        currentNow = t0.addingTimeInterval(5)
        let relaunched = BridgeCourierService(
            now: { currentNow },
            dedupStore: BridgeDropDedupStore(fileURL: fileURL)
        )
        relaunched.flushDedupSnapshot()
        let relaunchedSnapshot = BridgeDropDedupStore(fileURL: fileURL).load()
        #expect(relaunchedSnapshot.publishedDropOrder == ["z-older-pub", "a-newer-pub"])

        // Advance injected clock past the 24h lifetime with zero new inserts; idle flush drops all keys.
        currentNow = t0.addingTimeInterval(CourierEnvelope.maxLifetimeSeconds + 1)
        relaunched.flushDedupSnapshot()
        let expiredSnapshot = BridgeDropDedupStore(fileURL: fileURL).load()
        #expect(expiredSnapshot.publishedDropKeys.isEmpty)
        #expect(expiredSnapshot.seenDropEventIDs.isEmpty)
    }

    @Test func snapshotRoundTripsThroughDisk() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-store-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let recorded = Date(timeIntervalSince1970: 1_700_000_000)

        let store = BridgeDropDedupStore(fileURL: fileURL)
        store.save(BridgeDropDedupStore.Snapshot(
            publishedDropKeys: ["msg-1": recorded],
            seenDropEventIDs: ["event-1": recorded]
        ))

        let reloaded = BridgeDropDedupStore(fileURL: fileURL).load()
        #expect(reloaded.publishedDropKeys["msg-1"] == recorded)
        #expect(reloaded.seenDropEventIDs["event-1"] == recorded)
    }

    @Test func wipeRemovesTheRecord() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-store-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let store = BridgeDropDedupStore(fileURL: fileURL)
        store.save(BridgeDropDedupStore.Snapshot(
            publishedDropKeys: ["msg-1": Date()],
            seenDropEventIDs: [:]
        ))
        store.wipe()

        let reloaded = BridgeDropDedupStore(fileURL: fileURL).load()
        #expect(reloaded.publishedDropKeys.isEmpty)
        #expect(reloaded.seenDropEventIDs.isEmpty)
    }

    @Test func nonPersistingStoreStaysEmpty() {
        let store = BridgeDropDedupStore(persistsToDisk: false)
        store.save(BridgeDropDedupStore.Snapshot(
            publishedDropKeys: ["msg-1": Date()],
            seenDropEventIDs: [:]
        ))
        #expect(store.load().publishedDropKeys.isEmpty)
    }
}
