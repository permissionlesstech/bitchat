//
// MessageDeduplicationService.swift
// bitchat
//
// Handles message deduplication using LRU caches.
// This is free and unencumbered software released into the public domain.
//

import Foundation

// MARK: - LRU Deduplication Cache

/// Generic LRU (Least Recently Used) cache for deduplication.
/// Uses an efficient O(1) lookup with periodic compaction.
/// Thread-safe via @MainActor - all callers are already on main actor.
@MainActor
final class LRUDeduplicationCache<Value> {
    private var cache: BoundedCache<String, Value>

    /// Creates a new bounded cache with the specified capacity.
    /// - Parameter capacity: Maximum number of entries before eviction
    init(capacity: Int) {
        self.cache = BoundedCache(capacity: capacity)
    }

    /// Number of active entries in the cache
    var count: Int { cache.count }

    /// Checks if a key exists in the cache
    func contains(_ key: String) -> Bool { cache.contains(key) }

    /// Gets the value for a key, or nil if not present
    func value(for key: String) -> Value? { cache.value(for: key) }

    /// Records a key-value pair, updating if exists or inserting if new
    func record(_ key: String, value: Value) {
        cache.set(key, value: value, refreshOrder: false)
    }

    /// Removes a specific key from the cache
    func remove(_ key: String) {
        cache.remove(key)
    }

    /// Clears all entries from the cache
    func clear() {
        cache.removeAll()
    }
}

// MARK: - Content Normalizer

/// Normalizes message content for near-duplicate detection.
enum ContentNormalizer {

    /// Maximum UTF-8 bytes normalized per reply header field (`quotedSender`, `quotedSnippet`)
    /// so crafted oversized reply headers cannot amplify main-actor work.
    private static let maxReplyHeaderFieldUTF8Bytes = TransportConfig.contentKeyPrefixLength * 4

    /// Regex to simplify HTTP URLs by stripping query strings and fragments
    private static let simplifyHTTPURL = SafeRegex.compile(
        "https?://[^\\s?#]+(?:[?#][^\\s]*)?",
        options: [.caseInsensitive]
    )

    /// Normalizes content for deduplication comparison.
    /// - Parameters:
    ///   - content: The raw message content
    ///   - prefixLength: Maximum characters to consider (default from TransportConfig)
    /// - Returns: A hash-based key for comparison
    static func normalizedKey(
        _ content: String,
        prefixLength: Int = TransportConfig.contentKeyPrefixLength
    ) -> String {
        if prefixLength >= TransportConfig.contentKeyPrefixLength,
           let reply = parseReplyParts(from: content) {
            let sender = normalizedText(
                boundedUTF8Prefix(reply.sender, maxBytes: maxReplyHeaderFieldUTF8Bytes),
                prefixLength: nil
            )
            let snippet = normalizedText(
                boundedUTF8Prefix(reply.snippet, maxBytes: maxReplyHeaderFieldUTF8Bytes),
                prefixLength: nil
            )
            let body = normalizedText(String(reply.body), prefixLength: prefixLength)
            if !sender.isEmpty, !snippet.isEmpty, !body.isEmpty {
                return formatReplyHashKey(
                    senderHash: sender.djb2(),
                    snippetHash: snippet.djb2(),
                    bodyHash: body.djb2()
                )
            }
        }

        let normalized = normalizedText(content, prefixLength: prefixLength)
        return formatHashKey(normalized.djb2())
    }

    private static func parseReplyParts(
        from content: String
    ) -> (sender: Substring, snippet: Substring, body: Substring)? {
        guard content.hasPrefix("> @"),
              content.utf8.contains(0x0A) else {
            return nil
        }
        let scalars = content.unicodeScalars
        let headerStart = scalars.index(scalars.startIndex, offsetBy: 3)
        guard let newlineIndex = scalars[headerStart...].firstIndex(of: "\n") else {
            return nil
        }
        let header = Substring(scalars[headerStart..<newlineIndex])
        guard header.utf8.contains(0x3A),
              let colonRange = header.range(of: ": ") else {
            return nil
        }
        let sender = trimmedSlice(header[..<colonRange.lowerBound], characterSet: .whitespacesAndNewlines)
        let snippet = trimmedSlice(header[colonRange.upperBound...], characterSet: .whitespacesAndNewlines)
        let bodyStart = scalars.index(after: newlineIndex)
        let body = trimmedSlice(Substring(scalars[bodyStart...]), characterSet: .whitespacesAndNewlines)
        guard !sender.isEmpty, !snippet.isEmpty, !body.isEmpty else {
            return nil
        }
        return (sender, snippet, body)
    }

