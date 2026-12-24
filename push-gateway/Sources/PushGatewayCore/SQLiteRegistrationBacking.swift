//
// SQLiteRegistrationBacking.swift
// PushGatewayCore
//
// Zero-dependency SQLite (libsqlite3) WAL persistence backing for RegistrationStore.
// Provides ACID incremental row mutations, strict 0600 file permissions, secure_delete
// scrubbing for panic-wipe / unregister hygiene, and per-database HMAC-SHA256 salting
// of persisted seenEventIDs so raw kind-1059 Nostr event IDs never touch disk.
//
// This is free and unencumbered software released into the public domain.
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(SQLite3)
import SQLite3
#elseif canImport(CSQLite3)
import CSQLite3
#endif
import Foundation

internal struct SQLitePendingMutations: Sendable {
    enum RowMutation<Value: Sendable>: Sendable {
        case upsert(Value)
        case delete
    }

    struct DeviceKey: Hashable, Sendable {
        let pubkey: String
        let tokenKey: String
    }

    struct TombstoneRow: Sendable {
        let deletedAt: Date
        let verified: Bool
    }

    struct SeenEventRow: Sendable {
        let baseEventHash: String
        let seenAt: Date
    }

    var deviceChanges: [DeviceKey: RowMutation<DeviceRegistration>] = [:]
    var tombstoneChanges: [String: RowMutation<TombstoneRow>] = [:]
    var seenEventChanges: [String: RowMutation<SeenEventRow>] = [:]

    var isEmpty: Bool {
        deviceChanges.isEmpty && tombstoneChanges.isEmpty && seenEventChanges.isEmpty
    }

    var hasDeviceDeletion: Bool {
        deviceChanges.values.contains { change in
            if case .delete = change { return true }
            return false
        }
    }

    mutating func upsertDevice(pubkey: String, device: DeviceRegistration) {
        let key = DeviceKey(pubkey: pubkey, tokenKey: device.token.lowercased())
        deviceChanges[key] = .upsert(device)
    }

    mutating func deleteDevice(pubkey: String, token: String) {
        let key = DeviceKey(pubkey: pubkey, tokenKey: token.lowercased())
        deviceChanges[key] = .delete
    }

    mutating func upsertTombstone(pairKey: String, deletedAt: Date, verified: Bool) {
        tombstoneChanges[pairKey] = .upsert(TombstoneRow(deletedAt: deletedAt, verified: verified))
    }

    mutating func deleteTombstone(pairKey: String) {
        tombstoneChanges[pairKey] = .delete
    }

    mutating func upsertSeenEvent(eventHash: String, baseEventHash: String, seenAt: Date) {
        seenEventChanges[eventHash] = .upsert(SeenEventRow(baseEventHash: baseEventHash, seenAt: seenAt))
    }

    mutating func deleteSeenEvent(eventHash: String) {
        seenEventChanges[eventHash] = .delete
    }

    mutating func removeAll(keepingCapacity: Bool = true) {
        deviceChanges.removeAll(keepingCapacity: keepingCapacity)
        tombstoneChanges.removeAll(keepingCapacity: keepingCapacity)
        seenEventChanges.removeAll(keepingCapacity: keepingCapacity)
    }
}

internal struct SQLiteLoadedState: Sendable {
    let devicesByPubkey: [String: [DeviceRegistration]]
    let tombstones: [String: Date]
    let verifiedTombstones: Set<String>
    let seenEvents: [String: SQLitePendingMutations.SeenEventRow]
    let hmacKeyData: Data
    let migratedLegacyV1: Bool
}

internal struct SQLiteFullSnapshot: Sendable {
    let devices: [(pubkey: String, device: DeviceRegistration)]
    let tombstones: [(pairKey: String, deletedAt: Date, verified: Bool)]
    let seenEvents: [(eventHash: String, baseEventHash: String, seenAt: Date)]
    let markMigratedLegacyV1: Bool
}

internal struct SQLiteDiagnostics: Equatable, Sendable {
    let userVersion: Int32
    let journalMode: String
    let synchronous: Int32
    let secureDelete: Int32
    let hmacKeyLength: Int
    let migratedLegacyV1: Bool
    let deviceRowCount: Int
    let tombstoneRowCount: Int
    let verifiedTombstoneRowCount: Int
    let seenEventRowCount: Int
}

