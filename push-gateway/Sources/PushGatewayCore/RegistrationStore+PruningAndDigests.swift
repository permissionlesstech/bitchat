//
// RegistrationStore+PruningAndDigests.swift
// PushGatewayCore
//
// Expiration pruning, bounded-capacity trimming, LWW merge helpers, and
// order-independent MultisetHash256 sync digests for RegistrationStore.
//
// This is free and unencumbered software released into the public domain.
//

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

extension RegistrationStore {
    internal static func isHexPubkey(_ key: String) -> Bool {
        NIP98Verifier.isStrictLowercaseHex(key.lowercased(), expectedLength: 64)
    }

    /// Storage key of a removed registration. It holds no pubkey and no token.
    public static func tombstoneKey(pubkeyHex: String, token: String) -> String {
        digest("tombstone", pubkeyHex.lowercased(), token.lowercased())
    }

    /// The key to use for a stored or replicated tombstone. Converts the old
    /// plain-text `pubkey:token` form; returns `nil` for any other shape.
    internal static func tombstoneDigest(fromStoredKey key: String) -> String? {
        guard let colon = key.firstIndex(of: ":") else {
            return key.utf8.count == 64 && key.allSatisfy(\.isHexDigit) ? key.lowercased() : nil
        }
        let pubkey = String(key[..<colon])
        let token = String(key[key.index(after: colon)...])
        guard !pubkey.isEmpty, !token.isEmpty else { return nil }
        return tombstoneKey(pubkeyHex: pubkey, token: token)
    }

    internal func isExpired(_ timestamp: Date, at date: Date) -> Bool {
        date.timeIntervalSince(timestamp) >= registrationTTL
    }

    internal func isSeenEventExpired(_ timestamp: Date, at date: Date) -> Bool {
        date.timeIntervalSince(timestamp) >= seenEventTTL
    }

    @discardableResult
    internal func pruneSinglePubkeyLocked(_ key: String, at date: Date) -> Bool {
        guard let list = devicesByPubkey[key],
              list.contains(where: { isExpired($0.updatedAt, at: date) }) else {
            return false
        }
        var kept: [DeviceRegistration] = []
        kept.reserveCapacity(list.count)
        for d in list {
            if isExpired(d.updatedAt, at: date) {
                devicesDigestAcc.subtract(Self.deviceDigestEntry(pubkeyHex: key, device: d))
                deviceOwnerByTombstoneKey.removeValue(forKey: Self.tombstoneKey(pubkeyHex: key, token: d.token))
                recordDeleteDeviceLocked(pubkey: key, token: d.token)
            } else {
                kept.append(d)
            }
        }
        if kept.isEmpty {
            devicesByPubkey.removeValue(forKey: key)
            pubkeySetGeneration &+= 1
        } else {
            devicesByPubkey[key] = kept
        }
        devicesStateGeneration &+= 1
        return true
    }

    @discardableResult
    internal func pruneSeenEventsLocked(at date: Date) -> Int {
        var removed = 0
        while let top = seenOrderHeap.minEntry {
            guard let currentTS = seenEventTimestamps[top.key], currentTS == top.timestamp else {
                _ = seenOrderHeap.popMin()
                continue
            }
            guard isSeenEventExpired(top.timestamp, at: date) else {
                break
            }
            _ = seenOrderHeap.popMin()
            removeSeenKeyLocked(top.key)
            removed += 1
        }
        while let top = persistedSeenOrderHeap.minEntry {
            guard let currentTS = persistedSeenHashes[top.key], currentTS == top.timestamp else {
                _ = persistedSeenOrderHeap.popMin()
                continue
            }
            guard isSeenEventExpired(top.timestamp, at: date) else {
                break
            }
            _ = persistedSeenOrderHeap.popMin()
            removePersistedSeenHashLocked(top.key)
            removed += 1
        }
        return removed
    }

    @discardableResult
    internal func pruneTombstonesLocked(at date: Date) -> Int {
        var removed = 0
        while let top = tombstoneOrderHeap.minEntry {
            guard let currentTS = tombstones[top.key], currentTS == top.timestamp else {
                _ = tombstoneOrderHeap.popMin()
                continue
            }
            guard isExpired(top.timestamp, at: date) else {
                break
            }
            _ = tombstoneOrderHeap.popMin()
            removeTombstoneLocked(key: top.key)
            removed += 1
        }
        return removed
    }