    private static func trimmedSlice(
        _ text: Substring,
        characterSet: CharacterSet
    ) -> Substring {
        let scalars = text.unicodeScalars
        var start = scalars.startIndex
        while start < scalars.endIndex, characterSet.contains(scalars[start]) {
            start = scalars.index(after: start)
        }
        var end = scalars.endIndex
        while end > start {
            let prev = scalars.index(before: end)
            guard characterSet.contains(scalars[prev]) else { break }
            end = prev
        }
        return Substring(scalars[start..<end])
    }

    private static func boundedUTF8Prefix(_ text: Substring, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        let scalars = text.unicodeScalars
        var byteCount = 0
        var endIndex = scalars.startIndex
        while endIndex < scalars.endIndex {
            let scalarBytes = scalars[endIndex].utf8.count
            if byteCount + scalarBytes > maxBytes {
                break
            }
            byteCount += scalarBytes
            endIndex = scalars.index(after: endIndex)
        }
        return String(scalars[..<endIndex])
    }

    private static func normalizedText(_ text: String, prefixLength: Int?) -> String {
        // Lowercase for case-insensitive comparison
        let lowered = text.lowercased()

        // Fast path: skip NSString bridging + URL regex when no scheme separator is present
        let simplified: String
        if lowered.contains("://") {
            let ns = lowered as NSString
            let range = NSRange(location: 0, length: ns.length)
            var out = ""
            out.reserveCapacity(lowered.count)
            var last = 0
            for match in simplifyHTTPURL.matches(in: lowered, options: [], range: range) {
                if match.range.location > last {
                    out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
                }
                let url = ns.substring(with: match.range)
                if let queryIndex = url.firstIndex(where: { $0 == "?" || $0 == "#" }) {
                    out += url[..<queryIndex]
                } else {
                    out += url
                }
                last = match.range.location + match.range.length
            }
            if last < ns.length {
                out += ns.substring(with: NSRange(location: last, length: ns.length - last))
            }
            simplified = out
        } else {
            simplified = lowered
        }

        // Preserve exact Foundation boundary trimming (including U+200B), then
        // collapse interior whitespace over Unicode scalars (`\s+` parity without
        // compiling NSRegularExpression) before grapheme-cluster prefix truncation.
        let trimmed = simplified.trimmed
        var collapsedScalars = String.UnicodeScalarView()
        collapsedScalars.reserveCapacity(trimmed.unicodeScalars.count)
        var hasContent = false
        var pendingSpace = false
        for scalar in trimmed.unicodeScalars {
            if scalar.properties.isWhitespace {
                if hasContent {
                    pendingSpace = true
                }
                continue
            }
            if pendingSpace {
                collapsedScalars.append(" ")
                pendingSpace = false
            }
            collapsedScalars.append(scalar)
            hasContent = true
        }

        let collapsed = String(collapsedScalars)
        guard let prefixLength else {
            return collapsed
        }
        return prefixLength > 0 ? String(collapsed.prefix(prefixLength)) : ""
    }

    private static func formatHashKey(_ hash: UInt64) -> String {
        String(unsafeUninitializedCapacity: 18) { buffer in
            guard let dst = buffer.baseAddress else { return 0 }
            dst[0] = UInt8(ascii: "h")
            dst[1] = UInt8(ascii: ":")
            writeHex(hash, into: dst, offset: 2)
            return 18
        }
    }

