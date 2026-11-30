//
// RegistrationStore.swift
// PushGatewayCore
//
// Zero-knowledge registry mapping Nostr x-only pubkeys to APNs device tokens,
// with LWW tombstones for conflict-free multi-region snapshot replication and
// a bounded LRU event-ID dedup set so multi-relay delivery emits exactly one
// APNs notification per kind-1059 gift wrap.
//
// This is free and unencumbered software released into the public domain.
//

import Foundation

public struct DeviceRegistration: Codable, Equatable, Sendable {
    public let token: String
    public let platform: String
    public let bundleID: String?
    public let sandbox: Bool
    public let silentOnly: Bool
    public let updatedAt: Date

    public init(
        token: String,
        platform: String,
        bundleID: String?,
        sandbox: Bool,
        silentOnly: Bool,
        updatedAt: Date = Date()
    ) {
        self.token = token
        self.platform = platform
        self.bundleID = bundleID
        self.sandbox = sandbox
        self.silentOnly = silentOnly
        self.updatedAt = updatedAt
    }
}

/// Replicated state exchanged between peer machines and persisted to disk.
/// Tombstones are keyed by `"\(pubkey.lowercased()):\(token.lowercased())"` and
/// expire after `registrationTTL` so deleted tokens cannot resurrect during sync.
public struct RegistrationSnapshot: Codable, Equatable, Sendable {
    public let devicesByPubkey: [String: [DeviceRegistration]]
    public let tombstones: [String: Date]

    public init(
        devicesByPubkey: [String: [DeviceRegistration]] = [:],
        tombstones: [String: Date] = [:]
    ) {
        self.devicesByPubkey = devicesByPubkey
        self.tombstones = tombstones
    }
}

public final class RegistrationStore: @unchecked Sendable {
    public static let defaultRegistrationTTL: TimeInterval = 30 * 24 * 60 * 60

    private let lock = NSLock()
    private let persistenceURL: URL?
    public let registrationTTL: TimeInterval
    private let clock: @Sendable () -> Date
    private var devicesByPubkey: [String: [DeviceRegistration]] = [:]
    private var tombstones: [String: Date] = [:]
    private var seenEventIDs: Set<String> = []
    private var seenOrder: [String] = []
    private static let maxSeenEvents = 4096
    private static let maxDevicesPerPubkey = 8

    public init(
        persistenceURL: URL? = nil,
        registrationTTL: TimeInterval = defaultRegistrationTTL,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.persistenceURL = persistenceURL
        self.registrationTTL = max(60, registrationTTL)
        self.clock = now
        load()
    }