internal enum SQLiteBackingError: Error, CustomStringConvertible {
    case directoryFailed(String)
    case openFailed(code: Int32, message: String)
    case execFailed(code: Int32, sql: String, message: String)
    case prepareFailed(code: Int32, sql: String, message: String)
    case bindFailed(code: Int32, column: Int32)
    case stepFailed(code: Int32, sql: String, message: String)
    case newerSchema(version: Int32)
    case appearedAfterStartup

    /// `true` when SQLite found that the file is not a usable database. A retry cannot
    /// succeed then. `openFailed` is left out because its code can be an `errno`.
    var isDamagedDatabase: Bool {
        switch self {
        case .execFailed(let code, _, _), .prepareFailed(let code, _, _), .stepFailed(let code, _, _):
            let primaryCode = code & 0xFF
            return primaryCode == SQLITE_CORRUPT || primaryCode == SQLITE_NOTADB
        case .directoryFailed, .openFailed, .bindFailed, .newerSchema, .appearedAfterStartup:
            return false
        }
    }

    var description: String {
        switch self {
        case .directoryFailed(let msg):
            return "directoryFailed(\(msg))"
        case .openFailed(let code, let msg):
            return "openFailed(code=\(code), \(msg))"
        case .execFailed(let code, let sql, let msg):
            return "execFailed(code=\(code), sql=\(sql), \(msg))"
        case .prepareFailed(let code, let sql, let msg):
            return "prepareFailed(code=\(code), sql=\(sql), \(msg))"
        case .bindFailed(let code, let col):
            return "bindFailed(code=\(code), column=\(col))"
        case .stepFailed(let code, let sql, let msg):
            return "stepFailed(code=\(code), sql=\(sql), \(msg))"
        case .newerSchema(let version):
            return "newerSchema(version=\(version))"
        case .appearedAfterStartup:
            return "a database appeared after startup; restart to load it"
        }
    }
}

/// Owned by `RegistrationStore` (initialized during `load()`, then accessed exclusively
/// from `RegistrationStore.ioQueue` so all SQLite operations are strictly serialized).
internal final class SQLiteRegistrationBacking: @unchecked Sendable {
    internal static let schemaVersion: Int32 = 1
    internal static let metaSeenEventHMACKey = "seen_event_hmac_key"
    internal static let metaMigratedLegacyV1 = "migrated_legacy_v1"

    private static let sqliteTransient = unsafeBitCast(Int(-1), to: sqlite3_destructor_type.self)

    internal let databaseURL: URL
    private var db: OpaquePointer?
    internal private(set) var hmacKeyData: Data
    /// `false` when the database already existed with its tables.
    internal private(set) var createdSchema = false
    internal private(set) var hmacKey: SymmetricKey

    internal static func databaseURL(for persistenceURL: URL) -> URL {
        let ext = persistenceURL.pathExtension.lowercased()
        if ext == "sqlite" || ext == "sqlite3" || ext == "db" {
            return persistenceURL
        }
        if ext == "json" {
            return persistenceURL.deletingPathExtension().appendingPathExtension("sqlite")
        }
        return persistenceURL.appendingPathExtension("sqlite")
    }

    internal static func legacyJSONURL(for persistenceURL: URL) -> URL {
        let ext = persistenceURL.pathExtension.lowercased()
        if ext == "sqlite" || ext == "sqlite3" || ext == "db" {
            return persistenceURL.deletingPathExtension().appendingPathExtension("json")
        }
        return persistenceURL
    }

    internal static func legacyWALURL(for legacyJSONURL: URL) -> URL {
        legacyJSONURL.deletingLastPathComponent()
            .appendingPathComponent("\(legacyJSONURL.lastPathComponent).wal")
    }

    internal static func generateRandomHMACKeyData() -> Data {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { Data($0) }
    }

    internal static func hmacSeenKey(_ normalizedKey: String, using key: SymmetricKey) -> String {
        hmacSHA256Hex(key: key, message: "seen\0" + normalizedKey)
    }

    internal static func hmacBaseEventID(_ normalizedBaseEventID: String, using key: SymmetricKey) -> String {
        hmacSHA256Hex(key: key, message: "base\0" + normalizedBaseEventID)
    }

    private static func hmacSHA256Hex(key: SymmetricKey, message: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return mac.withUnsafeBytes { NIP98Verifier.lowercaseHex($0) }
    }