    private static func formatReplyHashKey(
        senderHash: UInt64,
        snippetHash: UInt64,
        bodyHash: UInt64
    ) -> String {
        String(unsafeUninitializedCapacity: 52) { buffer in
            guard let dst = buffer.baseAddress else { return 0 }
            dst[0] = UInt8(ascii: "r")
            dst[1] = UInt8(ascii: ":")
            writeHex(senderHash, into: dst, offset: 2)
            dst[18] = UInt8(ascii: ":")
            writeHex(snippetHash, into: dst, offset: 19)
            dst[35] = UInt8(ascii: ":")
            writeHex(bodyHash, into: dst, offset: 36)
            return 52
        }
    }

    private static func writeHex(
        _ value: UInt64,
        into dst: UnsafeMutablePointer<UInt8>,
        offset: Int
    ) {
        var remaining = value
        var index = offset + 15
        while index >= offset {
            let nibble = UInt8(remaining & 0x0f)
            dst[index] = nibble < 10 ? nibble &+ 48 : nibble &+ 87
            remaining >>= 4
            index &-= 1
        }
    }
}

// MARK: - Message Deduplication Service

/// Service that manages message deduplication using LRU caches.
/// Provides separate caches for content-based dedup and Nostr event ID dedup.
/// Thread-safe via @MainActor - all callers are already on main actor.
@MainActor
final class MessageDeduplicationService {

    /// Cache for content-based near-duplicate detection
    private let contentCache: LRUDeduplicationCache<Date>

    /// Cache for persisted private-envelope (kind-1059) Nostr event ID deduplication.
    /// Survives geohash channel switches so old DMs are never reprocessed/re-notified.
    private let nostrEventCache: LRUDeduplicationCache<Bool>

    /// Cache for ephemeral geohash (kind-20000/20001) Nostr event ID deduplication.
    /// Cleared on geohash channel switches without disturbing private DM dedup.
    private let ephemeralNostrEventCache: LRUDeduplicationCache<Bool>

    /// Optional cross-launch persistence for the Nostr event cache. BitChat
    /// randomizes private-envelope timestamps, so DM subscriptions look back 24h and
    /// relays redeliver the same events on every launch; without this record
    /// each relaunch reprocesses old PMs and acks. Nil (tests, macOS callers
    /// that don't opt in) keeps the cache purely in-memory.
    private let nostrEventStore: NostrProcessedEventStore?
    private let nostrEventCapacity: Int
    private let persistDebounceNanoseconds: UInt64
    private var persistScheduled = false
    private var persistTask: Task<Void, Never>?
    private var pendingPersistIDs: [String] = []
    private var clearAllGeneration: UInt64 = 0
    private var preloadTask: Task<Void, Never>?
    private var isNostrPreloadSettled = false
    private var needsNostrPreloadRetry = false
    private var lastNostrPreloadRetryAt: Date?
    private var prePreloadSessionEventIDs: [String] = []

    /// Creates a new deduplication service with specified capacities.
    /// - Parameters:
    ///   - contentCapacity: Max entries for content cache
    ///   - nostrEventCapacity: Max entries for Nostr event cache
    ///   - nostrEventStore: Optional disk store preloading and persisting
    ///     processed Nostr event IDs across launches
    ///   - persistDebounceNanoseconds: Debounce delay before flushing
    ///     persisted event IDs to `nostrEventStore`
    init(
        contentCapacity: Int = TransportConfig.contentLRUCap,
        nostrEventCapacity: Int = TransportConfig.uiProcessedNostrEventsCap,
        nostrEventStore: NostrProcessedEventStore? = nil,
        persistDebounceNanoseconds: UInt64 = 2_000_000_000
    ) {
        self.contentCache = LRUDeduplicationCache(capacity: contentCapacity)
        self.nostrEventCache = LRUDeduplicationCache(capacity: nostrEventCapacity)
        self.ephemeralNostrEventCache = LRUDeduplicationCache(capacity: nostrEventCapacity)
        self.nostrEventStore = nostrEventStore
        self.nostrEventCapacity = nostrEventCapacity
        self.persistDebounceNanoseconds = persistDebounceNanoseconds
        if let nostrEventStore {
            self.preloadTask = startNostrPreloadTask(from: nostrEventStore)
        } else {
            self.isNostrPreloadSettled = true
        }
    }

