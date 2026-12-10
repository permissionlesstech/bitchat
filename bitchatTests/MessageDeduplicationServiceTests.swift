//
// MessageDeduplicationServiceTests.swift
// bitchatTests
//
// Tests for MessageDeduplicationService, LRUDeduplicationCache, and ContentNormalizer.
// This is free and unencumbered software released into the public domain.
//

import Testing
import Foundation
@testable import bitchat

// MARK: - LRU Deduplication Cache Tests

@Suite("LRU Deduplication Cache")
@MainActor
struct LRUDeduplicationCacheTests {

    // MARK: - Basic Operations

    @Test func emptyCache_containsReturnsFalse() {
        let cache = LRUDeduplicationCache<Int>(capacity: 10)
        #expect(!cache.contains("key"))
        #expect(cache.value(for: "key") == nil)
        #expect(cache.count == 0)
    }

    @Test func record_addsEntry() {
        let cache = LRUDeduplicationCache<Int>(capacity: 10)
        cache.record("key1", value: 42)

        #expect(cache.contains("key1"))
        #expect(cache.value(for: "key1") == 42)
        #expect(cache.count == 1)
    }

    @Test func record_updatesExistingEntry() {
        let cache = LRUDeduplicationCache<Int>(capacity: 10)
        cache.record("key1", value: 42)
        cache.record("key1", value: 100)

        #expect(cache.value(for: "key1") == 100)
        #expect(cache.count == 1) // Should not increase count
    }

    @Test func record_multipleEntries() {
        let cache = LRUDeduplicationCache<String>(capacity: 10)
        cache.record("a", value: "alpha")
        cache.record("b", value: "beta")
        cache.record("c", value: "gamma")

        #expect(cache.count == 3)
        #expect(cache.value(for: "a") == "alpha")
        #expect(cache.value(for: "b") == "beta")
        #expect(cache.value(for: "c") == "gamma")
    }

    @Test func remove_removesEntry() {
        let cache = LRUDeduplicationCache<Int>(capacity: 10)
        cache.record("key1", value: 42)
        cache.record("key2", value: 100)

        cache.remove("key1")

        #expect(!cache.contains("key1"))
        #expect(cache.contains("key2"))
    }

    @Test func clear_removesAllEntries() {
        let cache = LRUDeduplicationCache<Int>(capacity: 10)
        cache.record("a", value: 1)
        cache.record("b", value: 2)
        cache.record("c", value: 3)

        cache.clear()

        #expect(cache.count == 0)
        #expect(!cache.contains("a"))
        #expect(!cache.contains("b"))
        #expect(!cache.contains("c"))
    }

    // MARK: - Eviction Tests

    @Test func eviction_removesOldestWhenOverCapacity() {
        let cache = LRUDeduplicationCache<Int>(capacity: 3)
        cache.record("a", value: 1)
        cache.record("b", value: 2)
        cache.record("c", value: 3)
        cache.record("d", value: 4) // Should evict "a"

        #expect(cache.count == 3)
        #expect(!cache.contains("a")) // Evicted
        #expect(cache.contains("b"))
        #expect(cache.contains("c"))
        #expect(cache.contains("d"))
    }

    @Test func eviction_maintainsCapacity() {
        let cache = LRUDeduplicationCache<Int>(capacity: 2)

        for i in 0..<100 {
            cache.record("key\(i)", value: i)
        }

        #expect(cache.count == 2)
        // Most recent entries should be present
        #expect(cache.contains("key99"))
        #expect(cache.contains("key98"))
        // Older entries should be evicted
        #expect(!cache.contains("key0"))
        #expect(!cache.contains("key50"))
    }

    @Test func eviction_capacityOfOne() {
        let cache = LRUDeduplicationCache<Int>(capacity: 1)
        cache.record("a", value: 1)
        cache.record("b", value: 2)

        #expect(cache.count == 1)
        #expect(!cache.contains("a"))
        #expect(cache.contains("b"))
    }

