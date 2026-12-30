import BitLogger
import Foundation

enum BLEPrivateMediaReceiptState: Equatable {
    /// No durable receiver decision exists for this stable message ID.
    case absent
    /// The payload is durably mapped to a file that still exists.
    case accepted(URL)
    /// The user explicitly deleted the payload; retries must not resurrect it.
    case tombstoned
    /// Durable state could not be read safely. Callers must fail closed and
    /// must not save, deliver, or acknowledge the payload.
    case unavailable
}

/// Durable receiver ledger for stable private-media message IDs.
///
/// Stored as a single atomic JSON snapshot (`files/.private-media-ledger.json`),
/// making both single-ID accepts and multi-ID explicit deletions atomic in one
/// write without per-ID files or a separate deletion journal. On first load,
/// any legacy `files/.private-media-receipts/` directory is migrated once into
/// the snapshot and removed.
///
/// A record that fails validation is quarantined on load: its ID moves to
/// `quarantined` and only that ID stays fail-closed, so one damaged record can
/// never block every inbound private media payload. A ledger that does not
/// decode, or has an unknown version, stays fail-closed as a whole.
final class BLEPrivateMediaReceiptStore: @unchecked Sendable {
    typealias DataReader = (_ url: URL) throws -> Data
    typealias DataWriter = (
        _ data: Data,
        _ url: URL,
        _ options: Data.WritingOptions
    ) throws -> Void
    typealias PayloadRemover = (_ url: URL) throws -> Void

    static let ledgerFileName = ".private-media-ledger.json"
    private static let legacyReceiptDirectoryName = ".private-media-receipts"
    private static let legacyDeletionJournalFileName = ".deletion-journal.json"
    private static let legacyQuarantinePathExtension = "corrupt"
    private static let currentVersion = 2
    private static let maximumDeletionPathsPerMessage = 2

    private struct ReceiptRecord: Codable, Equatable {
        enum Kind: String, Codable {
            case accepted
            case tombstone
        }

        let kind: Kind
        /// Path below `files/` for `.accepted` records. Tombstones keep this `nil`.
        var relativePath: String?
        /// Incoming payload paths awaiting unlink retry after an atomic tombstone commit.
        var pendingUnlinkPaths: [String]?
        let recordedAt: Date
    }

    private struct LedgerSnapshot: Codable, Equatable {
        var version: Int = BLEPrivateMediaReceiptStore.currentVersion
        var records: [String: ReceiptRecord] = [:]
        var quarantined: Set<String> = []
    }

    // Legacy on-disk migration fixtures.
    private struct LegacyReceiptRecord: Codable {
        let kind: ReceiptRecord.Kind
        let relativePath: String?
        let recordedAt: Date
    }

    private struct LegacyDeletionJournalEntry: Codable {
        let relativePaths: [String]
        let recordedAt: Date
    }

    private struct LegacyDeletionJournal: Codable {
        let version: Int
        let entries: [String: LegacyDeletionJournalEntry]
    }

    private final class Runtime: @unchecked Sendable {
        let lock = NSLock()
        var snapshot: LedgerSnapshot?
        var pendingUnlinkMessageIDs: Set<String> = []
        var cachedFilesRoot: URL?
        var cachedCanonicalFilesRootPath: String?
        var cachedIncomingDirectoryPaths: Set<String> = []
    }

    private let fileManager: FileManager
    private let baseDirectory: URL?
    private let capacity: Int
    private let ttl: TimeInterval
    private let now: () -> Date
    private let dataReader: DataReader?
    private let dataWriter: DataWriter
    private let payloadRemover: PayloadRemover
    private let persistenceEnabledProvider: @Sendable () -> Bool
    private let runtime = Runtime()

    init(
        fileManager: FileManager = .default,
        baseDirectory: URL? = nil,
        capacity: Int = TransportConfig.privateMediaReceivedLedgerCapacity,
        ttl: TimeInterval = TransportConfig.privateMediaReceivedLedgerTTLSeconds,
        now: @escaping () -> Date = Date.init,
        dataReader: DataReader? = nil,
        dataWriter: @escaping DataWriter = { try $0.write(to: $1, options: $2) },
        payloadRemover: PayloadRemover? = nil,
        persistenceEnabledProvider: (@Sendable () -> Bool)? = nil
    ) {
        self.fileManager = fileManager
        self.baseDirectory = baseDirectory
        self.capacity = max(1, capacity)
        self.ttl = max(0, ttl)
        self.now = now
        self.dataReader = dataReader
        self.dataWriter = dataWriter
        self.payloadRemover = payloadRemover ?? { try fileManager.removeItem(at: $0) }
        // Bind only the default store path to global settings; injected directories stay isolated.
        if let persistenceEnabledProvider {
            self.persistenceEnabledProvider = persistenceEnabledProvider
        } else if baseDirectory == nil {
            self.persistenceEnabledProvider = { PrivacyModeSettings.shouldPersistPrivateHistory() }
        } else {
            self.persistenceEnabledProvider = { true }
        }
    }