    /// True once initial disk preload has finished without a pending transient-read retry.
    var isNostrEventPreloadSettled: Bool {
        isNostrPreloadSettled && !needsNostrPreloadRetry && preloadTask == nil
    }

    /// Waits for any in-flight initial preload (or a retry after a transient
    /// locked-device read error) to settle before inbound Nostr checks run.
    func waitForNostrEventPreload() async {
        if needsNostrPreloadRetry, preloadTask == nil, let nostrEventStore {
            let now = Date()
            if lastNostrPreloadRetryAt.map({ now.timeIntervalSince($0) >= 1.0 }) ?? true {
                lastNostrPreloadRetryAt = now
                needsNostrPreloadRetry = false
                preloadTask = startNostrPreloadTask(from: nostrEventStore)
            }
        }
        await preloadTask?.value
    }

    private func startNostrPreloadTask(from store: NostrProcessedEventStore) -> Task<Void, Never> {
        let expectedClearGeneration = clearAllGeneration
        return Task { @MainActor [weak self] in
            let outcome = await withCheckedContinuation { continuation in
                store.loadAsyncOutcome { outcome in
                    continuation.resume(returning: outcome)
                }
            }
            guard let self else { return }
            self.completeNostrPreload(
                outcome: outcome,
                expectedClearGeneration: expectedClearGeneration
            )
        }
    }

    private func completeNostrPreload(
        outcome: NostrProcessedEventStore.AsyncLoadResult,
        expectedClearGeneration: UInt64
    ) {
        guard expectedClearGeneration == clearAllGeneration else { return }
        preloadTask = nil

        if outcome.didFailTransiently {
            isNostrPreloadSettled = false
            needsNostrPreloadRetry = true
            return
        }

        needsNostrPreloadRetry = false
        isNostrPreloadSettled = true

        let sessionIDs = prePreloadSessionEventIDs
        prePreloadSessionEventIDs.removeAll()
        guard !outcome.eventIDs.isEmpty else { return }

        if sessionIDs.isEmpty {
            for eventID in outcome.eventIDs where !nostrEventCache.contains(eventID) {
                nostrEventCache.record(eventID, value: true)
            }
            return
        }

        // Seed persisted disk IDs ahead of live session IDs so loading a full
        // historical cache never pushes newly processed events to eviction head.
        let sessionSet = Set(sessionIDs)
        nostrEventCache.clear()
        for eventID in outcome.eventIDs where !sessionSet.contains(eventID) {
            nostrEventCache.record(eventID, value: true)
        }
        for eventID in sessionIDs {
            nostrEventCache.record(eventID, value: true)
        }
    }

    /// Awaits completion of the initial asynchronous `NostrProcessedEventStore`
    /// preload before a background silent-push wake connects to relays, preventing
    /// cold-start replays of already processed kind-1059 DMs.
    func waitForPersistedNostrEventsLoaded() async {
        await waitForNostrEventPreload()
    }

    // MARK: - Content Deduplication

    #if DEBUG
    /// Records content with its timestamp for near-duplicate detection.
    func recordContent(_ content: String, timestamp: Date) {
        let key = ContentNormalizer.normalizedKey(content)
        contentCache.record(key, value: timestamp)
    }

    /// Gets the timestamp for previously seen content.
    func contentTimestamp(for content: String) -> Date? {
        let key = ContentNormalizer.normalizedKey(content)
        return contentCache.value(for: key)
    }
    #endif

    /// Records a pre-normalized content key with its timestamp.
    /// - Parameters:
    ///   - key: The normalized content key
    ///   - timestamp: When the content was received
    func recordContentKey(_ key: String, timestamp: Date) {
        contentCache.record(key, value: timestamp)
    }

    /// Gets the timestamp for a pre-normalized content key.
    /// - Parameter key: The normalized content key
    /// - Returns: The timestamp when first seen, or nil if not seen
    func contentTimestamp(forKey key: String) -> Date? {
        contentCache.value(for: key)
    }

