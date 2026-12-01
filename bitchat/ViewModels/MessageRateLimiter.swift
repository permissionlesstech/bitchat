//
// MessageRateLimiter.swift
// bitchat
//
// Handles per-sender and per-content token buckets for public message intake.
//

import Foundation

struct MessageRateLimiter {
    private struct TokenBucket {
        var capacity: Double
        var tokens: Double
        var refillPerSec: Double
        var lastRefill: Date

        mutating func allow(cost: Double = 1.0, now: Date = Date()) -> Bool {
            let dt = now.timeIntervalSince(lastRefill)
            if dt > 0 {
                tokens = min(capacity, tokens + dt * refillPerSec)
                lastRefill = now
            } else if dt < 0 {
                // The clock stepped backward. Leaving lastRefill in the future
                // skips every refill until wall time catches that stamp, so a
                // sender who just spent the bucket stays blocked for the size
                // of the step. Rebase without granting the backward gap.
                lastRefill = now
            }
            if tokens >= cost {
                tokens -= cost
                return true
            }
            return false
        }

        func isIdle(since now: Date, idleTTL: TimeInterval) -> Bool {
            now.timeIntervalSince(lastRefill) >= idleTTL
        }
    }

    /// Array-backed O(1) intrusive LRU map for token buckets so steady-state
    /// eviction at `maxBuckets` never scans or copies the entire dictionary.
    private struct BucketLRU {
        private struct Node {
            var key: String
            var bucket: TokenBucket
            var prev: Int
            var next: Int
        }

        private var nodes: [Node] = []
        private var indexByKey: [String: Int] = [:]
        private var freeIndices: [Int] = []
        private var head: Int = -1 // oldest (LRU)
        private var tail: Int = -1 // newest (MRU)

        var count: Int { indexByKey.count }

        mutating func removeAll() {
            nodes.removeAll()
            indexByKey.removeAll()
            freeIndices.removeAll()
            head = -1
            tail = -1
        }

        mutating func allow(
            key: String,
            capacity: Double,
            refillPerSec: Double,
            maxBuckets: Int,
            idleTTL: TimeInterval,
            now: Date
        ) -> Bool {
            if let idx = indexByKey[key] {
                let elapsed = now.timeIntervalSince(nodes[idx].bucket.lastRefill)
                let allowed = nodes[idx].bucket.allow(now: now)
                // A backward step is still a use of this key. Leaving it at
                // the LRU head lets a full map evict the sender who just spoke.
                if elapsed != 0 {
                    moveToTail(idx)
                }
                return allowed
            }

            evictIfNeeded(maxBuckets: maxBuckets, idleTTL: idleTTL, now: now)

            var bucket = TokenBucket(
                capacity: capacity,
                tokens: capacity,
                refillPerSec: refillPerSec,
                lastRefill: now
            )
            let allowed = bucket.allow(now: now)
            insertAtTail(key: key, bucket: bucket)
            return allowed
        }

        private mutating func evictIfNeeded(maxBuckets: Int, idleTTL: TimeInterval, now: Date) {
            guard indexByKey.count >= maxBuckets else { return }

            // Evict any expired idle buckets from the LRU head first (O(evicted)).
            while head != -1 && nodes[head].bucket.isIdle(since: now, idleTTL: idleTTL) {
                removeNode(at: head)
            }

            // Still at cap: evict the single least-recently-used entry in O(1).
            while indexByKey.count >= maxBuckets, head != -1 {
                removeNode(at: head)
            }
        }

        private mutating func insertAtTail(key: String, bucket: TokenBucket) {
            let idx: Int
            if let reused = freeIndices.popLast() {
                nodes[reused] = Node(key: key, bucket: bucket, prev: tail, next: -1)
                idx = reused
            } else {
                idx = nodes.count
                nodes.append(Node(key: key, bucket: bucket, prev: tail, next: -1))
            }

            if tail != -1 {
                nodes[tail].next = idx
            } else {
                head = idx
            }
            tail = idx
            indexByKey[key] = idx
        }

        private mutating func moveToTail(_ idx: Int) {
            guard idx != tail else { return }
            let prev = nodes[idx].prev
            let next = nodes[idx].next

            if prev != -1 {
                nodes[prev].next = next
            } else {
                head = next
            }
            if next != -1 {
                nodes[next].prev = prev
            }

            nodes[idx].prev = tail
            nodes[idx].next = -1
            if tail != -1 {
                nodes[tail].next = idx
            } else {
                head = idx
            }
            tail = idx
        }

        private mutating func removeNode(at idx: Int) {
            let key = nodes[idx].key
            let prev = nodes[idx].prev
            let next = nodes[idx].next

            if prev != -1 {
                nodes[prev].next = next
            } else {
                head = next
            }
            if next != -1 {
                nodes[next].prev = prev
            } else {
                tail = prev
            }

            nodes[idx].key = ""
            nodes[idx].prev = -1
            nodes[idx].next = -1
            indexByKey.removeValue(forKey: key)
            freeIndices.append(idx)
        }
    }

    private var senderBuckets = BucketLRU()
    private var contentBuckets = BucketLRU()

    private let senderCapacity: Double
    private let senderRefill: Double
    private let contentCapacity: Double
    private let contentRefill: Double
    private let maxSenderBuckets: Int
    private let maxContentBuckets: Int
    private let bucketIdleTTL: TimeInterval

    init(
        senderCapacity: Double,
        senderRefillPerSec: Double,
        contentCapacity: Double,
        contentRefillPerSec: Double,
        maxSenderBuckets: Int = TransportConfig.uiSenderRateBucketMaxEntries,
        maxContentBuckets: Int = TransportConfig.uiContentRateBucketMaxEntries,
        bucketIdleTTL: TimeInterval = TransportConfig.uiRateBucketIdleTTL
    ) {
        self.senderCapacity = senderCapacity
        self.senderRefill = senderRefillPerSec
        self.contentCapacity = contentCapacity
        self.contentRefill = contentRefillPerSec
        self.maxSenderBuckets = max(1, maxSenderBuckets)
        self.maxContentBuckets = max(1, maxContentBuckets)
        self.bucketIdleTTL = bucketIdleTTL
    }

    mutating func allow(senderKey: String, contentKey: String, now: Date = Date()) -> Bool {
        let senderAllowed = senderBuckets.allow(
            key: senderKey,
            capacity: senderCapacity,
            refillPerSec: senderRefill,
            maxBuckets: maxSenderBuckets,
            idleTTL: bucketIdleTTL,
            now: now
        )

        // Rejected senders must not mint attacker-keyed content entries.
        guard senderAllowed else { return false }

        return contentBuckets.allow(
            key: contentKey,
            capacity: contentCapacity,
            refillPerSec: contentRefill,
            maxBuckets: maxContentBuckets,
            idleTTL: bucketIdleTTL,
            now: now
        )
    }

    mutating func reset() {
        senderBuckets.removeAll()
        contentBuckets.removeAll()
    }

    var bucketCountsForTesting: (sender: Int, content: Int) {
        (senderBuckets.count, contentBuckets.count)
    }
}
