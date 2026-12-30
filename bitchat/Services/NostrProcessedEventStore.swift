//
// NostrProcessedEventStore.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import Foundation

/// Disk persistence for processed private-envelope event IDs. BitChat
/// randomizes envelope timestamps, so DM subscriptions must look back
/// generously (24h)
/// and relays redeliver the same events on every launch — without a
/// cross-launch record, each relaunch reprocesses old PMs and acks
/// (re-sent DELIVERED bursts, "delivered ack for unknown mid" noise).
///
/// Contents are event IDs already visible to every relay, so
/// until-first-unlock file protection is the right at-rest posture — the
/// file must also load during a locked-background restoration relaunch.
/// Wiped on panic via the dedup service's clear paths.
final class NostrProcessedEventStore: @unchecked Sendable {
    private enum LoadResult {
        case loaded([String])
        case transientError
    }

    private let fileStore: AppSupportFileStore
    private let saveEventIDs: (([String]) throws -> Void)?
    private let readData: (URL) throws -> Data
    // All file access is serialized here: appends are read-modify-write, and
    // overlapping debounced flushes would otherwise race and drop IDs.
    private let ioQueue = DispatchQueue(label: "chat.bitchat.nostr-processed-events", qos: .utility)

    private var cachedIDs: [String]?
    private var cachedKnown: Set<String> = []
    private var deferredIDs: [String] = []
    private var deferredKnown: Set<String> = []
    private var deferredCap = 0
    /// Tracks whether the on-disk file is already in append-only newline format
    /// and how many total lines have been written so compaction runs only at `2 * cap`.
    private var isAppendLogOnDisk = false
    private var onDiskLineCount = 0

