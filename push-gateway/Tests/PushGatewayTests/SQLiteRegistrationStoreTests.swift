//
// SQLiteRegistrationStoreTests.swift
// PushGatewayTests
//
// Focused SQLite persistence, ACID durability, POSIX permission, HMAC-SHA256
// seen-event privacy, secure-delete scrubbing, and legacy JSON+WAL migration tests.
//
// This is free and unencumbered software released into the public domain.
//

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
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

    @Test("Automatic one-time migration imports legacy registrations.json + .wal into SQLite and removes legacy files")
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

        // Startup runs one-time ACID migration into SQLite and removes legacy files.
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

        // Confirm migration is strictly ONE-TIME: dropping a decoy legacy JSON later must NOT re-import.
        let decoyPubkey = String(repeating: "99", count: 32)
        let decoySnap = RegistrationSnapshot(
            devicesByPubkey: [decoyPubkey: [Self.makeDevice(token: String(repeating: "88", count: 32), updatedAt: baseDate.addingTimeInterval(20))]]
        )
        try JSONEncoder().encode(decoySnap).write(to: legacyJSONURL)

        let restarted = RegistrationStore(persistenceURL: legacyJSONURL, now: { baseDate.addingTimeInterval(25) })
        #expect(restarted.pubkeyCount == 2)
        #expect(restarted.devices(forPubkeyHex: decoyPubkey).isEmpty)
        #expect(restarted.hasDelivered(eventID: legacyEventID, deviceToken: tokBase, now: baseDate.addingTimeInterval(25)))
        #expect(restarted.hasSeenEvent(walEventID, now: baseDate.addingTimeInterval(25)))
    }

    @Test("A damaged database is replaced, so registrations are stored again")
    func damagedDatabaseIsReplaced() throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-damaged-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        let dbURL = RegistrationStore.databaseURL(for: persistURL)
        let garbage = Data(repeating: 0x5A, count: 8192)
        let first = (pubkey: String(repeating: "a1", count: 32), token: String(repeating: "11", count: 32))
        let second = (pubkey: String(repeating: "b2", count: 32), token: String(repeating: "22", count: 32))

        // Damaged before startup.
        try garbage.write(to: dbURL)
        let store = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        #expect(store.loadFailure == nil)
        #expect(store.register(pubkeyHex: first.pubkey, device: Self.makeDevice(token: first.token, updatedAt: baseDate), now: baseDate))
        store.flush()
        #expect(store.isStorageHealthy)
        #expect(RegistrationStore(persistenceURL: persistURL, now: { baseDate }).pubkeyCount == 1)

        // Damaged between startup and the first write: memory is written to a new file at once.
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
        }
        let running = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        for pair in [first, second] {
            #expect(running.register(pubkeyHex: pair.pubkey, device: Self.makeDevice(token: pair.token, updatedAt: baseDate), now: baseDate))
        }
        try garbage.write(to: dbURL)
        running.flush()
        #expect(running.isStorageHealthy)
        #expect(RegistrationStore(persistenceURL: persistURL, now: { baseDate }).pubkeyCount == 2)
    }

    @Test("A database that a newer build wrote is reported and left unchanged")
    func newerDatabaseIsLeftUnchanged() throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-newer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        let dbURL = RegistrationStore.databaseURL(for: persistURL)
        let pubkey = String(repeating: "a1", count: 32)
        let device = Self.makeDevice(token: String(repeating: "11", count: 32), updatedAt: baseDate)
        do {
            let store = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
            #expect(store.register(pubkeyHex: pubkey, device: device, now: baseDate))
            store.flush()
        }
        // `user_version` is the big-endian integer at byte 60 of the SQLite header.
        var bytes = try Data(contentsOf: dbURL)
        #expect(Array(bytes[60..<64]) == [0, 0, 0, 1])
        bytes[63] = 2
        try bytes.write(to: dbURL)

        let older = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        #expect(older.loadFailure?.contains("newerSchema") == true)
        #expect(older.register(pubkeyHex: String(repeating: "b2", count: 32), device: device, now: baseDate))
        older.flush()
        #expect(older.diskWriteCount == 0)
        #expect(try Data(contentsOf: dbURL) == bytes)
    }

    @Test("A failed write is reported by /health and retried without a new change")
    func failedWriteIsReportedAndRetried() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-health-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let blocker = tempDir.appendingPathComponent("blocked-dir")
        try Data("not-a-directory".utf8).write(to: blocker)
        let persistURL = blocker.appendingPathComponent("registrations.json")

        let store = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        let apns = try APNSClient(config: APNSConfiguration(
            keyID: "KEY1234567",
            teamID: "TEAM123456",
            defaultBundleID: "chat.bitchat",
            privateKeyPEM: P256.Signing.PrivateKey().pemRepresentation
        ))
        let router = PushGatewayRouter(store: store, apns: apns)
        let storageOK: () async throws -> Bool? = {
            let response = await router.handle(
                HTTPRequest(method: "GET", path: "/health", headers: [:], body: Data(), remoteAddress: "198.51.100.10"),
                now: baseDate
            )
            #expect(response.statusCode == 200)
            let json = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
            return json["storage_ok"] as? Bool
        }

        #expect(try await storageOK() == true)
        #expect(store.register(
            pubkeyHex: String(repeating: "a1", count: 32),
            device: Self.makeDevice(token: String(repeating: "11", count: 32), updatedAt: baseDate),
            now: baseDate
        ))
        store.flush()
        #expect(try await storageOK() == false)
        #expect(store.hasScheduledWriteForTesting)

        try FileManager.default.removeItem(at: blocker)
        try await Self.waitUntil(timeout: 30) { store.isStorageHealthy }
        #expect(store.diskWriteCount == 1)
        #expect(try await storageOK() == true)
        #expect(RegistrationStore(persistenceURL: persistURL, now: { baseDate }).pubkeyCount == 1)
    }

    @Test("A database that appears after startup is not overwritten")
    func databaseThatAppearsAfterStartupIsKept() throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-late-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        let otherURL = tempDir.appendingPathComponent("other.json")
        let stored = (pubkey: String(repeating: "a1", count: 32), token: String(repeating: "11", count: 32))
        let late = (pubkey: String(repeating: "b2", count: 32), token: String(repeating: "22", count: 32))
        do {
            let other = RegistrationStore(persistenceURL: otherURL, now: { baseDate })
            #expect(other.register(pubkeyHex: stored.pubkey, device: Self.makeDevice(token: stored.token, updatedAt: baseDate), now: baseDate))
            other.flush()
        }

        let running = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        try FileManager.default.copyItem(
            at: RegistrationStore.databaseURL(for: otherURL),
            to: RegistrationStore.databaseURL(for: persistURL)
        )
        #expect(running.register(pubkeyHex: late.pubkey, device: Self.makeDevice(token: late.token, updatedAt: baseDate), now: baseDate))
        // The first write is a small change and the second a full rewrite; neither may land.
        running.flush()
        running.flush()
        #expect(!running.isStorageHealthy)
        #expect(running.diskWriteCount == 0)

        let restarted = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        #expect(restarted.devices(forPubkeyHex: stored.pubkey, now: baseDate).count == 1)
        #expect(restarted.isStorageHealthy)
    }

    @Test("Startup reports a data folder that cannot be searched")
    func unsearchableDataFolderIsReported() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-loop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        // A link to itself fails for every user; missing permissions would not stop root in CI.
        let loop = tempDir.appendingPathComponent("loop")
        try FileManager.default.createSymbolicLink(atPath: loop.path, withDestinationPath: loop.path)
        let store = RegistrationStore(persistenceURL: loop.appendingPathComponent("registrations.json"))
        #expect(store.loadFailure != nil)
    }

    @Test("A failed legacy import is reported and retried without a new change")
    func failedLegacyImportIsReportedAndRetried() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sqlite-import-health-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        let pubkey = String(repeating: "a1", count: 32)
        try JSONEncoder().encode(RegistrationSnapshot(
            devicesByPubkey: [pubkey: [Self.makeDevice(token: String(repeating: "11", count: 32), updatedAt: baseDate)]]
        )).write(to: persistURL)
        // SQLite cannot open its WAL while a folder has that name.
        let blocker = URL(fileURLWithPath: RegistrationStore.databaseURL(for: persistURL).path + "-wal")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)

        let store = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        #expect(store.pubkeyCount == 1)
        #expect(!store.isStorageHealthy)
        #expect(store.hasScheduledWriteForTesting)
        #expect(FileManager.default.fileExists(atPath: persistURL.path))

        try FileManager.default.removeItem(at: blocker)
        try await Self.waitUntil(timeout: 30) { store.isStorageHealthy }
        #expect(!FileManager.default.fileExists(atPath: persistURL.path))
        #expect(RegistrationStore(persistenceURL: persistURL, now: { baseDate }).pubkeyCount == 1)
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