    @discardableResult
    internal func trimSeenEventsLocked() -> Bool {
        guard totalSeenCountLocked() > Self.maxSeenEvents else {
            if seenOrderHeap.count > max(Self.maxSeenEvents * 2, seenEventTimestamps.count * 2 + 128) {
                seenOrderHeap.rebuild(from: seenEventTimestamps)
            }
            if persistedSeenOrderHeap.count > max(Self.maxSeenEvents * 2, persistedSeenHashes.count * 2 + 128) {
                persistedSeenOrderHeap.rebuild(from: persistedSeenHashes)
            }
            return false
        }
        var evicted = false
        while totalSeenCountLocked() > Self.maxSeenEvents {
            let memOldest = oldestLiveInMemorySeenTimestampLocked()
            let diskOldest = oldestLivePersistedSeenTimestampLocked()
            let evictPersisted: Bool
            switch (memOldest, diskOldest) {
            case (.some(let m), .some(let d)):
                evictPersisted = d < m
            case (.none, .some):
                evictPersisted = true
            case (.some, .none):
                evictPersisted = false
            case (.none, .none):
                return evicted
            }
            if evictPersisted {
                if let entry = persistedSeenOrderHeap.popMin(),
                   persistedSeenHashes[entry.key] == entry.timestamp {
                    removePersistedSeenHashLocked(entry.key)
                    evicted = true
                }
            } else {
                if let entry = seenOrderHeap.popMin(),
                   seenEventTimestamps[entry.key] == entry.timestamp {
                    removeSeenKeyLocked(entry.key)
                    evicted = true
                }
            }
        }
        if seenOrderHeap.count > max(Self.maxSeenEvents * 2, seenEventTimestamps.count * 2 + 128) {
            seenOrderHeap.rebuild(from: seenEventTimestamps)
        }
        if persistedSeenOrderHeap.count > max(Self.maxSeenEvents * 2, persistedSeenHashes.count * 2 + 128) {
            persistedSeenOrderHeap.rebuild(from: persistedSeenHashes)
        }
        return evicted
    }

    @discardableResult
    internal func trimTombstonesLocked() -> Bool {
        let heapBudget = max(maxTombstones * 2, tombstones.count * 2 + 128)
        guard tombstones.count > maxTombstones else {
            if tombstoneOrderHeap.count > heapBudget
                || unmatchedTombstoneOrderHeap.count > heapBudget
                || verifiedTombstoneOrderHeap.count > heapBudget {
                rebuildTombstoneHeapsLocked()
            }
            return false
        }
        var evicted = false
        var rebuiltHeaps = false
        while tombstones.count > maxTombstones {
            var removedOne = false
            // Always evict unmatched tombstones first so unverified unregister floods
            // cannot evict verified panic-wipe / device-removal tombstones.
            if tombstones.count > verifiedTombstones.count {
                while let entry = unmatchedTombstoneOrderHeap.popMin() {
                    if !verifiedTombstones.contains(entry.key), tombstones[entry.key] == entry.timestamp {
                        removeTombstoneLocked(key: entry.key)
                        evicted = true
                        removedOne = true
                        break
                    }
                }
            }
            if !removedOne, tombstones.count <= verifiedTombstones.count {
                while let entry = verifiedTombstoneOrderHeap.popMin() {
                    if verifiedTombstones.contains(entry.key), tombstones[entry.key] == entry.timestamp {
                        removeTombstoneLocked(key: entry.key)
                        evicted = true
                        removedOne = true
                        break
                    }
                }
            }
            if !removedOne {
                if rebuiltHeaps { break }
                rebuildTombstoneHeapsLocked()
                rebuiltHeaps = true
            }
        }
        if tombstoneOrderHeap.count > heapBudget
            || unmatchedTombstoneOrderHeap.count > heapBudget
            || verifiedTombstoneOrderHeap.count > heapBudget {
            rebuildTombstoneHeapsLocked()
        }
        return evicted
    }

