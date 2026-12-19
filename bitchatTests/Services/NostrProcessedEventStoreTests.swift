//
// NostrProcessedEventStoreTests.swift
// bitchatTests
//
// Regression tests for write-failure retries, deferred recovery flushing on
// load/loadAsync, and deferred queue deduplication in NostrProcessedEventStore.
// This is free and unencumbered software released into the public domain.
//

import Foundation
import os
import Testing
@testable import bitchat

@Suite("Nostr Processed Event Store")
struct NostrProcessedEventStoreTests {
    private final class FaultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var shouldFailRead = false
        private var shouldFailWrite = false

        func setFailRead(_ value: Bool) {
            lock.lock()
            shouldFailRead = value
            lock.unlock()
        }

        func setFailWrite(_ value: Bool) {
            lock.lock()
            shouldFailWrite = value
            lock.unlock()
        }

        func failRead() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return shouldFailRead
        }

        func failWrite() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return shouldFailWrite
        }
    }

    private func makeFaultyStore(
        harness: NostrProcessedEventStorePrivacyHarness,
        failRead: Bool = false,
        failWrite: Bool = false
    ) -> (store: NostrProcessedEventStore, faults: FaultBox) {
        let faults = FaultBox()
        faults.setFailRead(failRead)
        faults.setFailWrite(failWrite)
        let fileURL = harness.fileURL
        let store = harness.makeStore(
            saveEventIDs: { ids in
                if faults.failWrite() {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
                }
                let data = try JSONEncoder().encode(ids)
                try data.write(to: fileURL, options: [.atomic])
            },
            readData: { url in
                if faults.failRead() {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            }
        )
        return (store, faults)
    }

    @Test func append_retriesAfterTransientWriteFailure() {
        let h = NostrProcessedEventStorePrivacyHarness(prefix: "nostr-write-retry")
        defer { h.cleanup() }

        let (store, faults) = makeFaultyStore(harness: h, failWrite: true)

        store.append(["evt-1"], cap: 100)
        #expect(store.load().isEmpty)
        #expect(h.makeStore(isolatedCenter: true).load().isEmpty)

        faults.setFailWrite(false)
        store.append(["evt-1"], cap: 100)
        #expect(store.load() == ["evt-1"])
        #expect(h.makeStore(isolatedCenter: true).load() == ["evt-1"])
    }

    @Test func append_retainsUnsavedIDsAcrossSubsequentAppendAfterWriteFailure() {
        let h = NostrProcessedEventStorePrivacyHarness(prefix: "nostr-write-retain")
        defer { h.cleanup() }

        let (store, faults) = makeFaultyStore(harness: h, failWrite: true)

        store.append(["evt-1"], cap: 100)
        #expect(store.load().isEmpty)

        faults.setFailWrite(false)
        store.append(["evt-2"], cap: 100)
        #expect(store.load() == ["evt-1", "evt-2"])
        #expect(h.makeStore(isolatedCenter: true).load() == ["evt-1", "evt-2"])
    }

    @Test func load_drainsAndPersistsDeferredIDsAfterReadRecovery() throws {
        let h = NostrProcessedEventStorePrivacyHarness(prefix: "nostr-load-drain")
        defer { h.cleanup() }

        try h.seed(["old1", "old2"])
        let (store, faults) = makeFaultyStore(harness: h, failRead: true)

        store.append(["while-locked"], cap: 100)
        #expect(store.load().isEmpty)

        faults.setFailRead(false)
        #expect(store.load() == ["old1", "old2", "while-locked"])
        #expect(h.makeStore(isolatedCenter: true).load() == ["old1", "old2", "while-locked"])
    }

    @Test func loadAsync_drainsAndPersistsDeferredIDsAfterReadRecovery() async throws {
        let h = NostrProcessedEventStorePrivacyHarness(prefix: "nostr-load-async-drain")
        defer { h.cleanup() }

        try h.seed(["old1", "old2"])
        let (store, faults) = makeFaultyStore(harness: h, failRead: true)

        store.append(["while-locked"], cap: 100)
        #expect(store.load().isEmpty)

        faults.setFailRead(false)
        let loaded = await withCheckedContinuation { continuation in
            store.loadAsync { ids in
                continuation.resume(returning: ids)
            }
        }
        #expect(loaded == ["old1", "old2", "while-locked"])
        #expect(h.makeStore(isolatedCenter: true).load() == ["old1", "old2", "while-locked"])
    }

    @Test func deferredIDs_deduplicatedBeforeCapTrimDuringTransientError() throws {
        let h = NostrProcessedEventStorePrivacyHarness(prefix: "nostr-deferred-dedup")
        defer { h.cleanup() }

        try h.seed(["old1"])
        let (store, faults) = makeFaultyStore(harness: h, failRead: true)

        store.append(["a", "b"], cap: 3)
        store.append(["b", "b", "b"], cap: 3)
        #expect(store.load().isEmpty)

        faults.setFailRead(false)
        #expect(store.load() == ["old1", "a", "b"])
    }

    @Test func mergeAndSave_writeFailureAfterReadRecovery_prunesAlreadyPersistedDeferredIDs() throws {
        let h = NostrProcessedEventStorePrivacyHarness(prefix: "nostr-prune-deferred")
        defer { h.cleanup() }

        try h.seed(["old1"])
        let (store, faults) = makeFaultyStore(harness: h, failRead: true, failWrite: true)

        store.append(["old1", "d1"], cap: 2)
        #expect(store.load().isEmpty)

        faults.setFailRead(false)
        store.append(["d2"], cap: 2)
        #expect(store.load() == ["old1"])

        faults.setFailWrite(false)
        #expect(store.load() == ["d1", "d2"])
    }

    @Test func wipe_clearsDeferredIDs() throws {
        let h = NostrProcessedEventStorePrivacyHarness(prefix: "nostr-wipe-deferred")
        defer { h.cleanup() }

        try h.seed(["old1"])
        let (store, faults) = makeFaultyStore(harness: h, failRead: true)

        store.append(["pre-panic"], cap: 100)
        store.wipe()

        faults.setFailRead(false)
        #expect(store.load().isEmpty)
    }

    // MARK: - Stealth & RAM-Only Privacy Mode Tests

    @MainActor @Test func stealthColdLaunch_scrubsPreexistingFileWithoutReadingAndSettlesCleanly() async throws {
        let h = NostrProcessedEventStorePrivacyHarness()
        defer { h.cleanup() }
        try h.seed(["old-1", "old-2"])

        let readCount = OSAllocatedUnfairLock(initialState: 0)
        h.setMode(.stealth, broadcast: false)
        let store = h.makeStore(readData: { url in
            readCount.withLock { $0 += 1 }
            return try Data(contentsOf: url)
        })

        #expect(await h.waitForFile(exists: false))
        let outcome = await h.loadOutcome(store)
        #expect(outcome.eventIDs.isEmpty)
        #expect(!outcome.didFailTransiently)
        #expect(readCount.withLock { $0 } == 0)

        store.append(["ram-only-1"], cap: 100)
        #expect(store.load().isEmpty)
        #expect(!h.fileExists)
        #expect(readCount.withLock { $0 } == 0)
    }

    @MainActor @Test func ramOnlyToggle_scrubsDiskResetsAppendLogAndWritesAtomicallyOnEverydayReturn() async throws {
        let h = NostrProcessedEventStorePrivacyHarness()
        defer { h.cleanup() }
        let store = h.makeStore()

        store.append(["ev-1"], cap: 100)
        store.append(["ev-2"], cap: 100)
        #expect(store.load() == ["ev-1", "ev-2"])
        #expect(h.fileExists)

        h.setPersistHistory(false)
        #expect(await h.waitForFile(exists: false))
        #expect(store.load().isEmpty)

        store.append(["ram-session"], cap: 100)
        #expect(store.load().isEmpty)
        #expect(!h.fileExists)

        h.setPersistHistory(true)
        store.append(["after-everyday-1"], cap: 100)
        #expect(await h.waitForFile(exists: true))
        #expect(store.load() == ["after-everyday-1"])

        store.append(["after-everyday-2"], cap: 100)
        #expect(store.load() == ["after-everyday-1", "after-everyday-2"])
        #expect(h.makeStore(isolatedCenter: true).load() == ["after-everyday-1", "after-everyday-2"])
    }

    @MainActor @Test func blockedScrub_neverResurrectsOnEverydayReturnAndRetriesOnUnlock() async throws {
        let h = NostrProcessedEventStorePrivacyHarness()
        defer { h.cleanup() }

        // Empty Everyday return while scrub is blocked never reads stale file and removes it on unlock.
        do {
            try h.seed(["stale-1"])
            try h.setPermissions(0o555)
            h.setMode(.stealth, broadcast: false)
            let emptyStore = h.makeStore()
            let stealthOutcome = await h.loadOutcome(emptyStore)
            #expect(stealthOutcome.eventIDs.isEmpty)
            #expect(!stealthOutcome.didFailTransiently)
            #expect(h.fileExists)

            h.setMode(.everyday)
            let everydayOutcome = await h.loadOutcome(emptyStore)
            #expect(everydayOutcome.eventIDs.isEmpty)
            #expect(!everydayOutcome.didFailTransiently)
            #expect(h.fileExists)

            try h.setPermissions(0o700)
            h.postProtectedDataAvailable()
            #expect(await h.waitForFile(exists: false))
        }

        // Deferred Everyday write replaces stale file atomically on unlock; extra unlock keeps it.
        try h.seed(["stale-2"])
        try h.setPermissions(0o555)
        h.setMode(.stealth, broadcast: false)
        let activeStore = h.makeStore()
        #expect(activeStore.load().isEmpty)

        h.setMode(.everyday)
        activeStore.append(["fresh-1"], cap: 100)
        #expect(activeStore.load().isEmpty)

        try h.setPermissions(0o700)
        h.postProtectedDataAvailable()
        #expect(await TestHelpers.waitUntil { h.makeStore(isolatedCenter: true).load() == ["fresh-1"] })
        h.postProtectedDataAvailable()
        #expect(activeStore.load() == ["fresh-1"])
        #expect(h.makeStore(isolatedCenter: true).load() == ["fresh-1"])
    }

    @MainActor @Test func lockedBootToStealth_clearsDeferredIDsAndDeletesFileOnUnlock() async throws {
        let h = NostrProcessedEventStorePrivacyHarness()
        defer { h.cleanup() }
        try h.seed(["old-1", "old-2"])

        let locked = OSAllocatedUnfairLock(initialState: true)
        let store = h.makeStore(readData: { url in
            if locked.withLock({ $0 }) {
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
            }
            return try Data(contentsOf: url)
        })

        store.append(["while-locked"], cap: 100)
        #expect((await h.loadOutcome(store)).didFailTransiently)

        try h.setPermissions(0o555)
        h.setMode(.stealth)
        #expect(store.load().isEmpty)
        #expect(h.fileExists)

        locked.withLock { $0 = false }
        try h.setPermissions(0o700)
        h.postProtectedDataAvailable()
        #expect(await h.waitForFile(exists: false))

        h.setMode(.everyday)
        #expect(store.load().isEmpty)
        #expect(!h.fileExists)
    }

    @MainActor @Test func missingFileScrubUnrelatedNotificationsRapidBounceAndBlockedWipe() async throws {
        let h = NostrProcessedEventStorePrivacyHarness()
        defer { h.cleanup() }

        // Missing file on Stealth launch (NSFileNoSuchFileError) does not arm pending scrub.
        do {
            try FileManager.default.createDirectory(at: h.dir, withIntermediateDirectories: true)
            h.setMode(.stealth, broadcast: false)
            let missingStore = h.makeStore()
            #expect(missingStore.load().isEmpty)
            h.setMode(.everyday)
            try h.seed(["post-everyday"])
            h.postProtectedDataAvailable()
            #expect(missingStore.load().isEmpty)
            #expect(h.fileExists)
        }

        // Unrelated Everyday privacy notification preserves persisted state; rapid bounce still scrubs.
        do {
            let store = h.makeStore()
            #expect(store.load() == ["post-everyday"])
            PrivacyModeSettings.setSendReadReceipts(false, in: h.defaults, notificationCenter: h.notificationCenter)
            #expect(store.load() == ["post-everyday"])
            #expect(h.fileExists)

            let preBounceEpoch = store.currentRamOnlyEpoch
            h.setMode(.stealth)
            h.setMode(.everyday)
            #expect(await h.waitForFile(exists: false))
            store.append(["stale-epoch-id"], cap: 100, expectedRamOnlyEpoch: preBounceEpoch)
            #expect(store.load().isEmpty)
            #expect(!h.fileExists)

            // Blocked panic wipe retries removal on protected-data availability.
            store.append(["wipe-me"], cap: 100)
            #expect(store.load() == ["wipe-me"])
            try h.setPermissions(0o555)
            store.wipe()
            #expect(store.load().isEmpty)
            #expect(h.fileExists)

            try h.setPermissions(0o700)
            h.postProtectedDataAvailable()
            #expect(await h.waitForFile(exists: false))
        }

        // Releasing a store immediately after Stealth toggle still finishes the queued disk scrub.
        try h.seed(["release-after-stealth"])
        do {
            let transientStore = h.makeStore()
            #expect(transientStore.load() == ["release-after-stealth"])
            h.setMode(.stealth)
        }
        #expect(await h.waitForFile(exists: false))
    }
}