    /// Drops cached decisions after the enclosing media directory has been
    /// wiped or reset so subsequent lookups rebuild from disk.
    func reset() {
        runtime.lock.lock()
        runtime.snapshot = nil
        runtime.pendingUnlinkMessageIDs.removeAll(keepingCapacity: false)
        runtime.cachedFilesRoot = nil
        runtime.cachedCanonicalFilesRootPath = nil
        runtime.cachedIncomingDirectoryPaths.removeAll(keepingCapacity: false)
        runtime.lock.unlock()
    }

    /// Forgets accepted receipts whose files are gone, so they do not count
    /// toward `capacity`. Tombstones stay, and so do receipts with a file.
    func forgetAcceptedReceiptsWithoutFiles() {
        runtime.lock.lock()
        defer { runtime.lock.unlock() }

        guard let ledgerURL = resolvedLedgerURL(),
              loadSnapshotIfNeeded(ledgerURL: ledgerURL, at: now()),
              let snapshot = runtime.snapshot else {
            return
        }

        var updated = snapshot
        updated.records = snapshot.records.filter { _, record in
            record.kind == .tombstone
                || record.relativePath.flatMap(existingPayload) != nil
        }
        guard updated != snapshot, persist(updated, to: ledgerURL) else { return }
        runtime.snapshot = updated
    }

    /// Writes any in-memory ledger state accumulated during an ephemeral
    /// session once disk persistence is re-enabled before exit.
    func flushPersistedSnapshotIfNeeded() {
        runtime.lock.lock()
        defer { runtime.lock.unlock() }
        guard persistenceEnabledProvider(),
              let snapshot = runtime.snapshot,
              !snapshot.records.isEmpty || !snapshot.quarantined.isEmpty,
              let ledgerURL = resolvedLedgerURL(),
              !fileManager.fileExists(atPath: ledgerURL.path) else {
            return
        }
        _ = writeLedger(snapshot, to: ledgerURL)
    }

    func state(for messageID: String) -> BLEPrivateMediaReceiptState {
        guard PrivateMediaMessageIdentity.isStableID(messageID) else {
            return .absent
        }

        runtime.lock.lock()
        defer { runtime.lock.unlock() }

        let date = now()
        guard let ledgerURL = resolvedLedgerURL(),
              loadSnapshotIfNeeded(ledgerURL: ledgerURL, at: date),
              var snapshot = runtime.snapshot else {
            return .unavailable
        }

        retryPendingUnlinks(in: &snapshot, ledgerURL: ledgerURL)
        if snapshot.quarantined.contains(messageID) {
            return .unavailable
        }
        guard let record = snapshot.records[messageID] else {
            return .absent
        }

        let retainsAcceptedPath =
            record.kind == .accepted
                && record.relativePath.flatMap(existingPayload) != nil
        let hasPendingUnlinks = !(record.pendingUnlinkPaths ?? []).isEmpty
        if isExpired(record.recordedAt, at: date),
           !retainsAcceptedPath,
           !hasPendingUnlinks {
            var updated = snapshot
            updated.records.removeValue(forKey: messageID)
            guard persist(updated, to: ledgerURL) else {
                return record.kind == .tombstone ? .tombstoned : .unavailable
            }
            runtime.snapshot = updated
            return .absent
        }

        switch record.kind {
        case .tombstone:
            return .tombstoned
        case .accepted:
            guard let relativePath = record.relativePath,
                  let existingURL = existingPayload(relativePath: relativePath) else {
                // Quota eviction is not explicit deletion; prune the stale
                // receipt so a sender retry can restore the payload.
                var updated = snapshot
                updated.records.removeValue(forKey: messageID)
                guard persist(updated, to: ledgerURL) else {
                    return .unavailable
                }
                runtime.snapshot = updated
                return .absent
            }
            return .accepted(existingURL)
        }
    }