    init(
        fileURL: URL? = nil,
        saveEventIDs: (([String]) throws -> Void)? = nil,
        readData: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) }
    ) {
        self.fileStore = AppSupportFileStore(
            fileURL: fileURL,
            subdirectory: "nostr",
            fileName: "processed-events.json",
            protection: .untilFirstUserAuthentication
        )
        self.saveEventIDs = saveEventIDs
        self.readData = readData
    }

    struct AsyncLoadResult: Sendable {
        let eventIDs: [String]
        let didFailTransiently: Bool
    }

    #if DEBUG
    /// Processed event IDs, oldest first (insertion order).
    func load() -> [String] {
        ioQueue.sync {
            loadAndFlushOutcomeLocked().eventIDs
        }
    }
    #endif

    /// Loads processed event IDs asynchronously on the utility I/O queue,
    /// also reporting whether a transient read error occurred.
    func loadAsyncOutcome(completion: @escaping @Sendable (AsyncLoadResult) -> Void) {
        ioQueue.async { [self] in
            completion(loadAndFlushOutcomeLocked())
        }
    }

    /// Loads processed event IDs asynchronously on the utility I/O queue so
    /// cold launch does not block the main actor on disk I/O + JSON decoding.
    func loadAsync(completion: @escaping @Sendable ([String]) -> Void) {
        loadAsyncOutcome { outcome in
            completion(outcome.eventIDs)
        }
    }

    /// Merge new IDs onto the persisted record, oldest-first, trimming from
    /// the front past `cap`. Append-merge (not snapshot-overwrite) so the
    /// in-memory cache being cleared transiently (channel switches) can
    /// never shrink the on-disk record.
    func append(_ newIDs: [String], cap: Int) {
        guard !newIDs.isEmpty, cap > 0 else { return }
        ioQueue.async { [self] in
            switch loadBaseLocked() {
            case .transientError:
                // Never overwrite an unreadable durable file with an empty
                // baseline; hold new IDs until the file becomes readable.
                recordDeferredLocked(newIDs, cap: cap)
            case .loaded(let existing):
                _ = mergeAndSaveLocked(base: existing, additionalIDs: newIDs, cap: cap)
            }
        }
    }

    /// Returns `true` only when the persisted record is confirmed absent.
    @discardableResult
    func wipe() -> Bool {
        ioQueue.sync {
            cachedIDs = []
            cachedKnown.removeAll()
            isAppendLogOnDisk = false
            onDiskLineCount = 0
            clearDeferredLocked()
            return fileStore.removeVerifyingAbsence()
        }
    }

    private func clearDeferredLocked() {
        deferredIDs.removeAll()
        deferredKnown.removeAll()
        deferredCap = 0
    }

    private static func trim(_ ids: inout [String], known: inout Set<String>, to cap: Int) {
        guard ids.count > cap else { return }
        let overflow = ids.count - cap
        for evicted in ids.prefix(overflow) {
            known.remove(evicted)
        }
        ids.removeFirst(overflow)
    }

    private func loadAndFlushOutcomeLocked() -> AsyncLoadResult {
        switch loadBaseLocked() {
        case .loaded(let ids):
            guard !deferredIDs.isEmpty else {
                return AsyncLoadResult(eventIDs: ids, didFailTransiently: false)
            }
            return AsyncLoadResult(
                eventIDs: mergeAndSaveLocked(base: ids, additionalIDs: [], cap: deferredCap),
                didFailTransiently: false
            )
        case .transientError:
            return AsyncLoadResult(eventIDs: [], didFailTransiently: true)
        }
    }

    private func recordDeferredLocked(_ ids: [String], cap: Int) {
        guard cap > 0 else {
            clearDeferredLocked()
            return
        }
        deferredCap = cap
        for id in ids where !cachedKnown.contains(id) && deferredKnown.insert(id).inserted {
            deferredIDs.append(id)
        }
        Self.trim(&deferredIDs, known: &deferredKnown, to: cap)
    }

    private func mergeAndSaveLocked(base: [String], additionalIDs: [String], cap: Int) -> [String] {
        guard cap > 0 else { return base }
        var candidate = base
        var candidateKnown = cachedKnown
        var newlyAdded: [String] = []
        for id in deferredIDs + additionalIDs where candidateKnown.insert(id).inserted {
            candidate.append(id)
            newlyAdded.append(id)
        }
        guard !newlyAdded.isEmpty else {
            clearDeferredLocked()
            return base
        }
        Self.trim(&candidate, known: &candidateKnown, to: cap)
        if saveLocked(candidate, newlyAdded: newlyAdded, cap: cap) {
            cachedIDs = candidate
            cachedKnown = candidateKnown
            clearDeferredLocked()
            return candidate
        }
        // Keep cachedIDs/cachedKnown matching confirmed disk state and prune
        // any previously deferred IDs that were already present on disk.
        let unsaved = deferredIDs + additionalIDs
        clearDeferredLocked()
        recordDeferredLocked(unsaved, cap: cap)
        return base
    }

    private func loadBaseLocked() -> LoadResult {
        if let cachedIDs {
            return .loaded(cachedIDs)
        }
        guard let fileURL = fileStore.fileURL else {
            cachedIDs = []
            cachedKnown = []
            isAppendLogOnDisk = false
            onDiskLineCount = 0
            return .loaded([])
        }
        let data: Data
        do {
            data = try readData(fileURL)
        } catch {
            if AppSupportFileStore.isMissingFileError(error) {
                cachedIDs = []
                cachedKnown = []
                isAppendLogOnDisk = false
                onDiskLineCount = 0
                return .loaded([])
            }
            // Leave cache uninitialized so later loads/appends recover the
            // durable record once file protection or transient I/O clears.
            return .transientError
        }
        let firstNonWhitespace = data.first { $0 != 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }
        if firstNonWhitespace == 0x5B { // '[' — legacy JSON array format
            guard let ids = try? JSONDecoder().decode([String].self, from: data) else {
                cachedIDs = []
                cachedKnown = []
                isAppendLogOnDisk = false
                onDiskLineCount = 0
                return .loaded([])
            }
            cachedIDs = ids
            cachedKnown = Set(ids)
            isAppendLogOnDisk = false
            onDiskLineCount = ids.count
            return .loaded(ids)
        }
        // Append-only newline-delimited ID log format
        var ids: [String] = []
        var known = Set<String>()
        var rawLines = 0
        // Each record ends at a newline. An append that was cut short leaves
        // no final newline, so drop that last record: it can be a partial ID.
        let recordsEnd = data.lastIndex(of: 0x0A).map { $0 + 1 } ?? data.startIndex
        let records = data[..<recordsEnd]
        var isDamaged = recordsEnd != data.endIndex
        if let text = String(bytes: records, encoding: .utf8) {
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
                rawLines += 1
                let line = rawLine.last == "\r" ? rawLine.dropLast() : rawLine
                guard !line.isEmpty else { continue }
                let id = String(line)
                if known.insert(id).inserted {
                    ids.append(id)
                }
            }
        } else {
            // Some bytes are not valid UTF-8. Decode line by line and keep
            // every record that is intact.
            isDamaged = true
            for rawLine in records.split(separator: 0x0A, omittingEmptySubsequences: true) {
                rawLines += 1
                guard let id = String(bytes: rawLine, encoding: .utf8) else { continue }
                if known.insert(id).inserted {
                    ids.append(id)
                }
            }
        }
        cachedIDs = ids
        cachedKnown = known
        // Never append to a damaged log: the next save rewrites the whole file.
        isAppendLogOnDisk = !isDamaged
        onDiskLineCount = rawLines
        return .loaded(ids)
    }

    private func saveLocked(_ eventIDs: [String], newlyAdded: [String], cap: Int) -> Bool {
        guard !eventIDs.isEmpty else { return true }
        do {
            if let saveEventIDs {
                try saveEventIDs(eventIDs)
                return true
            }
            guard let fileURL = fileStore.fileURL else { return true }
            let canAppendOnly = isAppendLogOnDisk
                && !newlyAdded.isEmpty
                && (onDiskLineCount + newlyAdded.count) <= max(cap * 2, cap + 64)
                && newlyAdded.allSatisfy({ !$0.contains("\n") && !$0.contains("\r") })
            if canAppendOnly, FileManager.default.fileExists(atPath: fileURL.path) {
                var chunk = Data()
                chunk.reserveCapacity(newlyAdded.count * 66)
                for id in newlyAdded {
                    chunk.append(contentsOf: id.utf8)
                    chunk.append(0x0A)
                }
                if appendBytes(chunk, to: fileURL) {
                    onDiskLineCount += newlyAdded.count
                    return true
                }
            }
            // Compact or migrate from legacy JSON to newline-delimited format atomically.
            if eventIDs.allSatisfy({ !$0.contains("\n") && !$0.contains("\r") }) {
                var payload = Data()
                payload.reserveCapacity(eventIDs.count * 66)
                for id in eventIDs {
                    payload.append(contentsOf: id.utf8)
                    payload.append(0x0A)
                }
                try fileStore.writeRaw(payload)
                isAppendLogOnDisk = true
                onDiskLineCount = eventIDs.count
                return true
            }
            try fileStore.saveJSON(eventIDs, isEmpty: false)
            isAppendLogOnDisk = false
            onDiskLineCount = eventIDs.count
            return true
        } catch {
            SecureLogger.error("Failed to persist processed Nostr events: \(error)", category: .nostr)
            return false
        }
    }

    private func appendBytes(_ data: Data, to fileURL: URL) -> Bool {
        let fd = open(fileURL.path, O_WRONLY | O_APPEND)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let written = write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
                remaining -= written
            }
            return true
        }
    }
}
