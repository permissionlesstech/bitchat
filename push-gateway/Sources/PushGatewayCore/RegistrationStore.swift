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
    private let lock = NSLock()
    private let persistenceURL: URL?
    private var devicesByPubkey: [String: [DeviceRegistration]] = [:]
    private var seenEventIDs: Set<String> = []
    private var seenOrder: [String] = []
    private static let maxSeenEvents = 4096
    private static let maxDevicesPerPubkey = 8

    public init(persistenceURL: URL? = nil) {
        self.persistenceURL = persistenceURL
        load()
    }

    @discardableResult
    public func register(pubkeyHex: String, device: DeviceRegistration) -> Bool {
        let key = pubkeyHex.lowercased()
        let isNewPubkey: Bool = lock.withLock {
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

    public func devices(forPubkeyHex pubkeyHex: String) -> [DeviceRegistration] {
        let key = pubkeyHex.lowercased()
        return lock.withLock { devicesByPubkey[key] ?? [] }
    }

    public var allRegisteredPubkeys: [String] {
        lock.withLock { Array(devicesByPubkey.keys).sorted() }
    }

    public var pubkeyCount: Int {
        lock.withLock { devicesByPubkey.count }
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

    private func load() {
        guard let url = persistenceURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: [DeviceRegistration]].self, from: data) else {
            return
        }
        lock.withLock {
            devicesByPubkey = decoded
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
