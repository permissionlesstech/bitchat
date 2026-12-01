//
// BLEPendingPrekeyBundleStore.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Foundation

/// Holds prekey bundles that arrived before their owner's announce bound a
/// signing key, so attribution can be retried when that announce lands.
///
/// Nothing about a stashed bundle has been verified, so every entry is
/// attacker-controlled. A bundle only needs a senderID matching the short ID
/// derived from the noise key it carries, and both are public, so anyone in
/// range can mint entries for owners that never announce. The store bounds
/// itself two ways: oldest-by-insertion eviction at the cap, and an age sweep.
/// Refusing new entries at a full cap with no expiry wedges the stash for the
/// rest of the process.
struct BLEPendingPrekeyBundleStore {
    struct Config {
        var capacity: Int = TransportConfig.prekeyBundlePendingCap
        var ttlSeconds: TimeInterval = TransportConfig.prekeyBundlePendingTTLSeconds
    }

    private struct Entry {
        let packet: BitchatPacket
        let stashedAt: Date
        let sequence: UInt64
    }

    private let config: Config
    private var insertionSequence: UInt64 = 0
    private var entries: [PeerID: Entry] = [:]

    init(config: Config = Config()) {
        self.config = config
    }

    var count: Int { entries.count }

    mutating func removeAll() {
        entries.removeAll()
    }

    /// Retains the latest bundle for `owner`. Replacing an owner does not
    /// consume a new cap slot.
    mutating func stash(_ packet: BitchatPacket, for owner: PeerID, now: Date = Date()) {
        sweepExpired(now: now)
        let capacity = max(1, config.capacity)
        var evictedCount = 0
        if entries[owner] == nil {
            while entries.count >= capacity {
                guard let oldest = entries.min(by: { $0.value.sequence < $1.value.sequence })?.key else { break }
                entries.removeValue(forKey: oldest)
                evictedCount += 1
            }
        }
        if evictedCount > 0 {
            SecureLogger.warning("Evicted \(evictedCount) pending prekey bundle(s) over cap", category: .session)
        }
        insertionSequence &+= 1
        entries[owner] = Entry(packet: packet, stashedAt: now, sequence: insertionSequence)
    }

    /// Live bundle for `owner`, or nil. An expired entry is dropped.
    mutating func peek(for owner: PeerID, now: Date = Date()) -> BitchatPacket? {
        guard let entry = entries[owner] else { return nil }
        guard now.timeIntervalSince(entry.stashedAt) <= config.ttlSeconds else {
            entries.removeValue(forKey: owner)
            return nil
        }
        return entry.packet
    }

    mutating func remove(for owner: PeerID) {
        entries.removeValue(forKey: owner)
    }

    private mutating func sweepExpired(now: Date) {
        guard !entries.isEmpty else { return }
        let previousCount = entries.count
        entries = entries.filter { now.timeIntervalSince($0.value.stashedAt) <= config.ttlSeconds }
        let removedCount = previousCount - entries.count
        if removedCount > 0 {
            SecureLogger.warning("Swept \(removedCount) expired pending prekey bundle(s)", category: .session)
        }
    }
}