    /// Records an accepted ID only after the payload is on disk.
    func commitAccepted(messageID: String, storedURL: URL) -> Bool {
        guard PrivateMediaMessageIdentity.isStableID(messageID) else {
            return false
        }

        runtime.lock.lock()
        defer { runtime.lock.unlock() }

        guard validExistingPayload(storedURL) != nil,
              let relativePath = relativePath(for: storedURL) else {
            return false
        }

        let date = now()
        guard let ledgerURL = resolvedLedgerURL(),
              loadSnapshotIfNeeded(ledgerURL: ledgerURL, at: date),
              var snapshot = runtime.snapshot else {
            return false
        }

        retryPendingUnlinks(in: &snapshot, ledgerURL: ledgerURL)
        guard !snapshot.quarantined.contains(messageID) else {
            return false
        }
        // Reject cross-ID path reuse or pending-unlink path collision.
        if snapshot.records.contains(where: { otherID, record in
            if record.pendingUnlinkPaths?.contains(relativePath) == true {
                return true
            }
            return otherID != messageID && record.relativePath == relativePath
        }) {
            return false
        }
        if let existing = snapshot.records[messageID],
           existing.kind == .tombstone,
           (!isExpired(existing.recordedAt, at: date)
               || !(existing.pendingUnlinkPaths ?? []).isEmpty) {
            return false
        }
        if snapshot.records[messageID]?.kind != .accepted,
           snapshot.records.values.lazy.filter({ $0.kind == .accepted }).count >= capacity {
            return false
        }

        var updated = snapshot
        updated.records[messageID] = ReceiptRecord(
            kind: .accepted,
            relativePath: relativePath,
            pendingUnlinkPaths: nil,
            recordedAt: date
        )
        guard persist(updated, to: ledgerURL) else {
            return false
        }
        runtime.snapshot = updated
        return true
    }

    /// Commits explicit deletion for the stable IDs in `messageIDs` in a single
    /// snapshot write, then unlinks the payloads those IDs own.
    ///
    /// Each ID is decided on its own, so no ID can hold back another one's
    /// payload. An ID that owns no payload is still tombstoned: there is
    /// nothing to unlink, and a sender retry must not bring it back. A path in
    /// `payloadRelativePaths` comes from the message row; it is unlinked only
    /// when it is a safe target that no other ID owns.
    ///
    /// Returns `false` when any ID could not be tombstoned durably. The IDs
    /// that could be are committed all the same.
    func recordDeleted(
        messageIDs: [String],
        payloadRelativePaths: [String: String] = [:]
    ) -> Bool {
        let stableIDs = Array(
            Set(messageIDs.filter(PrivateMediaMessageIdentity.isStableID))
        ).sorted()
        guard !stableIDs.isEmpty else { return true }
        guard stableIDs.count <= capacity else {
            // One snapshot keeps at most `capacity` new tombstones, so a
            // larger batch is committed in slices instead of being refused.
            var committedEverySlice = true
            for start in stride(from: 0, to: stableIDs.count, by: capacity) {
                let slice = Array(stableIDs[start..<min(start + capacity, stableIDs.count)])
                if !recordDeleted(messageIDs: slice, payloadRelativePaths: payloadRelativePaths) {
                    committedEverySlice = false
                }
            }
            return committedEverySlice
        }

        runtime.lock.lock()
        defer { runtime.lock.unlock() }

        let date = now()
        guard let ledgerURL = resolvedLedgerURL(),
              loadSnapshotIfNeeded(ledgerURL: ledgerURL, at: date),
              var snapshot = runtime.snapshot else {
            return false
        }

        retryPendingUnlinks(in: &snapshot, ledgerURL: ledgerURL)

        let newIDs = stableIDs.filter { messageID in
            if let current = snapshot.records[messageID],
               current.kind == .tombstone,
               (!isExpired(current.recordedAt, at: date)
                   || !(current.pendingUnlinkPaths ?? []).isEmpty) {
                return false
            }
            return true
        }
        guard !newIDs.isEmpty else { return true }

        let stableIDSet = Set(stableIDs)
        var otherOwnedPaths = Set<String>()
        for (otherID, record) in snapshot.records where !stableIDSet.contains(otherID) {
            if let path = record.relativePath {
                otherOwnedPaths.insert(path)
            }
            if let pending = record.pendingUnlinkPaths {
                otherOwnedPaths.formUnion(pending)
            }
        }
        func mayUnlink(_ relativePath: String) -> Bool {
            isSafeDeletionTarget(relativePath: relativePath)
                && !otherOwnedPaths.contains(relativePath)
        }
        var updated = snapshot
        var committedIDs: [String] = []
        for messageID in newIDs {
            let ownPath = snapshot.records[messageID]?.relativePath
            if let ownPath, !mayUnlink(ownPath) {
                // The receipt's own payload has to go with its tombstone. Keep
                // the receipt and report this ID; the others still commit.
                SecureLogger.warning("⚠️ Cannot delete a private-media payload yet; keeping its receipt", category: .media)
                continue
            }
            var relativePaths = [ownPath].compactMap { $0 }
            if let rowPath = payloadRelativePaths[messageID], rowPath != ownPath {
                if mayUnlink(rowPath) {
                    relativePaths.append(rowPath)
                } else {
                    SecureLogger.warning("⚠️ Ignoring a private-media deletion path that its message does not own", category: .media)
                }
            }

            updated.records[messageID] = ReceiptRecord(
                kind: .tombstone,
                relativePath: nil,
                pendingUnlinkPaths: relativePaths.isEmpty ? nil : relativePaths.sorted(),
                recordedAt: date
            )
            // A committed explicit deletion outranks quarantine.
            updated.quarantined.remove(messageID)
            committedIDs.append(messageID)
        }
        guard !committedIDs.isEmpty else { return false }

        // Enforce tombstone capacity by evicting oldest tombstones outside this batch.
        enforceTombstoneCapacity(in: &updated, preserving: stableIDSet)

        // Single atomic write commits every deletion decided above.
        guard persist(updated, to: ledgerURL) else {
            return false
        }
        runtime.snapshot = updated
        runtime.pendingUnlinkMessageIDs.formUnion(committedIDs)
        retryPendingUnlinks(in: &updated, ledgerURL: ledgerURL)
        return committedIDs.count == newIDs.count
    }