    @discardableResult
    public func register(pubkeyHex: String, device: DeviceRegistration, now: Date? = nil) -> Bool {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneLocked(at: current, persistIfChanged: false)
            let existed = devicesByPubkey[key]?.isEmpty == false
            let pairKey = Self.tombstoneKey(pubkeyHex: key, token: device.token)

            // Ensure a local re-registration always strictly beats any prior local tombstone.
            let effectiveUpdatedAt: Date
            if let deletedAt = tombstones[pairKey], deletedAt >= device.updatedAt {
                effectiveUpdatedAt = deletedAt.addingTimeInterval(0.001)
            } else {
                effectiveUpdatedAt = device.updatedAt
            }
            tombstones.removeValue(forKey: pairKey)

            let effectiveDevice = DeviceRegistration(
                token: device.token,
                platform: device.platform,
                bundleID: device.bundleID,
                sandbox: device.sandbox,
                silentOnly: device.silentOnly,
                updatedAt: effectiveUpdatedAt
            )
            upsertDeviceLocked(pubkeyHex: key, device: effectiveDevice)
            persistLocked()
            return !existed
        }
    }

    @discardableResult
    public func unregister(pubkeyHex: String, token: String, now: Date? = nil) -> Bool {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneLocked(at: current, persistIfChanged: false)
            let pairKey = Self.tombstoneKey(pubkeyHex: key, token: token)
            if let existingTombstone = tombstones[pairKey] {
                if current > existingTombstone {
                    tombstones[pairKey] = current
                }
            } else {
                tombstones[pairKey] = current
            }

            guard var list = devicesByPubkey[key] else {
                persistLocked()
                return false
            }
            let before = list.count
            list.removeAll { $0.token.caseInsensitiveCompare(token) == .orderedSame }
            if list.isEmpty {
                devicesByPubkey.removeValue(forKey: key)
            } else {
                devicesByPubkey[key] = list
            }
            persistLocked()
            return list.count != before
        }
    }

    /// Applies a registration replicated from a peer machine using last-write-wins rules.
    /// Returns `true` if the active registered pubkey set changed.
    @discardableResult
    public func applyRemoteRegister(
        pubkeyHex: String,
        device: DeviceRegistration,
        now: Date? = nil
    ) -> Bool {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            let beforePubkeys = Set(devicesByPubkey.keys)
            var mutated = pruneLocked(at: current, persistIfChanged: false) > 0
            if mergeDeviceLocked(pubkeyHex: key, device: device, at: current) {
                mutated = true
            }
            if mutated {
                persistLocked()
            }
            return Set(devicesByPubkey.keys) != beforePubkeys
        }
    }

    /// Applies an unregistration tombstone replicated from a peer machine using LWW rules.
    /// Returns `true` if the active registered pubkey set changed.
    @discardableResult
    public func applyRemoteUnregister(
        pubkeyHex: String,
        token: String,
        deletedAt: Date,
        now: Date? = nil
    ) -> Bool {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            let beforePubkeys = Set(devicesByPubkey.keys)
            var mutated = pruneLocked(at: current, persistIfChanged: false) > 0
            if mergeTombstoneLocked(pubkeyHex: key, token: token, deletedAt: deletedAt, at: current) {
                mutated = true
            }
            if mutated {
                persistLocked()
            }
            return Set(devicesByPubkey.keys) != beforePubkeys
        }
    }

    /// Returns a pruned snapshot of all registrations and active tombstones for peer sync.
    public func snapshot(now: Date? = nil) -> RegistrationSnapshot {
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneLocked(at: current, persistIfChanged: true)
            return RegistrationSnapshot(
                devicesByPubkey: devicesByPubkey,
                tombstones: tombstones
            )
        }
    }

    /// Deterministically merges a peer snapshot into local state (CRDT LWW-Element-Set).
    /// Returns `true` if the active registered pubkey set changed.
    @discardableResult
    public func merge(snapshot remote: RegistrationSnapshot, now: Date? = nil) -> Bool {
        let current = now ?? clock()
        return lock.withLock {
            let beforePubkeys = Set(devicesByPubkey.keys)
            var mutated = pruneLocked(at: current, persistIfChanged: false) > 0

            // Apply tombstones first so deletions win deterministically over older devices.
            for (pairKey, deletedAt) in remote.tombstones {
                guard let (pubkey, token) = Self.parseTombstoneKey(pairKey) else { continue }
                if mergeTombstoneLocked(pubkeyHex: pubkey, token: token, deletedAt: deletedAt, at: current) {
                    mutated = true
                }
            }

            for (rawPubkey, devices) in remote.devicesByPubkey {
                let pubkey = rawPubkey.lowercased()
                for device in devices {
                    if mergeDeviceLocked(pubkeyHex: pubkey, device: device, at: current) {
                        mutated = true
                    }
                }
            }

            if mutated {
                persistLocked()
            }
            return Set(devicesByPubkey.keys) != beforePubkeys
        }
    }

    /// Removes all registrations and tombstones whose timestamp has exceeded `registrationTTL`.
    /// Returns the number of expired device registrations removed.
    @discardableResult
    public func pruneExpired(now: Date? = nil) -> Int {
        let current = now ?? clock()
        return lock.withLock {
            pruneLocked(at: current, persistIfChanged: true)
        }
    }

    public func devices(forPubkeyHex pubkeyHex: String, now: Date? = nil) -> [DeviceRegistration] {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneLocked(at: current, persistIfChanged: true)
            return devicesByPubkey[key] ?? []
        }
    }

    public var allRegisteredPubkeys: [String] {
        let current = clock()
        return lock.withLock {
            _ = pruneLocked(at: current, persistIfChanged: true)
            return Array(devicesByPubkey.keys).sorted()
        }
    }

    public var pubkeyCount: Int {
        let current = clock()
        return lock.withLock {
            _ = pruneLocked(at: current, persistIfChanged: true)
            return devicesByPubkey.count
        }
    }

    /// Returns `true` the first time `eventID` is seen, and `false` for duplicates.
    public func markEventSeenIfNew(_ eventID: String) -> Bool {
        lock.withLock {
            guard seenEventIDs.insert(eventID).inserted else { return false }
            seenOrder.append(eventID)
            if seenOrder.count > Self.maxSeenEvents {
                let oldest = seenOrder.removeFirst()
                seenEventIDs.remove(oldest)
            }
            return true
        }
    }

    public static func tombstoneKey(pubkeyHex: String, token: String) -> String {
        "\(pubkeyHex.lowercased()):\(token.lowercased())"
    }

    private static func parseTombstoneKey(_ key: String) -> (String, String)? {
        guard let colon = key.firstIndex(of: ":") else { return nil }
        let pubkey = String(key[..<colon]).lowercased()
        let token = String(key[key.index(after: colon)...]).lowercased()
        guard !pubkey.isEmpty, !token.isEmpty else { return nil }
        return (pubkey, token)
    }

    private func isExpired(_ timestamp: Date, at date: Date) -> Bool {
        date.timeIntervalSince(timestamp) >= registrationTTL
    }

    private func upsertDeviceLocked(pubkeyHex: String, device: DeviceRegistration) {
        var list = devicesByPubkey[pubkeyHex] ?? []
        list.removeAll { $0.token.caseInsensitiveCompare(device.token) == .orderedSame }
        list.append(device)
        list.sort { $0.updatedAt < $1.updatedAt }
        if list.count > Self.maxDevicesPerPubkey {
            list.removeFirst(list.count - Self.maxDevicesPerPubkey)
        }
        devicesByPubkey[pubkeyHex] = list
    }

    private func mergeDeviceLocked(pubkeyHex: String, device: DeviceRegistration, at current: Date) -> Bool {
        guard !isExpired(device.updatedAt, at: current) else { return false }
        let pairKey = Self.tombstoneKey(pubkeyHex: pubkeyHex, token: device.token)
        if let deletedAt = tombstones[pairKey], deletedAt >= device.updatedAt {
            return false
        }
        if let existing = devicesByPubkey[pubkeyHex]?.first(where: {
            $0.token.caseInsensitiveCompare(device.token) == .orderedSame
        }), existing.updatedAt >= device.updatedAt {
            return false
        }
        tombstones.removeValue(forKey: pairKey)
        upsertDeviceLocked(pubkeyHex: pubkeyHex, device: device)
        return true
    }

    private func mergeTombstoneLocked(
        pubkeyHex: String,
        token: String,
        deletedAt: Date,
        at current: Date
    ) -> Bool {
        guard !isExpired(deletedAt, at: current) else { return false }
        let pairKey = Self.tombstoneKey(pubkeyHex: pubkeyHex, token: token)

        var mutated = false
        if let existingTombstone = tombstones[pairKey] {
            if deletedAt > existingTombstone {
                tombstones[pairKey] = deletedAt
                mutated = true
            }
        } else {
            // Only record tombstone if no strictly newer device registration exists.
            let newerDeviceExists = devicesByPubkey[pubkeyHex]?.contains(where: {
                $0.token.caseInsensitiveCompare(token) == .orderedSame && $0.updatedAt > deletedAt
            }) ?? false
            if !newerDeviceExists {
                tombstones[pairKey] = deletedAt
                mutated = true
            }
        }

        if var list = devicesByPubkey[pubkeyHex] {
            let before = list.count
            list.removeAll {
                $0.token.caseInsensitiveCompare(token) == .orderedSame && $0.updatedAt <= deletedAt
            }
            if list.count != before {
                mutated = true
                if list.isEmpty {
                    devicesByPubkey.removeValue(forKey: pubkeyHex)
                } else {
                    devicesByPubkey[pubkeyHex] = list
                }
            }
        }

        return mutated
    }

    private func pruneLocked(at date: Date, persistIfChanged: Bool) -> Int {
        var removedDevices = 0
        for key in Array(devicesByPubkey.keys) {
            guard var list = devicesByPubkey[key] else { continue }
            let before = list.count
            list.removeAll { isExpired($0.updatedAt, at: date) }
            removedDevices += before - list.count
            if list.isEmpty {
                devicesByPubkey.removeValue(forKey: key)
            } else if list.count != before {
                devicesByPubkey[key] = list
            }
        }

        var removedTombstones = 0
        for (pairKey, deletedAt) in tombstones where isExpired(deletedAt, at: date) {
            tombstones.removeValue(forKey: pairKey)
            removedTombstones += 1
        }

        if (removedDevices > 0 || removedTombstones > 0) && persistIfChanged {
            persistLocked()
        }
        return removedDevices
    }

    private func load() {
        guard let url = persistenceURL,
              let data = try? Data(contentsOf: url) else {
            return
        }
        let current = clock()
        if let decodedSnapshot = try? JSONDecoder().decode(RegistrationSnapshot.self, from: data) {
            lock.withLock {
                devicesByPubkey = decodedSnapshot.devicesByPubkey
                tombstones = decodedSnapshot.tombstones
                _ = pruneLocked(at: current, persistIfChanged: true)
            }
        } else if let legacy = try? JSONDecoder().decode([String: [DeviceRegistration]].self, from: data) {
            // Backwards-compatible migration from pre-cluster single-region volumes.
            lock.withLock {
                devicesByPubkey = legacy
                tombstones = [:]
                _ = pruneLocked(at: current, persistIfChanged: true)
            }
        }
    }

    private func persistLocked() {
        guard let url = persistenceURL else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let snapshot = RegistrationSnapshot(
                devicesByPubkey: devicesByPubkey,
                tombstones: tombstones
            )
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: url, options: .atomic)
        } catch {
            // Non-fatal; in-memory registry remains authoritative.
        }
    }
}