struct NostrProcessedEventStorePrivacyHarness {
    let dir: URL
    let fileURL: URL
    let suiteName: String
    let defaults: UserDefaults
    let notificationCenter = NotificationCenter()

    init(prefix: String = "nostr-processed-privacy") {
        let id = UUID().uuidString
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(id)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("processed-events.json")
        suiteName = "\(prefix)-\(id)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    func cleanup() {
        try? setPermissions(0o700)
        AppSupportFileStore.drainPendingWrites()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
    }

    func makeStore(
        saveEventIDs: (([String]) throws -> Void)? = nil,
        readData: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) },
        isolatedCenter: Bool = false
    ) -> NostrProcessedEventStore {
        NostrProcessedEventStore(
            fileURL: fileURL,
            saveEventIDs: saveEventIDs,
            readData: readData,
            defaults: defaults,
            notificationCenter: isolatedCenter ? NotificationCenter() : notificationCenter
        )
    }

    @MainActor
    func makeService(
        store: NostrProcessedEventStore,
        debounceNanoseconds: UInt64 = 0
    ) -> MessageDeduplicationService {
        MessageDeduplicationService(
            contentCapacity: 10,
            nostrEventCapacity: 10,
            nostrEventStore: store,
            persistDebounceNanoseconds: debounceNanoseconds
        )
    }

    func seed(_ ids: [String]) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(ids).write(to: fileURL, options: [.atomic])
    }

    func setPermissions(_ posix: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: posix], ofItemAtPath: dir.path)
    }

    func setMode(_ mode: PrivacyMode, broadcast: Bool = true) {
        PrivacyModeSettings.setMode(
            mode,
            in: defaults,
            notificationCenter: broadcast ? notificationCenter : NotificationCenter()
        )
    }

    func setModesOffMainBlockingCaller(_ modes: [PrivacyMode]) {
        final class DispatchBox: @unchecked Sendable {
            let defaults: UserDefaults
            let notificationCenter: NotificationCenter
            init(defaults: UserDefaults, notificationCenter: NotificationCenter) {
                self.defaults = defaults
                self.notificationCenter = notificationCenter
            }
        }
        let box = DispatchBox(defaults: defaults, notificationCenter: notificationCenter)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            for mode in modes {
                PrivacyModeSettings.setMode(mode, in: box.defaults, notificationCenter: box.notificationCenter)
            }
            done.signal()
        }
        done.wait()
    }

    func setPersistHistory(_ enabled: Bool, broadcast: Bool = true) {
        PrivacyModeSettings.setPersistPrivateHistory(
            enabled,
            in: defaults,
            notificationCenter: broadcast ? notificationCenter : NotificationCenter()
        )
    }

    func postProtectedDataAvailable() {
        notificationCenter.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
    }

    var fileExists: Bool { FileManager.default.fileExists(atPath: fileURL.path) }

    @MainActor
    func waitForFile(exists: Bool) async -> Bool {
        await TestHelpers.waitUntil { fileExists == exists }
    }

    @MainActor
    func loadOutcome(_ store: NostrProcessedEventStore) async -> NostrProcessedEventStore.AsyncLoadResult {
        await withCheckedContinuation { continuation in
            store.loadAsyncOutcome { outcome in continuation.resume(returning: outcome) }
        }
    }
}