    internal init(databaseURL: URL, initialHMACKeyData: Data? = nil) throws {
        self.databaseURL = databaseURL
        let fallbackKey = initialHMACKeyData ?? Self.generateRandomHMACKeyData()
        self.hmacKeyData = fallbackKey
        self.hmacKey = SymmetricKey(data: fallbackKey)

        try Self.prepareDirectoryAndFile(at: databaseURL)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let openRC = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard openRC == SQLITE_OK, let openedDB = handle else {
            let msg = handle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "rc=\(openRC)"
            if let handle {
                sqlite3_close_v2(handle)
            }
            throw SQLiteBackingError.openFailed(code: openRC, message: msg)
        }
        self.db = openedDB

        do {
            try configurePragmas()
            try initializeSchemaAndMeta(defaultHMACKeyData: fallbackKey)
            enforceFilePermissions()
        } catch {
            if let db = self.db {
                sqlite3_close_v2(db)
                self.db = nil
            }
            throw error
        }
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    /// Throws when the answer is unknown, for example without permission to search the folder.
    /// `FileManager.fileExists` returns `false` then, and the gateway would start empty.
    internal static func databaseExists(at databaseURL: URL) throws -> Bool {
        var info = stat()
        if stat(databaseURL.path, &info) == 0 {
            return true
        }
        let code = errno
        guard code == ENOENT || code == ENOTDIR else {
            throw SQLiteBackingError.openFailed(code: code, message: String(cString: strerror(code)))
        }
        return false
    }

    /// Deletes the database and its `-wal` and `-shm` files. Close the connection first.
    internal static func removeDatabaseFiles(at databaseURL: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: databaseURL.path + suffix)
        }
    }

    private static func prepareDirectoryAndFile(at url: URL) throws {
        let dir = url.deletingLastPathComponent()
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let dirExisted = fm.fileExists(atPath: dir.path, isDirectory: &isDir)
        if dirExisted && !isDir.boolValue {
            throw SQLiteBackingError.directoryFailed("parent path is not a directory")
        }
        if !dirExisted {
            do {
                try fm.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: 0o700)]
                )
            } catch {
                let nsErr = error as NSError
                throw SQLiteBackingError.directoryFailed("domain=\(nsErr.domain), code=\(nsErr.code)")
            }
            #if canImport(Darwin) || canImport(Glibc)
            _ = dir.path.withCString { chmod($0, mode_t(0o700)) }
            #endif
        }
        #if canImport(Darwin) || canImport(Glibc)
        // Pre-create with 0600 before sqlite3_open_v2 so there is no TOCTOU window
        // with looser umask-derived permissions on first open.
        let fd = url.path.withCString { cPath in
            open(cPath, O_RDWR | O_CREAT, mode_t(0o600))
        }
        guard fd >= 0 else {
            let err = errno
            throw SQLiteBackingError.openFailed(code: err, message: "open() failed (errno=\(err))")
        }
        _ = fchmod(fd, mode_t(0o600))
        _ = close(fd)
        #endif
    }

    internal func enforceFilePermissions() {
        #if canImport(Darwin) || canImport(Glibc)
        let paths = [
            databaseURL.path,
            databaseURL.path + "-wal",
            databaseURL.path + "-shm"
        ]
        for path in paths {
            path.withCString { cPath in
                _ = chmod(cPath, mode_t(0o600))
            }
        }
        #endif
    }

    private func configurePragmas() throws {
        try exec("PRAGMA busy_timeout = 5000;")
        try exec("PRAGMA journal_mode = WAL;")
        try exec("PRAGMA synchronous = FULL;")
        try exec("PRAGMA temp_store = MEMORY;")
        try exec("PRAGMA secure_delete = ON;")
        try exec("PRAGMA foreign_keys = ON;")
    }

    private func initializeSchemaAndMeta(defaultHMACKeyData: Data) throws {
        let resolvedKey: Data = try withImmediateTransaction {
            let version = try querySingleInt32("PRAGMA user_version;") ?? 0
            guard version <= Self.schemaVersion else {
                throw SQLiteBackingError.newerSchema(version: version)
            }
            if version < Self.schemaVersion {
                try exec("""
                    CREATE TABLE IF NOT EXISTS meta (
                        key TEXT PRIMARY KEY,
                        value BLOB NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS devices (
                        pubkey TEXT NOT NULL,
                        token_key TEXT NOT NULL,
                        token TEXT NOT NULL,
                        platform TEXT NOT NULL,
                        bundle_id TEXT,
                        sandbox INTEGER NOT NULL,
                        silent_only INTEGER NOT NULL,
                        updated_at REAL NOT NULL,
                        PRIMARY KEY (pubkey, token_key)
                    );
                    CREATE TABLE IF NOT EXISTS tombstones (
                        pair_key TEXT PRIMARY KEY,
                        deleted_at REAL NOT NULL,
                        verified INTEGER NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS seen_events (
                        event_hash TEXT PRIMARY KEY,
                        base_event_hash TEXT NOT NULL,
                        seen_at REAL NOT NULL
                    );
                    PRAGMA user_version = \(Self.schemaVersion);
                """)
                createdSchema = true
            }

            if let existing = try readMetaBlob(key: Self.metaSeenEventHMACKey), existing.count == 32 {
                return existing
            }
            let keyToPersist = defaultHMACKeyData.count == 32
                ? defaultHMACKeyData
                : Self.generateRandomHMACKeyData()
            try writeMetaBlob(key: Self.metaSeenEventHMACKey, value: keyToPersist)
            return keyToPersist
        }
        self.hmacKeyData = resolvedKey
        self.hmacKey = SymmetricKey(data: resolvedKey)
    }

    internal func loadAllState() throws -> SQLiteLoadedState {
        var devicesByPubkey: [String: [DeviceRegistration]] = [:]
        var tombstones: [String: Date] = [:]
        var verifiedTombstones: Set<String> = []
        var seenEvents: [String: SQLitePendingMutations.SeenEventRow] = [:]
        var migratedLegacyV1 = false

        try withDeferredReadTransaction {
            if let marker = try readMetaBlob(key: Self.metaMigratedLegacyV1), !marker.isEmpty {
                migratedLegacyV1 = marker[0] != 0
            }

            // Load devices sorted by updated_at ascending so per-pubkey lists match RegistrationStore ordering.
            do {
                let sql = """
                    SELECT pubkey, token, platform, bundle_id, sandbox, silent_only, updated_at
                    FROM devices
                    ORDER BY pubkey ASC, updated_at ASC;
                """
                let stmt = try prepare(sql)
                defer { sqlite3_finalize(stmt) }
                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_ROW {
                        guard let pubkey = Self.readText(stmt, column: 0),
                              let token = Self.readText(stmt, column: 1),
                              let platform = Self.readText(stmt, column: 2) else {
                            continue
                        }
                        let bundleID = Self.readText(stmt, column: 3)
                        let sandbox = sqlite3_column_int(stmt, 4) != 0
                        let silentOnly = sqlite3_column_int(stmt, 5) != 0
                        let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
                        let reg = DeviceRegistration(
                            token: token,
                            platform: platform,
                            bundleID: bundleID,
                            sandbox: sandbox,
                            silentOnly: silentOnly,
                            updatedAt: updatedAt
                        )
                        devicesByPubkey[pubkey.lowercased(), default: []].append(reg)
                    } else if rc == SQLITE_DONE {
                        break
                    } else {
                        throw stepError(code: rc, sql: sql)
                    }
                }
            }

            // Load tombstones (both verified and unmatched).
            do {
                let sql = "SELECT pair_key, deleted_at, verified FROM tombstones;"
                let stmt = try prepare(sql)
                defer { sqlite3_finalize(stmt) }
                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_ROW {
                        guard let pairKey = Self.readText(stmt, column: 0) else { continue }
                        let deletedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
                        let isVerified = sqlite3_column_int(stmt, 2) != 0
                        tombstones[pairKey] = deletedAt
                        if isVerified {
                            verifiedTombstones.insert(pairKey)
                        }
                    } else if rc == SQLITE_DONE {
                        break
                    } else {
                        throw stepError(code: rc, sql: sql)
                    }
                }
            }

            // Load HMAC-salted seen events.
            do {
                let sql = "SELECT event_hash, base_event_hash, seen_at FROM seen_events;"
                let stmt = try prepare(sql)
                defer { sqlite3_finalize(stmt) }
                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_ROW {
                        guard let eventHash = Self.readText(stmt, column: 0),
                              let baseEventHash = Self.readText(stmt, column: 1) else {
                            continue
                        }
                        let seenAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
                        seenEvents[eventHash] = SQLitePendingMutations.SeenEventRow(
                            baseEventHash: baseEventHash,
                            seenAt: seenAt
                        )
                    } else if rc == SQLITE_DONE {
                        break
                    } else {
                        throw stepError(code: rc, sql: sql)
                    }
                }
            }
        }

        return SQLiteLoadedState(
            devicesByPubkey: devicesByPubkey,
            tombstones: tombstones,
            verifiedTombstones: verifiedTombstones,
            seenEvents: seenEvents,
            hmacKeyData: hmacKeyData,
            migratedLegacyV1: migratedLegacyV1
        )
    }

    internal func applyMutations(
        _ mutations: SQLitePendingMutations,
        checkpointTruncate: Bool
    ) throws {
        guard !mutations.isEmpty else {
            if checkpointTruncate {
                _ = checkpoint(truncate: true)
            }
            return
        }

        try withImmediateTransaction {
            if !mutations.deviceChanges.isEmpty {
                let upsertSQL = """
                    INSERT INTO devices (pubkey, token_key, token, platform, bundle_id, sandbox, silent_only, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(pubkey, token_key) DO UPDATE SET
                        token = excluded.token,
                        platform = excluded.platform,
                        bundle_id = excluded.bundle_id,
                        sandbox = excluded.sandbox,
                        silent_only = excluded.silent_only,
                        updated_at = excluded.updated_at;
                """
                let deleteSQL = "DELETE FROM devices WHERE pubkey = ? AND token_key = ?;"
                let upsertStmt = try prepare(upsertSQL)
                defer { sqlite3_finalize(upsertStmt) }
                let deleteStmt = try prepare(deleteSQL)
                defer { sqlite3_finalize(deleteStmt) }

                for (key, change) in mutations.deviceChanges {
                    switch change {
                    case .upsert(let device):
                        sqlite3_reset(upsertStmt)
                        sqlite3_clear_bindings(upsertStmt)
                        try Self.bindText(upsertStmt, index: 1, value: key.pubkey)
                        try Self.bindText(upsertStmt, index: 2, value: key.tokenKey)
                        try Self.bindText(upsertStmt, index: 3, value: device.token)
                        try Self.bindText(upsertStmt, index: 4, value: device.platform)
                        try Self.bindOptionalText(upsertStmt, index: 5, value: device.bundleID)
                        try Self.bindInt(upsertStmt, index: 6, value: device.sandbox ? 1 : 0)
                        try Self.bindInt(upsertStmt, index: 7, value: device.silentOnly ? 1 : 0)
                        try Self.bindDouble(upsertStmt, index: 8, value: device.updatedAt.timeIntervalSince1970)
                        try stepDone(upsertStmt, sql: upsertSQL)
                    case .delete:
                        sqlite3_reset(deleteStmt)
                        sqlite3_clear_bindings(deleteStmt)
                        try Self.bindText(deleteStmt, index: 1, value: key.pubkey)
                        try Self.bindText(deleteStmt, index: 2, value: key.tokenKey)
                        try stepDone(deleteStmt, sql: deleteSQL)
                    }
                }
            }

            if !mutations.tombstoneChanges.isEmpty {
                let upsertSQL = """
                    INSERT INTO tombstones (pair_key, deleted_at, verified)
                    VALUES (?, ?, ?)
                    ON CONFLICT(pair_key) DO UPDATE SET
                        deleted_at = excluded.deleted_at,
                        verified = excluded.verified;
                """
                let deleteSQL = "DELETE FROM tombstones WHERE pair_key = ?;"
                let upsertStmt = try prepare(upsertSQL)
                defer { sqlite3_finalize(upsertStmt) }
                let deleteStmt = try prepare(deleteSQL)
                defer { sqlite3_finalize(deleteStmt) }

                for (pairKey, change) in mutations.tombstoneChanges {
                    switch change {
                    case .upsert(let row):
                        sqlite3_reset(upsertStmt)
                        sqlite3_clear_bindings(upsertStmt)
                        try Self.bindText(upsertStmt, index: 1, value: pairKey)
                        try Self.bindDouble(upsertStmt, index: 2, value: row.deletedAt.timeIntervalSince1970)
                        try Self.bindInt(upsertStmt, index: 3, value: row.verified ? 1 : 0)
                        try stepDone(upsertStmt, sql: upsertSQL)
                    case .delete:
                        sqlite3_reset(deleteStmt)
                        sqlite3_clear_bindings(deleteStmt)
                        try Self.bindText(deleteStmt, index: 1, value: pairKey)
                        try stepDone(deleteStmt, sql: deleteSQL)
                    }
                }
            }

            if !mutations.seenEventChanges.isEmpty {
                let upsertSQL = """
                    INSERT INTO seen_events (event_hash, base_event_hash, seen_at)
                    VALUES (?, ?, ?)
                    ON CONFLICT(event_hash) DO UPDATE SET
                        base_event_hash = excluded.base_event_hash,
                        seen_at = excluded.seen_at;
                """
                let deleteSQL = "DELETE FROM seen_events WHERE event_hash = ?;"
                let upsertStmt = try prepare(upsertSQL)
                defer { sqlite3_finalize(upsertStmt) }
                let deleteStmt = try prepare(deleteSQL)
                defer { sqlite3_finalize(deleteStmt) }

                for (eventHash, change) in mutations.seenEventChanges {
                    switch change {
                    case .upsert(let row):
                        sqlite3_reset(upsertStmt)
                        sqlite3_clear_bindings(upsertStmt)
                        try Self.bindText(upsertStmt, index: 1, value: eventHash)
                        try Self.bindText(upsertStmt, index: 2, value: row.baseEventHash)
                        try Self.bindDouble(upsertStmt, index: 3, value: row.seenAt.timeIntervalSince1970)
                        try stepDone(upsertStmt, sql: upsertSQL)
                    case .delete:
                        sqlite3_reset(deleteStmt)
                        sqlite3_clear_bindings(deleteStmt)
                        try Self.bindText(deleteStmt, index: 1, value: eventHash)
                        try stepDone(deleteStmt, sql: deleteSQL)
                    }
                }
            }
        }

        if checkpointTruncate || mutations.hasDeviceDeletion {
            _ = checkpoint(truncate: true)
        }
        enforceFilePermissions()
    }

    internal func replaceAllState(
        _ snapshot: SQLiteFullSnapshot,
        checkpointTruncate: Bool
    ) throws {
        try withImmediateTransaction {
            try exec("DELETE FROM devices; DELETE FROM tombstones; DELETE FROM seen_events;")

            if !snapshot.devices.isEmpty {
                let sql = """
                    INSERT INTO devices (pubkey, token_key, token, platform, bundle_id, sandbox, silent_only, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(pubkey, token_key) DO UPDATE SET
                        token = excluded.token,
                        platform = excluded.platform,
                        bundle_id = excluded.bundle_id,
                        sandbox = excluded.sandbox,
                        silent_only = excluded.silent_only,
                        updated_at = excluded.updated_at;
                """
                let stmt = try prepare(sql)
                defer { sqlite3_finalize(stmt) }
                for (pubkey, device) in snapshot.devices {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    try Self.bindText(stmt, index: 1, value: pubkey)
                    try Self.bindText(stmt, index: 2, value: device.token.lowercased())
                    try Self.bindText(stmt, index: 3, value: device.token)
                    try Self.bindText(stmt, index: 4, value: device.platform)
                    try Self.bindOptionalText(stmt, index: 5, value: device.bundleID)
                    try Self.bindInt(stmt, index: 6, value: device.sandbox ? 1 : 0)
                    try Self.bindInt(stmt, index: 7, value: device.silentOnly ? 1 : 0)
                    try Self.bindDouble(stmt, index: 8, value: device.updatedAt.timeIntervalSince1970)
                    try stepDone(stmt, sql: sql)
                }
            }

            if !snapshot.tombstones.isEmpty {
                let sql = """
                    INSERT INTO tombstones (pair_key, deleted_at, verified)
                    VALUES (?, ?, ?)
                    ON CONFLICT(pair_key) DO UPDATE SET
                        deleted_at = excluded.deleted_at,
                        verified = excluded.verified;
                """
                let stmt = try prepare(sql)
                defer { sqlite3_finalize(stmt) }
                for (pairKey, deletedAt, verified) in snapshot.tombstones {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    try Self.bindText(stmt, index: 1, value: pairKey)
                    try Self.bindDouble(stmt, index: 2, value: deletedAt.timeIntervalSince1970)
                    try Self.bindInt(stmt, index: 3, value: verified ? 1 : 0)
                    try stepDone(stmt, sql: sql)
                }
            }

            if !snapshot.seenEvents.isEmpty {
                let sql = """
                    INSERT INTO seen_events (event_hash, base_event_hash, seen_at)
                    VALUES (?, ?, ?)
                    ON CONFLICT(event_hash) DO UPDATE SET
                        base_event_hash = excluded.base_event_hash,
                        seen_at = excluded.seen_at;
                """
                let stmt = try prepare(sql)
                defer { sqlite3_finalize(stmt) }
                for (eventHash, baseEventHash, seenAt) in snapshot.seenEvents {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    try Self.bindText(stmt, index: 1, value: eventHash)
                    try Self.bindText(stmt, index: 2, value: baseEventHash)
                    try Self.bindDouble(stmt, index: 3, value: seenAt.timeIntervalSince1970)
                    try stepDone(stmt, sql: sql)
                }
            }

            if snapshot.markMigratedLegacyV1 {
                try writeMetaBlob(key: Self.metaMigratedLegacyV1, value: Data([1]))
            }
        }

        if checkpointTruncate {
            _ = checkpoint(truncate: true)
        }
        enforceFilePermissions()
    }

    @discardableResult
    internal func checkpoint(truncate: Bool) -> Bool {
        guard let db else { return false }
        var logFrames: Int32 = 0
        var ckptFrames: Int32 = 0
        let mode = truncate ? SQLITE_CHECKPOINT_TRUNCATE : SQLITE_CHECKPOINT_PASSIVE
        let rc = sqlite3_wal_checkpoint_v2(db, nil, mode, &logFrames, &ckptFrames)
        enforceFilePermissions()
        return rc == SQLITE_OK
    }

    internal func diagnostics() throws -> SQLiteDiagnostics {
        let userVersion = try querySingleInt32("PRAGMA user_version;") ?? 0
        let journalMode = (try querySingleText("PRAGMA journal_mode;") ?? "").lowercased()
        let synchronous = try querySingleInt32("PRAGMA synchronous;") ?? 0
        let secureDelete = try querySingleInt32("PRAGMA secure_delete;") ?? 0
        let keyLen = (try readMetaBlob(key: Self.metaSeenEventHMACKey))?.count ?? 0
        let migrated = ((try readMetaBlob(key: Self.metaMigratedLegacyV1))?.first ?? 0) != 0
        let deviceCount = Int(try querySingleInt32("SELECT COUNT(*) FROM devices;") ?? 0)
        let tombCount = Int(try querySingleInt32("SELECT COUNT(*) FROM tombstones;") ?? 0)
        let verifiedTombCount = Int(try querySingleInt32("SELECT COUNT(*) FROM tombstones WHERE verified = 1;") ?? 0)
        let seenCount = Int(try querySingleInt32("SELECT COUNT(*) FROM seen_events;") ?? 0)
        return SQLiteDiagnostics(
            userVersion: userVersion,
            journalMode: journalMode,
            synchronous: synchronous,
            secureDelete: secureDelete,
            hmacKeyLength: keyLen,
            migratedLegacyV1: migrated,
            deviceRowCount: deviceCount,
            tombstoneRowCount: tombCount,
            verifiedTombstoneRowCount: verifiedTombCount,
            seenEventRowCount: seenCount
        )
    }

    internal func tombstoneVerifiedFlag(forPairKey pairKey: String) throws -> Bool? {
        let sql = "SELECT verified FROM tombstones WHERE pair_key = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(stmt, index: 1, value: pairKey)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            return sqlite3_column_int(stmt, 0) != 0
        }
        if rc == SQLITE_DONE {
            return nil
        }
        throw stepError(code: rc, sql: sql)
    }

    private func readMetaBlob(key: String) throws -> Data? {
        let sql = "SELECT value FROM meta WHERE key = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(stmt, index: 1, value: key)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            return Self.readBlob(stmt, column: 0)
        }
        if rc == SQLITE_DONE {
            return nil
        }
        throw stepError(code: rc, sql: sql)
    }

    private func writeMetaBlob(key: String, value: Data) throws {
        let sql = """
            INSERT INTO meta (key, value)
            VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(stmt, index: 1, value: key)
        try Self.bindBlob(stmt, index: 2, value: value)
        try stepDone(stmt, sql: sql)
    }

    private func withImmediateTransaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE;")
        var committed = false
        defer {
            if !committed {
                _ = try? exec("ROLLBACK;")
            }
        }
        let result = try body()
        try exec("COMMIT;")
        committed = true
        return result
    }

    private func withDeferredReadTransaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN DEFERRED;")
        var finished = false
        defer {
            if !finished {
                _ = try? exec("ROLLBACK;")
            }
        }
        let result = try body()
        try exec("COMMIT;")
        finished = true
        return result
    }

    private func exec(_ sql: String) throws {
        guard let db else {
            throw SQLiteBackingError.openFailed(code: SQLITE_MISUSE, message: "database handle is closed")
        }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        defer {
            if let errMsg {
                sqlite3_free(errMsg)
            }
        }
        guard rc == SQLITE_OK else {
            let msg = errMsg.map { String(cString: $0) }
                ?? sqlite3_errmsg(db).map { String(cString: $0) }
                ?? "rc=\(rc)"
            throw SQLiteBackingError.execFailed(code: rc, sql: sql, message: msg)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let db else {
            throw SQLiteBackingError.openFailed(code: SQLITE_MISUSE, message: "database handle is closed")
        }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            let msg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "rc=\(rc)"
            if let stmt {
                sqlite3_finalize(stmt)
            }
            throw SQLiteBackingError.prepareFailed(code: rc, sql: sql, message: msg)
        }
        return prepared
    }

    private func stepDone(_ stmt: OpaquePointer, sql: String) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw stepError(code: rc, sql: sql)
        }
    }

    private func stepError(code: Int32, sql: String) -> SQLiteBackingError {
        let msg = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "rc=\(code)"
        return SQLiteBackingError.stepFailed(code: code, sql: sql, message: msg)
    }

    private func querySingleInt32(_ sql: String) throws -> Int32? {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            return sqlite3_column_int(stmt, 0)
        }
        if rc == SQLITE_DONE {
            return nil
        }
        throw stepError(code: rc, sql: sql)
    }

    private func querySingleText(_ sql: String) throws -> String? {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            return Self.readText(stmt, column: 0)
        }
        if rc == SQLITE_DONE {
            return nil
        }
        throw stepError(code: rc, sql: sql)
    }

    private static func bindText(_ stmt: OpaquePointer, index: Int32, value: String) throws {
        var copy = value
        let rc: Int32 = copy.withUTF8 { buf in
            if let base = buf.baseAddress, !buf.isEmpty {
                return base.withMemoryRebound(to: CChar.self, capacity: buf.count) { ptr in
                    sqlite3_bind_text(stmt, index, ptr, Int32(buf.count), sqliteTransient)
                }
            }
            return sqlite3_bind_text(stmt, index, "", 0, sqliteTransient)
        }
        guard rc == SQLITE_OK else {
            throw SQLiteBackingError.bindFailed(code: rc, column: index)
        }
    }

    private static func bindOptionalText(_ stmt: OpaquePointer, index: Int32, value: String?) throws {
        guard let value else {
            let rc = sqlite3_bind_null(stmt, index)
            guard rc == SQLITE_OK else {
                throw SQLiteBackingError.bindFailed(code: rc, column: index)
            }
            return
        }
        try bindText(stmt, index: index, value: value)
    }

    private static func bindBlob(_ stmt: OpaquePointer, index: Int32, value: Data) throws {
        let rc: Int32 = value.withUnsafeBytes { raw in
            if let base = raw.baseAddress, !raw.isEmpty {
                return sqlite3_bind_blob(stmt, index, base, Int32(raw.count), sqliteTransient)
            }
            var empty: UInt8 = 0
            return sqlite3_bind_blob(stmt, index, &empty, 0, sqliteTransient)
        }
        guard rc == SQLITE_OK else {
            throw SQLiteBackingError.bindFailed(code: rc, column: index)
        }
    }

    private static func bindInt(_ stmt: OpaquePointer, index: Int32, value: Int32) throws {
        let rc = sqlite3_bind_int(stmt, index, value)
        guard rc == SQLITE_OK else {
            throw SQLiteBackingError.bindFailed(code: rc, column: index)
        }
    }

    private static func bindDouble(_ stmt: OpaquePointer, index: Int32, value: Double) throws {
        let rc = sqlite3_bind_double(stmt, index, value)
        guard rc == SQLITE_OK else {
            throw SQLiteBackingError.bindFailed(code: rc, column: index)
        }
    }

    private static func readText(_ stmt: OpaquePointer, column: Int32) -> String? {
        guard sqlite3_column_type(stmt, column) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, column) else {
            return nil
        }
        let byteCount = Int(sqlite3_column_bytes(stmt, column))
        guard byteCount > 0 else { return "" }
        return String(bytes: UnsafeBufferPointer(start: ptr, count: byteCount), encoding: .utf8)
    }

    private static func readBlob(_ stmt: OpaquePointer, column: Int32) -> Data? {
        guard sqlite3_column_type(stmt, column) != SQLITE_NULL else {
            return nil
        }
        let byteCount = Int(sqlite3_column_bytes(stmt, column))
        guard byteCount > 0, let ptr = sqlite3_column_blob(stmt, column) else {
            return Data()
        }
        return Data(bytes: ptr, count: byteCount)
    }
}