    func recordDeleted(messageID: String) -> Bool {
        guard PrivateMediaMessageIdentity.isStableID(messageID) else {
            return false
        }
        return recordDeleted(messageIDs: [messageID])
    }

    /// Returns whether `relativePath` is owned by an accepted receipt or a
    /// pending tombstone unlink, or `nil` when the ledger cannot be read.
    func isPayloadOwned(relativePath: String) -> Bool? {
        runtime.lock.lock()
        defer { runtime.lock.unlock() }

        let date = now()
        guard let ledgerURL = resolvedLedgerURL(),
              loadSnapshotIfNeeded(ledgerURL: ledgerURL, at: date),
              var snapshot = runtime.snapshot else {
            return nil
        }

        retryPendingUnlinks(in: &snapshot, ledgerURL: ledgerURL)
        return snapshot.records.values.contains { record in
            record.relativePath == relativePath
                || (record.pendingUnlinkPaths?.contains(relativePath) == true)
        }
    }

    /// Returns the full set of relative paths currently owned by accepted
    /// receipts or pending tombstone unlinks in a single O(R) locked pass, or
    /// `nil` when the ledger cannot be read (so callers fail closed).
    func ownedPayloadRelativePaths() -> Set<String>? {
        runtime.lock.lock()
        defer { runtime.lock.unlock() }

        let date = now()
        guard let ledgerURL = resolvedLedgerURL(),
              loadSnapshotIfNeeded(ledgerURL: ledgerURL, at: date),
              var snapshot = runtime.snapshot else {
            return nil
        }

        retryPendingUnlinks(in: &snapshot, ledgerURL: ledgerURL)
        var owned = Set<String>()
        owned.reserveCapacity(snapshot.records.count)
        for record in snapshot.records.values {
            if let path = record.relativePath {
                owned.insert(path)
            }
            if let pending = record.pendingUnlinkPaths {
                for path in pending {
                    owned.insert(path)
                }
            }
        }
        return owned
    }

    // MARK: - Loading & Legacy Migration

