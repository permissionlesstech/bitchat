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

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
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
/// `seenEventIDs` records recently seen kind-1059 event IDs with their arrival
/// timestamp so restarts and cluster failovers never re-push already delivered DMs.
public struct RegistrationSnapshot: Codable, Equatable, Sendable {
    public let devicesByPubkey: [String: [DeviceRegistration]]
    public let tombstones: [String: Date]
    public let seenEventIDs: [String: Date]

    enum CodingKeys: String, CodingKey {
        case devicesByPubkey
        case tombstones
        case seenEventIDs
    }

    public init(
        devicesByPubkey: [String: [DeviceRegistration]] = [:],
        tombstones: [String: Date] = [:],
        seenEventIDs: [String: Date] = [:]
    ) {
        self.devicesByPubkey = devicesByPubkey
        self.tombstones = tombstones
        self.seenEventIDs = seenEventIDs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.devicesByPubkey = try container.decode([String: [DeviceRegistration]].self, forKey: .devicesByPubkey)
        self.tombstones = try container.decode([String: Date].self, forKey: .tombstones)
        self.seenEventIDs = try container.decodeIfPresent([String: Date].self, forKey: .seenEventIDs) ?? [:]
    }
}

public final class RegistrationStore: @unchecked Sendable {
    public static let defaultRegistrationTTL: TimeInterval = 30 * 24 * 60 * 60
    /// Retain seen kind-1059 event IDs for 72 hours (comfortably longer than
    /// `RelayWatcher.maxGiftWrapLookbackSeconds` of 54 hours) so restarts and
    /// multi-region failovers never re-push already delivered DMs.
    public static let defaultSeenEventTTL: TimeInterval = 3 * 24 * 60 * 60
    public static let defaultMaxPubkeys = 50_000
    public static let defaultMaxTombstones = 50_000
    public static let defaultPersistDebounceInterval: TimeInterval = 0.25

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "chat.bitchat.push-gateway.store-io")
    private let persistenceURL: URL?
    private let persistDebounceInterval: TimeInterval
    public let registrationTTL: TimeInterval
    public let seenEventTTL: TimeInterval
    public let maxPubkeys: Int
    public let maxTombstones: Int
    private let clock: @Sendable () -> Date
    private var devicesByPubkey: [String: [DeviceRegistration]] = [:]
    private var tombstones: [String: Date] = [:]
    private var seenEventTimestamps: [String: Date] = [:]
    private var isDirty = false
    private var scheduledPersistWorkItem: DispatchWorkItem?
    private var completedDiskWrites = 0
    private static let maxSeenEvents = 8192
    private static let maxDevicesPerPubkey = 8

    public init(
        persistenceURL: URL? = nil,
        registrationTTL: TimeInterval = defaultRegistrationTTL,
        seenEventTTL: TimeInterval = defaultSeenEventTTL,
        maxPubkeys: Int = defaultMaxPubkeys,
        maxTombstones: Int = defaultMaxTombstones,
        persistDebounceInterval: TimeInterval = defaultPersistDebounceInterval,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.persistenceURL = persistenceURL
        self.persistDebounceInterval = max(0.01, persistDebounceInterval)
        self.registrationTTL = max(60, registrationTTL)
        self.seenEventTTL = max(60, seenEventTTL)
        self.maxPubkeys = max(1, maxPubkeys)
        self.maxTombstones = max(1, maxTombstones)
        self.clock = now
        load()
    }

    internal var diskWriteCount: Int {
        lock.withLock { completedDiskWrites }
    }

    /// Synchronously flushes any pending coalesced registration snapshot to disk outside `lock`
    /// and waits for any in-flight background write to finish. Call on graceful shutdown and in tests.
    public func flush() {
        guard persistenceURL != nil else { return }
        let pendingItem: DispatchWorkItem? = lock.withLock {
            let item = scheduledPersistWorkItem
            scheduledPersistWorkItem = nil
            return item
        }
        pendingItem?.cancel()
        ioQueue.sync {
            self.writeSnapshotToDiskIfDirty()
        }
    }

    public func canAcceptRegistration(forPubkeyHex pubkeyHex: String, now: Date? = nil) -> Bool {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneLocked(at: current, persistIfChanged: false)
            return devicesByPubkey[key] != nil || devicesByPubkey.count < maxPubkeys
        }
    }

    public enum RegisterResult: Equatable, Sendable {
        case registered(isNewPubkey: Bool, device: DeviceRegistration)
        case capacityReached
    }

    public func registerChecked(
        pubkeyHex: String,
        device: DeviceRegistration,
        now: Date? = nil
    ) -> RegisterResult {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneLocked(at: current, persistIfChanged: false)
            let existed = devicesByPubkey[key]?.isEmpty == false
            guard existed || devicesByPubkey.count < maxPubkeys else {
                return .capacityReached
            }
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
            return .registered(isNewPubkey: !existed, device: effectiveDevice)
        }
    }

    @discardableResult
    public func register(pubkeyHex: String, device: DeviceRegistration, now: Date? = nil) -> Bool {
        switch registerChecked(pubkeyHex: pubkeyHex, device: device, now: now) {
        case .registered(let isNewPubkey, _):
            return isNewPubkey
        case .capacityReached:
            return false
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
            _ = trimTombstonesLocked()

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

    /// Returns a pruned snapshot of all registrations, active tombstones, and
    /// recently seen event IDs for peer sync.
    public func snapshot(now: Date? = nil) -> RegistrationSnapshot {
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneLocked(at: current, persistIfChanged: true)
            return RegistrationSnapshot(
                devicesByPubkey: devicesByPubkey,
                tombstones: tombstones,
                seenEventIDs: seenEventTimestamps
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

            for (eventID, seenAt) in remote.seenEventIDs {
                guard !eventID.isEmpty, !isSeenEventExpired(seenAt, at: current) else { continue }
                if let existing = seenEventTimestamps[eventID] {
                    if seenAt > existing {
                        seenEventTimestamps[eventID] = seenAt
                        mutated = true
                    }
                } else {
                    seenEventTimestamps[eventID] = seenAt
                    mutated = true
                }
            }
            if trimSeenEventsLocked() {
                mutated = true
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

    /// Returns `true` the first time `eventID` is seen within `seenEventTTL`,
    /// persisting it so restarts and failovers never re-push already seen events.
    public func markEventSeenIfNew(_ eventID: String, now: Date? = nil) -> Bool {
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneSeenEventsLocked(at: current)
            guard seenEventTimestamps[eventID] == nil else { return false }
            seenEventTimestamps[eventID] = current
            _ = trimSeenEventsLocked()
            persistLocked()
            return true
        }
    }

    /// Records `eventID` as already seen (e.g., historical pre-EOSE relay backlog)
    /// without returning whether it was previously seen.
    public func recordSeenEvent(_ eventID: String, now: Date? = nil) {
        _ = markEventSeenIfNew(eventID, now: now)
    }

    public func hasSeenEvent(_ eventID: String, now: Date? = nil) -> Bool {
        let current = now ?? clock()
        return lock.withLock {
            guard let seenAt = seenEventTimestamps[eventID] else { return false }
            return !isSeenEventExpired(seenAt, at: current)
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

    private func isSeenEventExpired(_ timestamp: Date, at date: Date) -> Bool {
        date.timeIntervalSince(timestamp) >= seenEventTTL
    }

    @discardableResult
    private func pruneSeenEventsLocked(at date: Date) -> Int {
        var removed = 0
        for (eventID, seenAt) in seenEventTimestamps where isSeenEventExpired(seenAt, at: date) {
            seenEventTimestamps.removeValue(forKey: eventID)
            removed += 1
        }
        return removed
    }

    @discardableResult
    private func trimSeenEventsLocked() -> Bool {
        guard seenEventTimestamps.count > Self.maxSeenEvents else { return false }
        let overflow = seenEventTimestamps.count - Self.maxSeenEvents
        let oldest = seenEventTimestamps
            .sorted { $0.value < $1.value }
            .prefix(overflow)
        for (eventID, _) in oldest {
            seenEventTimestamps.removeValue(forKey: eventID)
        }
        return true
    }

    @discardableResult
    private func trimTombstonesLocked() -> Bool {
        guard tombstones.count > maxTombstones else { return false }
        let overflow = tombstones.count - maxTombstones
        let oldest = tombstones
            .sorted { $0.value < $1.value }
            .prefix(overflow)
        for (pairKey, _) in oldest {
            tombstones.removeValue(forKey: pairKey)
        }
        return true
    }

    private func upsertDeviceLocked(pubkeyHex: String, device: DeviceRegistration) {
        if devicesByPubkey[pubkeyHex] == nil && devicesByPubkey.count >= maxPubkeys {
            return
        }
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
        guard devicesByPubkey[pubkeyHex] != nil || devicesByPubkey.count < maxPubkeys else {
            return false
        }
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
                _ = trimTombstonesLocked()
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

        let removedSeenEvents = pruneSeenEventsLocked(at: date)

        if (removedDevices > 0 || removedTombstones > 0 || removedSeenEvents > 0) && persistIfChanged {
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
                seenEventTimestamps = decodedSnapshot.seenEventIDs
                _ = trimSeenEventsLocked()
                _ = trimTombstonesLocked()
                _ = pruneLocked(at: current, persistIfChanged: true)
            }
        } else if let legacy = try? JSONDecoder().decode([String: [DeviceRegistration]].self, from: data) {
            // Backwards-compatible migration from pre-cluster single-region volumes.
            lock.withLock {
                devicesByPubkey = legacy
                tombstones = [:]
                seenEventTimestamps = [:]
                _ = pruneLocked(at: current, persistIfChanged: true)
            }
        }
    }

    private func persistLocked() {
        guard persistenceURL != nil else { return }
        isDirty = true
        guard scheduledPersistWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            self?.writeSnapshotToDiskIfDirty()
        }
        scheduledPersistWorkItem = workItem
        ioQueue.asyncAfter(deadline: .now() + persistDebounceInterval, execute: workItem)
    }

    private func writeSnapshotToDiskIfDirty() {
        guard let url = persistenceURL else { return }
        let snapshotToWrite: RegistrationSnapshot? = lock.withLock {
            scheduledPersistWorkItem = nil
            guard isDirty else { return nil }
            isDirty = false
            return RegistrationSnapshot(
                devicesByPubkey: devicesByPubkey,
                tombstones: tombstones,
                seenEventIDs: seenEventTimestamps
            )
        }
        guard let snapshot = snapshotToWrite else { return }
        if Self.writeSnapshot(snapshot, to: url) {
            lock.withLock {
                completedDiskWrites += 1
            }
        }
    }

    private static func writeSnapshot(_ snapshot: RegistrationSnapshot, to url: URL) -> Bool {
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(snapshot)
            let tmpURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
            defer {
                if FileManager.default.fileExists(atPath: tmpURL.path) {
                    try? FileManager.default.removeItem(at: tmpURL)
                }
            }
            guard FileManager.default.createFile(
                atPath: tmpURL.path,
                contents: data,
                attributes: [.posixPermissions: NSNumber(value: 0o600)]
            ) else {
                return false
            }
            #if canImport(Darwin) || canImport(Glibc)
            _ = tmpURL.path.withCString { chmod($0, mode_t(0o600)) }
            let renameResult = tmpURL.path.withCString { src in
                url.path.withCString { dst in
                    rename(src, dst)
                }
            }
            guard renameResult == 0 else { return false }
            _ = url.path.withCString { chmod($0, mode_t(0o600)) }
            #else
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: url.path
            )
            #endif
            return true
        } catch {
            // Non-fatal; in-memory registry remains authoritative.
            return false
        }
    }
}