    internal func upsertDeviceLocked(pubkeyHex: String, device: DeviceRegistration, maxCapacity: Int) {
        if devicesByPubkey[pubkeyHex] == nil && devicesByPubkey.count >= maxCapacity {
            return
        }
        let existingList = devicesByPubkey[pubkeyHex] ?? []
        var list: [DeviceRegistration] = []
        list.reserveCapacity(existingList.count + 1)
        for existing in existingList {
            if existing.token.caseInsensitiveCompare(device.token) == .orderedSame {
                devicesDigestAcc.subtract(Self.deviceDigestEntry(pubkeyHex: pubkeyHex, device: existing))
                deviceOwnerByTombstoneKey.removeValue(
                    forKey: Self.tombstoneKey(pubkeyHex: pubkeyHex, token: existing.token)
                )
            } else {
                list.append(existing)
            }
        }
        list.append(device)
        devicesDigestAcc.add(Self.deviceDigestEntry(pubkeyHex: pubkeyHex, device: device))
        list.sort { $0.updatedAt < $1.updatedAt }
        if list.count > Self.maxDevicesPerPubkey {
            let overflow = list.count - Self.maxDevicesPerPubkey
            for evicted in list.prefix(overflow) {
                devicesDigestAcc.subtract(Self.deviceDigestEntry(pubkeyHex: pubkeyHex, device: evicted))
                deviceOwnerByTombstoneKey.removeValue(
                    forKey: Self.tombstoneKey(pubkeyHex: pubkeyHex, token: evicted.token)
                )
                recordDeleteDeviceLocked(pubkey: pubkeyHex, token: evicted.token)
            }
            list.removeFirst(overflow)
        }
        devicesByPubkey[pubkeyHex] = list
        for active in list {
            if active.token.caseInsensitiveCompare(device.token) == .orderedSame {
                let pairKey = Self.tombstoneKey(pubkeyHex: pubkeyHex, token: active.token)
                deviceOwnerByTombstoneKey[pairKey] = (pubkeyHex, active.token)
                deviceOrderHeap.push(key: pairKey, timestamp: active.updatedAt)
                recordUpsertDeviceLocked(pubkey: pubkeyHex, device: active)
                break
            }
        }
        devicesStateGeneration &+= 1
    }

    internal func mergeDeviceLocked(pubkeyHex: String, device: DeviceRegistration, at current: Date) -> MergeDeviceResult {
        guard !isExpired(device.updatedAt, at: current) else { return .unchanged }
        // Check the stored device first: it is the common case in a sync, and
        // it needs no digest.
        if let existing = devicesByPubkey[pubkeyHex]?.first(where: {
            $0.token.caseInsensitiveCompare(device.token) == .orderedSame
        }), existing.updatedAt >= device.updatedAt {
            return .unchanged
        }
        if devicesByPubkey[pubkeyHex] == nil && devicesByPubkey.count >= replicationMaxPubkeys {
            let pairKey = Self.tombstoneKey(pubkeyHex: pubkeyHex, token: device.token)
            if let deletedAt = tombstones[pairKey], deletedAt >= device.updatedAt {
                if verifiedTombstones.insert(pairKey).inserted {
                    verifiedTombstoneOrderHeap.push(key: pairKey, timestamp: deletedAt)
                    recordUpsertTombstoneLocked(pairKey: pairKey, deletedAt: deletedAt, verified: true)
                    _ = trimTombstonesLocked()
                    return .promotedTombstone
                }
                return .unchanged
            }
            return .capacityRejected
        }
        let pairKey = Self.tombstoneKey(pubkeyHex: pubkeyHex, token: device.token)
        if let deletedAt = tombstones[pairKey], deletedAt >= device.updatedAt {
            if verifiedTombstones.insert(pairKey).inserted {
                verifiedTombstoneOrderHeap.push(key: pairKey, timestamp: deletedAt)
                recordUpsertTombstoneLocked(pairKey: pairKey, deletedAt: deletedAt, verified: true)
                _ = trimTombstonesLocked()
                return .promotedTombstone
            }
            return .unchanged
        }
        removeTombstoneLocked(key: pairKey)
        upsertDeviceLocked(pubkeyHex: pubkeyHex, device: device, maxCapacity: replicationMaxPubkeys)
        return .merged
    }

