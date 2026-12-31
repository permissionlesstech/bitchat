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
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let store = BridgeDropDedupStore(
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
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
            dedupStore: store,
            defaults: defaults,
            notificationCenter: notificationCenter
        )

        // First flush clamps both future keys to `t0` and persists their FIFO order.
        service.flushDedupSnapshot()
        let clampedSnapshot = BridgeDropDedupStore(
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        ).load()
        #expect(clampedSnapshot.publishedDropKeys == ["z-older-pub": t0, "a-newer-pub": t0])
        #expect(clampedSnapshot.publishedDropOrder == ["z-older-pub", "a-newer-pub"])
        #expect(clampedSnapshot.seenDropEventIDs == ["recent-seen": t0.addingTimeInterval(-10)])
        #expect(clampedSnapshot.seenDropOrder == ["recent-seen"])

        // Simulated relaunch after clamping keeps `z-older-pub` ahead of `a-newer-pub` despite equal dates.
        currentNow = t0.addingTimeInterval(5)
        let relaunched = BridgeCourierService(
            now: { currentNow },
            dedupStore: BridgeDropDedupStore(
                fileURL: fileURL,
                defaults: defaults,
                notificationCenter: notificationCenter
            ),
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        relaunched.flushDedupSnapshot()
        let relaunchedSnapshot = BridgeDropDedupStore(
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        ).load()
        #expect(relaunchedSnapshot.publishedDropOrder == ["z-older-pub", "a-newer-pub"])

        // Advance injected clock past the 24h lifetime with zero new inserts; idle flush drops all keys.
        currentNow = t0.addingTimeInterval(CourierEnvelope.maxLifetimeSeconds + 1)
        relaunched.flushDedupSnapshot()
        let expiredSnapshot = BridgeDropDedupStore(
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        ).load()
        #expect(expiredSnapshot.publishedDropKeys.isEmpty)
        #expect(expiredSnapshot.seenDropEventIDs.isEmpty)
    }

    private func makeIsolatedDefaults() -> (
        defaults: UserDefaults,
        suiteName: String,
        notificationCenter: NotificationCenter
    ) {
        let suiteName = "bridge-dedup-store-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName, NotificationCenter())
    }

    @Test func snapshotRoundTripsThroughDisk() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-store-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let recorded = Date(timeIntervalSince1970: 1_700_000_000)

        let store = BridgeDropDedupStore(
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        store.save(BridgeDropDedupStore.Snapshot(
            publishedDropKeys: ["msg-1": recorded],
            seenDropEventIDs: ["event-1": recorded]
        ))

        let reloaded = BridgeDropDedupStore(
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        ).load()
        #expect(reloaded.publishedDropKeys["msg-1"] == recorded)
        #expect(reloaded.seenDropEventIDs["event-1"] == recorded)
    }

    @Test func wipeRemovesTheRecord() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-store-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }

        let store = BridgeDropDedupStore(
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        store.save(BridgeDropDedupStore.Snapshot(
            publishedDropKeys: ["msg-1": Date()],
            seenDropEventIDs: [:]
        ))
        store.wipe()

        let reloaded = BridgeDropDedupStore(
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        ).load()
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

    @Test func stealthAndRamOnlyLaunchScrubStaleRecordAndRefuseWrites() {
        let parentDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-stealth-\(UUID().uuidString)", isDirectory: true)
        let nestedDir = parentDir.appendingPathComponent("courier", isDirectory: true)
        let fileURL = nestedDir.appendingPathComponent("bridge-drop-dedup.json")
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: parentDir)
        }

        for applyNonPersisting in [
            { PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter()) },
            {
                PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: NotificationCenter())
                PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: NotificationCenter())
            }
        ] {
            PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: NotificationCenter())
            let seeder = BridgeDropDedupStore(
                fileURL: fileURL,
                defaults: defaults,
                notificationCenter: NotificationCenter()
            )
            seeder.save(
                BridgeDropDedupStore.Snapshot(
                    publishedDropKeys: ["stale-key": Date()],
                    seenDropEventIDs: ["stale-event": Date()]
                ),
                synchronous: true
            )
            #expect(FileManager.default.fileExists(atPath: fileURL.path))

            applyNonPersisting()

            let nonPersistingStore = BridgeDropDedupStore(
                fileURL: fileURL,
                defaults: defaults,
                notificationCenter: notificationCenter
            )
            #expect(!FileManager.default.fileExists(atPath: fileURL.path))
            #expect(nonPersistingStore.load().publishedDropKeys.isEmpty)
            #expect(nonPersistingStore.load().seenDropEventIDs.isEmpty)

            nonPersistingStore.save(
                BridgeDropDedupStore.Snapshot(
                    publishedDropKeys: ["ram-key": Date()],
                    seenDropEventIDs: ["ram-event": Date()]
                ),
                synchronous: true
            )
            #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        }

        // Fresh launch in Stealth with no directory yet never creates the courier folder.
        try? FileManager.default.removeItem(at: parentDir)
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
        let freshStealth = BridgeDropDedupStore(
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        _ = freshStealth.load()
        freshStealth.save(
            BridgeDropDedupStore.Snapshot(publishedDropKeys: ["k": Date()], seenDropEventIDs: [:]),
            synchronous: true
        )
        #expect(!FileManager.default.fileExists(atPath: nestedDir.path))
    }

    @Test @MainActor func runtimeSwitchToStealthAndRamOnlyInvalidatesQueuedWriteAndScrubsDisk() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-queued-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }

        let store = BridgeDropDedupStore(
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        // Queue an async off-main write, then immediately flip to Stealth before draining.
        store.save(BridgeDropDedupStore.Snapshot(
            publishedDropKeys: ["queued-stealth": Date()],
            seenDropEventIDs: ["queued-event": Date()]
        ))
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)
        AppSupportFileStore.drainPendingWrites()
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // Switch back to Everyday: nothing stale was persisted or resurrected.
        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: notificationCenter)
        let afterReturn = store.load()
        #expect(afterReturn.publishedDropKeys.isEmpty)
        #expect(afterReturn.seenDropEventIDs.isEmpty)

        // Repeat with RAM-only toggle (Everyday Mode + Save History OFF).
        store.save(
            BridgeDropDedupStore.Snapshot(publishedDropKeys: ["seeded": Date()], seenDropEventIDs: [:]),
            synchronous: true
        )
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        store.save(BridgeDropDedupStore.Snapshot(
            publishedDropKeys: ["queued-ram-only": Date()],
            seenDropEventIDs: [:]
        ))
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: notificationCenter)
        AppSupportFileStore.drainPendingWrites()
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func deinitRemovesPrivacyModeObserverWithoutRetainCycle() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-deinit-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }

        weak var weakStore: BridgeDropDedupStore?
        do {
            let store = BridgeDropDedupStore(
                fileURL: fileURL,
                defaults: defaults,
                notificationCenter: notificationCenter
            )
            weakStore = store
            store.save(
                BridgeDropDedupStore.Snapshot(publishedDropKeys: ["k": Date()], seenDropEventIDs: [:]),
                synchronous: true
            )
        }
        #expect(weakStore == nil)

        // Posting after deinit must not crash or touch the removed observer.
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test @MainActor func defaultStandardStoreHonorsStealthWithSharedStateGate() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let fileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("bridge-dedup-standard-\(UUID().uuidString).json")
            let defaults = UserDefaults.standard
            let previousMode = defaults.object(forKey: PrivacyModeSettings.modeKey)
            let previousPersist = defaults.object(forKey: PrivacyModeSettings.persistHistoryKey)
            defer {
                if let previousMode {
                    defaults.set(previousMode, forKey: PrivacyModeSettings.modeKey)
                } else {
                    defaults.removeObject(forKey: PrivacyModeSettings.modeKey)
                }
                if let previousPersist {
                    defaults.set(previousPersist, forKey: PrivacyModeSettings.persistHistoryKey)
                } else {
                    defaults.removeObject(forKey: PrivacyModeSettings.persistHistoryKey)
                }
                try? FileManager.default.removeItem(at: fileURL)
            }

            // Use a private center so parallel tests observing NotificationCenter.default
            // do not scrub their own files when this test flips UserDefaults.standard.
            let notificationCenter = NotificationCenter()
            PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: notificationCenter)
            let store = BridgeDropDedupStore(fileURL: fileURL, notificationCenter: notificationCenter)
            store.save(
                BridgeDropDedupStore.Snapshot(publishedDropKeys: ["std": Date()], seenDropEventIDs: [:]),
                synchronous: true
            )
            #expect(FileManager.default.fileExists(atPath: fileURL.path))

            PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)
            AppSupportFileStore.drainPendingWrites()
            #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        }
    }

    @Test func concurrentOffMainSaveRacingScrubCannotResurrectFile() async {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-offmain-race-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }

        for iteration in 0..<25 {
            PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: notificationCenter)
            let store = BridgeDropDedupStore(
                fileURL: fileURL,
                defaults: defaults,
                notificationCenter: notificationCenter
            )
            let snapshot = BridgeDropDedupStore.Snapshot(
                publishedDropKeys: ["msg-\(iteration)": Date()],
                seenDropEventIDs: ["ev-\(iteration)": Date()]
            )

            let suite = suiteName
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for _ in 0..<10 {
                        store.save(snapshot)
                    }
                }
                group.addTask {
                    if let taskDefaults = UserDefaults(suiteName: suite) {
                        PrivacyModeSettings.setMode(.stealth, in: taskDefaults, notificationCenter: NotificationCenter())
                    }
                    store.scrub()
                }
            }
            AppSupportFileStore.drainPendingWrites()
            #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        }
    }
}
