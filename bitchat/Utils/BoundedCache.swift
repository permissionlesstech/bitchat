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
    /// Highest timestamp among entries currently in `order`. An insert below
    /// this is an inversion and sets `earliestOutOfOrder`.
    private var maxQueueTimestamp: TimeInterval?
    /// Earliest live timestamp that broke monotonic order. Nil iff every live
    /// entry from `head` is non-decreasing, so `now - headTs <= ttl` is enough
    /// to skip the scan, including when `head` is in the future.
    private var earliestOutOfOrder: TimeInterval?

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
                noteOutOfOrderInsert(nowSeconds)
                evictIfNeeded()
                return false
            }
            return true
        }
        let seq = nextSeq
        nextSeq &+= 1
        storage[key] = Entry(value: value, timestamp: nowSeconds, seq: seq)
        order.append(OrderItem(key: key, seq: seq, timestamp: nowSeconds))
        noteOutOfOrderInsert(nowSeconds)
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
        noteOutOfOrderInsert(nowSeconds)
        evictIfNeeded()
        return !wasPresent
    }

    @discardableResult
    mutating func remove(_ key: Key) -> Value? {
        let removed = storage.removeValue(forKey: key)?.value
        if storage.isEmpty {
            clearOrderWatermarks()
        }
        return removed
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
        clearOrderWatermarks()
    }

    mutating func pruneExpired(now: Date) {
        pruneExpiredFast(nowSeconds: now.timeIntervalSinceReferenceDate)
    }

    @inline(__always)
    mutating func pruneExpiredFast(nowSeconds: TimeInterval) {
        guard let ttl else { return }
        if storage.isEmpty {
            clearOrderWatermarks()
            return
        }
        guard head < order.count else { return }
        // Fast path: 0 dictionary lookups. `headTs` lower-bounds every live
        // entry when the queue is monotonic, even if `order[head]` is a
        // tombstone. A future head is still the oldest stamp in that case.
        if let headTs = order[head].timestamp {
            let headFresh = nowSeconds - headTs <= ttl
            if let earliest = earliestOutOfOrder {
                if nowSeconds - earliest <= ttl {
                    // Inversions are still inside the window. Drop only the
                    // expired prefix; do not rescan the suffix on each one.
                    if headFresh { return }
                    pruneExpiredPrefix(nowSeconds: nowSeconds, ttl: ttl)
                    return
                }
                sweepOutOfOrder(nowSeconds: nowSeconds, ttl: ttl)
                return
            }
            if headFresh { return }
        }
        pruneExpiredPrefix(nowSeconds: nowSeconds, ttl: ttl)
    }

    /// Walks from `head`, skipping tombstones and dropping expired live entries.
    /// Stops at the first live entry still inside the TTL. Does not scan for
    /// inversions behind that entry.
    private mutating func pruneExpiredPrefix(nowSeconds: TimeInterval, ttl: TimeInterval) {
        while head < order.count {
            let item = order[head]
            if let itemTs = item.timestamp, nowSeconds - itemTs <= ttl {
                // Only stop if this item is still live; otherwise skip stale tombstone.
                if let entry = storage[item.key], entry.seq == item.seq {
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
        if storage.isEmpty {
            clearOrderWatermarks()
        }
    }

    private mutating func clearOrderWatermarks() {
        maxQueueTimestamp = nil
        earliestOutOfOrder = nil
    }

    /// Drops every expired live entry, then rebuilds both watermarks from
    /// whoever is still live. `head` stays on the first survivor so a newer
    /// entry in front of an older one is not skipped.
    private mutating func sweepOutOfOrder(nowSeconds: TimeInterval, ttl: TimeInterval) {
        var index = head
        var maxTs: TimeInterval?
        var earliest: TimeInterval?
        var monotonic = true
        while index < order.count {
            let item = order[index]
            if let entry = storage[item.key], entry.seq == item.seq,
               let recorded = entry.timestamp {
                if nowSeconds - recorded > ttl {
                    storage.removeValue(forKey: item.key)
                } else {
                    if let maxTs, recorded < maxTs {
                        monotonic = false
                        earliest = min(earliest ?? recorded, recorded)
                    }
                    maxTs = max(maxTs ?? recorded, recorded)
                }
            }
            index &+= 1
        }
        while head < order.count {
            let item = order[head]
            if let entry = storage[item.key], entry.seq == item.seq {
                break
            }
            head &+= 1
        }
        maxQueueTimestamp = maxTs
        earliestOutOfOrder = monotonic ? nil : earliest
        compactIfNeeded()
    }

    private mutating func noteOutOfOrderInsert(_ timestamp: TimeInterval?) {
        guard let timestamp, ttl != nil else { return }
        if let maxQueueTimestamp, timestamp < maxQueueTimestamp {
            earliestOutOfOrder = min(earliestOutOfOrder ?? timestamp, timestamp)
        }
        maxQueueTimestamp = max(maxQueueTimestamp ?? timestamp, timestamp)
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
        if storage.isEmpty {
            clearOrderWatermarks()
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