    /// Normalizes content to a deduplication key.
    /// - Parameter content: The raw content
    /// - Returns: A normalized hash key
    func normalizedContentKey(_ content: String) -> String {
        ContentNormalizer.normalizedKey(content)
    }

    /// Removes the near-duplicate marker for a row that is being replaced,
    /// not merely deleted. Bridge-first/radio-second reconciliation needs the
    /// authenticated radio copy to pass the next pipeline flush after its
    /// unauthenticated bridge alias is removed.
    func forgetContent(_ content: String, ifRecordedAt timestamp: Date) {
        let key = ContentNormalizer.normalizedKey(content)
        guard contentCache.value(for: key) == timestamp else { return }
        contentCache.remove(key)
    }

    // MARK: - Nostr Event Deduplication

    /// Checks if a Nostr event has already been processed.
    /// - Parameter eventId: The event ID
    /// - Returns: true if already processed
    func hasProcessedNostrEvent(_ eventId: String) -> Bool {
        nostrEventCache.contains(eventId) || ephemeralNostrEventCache.contains(eventId)
    }

    /// Records a Nostr event as processed.
    /// - Parameters:
    ///   - eventId: The event ID
    ///   - persist: Whether to persist the ID across launches (true for
    ///     private-envelope kind 1059 DMs; false for ephemeral geohash
    ///     chat/presence kinds 20000/20001).
    func recordNostrEvent(_ eventId: String, persist: Bool = true) {
        if persist {
            if !isNostrPreloadSettled, !nostrEventCache.contains(eventId) {
                prePreloadSessionEventIDs.append(eventId)
                let maxKeep = max(0, nostrEventCapacity)
                if prePreloadSessionEventIDs.count > maxKeep {
                    prePreloadSessionEventIDs.removeFirst(prePreloadSessionEventIDs.count - maxKeep)
                }
            }
            nostrEventCache.record(eventId, value: true)
            if nostrEventStore != nil {
                pendingPersistIDs.append(eventId)
                schedulePersistIfNeeded()
            }
        } else {
            ephemeralNostrEventCache.record(eventId, value: true)
        }
    }

    private func flushPendingNostrEvents(to nostrEventStore: NostrProcessedEventStore) {
        let newIDs = pendingPersistIDs
        pendingPersistIDs.removeAll()
        nostrEventStore.append(newIDs, cap: nostrEventCapacity)
    }

    /// Debounced persistence: bursts of inbound events (reconnect redelivery)
    /// collapse into one append. Append-merge rather than snapshot, so a
    /// transient in-memory clear between flushes can't shrink the disk record.
    private func schedulePersistIfNeeded() {
        guard let nostrEventStore, !persistScheduled else { return }
        let delay = persistDebounceNanoseconds
        guard delay > 0 else {
            flushPendingNostrEvents(to: nostrEventStore)
            return
        }
        persistScheduled = true
        persistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, !Task.isCancelled else { return }
            self.persistScheduled = false
            self.persistTask = nil
            self.flushPendingNostrEvents(to: nostrEventStore)
        }
    }

    // MARK: - Clear

    /// Clears all caches. This is the wipe/panic path: the persisted
    /// private-envelope record goes with everything else.
    func clearAll() {
        clearAllGeneration &+= 1
        preloadTask?.cancel()
        preloadTask = nil
        isNostrPreloadSettled = true
        needsNostrPreloadRetry = false
        lastNostrPreloadRetryAt = nil
        prePreloadSessionEventIDs.removeAll()
        persistTask?.cancel()
        persistTask = nil
        persistScheduled = false
        contentCache.clear()
        nostrEventCache.clear()
        ephemeralNostrEventCache.clear()
        pendingPersistIDs.removeAll()
        nostrEventStore?.wipe()
    }

    /// Clears only the ephemeral geohash Nostr event cache. Runs on every
    /// geohash channel switch so re-entering a channel reloads public messages
    /// while preserving private kind-1059 DM dedup both in memory and on disk
    /// (and leaving any in-flight initial preload or retry untouched).
    func clearNostrCaches() {
        ephemeralNostrEventCache.clear()
    }
}
