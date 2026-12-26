//
// NostrProcessedEventStore.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import Foundation
import os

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
/// Persistence is suppressed and any on-disk file is scrubbed in Stealth
/// Mode or when private history is set to RAM-only. As an intentional
/// privacy tradeoff, relaunching in those modes can replay recent Nostr
/// DMs within the 24h relay lookback window as unread with alerts and a
/// repeat DELIVERED ack rather than keeping processed envelope IDs on
/// disk. Wiped on panic via the dedup service's clear paths.
final class NostrProcessedEventStore: @unchecked Sendable {
    private enum LoadResult {
        case loaded([String])
        case transientError
    }

    private let defaults: UserDefaults
    let notificationCenter: NotificationCenter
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
    private var fileScrubPending = false
    private var lastPersistenceEnabled = true
    private var observers: [NSObjectProtocol] = []
    private let ramOnlyEpoch = OSAllocatedUnfairLock(initialState: UInt64(0))

    var isPersistenceEnabled: Bool { PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) }
    var currentRamOnlyEpoch: UInt64 { ramOnlyEpoch.withLock { $0 } }

    init(
        fileURL: URL? = nil,
        saveEventIDs: (([String]) throws -> Void)? = nil,
        readData: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) },
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        self.fileStore = AppSupportFileStore(
            fileURL: fileURL,
            subdirectory: "nostr",
            fileName: "processed-events.json",
            protection: .untilFirstUserAuthentication
        )
        self.saveEventIDs = saveEventIDs
        self.readData = readData
        ioQueue.suspend()
        observers = [
            notificationCenter.addObserver(forName: PrivacyModeSettings.didChangeNotification, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                let persistenceEnabled = self.isPersistenceEnabled
                if !persistenceEnabled {
                    self.ramOnlyEpoch.withLock { $0 &+= 1 }
                }
                self.ioQueue.async { self.handlePrivacyModeChangedLocked(persistenceEnabled: persistenceEnabled) }
            },
            notificationCenter.addObserver(forName: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.ioQueue.async { self.handleProtectedDataAvailableLocked() }
            }
        ]
        let initialPersistenceEnabled = PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
        self.lastPersistenceEnabled = initialPersistenceEnabled
        if !initialPersistenceEnabled {
            ioQueue.async { [self] in scrubForRamOnlyModeLocked() }
        }
        ioQueue.resume()
    }

    deinit {
        for observer in observers {
            notificationCenter.removeObserver(observer)
        }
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
    func append(_ newIDs: [String], cap: Int, expectedRamOnlyEpoch: UInt64? = nil) {
        guard !newIDs.isEmpty, cap > 0 else { return }
        ioQueue.async { [self] in
            if let expectedRamOnlyEpoch, currentRamOnlyEpoch != expectedRamOnlyEpoch {
                if !isPersistenceEnabled { handleRamOnlyModeLocked() }
                return
            }
            guard isPersistenceEnabled else {
                handleRamOnlyModeLocked()
                return
            }
            lastPersistenceEnabled = true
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

    func scrubIfPersistenceDisabled() {
        ioQueue.async { [self] in
            guard !isPersistenceEnabled else { return }
            handleRamOnlyModeLocked()
        }
    }

    func wipe() {
        ioQueue.sync {
            lastPersistenceEnabled = isPersistenceEnabled
            resetInMemoryStateLocked()
            removeDurableFileLocked()
        }
    }

    private func resetInMemoryStateLocked() {
        cachedIDs = []
        cachedKnown.removeAll()
        isAppendLogOnDisk = false
        onDiskLineCount = 0
        clearDeferredLocked()
    }

    private func scrubForRamOnlyModeLocked() {
        lastPersistenceEnabled = false
        resetInMemoryStateLocked()
        removeDurableFileLocked()
    }

    private func handleRamOnlyModeLocked() {
        if lastPersistenceEnabled || cachedIDs?.isEmpty != true || !deferredIDs.isEmpty || isAppendLogOnDisk {
            scrubForRamOnlyModeLocked()
        } else if fileScrubPending {
            removeDurableFileLocked()
        }
    }

    private func handlePrivacyModeChangedLocked(persistenceEnabled: Bool) {
        guard persistenceEnabled, isPersistenceEnabled else {
            scrubForRamOnlyModeLocked()
            return
        }
        lastPersistenceEnabled = true
        retryPendingWorkLocked(flushCleanDeferred: false)
    }

    private func handleProtectedDataAvailableLocked() {
        guard isPersistenceEnabled else {
            if fileScrubPending { removeDurableFileLocked() }
            return
        }
        retryPendingWorkLocked(flushCleanDeferred: true)
    }

    private func retryPendingWorkLocked(flushCleanDeferred: Bool) {
        if fileScrubPending {
            if !deferredIDs.isEmpty {
                _ = loadAndFlushOutcomeLocked()
            } else if (cachedIDs ?? []).isEmpty {
                removeDurableFileLocked()
            }
        } else if flushCleanDeferred, !deferredIDs.isEmpty {
            _ = loadAndFlushOutcomeLocked()
        }
    }

    private func removeDurableFileLocked() {
        guard let fileURL = fileStore.fileURL else {
            fileScrubPending = false
            return
        }
        fileStore.drainPendingWrites()
        do {
            try FileManager.default.removeItem(at: fileURL)
            fileScrubPending = false
        } catch {
            let isMissing = Self.isMissingFileOnRemove(error)
            fileScrubPending = !isMissing
            if !isMissing {
                SecureLogger.warning("Failed to scrub processed Nostr events: \(error)", category: .nostr)
            }
        }
    }

    private static func isMissingFileOnRemove(_ error: Error) -> Bool {
        if AppSupportFileStore.isMissingFileError(error) { return true }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError { return true }
        return (nsError.userInfo[NSUnderlyingErrorKey] as? Error).map(isMissingFileOnRemove) ?? false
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
        guard isPersistenceEnabled else {
            scrubForRamOnlyModeLocked()
            return AsyncLoadResult(eventIDs: [], didFailTransiently: false)
        }
        lastPersistenceEnabled = true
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
        if fileScrubPending {
            if (cachedIDs ?? []).isEmpty { removeDurableFileLocked() }
            return .loaded(cachedIDs ?? [])
        }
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
        if !data.isEmpty, let text = String(bytes: data, encoding: .utf8) {
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
                rawLines += 1
                let line = rawLine.last == "\r" ? rawLine.dropLast() : rawLine
                guard !line.isEmpty else { continue }
                let id = String(line)
                if known.insert(id).inserted {
                    ids.append(id)
                }
            }
        }
        cachedIDs = ids
        cachedKnown = known
        isAppendLogOnDisk = true
        onDiskLineCount = rawLines
        return .loaded(ids)
    }

    private func saveLocked(_ eventIDs: [String], newlyAdded: [String], cap: Int) -> Bool {
        guard !eventIDs.isEmpty else { return true }
        do {
            if let saveEventIDs {
                try saveEventIDs(eventIDs)
                fileScrubPending = false
                return true
            }
            guard let fileURL = fileStore.fileURL else { return true }
            let canAppendOnly = isAppendLogOnDisk
                && !fileScrubPending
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
                fileScrubPending = false
                return true
            }
            let encoded = try JSONEncoder().encode(eventIDs)
            try fileStore.writeRaw(encoded)
            isAppendLogOnDisk = false
            onDiskLineCount = eventIDs.count
            fileScrubPending = false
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