    private func loadSnapshotIfNeeded(ledgerURL: URL, at date: Date) -> Bool {
        if runtime.snapshot != nil { return true }
        guard persistenceEnabledProvider() else {
            removePersistedLedgerIfPresent(at: ledgerURL)
            if let legacyDirectory = resolvedLegacyReceiptDirectory(),
               fileManager.fileExists(atPath: legacyDirectory.path) {
                try? fileManager.removeItem(at: legacyDirectory)
            }
            runtime.snapshot = LedgerSnapshot()
            return true
        }

        var snapshot: LedgerSnapshot
        var needsPersist = false

        if fileManager.fileExists(atPath: ledgerURL.path) {
            do {
                let data = try dataReader?(ledgerURL) ?? Data(contentsOf: ledgerURL)
                let decoded = try JSONDecoder().decode(LedgerSnapshot.self, from: data)
                guard decoded.version == Self.currentVersion else {
                    SecureLogger.error(
                        "❌ Unsupported private-media receipt ledger version \(decoded.version)",
                        category: .media
                    )
                    return false
                }
                snapshot = decoded
                if quarantineInvalidRecords(in: &snapshot) {
                    needsPersist = true
                }
            } catch {
                SecureLogger.error("❌ Failed to read private-media receipt ledger: \(error)", category: .media)
                return false
            }
        } else if let legacyDirectory = resolvedLegacyReceiptDirectory(),
                  fileManager.fileExists(atPath: legacyDirectory.path) {
            guard let migrated = migrateLegacyDirectory(legacyDirectory) else {
                return false
            }
            snapshot = migrated
            needsPersist = true
        } else {
            snapshot = LedgerSnapshot()
        }

        if pruneExpiredAndOverflow(in: &snapshot, at: date) {
            needsPersist = true
        }

        if needsPersist {
            guard persist(snapshot, to: ledgerURL) else {
                return false
            }
            if let legacyDirectory = resolvedLegacyReceiptDirectory(),
               fileManager.fileExists(atPath: legacyDirectory.path) {
                try? fileManager.removeItem(at: legacyDirectory)
            }
        }

        runtime.snapshot = snapshot
        runtime.pendingUnlinkMessageIDs = Set(snapshot.records.compactMap { id, record in
            record.kind == .tombstone && !(record.pendingUnlinkPaths ?? []).isEmpty ? id : nil
        })
        retryPendingUnlinks(in: &snapshot, ledgerURL: ledgerURL)
        return true
    }

    /// One-time migration from the pre-consolidation per-ID receipt directory
    /// and `.deletion-journal.json` into a single `LedgerSnapshot`.
    private func migrateLegacyDirectory(_ directory: URL) -> LedgerSnapshot? {
        let urls: [URL]
        do {
            urls = try fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: []
            )
        } catch {
            SecureLogger.error("❌ Failed to enumerate legacy private-media receipts: \(error)", category: .media)
            return nil
        }

        var snapshot = LedgerSnapshot()

        for url in urls {
            if url.pathExtension == Self.legacyQuarantinePathExtension {
                let messageID = url
                    .deletingPathExtension()
                    .deletingPathExtension()
                    .lastPathComponent
                if PrivateMediaMessageIdentity.isStableID(messageID) {
                    snapshot.quarantined.insert(messageID)
                }
                continue
            }
            guard url.pathExtension == "json",
                  url.lastPathComponent != Self.legacyDeletionJournalFileName else {
                continue
            }
            let messageID = url.deletingPathExtension().lastPathComponent
            guard PrivateMediaMessageIdentity.isStableID(messageID) else {
                continue
            }
            do {
                let data = try dataReader?(url) ?? Data(contentsOf: url)
                let legacy = try JSONDecoder().decode(LegacyReceiptRecord.self, from: data)
                let migrated: ReceiptRecord
                switch legacy.kind {
                case .accepted:
                    guard let path = legacy.relativePath,
                          candidatePayload(relativePath: path) != nil else {
                        snapshot.quarantined.insert(messageID)
                        continue
                    }
                    migrated = ReceiptRecord(
                        kind: .accepted,
                        relativePath: path,
                        pendingUnlinkPaths: nil,
                        recordedAt: legacy.recordedAt
                    )
                case .tombstone:
                    if let path = legacy.relativePath,
                       candidatePayload(relativePath: path) == nil {
                        snapshot.quarantined.insert(messageID)
                        continue
                    }
                    // Pre-journal pathful tombstones carried ambiguous basenames;
                    // drop the path without unlinking any current file.
                    migrated = ReceiptRecord(
                        kind: .tombstone,
                        relativePath: nil,
                        pendingUnlinkPaths: nil,
                        recordedAt: legacy.recordedAt
                    )
                }
                snapshot.records[messageID] = migrated
            } catch {
                snapshot.quarantined.insert(messageID)
            }
        }

