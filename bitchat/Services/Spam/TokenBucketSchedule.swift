//
// TokenBucketSchedule.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// A set of token buckets for one sender, evaluated on message time instead of
/// arrival order.
///
/// Relay backfill and gossip sync hand over a sender's recent history in one
/// burst, often newest first, so a plain arrival-time bucket would hide an
/// ordinary conversation. Instead each admitted message stays on a timeline,
/// and a candidate is admitted only if replaying every bucket over the timeline
/// with the candidate inserted never runs dry. For live, in-order traffic this
/// behaves exactly like a classic token bucket. Rejected messages cost nothing.
///
/// Entries older than the backdate window are folded into a checkpoint, and
/// nothing can be inserted before the checkpoint, so the replay stays short
/// and exact.
struct TokenBucketSchedule {
    /// Fixed-inline vector of bucket values for up to 4 buckets (covering
    /// `SpamFilter`'s 3-bucket schedule and tests with zero heap `[Double]`
    /// allocations per message), spilling to `extra` only for larger counts.
    private struct BucketVector {
        let count: Int
        private var v0: Double = 0
        private var v1: Double = 0
        private var v2: Double = 0
        private var v3: Double = 0
        private var extra: [Double] = []

        init(_ values: [Double]) {
            self.count = values.count
            if count > 0 { v0 = values[0] }
            if count > 1 { v1 = values[1] }
            if count > 2 { v2 = values[2] }
            if count > 3 { v3 = values[3] }
            if count > 4 { extra = Array(values[4...]) }
        }

        init(three a: Double, _ b: Double, _ c: Double) {
            self.count = 3
            self.v0 = a
            self.v1 = b
            self.v2 = c
        }

        init(capacitiesOf buckets: [TokenBucketConfig]) {
            self.count = buckets.count
            if count > 0 { v0 = buckets[0].capacity }
            if count > 1 { v1 = buckets[1].capacity }
            if count > 2 { v2 = buckets[2].capacity }
            if count > 3 { v3 = buckets[3].capacity }
            if count > 4 { extra = buckets[4...].map(\.capacity) }
        }

        subscript(index: Int) -> Double {
            @inline(__always) get {
                switch index {
                case 0: return v0
                case 1: return v1
                case 2: return v2
                case 3: return v3
                default: return extra[index &- 4]
                }
            }
            @inline(__always) set {
                switch index {
                case 0: v0 = newValue
                case 1: v1 = newValue
                case 2: v2 = newValue
                case 3: v3 = newValue
                default: extra[index &- 4] = newValue
                }
            }
        }
    }

    private struct Entry {
        let time: TimeInterval
        let costs: BucketVector
    }

    private static let epsilon = 1e-9

    private let buckets: [TokenBucketConfig]
    private var entries: [Entry] = []
    private var entriesHead: Int = 0
    private var checkpoint: TimeInterval?
    private var checkpointTokens: BucketVector
    /// Tokens left after the newest entry, as a replay would compute them, so
    /// an in-order message (live traffic) is checked without a replay.
    private var tailTokens: BucketVector
    private var tailTime: TimeInterval?

    init(buckets: [TokenBucketConfig]) {
        self.buckets = buckets
        let initial = BucketVector(capacitiesOf: buckets)
        self.checkpointTokens = initial
        self.tailTokens = initial
    }

    /// Admits and records the message when every bucket can pay `costs` at `time`.
    /// Returns nil on success, otherwise the index of the first bucket that ran dry.
    mutating func tryAdmit(at time: TimeInterval, costs: [Double]) -> Int? {
        precondition(costs.count == buckets.count)
        return tryAdmit(at: time, costs: BucketVector(costs))
    }

    /// Allocation-free 3-bucket admission fast path for `SpamFilter`.
    mutating func tryAdmit(at time: TimeInterval, cost0: Double, cost1: Double, cost2: Double) -> Int? {
        precondition(buckets.count == 3)
        return tryAdmit(at: time, costs: BucketVector(three: cost0, cost1, cost2))
    }

    private mutating func tryAdmit(at time: TimeInterval, costs: BucketVector) -> Int? {
        let time = checkpoint.map { max($0, time) } ?? time
        var insertAt = entries.count
        while insertAt > entriesHead && entries[insertAt - 1].time > time { insertAt -= 1 }
        let candidate = Entry(time: time, costs: costs)

        if insertAt == entries.count {
            var tokens = tailTokens
            refill(&tokens, from: tailTime, to: time)
            for b in buckets.indices {
                tokens[b] -= costs[b]
                if tokens[b] < -Self.epsilon { return b }
            }
            entries.append(candidate)
            tailTokens = tokens
            tailTime = time
            return nil
        }

        var tokens = checkpointTokens
        var last = checkpoint
        for i in entriesHead...entries.count {
            let entry: Entry
            if i < insertAt {
                entry = entries[i]
            } else if i == insertAt {
                entry = candidate
            } else {
                entry = entries[i - 1]
            }
            refill(&tokens, from: last, to: entry.time)
            last = entry.time
            for b in buckets.indices {
                tokens[b] -= entry.costs[b]
                if tokens[b] < -Self.epsilon { return b }
            }
        }
        entries.insert(candidate, at: insertAt)
        // The replay ran through the newest entry; folding old entries into the
        // checkpoint later repeats the same steps, so this stays exact.
        tailTokens = tokens
        tailTime = last
        return nil
    }

    /// Folds entries before `cutoff` into the checkpoint.
    mutating func prune(before cutoff: TimeInterval) {
        while entriesHead < entries.count && entries[entriesHead].time < cutoff {
            let entry = entries[entriesHead]
            refill(&checkpointTokens, from: checkpoint, to: entry.time)
            for b in buckets.indices { checkpointTokens[b] -= entry.costs[b] }
            checkpoint = entry.time
            entriesHead &+= 1
        }
        if entriesHead >= entries.count {
            if !entries.isEmpty {
                entries.removeAll(keepingCapacity: true)
            }
            entriesHead = 0
        } else if entriesHead >= 16 && entriesHead &* 2 >= entries.count {
            entries.removeFirst(entriesHead)
            entriesHead = 0
        }
    }

    private func refill(_ tokens: inout BucketVector, from: TimeInterval?, to: TimeInterval) {
        guard let from, to > from else { return }
        let seconds = to - from
        for b in buckets.indices {
            tokens[b] = min(buckets[b].capacity, tokens[b] + seconds * buckets[b].refillPerSecond)
        }
    }
}
