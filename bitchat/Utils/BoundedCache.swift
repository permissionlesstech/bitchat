//
// BoundedCache.swift
// bitchat
//
// O(1)-amortized bounded FIFO/LRU cache with optional TTL expiry.
// This is free and unencumbered software released into the public domain.
//

import Foundation

/// Bounded key-value cache with O(1)-amortized insertion, lookup, removal,
/// capacity eviction, and optional TTL expiry.
///
/// Order is tracked with a head-indexed sequence ring that skips tombstoned
/// or superseded entries and compacts when the dead prefix exceeds half the
/// buffer — avoiding O(N) `removeFirst()` shifts and O(N log N) sorts.
struct BoundedCache<Key: Hashable, Value> {
    fileprivate struct Entry {
        var value: Value
        var timestamp: TimeInterval?
        var seq: UInt64
    }

    fileprivate struct OrderItem {
        let key: Key
        let seq: UInt64
        let timestamp: TimeInterval?
    }

    private let capacity: Int
    private let ttl: TimeInterval?

    private var storage: [Key: Entry] = [:]
    private var order: [OrderItem] = []
    private var head: Int = 0
    private var nextSeq: UInt64 = 0
    /// Entries behind a future-dated head are known not to expire before this.
    /// Duplicate checks skip the suffix scan until `now` reaches it.
    private var futureHeadClearUntil: TimeInterval?

    init(capacity: Int, ttl: TimeInterval? = nil) {
        precondition(capacity > 0, "BoundedCache capacity must be positive")
        self.capacity = capacity
        self.ttl = ttl
    }

    var count: Int {
        storage.count
    }

    var allValues: [Key: Value] {
        storage.mapValues(\.value)
    }

    func value(for key: Key, now: Date? = nil) -> Value? {
        value(for: key, nowSeconds: now?.timeIntervalSinceReferenceDate)
    }

    @inline(__always)
    func value(for key: Key, nowSeconds: TimeInterval?) -> Value? {
        guard let entry = storage[key] else { return nil }
        if let ttl, let nowSeconds, let recorded = entry.timestamp,
           nowSeconds - recorded > ttl {
            return nil
        }
        return entry.value
    }

    func contains(_ key: Key, now: Date? = nil) -> Bool {
        value(for: key, nowSeconds: now?.timeIntervalSinceReferenceDate) != nil
    }

    /// Same as `contains(_:now:)` for callers that already hold a
    /// `CFAbsoluteTime`, which is what `MessageDeduplicator` stores.
    func contains(_ key: Key, nowSeconds: TimeInterval) -> Bool {
        value(for: key, nowSeconds: nowSeconds) != nil
    }

    /// Single-lookup fused check-and-insert for FIFO deduplicators (`MessageDeduplicator`).
    /// Returns `true` if `key` was already live in the cache, `false` if freshly inserted.
    mutating func containsOrInsert(_ key: Key, value: Value, nowSeconds: TimeInterval) -> Bool {
        if ttl != nil {
            pruneExpiredFast(nowSeconds: nowSeconds)
        }
        if let existing = storage[key] {
            if let ttl, let recorded = existing.timestamp, nowSeconds - recorded > ttl {
                // Expired entry not yet at head; replace in place and append new order item.
                let seq = nextSeq
                nextSeq &+= 1
                storage[key] = Entry(value: value, timestamp: nowSeconds, seq: seq)
                order.append(OrderItem(key: key, seq: seq, timestamp: nowSeconds))
                evictIfNeeded()
                return false
            }
            return true
        }
        let seq = nextSeq
        nextSeq &+= 1
        storage[key] = Entry(value: value, timestamp: nowSeconds, seq: seq)
        order.append(OrderItem(key: key, seq: seq, timestamp: nowSeconds))
        noteInsertedExpiry(nowSeconds)
        evictIfNeeded()
        return false
    }

    /// Inserts or updates `key` with `value`.
    /// - Parameters:
    ///   - refreshOrder: When `true`, updating an existing key moves it to the
    ///     back of the eviction queue (LRU-on-write); when `false`, existing
    ///     keys keep their original insertion position (FIFO).
    /// - Returns: `true` if `key` was not previously present (or had expired).
    @discardableResult
    mutating func set(
        _ key: Key,
        value: Value,
        now: Date? = nil,
        refreshOrder: Bool = true
    ) -> Bool {
        let nowSeconds = now?.timeIntervalSinceReferenceDate
        if let nowSeconds, ttl != nil {
            pruneExpiredFast(nowSeconds: nowSeconds)
        }
        var wasPresent = false
        if let existing = storage[key] {
            if let ttl, let nowSeconds, let recorded = existing.timestamp, nowSeconds - recorded > ttl {
                storage.removeValue(forKey: key)
            } else {
                wasPresent = true
            }
        }
        if wasPresent && !refreshOrder {
            storage[key]?.value = value
            // Keep `order` timestamps monotonic when `ttl != nil` so `pruneExpiredFast`
            // never stalls on an out-of-order refreshed head entry; only update the
            // stored timestamp in place when TTL pruning is inactive.
            if ttl == nil, let nowSeconds {
                storage[key]?.timestamp = nowSeconds
            }
            return false
        }

        let seq = nextSeq
        nextSeq &+= 1
        storage[key] = Entry(value: value, timestamp: nowSeconds, seq: seq)
        order.append(OrderItem(key: key, seq: seq, timestamp: nowSeconds))
        noteInsertedExpiry(nowSeconds)
        evictIfNeeded()
        return !wasPresent
    }