        let journalURL = directory.appendingPathComponent(
            Self.legacyDeletionJournalFileName,
            isDirectory: false
        )
        if fileManager.fileExists(atPath: journalURL.path) {
            do {
                let data = try dataReader?(journalURL) ?? Data(contentsOf: journalURL)
                let journal = try JSONDecoder().decode(LegacyDeletionJournal.self, from: data)
                guard journal.version == 1,
                      journal.entries.count <= capacity,
                      journal.entries.allSatisfy({ id, entry in
                          PrivateMediaMessageIdentity.isStableID(id)
                              && !entry.relativePaths.isEmpty
                              && entry.relativePaths.count <= Self.maximumDeletionPathsPerMessage
                              && Set(entry.relativePaths).count == entry.relativePaths.count
                              && entry.relativePaths.allSatisfy { candidatePayload(relativePath: $0) != nil }
                      }) else {
                    SecureLogger.error("❌ Invalid legacy private-media deletion journal", category: .media)
                    return nil
                }
                for (messageID, entry) in journal.entries {
                    // Committed journal deletion outranks quarantine.
                    snapshot.quarantined.remove(messageID)
                    snapshot.records[messageID] = ReceiptRecord(
                        kind: .tombstone,
                        relativePath: nil,
                        pendingUnlinkPaths: entry.relativePaths,
                        recordedAt: entry.recordedAt
                    )
                }
            } catch {
                SecureLogger.error("❌ Failed to read legacy private-media deletion journal: \(error)", category: .media)
                return nil
            }
        }