    /// `owner` is the registration that `key` stands for, when this node knows it.
    /// `verified` marks a deletion that this gateway confirmed earlier, so it may evict older
    /// tombstones at the cap.
    internal func mergeTombstoneLocked(
        key pairKey: String,
        owner: (pubkey: String, token: String)?,
        deletedAt: Date,
        verified: Bool = false,
        at current: Date
    ) -> Bool {
        guard !isExpired(deletedAt, at: current) else { return false }

        var removedDevice = false
        if let owner, let existingList = devicesByPubkey[owner.pubkey] {
            var remaining: [DeviceRegistration] = []
            remaining.reserveCapacity(existingList.count)
            for item in existingList {
                if item.token.caseInsensitiveCompare(owner.token) == .orderedSame && item.updatedAt <= deletedAt {
                    devicesDigestAcc.subtract(Self.deviceDigestEntry(pubkeyHex: owner.pubkey, device: item))
                    deviceOwnerByTombstoneKey.removeValue(
                        forKey: Self.tombstoneKey(pubkeyHex: owner.pubkey, token: item.token)
                    )
                    recordDeleteDeviceLocked(pubkey: owner.pubkey, token: item.token)
                    removedDevice = true
                } else {
                    remaining.append(item)
                }
            }
            if removedDevice {
                devicesStateGeneration &+= 1
                if remaining.isEmpty {
                    devicesByPubkey.removeValue(forKey: owner.pubkey)
                } else {
                    devicesByPubkey[owner.pubkey] = remaining
                }
            }
        }

        if removedDevice {
            verifiedTombstones.insert(pairKey)
        }

        var mutated = removedDevice
        if let existingTombstone = tombstones[pairKey] {
            if deletedAt > existingTombstone {
                let isVerified = verified || verifiedTombstones.contains(pairKey)
                setTombstoneLocked(key: pairKey, deletedAt: deletedAt, verified: isVerified)
                if isVerified {
                    mutated = true
                } else {
                    persistLocked(unmatchedOnly: true)
                }
            } else if removedDevice {
                verifiedTombstoneOrderHeap.push(key: pairKey, timestamp: existingTombstone)
                recordUpsertTombstoneLocked(pairKey: pairKey, deletedAt: existingTombstone, verified: true)
            }
        } else {
            // Only record tombstone if no strictly newer device registration exists.
            let newerDeviceExists = owner.map { owner in
                devicesByPubkey[owner.pubkey]?.contains(where: {
                    $0.token.caseInsensitiveCompare(owner.token) == .orderedSame && $0.updatedAt > deletedAt
                }) ?? false
            } ?? false
            if !newerDeviceExists && (removedDevice || verified || verifiedTombstones.count < maxTombstones) {
                setTombstoneLocked(key: pairKey, deletedAt: deletedAt, verified: removedDevice || verified)
                _ = trimTombstonesLocked()
                if verifiedTombstones.contains(pairKey) {
                    mutated = true
                } else if tombstones[pairKey] != nil {
                    persistLocked(unmatchedOnly: true)
                }
            }
        }

        return mutated
    }

    internal struct PruneResult {
        let removedDevices: Int
        let removedPubkeys: Int
        let removedTombstones: Int
        let removedSeenEvents: Int

        var removedAny: Bool {
            removedDevices > 0 || removedTombstones > 0 || removedSeenEvents > 0
        }

        static let none = PruneResult(removedDevices: 0, removedPubkeys: 0, removedTombstones: 0, removedSeenEvents: 0)
    }

    @discardableResult
    internal func pruneIfDueLocked(at date: Date, persistIfChanged: Bool) -> PruneResult {
        if let last = lastPruneAt, abs(date.timeIntervalSince(last)) < fullPruneMinIntervalSeconds {
            return .none
        }
        return pruneLockedDetailed(at: date, persistIfChanged: persistIfChanged)
    }

    internal func pruneLockedDetailed(at date: Date, persistIfChanged: Bool) -> PruneResult {
        lastPruneAt = date
        var removedDevices = 0
        var removedPubkeys = 0
        while let top = deviceOrderHeap.minEntry {
            guard let owner = deviceOwnerByTombstoneKey[top.key],
                  let list = devicesByPubkey[owner.pubkey],
                  let idx = list.firstIndex(where: {
                      $0.token.caseInsensitiveCompare(owner.token) == .orderedSame
                  }),
                  list[idx].updatedAt == top.timestamp else {
                _ = deviceOrderHeap.popMin()
                continue
            }
            guard isExpired(top.timestamp, at: date) else {
                break
            }
            _ = deviceOrderHeap.popMin()
            let expiredDevice = list[idx]
            devicesDigestAcc.subtract(Self.deviceDigestEntry(pubkeyHex: owner.pubkey, device: expiredDevice))
            deviceOwnerByTombstoneKey.removeValue(forKey: top.key)
            recordDeleteDeviceLocked(pubkey: owner.pubkey, token: expiredDevice.token)
            var updatedList = list
            updatedList.remove(at: idx)
            removedDevices += 1
            if updatedList.isEmpty {
                devicesByPubkey.removeValue(forKey: owner.pubkey)
                removedPubkeys += 1
            } else {
                devicesByPubkey[owner.pubkey] = updatedList
            }
        }
        if deviceOrderHeap.count > max(1024, deviceOwnerByTombstoneKey.count * 2 + 128) {
            rebuildDeviceOrderHeapLocked()
        }
        if removedDevices > 0 {
            devicesStateGeneration &+= 1
        }
        if removedPubkeys > 0 {
            pubkeySetGeneration &+= 1
        }

        let removedTombstones = pruneTombstonesLocked(at: date)
        let removedSeenEvents = pruneSeenEventsLocked(at: date)
        pruneInFlightLocked(at: date)

        let result = PruneResult(
            removedDevices: removedDevices,
            removedPubkeys: removedPubkeys,
            removedTombstones: removedTombstones,
            removedSeenEvents: removedSeenEvents
        )
        if result.removedAny && persistIfChanged {
            persistLocked()
        }
        return result
    }

