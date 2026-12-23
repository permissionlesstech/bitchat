//
// RegistrationStore+Persistence.swift
// PushGatewayCore
//
// SQLite-backed persistence, debounced flushing, and legacy JSON/WAL migration
// for RegistrationStore.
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
import Dispatch
import Foundation

extension RegistrationStore {
    internal static func logError(_ message: String) {
        PushGatewayIO.writeStderr("RegistrationStore error: \(message)")
    }

    internal static func sweepStaleTempFiles(near url: URL) {
        let dir = url.deletingLastPathComponent()
        let prefix = ".\(url.lastPathComponent).tmp."
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
            return
        }
        var swept = 0
        for entry in entries where entry.hasPrefix(prefix) {
            let staleURL = dir.appendingPathComponent(entry)
            if (try? FileManager.default.removeItem(at: staleURL)) != nil {
                swept += 1
            }
        }
        if swept > 0 {
            PushGatewayIO.writeStderr("RegistrationStore: removed \(swept) stale temp snapshot file(s) on startup")
        }
    }

    /// Returns the number of replayed records, or `nil` when the file could not be read.
    internal func replayLegacyWALLocked(from walURL: URL, at current: Date) -> Int? {
        guard FileManager.default.fileExists(atPath: walURL.path) else {
            return 0
        }
        let data: Data
        do {
            data = try Data(contentsOf: walURL)
        } catch {
            let nsErr = error as NSError
            Self.logError("failed reading legacy WAL file (domain=\(nsErr.domain), code=\(nsErr.code))")
            return nil
        }
        guard !data.isEmpty else {
            return 0
        }
        let decoder = JSONDecoder()
        var replayed = 0
        let newline: UInt8 = 0x0A
        var lineStart = data.startIndex
        while lineStart < data.endIndex {
            let lineEnd = data[lineStart...].firstIndex(of: newline) ?? data.endIndex
            let hasNewline = lineEnd < data.endIndex
            let nextLineStart = hasNewline ? data.index(after: lineEnd) : data.endIndex
            let slice = data[lineStart..<lineEnd]
            lineStart = nextLineStart
            guard !slice.isEmpty else { continue }
            guard let record = try? decoder.decode(LegacyWALRecord.self, from: Data(slice)) else {
                // Stop cleanly at any partial/corrupt trailing line from an unclean crash.
                Self.logError("stopped legacy WAL replay at corrupt tail after \(replayed) record(s)")
                break
            }
            switch record {
            case .upsertDevice(let pubkey, let device):
                let normalizedPubkey = pubkey.lowercased()
                guard Self.isHexPubkey(normalizedPubkey) else { break }
                let existedBefore = devicesByPubkey[normalizedPubkey] != nil
                if case .merged = mergeDeviceLocked(pubkeyHex: normalizedPubkey, device: device, at: current) {
                    if !existedBefore && devicesByPubkey[normalizedPubkey] != nil {
                        pubkeySetGeneration &+= 1
                    }
                }
            case .seenEvent(let key, let seenAt):
                guard !key.isEmpty, !isSeenEventExpired(seenAt, at: current) else { break }
                let seenKey = Self.hashedSeenKey(key)
                if let hashes = seenEventHashesLocked(for: seenKey) {
                    insertPersistedSeenHashLocked(
                        eventHash: hashes.eventHash,
                        baseEventHash: hashes.baseEventHash,
                        seenAt: seenAt
                    )
                }
            case .tombstone(let pairKey, let deletedAt):
                guard let canonicalKey = Self.tombstoneDigest(fromStoredKey: pairKey) else { break }
                let owner = deviceOwnerByTombstoneKey[canonicalKey]
                let existedBefore = owner.map { devicesByPubkey[$0.pubkey] != nil } ?? false
                if mergeTombstoneLocked(key: canonicalKey, owner: owner, deletedAt: deletedAt, at: current) {
                    if let owner, existedBefore, devicesByPubkey[owner.pubkey] == nil {
                        pubkeySetGeneration &+= 1
                    }
                }
            }
            replayed += 1
        }
        return replayed
    }

    internal func load() {
        guard let dbURL = databaseURL,
              let legacyJSONURL,
              let legacyWALURL else {
            return
        }
        Self.sweepStaleTempFiles(near: legacyJSONURL)
        let current = clock()
        let fm = FileManager.default
        let dbExists = fm.fileExists(atPath: dbURL.path)
        let legacyJSONExists = fm.fileExists(atPath: legacyJSONURL.path)
        let legacyWALExists = fm.fileExists(atPath: legacyWALURL.path)

        guard dbExists || legacyJSONExists || legacyWALExists else {
            let keyData = SQLiteRegistrationBacking.generateRandomHMACKeyData()
            lock.withLock {
                seenEventHMACKeyData = keyData
                seenEventHMACKey = SymmetricKey(data: keyData)
            }
            return
        }

        if dbExists {
            do {
                let backing = try SQLiteRegistrationBacking(databaseURL: dbURL)
                let loaded = try backing.loadAllState()
                self.sqliteBacking = backing
                lock.withLock {
                    isLoading = true
                    defer { isLoading = false }
                    seenEventHMACKeyData = loaded.hmacKeyData
                    seenEventHMACKey = SymmetricKey(data: loaded.hmacKeyData)
                    devicesByPubkey = loaded.devicesByPubkey.filter { Self.isHexPubkey($0.key) }
                    tombstones = loaded.tombstones
                    verifiedTombstones = loaded.verifiedTombstones
                    for (eventHash, row) in loaded.seenEvents {
                        insertPersistedSeenHashLocked(
                            eventHash: eventHash,
                            baseEventHash: row.baseEventHash,
                            seenAt: row.seenAt
                        )
                    }
                    rebuildDeviceIndexesLocked()
                    rebuildTombstoneHeapsLocked()
                    rebuildSeenIndexLocked()
                    rebuildDigestAccumulatorsLocked()
                    pubkeySetGeneration &+= 1
                    devicesStateGeneration &+= 1
                    tombstonesStateGeneration &+= 1
                    seenEventsStateGeneration &+= 1
                }
            } catch {
                Self.logError("failed opening/loading SQLite store: \(error)")
                let keyData = SQLiteRegistrationBacking.generateRandomHMACKeyData()
                lock.withLock {
                    seenEventHMACKeyData = keyData
                    seenEventHMACKey = SymmetricKey(data: keyData)
                }
                return
            }
        } else {
            let keyData = SQLiteRegistrationBacking.generateRandomHMACKeyData()
            lock.withLock {
                seenEventHMACKeyData = keyData
                seenEventHMACKey = SymmetricKey(data: keyData)
            }
        }

        if legacyJSONExists || legacyWALExists {
            migrateLegacyFiles(
                legacyJSONURL: legacyJSONURL,
                legacyWALURL: legacyWALURL,
                dbURL: dbURL,
                at: current
            )
        }

        lock.withLock {
            let trimmedSeen = trimSeenEventsLocked()
            let trimmedTombs = trimTombstonesLocked()
            let pruned = pruneLockedDetailed(at: current, persistIfChanged: false)
            if trimmedSeen || trimmedTombs || pruned.removedAny {
                persistLocked()
            }
        }
    }

    /// Merges `registrations.json` and its `.wal` into the store (last write wins), commits
    /// the result to SQLite, and only then deletes the files. This runs whenever the files
    /// exist, not only once: a rollback to a JSON build writes new files, and a crash between
    /// the commit and the delete leaves the old ones. Files that cannot be read stay on disk
    /// for the next start.
    internal func migrateLegacyFiles(
        legacyJSONURL: URL,
        legacyWALURL: URL,
        dbURL: URL,
        at current: Date
    ) {
        let fm = FileManager.default
        let baseExists = fm.fileExists(atPath: legacyJSONURL.path)
        let walExists = fm.fileExists(atPath: legacyWALURL.path)
        var importedAny = false
        var readEverything = true

        if baseExists {
            do {
                let data = try Data(contentsOf: legacyJSONURL)
                if let snapshot = Self.decodeLegacySnapshot(data) {
                    let unmatched = try? JSONDecoder().decode(DurableUnmatchedTombstones.self, from: data)
                    lock.withLock {
                        isLoading = true
                        defer { isLoading = false }
                        mergeLegacySnapshotLocked(
                            snapshot,
                            unmatchedTombstones: unmatched?.unmatchedTombstones ?? [:],
                            at: current
                        )
                    }
                    importedAny = true
                } else {
                    Self.logError("failed decoding legacy snapshot JSON (bytes=\(data.count)); keeping the file")
                    readEverything = false
                }
            } catch {
                let nsErr = error as NSError
                Self.logError("failed reading legacy snapshot (domain=\(nsErr.domain), code=\(nsErr.code)); keeping the file")
                readEverything = false
            }
        }

        if walExists {
            let replayed: Int? = lock.withLock {
                isLoading = true
                defer { isLoading = false }
                return replayLegacyWALLocked(from: legacyWALURL, at: current)
            }
            if replayed == nil {
                readEverything = false
            } else {
                importedAny = true
            }
        }

        guard importedAny else { return }

        let (initialKeyData, fullSnapshot): (Data?, SQLiteFullSnapshot) = lock.withLock {
            isLoading = true
            defer { isLoading = false }
            _ = trimSeenEventsLocked()
            _ = trimTombstonesLocked()
            _ = pruneLockedDetailed(at: current, persistIfChanged: false)
            rebuildDeviceIndexesLocked()
            rebuildTombstoneHeapsLocked()
            rebuildSeenIndexLocked()
            rebuildDigestAccumulatorsLocked()
            pubkeySetGeneration &+= 1
            devicesStateGeneration &+= 1
            tombstonesStateGeneration &+= 1
            seenEventsStateGeneration &+= 1
            pendingMutations.removeAll(keepingCapacity: true)
            return (seenEventHMACKeyData, captureFullSQLiteSnapshotLocked(markMigratedLegacyV1: readEverything))
        }

        do {
            let backing: SQLiteRegistrationBacking
            if let existing = sqliteBacking {
                backing = existing
            } else {
                let opened = try SQLiteRegistrationBacking(
                    databaseURL: dbURL,
                    initialHMACKeyData: initialKeyData
                )
                self.sqliteBacking = opened
                backing = opened
            }
            try backing.replaceAllState(fullSnapshot, checkpointTruncate: true)
            if readEverything {
                Self.removeLegacyFiles(legacyJSONURL: legacyJSONURL, legacyWALURL: legacyWALURL)
            }
            lock.withLock {
                isDirty = false
                needsFullSync = false
                pendingMutations.removeAll(keepingCapacity: true)
                hasUncheckpointedWrites = false
                pendingLegacyCleanup = false
            }
            PushGatewayIO.writeStderr("RegistrationStore: migrated legacy JSON/WAL state into SQLite")
        } catch {
            Self.logError("failed migrating legacy JSON/WAL into SQLite: \(error)")
            lock.withLock {
                isDirty = true
                needsFullSync = true
                pendingLegacyCleanup = readEverything
                pendingMutations.removeAll(keepingCapacity: true)
            }
        }
    }

    /// Decodes the current snapshot format or the pre-cluster `pubkey -> devices` dictionary.
    private static func decodeLegacySnapshot(_ data: Data) -> RegistrationSnapshot? {
        let decoder = JSONDecoder()
        if let snapshot = try? decoder.decode(RegistrationSnapshot.self, from: data) {
            return snapshot
        }
        return (try? decoder.decode([String: [DeviceRegistration]].self, from: data))
            .map { RegistrationSnapshot(devicesByPubkey: $0) }
    }

    /// Tombstones go first, so an unregister in the files also removes an older device that
    /// SQLite still holds, and a tombstone in SQLite still beats an older device in the files.
    private func mergeLegacySnapshotLocked(
        _ snapshot: RegistrationSnapshot,
        unmatchedTombstones: [String: Date],
        at current: Date
    ) {
        for (tombstonesInFile, verified) in [(snapshot.tombstones, true), (unmatchedTombstones, false)] {
            for (storedKey, deletedAt) in tombstonesInFile {
                guard let pairKey = Self.tombstoneDigest(fromStoredKey: storedKey) else { continue }
                _ = mergeTombstoneLocked(
                    key: pairKey,
                    owner: deviceOwnerByTombstoneKey[pairKey],
                    deletedAt: deletedAt,
                    verified: verified,
                    at: current
                )
                if verified, let stored = tombstones[pairKey] {
                    setTombstoneLocked(key: pairKey, deletedAt: stored, verified: true)
                }
            }
        }
        for (rawPubkey, devices) in snapshot.devicesByPubkey {
            let pubkey = rawPubkey.lowercased()
            guard Self.isHexPubkey(pubkey) else { continue }
            for device in devices {
                _ = mergeDeviceLocked(pubkeyHex: pubkey, device: device, at: current)
            }
        }
        for (storedKey, seenAt) in snapshot.seenEventIDs {
            guard let hashes = seenEventHashesLocked(for: Self.hashedSeenKey(storedKey)) else { continue }
            insertPersistedSeenHashLocked(
                eventHash: hashes.eventHash,
                baseEventHash: hashes.baseEventHash,
                seenAt: seenAt
            )
        }
    }

    internal static func removeLegacyFiles(legacyJSONURL: URL, legacyWALURL: URL) {
        let fm = FileManager.default
        for url in [legacyJSONURL, legacyWALURL] where fm.fileExists(atPath: url.path) {
            do {
                try fm.removeItem(at: url)
            } catch {
                let nsErr = error as NSError
                logError("failed deleting legacy file; the next start retries (domain=\(nsErr.domain), code=\(nsErr.code))")
            }
        }
    }

    internal func recordUpsertDeviceLocked(pubkey: String, device: DeviceRegistration) {
        guard databaseURL != nil, !needsFullSync else { return }
        pendingMutations.upsertDevice(pubkey: pubkey, device: device)
    }

    internal func recordDeleteDeviceLocked(pubkey: String, token: String) {
        guard databaseURL != nil, !needsFullSync else { return }
        pendingMutations.deleteDevice(pubkey: pubkey, token: token)
    }

    internal func recordUpsertTombstoneLocked(pairKey: String, deletedAt: Date, verified: Bool) {
        guard databaseURL != nil, !needsFullSync else { return }
        pendingMutations.upsertTombstone(pairKey: pairKey, deletedAt: deletedAt, verified: verified)
    }

    internal func recordDeleteTombstoneLocked(pairKey: String) {
        guard databaseURL != nil, !needsFullSync else { return }
        pendingMutations.deleteTombstone(pairKey: pairKey)
    }

    internal func recordUpsertSeenEventLocked(eventHash: String, baseEventHash: String, seenAt: Date) {
        guard databaseURL != nil, !needsFullSync else { return }
        pendingMutations.upsertSeenEvent(eventHash: eventHash, baseEventHash: baseEventHash, seenAt: seenAt)
    }

    internal func recordDeleteSeenEventLocked(eventHash: String) {
        guard databaseURL != nil, !needsFullSync else { return }
        pendingMutations.deleteSeenEvent(eventHash: eventHash)
    }

    internal func captureFullSQLiteSnapshotLocked(markMigratedLegacyV1: Bool) -> SQLiteFullSnapshot {
        var deviceRows: [(pubkey: String, device: DeviceRegistration)] = []
        deviceRows.reserveCapacity(deviceOwnerByTombstoneKey.count)
        for (pubkey, devices) in devicesByPubkey {
            for device in devices {
                deviceRows.append((pubkey: pubkey, device: device))
            }
        }

        var tombstoneRows: [(pairKey: String, deletedAt: Date, verified: Bool)] = []
        tombstoneRows.reserveCapacity(tombstones.count)
        for (pairKey, deletedAt) in tombstones {
            tombstoneRows.append((
                pairKey: pairKey,
                deletedAt: deletedAt,
                verified: verifiedTombstones.contains(pairKey)
            ))
        }

        var seenByHash: [String: (baseEventHash: String, seenAt: Date)] = [:]
        seenByHash.reserveCapacity(persistedSeenHashes.count + seenEventTimestamps.count)
        for (eventHash, seenAt) in persistedSeenHashes {
            let baseHash = persistedBaseHashByEventHash[eventHash] ?? eventHash
            seenByHash[eventHash] = (baseEventHash: baseHash, seenAt: seenAt)
        }
        for (seenKey, seenAt) in seenEventTimestamps {
            guard let hashes = seenEventHashesLocked(for: seenKey) else { continue }
            if let existing = seenByHash[hashes.eventHash], existing.seenAt >= seenAt {
                continue
            }
            seenByHash[hashes.eventHash] = (baseEventHash: hashes.baseEventHash, seenAt: seenAt)
        }
        let seenRows = seenByHash.map { (eventHash: $0.key, baseEventHash: $0.value.baseEventHash, seenAt: $0.value.seenAt) }

        return SQLiteFullSnapshot(
            devices: deviceRows,
            tombstones: tombstoneRows,
            seenEvents: seenRows,
            markMigratedLegacyV1: markMigratedLegacyV1
        )
    }

    internal func persistLocked(unmatchedOnly: Bool = false) {
        guard databaseURL != nil, !isLoading else { return }
        isDirty = true
        if let scheduledPersistWorkItem {
            // Coalesce churn from unmatched IDs without holding up verified work.
            guard !unmatchedOnly, scheduledPersistIsUnmatchedOnly else { return }
            scheduledPersistWorkItem.cancel()
        }
        let workItem = DispatchWorkItem { [weak self] in
            self?.writeChangesToDiskIfDirty(forceCheckpoint: false)
        }
        scheduledPersistWorkItem = workItem
        scheduledPersistIsUnmatchedOnly = unmatchedOnly
        let delay = unmatchedOnly
            ? max(persistDebounceInterval, Self.unmatchedPersistDebounceSeconds)
            : persistDebounceInterval
        ioQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    internal func writeChangesToDiskIfDirty(forceCheckpoint: Bool) {
        guard let dbURL = databaseURL else { return }
        let action: PersistAction = lock.withLock {
            scheduledPersistWorkItem = nil
            if !isDirty {
                if forceCheckpoint && hasUncheckpointedWrites {
                    hasUncheckpointedWrites = false
                    return .checkpointOnly
                }
                return .none
            }
            isDirty = false
            let shouldMarkLegacy = pendingLegacyCleanup
            if needsFullSync {
                needsFullSync = false
                pendingMutations.removeAll(keepingCapacity: true)
                return .fullSync(
                    captureFullSQLiteSnapshotLocked(markMigratedLegacyV1: shouldMarkLegacy),
                    markMigratedLegacy: shouldMarkLegacy
                )
            }
            let batch = pendingMutations
            pendingMutations.removeAll(keepingCapacity: true)
            if batch.isEmpty {
                if forceCheckpoint && hasUncheckpointedWrites {
                    hasUncheckpointedWrites = false
                    return .checkpointOnly
                }
                return .none
            }
            return .incremental(batch, markMigratedLegacy: shouldMarkLegacy)
        }

        switch action {
        case .none:
            return
        case .checkpointOnly:
            if let backing = sqliteBacking {
                _ = backing.checkpoint(truncate: true)
            }
            return
        case .incremental(let batch, let markMigratedLegacy):
            guard let (backing, adoptedDifferentKey) = ensureSQLiteBackingOpen(at: dbURL) else {
                markPersistFailedLocked()
                return
            }
            do {
                let didTruncate: Bool
                if adoptedDifferentKey {
                    let fullSnap = lock.withLock {
                        captureFullSQLiteSnapshotLocked(markMigratedLegacyV1: markMigratedLegacy)
                    }
                    try backing.replaceAllState(fullSnap, checkpointTruncate: true)
                    didTruncate = true
                } else {
                    try backing.applyMutations(batch, checkpointTruncate: forceCheckpoint)
                    didTruncate = forceCheckpoint || batch.hasDeviceDeletion
                }
                if markMigratedLegacy, let legacyJSONURL, let legacyWALURL {
                    Self.removeLegacyFiles(legacyJSONURL: legacyJSONURL, legacyWALURL: legacyWALURL)
                }
                lock.withLock {
                    completedDiskWrites += 1
                    hasUncheckpointedWrites = !didTruncate
                    if markMigratedLegacy {
                        pendingLegacyCleanup = false
                    }
                }
            } catch {
                Self.logError("SQLite incremental write failed: \(error)")
                markPersistFailedLocked()
            }
        case .fullSync(let snapshot, let markMigratedLegacy):
            guard let (backing, adoptedDifferentKey) = ensureSQLiteBackingOpen(at: dbURL) else {
                markPersistFailedLocked()
                return
            }
            do {
                let effectiveSnapshot: SQLiteFullSnapshot
                if adoptedDifferentKey {
                    effectiveSnapshot = lock.withLock {
                        captureFullSQLiteSnapshotLocked(markMigratedLegacyV1: markMigratedLegacy)
                    }
                } else {
                    effectiveSnapshot = snapshot
                }
                try backing.replaceAllState(effectiveSnapshot, checkpointTruncate: true)
                if markMigratedLegacy, let legacyJSONURL, let legacyWALURL {
                    Self.removeLegacyFiles(legacyJSONURL: legacyJSONURL, legacyWALURL: legacyWALURL)
                }
                lock.withLock {
                    completedDiskWrites += 1
                    hasUncheckpointedWrites = false
                    if markMigratedLegacy {
                        pendingLegacyCleanup = false
                    }
                }
            } catch {
                Self.logError("SQLite full sync write failed: \(error)")
                markPersistFailedLocked()
            }
        }
    }

    internal func ensureSQLiteBackingOpen(at dbURL: URL) -> (backing: SQLiteRegistrationBacking, adoptedDifferentKey: Bool)? {
        if let existing = sqliteBacking {
            return (existing, false)
        }
        let initialKeyData = lock.withLock { seenEventHMACKeyData }
        do {
            let opened = try SQLiteRegistrationBacking(
                databaseURL: dbURL,
                initialHMACKeyData: initialKeyData
            )
            self.sqliteBacking = opened
            var adoptedDifferent = false
            if let initialKeyData, opened.hmacKeyData != initialKeyData {
                adoptedDifferent = true
                lock.withLock {
                    seenEventHMACKeyData = opened.hmacKeyData
                    seenEventHMACKey = opened.hmacKey
                }
            }
            return (opened, adoptedDifferent)
        } catch {
            Self.logError("failed opening SQLite database: \(error)")
            return nil
        }
    }

    internal func markPersistFailedLocked() {
        lock.withLock {
            isDirty = true
            needsFullSync = true
            pendingMutations.removeAll(keepingCapacity: true)
        }
    }
}