        for id in snapshot.quarantined {
            snapshot.records.removeValue(forKey: id)
        }
        return snapshot
    }

    // MARK: - Maintenance & Persistence

    private func retryPendingUnlinks(in snapshot: inout LedgerSnapshot, ledgerURL: URL) {
        guard !runtime.pendingUnlinkMessageIDs.isEmpty else { return }
        var changed = false
        var stillPending = Set<String>()
        for messageID in runtime.pendingUnlinkMessageIDs {
            guard var record = snapshot.records[messageID],
                  record.kind == .tombstone,
                  let paths = record.pendingUnlinkPaths,
                  !paths.isEmpty else {
                continue
            }
            let remaining = paths.filter { !removePayload(atRelativePath: $0) }
            if !remaining.isEmpty {
                stillPending.insert(messageID)
            }
            if remaining != paths {
                record.pendingUnlinkPaths = remaining.isEmpty ? nil : remaining
                snapshot.records[messageID] = record
                changed = true
            }
        }
        if changed {
            if persist(snapshot, to: ledgerURL) {
                runtime.snapshot = snapshot
                runtime.pendingUnlinkMessageIDs = stillPending
            }
        } else {
            runtime.pendingUnlinkMessageIDs = stillPending
        }
    }

    private func pruneExpiredAndOverflow(in snapshot: inout LedgerSnapshot, at date: Date) -> Bool {
        var changed = false
        var expiredIDs: [String] = []
        for (messageID, record) in snapshot.records {
            // Check expiry BEFORE touching the filesystem via `existingPayload`
            // so unexpired accepted records incur zero `stat()` / URL canonicalization.
            guard isExpired(record.recordedAt, at: date) else { continue }
            let hasPendingUnlinks = !(record.pendingUnlinkPaths ?? []).isEmpty
            guard !hasPendingUnlinks else { continue }
            let retainsAccepted = record.kind == .accepted
                && record.relativePath.flatMap(existingPayload) != nil
            if !retainsAccepted {
                expiredIDs.append(messageID)
            }
        }
        for messageID in expiredIDs {
            snapshot.records.removeValue(forKey: messageID)
            changed = true
        }

        var acceptedCount = 0
        var tombstoneCount = 0
        for record in snapshot.records.values {
            if record.kind == .accepted { acceptedCount += 1 }
            else { tombstoneCount += 1 }
        }
        for (kind, count) in [(ReceiptRecord.Kind.accepted, acceptedCount), (.tombstone, tombstoneCount)] {
            let overflow = count - capacity
            guard overflow > 0 else { continue }
            let eligible = snapshot.records.filter { _, record in
                guard record.kind == kind else { return false }
                if kind == .accepted {
                    return record.relativePath.flatMap(existingPayload) == nil
                }
                return (record.pendingUnlinkPaths ?? []).isEmpty
            }
            let victims = eligible.sorted { lhs, rhs in
                lhs.value.recordedAt == rhs.value.recordedAt
                    ? lhs.key < rhs.key
                    : lhs.value.recordedAt < rhs.value.recordedAt
            }.prefix(overflow).map(\.key)
            for victim in victims {
                snapshot.records.removeValue(forKey: victim)
                changed = true
            }
        }
        return changed
    }

    private func enforceTombstoneCapacity(
        in snapshot: inout LedgerSnapshot,
        preserving preservedIDs: Set<String>
    ) {
        let tombstones = snapshot.records.filter { $0.value.kind == .tombstone }
        let overflow = tombstones.count - capacity
        guard overflow > 0 else { return }
        let victims = tombstones
            .filter { !preservedIDs.contains($0.key) && ($0.value.pendingUnlinkPaths ?? []).isEmpty }
            .sorted { lhs, rhs in
                lhs.value.recordedAt == rhs.value.recordedAt
                    ? lhs.key < rhs.key
                    : lhs.value.recordedAt < rhs.value.recordedAt
            }
            .prefix(overflow)
            .map(\.key)
        for victim in victims {
            snapshot.records.removeValue(forKey: victim)
        }
    }

    /// Moves every record that fails validation into `quarantined`, so only
    /// its ID stays fail-closed. Entries whose key is not a stable ID are
    /// dropped, because no lookup can reach them. Returns whether the
    /// snapshot changed.
    private func quarantineInvalidRecords(in snapshot: inout LedgerSnapshot) -> Bool {
        var changed = false
        let quarantinedBefore = snapshot.quarantined.count
        if quarantinedBefore > 0 {
            snapshot.quarantined = snapshot.quarantined.filter(PrivateMediaMessageIdentity.isStableID)
            if snapshot.quarantined.count != quarantinedBefore {
                changed = true
            }
        }
        var invalidRecords: [(id: String, isStable: Bool)] = []
        for (id, record) in snapshot.records {
            let isStable = PrivateMediaMessageIdentity.isStableID(id)
            if isStable, isValid(record) { continue }
            invalidRecords.append((id, isStable))
        }
        if !invalidRecords.isEmpty {
            changed = true
            for entry in invalidRecords {
                snapshot.records.removeValue(forKey: entry.id)
                if entry.isStable {
                    snapshot.quarantined.insert(entry.id)
                }
            }
        }
        guard changed else { return false }
        SecureLogger.warning(
            "⚠️ Quarantined \(invalidRecords.count) invalid private-media receipt record(s)",
            category: .media
        )
        return true
    }

    private func isValid(_ record: ReceiptRecord) -> Bool {
        switch record.kind {
        case .accepted:
            guard let path = record.relativePath else { return false }
            return candidatePayload(relativePath: path) != nil
                && record.pendingUnlinkPaths == nil
        case .tombstone:
            guard record.relativePath == nil else { return false }
            guard let pending = record.pendingUnlinkPaths else { return true }
            return pending.count <= Self.maximumDeletionPathsPerMessage
                && pending.allSatisfy { candidatePayload(relativePath: $0) != nil }
        }
    }

    private func isExpired(_ recordedAt: Date, at date: Date) -> Bool {
        date.timeIntervalSince(recordedAt) > ttl
    }

    private func persist(_ snapshot: LedgerSnapshot, to ledgerURL: URL) -> Bool {
        guard persistenceEnabledProvider() else {
            removePersistedLedgerIfPresent(at: ledgerURL)
            return true
        }
        return writeLedger(snapshot, to: ledgerURL)
    }

    private func writeLedger(_ snapshot: LedgerSnapshot, to ledgerURL: URL) -> Bool {
        do {
            let parentDir = ledgerURL.deletingLastPathComponent()
            try BLEIncomingFileStore.createProtectedDirectory(
                at: parentDir,
                fileManager: fileManager
            )
            let data = try JSONEncoder().encode(snapshot)
            try dataWriter(data, ledgerURL, BLEIncomingFileStore.mediaWriteOptions)
            AppSupportFileStore.excludeFromBackup(ledgerURL)
            return true
        } catch {
            SecureLogger.error("❌ Failed to persist private-media receipt ledger: \(error)", category: .media)
            return false
        }
    }

    private func removePersistedLedgerIfPresent(at ledgerURL: URL) {
        guard fileManager.fileExists(atPath: ledgerURL.path) else { return }
        do {
            try fileManager.removeItem(at: ledgerURL)
        } catch {
            SecureLogger.warning("⚠️ Failed to remove unpersisted private-media receipt ledger: \(error)", category: .media)
        }
    }

    // MARK: - Path Validation & Payload Unlink

    @discardableResult
    private func removePayload(atRelativePath relativePath: String) -> Bool {
        guard let payload = candidatePayload(relativePath: relativePath),
              fileManager.fileExists(atPath: payload.path) else {
            return true
        }
        guard (try? payload.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            SecureLogger.warning("⚠️ Refusing to remove non-file private-media payload", category: .media)
            return false
        }
        do {
            try payloadRemover(payload)
            return !fileManager.fileExists(atPath: payload.path)
        } catch {
            SecureLogger.warning("⚠️ Failed to remove explicitly deleted private media: \(error)", category: .media)
            return false
        }
    }

    private func isSafeDeletionTarget(relativePath: String) -> Bool {
        guard let payload = candidatePayload(relativePath: relativePath) else {
            return false
        }
        guard fileManager.fileExists(atPath: payload.path) else {
            return true
        }
        return (try? payload.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private func validExistingPayload(_ url: URL) -> URL? {
        let standardized = url.standardized
        guard isInsideIncomingMediaDirectory(standardized) else {
            return nil
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: standardized.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }
        return standardized
    }

    private func relativePath(for url: URL) -> String? {
        guard (try? filesDirectory()) != nil,
              let canonicalRoot = runtime.cachedCanonicalFilesRootPath else {
            return nil
        }
        let prefix = canonicalRoot + "/"
        let canonicalPath = BLEIncomingFileStore.canonicalFileURL(
            for: url,
            fileManager: fileManager
        ).path
        guard canonicalPath.hasPrefix(prefix) else { return nil }
        let relativePath = String(canonicalPath.dropFirst(prefix.count))
        return relativePath.isEmpty ? nil : relativePath
    }

    private func existingPayload(relativePath: String) -> URL? {
        guard let candidate = candidatePayload(relativePath: relativePath) else {
            return nil
        }
        return validExistingPayload(candidate)
    }

    private func candidatePayload(relativePath: String) -> URL? {
        guard !relativePath.isEmpty,
              let filesRoot = try? filesDirectory() else {
            return nil
        }
        let candidate = filesRoot
            .appendingPathComponent(relativePath, isDirectory: false)
            .standardized
        guard isInsideIncomingMediaDirectory(candidate) else { return nil }
        return candidate
    }

    private func isInsideIncomingMediaDirectory(_ url: URL) -> Bool {
        guard (try? filesDirectory()) != nil else {
            return false
        }
        let parentPath = BLEIncomingFileStore.canonicalFileURL(
            for: url.standardized.deletingLastPathComponent(),
            fileManager: fileManager
        ).path
        return runtime.cachedIncomingDirectoryPaths.contains(parentPath)
    }

    private func resolvedLedgerURL() -> URL? {
        try? filesDirectory().appendingPathComponent(Self.ledgerFileName, isDirectory: false)
    }

    private func resolvedLegacyReceiptDirectory() -> URL? {
        try? filesDirectory().appendingPathComponent(Self.legacyReceiptDirectoryName, isDirectory: true)
    }

    private func filesDirectory() throws -> URL {
        if let cached = runtime.cachedFilesRoot {
            return cached
        }
        let files = try BLEIncomingFileStore.createMediaDirectoryTree(
            in: baseDirectory,
            fileManager: fileManager
        )
        let standardizedFiles = files.standardized
        let canonicalRoot = BLEIncomingFileStore.canonicalFileURL(
            for: standardizedFiles,
            fileManager: fileManager
        )
        runtime.cachedFilesRoot = standardizedFiles
        runtime.cachedCanonicalFilesRootPath = canonicalRoot.path
        runtime.cachedIncomingDirectoryPaths = Set([
            "voicenotes/incoming",
            "images/incoming",
            "files/incoming"
        ].map {
            BLEIncomingFileStore.canonicalFileURL(
                for: standardizedFiles.appendingPathComponent($0, isDirectory: true),
                fileManager: fileManager
            ).path
        })
        return standardizedFiles
    }
}
