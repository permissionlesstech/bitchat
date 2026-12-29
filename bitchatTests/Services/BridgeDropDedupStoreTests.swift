//
// BridgeDropDedupStoreTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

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
        #expect(inserted)
        #expect(set.contains("a", now: start))
        let duplicate = set.insert("a", now: start.addingTimeInterval(30))
        #expect(!duplicate)

        // Past the lifetime the slot is free again.
        let later = start.addingTimeInterval(61)
        #expect(!set.contains("a", now: later))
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
        #expect(!set.contains("oldest", now: check))
        #expect(set.contains("middle", now: check))
        #expect(set.contains("newest", now: check))
    }

    @Test func removeReleasesSlot() {
        let now = Date()
        var set = ExpiringIDSet(capacity: 8, lifetime: 3600)
        set.insert("a", now: now)
        set.remove("a")
        #expect(!set.contains("a", now: now))
        let reinserted = set.insert("a", now: now)
        #expect(reinserted)
    }

    @Test func initPrunesExpiredPersistedEntries() {
        let now = Date()
        let set = ExpiringIDSet(
            capacity: 8,
            lifetime: 3600,
            entries: [
                "stale": now.addingTimeInterval(-7200),
                "fresh": now.addingTimeInterval(-60)
            ],
            now: now
        )
        #expect(!set.contains("stale", now: now))
        #expect(set.contains("fresh", now: now))
    }

    // MARK: - Store round trip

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

    @Test func historyOffKeepsHandledDropsAndDropsSentKeys() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-history-off-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let recorded = Date(timeIntervalSince1970: 1_700_000_000)
        func makeStore() -> BridgeDropDedupStore {
            BridgeDropDedupStore(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        }

        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: notificationCenter)
        makeStore().save(
            BridgeDropDedupStore.Snapshot(
                publishedDropKeys: ["msg-1": recorded],
                seenDropEventIDs: ["event-1": recorded]
            ),
            synchronous: true
        )

        // Load with history on, so the load itself does not filter.
        PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: notificationCenter)
        let stored = makeStore().load()
        #expect(stored.publishedDropKeys.isEmpty)
        #expect(stored.seenDropEventIDs == ["event-1": recorded])
    }

    @Test func stealthLaunchScrubsStaleRecordAndRefusesWrites() {
        let parentDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-stealth-\(UUID().uuidString)", isDirectory: true)
        let nestedDir = parentDir.appendingPathComponent("courier", isDirectory: true)
        let fileURL = nestedDir.appendingPathComponent("bridge-drop-dedup.json")
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: parentDir)
        }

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

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
        let stealthStore = BridgeDropDedupStore(
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(stealthStore.load().publishedDropKeys.isEmpty)
        #expect(stealthStore.load().seenDropEventIDs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        stealthStore.save(
            BridgeDropDedupStore.Snapshot(
                publishedDropKeys: ["ram-key": Date()],
                seenDropEventIDs: ["ram-event": Date()]
            ),
            synchronous: true
        )
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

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

    @Test @MainActor func runtimeSwitchesInvalidateQueuedWriteAndRemoveWhatMayNotStay() {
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

        // A load with history off rewrites a file that a launch with history on left.
        store.save(
            BridgeDropDedupStore.Snapshot(
                publishedDropKeys: ["sent": Date()],
                seenDropEventIDs: ["handled": Date()]
            ),
            synchronous: true
        )
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: notificationCenter)
        _ = store.load()
        PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: notificationCenter)
        let afterHistoryOff = store.load()
        #expect(afterHistoryOff.publishedDropKeys.isEmpty)
        #expect(Set(afterHistoryOff.seenDropEventIDs.keys) == ["handled"])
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