    @Test func eviction_skipsRemovedKeys() {
        let cache = LRUDeduplicationCache<Int>(capacity: 3)
        cache.record("a", value: 1)
        cache.record("b", value: 2)
        cache.record("c", value: 3)

        // Remove "a" manually
        cache.remove("a")

        // Add new entry - should evict "b" (next oldest still in map)
        cache.record("d", value: 4)

        // Cache should have b, c, d (a was removed)
        // Actually after eviction it should have c, d and maybe b depending on implementation
        #expect(!cache.contains("a"))
        #expect(cache.count <= 3)
    }

    // MARK: - Edge Cases

    @Test func emptyKey_works() {
        let cache = LRUDeduplicationCache<Int>(capacity: 10)
        cache.record("", value: 42)

        #expect(cache.contains(""))
        #expect(cache.value(for: "") == 42)
    }

    @Test func largeCapacity_works() {
        let cache = LRUDeduplicationCache<Int>(capacity: 10000)

        for i in 0..<5000 {
            cache.record("key\(i)", value: i)
        }

        #expect(cache.count == 5000)
        #expect(cache.contains("key0"))
        #expect(cache.contains("key4999"))
    }
}

// MARK: - Content Normalizer Tests

struct ContentNormalizerTests {

    @Test func normalizedKey_basicContent() {
        let key1 = ContentNormalizer.normalizedKey("Hello World")
        let key2 = ContentNormalizer.normalizedKey("Hello World")
        #expect(key1 == key2)
    }

    @Test func normalizedKey_caseInsensitive() {
        let key1 = ContentNormalizer.normalizedKey("Hello World")
        let key2 = ContentNormalizer.normalizedKey("hello world")
        let key3 = ContentNormalizer.normalizedKey("HELLO WORLD")
        #expect(key1 == key2)
        #expect(key2 == key3)
    }

    @Test func normalizedKey_whitespaceCollapsed() {
        let key1 = ContentNormalizer.normalizedKey("Hello World")
        let key2 = ContentNormalizer.normalizedKey("Hello    World")
        let key3 = ContentNormalizer.normalizedKey("Hello\t\nWorld")
        #expect(key1 == key2)
        #expect(key2 == key3)
    }

    @Test func normalizedKey_trimmed() {
        let key1 = ContentNormalizer.normalizedKey("Hello")
        let key2 = ContentNormalizer.normalizedKey("  Hello  ")
        let key3 = ContentNormalizer.normalizedKey("\nHello\n")
        #expect(key1 == key2)
        #expect(key2 == key3)
    }

    @Test func normalizedKey_urlQueryStripped() {
        let key1 = ContentNormalizer.normalizedKey("Check https://example.com/page")
        let key2 = ContentNormalizer.normalizedKey("Check https://example.com/page?query=value")
        let key3 = ContentNormalizer.normalizedKey("Check https://example.com/page#anchor")
        #expect(key1 == key2)
        #expect(key2 == key3)
    }

    @Test func normalizedKey_httpAndHttpsDistinct() {
        // URL scheme is preserved
        let key1 = ContentNormalizer.normalizedKey("http://example.com/page")
        let key2 = ContentNormalizer.normalizedKey("https://example.com/page")
        #expect(key1 != key2)
    }

    @Test func normalizedKey_differentContent() {
        let key1 = ContentNormalizer.normalizedKey("Hello")
        let key2 = ContentNormalizer.normalizedKey("Goodbye")
        #expect(key1 != key2)
    }

    @Test func normalizedKey_returnsHashFormat() {
        let key = ContentNormalizer.normalizedKey("Test content")
        #expect(key.hasPrefix("h:"))
        #expect(key.count == 18) // "h:" + 16 hex chars
    }

    @Test func normalizedKey_emptyContent() {
        let key = ContentNormalizer.normalizedKey("")
        #expect(key.hasPrefix("h:"))
    }

    @Test func normalizedKey_longContentTruncated() {
        let longContent = String(repeating: "a", count: 10000)
        let key1 = ContentNormalizer.normalizedKey(longContent)
        let key2 = ContentNormalizer.normalizedKey(longContent + "extra")

        // Both should be the same since content is truncated before hashing
        #expect(key1 == key2)
    }

