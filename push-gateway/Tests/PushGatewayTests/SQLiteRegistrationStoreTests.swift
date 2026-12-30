//
// SQLiteRegistrationStoreTests.swift
// PushGatewayTests
//
// Focused SQLite persistence, ACID durability, POSIX permission, HMAC-SHA256
// seen-event privacy, secure-delete scrubbing, and legacy JSON+WAL migration tests.
//
// This is free and unencumbered software released into the public domain.
//

import Foundation
import Testing
@testable import PushGatewayCore

@Suite("SQLiteRegistrationStoreTests")
struct SQLiteRegistrationStoreTests {
    private final class ClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ initial: Date) {
            self.current = initial
        }

        var value: Date {
            get { lock.withLock { current } }
            set { lock.withLock { current = newValue } }
        }
    }

    private static func makeDevice(
        token: String,
        platform: String = "ios",
        bundleID: String? = "chat.bitchat",
        sandbox: Bool = false,
        silentOnly: Bool = false,
        updatedAt: Date
    ) -> DeviceRegistration {
        DeviceRegistration(
            token: token,
            platform: platform,
            bundleID: bundleID,
            sandbox: sandbox,
            silentOnly: silentOnly,
            updatedAt: updatedAt
        )
    }

    private static func combinedDiskBytes(for dbURL: URL) throws -> Data {
        var bytes = try Data(contentsOf: dbURL)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: dbURL.path + suffix)
            if let data = try? Data(contentsOf: sidecar) {
                bytes.append(data)
            }
        }
        return bytes
    }

    private static func waitUntil(
        timeout: TimeInterval = 2.0,
        condition: @escaping @Sendable () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                Issue.record("Timed out waiting for async condition after \(timeout)s")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @Test("ACID incremental writes survive restart without writing any .json snapshot")
    func sqliteIncrementalWritesSurviveRestartWithoutWritingJSONSnapshot() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-acid-\(UUID().uuidString)", isDirectory: true)
        let jsonConfigURL = tempDir.appendingPathComponent("registrations.json")
        let dbURL = RegistrationStore.databaseURL(for: jsonConfigURL)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        #expect(dbURL.lastPathComponent == "registrations.sqlite")
        #expect(RegistrationStore.databaseURL(for: tempDir.appendingPathComponent("custom.sqlite")).lastPathComponent == "custom.sqlite")
        #expect(RegistrationStore.databaseURL(for: tempDir.appendingPathComponent("custom.db")).lastPathComponent == "custom.db")

        let pk1 = String(repeating: "1a", count: 32)
        let pk2 = String(repeating: "2b", count: 32)
        let tok1 = String(repeating: "aa", count: 32)
        let tok2 = String(repeating: "bb", count: 32)

        let store = RegistrationStore(
            persistenceURL: jsonConfigURL,
            persistDebounceInterval: 0.03,
            now: { baseDate }
        )

        // First batch: register two pubkeys (one with nil bundleID + silentOnly + sandbox).
        #expect(store.register(
            pubkeyHex: pk1,
            device: Self.makeDevice(token: tok1, platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false, updatedAt: baseDate),
            now: baseDate
        ))
        #expect(store.register(
            pubkeyHex: pk2,
            device: Self.makeDevice(token: tok2, platform: "macos", bundleID: nil, sandbox: true, silentOnly: true, updatedAt: baseDate),
            now: baseDate
        ))
        store.flush()
        #expect(store.diskWriteCount == 1)
        #expect(!FileManager.default.fileExists(atPath: jsonConfigURL.path))
        #expect(FileManager.default.fileExists(atPath: dbURL.path))

        let diag = try #require(store.sqliteDiagnosticsForTesting())
        #expect(diag.userVersion == 1)
        #expect(diag.journalMode == "wal")
        #expect(diag.synchronous == 2) // FULL
        #expect(diag.secureDelete == 1) // ON
        #expect(diag.hmacKeyLength == 32)
        #expect(diag.deviceRowCount == 2)

        // Second incremental debounced write (no flush!): update tok1 with uppercase token + flipped sandbox.
        let t2 = baseDate.addingTimeInterval(10)
        _ = store.register(
            pubkeyHex: pk1,
            device: Self.makeDevice(token: tok1.uppercased(), platform: "ios", bundleID: "chat.bitchat.dev", sandbox: true, silentOnly: true, updatedAt: t2),
            now: t2
        )
        try await Self.waitUntil { store.diskWriteCount >= 2 }
        #expect(!FileManager.default.fileExists(atPath: jsonConfigURL.path))

        // Reload without calling flush() on `store`: SQLite WAL durability preserves the incremental update.
        let reloaded = RegistrationStore(persistenceURL: jsonConfigURL, now: { t2 })
        #expect(reloaded.pubkeyCount == 2)
        let pk1Devices = reloaded.devices(forPubkeyHex: pk1, now: t2)
        #expect(pk1Devices.count == 1)
        #expect(pk1Devices[0].token == tok1.uppercased())
        #expect(pk1Devices[0].bundleID == "chat.bitchat.dev")
        #expect(pk1Devices[0].sandbox == true)
        #expect(pk1Devices[0].silentOnly == true)
        #expect(pk1Devices[0].updatedAt == t2)

        let pk2Devices = reloaded.devices(forPubkeyHex: pk2, now: t2)
        #expect(pk2Devices.count == 1)
        #expect(pk2Devices[0].platform == "macos")
        #expect(pk2Devices[0].bundleID == nil)
        #expect(pk2Devices[0].sandbox == true)
        #expect(pk2Devices[0].silentOnly == true)
    }

    @Test("SQLite enforces 0600 permissions on .sqlite, -wal, -shm and 0700 on created directory")
    func sqliteEnforcesStrictPOSIXPermissions() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-perms-\(UUID().uuidString)", isDirectory: true)
        let nestedDir = tempDir.appendingPathComponent("secure-data", isDirectory: true)
        let dbURL = nestedDir.appendingPathComponent("registrations.sqlite")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = RegistrationStore(
            persistenceURL: dbURL,
            persistDebounceInterval: 0.02,
            now: { baseDate }
        )

        let pk = String(repeating: "3c", count: 32)
        let tok = String(repeating: "cc", count: 32)
        _ = store.register(pubkeyHex: pk, device: Self.makeDevice(token: tok, updatedAt: baseDate), now: baseDate)
        try await Self.waitUntil { store.diskWriteCount >= 1 }

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: nestedDir.path)
        let dirPerms = try #require((dirAttrs[.posixPermissions] as? NSNumber)?.intValue)
        #expect((dirPerms & 0o777) == 0o700)

        let dbAttrs = try FileManager.default.attributesOfItem(atPath: dbURL.path)
        let dbPerms = try #require((dbAttrs[.posixPermissions] as? NSNumber)?.intValue)
        #expect((dbPerms & 0o777) == 0o600)

        for suffix in ["-wal", "-shm"] {
            let sidecarPath = dbURL.path + suffix
            if FileManager.default.fileExists(atPath: sidecarPath) {
                let attrs = try FileManager.default.attributesOfItem(atPath: sidecarPath)
                let perms = try #require((attrs[.posixPermissions] as? NSNumber)?.intValue)
                #expect((perms & 0o777) == 0o600)
            }
        }

        store.flush()
        let postFlushAttrs = try FileManager.default.attributesOfItem(atPath: dbURL.path)
        let postFlushPerms = try #require((postFlushAttrs[.posixPermissions] as? NSNumber)?.intValue)
        #expect((postFlushPerms & 0o777) == 0o600)
    }

    @Test("seenEventIDs are HMAC-SHA256 salted on disk and survive restart using persisted seen_event_hmac_key")
    func seenEventIDsAreHMACSaltedOnDiskAndSurviveRestart() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = ClockBox(baseDate)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-hmac-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        let dbURL = RegistrationStore.databaseURL(for: persistURL)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let globalEventID = "e0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcde"
        let deliveryEventID = "f9876543210fedcba9876543210fedcba9876543210fedcba9876543210fedcb"
        let tokenA = String(repeating: "a4", count: 32)
        let tokenB = String(repeating: "b5", count: 32)

        let store = RegistrationStore(
            persistenceURL: persistURL,
            seenEventTTL: 3600,
            persistDebounceInterval: 0.02,
            now: { clock.value }
        )
        #expect(store.markEventSeenIfNew(globalEventID, now: baseDate))
        store.markDelivered(eventID: deliveryEventID, deviceToken: tokenA, now: baseDate)

        // Check both before flush (active WAL) and after flush (checkpointed DB):
        // raw plaintext kind-1059 event IDs must NEVER appear anywhere on disk!
        try await Self.waitUntil { store.diskWriteCount >= 1 }
        let bytesWithActiveWAL = try Self.combinedDiskBytes(for: dbURL)
        #expect(bytesWithActiveWAL.range(of: Data(globalEventID.utf8)) == nil)
        #expect(bytesWithActiveWAL.range(of: Data(deliveryEventID.utf8)) == nil)
        #expect(bytesWithActiveWAL.range(of: Data(tokenA.utf8)) == nil)

        store.flush()
        let bytesAfterFlush = try Self.combinedDiskBytes(for: dbURL)
        #expect(bytesAfterFlush.range(of: Data(globalEventID.utf8)) == nil)
        #expect(bytesAfterFlush.range(of: Data(deliveryEventID.utf8)) == nil)
        #expect(bytesAfterFlush.range(of: Data(tokenA.utf8)) == nil)

        let diag = try #require(store.sqliteDiagnosticsForTesting())
        #expect(diag.hmacKeyLength == 32)
        #expect(diag.seenEventRowCount == 2)

        // Restarting from disk loads `seen_event_hmac_key` and deduplicates seamlessly!
        let reloaded = RegistrationStore(
            persistenceURL: persistURL,
            seenEventTTL: 3600,
            persistDebounceInterval: 0.02,
            now: { clock.value }
        )
        #expect(!reloaded.markEventSeenIfNew(globalEventID, now: baseDate))
        #expect(reloaded.hasSeenEvent(globalEventID, now: baseDate))
        #expect(reloaded.hasDelivered(eventID: deliveryEventID, deviceToken: tokenA, now: baseDate))
        #expect(!reloaded.hasDelivered(eventID: deliveryEventID, deviceToken: tokenB, now: baseDate))
        #expect(reloaded.hasSeenEvent(deliveryEventID, now: baseDate))
        #expect(!reloaded.tryBeginDelivery(eventID: deliveryEventID, deviceToken: tokenA, now: baseDate))
        #expect(reloaded.tryBeginDelivery(eventID: deliveryEventID, deviceToken: tokenB, now: baseDate))
        reloaded.clearInFlight(eventID: deliveryEventID, deviceToken: tokenB)

        // After seenEventTTL elapses, reloading prunes expired rows from SQLite and accepts again.
        let afterTTL = baseDate.addingTimeInterval(3660)
        clock.value = afterTTL
        let afterExpiry = RegistrationStore(
            persistenceURL: persistURL,
            seenEventTTL: 3600,
            persistDebounceInterval: 0.02,
            now: { clock.value }
        )
        afterExpiry.flush()
        let diagAfterExpiry = try #require(afterExpiry.sqliteDiagnosticsForTesting())
        #expect(diagAfterExpiry.seenEventRowCount == 0)
        #expect(afterExpiry.markEventSeenIfNew(globalEventID, now: afterTTL))

        // Verify per-database HMAC keys are independent: a second DB generates a different key.
        let dbURL2 = tempDir.appendingPathComponent("second.sqlite")
        let store2 = RegistrationStore(persistenceURL: dbURL2, now: { baseDate })
        _ = store2.markEventSeenIfNew(globalEventID, now: baseDate)
        store2.flush()
        let backing1 = try SQLiteRegistrationBacking(databaseURL: dbURL)
        let backing2 = try SQLiteRegistrationBacking(databaseURL: dbURL2)
        #expect(backing1.hmacKeyData.count == 32)
        #expect(backing2.hmacKeyData.count == 32)
        #expect(backing1.hmacKeyData != backing2.hmacKeyData)
    }

    @Test("Unregister scrubs removed pubkey and token from both .sqlite and -wal raw bytes")
    func unregisterScrubsDeletedPubkeyAndTokenFromSQLiteAndWALBytes() throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-scrub-\(UUID().uuidString)", isDirectory: true)
        let dbURL = tempDir.appendingPathComponent("registrations.sqlite")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = RegistrationStore(persistenceURL: dbURL, now: { baseDate })
        let targetPubkey = "9f8e7d6c5b4a39281706f5e4d3c2b1a09f8e7d6c5b4a39281706f5e4d3c2b1a0"
        let targetToken = "deadbeefcafebabe0123456789abcdefdeadbeefcafebabe0123456789abcdef"

        for i in 0..<20 {
            let pk = String(format: "%064x", i + 1)
            let tok = String(format: "c%063x", i + 1)
            _ = store.register(pubkeyHex: pk, device: Self.makeDevice(token: tok, updatedAt: baseDate), now: baseDate)
        }
        _ = store.register(pubkeyHex: targetPubkey, device: Self.makeDevice(token: targetToken, updatedAt: baseDate), now: baseDate)
        store.flush()
        #expect(store.pubkeyCount == 21)

        // Confirm target was written before unregister, then panic-wipe/unregister and flush.
        let beforeBytes = try Self.combinedDiskBytes(for: dbURL)
        #expect(beforeBytes.range(of: Data(targetPubkey.utf8)) != nil)
        #expect(beforeBytes.range(of: Data(targetToken.utf8)) != nil)

        let tWipe = baseDate.addingTimeInterval(5)
        #expect(store.unregister(pubkeyHex: targetPubkey, token: targetToken, now: tWipe))
        store.flush()

        let afterBytes = try Self.combinedDiskBytes(for: dbURL)
        #expect(afterBytes.range(of: Data(targetPubkey.utf8)) == nil)
        #expect(afterBytes.range(of: Data(targetToken.utf8)) == nil)

        let reloaded = RegistrationStore(persistenceURL: dbURL, now: { tWipe })
        #expect(reloaded.pubkeyCount == 20)
        #expect(reloaded.devices(forPubkeyHex: targetPubkey, now: tWipe).isEmpty)
        let tombKey = RegistrationStore.tombstoneKey(pubkeyHex: targetPubkey, token: targetToken)
        #expect(reloaded.snapshot(now: tWipe).tombstones[tombKey] == tWipe)
        #expect(reloaded.sqliteTombstoneVerifiedForTesting(pairKey: tombKey) == true)
    }

    @Test("Startup imports legacy registrations.json + .wal into SQLite and removes legacy files")
    func legacyJSONAndWALMigrateOnceIntoSQLiteAndCleanUpPlaintextFiles() throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-migrate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let legacyJSONURL = tempDir.appendingPathComponent("registrations.json")
        let legacyWALURL = tempDir.appendingPathComponent("registrations.json.wal")
        let dbURL = RegistrationStore.databaseURL(for: legacyJSONURL)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pkBase = String(repeating: "a1", count: 32)
        let tokBase = String(repeating: "11", count: 32)
        let pkWAL = String(repeating: "b2", count: 32)
        let tokWAL = String(repeating: "22", count: 32)
        let pkVerifiedTomb = String(repeating: "c3", count: 32)
        let tokVerifiedTomb = String(repeating: "33", count: 32)
        let pkUnmatchedTomb = String(repeating: "d4", count: 32)
        let tokUnmatchedTomb = String(repeating: "44", count: 32)
        let nonHexPubkey = "+1" + String(repeating: "e", count: 62)
        let legacyEventID = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let walEventID = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"

        // Write legacy JSON payload including verified tombstones, unmatchedTombstones, legacy plaintext keys, and a bogus pubkey.
        struct LegacyDiskPayload: Encodable {
            let devicesByPubkey: [String: [DeviceRegistration]]
            let tombstones: [String: Date]
            let seenEventIDs: [String: Date]
            let unmatchedTombstones: [String: Date]
        }

        let unmatchedKey = RegistrationStore.tombstoneKey(pubkeyHex: pkUnmatchedTomb, token: tokUnmatchedTomb)
        let verifiedKey = RegistrationStore.tombstoneKey(pubkeyHex: pkVerifiedTomb, token: tokVerifiedTomb)
        let legacyPayload = LegacyDiskPayload(
            devicesByPubkey: [
                pkBase: [Self.makeDevice(token: tokBase, updatedAt: baseDate)],
                nonHexPubkey: [Self.makeDevice(token: tokBase, updatedAt: baseDate)]
            ],
            tombstones: [
                "\(pkVerifiedTomb):\(tokVerifiedTomb)": baseDate
            ],
            seenEventIDs: [
                "\(legacyEventID):\(tokBase)": baseDate
            ],
            unmatchedTombstones: [
                unmatchedKey: baseDate
            ]
        )
        try JSONEncoder().encode(legacyPayload).write(to: legacyJSONURL)

        // Write legacy WAL containing one new device, one seen event, and one corrupt trailing crash fragment.
        let walDeviceJSON = try #require(
            String(
                bytes: JSONEncoder().encode(Self.makeDevice(token: tokWAL, updatedAt: baseDate.addingTimeInterval(5))),
                encoding: .utf8
            )
        )
        let walSeenTS = baseDate.addingTimeInterval(5).timeIntervalSinceReferenceDate
        let walContent = """
        {"upsertDevice":{"pubkey":"\(pkWAL)","device":\(walDeviceJSON)}}
        {"seenEvent":{"key":"\(walEventID)","seenAt":\(walSeenTS)}}
        {"upsertDevice":{"pubkey":"corrupt-partial
        """
        try Data(walContent.utf8).write(to: legacyWALURL)

        // Startup imports the legacy files into SQLite and removes them.
        let migrated = RegistrationStore(persistenceURL: legacyJSONURL, now: { baseDate.addingTimeInterval(10) })
        #expect(FileManager.default.fileExists(atPath: dbURL.path))
        #expect(!FileManager.default.fileExists(atPath: legacyJSONURL.path))
        #expect(!FileManager.default.fileExists(atPath: legacyWALURL.path))

        #expect(migrated.pubkeyCount == 2)
        #expect(migrated.devices(forPubkeyHex: pkBase).count == 1)
        #expect(migrated.devices(forPubkeyHex: pkWAL).count == 1)
        #expect(migrated.devices(forPubkeyHex: nonHexPubkey).isEmpty)
        #expect(migrated.hasDelivered(eventID: legacyEventID, deviceToken: tokBase, now: baseDate.addingTimeInterval(10)))
        #expect(migrated.hasSeenEvent(walEventID, now: baseDate.addingTimeInterval(10)))
        #expect(migrated.sqliteTombstoneVerifiedForTesting(pairKey: verifiedKey) == true)
        #expect(migrated.sqliteTombstoneVerifiedForTesting(pairKey: unmatchedKey) == false)

        let diag = try #require(migrated.sqliteDiagnosticsForTesting())
        #expect(diag.migratedLegacyV1 == true)
        #expect(diag.deviceRowCount == 2)
        #expect(diag.tombstoneRowCount == 2)
        #expect(diag.verifiedTombstoneRowCount == 1)
        #expect(diag.seenEventRowCount == 2)

        // Confirm zero plaintext legacy event IDs or removed tokens exist on disk after migration.
        let dbBytes = try Self.combinedDiskBytes(for: dbURL)
        #expect(dbBytes.range(of: Data(legacyEventID.utf8)) == nil)
        #expect(dbBytes.range(of: Data(walEventID.utf8)) == nil)
        #expect(dbBytes.range(of: Data(pkVerifiedTomb.utf8)) == nil)
        #expect(dbBytes.range(of: Data(tokVerifiedTomb.utf8)) == nil)
        #expect(dbBytes.range(of: Data(nonHexPubkey.utf8)) == nil)

        // The next start reads the same state back from SQLite.
        let restarted = RegistrationStore(persistenceURL: legacyJSONURL, now: { baseDate.addingTimeInterval(25) })
        #expect(restarted.pubkeyCount == 2)
        #expect(restarted.hasDelivered(eventID: legacyEventID, deviceToken: tokBase, now: baseDate.addingTimeInterval(25)))
        #expect(restarted.hasSeenEvent(walEventID, now: baseDate.addingTimeInterval(25)))
    }

    @Test("Legacy files written during a rollback merge into SQLite, and the newest change wins")
    func legacyFilesFromRollbackMergeByLastWrite() throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-rollback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        let dbURL = RegistrationStore.databaseURL(for: persistURL)
        let legacyWALURL = tempDir.appendingPathComponent("registrations.json.wal")

        let kept = (pubkey: String(repeating: "a1", count: 32), token: String(repeating: "11", count: 32))
        let removedInRollback = (pubkey: String(repeating: "b2", count: 32), token: String(repeating: "22", count: 32))
        let removedInWAL = (pubkey: String(repeating: "c3", count: 32), token: String(repeating: "33", count: 32))
        let removedInSQLite = (pubkey: String(repeating: "d4", count: 32), token: String(repeating: "44", count: 32))
        let addedInRollback = (pubkey: String(repeating: "e5", count: 32), token: String(repeating: "55", count: 32))
        let tombstoneKey = { (pair: (pubkey: String, token: String)) in
            RegistrationStore.tombstoneKey(pubkeyHex: pair.pubkey, token: pair.token)
        }

        // This volume started on SQLite, so no import marker exists.
        let original = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        for pair in [kept, removedInRollback, removedInWAL, removedInSQLite] {
            #expect(original.register(pubkeyHex: pair.pubkey, device: Self.makeDevice(token: pair.token, updatedAt: baseDate), now: baseDate))
        }
        let sqliteUnregister = baseDate.addingTimeInterval(5)
        #expect(original.unregister(pubkeyHex: removedInSQLite.pubkey, token: removedInSQLite.token, now: sqliteUnregister))
        original.flush()

        // The rollback build knows only its own files: one new device, two unregisters, and an
        // old copy of a device that SQLite removed later.
        let rollback = baseDate.addingTimeInterval(10)
        try JSONEncoder().encode(RegistrationSnapshot(
            devicesByPubkey: [
                addedInRollback.pubkey: [Self.makeDevice(token: addedInRollback.token, updatedAt: rollback)],
                removedInSQLite.pubkey: [Self.makeDevice(token: removedInSQLite.token, updatedAt: baseDate)]
            ],
            tombstones: [tombstoneKey(removedInRollback): rollback]
        )).write(to: persistURL)
        let walLine = """
        {"tombstone":{"pairKey":"\(tombstoneKey(removedInWAL))","deletedAt":\(rollback.timeIntervalSinceReferenceDate)}}

        """
        try Data(walLine.utf8).write(to: legacyWALURL)

        let restart = baseDate.addingTimeInterval(20)
        for _ in 0..<2 {
            // The second pass reads SQLite only and proves that the merge was committed.
            let upgraded = RegistrationStore(persistenceURL: persistURL, now: { restart })
            #expect(upgraded.devices(forPubkeyHex: kept.pubkey, now: restart).count == 1)
            #expect(upgraded.devices(forPubkeyHex: addedInRollback.pubkey, now: restart).count == 1)
            #expect(upgraded.devices(forPubkeyHex: removedInRollback.pubkey, now: restart).isEmpty)
            #expect(upgraded.devices(forPubkeyHex: removedInWAL.pubkey, now: restart).isEmpty)
            #expect(upgraded.devices(forPubkeyHex: removedInSQLite.pubkey, now: restart).isEmpty)
            #expect(upgraded.snapshot(now: restart).tombstones[tombstoneKey(removedInSQLite)] == sqliteUnregister)
            #expect(!FileManager.default.fileExists(atPath: persistURL.path))
            #expect(!FileManager.default.fileExists(atPath: legacyWALURL.path))
        }
        let bytes = try Self.combinedDiskBytes(for: dbURL)
        #expect(bytes.range(of: Data(removedInRollback.token.utf8)) == nil)
    }

    @Test("Legacy files that cannot be read stay on disk and are imported by a later start")
    func unreadableLegacyFilesAreKeptForTheNextStart() throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-unreadable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        let dbURL = RegistrationStore.databaseURL(for: persistURL)
        let legacyWALURL = tempDir.appendingPathComponent("registrations.json.wal")
        let fm = FileManager.default
        let fromJSON = (pubkey: String(repeating: "a1", count: 32), token: String(repeating: "11", count: 32))
        let fromWAL = (pubkey: String(repeating: "b2", count: 32), token: String(repeating: "22", count: 32))
        let json = try JSONEncoder().encode(RegistrationSnapshot(
            devicesByPubkey: [fromJSON.pubkey: [Self.makeDevice(token: fromJSON.token, updatedAt: baseDate)]]
        ))
        let walDevice = try #require(String(
            bytes: JSONEncoder().encode(Self.makeDevice(token: fromWAL.token, updatedAt: baseDate)),
            encoding: .utf8
        ))
        let wal = Data("{\"upsertDevice\":{\"pubkey\":\"\(fromWAL.pubkey)\",\"device\":\(walDevice)}}\n".utf8)

        // A directory at the WAL path exists but cannot be read as a file.
        try json.write(to: persistURL)
        try fm.createDirectory(at: legacyWALURL, withIntermediateDirectories: false)
        let withoutWAL = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        #expect(withoutWAL.pubkeyCount == 1)
        #expect(fm.fileExists(atPath: persistURL.path))
        #expect(fm.fileExists(atPath: legacyWALURL.path))
        withoutWAL.flush()

        // Now the WAL is readable, but the JSON is not.
        try fm.removeItem(at: legacyWALURL)
        try wal.write(to: legacyWALURL)
        try Data("{\"devicesByPubkey\":".utf8).write(to: persistURL)
        let withoutJSON = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        #expect(withoutJSON.pubkeyCount == 2)
        #expect(fm.fileExists(atPath: persistURL.path))
        #expect(fm.fileExists(atPath: legacyWALURL.path))
        withoutJSON.flush()

        // Both are readable: the import completes and deletes them.
        try json.write(to: persistURL)
        let complete = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        #expect(complete.pubkeyCount == 2)
        #expect(!fm.fileExists(atPath: persistURL.path))
        #expect(!fm.fileExists(atPath: legacyWALURL.path))
    }

    @Test("At the tombstone cap, a newer unregister from the legacy files replaces the oldest one")
    func newerLegacyTombstoneIsKeptAtTheCap() throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-tombstone-cap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        let older = (pubkey: String(repeating: "a1", count: 32), token: String(repeating: "11", count: 32))
        let newer = (pubkey: String(repeating: "b2", count: 32), token: String(repeating: "22", count: 32))
        let olderKey = RegistrationStore.tombstoneKey(pubkeyHex: older.pubkey, token: older.token)
        let newerKey = RegistrationStore.tombstoneKey(pubkeyHex: newer.pubkey, token: newer.token)

        let original = RegistrationStore(persistenceURL: persistURL, maxTombstones: 1, now: { baseDate })
        #expect(original.register(pubkeyHex: older.pubkey, device: Self.makeDevice(token: older.token, updatedAt: baseDate), now: baseDate))
        #expect(original.unregister(pubkeyHex: older.pubkey, token: older.token, now: baseDate.addingTimeInterval(1)))
        original.flush()

        // SQLite never saw this device: it registered and unregistered during the rollback.
        let deletedAt = baseDate.addingTimeInterval(10)
        try JSONEncoder().encode(RegistrationSnapshot(tombstones: [newerKey: deletedAt])).write(to: persistURL)

        let restart = baseDate.addingTimeInterval(20)
        let upgraded = RegistrationStore(persistenceURL: persistURL, maxTombstones: 1, now: { restart })
        #expect(upgraded.snapshot(now: restart).tombstones == [newerKey: deletedAt])
        #expect(upgraded.sqliteTombstoneVerifiedForTesting(pairKey: newerKey) == true)
        #expect(upgraded.sqliteTombstoneVerifiedForTesting(pairKey: olderKey) == nil)

        // A peer with the old registration must not bring the device back.
        _ = upgraded.merge(snapshot: RegistrationSnapshot(
            devicesByPubkey: [newer.pubkey: [Self.makeDevice(token: newer.token, updatedAt: baseDate.addingTimeInterval(5))]]
        ), now: restart)
        #expect(upgraded.devices(forPubkeyHex: newer.pubkey, now: restart).isEmpty)
    }

    @Test("Failed SQLite write keeps all dirty devices, tombstones, and seen events pending for retry")
    func failedSQLiteWriteKeepsDirtyStatePendingForRetry() throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let blocker = tempDir.appendingPathComponent("blocked-dir")
        try Data("not-a-directory".utf8).write(to: blocker)
        let persistURL = blocker.appendingPathComponent("registrations.json")
        let dbURL = RegistrationStore.databaseURL(for: persistURL)

        let pk1 = String(repeating: "4d", count: 32)
        let tok1 = String(repeating: "d4", count: 32)
        let pk2 = String(repeating: "5e", count: 32)
        let tok2 = String(repeating: "e5", count: 32)
        let evtID = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"

        let store = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        #expect(store.register(pubkeyHex: pk1, device: Self.makeDevice(token: tok1, updatedAt: baseDate), now: baseDate))
        #expect(store.register(pubkeyHex: pk2, device: Self.makeDevice(token: tok2, updatedAt: baseDate), now: baseDate))
        #expect(store.unregister(pubkeyHex: pk2, token: tok2, now: baseDate.addingTimeInterval(1)))
        store.markDelivered(eventID: evtID, deviceToken: tok1, now: baseDate.addingTimeInterval(1))

        // First flush fails cleanly because `blocker` is a file, not a directory.
        store.flush()
        #expect(store.diskWriteCount == 0)
        #expect(!FileManager.default.fileExists(atPath: dbURL.path))

        // Remove blocker and retry flush: full dirty state commits cleanly in one transaction.
        try FileManager.default.removeItem(at: blocker)
        store.flush()
        #expect(store.diskWriteCount == 1)
        #expect(FileManager.default.fileExists(atPath: dbURL.path))

        let reloaded = RegistrationStore(persistenceURL: persistURL, now: { baseDate.addingTimeInterval(2) })
        #expect(reloaded.pubkeyCount == 1)
        #expect(reloaded.devices(forPubkeyHex: pk1).count == 1)
        #expect(reloaded.devices(forPubkeyHex: pk2).isEmpty)
        let tombKey2 = RegistrationStore.tombstoneKey(pubkeyHex: pk2, token: tok2)
        #expect(reloaded.snapshot(now: baseDate.addingTimeInterval(2)).tombstones[tombKey2] == baseDate.addingTimeInterval(1))
        #expect(reloaded.sqliteTombstoneVerifiedForTesting(pairKey: tombKey2) == true)
        #expect(reloaded.hasDelivered(eventID: evtID, deviceToken: tok1, now: baseDate.addingTimeInterval(2)))
    }
}