    internal struct MultisetHash256 {
        var w0: UInt64 = 0
        var w1: UInt64 = 0
        var w2: UInt64 = 0
        var w3: UInt64 = 0

        mutating func add(_ digest: SHA256.Digest) {
            digest.withUnsafeBytes { raw in
                w0 &+= Self.readLE64(raw, offset: 0)
                w1 &+= Self.readLE64(raw, offset: 8)
                w2 &+= Self.readLE64(raw, offset: 16)
                w3 &+= Self.readLE64(raw, offset: 24)
            }
        }

        mutating func subtract(_ digest: SHA256.Digest) {
            digest.withUnsafeBytes { raw in
                w0 &-= Self.readLE64(raw, offset: 0)
                w1 &-= Self.readLE64(raw, offset: 8)
                w2 &-= Self.readLE64(raw, offset: 16)
                w3 &-= Self.readLE64(raw, offset: 24)
            }
        }

        private static func readLE64(_ raw: UnsafeRawBufferPointer, offset: Int) -> UInt64 {
            var value: UInt64 = 0
            for i in 0..<8 {
                value |= UInt64(raw[offset + i]) << (UInt64(i) * 8)
            }
            return value
        }

        var hexString: String {
            var bytes = [UInt8](repeating: 0, count: 32)
            for (wordIdx, word) in [w0, w1, w2, w3].enumerated() {
                let base = wordIdx * 8
                for i in 0..<8 {
                    bytes[base + i] = UInt8(truncatingIfNeeded: word >> (UInt64(i) * 8))
                }
            }
            return NIP98Verifier.lowercaseHex(bytes)
        }
    }

    internal static func canonicalTimestampMicros(_ date: Date) -> Int64 {
        let micros = (date.timeIntervalSince1970 * 1_000_000.0).rounded()
        if !micros.isFinite { return 0 }
        if micros >= Double(Int64.max) { return Int64.max }
        if micros <= Double(Int64.min) { return Int64.min }
        return Int64(micros)
    }

    internal static func hashUTF8String(_ s: String) -> SHA256.Digest {
        var copy = s
        return copy.withUTF8 { buf in
            var hasher = SHA256()
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
            return hasher.finalize()
        }
    }

    internal static func deviceDigestEntry(pubkeyHex: String, device: DeviceRegistration) -> SHA256.Digest {
        let pk = pubkeyHex.lowercased()
        let line = "dev\0\(pk)\0\(device.token.lowercased())\0\(device.platform)\0\(device.bundleID ?? "")\0\(device.sandbox ? 1 : 0)\0\(device.silentOnly ? 1 : 0)\0\(canonicalTimestampMicros(device.updatedAt))"
        return hashUTF8String(line)
    }

    internal static func tombstoneDigestEntry(pairKey: String, deletedAt: Date) -> SHA256.Digest {
        let line = "tomb\0\(pairKey)\0\(canonicalTimestampMicros(deletedAt))"
        return hashUTF8String(line)
    }

    internal static func seenEventDigestEntry(seenKey: String, seenAt: Date) -> SHA256.Digest {
        let line = "seen\0\(seenKey)\0\(canonicalTimestampMicros(seenAt))"
        return hashUTF8String(line)
    }

    internal static func computeDevicesDigest(_ devices: [String: [DeviceRegistration]]) -> String {
        var acc = MultisetHash256()
        for (pubkey, list) in devices {
            for d in list {
                acc.add(deviceDigestEntry(pubkeyHex: pubkey, device: d))
            }
        }
        return acc.hexString
    }

    internal static func computeTombstonesDigest(_ tombstones: [String: Date]) -> String {
        var acc = MultisetHash256()
        for (pairKey, deletedAt) in tombstones {
            acc.add(tombstoneDigestEntry(pairKey: pairKey, deletedAt: deletedAt))
        }
        return acc.hexString
    }

    internal static func computeSeenEventsDigest(_ seen: [String: Date]) -> String {
        var acc = MultisetHash256()
        for (seenKey, seenAt) in seen {
            acc.add(seenEventDigestEntry(seenKey: seenKey, seenAt: seenAt))
        }
        return acc.hexString
    }

}