    @Test func normalizedKey_prefixLengthRespected() {
        let content = "Short"
        let key1 = ContentNormalizer.normalizedKey(content, prefixLength: 3)
        let key2 = ContentNormalizer.normalizedKey(content, prefixLength: 100)

        // Different prefix lengths may produce different keys
        // "sho" vs "short"
        #expect(key1 != key2)
    }

    @Test func normalizedKey_urlsInMiddleOfContent() {
        let content1 = "Check out https://example.com/path?query=1 for more info"
        let content2 = "Check out https://example.com/path for more info"
        let key1 = ContentNormalizer.normalizedKey(content1)
        let key2 = ContentNormalizer.normalizedKey(content2)
        #expect(key1 == key2)
    }

    @Test func normalizedKey_multipleUrls() {
        let content1 = "Links: https://a.com?x=1 and http://b.com#y"
        let content2 = "Links: https://a.com and http://b.com"
        let key1 = ContentNormalizer.normalizedKey(content1)
        let key2 = ContentNormalizer.normalizedKey(content2)
        #expect(key1 == key2)
    }

    @Test func normalizedKey_combiningMarkAfterCollapsedWhitespaceAtPrefixBoundary() {
        // 255 ASCII chars + newline + combining mark: after collapsing whitespace,
        // the space and combining mark form grapheme cluster #256 and must not collide.
        let base = String(repeating: "a", count: TransportConfig.contentKeyPrefixLength - 1)
        let acute = base + "\n\u{0301}"
        let grave = base + "\n\u{0300}"
        #expect(ContentNormalizer.normalizedKey(acute) != ContentNormalizer.normalizedKey(grave))
    }

    @Test func normalizedKey_trimsBoundaryZeroWidthSpacesLikeFoundation() {
        let plain = ContentNormalizer.normalizedKey("hello mesh")
        let leading = ContentNormalizer.normalizedKey("\u{200B}hello mesh")
        let trailing = ContentNormalizer.normalizedKey("hello mesh\u{200B}")
        let both = ContentNormalizer.normalizedKey("\u{200B} hello mesh \u{200B}")
        #expect(leading == plain)
        #expect(trailing == plain)
        #expect(both == plain)
    }

    @Test func normalizedKey_longReplyNicknameDoesNotCollideDistinctBodies() {
        let longNickname = String(repeating: "a", count: TransportConfig.contentKeyPrefixLength + 44)
        let first = ContentNormalizer.normalizedKey("> @\(longNickname): original message\nfirst reply")
        let second = ContentNormalizer.normalizedKey("> @\(longNickname): original message\nsecond reply")
        #expect(first.hasPrefix("r:"))
        #expect(second.hasPrefix("r:"))
        #expect(first != second)
    }

    @Test func normalizedKey_longReplyNicknameDoesNotCollideDistinctSnippets() {
        let longNickname = String(repeating: "a", count: TransportConfig.contentKeyPrefixLength + 44)
        let first = ContentNormalizer.normalizedKey("> @\(longNickname): first quote\nsame reply")
        let second = ContentNormalizer.normalizedKey("> @\(longNickname): second quote\nsame reply")
        #expect(first != second)
    }

    @Test func normalizedKey_distinctLongReplyNicknamesDoNotCollide() {
        let sharedPrefix = String(repeating: "a", count: TransportConfig.contentKeyPrefixLength + 44)
        let first = ContentNormalizer.normalizedKey("> @\(sharedPrefix)1: quoted text\nsame reply")
        let second = ContentNormalizer.normalizedKey("> @\(sharedPrefix)2: quoted text\nsame reply")
        #expect(first != second)
    }

    @Test func normalizedKey_identicalRepliesNormalizeCaseWhitespaceAndURLQueries() {
        let longNickname = String(repeating: "A", count: TransportConfig.contentKeyPrefixLength + 20)
        let first = ContentNormalizer.normalizedKey(
            "> @\(longNickname):   Check   https://example.com/p?a=1\r\n  See\thttps://example.com/q#top  "
        )
        let second = ContentNormalizer.normalizedKey(
            "> @\(longNickname.lowercased()): check https://example.com/p?a=2\nsee https://example.com/q#bottom"
        )
        #expect(first == second)
    }