    @discardableResult
    mutating func remove(_ key: Key) -> Value? {
        storage.removeValue(forKey: key)?.value
    }

    mutating func mutateAllValues(_ body: (inout Value) -> Void) {
        var index = storage.startIndex
        while index < storage.endIndex {
            body(&storage.values[index].value)
            storage.formIndex(after: &index)
        }
    }

    mutating func removeAll(keepingCapacity: Bool = false) {
        storage.removeAll(keepingCapacity: keepingCapacity)
        order.removeAll(keepingCapacity: keepingCapacity)
        head = 0
        futureHeadClearUntil = nil
    }

    mutating func pruneExpired(now: Date) {
        pruneExpiredFast(nowSeconds: now.timeIntervalSinceReferenceDate)
    }

    @inline(__always)
    mutating func pruneExpiredFast(nowSeconds: TimeInterval) {
        guard let ttl, head < order.count else { return }
        // Fast path: 0 dictionary lookups when the oldest item has not expired.
        // A head stamped in the future is not "still fresh": the clock stepped
        // backward, and older entries behind it still have to expire.
        if let headTs = order[head].timestamp {
            let elapsed = nowSeconds - headTs
            if elapsed < 0,
               let entry = storage[order[head].key], entry.seq == order[head].seq {
                if let until = futureHeadClearUntil, nowSeconds < until {
                    return
                }
                futureHeadClearUntil = dropExpiredEntriesBehindFutureHead(nowSeconds: nowSeconds, ttl: ttl)
                return
            }
            futureHeadClearUntil = nil
            if elapsed >= 0, elapsed <= ttl {
                return
            }
        }
        while head < order.count {
            let item = order[head]
            if let itemTs = item.timestamp, nowSeconds - itemTs <= ttl {
                // Only stop if this item is still live; otherwise skip stale tombstone.
                if let entry = storage[item.key], entry.seq == item.seq {
                    if nowSeconds - itemTs < 0 {
                        futureHeadClearUntil = dropExpiredEntriesBehindFutureHead(nowSeconds: nowSeconds, ttl: ttl)
                    }
                    break
                }
                head &+= 1
                continue
            }
            if let entry = storage[item.key], entry.seq == item.seq {
                if let recorded = entry.timestamp, nowSeconds - recorded > ttl {
                    storage.removeValue(forKey: item.key)
                    head &+= 1
                } else {
                    break
                }
            } else {
                head &+= 1
            }
        }
        compactIfNeeded()
    }

    /// `head` is a live entry whose timestamp is ahead of `now`. Leave it in
    /// place (moving `head` past a live entry would drop it from the eviction
    /// order) and delete the expired entries queued behind it.
    private mutating func dropExpiredEntriesBehindFutureHead(nowSeconds: TimeInterval, ttl: TimeInterval) -> TimeInterval {
        var nextExpiry = TimeInterval.greatestFiniteMagnitude
        var index = head &+ 1
        while index < order.count {
            let item = order[index]
            if let entry = storage[item.key], entry.seq == item.seq,
               let recorded = entry.timestamp {
                if nowSeconds - recorded > ttl {
                    storage.removeValue(forKey: item.key)
                } else {
                    nextExpiry = min(nextExpiry, recorded + ttl)
                }
            }
            index &+= 1
        }
        return nextExpiry
    }

    private mutating func noteInsertedExpiry(_ timestamp: TimeInterval?) {
        guard let timestamp, let ttl, futureHeadClearUntil != nil else { return }
        futureHeadClearUntil = min(futureHeadClearUntil!, timestamp + ttl)
    }

    mutating func shrinkIfOversized() {
        compactIfNeeded(force: true)
        if order.capacity > capacity * 2 && order.count < capacity {
            order = Array(order)
        }
    }

    private mutating func evictIfNeeded() {
        while storage.count > capacity, head < order.count {
            let item = order[head]
            head &+= 1
            if let entry = storage[item.key], entry.seq == item.seq {
                storage.removeValue(forKey: item.key)
            }
        }
        if head >= 32 && head &* 2 >= order.count {
            order.removeFirst(head)
            head = 0
        } else if order.count &- head > max(capacity &* 2, 64) {
            compactIfNeeded()
        }
    }

    /// Exposed for tests verifying that hot-key refreshes keep history bounded.
    var historyCountForTesting: Int {
        order.count
    }

    private mutating func compactIfNeeded(force: Bool = false) {
        while head < order.count {
            let item = order[head]
            if let entry = storage[item.key], entry.seq == item.seq {
                break
            }
            head &+= 1
        }
        let activeSpan = order.count &- head
        let compactionThreshold = max(capacity &* 2, 64)
        if activeSpan > compactionThreshold {
            order = order[head...].filter { item in
                guard let entry = storage[item.key] else { return false }
                return entry.seq == item.seq
            }
            head = 0
            return
        }
        guard head > 0 else { return }
        if force || (head >= 32 && head &* 2 >= order.count) {
            order.removeFirst(head)
            head = 0
        }
    }
}

extension BoundedCache: Sendable where Key: Sendable, Value: Sendable {}
extension BoundedCache.Entry: Sendable where Key: Sendable, Value: Sendable {}
extension BoundedCache.OrderItem: Sendable where Key: Sendable, Value: Sendable {}
