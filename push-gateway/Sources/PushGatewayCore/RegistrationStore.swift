//
// RegistrationStore.swift
// PushGatewayCore
//
// Zero-knowledge registry mapping Nostr x-only pubkeys to APNs device tokens,
// plus a bounded LRU event-ID dedup set so multi-relay delivery emits exactly
// one APNs notification per kind-1059 gift wrap.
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

public final class RegistrationStore: @unchecked Sendable {
    public static let defaultRegistrationTTL: TimeInterval = 30 * 24 * 60 * 60

    private let lock = NSLock()
    private let persistenceURL: URL?
    public let registrationTTL: TimeInterval
    private let clock: @Sendable () -> Date
    private var devicesByPubkey: [String: [DeviceRegistration]] = [:]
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
        let isNewPubkey: Bool = lock.withLock {
            _ = pruneLocked(at: current, persistIfChanged: false)
            let existed = devicesByPubkey[key]?.isEmpty == false
            var list = devicesByPubkey[key] ?? []
            list.removeAll { $0.token.caseInsensitiveCompare(device.token) == .orderedSame }
            list.append(device)
            if list.count > Self.maxDevicesPerPubkey {
                list.removeFirst(list.count - Self.maxDevicesPerPubkey)
            }
            devicesByPubkey[key] = list
            persistLocked()
            return !existed
        }
        return isNewPubkey
    }

    @discardableResult
    public func unregister(pubkeyHex: String, token: String) -> Bool {
        let key = pubkeyHex.lowercased()
        return lock.withLock {
            guard var list = devicesByPubkey[key] else { return false }
            let before = list.count
            list.removeAll { $0.token.caseInsensitiveCompare(token) == .orderedSame }
            if list.isEmpty {
                devicesByPubkey.removeValue(forKey: key)
            } else {
                devicesByPubkey[key] = list
            }
            if list.count != before {
                persistLocked()
                return true
            }
            return false
        }
    }

    /// Removes all registrations whose `updatedAt` has exceeded `registrationTTL`.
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

    private func isExpired(_ device: DeviceRegistration, at date: Date) -> Bool {
        date.timeIntervalSince(device.updatedAt) >= registrationTTL
    }

    private func pruneLocked(at date: Date, persistIfChanged: Bool) -> Int {
        var removedCount = 0
        for key in Array(devicesByPubkey.keys) {
            guard var list = devicesByPubkey[key] else { continue }
            let before = list.count
            list.removeAll { isExpired($0, at: date) }
            removedCount += before - list.count
            if list.isEmpty {
                devicesByPubkey.removeValue(forKey: key)
            } else if list.count != before {
                devicesByPubkey[key] = list
            }
        }
        if removedCount > 0 && persistIfChanged {
            persistLocked()
        }
        return removedCount
    }

    private func load() {
        guard let url = persistenceURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: [DeviceRegistration]].self, from: data) else {
            return
        }
        let current = clock()
        lock.withLock {
            devicesByPubkey = decoded
            _ = pruneLocked(at: current, persistIfChanged: true)
        }
    }

    private func persistLocked() {
        guard let url = persistenceURL else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(devicesByPubkey)
            try data.write(to: url, options: .atomic)
        } catch {
            // Non-fatal; in-memory registry remains authoritative.
        }
    }
}