    @Test func normalizedKey_shortPrefixPreservesPlainHashBehaviorOnReplies() {
        let reply = "> @alice: original\nreply body"
        let shortKey = ContentNormalizer.normalizedKey(reply, prefixLength: 16)
        let fullKey = ContentNormalizer.normalizedKey(reply)
        #expect(shortKey.hasPrefix("h:"))
        #expect(fullKey.hasPrefix("r:"))
        #expect(shortKey != fullKey)
    }

    @Test func normalizedKey_malformedRepliesFallBackToPlainHash() {
        let candidates = [
            "> @alice: missing newline",
            "> @alice missing colon\nbody",
            "> @   : empty sender\nbody",
            "> @alice:   \nbody",
            "> @alice: snippet\n   \n  ",
            "  > @alice: leading space\nbody"
        ]
        for candidate in candidates {
            #expect(ContentNormalizer.normalizedKey(candidate).hasPrefix("h:"))
        }
    }

    @Test func normalizedKey_oversizedReplyHeadersBoundWorkAndKeepBodyDistinct() {
        let hugeSender = String(repeating: "x", count: 20_000)
        let hugeSnippet = String(repeating: "y", count: 20_000)
        let first = ContentNormalizer.normalizedKey("> @\(hugeSender): \(hugeSnippet)\nalpha")
        let second = ContentNormalizer.normalizedKey("> @\(hugeSender): \(hugeSnippet)\nbeta")
        #expect(first.hasPrefix("r:"))
        #expect(first != second)

        let paddedHeader = String(repeating: " ", count: 2_000) + "alice"
        let padded = ContentNormalizer.normalizedKey("> @\(paddedHeader): hello\nsame")
        let clean = ContentNormalizer.normalizedKey("> @alice: hello\nsame")
        #expect(padded == clean)

        let emojiSender = String(repeating: "🔥", count: 400)
        let emojiOne = ContentNormalizer.normalizedKey("> @\(emojiSender): quote\none")
        let emojiTwo = ContentNormalizer.normalizedKey("> @\(emojiSender): quote\ntwo")
        #expect(emojiOne.hasPrefix("r:"))
        #expect(emojiOne != emojiTwo)
    }
}

// MARK: - Message Deduplication Service Tests

@Suite("Message Deduplication Service")
@MainActor
struct MessageDeduplicationServiceTests {

    // MARK: - Content Deduplication

    @Test func recordContent_storesTimestamp() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)
        let now = Date()

        service.recordContent("Hello World", timestamp: now)

        let retrieved = service.contentTimestamp(for: "Hello World")
        #expect(retrieved == now)
    }

    @Test func recordContent_updatesTimestamp() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)
        let early = Date(timeIntervalSince1970: 1000)
        let late = Date(timeIntervalSince1970: 2000)

        service.recordContent("Hello World", timestamp: early)
        service.recordContent("Hello World", timestamp: late)

        let retrieved = service.contentTimestamp(for: "Hello World")
        #expect(retrieved == late)
    }

    @Test func contentTimestamp_nilForUnseen() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)

        let timestamp = service.contentTimestamp(for: "Never seen")
        #expect(timestamp == nil)
    }

    @Test func recordContentKey_directKeyAccess() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)
        let now = Date()
        let key = service.normalizedContentKey("Test")

        service.recordContentKey(key, timestamp: now)

        #expect(service.contentTimestamp(forKey: key) == now)
    }

    @Test func forgetContent_allowsAuthenticatedReplacementThroughNextBatch() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)
        let content = "bridge alias payload"
        let timestamp = Date()
        service.recordContent(content, timestamp: timestamp)

        service.forgetContent(content, ifRecordedAt: timestamp)

        #expect(service.contentTimestamp(for: content) == nil)
    }

    @Test func forgetContent_doesNotEraseNewerSameContentMarker() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)
        let content = "repeated payload"
        let old = Date(timeIntervalSince1970: 1_000)
        let newer = Date(timeIntervalSince1970: 2_000)
        service.recordContent(content, timestamp: old)
        service.recordContent(content, timestamp: newer)

        service.forgetContent(content, ifRecordedAt: old)

        #expect(service.contentTimestamp(for: content) == newer)
    }

    @Test func normalizedContentKey_consistentWithNormalizer() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)
        let content = "Hello World"

        let serviceKey = service.normalizedContentKey(content)
        let normalizerKey = ContentNormalizer.normalizedKey(content)

        #expect(serviceKey == normalizerKey)
    }

    @Test func recordContent_longReplyNicknameDoesNotDropDistinctReplies() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)
        let longNickname = String(repeating: "n", count: TransportConfig.contentKeyPrefixLength + 32)
        let now = Date()

        let first = "> @\(longNickname): Hello there\nFirst reply"
        let firstVariant = "> @\(longNickname.uppercased()):   hello   there \n  first   reply  "
        let second = "> @\(longNickname): Hello there\nSecond reply"

        service.recordContent(first, timestamp: now)

        #expect(service.contentTimestamp(for: firstVariant) == now)
        #expect(service.contentTimestamp(for: second) == nil)
    }

    // MARK: - Nostr Event Deduplication

    @Test func recordNostrEvent_marksAsProcessed() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)

        #expect(!service.hasProcessedNostrEvent("event123"))

        service.recordNostrEvent("event123")

        #expect(service.hasProcessedNostrEvent("event123"))
    }

    @Test func recordNostrEvent_ephemeralDoesNotPersistToDisk() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nostr-ephemeral-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let store = NostrProcessedEventStore(fileURL: fileURL)
        let service = MessageDeduplicationService(
            contentCapacity: 100,
            nostrEventCapacity: 100,
            nostrEventStore: store,
            persistDebounceNanoseconds: 0
        )

        service.recordNostrEvent("ephemeral-geo-event", persist: false)
        #expect(service.hasProcessedNostrEvent("ephemeral-geo-event"))
        #expect(store.load().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        service.recordNostrEvent("durable-dm-event", persist: true)
        #expect(service.hasProcessedNostrEvent("durable-dm-event"))
        #expect(store.load() == ["durable-dm-event"])
        #expect(NostrProcessedEventStore(fileURL: fileURL).load() == ["durable-dm-event"])
    }

    @Test func nostrProcessedEventStore_recoversAfterTransientReadFailure() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nostr-transient-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let initial = try JSONEncoder().encode(["old1", "old2"])
        try initial.write(to: fileURL, options: [.atomic])

        let lock = NSLock()
        var failReads = true
        let store = NostrProcessedEventStore(fileURL: fileURL, readData: { url in
            lock.lock()
            let shouldFail = failReads
            lock.unlock()
            if shouldFail {
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
            }
            return try Data(contentsOf: url)
        })

        // Transient failure during initial load must not poison the cache.
        #expect(store.load().isEmpty)
        store.append(["while-locked"], cap: 100)

        lock.lock()
        failReads = false
        lock.unlock()

        store.append(["after-unlock"], cap: 100)
        // `load()` runs on `ioQueue.sync`, draining prior async appends.
        #expect(store.load() == ["old1", "old2", "while-locked", "after-unlock"])

        let reopened = NostrProcessedEventStore(fileURL: fileURL)
        #expect(reopened.load() == ["old1", "old2", "while-locked", "after-unlock"])
    }

    @Test func nostrIdentityBridge_retriesAfterTransientKeychainFailure() throws {
        let keychain = MockKeychain()
        let firstBridge = NostrIdentityBridge(keychain: keychain)
        let original = try #require(try firstBridge.getCurrentNostrIdentity())

        let secondBridge = NostrIdentityBridge(keychain: keychain)
        keychain.simulatedGenericReadError = .deviceLocked
        #expect(try secondBridge.getCurrentNostrIdentity() == nil)

        keychain.simulatedGenericReadError = nil
        let recovered = try #require(try secondBridge.getCurrentNostrIdentity())
        #expect(recovered.publicKeyHex == original.publicKeyHex)

        let loadsAfterRecovery = keychain.loadCallCount
        let cached = try #require(try secondBridge.getCurrentNostrIdentity())
        #expect(cached.publicKeyHex == original.publicKeyHex)
        #expect(keychain.loadCallCount == loadsAfterRecovery)
    }

    @Test func hasProcessedNostrEvent_falseForUnseen() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)

        #expect(!service.hasProcessedNostrEvent("never-seen"))
    }

    @Test func nostrEvent_multipleEvents() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)

        service.recordNostrEvent("event1")
        service.recordNostrEvent("event2")
        service.recordNostrEvent("event3")

        #expect(service.hasProcessedNostrEvent("event1"))
        #expect(service.hasProcessedNostrEvent("event2"))
        #expect(service.hasProcessedNostrEvent("event3"))
        #expect(!service.hasProcessedNostrEvent("event4"))
    }

    // MARK: - Clear Operations

    @Test func clearAll_clearsEverything() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)
        let now = Date()

        service.recordContent("Hello", timestamp: now)
        service.recordNostrEvent("event1")

        service.clearAll()

        #expect(service.contentTimestamp(for: "Hello") == nil)
        #expect(!service.hasProcessedNostrEvent("event1"))
    }

    @Test func clearNostrCaches_clearsEphemeralAndPreservesPrivateDMsAndContent() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)
        let now = Date()

        service.recordContent("Hello", timestamp: now)
        service.recordNostrEvent("ephemeral-geo-event", persist: false)
        service.recordNostrEvent("private-dm-event", persist: true)

        service.clearNostrCaches()

        #expect(service.contentTimestamp(for: "Hello") == now) // Preserved
        #expect(!service.hasProcessedNostrEvent("ephemeral-geo-event")) // Cleared on channel switch
        #expect(service.hasProcessedNostrEvent("private-dm-event")) // Private DM dedup preserved
    }

    // MARK: - Capacity Tests

    @Test func contentCache_respectsCapacity() {
        let service = MessageDeduplicationService(contentCapacity: 3, nostrEventCapacity: 100)

        service.recordContent("a", timestamp: Date())
        service.recordContent("b", timestamp: Date())
        service.recordContent("c", timestamp: Date())
        service.recordContent("d", timestamp: Date())

        // "a" should have been evicted
        #expect(service.contentTimestamp(for: "a") == nil)
        #expect(service.contentTimestamp(for: "d") != nil)
    }

    @Test func nostrEventCache_respectsCapacity() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 3)

        service.recordNostrEvent("e1")
        service.recordNostrEvent("e2")
        service.recordNostrEvent("e3")
        service.recordNostrEvent("e4")

        // "e1" should have been evicted
        #expect(!service.hasProcessedNostrEvent("e1"))
        #expect(service.hasProcessedNostrEvent("e4"))
    }

    // MARK: - Integration Tests

    @Test func realWorldDeduplication_similarMessages() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)
        let now = Date()

        // Record original message
        service.recordContent("Check out https://example.com/page?ref=abc", timestamp: now)

        // Same URL with different query params should match
        let timestamp = service.contentTimestamp(for: "Check out https://example.com/page?ref=xyz")
        #expect(timestamp == now)
    }

    @Test func realWorldDeduplication_caseVariations() {
        let service = MessageDeduplicationService(contentCapacity: 100, nostrEventCapacity: 100)
        let now = Date()

        service.recordContent("HELLO WORLD", timestamp: now)

        #expect(service.contentTimestamp(for: "hello world") == now)
        #expect(service.contentTimestamp(for: "Hello World") == now)
    }

    // MARK: - Thread Safety Tests (via @MainActor enforcement)

    @Test("Concurrent content recording is safe via MainActor")
    func concurrentContentRecording() async {
        let service = DedupMainActorBox(MessageDeduplicationService(contentCapacity: 1000, nostrEventCapacity: 1000))
        let iterations = 100

        // All operations run on MainActor due to @MainActor annotation
        // This test verifies the pattern works correctly
        await runConcurrentMainActorTasks(iterations: iterations) { i in
            service.value.recordContent("Message \(i)", timestamp: Date())
        }

        // Verify some entries were recorded
        #expect(service.value.contentTimestamp(for: "Message 0") != nil)
        #expect(service.value.contentTimestamp(for: "Message 99") != nil)
    }

    @Test("Concurrent Nostr event recording is safe via MainActor")
    func concurrentNostrEventRecording() async {
        let service = DedupMainActorBox(MessageDeduplicationService(contentCapacity: 1000, nostrEventCapacity: 1000))
        let iterations = 100

        await runConcurrentMainActorTasks(iterations: iterations) { i in
            service.value.recordNostrEvent("event_\(i)")
        }

        // Verify events were recorded
        #expect(service.value.hasProcessedNostrEvent("event_0"))
        #expect(service.value.hasProcessedNostrEvent("event_99"))
    }

    @Test("Mixed concurrent operations are safe via MainActor")
    func concurrentMixedOperations() async {
        let service = DedupMainActorBox(MessageDeduplicationService(contentCapacity: 1000, nostrEventCapacity: 1000))
        let iterations = 50

        await runConcurrentMainActorTasks(iterations: iterations * 3) { index in
            let i = index % iterations
            switch index / iterations {
            case 0:
                service.value.recordContent("Content \(i)", timestamp: Date())
            case 1:
                service.value.recordNostrEvent("event_\(i)")
            default:
                _ = service.value.contentTimestamp(for: "Content \(i)")
                _ = service.value.hasProcessedNostrEvent("event_\(i)")
            }
        }

        // If we reach here without crashes, the test passes
    }

    // MARK: - Async Preload Ordering, Clear Isolation & Recovery Tests

    @Test @MainActor func asyncPreload_preservesFreshLiveSessionIDsAtTailWhenHistoricalStoreFillsCapacity() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dedup-preload-order-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try JSONEncoder().encode(["old-1", "old-2", "old-3"]).write(to: fileURL, options: [.atomic])

        let readStarted = DispatchSemaphore(value: 0)
        let allowRead = DispatchSemaphore(value: 0)
        let store = NostrProcessedEventStore(
            fileURL: fileURL,
            saveEventIDs: { ids in
                try JSONEncoder().encode(ids).write(to: fileURL, options: [.atomic])
            },
            readData: { url in
                readStarted.signal()
                allowRead.wait()
                return try Data(contentsOf: url)
            }
        )

        let service = MessageDeduplicationService(
            contentCapacity: 10,
            nostrEventCapacity: 3,
            nostrEventStore: store,
            persistDebounceNanoseconds: 2_000_000_000
        )

        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                readStarted.wait()
                continuation.resume()
            }
        }
        service.recordNostrEvent("live-new", persist: true)
        allowRead.signal()
        await service.waitForNostrEventPreload()

        #expect(service.hasProcessedNostrEvent("live-new"))
        #expect(service.hasProcessedNostrEvent("old-2"))
        #expect(service.hasProcessedNostrEvent("old-3"))
        #expect(!service.hasProcessedNostrEvent("old-1"))
    }

    @Test @MainActor func asyncPreload_retriesAfterTransientReadErrorOnceStorageRecovers() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dedup-preload-retry-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try JSONEncoder().encode(["old-1", "old-2"]).write(to: fileURL, options: [.atomic])

        final class LockState: @unchecked Sendable {
            private let lock = NSLock()
            var failRead = true
            func shouldFail() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return failRead
            }
            func unlockStorage() {
                lock.lock()
                failRead = false
                lock.unlock()
            }
        }

        let lockState = LockState()
        let store = NostrProcessedEventStore(
            fileURL: fileURL,
            saveEventIDs: { ids in
                try JSONEncoder().encode(ids).write(to: fileURL, options: [.atomic])
            },
            readData: { url in
                if lockState.shouldFail() {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            }
        )

        let service = MessageDeduplicationService(
            contentCapacity: 10,
            nostrEventCapacity: 10,
            nostrEventStore: store,
            persistDebounceNanoseconds: 0
        )

        await service.waitForNostrEventPreload()
        #expect(!service.hasProcessedNostrEvent("old-1"))

        lockState.unlockStorage()
        await service.waitForNostrEventPreload()
        #expect(service.hasProcessedNostrEvent("old-1"))
        #expect(service.hasProcessedNostrEvent("old-2"))
    }

    /// A channel switch runs at startup while the disk read is still pending.
    @Test @MainActor func clearNostrCaches_keepsInFlightPreloadAndDropsEarlierLiveIDs() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dedup-clear-race-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try JSONEncoder().encode(["old-1"]).write(to: fileURL, options: [.atomic])

        let readStarted = DispatchSemaphore(value: 0)
        let allowRead = DispatchSemaphore(value: 0)
        let store = NostrProcessedEventStore(
            fileURL: fileURL,
            saveEventIDs: { ids in
                try JSONEncoder().encode(ids).write(to: fileURL, options: [.atomic])
            },
            readData: { url in
                readStarted.signal()
                allowRead.wait()
                return try Data(contentsOf: url)
            }
        )

        let service = MessageDeduplicationService(
            contentCapacity: 10,
            nostrEventCapacity: 10,
            nostrEventStore: store,
            persistDebounceNanoseconds: 0
        )

        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                readStarted.wait()
                continuation.resume()
            }
        }
        service.recordNostrEvent("geo-live", persist: false)
        service.clearNostrCaches()
        allowRead.signal()
        await service.waitForNostrEventPreload()

        #expect(service.hasProcessedNostrEvent("old-1"))
        #expect(!service.hasProcessedNostrEvent("geo-live"))
    }

    @Test @MainActor func clearNostrCaches_keepsPendingRetryAfterTransientReadError() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dedup-clear-retry-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try JSONEncoder().encode(["old-1"]).write(to: fileURL, options: [.atomic])

        final class LockState: @unchecked Sendable {
            private let lock = NSLock()
            private var locked = true
            var isLocked: Bool { lock.withLock { locked } }
            func unlockStorage() { lock.withLock { locked = false } }
        }

        let lockState = LockState()
        let store = NostrProcessedEventStore(fileURL: fileURL, readData: { url in
            if lockState.isLocked {
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
            }
            return try Data(contentsOf: url)
        })
        let service = MessageDeduplicationService(
            contentCapacity: 10,
            nostrEventCapacity: 10,
            nostrEventStore: store,
            persistDebounceNanoseconds: 0
        )

        await service.waitForNostrEventPreload()
        service.clearNostrCaches()
        lockState.unlockStorage()
        await service.waitForNostrEventPreload()

        #expect(service.hasProcessedNostrEvent("old-1"))
    }
}

// MARK: - LRU Cache Thread Safety Tests

@MainActor
private final class DedupMainActorBox<Value> {
    let value: Value
    init(_ value: Value) { self.value = value }
}

private func runConcurrentMainActorTasks(
    iterations: Int,
    _ work: @escaping @MainActor @Sendable (Int) -> Void
) async {
    await withTaskGroup(of: Void.self) { group in
        for i in 0..<iterations {
            group.addTask {
                await work(i)
            }
        }
    }
}

@Suite("LRU Cache Thread Safety")
@MainActor
struct LRUCacheThreadSafetyTests {

    @Test("Concurrent cache access is safe via MainActor")
    func concurrentCacheAccess() async {
        let cache = DedupMainActorBox(LRUDeduplicationCache<Int>(capacity: 500))
        let iterations = 100

        await runConcurrentMainActorTasks(iterations: iterations * 2) { index in
            let i = index % iterations
            if index < iterations {
                cache.value.record("key_\(i)", value: i)
            } else {
                _ = cache.value.contains("key_\(i)")
                _ = cache.value.value(for: "key_\(i)")
            }
        }

        // Verify cache is in consistent state
        #expect(cache.value.count <= 500) // Respects capacity
    }

    @Test("Cache eviction under concurrent load is safe")
    func cacheEvictionUnderLoad() async {
        let cache = DedupMainActorBox(LRUDeduplicationCache<Int>(capacity: 10))
        let iterations = 100

        await runConcurrentMainActorTasks(iterations: iterations) { i in
            cache.value.record("key_\(i)", value: i)
        }

        // Cache should maintain its capacity constraint
        #expect(cache.value.count == 10)
    }
}
